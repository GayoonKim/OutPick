import AVFoundation
import UniformTypeIdentifiers

/// AVFoundation이 요청한 위치부터 필요한 바이트만 순서대로 전달한다.
@MainActor
final class ChatVideoResourceLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    private let client: any ChatVideoChunkReading
    private let resource: ChatOriginalResource
    private(set) var terminalError: ChatVideoPlaybackError?
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(client: any ChatVideoChunkReading, resource: ChatVideoPlaybackResource) {
        self.client = client
        self.resource = resource.original
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(request)
        requests[id] = Task { [weak self] in
            guard let self else { return }
            defer { requests[id] = nil }
            do {
                try await load(request)
                try Task.checkCancellation()
                request.finishLoading()
            } catch {
                guard !request.isCancelled, !Task.isCancelled else { return }
                // AVFoundation이 오류를 재구성하기 전에 서버의 거절 사유를 보관한다.
                if let reason = error as? ChatVideoPlaybackError,
                   reason == .permissionDenied || reason == .expired || reason == .unavailable {
                    terminalError = reason
                }
                request.finishLoading(with: error)
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func cancel() {
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
    }

    private func load(_ request: AVAssetResourceLoadingRequest) async throws {
        let data = request.dataRequest
        let offset = Int(data?.currentOffset ?? 0)
        let end = data.map { Int($0.requestedOffset) + $0.requestedLength } ?? 1
        let all = data?.requestsAllDataToEndOfResource == true
        var position = offset
        var total: Int?
        repeat {
            let remaining = all ? resource.maximumBytes - position : end - position
            let chunk = try await client.videoChunk(resource, offset: position, limit: remaining)
            try Task.checkCancellation()
            guard !request.isCancelled, total == nil || total == chunk.size else {
                throw CancellationError()
            }
            if let info = request.contentInformationRequest, total == nil {
                info.contentType = UTType(mimeType: chunk.contentType)?.identifier
                info.contentLength = Int64(chunk.size)
                info.isByteRangeAccessSupported = true
            }
            total = chunk.size
            data?.respond(with: chunk.data)
            position += chunk.data.count
        } while position < (total ?? 0) && (all || position < end)
    }

    deinit { requests.values.forEach { $0.cancel() } }
}
