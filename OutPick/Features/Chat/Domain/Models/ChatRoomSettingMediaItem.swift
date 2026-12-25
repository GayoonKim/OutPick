//
//  ChatRoomSettingMediaItem.swift
//  OutPick
//
//  Created by Codex on 3/7/26.
//

import Foundation

struct ChatRoomSettingMediaItem: Hashable {
    let messageID: String
    let senderUID: String?
    let idx: Int
    let hash: String?
    let thumbKey: String?
    let originalKey: String?
    let thumbURL: String?
    let originalURL: String?
    let generationThumb: String?
    let generationOriginal: String?
    let localThumb: String?
    let sentAt: Date
    let mediaExpiresAt: Date?
    let isVideo: Bool
    var attachmentID: String? = nil

    var isExpired: Bool {
        guard let mediaExpiresAt else { return true }
        return ChatMediaExpiryPolicy.isExpired(mediaExpiresAt, now: Date())
    }

    var id: String {
        "\(messageID)#\(idx)"
    }

    func confirmed(in message: ChatMessage?) -> ChatRoomSettingMediaItem? {
        guard let message, !message.isDeleted, let expiry = message.mediaExpiresAt, expiry > Date(),
              let attachment = message.attachments.first(where: {
                  $0.attachmentID == attachmentID && $0.index == idx && $0.type == (isVideo ? .video : .image)
              }) else { return nil }
        return ChatRoomSettingMediaItem(
            messageID: messageID, senderUID: message.senderUID, idx: idx, hash: attachment.hash,
            thumbKey: attachment.thumbCacheKey, originalKey: attachment.originalCacheKey,
            thumbURL: attachment.thumbResourcePath, originalURL: attachment.originalResourcePath,
            generationThumb: attachment.generationThumb, generationOriginal: attachment.generationOriginal,
            localThumb: nil, sentAt: message.sentAt ?? sentAt, mediaExpiresAt: expiry,
            isVideo: isVideo, attachmentID: attachment.attachmentID
        )
    }

    var cursor: ChatRoomMediaIndexCursor {
        ChatRoomMediaIndexCursor(sentAt: sentAt, messageID: messageID, idx: idx)
    }

    var storagePath: String? {
        if let originalURL, !originalURL.isEmpty {
            return originalURL
        }
        if let thumbURL, !thumbURL.isEmpty {
            return thumbURL
        }
        return nil
    }

    var thumbnailPath: String? {
        if let localThumb, !localThumb.isEmpty {
            return localThumb
        }
        if let thumbURL, !thumbURL.isEmpty {
            return thumbURL
        }
        if let originalURL, !originalURL.isEmpty {
            return originalURL
        }
        return nil
    }

    var originalPath: String? {
        if let originalURL, !originalURL.isEmpty {
            return originalURL
        }
        if let thumbURL, !thumbURL.isEmpty {
            return thumbURL
        }
        if let localThumb, !localThumb.isEmpty {
            return localThumb
        }
        return nil
    }

    var videoPath: String? {
        guard isVideo else { return nil }
        return originalPath
    }

    var dedupeKeys: Set<String> {
        let mediaKind = isVideo ? "video" : "image"
        var keys = Set<String>()

        if let hash, !hash.isEmpty {
            keys.insert("\(mediaKind)#hash:\(hash)")
        }

        for key in [thumbKey, originalKey] {
            guard let key, !key.isEmpty else { continue }
            keys.insert("\(mediaKind)#key:\(key)")
        }

        for path in [localThumb, thumbURL, originalURL] {
            guard let canonical = Self.canonicalPath(path) else { continue }
            keys.insert("\(mediaKind)#path:\(canonical)")
        }

        return keys
    }

    var previewPaths: [String] {
        var seen = Set<String>()
        return [localThumb, thumbURL, originalURL].compactMap { path in
            guard let path, !path.isEmpty else { return nil }
            guard seen.insert(path).inserted else { return nil }
            return path
        }
    }

    private static func canonicalPath(_ path: String?) -> String? {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else { return nil }

        if rawPath.hasPrefix("file://"),
           let url = URL(string: rawPath),
           url.isFileURL {
            return url.standardizedFileURL.path
        }

        if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath).standardizedFileURL.path
        }

        return rawPath
    }
}
