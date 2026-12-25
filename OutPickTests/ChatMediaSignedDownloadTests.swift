import Foundation
import CryptoKit
import XCTest
@testable import OutPick

@MainActor
final class ChatMediaSignedDownloadTests: XCTestCase {
    func testExpiredStorageRangeReissuesOnceForSameOffset() async throws {
        var now = Date()
        let original = resource(expiry: now.addingTimeInterval(900))
        let video = ChatOriginalResource(path: original.path, version: original.version,
                                         maximumBytes: 8, mediaExpiresAt: original.mediaExpiresAt, isVideo: true)
        let repository = MediaURLSpy(now: { now }, expiry: video.mediaExpiresAt!)
        var ranges: [String] = []
        let service = ChatMediaSignedDownloadService(repository: repository, stream: { request in
            ranges.append(request.value(forHTTPHeaderField: "Range")!)
            return ChatStorageStream { continuation in
                if ranges.count == 1 {
                    now.addTimeInterval(61)
                    continuation.yield(.response(HTTPURLResponse(url: request.url!, statusCode: 403,
                        httpVersion: "HTTP/1.1", headerFields: nil)!))
                    continuation.yield(.bytes(Data("<Error><Code>AccessDenied</Code><Message>Request has expired.</Message></Error>".utf8)))
                } else {
                    continuation.yield(.response(HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Range": "bytes 2-3/4", "Content-Type": "video/mp4", "x-goog-generation": "123"])!))
                    continuation.yield(.bytes(Data([3, 4])))
                }
                continuation.finish()
            }
        }, now: { now })
        let chunk = try await service.videoChunk(video, offset: 2, limit: 2)
        XCTAssertEqual(chunk.data, Data([3, 4]))
        XCTAssertEqual(repository.calls, 2)
        XCTAssertEqual(ranges, ["bytes=2-3", "bytes=2-3"])
    }

    func testStorageVideoRefreshesOnlyWhenStartingNewRange() async throws {
        var now = Date()
        let image = resource(expiry: now.addingTimeInterval(900))
        let video = ChatOriginalResource(path: image.path, version: image.version,
                                         maximumBytes: 10, mediaExpiresAt: image.mediaExpiresAt, isVideo: true)
        let repository = MediaURLSpy(now: { now }, expiry: video.mediaExpiresAt!)
        repository.ttl = 300
        var ranges: [String] = []
        let service = ChatMediaSignedDownloadService(repository: repository, stream: { request in
            let range = request.value(forHTTPHeaderField: "Range")!
            ranges.append(range)
            let content = range == "bytes=0-1" ? "bytes 0-1/4" : "bytes 2-3/4"
            return ChatStorageStream { continuation in
                continuation.yield(.response(HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": content, "Content-Type": "video/mp4", "x-goog-generation": "123"])!))
                if ranges.count == 1 { now = now.addingTimeInterval(301) }
                continuation.yield(.bytes(Data([1, 2])))
                continuation.finish()
            }
        }, now: { now })
        let first = try await service.videoChunk(video, offset: 0, limit: 2)
        XCTAssertEqual(first.size, 4)
        XCTAssertEqual(repository.calls, 1)
        let second = try await service.videoChunk(video, offset: 2, limit: 2)
        XCTAssertEqual(second.data, first.data)
        XCTAssertEqual(repository.calls, 2)
        XCTAssertEqual(ranges, ["bytes=0-1", "bytes=2-3"])
    }

    func testStorageRangeRejectsWrongGenerationAndLateBytes() async throws {
        let image = resource(expiry: Date().addingTimeInterval(600))
        let video = ChatOriginalResource(path: image.path, version: image.version,
                                         maximumBytes: 10, mediaExpiresAt: image.mediaExpiresAt, isVideo: true)
        let repository = MediaURLSpy(now: Date.init, expiry: video.mediaExpiresAt!)
        var generation = "124"
        var invalidate: (() -> Void)?
        let service = ChatMediaSignedDownloadService(repository: repository, stream: { request in
            ChatStorageStream { continuation in
                continuation.yield(.response(HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes 0-1/4", "Content-Type": "video/mp4",
                                   "x-goog-generation": generation])!))
                invalidate?()
                continuation.yield(.bytes(Data([1, 2])))
                continuation.finish()
            }
        })
        do { _ = try await service.videoChunk(video, offset: 0, limit: 2); XCTFail("다른 세대 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .invalidResponse) }
        generation = "123"
        invalidate = { service.invalidateSession() }
        defer { invalidate = nil }
        do { _ = try await service.videoChunk(video, offset: 0, limit: 2); XCTFail("종료 후 수신 허용") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testThumbnailStreamRetriesOnlyUnfinishedPhotos() async throws {
        let now = Date()
        let expiry = now.addingTimeInterval(600)
        let repository = MediaURLSpy(now: { now }, expiry: expiry)
        let first = Data([1, 2])
        let second = Data([3, 4])
        func entry(_ id: String, _ offset: Int, _ data: Data) -> ChatThumbnailEntry {
            .init(attachmentID: id, generation: "123", range: offset..<(offset + data.count),
                  sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        repository.bundle = [entry("a", 0, first), entry("b", 2, second)]
        var ranges: [String] = []
        let service = ChatMediaSignedDownloadService(repository: repository, stream: { request in
            let range = request.value(forHTTPHeaderField: "Range")!
            ranges.append(range)
            return ChatStorageStream { continuation in
                let content = range == "bytes=0-3" ? "bytes 0-3/4" : "bytes 2-3/4"
                continuation.yield(.response(HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": content, "Content-Type": "application/octet-stream",
                                   "x-goog-generation": "123"])!))
                if ranges.count == 1 {
                    continuation.yield(.bytes(first + Data([3])))
                    continuation.finish(throwing: ChatVideoPlaybackError.temporarilyUnavailable)
                } else {
                    continuation.yield(.bytes(second))
                    continuation.finish()
                }
            }
        }, now: { now })
        let paths = ["a", "b"].map { "rooms/r/messages/m/attachments/\($0)/thumbnail" }
        for path in paths { service.register(.init(path: path, version: "123", mediaExpiresAt: expiry)) }
        let tasks = paths.map { path in Task { try await service.data(path: path, maxBytes: 4) } }
        let a = try await tasks[0].value
        let b = try await tasks[1].value
        XCTAssertEqual([a, b], [first, second])
        XCTAssertEqual(ranges, ["bytes=0-3", "bytes=2-3"])
        XCTAssertEqual(repository.requests, [["a", "b"], ["b"]])
    }

    func testAuthenticatedReadDownloadsOneImageAndAssemblesVideoRanges() async throws {
        var ranges: [String] = []
        let client = readClient { request in
            XCTAssertEqual(request.url?.path, "/chat/media")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer id")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Firebase-AppCheck"), "app")
            XCTAssertFalse(request.url!.absoluteString.contains("Bearer"))
            let range = request.value(forHTTPHeaderField: "Range")
            ranges.append(range ?? "image")
            switch range {
            case nil: return try self.mediaResponse(request, bytes: [1, 2, 3, 4, 5])
            case "bytes=0-1": return try self.mediaResponse(request, bytes: [1, 2], range: "bytes 0-1/5")
            case "bytes=2-3": return try self.mediaResponse(request, bytes: [3, 4], range: "bytes 2-3/5")
            case "bytes=4-5": return try self.mediaResponse(request, bytes: [5], range: "bytes 4-4/5")
            default: throw ChatVideoPlaybackError.invalidResponse
            }
        }
        let service = ChatMediaSignedDownloadService(readClient: client)
        let image = resource(expiry: Date().addingTimeInterval(600))
        let video = ChatOriginalResource(path: image.path, version: image.version,
            maximumBytes: 10, mediaExpiresAt: image.mediaExpiresAt, isVideo: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for resource in [image, video] {
            try await service.file(resource: resource, maxBytes: 10, to: file)
            XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3, 4, 5]))
            try FileManager.default.removeItem(at: file)
        }
        XCTAssertEqual(ranges, ["image", "bytes=0-1", "bytes=2-3", "bytes=4-5"])
    }

    func testAuthenticatedReadRejectsInvalidRangeAndLateFile() async throws {
        let image = resource(expiry: Date().addingTimeInterval(600))
        let video = ChatOriginalResource(path: image.path, version: image.version,
            maximumBytes: 10, mediaExpiresAt: image.mediaExpiresAt, isVideo: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let invalid = readClient { request in
            try self.mediaResponse(request, bytes: [1, 2], range: "bytes 2-3/5")
        }
        do {
            try await invalid.file(video, to: file)
            XCTFail("잘못된 영상 구간을 저장했습니다.")
        } catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .invalidResponse) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        var lateFile: URL?
        var invalidate: (() -> Void)?
        let client = readClient { request in
            let response = try self.mediaResponse(request, bytes: [1, 2, 3, 4, 5])
            lateFile = response.0
            invalidate?()
            return response
        }
        let service = ChatMediaSignedDownloadService(readClient: client)
        invalidate = { service.invalidateSession() }
        defer { invalidate = nil }
        do {
            try await service.file(resource: image, maxBytes: 10, to: file)
            XCTFail("종료된 세션에 파일을 반환했습니다.")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(lateFile).path))
    }

    private func readClient(_ download: @escaping (URLRequest) async throws -> (URL, HTTPURLResponse)) -> ChatMediaReadClient {
        ChatMediaReadClient(configuration: .init(origin: URL(string: "https://media.invalid")!, rangeBytes: 2),
            credentials: { .init(uid: "user", operationID: "A", idToken: "id", appCheck: "app") },
            download: download)
    }

    private func mediaResponse(_ request: URLRequest, bytes: [UInt8], range: String? = nil) throws -> (URL, HTTPURLResponse) {
        var headers = ["X-OutPick-Generation": "123", "X-OutPick-Size": "5",
                       "Content-Type": range == nil ? "image/jpeg" : "video/mp4"]
        headers["Content-Range"] = range
        let response = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: range == nil ? 200 : 206,
            httpVersion: "HTTP/1.1", headerFields: headers))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: file)
        return (file, response)
    }

    func testTicketRejectsExtendedExpiryAndDeletedResource() async throws {
        let now = Date()
        let resource = resource(expiry: now.addingTimeInterval(7200))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        repository.ttl = 61
        let service = ChatMediaSignedDownloadService(repository: repository, now: { now })
        do { _ = try await service.ticket(for: resource); XCTFail("사진 주소 60초 상한 초과 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .invalidResponse) }
        repository.ttl = 60
        let altered = ChatOriginalResource(path: resource.path, version: "123", mediaExpiresAt: now.addingTimeInterval(7100))
        do { _ = try await service.ticket(for: altered); XCTFail("미디어 기한 불일치 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .invalidResponse) }
        _ = try await service.ticket(for: resource)
        let calls = repository.calls
        service.remove(path: resource.path)
        do { _ = try await service.ticket(for: resource); XCTFail("삭제된 리소스 재발급") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .unavailable) }
        XCTAssertEqual(repository.calls, calls)
    }

    func testInvalidatedSessionDiscardsInFlightHTTPFile() async throws {
        let now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        let http = MediaHTTPSpy()
        let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
        http.onDownload = { _ in
            service.invalidateSession()
            XCTAssertTrue(Task.isCancelled)
            return 200
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("종료된 세션에 파일 반환") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    private func resource(expiry: Date) -> ChatOriginalResource {
        ChatOriginalResource(path: "gs://ready/rooms/room/messages/message/attachments/attachment/display",
            version: "123", mediaExpiresAt: expiry)
    }

    func testRequestUsesOnlyIdentifiersAndVariant() async throws {
        let now = Date()
        let transport = MediaURLTransport(response: ["url": "https://signed.invalid/media", "generation": "123",
            "urlExpiresAt": now.addingTimeInterval(60).timeIntervalSince1970,
            "mediaExpiresAt": now.addingTimeInterval(600).timeIntervalSince1970])
        let request = try ChatMediaURLRequest(path: "gs://ready/rooms/room/messages/message/attachments/attachment/thumbnail")
        _ = try await CloudFunctionsChatMediaURLRepository(transport: transport).issue(request)
        XCTAssertEqual(transport.name, "issueChatMediaURL")
        XCTAssertEqual(transport.data as? [String: String], ["roomID": "room", "messageID": "message", "attachmentID": "attachment", "variant": "thumbnail"])
        XCTAssertThrowsError(try ChatMediaURLRequest(path: "https://arbitrary.invalid/image"))
    }

    func testConcurrentRequestsShareTicketAndAccountInvalidationRejectsLateResponse() async throws {
        let now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        repository.delayed = true
        let service = ChatMediaSignedDownloadService(repository: repository, now: { now })
        let first = Task { try await service.ticket(for: resource) }
        let second = Task { try await service.ticket(for: resource) }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(repository.calls, 1)
        service.invalidateSession()
        repository.finish()
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("종료된 세션에 늦은 URL 반환") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
    }

    func testCachedTicketIsReusedAndGenerationMismatchIsRejected() async throws {
        let now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        let service = ChatMediaSignedDownloadService(repository: repository, now: { now })
        _ = try await service.ticket(for: resource)
        _ = try await service.ticket(for: resource)
        XCTAssertEqual(repository.calls, 1)
        let wrong = ChatOriginalResource(path: resource.path, version: "456", mediaExpiresAt: resource.mediaExpiresAt)
        do { _ = try await service.ticket(for: wrong); XCTFail("다른 generation 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .invalidResponse) }
    }

    func testExpiredURLDownloadRenewsOnceAndPreservesResourceExpiry() async throws {
        for status in [400, 403] {
            var now = Date()
            let resource = resource(expiry: now.addingTimeInterval(600))
            let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
            repository.ttl = 1
            let http = MediaHTTPSpy()
            http.body = { count in count == 1 ? Data((status == 400
                ? "<Error><Code>ExpiredToken</Code><Message>Invalid argument.</Message></Error>"
                : "<Error><Code>AccessDenied</Code><Message>Request has expired.</Message></Error>").utf8) : Data([1, 2, 3]) }
            http.onDownload = { count in now = now.addingTimeInterval(2); return count == 1 ? status : 200 }
            let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            try await service.file(resource: resource, maxBytes: 100, to: destination)
            XCTAssertEqual(repository.calls, 2); XCTAssertEqual(http.calls, 2)
            XCTAssertEqual(try Data(contentsOf: destination), Data([1, 2, 3]))
            XCTAssertEqual(repository.expiry, resource.mediaExpiresAt)
            XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testNonExpiryErrorsDoNotRenewEvenAfterURLDeadline() async throws {
        for (status, body) in [
            (400, "<Error><Code>InvalidArgument</Code><Message>Request has expired.</Message></Error>"),
            (403, "<Error><Code>AccessDenied</Code><Message>Access denied.</Message></Error>"),
            (400, "<Error><Code>ExpiredToken</Code>"),
            (500, "<Error><Code>ExpiredToken</Code></Error>")
        ] {
            var now = Date()
            let resource = resource(expiry: now.addingTimeInterval(600))
            let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
            repository.ttl = 1
            let http = MediaHTTPSpy()
            http.body = { _ in Data(body.utf8) }
            http.onDownload = { _ in now = now.addingTimeInterval(2); return status }
            let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("만료 외 오류 허용") }
            catch {
                XCTAssertEqual(error as? ChatVideoPlaybackError, status == 403 ? .permissionDenied : .temporarilyUnavailable)
            }
            XCTAssertEqual(repository.calls, 1); XCTAssertEqual(http.calls, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    func testExpiredTokenDoesNotRenewBeforeLocalURLDeadline() async throws {
        let now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        let http = MediaHTTPSpy()
        http.body = { _ in Data("<Error><Code>ExpiredToken</Code></Error>".utf8) }
        http.onDownload = { _ in 400 }
        let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("기한 전 재발급 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .temporarilyUnavailable) }
        XCTAssertEqual(repository.calls, 1); XCTAssertEqual(http.calls, 1)
        XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testPermissionFailureDoesNotRenewAndExpiryDuringDownloadDiscardsFile() async throws {
        var now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        let http = MediaHTTPSpy()
        http.onDownload = { _ in 403 }
        let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("권한 실패 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .permissionDenied) }
        XCTAssertEqual(repository.calls, 1); XCTAssertEqual(http.calls, 1)
        http.onDownload = { _ in now = resource.mediaExpiresAt!; return 200 }
        do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("만료 파일 반환") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .expired) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSecondExpiredURLFailureStopsAtTwoDownloads() async throws {
        var now = Date()
        let resource = resource(expiry: now.addingTimeInterval(600))
        let repository = MediaURLSpy(now: { now }, expiry: resource.mediaExpiresAt!)
        repository.ttl = 1
        let http = MediaHTTPSpy()
        http.body = { _ in Data("<Error><Code>ExpiredToken</Code></Error>".utf8) }
        http.onDownload = { _ in now = now.addingTimeInterval(2); return 400 }
        let service = ChatMediaSignedDownloadService(repository: repository, http: http, now: { now })
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do { try await service.file(resource: resource, maxBytes: 100, to: destination); XCTFail("두 번째 실패 허용") }
        catch { XCTAssertEqual(error as? ChatVideoPlaybackError, .temporarilyUnavailable) }
        XCTAssertEqual(repository.calls, 2); XCTAssertEqual(http.calls, 2)
        XCTAssertTrue(http.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }
}

@MainActor
private final class MediaURLSpy: ChatMediaURLRepository {
    var bundle: [ChatThumbnailEntry] = []
    var requests: [[String]] = []
    func issueThumbnails(_ requests: [ChatMediaURLRequest]) async throws -> ChatThumbnailResponse {
        self.requests.append(requests.map(\.attachmentID))
        let ticket = try await issue(requests[0])
        return .bundle(ticket, size: 4, entries: bundle.filter { entry in
            requests.contains { $0.attachmentID == entry.attachmentID }
        })
    }
    let now: () -> Date
    let expiry: Date
    var ttl: TimeInterval = 60
    var calls = 0
    var delayed = false
    var continuation: CheckedContinuation<Void, Never>?
    init(now: @escaping () -> Date, expiry: Date) { self.now = now; self.expiry = expiry }
    func issue(_ request: ChatMediaURLRequest) async throws -> ChatMediaURLTicket {
        calls += 1
        if delayed { await withCheckedContinuation { continuation = $0 } }
        return ChatMediaURLTicket(url: URL(string: "https://signed.invalid/media")!,
            urlExpiresAt: now().addingTimeInterval(ttl), mediaExpiresAt: expiry, generation: "123")
    }
    func finish() { let pending = continuation; continuation = nil; pending?.resume() }
}

private final class MediaHTTPSpy: ChatMediaHTTPDownloading, @unchecked Sendable {
    @MainActor var calls = 0
    @MainActor var files: [URL] = []
    @MainActor var onDownload: (Int) -> Int = { _ in 200 }
    @MainActor var body: (Int) -> Data = { _ in Data([1, 2, 3]) }
    func download(_ url: URL) async throws -> (URL, Int) {
        try await MainActor.run {
            calls += 1
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try body(calls).write(to: file); files.append(file)
            return (file, onDownload(calls))
        }
    }
}

private final class MediaURLTransport: CloudFunctionsTransporting {
    let response: [String: Any]
    var name: String?
    var data: [String: Any] = [:]
    init(response: [String: Any]) { self.response = response }
    func call(_ name: String, data: [String: Any]) async throws -> [String: Any] {
        self.name = name; self.data = data; return response
    }
}
