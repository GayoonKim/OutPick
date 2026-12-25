//
//  ChatMessageMediaAttachmentMappingTests.swift
//  OutPickTests
//
//  Created by Codex on 8/20/26.
//

import Foundation
import Testing
@testable import OutPick

struct ChatMessageMediaAttachmentMappingTests {
    @Test func galleryKeepsAllEightConfirmedPhotosWhenServerOmitsContentHashes() throws {
        let now = Date()
        let attachments = (0..<8).map { index in
            Attachment(attachmentID: "a-\(index)", type: .image, index: index, generationThumb: "10",
                       generationOriginal: "20", pathThumb: "thumb-\(index)", pathOriginal: "original-\(index)",
                       width: 1, height: 1, bytesOriginal: 1, hash: "")
        }
        let expiry = now.addingTimeInterval(600)
        let items = attachments.map { attachment in
            ChatRoomSettingMediaItem(messageID: "message", senderUID: "sender", idx: attachment.index,
                hash: nil, thumbKey: nil, originalKey: nil, thumbURL: attachment.thumbResourcePath,
                originalURL: attachment.originalResourcePath, generationThumb: attachment.generationThumb,
                generationOriginal: attachment.generationOriginal, localThumb: nil, sentAt: now,
                mediaExpiresAt: expiry, isVideo: false, attachmentID: attachment.attachmentID)
        }
        for sentAt in [now, nil] {
            let message = ChatMessage(ID: "message", seq: 1, roomID: "room", senderUID: "sender",
                senderNickname: "", messageType: .image, msg: nil, sentAt: sentAt,
                mediaExpiresAt: expiry, attachments: attachments, replyPreview: nil)
            let entries = ChatRoomMediaIndexEntry.entries(from: message, fallbackSentAt: items.first?.sentAt)
            #expect(entries.allSatisfy { $0.sentAt == now })
            assertGalleryShowsEightPhotos(items: items, entries: entries)
        }
    }

    private func assertGalleryShowsEightPhotos(items: [ChatRoomSettingMediaItem], entries: [ChatRoomMediaIndexEntry]) {
        let confirmed = items.compactMap { $0.confirmed(in: entries) }
        #expect(confirmed.count == 8)
        var keys = Set<String>()
        let visible = confirmed.filter { item in
            guard keys.isDisjoint(with: item.dedupeKeys) else { return false }
            keys.formUnion(item.dedupeKeys)
            return true
        }
        #expect(visible.map(\.idx) == Array(0..<8))
    }

    @Test func hiddenAndUnreadyAttachmentsAreExcludedFromPreview() throws {
        let items: [[String: Any]] = ["a", "b", "c"].enumerated().map { index, id in
            ["attachmentID": id, "type": "image", "index": index, "isHidden": id == "b",
             "pathThumb": "rooms/r/messages/m/attachments/\(id)/thumbnail",
             "pathOriginal": "rooms/r/messages/m/attachments/\(id)/display"]
        }
        let message = try #require(ChatMessage.from([
            "ID": "m", "roomID": "r", "seq": 1, "senderUID": "u", "sentAt": "2026-12-25T00:00:00Z",
            "mediaContractVersion": 3, "readyAttachmentIDs": ["a", "b"], "attachments": items
        ]))
        #expect(message.displayableAttachments.map(\.attachmentID) == ["a"])
    }

    @Test func directUploadAttachmentPreservesServerRetentionAndGenerationContract() throws {
        let message = try #require(ChatMessage.from([
            "ID": "message-1",
            "seq": 1,
            "roomID": "room-1",
            "senderUID": "user-1",
            "senderNickname": "사용자",
            "msg": "",
            "sentAt": "2026-07-14T00:00:00.000Z",
            "mediaExpiresAt": "2026-07-21T00:00:00.000Z",
            "mediaContractVersion": 3,
            "attachments": [[
                "attachmentID": "attachment-1",
                "type": "image",
                "index": 0,
                "bucketThumb": "outpick-test-chat-media",
                "bucketOriginal": "outpick-test-chat-media",
                "generationThumb": "22",
                "generationOriginal": "21",
                "pathThumb": "rooms/room-1/messages/message-1/attachments/attachment-1/thumbnail",
                "pathOriginal": "rooms/room-1/messages/message-1/attachments/attachment-1/display",
                "w": 588,
                "h": 399,
                "bytesOriginal": 12_160,
                "hash": "content-hash",
                "mediaFormat": "jpeg",
                "animated": false
            ]]
        ]))

        let attachment = try #require(message.attachments.first)
        #expect(attachment.attachmentID == "attachment-1")
        #expect(attachment.bucketThumb == "outpick-test-chat-media")
        #expect(attachment.bucketOriginal == "outpick-test-chat-media")
        #expect(attachment.generationThumb == "22")
        #expect(attachment.generationOriginal == "21")
        #expect(message.sentAt == ISO8601DateFormatter().date(from: "2026-07-14T00:00:00Z"))
        #expect(message.mediaExpiresAt == ISO8601DateFormatter().date(from: "2026-07-21T00:00:00Z"))
        #expect(attachment.mediaFormat == "jpeg")
        #expect(attachment.isAnimated == false)
        #expect(attachment.thumbResourcePath ==
            "gs://outpick-test-chat-media/rooms/room-1/messages/message-1/attachments/attachment-1/thumbnail")
        #expect(attachment.originalResourcePath ==
            "gs://outpick-test-chat-media/rooms/room-1/messages/message-1/attachments/attachment-1/display")
    }

    @Test func animatedGIFMetadataDrivesConfirmedGIFPresentation() throws {
        let message = try #require(ChatMessage.from([
            "ID": "message-gif",
            "seq": 2,
            "roomID": "room-1",
            "senderUID": "user-1",
            "senderNickname": "사용자",
            "sentAt": "2026-07-14T00:00:00.000Z",
            "mediaExpiresAt": "2026-07-21T00:00:00.000Z",
            "msg": "",
            "attachments": [[
                "attachmentID": "attachment-gif",
                "type": "image",
                "index": 0,
                "pathThumb": "thumbnail",
                "pathOriginal": "display",
                "w": 800,
                "h": 800,
                "bytesOriginal": 3_959,
                "hash": "",
                "mediaFormat": "gif",
                "animated": true
            ]]
        ]))

        let attachment = try #require(message.attachments.first)
        #expect(attachment.mediaFormat == "gif")
        #expect(attachment.isAnimated == true)
        #expect(attachment.isAnimatedGIF)
    }

    @Test func mediaIndexEntryResolvesReadyBucketPathsForSettingsGallery() throws {
        let message = try #require(ChatMessage.from([
            "ID": "message-index",
            "seq": 3,
            "roomID": "room-1",
            "senderUID": "user-1",
            "senderNickname": "사용자",
            "sentAt": "2026-07-14T00:00:00.000Z",
            "mediaExpiresAt": "2026-07-21T00:00:00.000Z",
            "attachments": [[
                "type": "video",
                "index": 0,
                "bucketThumb": "outpick-test-chat-media",
                "bucketOriginal": "outpick-test-chat-media",
                "generationThumb": "32",
                "generationOriginal": "31",
                "pathThumb": "rooms/room-1/messages/message-index/thumbnail",
                "pathOriginal": "rooms/room-1/messages/message-index/display",
                "w": 1920,
                "h": 1080,
                "bytesOriginal": 2_048,
                "duration": 3.5,
                "hash": "video-hash"
            ]]
        ]))

        let entry = try #require(ChatRoomMediaIndexEntry.entries(from: message).first)

        #expect(entry.thumbResourcePath ==
            "gs://outpick-test-chat-media/rooms/room-1/messages/message-index/thumbnail")
        #expect(entry.originalResourcePath ==
            "gs://outpick-test-chat-media/rooms/room-1/messages/message-index/display")
        #expect(entry.generationThumb == "32")
        #expect(entry.generationOriginal == "31")
    }
}
