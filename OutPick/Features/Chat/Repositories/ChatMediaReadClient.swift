import Foundation
import FirebaseAuth
import FirebaseAppCheck

/// 인증 헤더는 요청한 서버에만 전달한다.
private final class ChatMediaRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class ChatMediaReadClient: ChatVideoChunkReading {
    struct Credentials {
        let uid: String
        let operationID: String
        let idToken: String
        let appCheck: String
    }

    private let configuration: AppRuntimeConfiguration.ChatMediaRead
    private let credentials: () async throws -> Credentials
    private let download: (URLRequest) async throws -> (URL, HTTPURLResponse)
    private let session: URLSession
    private var valid = true

    init(configuration: AppRuntimeConfiguration.ChatMediaRead,
         credentials: (() async throws -> Credentials)? = nil,
         download: ((URLRequest) async throws -> (URL, HTTPURLResponse))? = nil) {
        self.configuration = configuration
        self.credentials = credentials ?? Self.firebaseCredentials
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        let session = URLSession(configuration: settings, delegate: ChatMediaRedirectGuard(), delegateQueue: nil)
        self.session = session
        self.download = download ?? { request in
            let (file, response) = try await session.download(for: request)
            guard let response = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: file)
                throw ChatVideoPlaybackError.invalidResponse
            }
            return (file, response)
        }
    }

    func invalidateSession() {
        valid = false
        session.invalidateAndCancel()
    }

    deinit { session.invalidateAndCancel() }

    private static func firebaseCredentials() async throws -> Credentials {
        guard let user = Auth.auth().currentUser else { throw ChatVideoPlaybackError.permissionDenied }
        let auth = try await user.getIDTokenResult()
        let appCheck = try await AppCheck.appCheck().token(forcingRefresh: false)
        guard Auth.auth().currentUser === user,
              let operationID = auth.claims["outpickDeviceSession"] as? String, !operationID.isEmpty else {
            throw ChatVideoPlaybackError.permissionDenied
        }
        return Credentials(uid: user.uid, operationID: operationID, idToken: auth.token, appCheck: appCheck.token)
    }

    private func validate(_ resource: ChatOriginalResource) throws {
        try Task.checkCancellation()
        guard valid else { throw CancellationError() }
        guard let expiry = resource.mediaExpiresAt, expiry > Date() else { throw ChatVideoPlaybackError.expired }
    }

    private func fetch(_ resource: ChatOriginalResource, range: ClosedRange<Int>?) async throws -> (URL, HTTPURLResponse, Int) {
        try validate(resource)
        let media = try ChatMediaURLRequest(path: resource.path)
        let endpoint = configuration.origin.appendingPathComponent("chat/media")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "roomID", value: media.roomID),
            URLQueryItem(name: "messageID", value: media.messageID),
            URLQueryItem(name: "attachmentID", value: media.attachmentID),
            URLQueryItem(name: "variant", value: media.variant)
        ]
        guard let url = components.url else { throw ChatVideoPlaybackError.invalidResponse }
        let identity = try await credentials()
        try validate(resource)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(identity.idToken)", forHTTPHeaderField: "Authorization")
        request.setValue(identity.appCheck, forHTTPHeaderField: "X-Firebase-AppCheck")
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let (file, response) = try await download(request)
        do {
            try validate(resource)
            switch response.value(forHTTPHeaderField: "X-OutPick-Error") {
            case "device_session_replaced" where response.statusCode == 403:
                await LoginManager.shared.handleDeviceReplacement(uid: identity.uid, operationID: identity.operationID)
                throw CancellationError()
            case "MEDIA_EXPIRED": throw ChatVideoPlaybackError.expired
            default: break
            }
            switch response.statusCode {
            case 401, 403: throw ChatVideoPlaybackError.permissionDenied
            case 404: throw ChatVideoPlaybackError.unavailable
            case 200, 206: break
            default: throw ChatVideoPlaybackError.temporarilyUnavailable
            }
            guard response.statusCode == (range == nil ? 200 : 206),
                  response.value(forHTTPHeaderField: "X-OutPick-Generation") == resource.version,
                  let size = Int(response.value(forHTTPHeaderField: "X-OutPick-Size") ?? ""),
                  size > 0, size <= resource.maximumBytes,
                  let received = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                throw ChatVideoPlaybackError.invalidResponse
            }
            if let range {
                let end = min(range.upperBound, size - 1)
                guard range.lowerBound <= end, received == end - range.lowerBound + 1,
                      response.value(forHTTPHeaderField: "Content-Range") == "bytes \(range.lowerBound)-\(end)/\(size)" else {
                    throw ChatVideoPlaybackError.invalidResponse
                }
            } else if received != size {
                throw ChatVideoPlaybackError.invalidResponse
            }
            return (file, response, size)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func videoChunk(_ resource: ChatOriginalResource, offset: Int, limit: Int) async throws -> ChatVideoChunk {
        guard offset >= 0, offset < resource.maximumBytes, limit > 0 else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        let count = min(configuration.rangeBytes, limit, resource.maximumBytes - offset)
        let (file, response, size) = try await fetch(resource, range: offset...(offset + count - 1))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let type = response.mimeType, type.hasPrefix("video/") else {
            throw ChatVideoPlaybackError.invalidResponse
        }
        return ChatVideoChunk(data: try Data(contentsOf: file), size: size, contentType: type)
    }

    func file(_ resource: ChatOriginalResource, to destination: URL) async throws {
        if !resource.isVideo {
            let (file, _, _) = try await fetch(resource, range: nil)
            defer { try? FileManager.default.removeItem(at: file) }
            try FileManager.default.moveItem(at: file, to: destination)
            return
        }
        try await saveVideo(resource, to: destination) { try self.validate(resource) }
    }
}

struct ChatVideoChunk {
    let data: Data
    let size: Int
    let contentType: String
}

@MainActor
protocol ChatVideoChunkReading {
    func videoChunk(_ resource: ChatOriginalResource, offset: Int, limit: Int) async throws -> ChatVideoChunk
}

extension ChatVideoChunkReading {
    func saveVideo(_ resource: ChatOriginalResource, to destination: URL, validate: () throws -> Void) async throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw ChatVideoPlaybackError.temporarilyUnavailable
        }
        let handle = try FileHandle(forWritingTo: staging)
        var offset = 0
        var expectedSize: Int?
        do {
            repeat {
                let chunk = try await videoChunk(resource, offset: offset, limit: resource.maximumBytes - offset)
                guard expectedSize == nil || expectedSize == chunk.size else {
                    throw ChatVideoPlaybackError.invalidResponse
                }
                expectedSize = chunk.size
                try handle.write(contentsOf: chunk.data)
                offset += chunk.data.count
            } while offset < (expectedSize ?? 0)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try validate()
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}
