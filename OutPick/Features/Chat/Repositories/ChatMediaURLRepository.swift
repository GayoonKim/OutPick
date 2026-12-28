import Foundation
import FirebaseFunctions

struct ChatMediaURLRequest: Hashable, Sendable {
    let roomID: String
    let messageID: String
    let attachmentID: String
    let variant: String

    init(path: String) throws {
        let value: String
        if path.hasPrefix("gs://"), let url = URL(string: path), url.host != nil {
            value = String(url.path.dropFirst())
        } else { value = path }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 7, parts[0] == "rooms", parts[2] == "messages", parts[4] == "attachments",
              !parts[1].isEmpty, !parts[3].isEmpty, !parts[5].isEmpty,
              ["display", "thumbnail"].contains(parts[6]) else { throw ChatVideoPlaybackError.invalidResponse }
        roomID = parts[1]; messageID = parts[3]; attachmentID = parts[5]
        variant = parts[6] == "display" ? "original" : "thumbnail"
    }
}

struct ChatMediaURLTicket: Sendable, Equatable {
    let url: URL
    let urlExpiresAt: Date
    let mediaExpiresAt: Date
    let generation: String
    let signedDuration: TimeInterval

    init(url: URL, urlExpiresAt: Date, mediaExpiresAt: Date, generation: String, signedDuration: TimeInterval) {
        self.url = url
        self.urlExpiresAt = urlExpiresAt
        self.mediaExpiresAt = mediaExpiresAt
        self.generation = generation
        self.signedDuration = signedDuration
    }

    init(_ decoder: CloudFunctionResponseDecoder) throws {
        let generation = try decoder.string("generation")
        guard let url = URL(string: try decoder.string("url")), url.scheme == "https", url.host != nil,
              let expires = decoder.optionalDate("urlExpiresAt"), let mediaExpires = decoder.optionalDate("mediaExpiresAt"),
              expires <= mediaExpires, generation.allSatisfy(\.isNumber) else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        // 서명 기간은 기기 시각과 독립적으로 검사하고 서버가 반환한 만료 시각과 대조한다.
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let dates = fields.filter { $0.name == "X-Goog-Date" }
        let durations = fields.filter { $0.name == "X-Goog-Expires" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
        guard dates.count == 1, let dateText = dates.first?.value,
              let start = formatter.date(from: dateText), formatter.string(from: start) == dateText,
              durations.count == 1, let durationText = durations.first?.value,
              let seconds = Int(durationText), (1...300).contains(seconds), String(seconds) == durationText,
              start.addingTimeInterval(TimeInterval(seconds)) == expires else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        self.init(url: url, urlExpiresAt: expires, mediaExpiresAt: mediaExpires, generation: generation,
                  signedDuration: TimeInterval(seconds))
    }

    func validateLifetime(isVideo: Bool) throws {
        guard signedDuration > 0, signedDuration <= (isVideo ? 300 : 60), urlExpiresAt <= mediaExpiresAt else {
            throw ChatVideoPlaybackError.invalidResponse
        }
    }
}

protocol ChatMediaURLRepository {
    func issue(_ request: ChatMediaURLRequest) async throws -> ChatMediaURLTicket
    func issueThumbnails(_ requests: [ChatMediaURLRequest]) async throws -> ChatThumbnailResponse
}

extension ChatMediaURLRepository {
    func issueThumbnails(_ requests: [ChatMediaURLRequest]) async throws -> ChatThumbnailResponse {
        var files: [String: ChatMediaURLTicket] = [:]
        for request in requests { files[request.attachmentID] = try await issue(request) }
        return .files(files)
    }
}

final class CloudFunctionsChatMediaURLRepository: ChatMediaURLRepository {
    private let transport: any CloudFunctionsTransporting
    init(transport: any CloudFunctionsTransporting = FirebaseCloudFunctionsTransport()) { self.transport = transport }

    func issue(_ request: ChatMediaURLRequest) async throws -> ChatMediaURLTicket {
        let response = try await call([
            "roomID": request.roomID, "messageID": request.messageID,
            "attachmentID": request.attachmentID, "variant": request.variant
        ])
        return try ChatMediaURLTicket(response)
    }

    func issueThumbnails(_ requests: [ChatMediaURLRequest]) async throws -> ChatThumbnailResponse {
        guard let first = requests.first, requests.count <= 30, Set(requests).count == requests.count,
              requests.allSatisfy({ $0.roomID == first.roomID && $0.messageID == first.messageID && $0.variant == "thumbnail" }) else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        let response = try await call([
            "roomID": first.roomID, "messageID": first.messageID,
            "attachmentIDs": requests.map(\.attachmentID), "variant": "thumbnail"
        ])
        return try ChatThumbnailResponse(response, requested: Set(requests.map(\.attachmentID)))
    }

    private func call(_ input: [String: Any]) async throws -> CloudFunctionResponseDecoder {
        let handleReplacement = await LoginManager.shared.mediaSessionReplacementHandler()
        do {
            return CloudFunctionResponseDecoder(dictionary: try await transport.call("issueChatMediaURL", data: input))
        } catch let error as ChatVideoPlaybackError { throw error }
        catch {
            let failure = error as NSError
            let details = failure.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            if details?["reason"] as? String == "device_session_replaced" {
                await handleReplacement()
                throw CancellationError()
            }
            if details?["errorCode"] as? String == "VIDEO_OBJECT_VERSION_MISMATCH" {
                throw ChatVideoPlaybackError.invalidResponse
            }
            if details?["errorCode"] as? String == "MEDIA_EXPIRED" { throw ChatVideoPlaybackError.expired }
            if failure.domain == FunctionsErrorDomain {
                switch FunctionsErrorCode(rawValue: failure.code) {
                case .permissionDenied, .unauthenticated: throw ChatVideoPlaybackError.permissionDenied
                case .notFound: throw ChatVideoPlaybackError.unavailable
                default: break
                }
            }
            // SDK 오류에 포함될 수 있는 서명 URL을 외부로 전달하지 않는다.
            throw ChatVideoPlaybackError.temporarilyUnavailable
        }
    }
}

protocol ChatMediaHTTPDownloading: Sendable {
    func download(_ url: URL) async throws -> (URL, Int)
    func download(_ ticket: ChatMediaURLTicket) async throws -> (URL, Int)
}

extension ChatMediaHTTPDownloading {
    func download(_ ticket: ChatMediaURLTicket) async throws -> (URL, Int) {
        try await download(ticket.url)
    }
}

/// 서버 본문은 보관하지 않고 허용된 만료 오류만 고정된 값으로 분류한다.
enum ChatMediaHTTPErrorKind: String, Sendable {
    case expiredToken, expiredRequest, other

    func isExpiry(status: Int) -> Bool {
        switch self {
        case .expiredToken: return status == 400
        case .expiredRequest: return status == 403
        case .other: return false
        }
    }

    static func classify(status: Int, file: URL) -> Self {
        guard status == 400 || status == 403,
              let handle = try? FileHandle(forReadingFrom: file) else { return .other }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65537) else { return .other }
        return classify(status: status, data: data)
    }

    static func classify(status: Int, data: Data) -> Self {
        guard !data.isEmpty, data.count <= 65536,
              let text = String(data: data, encoding: .utf8),
              !text.uppercased().contains("<!DOCTYPE"), !text.uppercased().contains("<!ENTITY") else { return .other }
        let delegate = ChatMediaHTTPErrorXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), delegate.isValid else { return .other }
        if status == 400, delegate.code == "ExpiredToken" { return .expiredToken }
        if status == 403, delegate.code == "AccessDenied",
           ["request has expired", "request has expired."].contains(delegate.message.lowercased()) {
            return .expiredRequest
        }
        return .other
    }
}

private final class ChatMediaHTTPErrorXML: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private var codeCount = 0
    private var messageCount = 0
    private var valid = true
    private(set) var code = ""
    private(set) var message = ""
    var isValid: Bool { valid && path.isEmpty && codeCount == 1 && !code.isEmpty }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        path.append(elementName)
        if path.count == 1 && elementName != "Error" { valid = false; parser.abortParsing() }
        if path == ["Error", "Code"] { codeCount += 1 }
        if path == ["Error", "Message"] { messageCount += 1 }
        if codeCount > 1 || messageCount > 1 ||
            (path.count > 2 && ["Code", "Message"].contains(path[1])) {
            valid = false; parser.abortParsing()
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path == ["Error", "Code"] { code += string }
        if path == ["Error", "Message"] { message += string }
        if code.count > 256 || message.count > 256 { valid = false; parser.abortParsing() }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if path == ["Error", "Code"] { code = code.trimmingCharacters(in: .whitespacesAndNewlines) }
        if path == ["Error", "Message"] { message = message.trimmingCharacters(in: .whitespacesAndNewlines) }
        path.removeLast()
    }
}

struct ChatMediaHTTPDownloader: ChatMediaHTTPDownloading {
    func download(_ url: URL) async throws -> (URL, Int) {
        try await download(url, generation: nil)
    }

    func download(_ ticket: ChatMediaURLTicket) async throws -> (URL, Int) {
        try await download(ticket.url, generation: ticket.generation)
    }

    private func download(_ url: URL, generation: String?) async throws -> (URL, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (file, response) = try await session.download(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            guard let http = response as? HTTPURLResponse, http.url == url else {
                try? FileManager.default.removeItem(at: file)
                throw ChatVideoPlaybackError.invalidResponse
            }
            if http.statusCode == 200, let generation {
                let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard http.value(forHTTPHeaderField: "x-goog-generation") == generation,
                      http.mimeType?.hasPrefix("image/") == true,
                      let size, size > 0, Int64(size) == http.expectedContentLength else {
                    try? FileManager.default.removeItem(at: file)
                    throw ChatVideoPlaybackError.invalidResponse
                }
            }
            return (file, http.statusCode)
        } catch is CancellationError { throw CancellationError() }
        catch let error as ChatVideoPlaybackError { throw error }
        catch { throw ChatVideoPlaybackError.temporarilyUnavailable }
    }
}

/// URL은 이 계정의 Container 메모리에만 보관한다.
@MainActor
final class ChatMediaSignedDownloadService: ChatVideoChunkReading {
#if DEBUG
    var httpQA: ChatSignedURLHTTPQA?
    var boundaryQA: ChatMediaBoundaryQA?
#endif
    let repository: any ChatMediaURLRepository
    private let http: any ChatMediaHTTPDownloading
    let stream: (URLRequest) -> ChatStorageStream
    private lazy var thumbnails = ChatThumbnailDownloads(service: self)
    private var videoReads: [UUID: (roomID: String, task: Task<ChatVideoChunk, Error>)] = [:]
    private var videoRequests = Set<ChatMediaURLRequest>()
    private let canPlayVideo: (String) -> Bool
    let now: () -> Date
    private var tickets: [ChatMediaURLRequest: ChatMediaURLTicket] = [:]
    private var flights: [ChatMediaURLRequest: (UUID, Task<ChatMediaURLTicket, Error>)] = [:]
    private var downloads: [UUID: Task<(URL, Int), Error>] = [:]
    private var resources: [String: ChatOriginalResource] = [:]
    private var removedPaths = Set<String>()
    private var confirmedVersions: [String: String] = [:]
    private var expiryTimer: Timer?
    private var valid = true
    nonisolated let validity = ChatOriginalValidity()

    init(repository: any ChatMediaURLRepository = CloudFunctionsChatMediaURLRepository(),
         http: any ChatMediaHTTPDownloading = ChatMediaHTTPDownloader(),
         stream: @escaping (URLRequest) -> ChatStorageStream = ChatStorageRange.stream,
         now: @escaping () -> Date = Date.init,
         canPlayVideo: @escaping (String) -> Bool = { _ in true }) {
        self.repository = repository; self.http = http; self.now = now
        self.stream = stream
        self.canPlayVideo = canPlayVideo
    }

    func register(_ resource: ChatOriginalResource, cachePath: String? = nil) {
        guard valid, !removedPaths.contains(resource.path) else { return }
        if let version = confirmedVersions[resource.path], version != resource.version { return }
        if let previous = resources[resource.path], previous.version != resource.version {
            thumbnails.remove(resource.path)
            if let request = try? ChatMediaURLRequest(path: resource.path) {
                tickets.removeValue(forKey: request)
                flights.removeValue(forKey: request)?.1.cancel()
            }
            resources = resources.filter { $0.value.path != resource.path }
        }
        resources[resource.path] = resource
        if let cachePath { resources[cachePath] = resource }
    }
    func confirmVisible(_ resource: ChatOriginalResource) {
        guard !Task.isCancelled, valid, let expiry = resource.mediaExpiresAt, expiry > now(),
              !resource.version.isEmpty else { return }
        removedPaths.remove(resource.path)
        confirmedVersions[resource.path] = resource.version
        register(resource)
    }

    func invalidateSession() {
        validity.invalidate()
#if DEBUG
        httpQA?.invalidate()
        boundaryQA?.event("sessionInvalidated")
#endif
        valid = false; tickets.removeAll(); resources.removeAll(); expiryTimer?.invalidate()
        flights.values.forEach { $0.1.cancel() }; flights.removeAll()
        downloads.values.forEach { $0.cancel() }
        downloads.removeAll()
        thumbnails.cancelAll()
        videoReads.values.forEach { $0.task.cancel() }
        videoReads.removeAll()
        videoRequests.removeAll()
    }

    func stopRoomVideos(roomID: String) {
        for read in videoReads.values where read.roomID == roomID { read.task.cancel() }
        for request in videoRequests where request.roomID == roomID {
            tickets[request] = nil
            flights.removeValue(forKey: request)?.1.cancel()
        }
        videoRequests = videoRequests.filter { $0.roomID != roomID }
        scheduleExpiry()
    }

    func remove(path: String) {
#if DEBUG
        httpQA?.remove(path: path)
#endif
        removedPaths.insert(path)
        resources = resources.filter { $0.value.path != path }
        thumbnails.remove(path)
        guard let request = try? ChatMediaURLRequest(path: path) else { return }
        tickets[request] = nil; flights.removeValue(forKey: request)?.1.cancel()
    }
    func validate(_ resource: ChatOriginalResource) throws {
        try Task.checkCancellation()
        guard valid else { throw CancellationError() }
        if resource.isVideo {
            let request = try ChatMediaURLRequest(path: resource.path)
            guard request.variant == "original", canPlayVideo(request.roomID) else { throw CancellationError() }
        }
        guard !removedPaths.contains(resource.path) else { throw ChatVideoPlaybackError.unavailable }
        if let version = confirmedVersions[resource.path], version != resource.version {
            throw ChatVideoPlaybackError.unavailable
        }
        if let current = resources[resource.path], current.version != resource.version {
            throw ChatVideoPlaybackError.unavailable
        }
        guard let expiry = resource.mediaExpiresAt, expiry > now() else { throw ChatVideoPlaybackError.expired }
        guard !resource.version.isEmpty else { throw ChatVideoPlaybackError.invalidResponse }
    }
    func ticket(for resource: ChatOriginalResource, forceRefresh: Bool = false) async throws -> ChatMediaURLTicket {
        try validate(resource)
        let request = try ChatMediaURLRequest(path: resource.path)
        if resource.isVideo { videoRequests.insert(request) }
        prune()
        let ticket: ChatMediaURLTicket
        var currentFlight = true
        if !forceRefresh, let cached = tickets[request], cached.urlExpiresAt.timeIntervalSince(now()) >= 5 {
            ticket = cached
        }
        else {
            let flight: (UUID, Task<ChatMediaURLTicket, Error>)
            if let existing = flights[request] { flight = existing }
            else {
                flight = (UUID(), Task {
                    let response = try await repository.issue(request)
#if DEBUG
                    if let boundaryQA, boundaryQA.matches(resource) {
                        try await boundaryQA.issued(request, ticket: response)
                    }
#endif
                    return response
                }); flights[request] = flight
            }
            do { ticket = try await flight.1.value }
            catch { if flights[request]?.0 == flight.0 { flights[request] = nil }; throw error }
            currentFlight = flights[request]?.0 == flight.0 || tickets[request] == ticket
            if flights[request]?.0 == flight.0 { flights[request] = nil }
        }
        do {
            try validate(resource)
            guard currentFlight else { throw CancellationError() }
        }
        catch {
#if DEBUG
            if let boundaryQA, boundaryQA.matches(resource) {
                boundaryQA.event("ticketRejected", details: "sessionValid=\(valid) cancelled=\(Task.isCancelled)")
            }
#endif
            throw error
        }
        try ticket.validateLifetime(isVideo: resource.isVideo)
        guard ticket.generation == resource.version,
              abs(ticket.mediaExpiresAt.timeIntervalSince(resource.mediaExpiresAt!)) < 0.001 else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        tickets[request] = ticket
        scheduleExpiry()
#if DEBUG
        httpQA?.observe(resource: resource, ticket: ticket)
#endif
        return ticket
    }
    private func prune() { tickets = tickets.filter { $0.value.urlExpiresAt > now() && $0.value.mediaExpiresAt > now() } }
    private func scheduleExpiry() {
        expiryTimer?.invalidate(); expiryTimer = nil
        guard valid, let expiry = tickets.values.map(\.urlExpiresAt).min() else { return }
        expiryTimer = Timer.scheduledTimer(withTimeInterval: max(0.01, expiry.timeIntervalSince(now())), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.prune(); self?.scheduleExpiry() }
        }
        if let expiryTimer { RunLoop.main.add(expiryTimer, forMode: .common) }
    }
    func file(path: String, maxBytes: Int, to destination: URL) async throws {
        guard let resource = resources[path] else { throw ChatVideoPlaybackError.invalidResponse }
        try await file(resource: resource, maxBytes: maxBytes, to: destination)
    }
    func file(resource: ChatOriginalResource, maxBytes: Int, to destination: URL) async throws {
        if resource.isVideo {
            guard resource.maximumBytes <= maxBytes else { throw ImageCachePipelineError.imageTooLarge }
            try await saveVideo(resource, to: destination) { try self.validate(resource) }
            return
        }
        let request = try ChatMediaURLRequest(path: resource.path)
        if request.variant == "thumbnail" {
            try validate(resource)
            let bytes = try await thumbnails.download(request, resource: resource)
            try validate(resource)
            guard bytes.count <= maxBytes else { throw ImageCachePipelineError.imageTooLarge }
            try bytes.write(to: destination, options: .atomic)
            return
        }
        try await downloadSingle(resource, maxBytes: maxBytes, to: destination)
    }

    func downloadThumbnail(_ resource: ChatOriginalResource, ticket: ChatMediaURLTicket, allowRenewal: Bool = true) async throws -> Data {
        try validate(resource)
        try ticket.validateLifetime(isVideo: false)
        guard ticket.generation == resource.version,
              abs(ticket.mediaExpiresAt.timeIntervalSince(resource.mediaExpiresAt!)) < 0.001 else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        let request = try ChatMediaURLRequest(path: resource.path)
        if ticket.urlExpiresAt > now() { tickets[request] = ticket }
        scheduleExpiry()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await downloadSingle(resource, maxBytes: 4 * 1024 * 1024, to: file, initialTicket: ticket, allowRenewal: allowRenewal)
        return try Data(contentsOf: file)
    }

    private func downloadSingle(_ resource: ChatOriginalResource, maxBytes: Int, to destination: URL,
                                initialTicket: ChatMediaURLTicket? = nil, allowRenewal: Bool = true) async throws {
        for attempt in 0..<2 {
            let ticket: ChatMediaURLTicket
            if attempt == 0, let initialTicket {
                ticket = initialTicket
            } else {
                ticket = try await self.ticket(for: resource, forceRefresh: attempt > 0)
            }
#if DEBUG
            try await boundaryQA?.beforeDownload(resource, ticket: ticket, attempt: attempt)
#endif
            try validate(resource)
            let id = UUID()
            let download = Task { [http] in
                try Task.checkCancellation()
                return try await http.download(ticket)
            }
            downloads[id] = download
            defer { downloads[id] = nil }
            let (temporary, status) = try await withTaskCancellationHandler {
                try await download.value
            } onCancel: {
                download.cancel()
            }
            defer {
                try? FileManager.default.removeItem(at: temporary)
#if DEBUG
                if let boundaryQA, boundaryQA.matches(resource) {
                    boundaryQA.event("temporaryCleaned", details: "attempt=\(attempt) absent=\(!FileManager.default.fileExists(atPath: temporary.path))")
                }
#endif
            }
#if DEBUG
            try await boundaryQA?.received(resource, file: temporary, status: status, attempt: attempt)
#endif
            do { try validate(resource) }
            catch {
#if DEBUG
                if let boundaryQA, boundaryQA.matches(resource) {
                    boundaryQA.event("fileRejected", details: "sessionValid=\(valid) cancelled=\(Task.isCancelled)")
                }
#endif
                throw error
            }
            if ChatMediaHTTPErrorKind.classify(status: status, file: temporary).isExpiry(status: status) {
                guard attempt == 0, allowRenewal else { throw ChatVideoPlaybackError.temporarilyUnavailable }
#if DEBUG
                if let boundaryQA, boundaryQA.matches(resource) { boundaryQA.event("renewing") }
#endif
                continue
            }
            if status == 401 || status == 403 { throw ChatVideoPlaybackError.permissionDenied }
            if status == 404 || status == 410 { throw ChatVideoPlaybackError.unavailable }
            guard status == 200 else { throw ChatVideoPlaybackError.temporarilyUnavailable }
            let bytes = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard bytes > 0, bytes <= maxBytes else { throw ImageCachePipelineError.imageTooLarge }
            try FileManager.default.moveItem(at: temporary, to: destination)
#if DEBUG
            if let boundaryQA, boundaryQA.matches(resource) { boundaryQA.event("fileDelivered", details: "bytes=\(bytes)") }
#endif
            return
        }
        throw ChatVideoPlaybackError.temporarilyUnavailable
    }
    func videoChunk(_ resource: ChatOriginalResource, offset: Int, limit: Int) async throws -> ChatVideoChunk {
        guard resource.isVideo, offset >= 0, offset < resource.maximumBytes, limit > 0 else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        let count = min(limit, resource.maximumBytes - offset, 1024 * 1024)
        let roomID = try ChatMediaURLRequest(path: resource.path).roomID
        let id = UUID()
        let task = Task {
            for attempt in 0...1 {
                let ticket = try await ticket(for: resource, forceRefresh: attempt > 0)
                let range = ChatStorageRange(ticket: ticket, range: offset...(offset + count - 1),
                                             maximumSize: resource.maximumBytes, bundleSize: nil)
                var size: Int?
                var type = ""
                var data = Data()
                do {
                    try await range.read(stream: stream) { event in
                        try self.validate(resource)
                        switch event {
                        case .response(let response):
                            size = try range.validate(response)
                            type = response.mimeType ?? ""
                        case .bytes(let bytes):
                            guard let size, bytes.count <= min(count, size - offset) - data.count else {
                                throw ChatVideoPlaybackError.invalidResponse
                            }
                            data.append(bytes)
                        }
                    }
                } catch is ChatStorageURLExpired {
                    try validate(resource)
                    if attempt == 0 { continue }
                    throw ChatVideoPlaybackError.temporarilyUnavailable
                }
                try validate(resource)
                guard let size, data.count == min(count, size - offset) else {
                    throw ChatVideoPlaybackError.invalidResponse
                }
                return ChatVideoChunk(data: data, size: size, contentType: type)
            }
            throw ChatVideoPlaybackError.temporarilyUnavailable
        }
        videoReads[id] = (roomID, task)
        defer { videoReads[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func data(path: String, maxBytes: Int) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await self.file(path: path, maxBytes: maxBytes, to: file)
        return try Data(contentsOf: file)
    }
    deinit {
        expiryTimer?.invalidate()
        flights.values.forEach { $0.1.cancel() }
        downloads.values.forEach { $0.cancel() }
        videoReads.values.forEach { $0.task.cancel() }
    }
}

struct SignedChatVideoPlaybackURLRepository: ChatVideoPlaybackURLRepository {
    let service: ChatMediaSignedDownloadService
    func issue(for resource: ChatVideoPlaybackResource) async throws -> ChatVideoPlaybackURL {
        let ticket = try await service.ticket(for: resource.original, forceRefresh: true)
        return ChatVideoPlaybackURL(url: ticket.url, urlExpiresAt: ticket.urlExpiresAt, mediaExpiresAt: ticket.mediaExpiresAt)
    }
}
