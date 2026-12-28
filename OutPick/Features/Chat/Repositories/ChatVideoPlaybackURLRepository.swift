import Foundation

struct ChatVideoPlaybackResource: Hashable, Sendable {
    let roomID: String
    let messageID: String
    let attachmentID: String
    let path: String
    let generation: String
    let mediaExpiresAt: Date

    init?(roomID: String, messageID: String, attachmentID: String?, path: String?, generation: String?, mediaExpiresAt: Date?) {
        guard !roomID.isEmpty, !messageID.isEmpty,
              let attachmentID, !attachmentID.isEmpty, let path, !path.isEmpty,
              let generation, !generation.isEmpty, let mediaExpiresAt else { return nil }
        self.roomID = roomID
        self.messageID = messageID
        self.attachmentID = attachmentID
        self.path = path
        self.generation = generation
        self.mediaExpiresAt = mediaExpiresAt
    }

    var original: ChatOriginalResource {
        ChatOriginalResource(path: path, version: generation,
            maximumBytes: Int(AVAssetExportVideoCompressor.maxChatSourceBytes), mediaExpiresAt: mediaExpiresAt,
            isVideo: true)
    }
}

struct ChatVideoPlaybackURL: Sendable {
    let url: URL
    let urlExpiresAt: Date
    let mediaExpiresAt: Date
}

enum ChatVideoPlaybackError: LocalizedError, Equatable {
    case expired, unavailable, permissionDenied, invalidResponse, temporarilyUnavailable
    var errorDescription: String? {
        switch self {
        case .expired: "보관 기간이 만료된 동영상입니다"
        case .unavailable: "동영상을 찾을 수 없습니다."
        case .permissionDenied: "동영상을 열 수 있는 권한이 없습니다."
        case .invalidResponse, .temporarilyUnavailable: "동영상을 불러오지 못했습니다. 다시 시도해 주세요."
        }
    }
}

protocol ChatVideoPlaybackURLRepository {
    func issue(for resource: ChatVideoPlaybackResource) async throws -> ChatVideoPlaybackURL
}
