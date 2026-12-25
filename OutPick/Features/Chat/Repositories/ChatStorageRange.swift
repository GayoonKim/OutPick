import Foundation

enum ChatStorageEvent: Sendable {
    case response(HTTPURLResponse)
    case bytes(Data)
}

typealias ChatStorageStream = AsyncThrowingStream<ChatStorageEvent, Error>
struct ChatStorageURLExpired: Error {}

/// 네트워크에서 도착한 단위로 전달해 묶음 전체가 끝나기 전에 사진을 완성한다.
private final class ChatStorageDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let continuation: ChatStorageStream.Continuation

    init(_ continuation: ChatStorageStream.Continuation) {
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            continuation.finish(throwing: ChatVideoPlaybackError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        continuation.yield(.response(http))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(.bytes(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation.finish(throwing: error == nil ? nil : ChatVideoPlaybackError.temporarilyUnavailable)
    }
}

struct ChatStorageRange {
    let ticket: ChatMediaURLTicket
    let range: ClosedRange<Int>
    let maximumSize: Int
    let bundleSize: Int?

    static func stream(_ request: URLRequest) -> ChatStorageStream {
        ChatStorageStream { continuation in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: ChatStorageDelegate(continuation),
                                     delegateQueue: nil)
            continuation.onTermination = { _ in session.invalidateAndCancel() }
            session.dataTask(with: request).resume()
        }
    }

    var request: URLRequest {
        var request = URLRequest(url: ticket.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    @MainActor
    func read(stream: (URLRequest) -> ChatStorageStream, now: () -> Date,
              receive: (ChatStorageEvent) throws -> Void) async throws {
        var response: HTTPURLResponse?
        var errorBody = Data()
        for try await event in stream(request) {
            try Task.checkCancellation()
            switch event {
            case .response(let header):
                guard response == nil, header.url == ticket.url else { throw ChatVideoPlaybackError.invalidResponse }
                response = header
                if header.statusCode != 400 && header.statusCode != 403 { try receive(event) }
            case .bytes(let data):
                guard let response else { throw ChatVideoPlaybackError.invalidResponse }
                if response.statusCode == 400 || response.statusCode == 403 {
                    guard data.count <= 65536 - errorBody.count else { throw ChatVideoPlaybackError.invalidResponse }
                    errorBody.append(data)
                } else {
                    try receive(event)
                }
            }
        }
        guard let response else { throw ChatVideoPlaybackError.invalidResponse }
        let status = response.statusCode
        if status == 400 || status == 403 {
            if ticket.urlExpiresAt <= now(),
               ChatMediaHTTPErrorKind.classify(status: status, data: errorBody).isExpiry(status: status) {
                throw ChatStorageURLExpired()
            }
            _ = try validate(response)
        }
    }

    func validate(_ response: HTTPURLResponse) throws -> Int {
        switch response.statusCode {
        case 401, 403: throw ChatVideoPlaybackError.permissionDenied
        case 404, 410: throw ChatVideoPlaybackError.unavailable
        case 408, 429, 500...599: throw ChatVideoPlaybackError.temporarilyUnavailable
        case 206: break
        default: throw ChatVideoPlaybackError.invalidResponse
        }
        let mime = response.mimeType ?? ""
        let validType = bundleSize == nil ? mime.hasPrefix("video/") : mime == "application/octet-stream"
        guard validType, response.url == ticket.url,
              response.value(forHTTPHeaderField: "x-goog-generation") == ticket.generation,
              let value = response.value(forHTTPHeaderField: "Content-Range"),
              let size = Int(value.split(separator: "/").last ?? ""),
              size > range.lowerBound, size <= maximumSize, bundleSize == nil || size == bundleSize,
              value == "bytes \(range.lowerBound)-\(min(range.upperBound, size - 1))/\(size)" else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        return size
    }
}
