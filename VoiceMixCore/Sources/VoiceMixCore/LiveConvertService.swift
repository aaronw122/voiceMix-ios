import Foundation
import os

/// Real networking against the voiceMix backend.
///
/// Routes by `engine`: `.elevenlabs` → `POST /convert`, `.modal` →
/// `POST /impersonate`. Both take a multipart body with a `voiceId` form field
/// and an `audio` file part; for modal we send EXACTLY those two parts (no
/// `text` part — the backend rejects sending both audio and text).
///
/// The upload sends `Accept: audio/mpeg` plus `Prefer: respond-async`, because
/// a GPU cold start can exceed Cloudflare's 100s first-byte limit (524):
/// - `202 {"jobId"}` → admitted; poll `GET /jobs/{jobId}` every `Retry-After`
///   seconds until `{"status":"done","audioUrl"}` (then download the mp3) or
///   `{"status":"failed","code","error"}` (→ `httpStatus(code)`). A poll 404
///   (job lost, e.g. backend restart) → `.jobLost`; giving up → `.jobTimedOut`.
/// - `200 audio/mpeg` → an older backend ignored `Prefer`; the body is the mp3.
/// - `503` + `Retry-After` → `.busy`; other non-2xx → `httpStatus`.
public struct LiveConvertService: ConvertService {
    /// Timing for the `202` job-polling flow; injectable so tests run fast.
    public struct JobPolling: Sendable {
        /// Poll interval when the 202 carries no usable `Retry-After`.
        var defaultInterval: TimeInterval
        /// Upper bound on a server-suggested interval.
        var maxInterval: TimeInterval
        /// Total time from the 202 before giving up with `.jobTimedOut`.
        var timeout: TimeInterval
        /// Per-request timeout for each poll / the audio download.
        var requestTimeout: TimeInterval

        public static let standard = JobPolling(defaultInterval: 2, maxInterval: 10,
                                                timeout: 240, requestTimeout: 30)
    }

    /// Mirror of the backend's 10 MiB upload limit. We fail fast with a typed
    /// error before buffering the file rather than uploading and eating a 413.
    static let maxUploadBytes = 10 * 1024 * 1024

    let baseURL: URL
    let session: URLSession
    let jobPolling: JobPolling

    private let log = Logger(subsystem: "com.aaron.voiceMixer", category: "network")

    /// A backend convert can take ~70s, which blows past `URLSession.shared`'s
    /// 60s default request timeout (it throws `NSURLErrorTimedOut`, surfaced as
    /// `ConvertServiceError.network`). Use a dedicated session with a 240s
    /// request timeout to leave headroom.
    public static let convertSession: URLSession = {
        let config = URLSessionConfiguration.default
        // PROVISIONAL — a 3-min clip processes ~3× longer than the ~70s cited above; refine from a real latency measurement.
        config.timeoutIntervalForRequest = 240
        return URLSession(configuration: config)
    }()

    public init(baseURL: URL = Config.baseURL,
                session: URLSession = LiveConvertService.convertSession,
                jobPolling: JobPolling = .standard) {
        self.baseURL = baseURL
        self.session = session
        self.jobPolling = jobPolling
    }

    public func convert(audioURL: URL, voiceId: String, engine: VoiceEngine) async throws -> URL {
        try validateUploadSize(of: audioURL)

        let requestId = ClientTelemetry.newRequestId()
        let boundary = "Boundary-\(UUID().uuidString)"
        let request = makeUploadRequest(for: engine, boundary: boundary, requestId: requestId)

        let audioData = try Data(contentsOf: audioURL)
        let body = Self.multipartBody(
            boundary: boundary,
            voiceId: voiceId,
            audioData: audioData
        )

        let (data, response) = try await performUpload(request, body: body, requestId: requestId)
        let payload = try validatedPayload(data, response, engine: engine, voiceId: voiceId,
                                           requestId: requestId)

        let audio: Data
        if let http = response as? HTTPURLResponse, http.statusCode == 202 {
            let jobId = try Self.decodeJobId(data, http)
            let interval = QueuedRetryPolicy.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                .map(TimeInterval.init) ?? jobPolling.defaultInterval
            log.info("JOB: accepted requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public)")
            audio = try await awaitJobAudio(jobId: jobId,
                                            interval: min(interval, jobPolling.maxInterval),
                                            requestId: requestId)
        } else {
            try Self.requireAudioMPEG(response)
            audio = payload
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceMix-\(UUID().uuidString).mp3")
        try audio.write(to: destination, options: .atomic)
        return destination
    }

    private static func requireAudioMPEG(_ response: URLResponse) throws {
        let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
        let mediaType = contentType?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard mediaType?.caseInsensitiveCompare("audio/mpeg") == .orderedSame else {
            throw ConvertServiceError.unexpectedContentType(contentType)
        }
    }

    // MARK: - Async job (202) flow

    private struct JobAccepted: Decodable { let jobId: String }

    private struct JobStatus: Decodable {
        let status: String
        let audioUrl: String?
        let code: Int?
        let error: String?
    }

    private static func decodeJobId(_ data: Data, _ http: HTTPURLResponse) throws -> String {
        guard let accepted = try? JSONDecoder().decode(JobAccepted.self, from: data),
              !accepted.jobId.isEmpty else {
            throw ConvertServiceError.unexpectedContentType(http.value(forHTTPHeaderField: "Content-Type"))
        }
        return accepted.jobId
    }

    /// Polls `GET /jobs/{jobId}` until done/failed or `jobPolling.timeout`
    /// elapses, then downloads the finished mp3. Cancellation surfaces as
    /// `CancellationError` (throwing sleep + checks around each request).
    private func awaitJobAudio(jobId: String, interval: TimeInterval, requestId: String) async throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(jobPolling.timeout)
        let statusURL = baseURL.appendingPathComponent("jobs").appendingPathComponent(jobId)
        var polls = 0

        while true {
            try Task.checkCancellation()
            polls += 1
            let (data, http) = try await jobGET(statusURL, requestId: requestId)
            switch http.statusCode {
            case 200:
                break
            case 404:
                log.error("JOB: lost requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public) polls=\(polls)")
                throw ConvertServiceError.jobLost
            default:
                let bodyText = String(data: data.prefix(512), encoding: .utf8)
                log.error("JOB: poll HTTP \(http.statusCode) requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public) polls=\(polls)")
                throw ConvertServiceError.httpStatus(http.statusCode, body: bodyText)
            }
            guard let status = try? JSONDecoder().decode(JobStatus.self, from: data) else {
                throw ConvertServiceError.unexpectedContentType(http.value(forHTTPHeaderField: "Content-Type"))
            }

            switch status.status {
            case "done":
                guard let audioUrl = status.audioUrl,
                      let audioURL = URL(string: audioUrl, relativeTo: baseURL)?.absoluteURL else {
                    throw ConvertServiceError.unexpectedContentType(http.value(forHTTPHeaderField: "Content-Type"))
                }
                log.info("JOB: done requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public) polls=\(polls)")
                return try await downloadJobAudio(audioURL, jobId: jobId, requestId: requestId)
            case "failed":
                let code = status.code ?? 500
                log.error("JOB: failed requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public) polls=\(polls) code=\(code)")
                throw ConvertServiceError.httpStatus(code, body: status.error)
            default:
                // "running" (or an unknown future state) → keep polling.
                break
            }

            if clock.now + .seconds(interval) >= deadline {
                log.error("JOB: timed out requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public) polls=\(polls)")
                throw ConvertServiceError.jobTimedOut
            }
            try await Task.sleep(for: .seconds(interval))
        }
    }

    private func downloadJobAudio(_ url: URL, jobId: String, requestId: String) async throws -> Data {
        let (data, http) = try await jobGET(url, requestId: requestId)
        switch http.statusCode {
        case 200:
            try Self.requireAudioMPEG(http)
            return data
        case 404:
            log.error("JOB: audio lost requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public)")
            throw ConvertServiceError.jobLost
        default:
            log.error("JOB: audio HTTP \(http.statusCode) requestId=\(requestId, privacy: .public) jobId=\(jobId, privacy: .public)")
            throw ConvertServiceError.httpStatus(http.statusCode, body: String(data: data.prefix(512), encoding: .utf8))
        }
    }

    /// GET with the upload's telemetry headers and a short timeout. Transport
    /// failures → `.network`, except cancellation → `CancellationError`.
    private func jobGET(_ url: URL, requestId: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: jobPolling.requestTimeout)
        applyTelemetryHeaders(to: &request, requestId: requestId)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            log.error("JOB: transport failure requestId=\(requestId, privacy: .public) \(error.localizedDescription)")
            throw ConvertServiceError.network(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ConvertServiceError.httpStatus(-1, body: nil)
        }
        return (data, http)
    }

    private func applyTelemetryHeaders(to request: inout URLRequest, requestId: String) {
        request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")
        request.setValue(ClientTelemetry.installId, forHTTPHeaderField: "X-Device-Id")
        if let appVersion = ClientTelemetry.appVersion {
            request.setValue(appVersion, forHTTPHeaderField: "X-App-Version")
        }
    }

    private func endpoint(for engine: VoiceEngine) -> URL {
        let path: String
        switch engine {
        case .elevenlabs: path = "convert"
        case .modal: path = "impersonate"
        }
        return baseURL.appendingPathComponent(path)
    }

    /// Size guard BEFORE reading the whole file into memory.
    private func validateUploadSize(of audioURL: URL) throws {
        if let size = try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? Int,
           size > Self.maxUploadBytes {
            log.error("UPLOAD: file too large \(size) bytes > \(Self.maxUploadBytes)")
            throw ConvertServiceError.fileTooLarge(bytes: size)
        }
    }

    private func makeUploadRequest(for engine: VoiceEngine,
                                   boundary: String,
                                   requestId: String) -> URLRequest {
        var request = URLRequest(url: endpoint(for: engine))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue("respond-async", forHTTPHeaderField: "Prefer")
        applyTelemetryHeaders(to: &request, requestId: requestId)
        return request
    }

    private func performUpload(_ request: URLRequest,
                               body: Data,
                               requestId: String) async throws -> (Data, URLResponse) {
        do {
            // Item 5 (UNVERIFIED, default OFF): route through the background
            // session so a suspend carries the transfer to completion. Falls back
            // to the default session — and thus the item-4 resubmit — when off.
            if Config.useBackgroundConvertSession {
                return try await BackgroundConvertSession.shared.upload(request, from: body)
            }
            return try await session.upload(for: request, from: body)
        } catch {
            // `.public` or os_log redacts the id as <private>, making it useless in Console.
            log.error("UPLOAD: transport failure requestId=\(requestId, privacy: .public) \(error.localizedDescription)")
            throw ConvertServiceError.network(underlying: error)
        }
    }

    private func validatedPayload(
        _ data: Data,
        _ response: URLResponse,
        engine: VoiceEngine,
        voiceId: String,
        requestId: String
    ) throws -> Data {
        guard let http = response as? HTTPURLResponse else {
            throw ConvertServiceError.httpStatus(-1, body: nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodyText = String(data: data.prefix(512), encoding: .utf8)
            // 503 = GPU busy / admission rejected. Parse the dynamic Retry-After
            // ETA (integer seconds per the backend contract) and surface it as a
            // dedicated `.busy` so the view model can queue rather than fail.
            if http.statusCode == 503 {
                let retryAfter = QueuedRetryPolicy
                    .parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                    ?? QueuedRetryPolicy.fallbackETASeconds
                log.error("UPLOAD: HTTP 503 busy requestId=\(requestId, privacy: .public) retryAfter=\(retryAfter) engine=\(engine.rawValue) voiceId=\(voiceId)")
                throw ConvertServiceError.busy(retryAfter: retryAfter)
            }
            log.error("UPLOAD: HTTP \(http.statusCode) requestId=\(requestId, privacy: .public) engine=\(engine.rawValue) voiceId=\(voiceId) body=\(bodyText ?? "<none>")")
            throw ConvertServiceError.httpStatus(http.statusCode, body: bodyText)
        }
        return data
    }

    /// Builds a multipart/form-data body with a `voiceId` text field and an
    /// `audio` file part. The filename is hardcoded to `recording.m4a` to avoid
    /// `Content-Disposition` header injection from a future untrusted file
    /// source. `internal` (not `private`) so the request shape is testable.
    static func multipartBody(
        boundary: String,
        voiceId: String,
        audioData: Data
    ) -> Data {
        var body = Data()
        let crlf = "\r\n"

        func append(_ string: String) {
            body.append(string.data(using: .utf8)!)
        }

        func appendVoiceIdField() {
            append("--\(boundary)\(crlf)")
            append("Content-Disposition: form-data; name=\"voiceId\"\(crlf)\(crlf)")
            append("\(voiceId)\(crlf)")
        }

        func appendAudioFileField() {
            append("--\(boundary)\(crlf)")
            append("Content-Disposition: form-data; name=\"audio\"; filename=\"recording.m4a\"\(crlf)")
            append("Content-Type: audio/m4a\(crlf)\(crlf)")
            body.append(audioData)
            append(crlf)
        }

        func appendClosingBoundary() {
            append("--\(boundary)--\(crlf)")
        }

        appendVoiceIdField()
        appendAudioFileField()
        appendClosingBoundary()
        return body
    }
}
