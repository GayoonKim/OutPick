import Foundation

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
