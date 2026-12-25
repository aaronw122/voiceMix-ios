import Foundation
import XCTest
@testable import VoiceMixCore

final class LiveConvertServiceTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.requestHandler = nil
        super.tearDown()
    }

    func testConvertSendsAudioMPEGAcceptHeaderAndWritesExactResponseBytes() async throws {
        let expectedAudio = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x01, 0x02])
        URLProtocolStub.requestHandler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "audio/mpeg")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Prefer"), "respond-async")
            return try Self.response(
                for: request,
                statusCode: 200,
                contentType: "Audio/MPEG; charset=binary",
                data: expectedAudio
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }

        let audioURL = try await service.convert(
            audioURL: uploadURL,
            voiceId: "el-prez",
            engine: .modal
        )
        defer { try? FileManager.default.removeItem(at: audioURL) }

        XCTAssertEqual(audioURL.pathExtension, "mp3")
        XCTAssertEqual(try Data(contentsOf: audioURL), expectedAudio)
    }

    func testConvertSendsStableDeviceIdAndFreshRequestIdPerAttempt() async throws {
        var deviceIds: [String?] = []
        var requestIds: [String?] = []
        var appVersions: [String?] = []
        URLProtocolStub.requestHandler = { request in
            deviceIds.append(request.value(forHTTPHeaderField: "X-Device-Id"))
            requestIds.append(request.value(forHTTPHeaderField: "X-Request-Id"))
            appVersions.append(request.value(forHTTPHeaderField: "X-App-Version"))
            return try Self.response(
                for: request,
                statusCode: 200,
                contentType: "audio/mpeg",
                data: Data([0x49, 0x44, 0x33])
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }

        for _ in 0..<2 {
            let out = try await service.convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal)
            try? FileManager.default.removeItem(at: out)
        }

        let sentDeviceIds = try deviceIds.map { try XCTUnwrap($0) }
        XCTAssertEqual(Set(sentDeviceIds).count, 1)
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(sentDeviceIds.first)))

        let sentRequestIds = try requestIds.map { try XCTUnwrap($0) }
        XCTAssertEqual(Set(sentRequestIds).count, 2)
        for id in sentRequestIds {
            XCTAssertNotNil(UUID(uuidString: id))
        }

        // Equality (not just non-nil) so a dropped setValue fails whenever the bundle has a version.
        for version in appVersions {
            XCTAssertEqual(version, ClientTelemetry.appVersion)
        }
        for version in appVersions.compactMap({ $0 }) {
            XCTAssertNotNil(version.range(of: #"^\d+\.\d+(\.\d+)?(-[0-9A-Za-z.]+)?$"#, options: .regularExpression),
                            "app version \(version) would be dropped by the backend")
        }
    }

    func testConvert503SurfacesBusyWithParsedRetryAfter() async throws {
        URLProtocolStub.requestHandler = { request in
            try Self.response(
                for: request,
                statusCode: 503,
                headers: ["Content-Type": "application/json", "Retry-After": "42"],
                data: Data(#"{"error":"busy"}"#.utf8)
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }

        do {
            _ = try await service.convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal)
            XCTFail("Expected busy")
        } catch let ConvertServiceError.busy(retryAfter) {
            XCTAssertEqual(retryAfter, 42)
        } catch {
            XCTFail("Expected busy, got \(error)")
        }
    }

    func testConvert503WithoutRetryAfterFallsBackToDefaultETA() async throws {
        URLProtocolStub.requestHandler = { request in
            try Self.response(
                for: request,
                statusCode: 503,
                headers: ["Content-Type": "application/json"],
                data: Data(#"{"error":"busy"}"#.utf8)
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }

        do {
            _ = try await service.convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal)
            XCTFail("Expected busy")
        } catch let ConvertServiceError.busy(retryAfter) {
            XCTAssertEqual(retryAfter, QueuedRetryPolicy.fallbackETASeconds)
        } catch {
            XCTFail("Expected busy, got \(error)")
        }
    }

    func testConvertThrowsHTTPStatusForJSONErrorWithoutWritingFile() async throws {
        let errorBody = Data(#"{"error":"unknown voice"}"#.utf8)
        URLProtocolStub.requestHandler = { request in
            try Self.response(
                for: request,
                statusCode: 404,
                contentType: "application/json",
                data: errorBody
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }
        let filesBefore = temporaryMP3Files()

        do {
            _ = try await service.convert(
                audioURL: uploadURL,
                voiceId: "missing",
                engine: .modal
            )
            XCTFail("Expected httpStatus")
        } catch let ConvertServiceError.httpStatus(statusCode, body) {
            XCTAssertEqual(statusCode, 404)
            XCTAssertEqual(body, String(data: errorBody, encoding: .utf8))
        } catch {
            XCTFail("Expected httpStatus, got \(error)")
        }

        XCTAssertEqual(temporaryMP3Files(), filesBefore)
    }

    func testConvertRejectsSuccessfulJSONWithoutLeavingMP3File() async throws {
        let jsonBody = Data(#"{"audioUrl":"https://old.example/audio.mp3"}"#.utf8)
        URLProtocolStub.requestHandler = { request in
            try Self.response(
                for: request,
                statusCode: 200,
                contentType: "application/json",
                data: jsonBody
            )
        }

        let service = makeService()
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }
        let filesBefore = temporaryMP3Files()

        do {
            _ = try await service.convert(
                audioURL: uploadURL,
                voiceId: "el-prez",
                engine: .modal
            )
            XCTFail("Expected unexpectedContentType")
        } catch let ConvertServiceError.unexpectedContentType(contentType) {
            XCTAssertEqual(contentType, "application/json")
        } catch {
            XCTFail("Expected unexpectedContentType, got \(error)")
        }

        XCTAssertEqual(temporaryMP3Files(), filesBefore)
    }

    // MARK: - Async job (202) flow

    func testConvert202PollsUntilDoneAndDownloadsAudio() async throws {
        let expectedAudio = Data([0x49, 0x44, 0x33, 0x04, 0x09])
        var statusPolls = 0
        var uploadRequestId: String?
        var followUpRequestIds: [String?] = []
        var followUpDeviceIds: [String?] = []
        URLProtocolStub.requestHandler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/impersonate"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Prefer"), "respond-async")
                uploadRequestId = request.value(forHTTPHeaderField: "X-Request-Id")
                return try Self.accepted(request, jobId: "abc123")
            case ("GET", "/jobs/abc123"):
                followUpRequestIds.append(request.value(forHTTPHeaderField: "X-Request-Id"))
                followUpDeviceIds.append(request.value(forHTTPHeaderField: "X-Device-Id"))
                statusPolls += 1
                let body = statusPolls < 3
                    ? #"{"status":"running"}"#
                    : #"{"status":"done","audioUrl":"https://voice.test/jobs/abc123/audio"}"#
                return try Self.response(for: request, statusCode: 200,
                                         contentType: "application/json", data: Data(body.utf8))
            case ("GET", "/jobs/abc123/audio"):
                followUpRequestIds.append(request.value(forHTTPHeaderField: "X-Request-Id"))
                followUpDeviceIds.append(request.value(forHTTPHeaderField: "X-Device-Id"))
                return try Self.response(for: request, statusCode: 200,
                                         contentType: "audio/mpeg", data: expectedAudio)
            default:
                XCTFail("Unexpected request \(request.httpMethod ?? "?") \(request.url?.absoluteString ?? "?")")
                throw URLError(.badURL)
            }
        }

        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }

        let audioURL = try await makeService().convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        XCTAssertEqual(audioURL.pathExtension, "mp3")
        XCTAssertEqual(try Data(contentsOf: audioURL), expectedAudio)
        XCTAssertEqual(statusPolls, 3)
        // Polls and download carry the upload's telemetry so backend logs correlate.
        XCTAssertEqual(followUpRequestIds.count, 4)
        for id in followUpRequestIds { XCTAssertEqual(id, try XCTUnwrap(uploadRequestId)) }
        for id in followUpDeviceIds { XCTAssertEqual(id, ClientTelemetry.installId) }
    }

    func testConvert202FailedJobSurfacesHTTPStatusFromCode() async throws {
        URLProtocolStub.requestHandler = { request in
            if request.httpMethod == "POST" { return try Self.accepted(request, jobId: "j1") }
            return try Self.response(for: request, statusCode: 200, contentType: "application/json",
                                     data: Data(#"{"status":"failed","code":502,"error":"engine failed"}"#.utf8))
        }

        do {
            _ = try await convertOnce()
            XCTFail("Expected httpStatus")
        } catch let ConvertServiceError.httpStatus(code, body) {
            XCTAssertEqual(code, 502)
            XCTAssertEqual(body, "engine failed")
        } catch {
            XCTFail("Expected httpStatus, got \(error)")
        }
    }

    func testConvert202UnknownJobSurfacesRetryableJobLostNotVoice404() async throws {
        URLProtocolStub.requestHandler = { request in
            if request.httpMethod == "POST" { return try Self.accepted(request, jobId: "gone") }
            return try Self.response(for: request, statusCode: 404, contentType: "application/json",
                                     data: Data(#"{"error":"unknown job"}"#.utf8))
        }

        do {
            _ = try await convertOnce()
            XCTFail("Expected jobLost")
        } catch ConvertServiceError.jobLost {
        } catch {
            XCTFail("Expected jobLost, got \(error)")
        }
    }

    func testConvert202GivesUpWithJobTimedOutWhenJobNeverFinishes() async throws {
        URLProtocolStub.requestHandler = { request in
            if request.httpMethod == "POST" { return try Self.accepted(request, jobId: "slow") }
            return try Self.response(for: request, statusCode: 200, contentType: "application/json",
                                     data: Data(#"{"status":"running"}"#.utf8))
        }

        do {
            _ = try await convertOnce()
            XCTFail("Expected jobTimedOut")
        } catch ConvertServiceError.jobTimedOut {
        } catch {
            XCTFail("Expected jobTimedOut, got \(error)")
        }
    }

    func testConvert202DoneWithNonAudioDownloadIsUnexpectedContentType() async throws {
        URLProtocolStub.requestHandler = { request in
            switch request.url?.path {
            case "/impersonate":
                return try Self.accepted(request, jobId: "j2")
            case "/jobs/j2":
                return try Self.response(for: request, statusCode: 200, contentType: "application/json",
                                         data: Data(#"{"status":"done","audioUrl":"https://voice.test/jobs/j2/audio"}"#.utf8))
            default:
                return try Self.response(for: request, statusCode: 200, contentType: "text/html",
                                         data: Data("<html/>".utf8))
            }
        }

        do {
            _ = try await convertOnce()
            XCTFail("Expected unexpectedContentType")
        } catch let ConvertServiceError.unexpectedContentType(contentType) {
            XCTAssertEqual(contentType, "text/html")
        } catch {
            XCTFail("Expected unexpectedContentType, got \(error)")
        }
    }

    func testConvert202CancellationWhilePollingThrowsCancellationError() async throws {
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }
        // Long timeout: only cancellation can end this convert.
        let service = makeService(polling: .init(defaultInterval: 0.01, maxInterval: 0.01,
                                                 timeout: 60, requestTimeout: 5))
        var task: Task<URL, Error>?
        URLProtocolStub.requestHandler = { request in
            if request.httpMethod == "POST" { return try Self.accepted(request, jobId: "c1") }
            task?.cancel()
            return try Self.response(for: request, statusCode: 200, contentType: "application/json",
                                     data: Data(#"{"status":"running"}"#.utf8))
        }

        task = Task { try await service.convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal) }
        do {
            _ = try await XCTUnwrap(task).value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    private func convertOnce() async throws -> URL {
        let uploadURL = try makeUploadFile()
        defer { try? FileManager.default.removeItem(at: uploadURL) }
        return try await makeService().convert(audioURL: uploadURL, voiceId: "el-prez", engine: .modal)
    }

    private static func accepted(_ request: URLRequest, jobId: String) throws -> (HTTPURLResponse, Data) {
        try response(for: request, statusCode: 202,
                     headers: ["Content-Type": "application/json", "Retry-After": "2"],
                     data: Data(#"{"jobId":"\#(jobId)"}"#.utf8))
    }

    /// Polling is squeezed to milliseconds (maxInterval caps the 202's
    /// `Retry-After: 2`) so job-flow tests finish well under a second.
    private func makeService(
        polling: LiveConvertService.JobPolling = .init(defaultInterval: 0.01, maxInterval: 0.01,
                                                       timeout: 0.2, requestTimeout: 5)
    ) -> LiveConvertService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return LiveConvertService(
            baseURL: URL(string: "https://voice.test")!,
            session: URLSession(configuration: configuration),
            jobPolling: polling
        )
    }

    private func makeUploadFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceMix-upload-\(UUID().uuidString).m4a")
        try Data([0x00, 0x01, 0x02]).write(to: url, options: .atomic)
        return url
    }

    private func temporaryMP3Files() -> Set<URL> {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: temporaryDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        return Set(files.filter {
            $0.lastPathComponent.hasPrefix("voiceMix-") && $0.pathExtension == "mp3"
        })
    }

    private static func response(
        for request: URLRequest,
        statusCode: Int,
        contentType: String,
        data: Data
    ) throws -> (HTTPURLResponse, Data) {
        try response(for: request, statusCode: statusCode, headers: ["Content-Type": contentType], data: data)
    }

    private static func response(
        for request: URLRequest,
        statusCode: Int,
        headers: [String: String],
        data: Data
    ) throws -> (HTTPURLResponse, Data) {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(request.url),
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers
        ))
        return (response, data)
    }
}

private final class URLProtocolStub: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler else {
            XCTFail("URLProtocolStub.requestHandler was not set")
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
