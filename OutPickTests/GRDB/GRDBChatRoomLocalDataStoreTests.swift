import Foundation
import GRDB
import Testing
@testable import OutPick

struct GRDBChatRoomLocalDataStoreTests {
    @Test func legacyVideoPathsAreLimitedToOriginalsInTheExitedRoom() async throws {
        let database = try TemporaryAppDatabase.make()
        let messages = GRDBChatMessageStore(database: database)
        let cleanup = GRDBChatRoomLocalDataStore(database: database)
        let video = Attachment(type: .video, index: 0, pathThumb: "video/thumb", pathOriginal: "video/display",
                               width: 100, height: 100, bytesOriginal: 100, hash: "video")
        let photo = Attachment(type: .image, index: 1, pathThumb: "photo/thumb", pathOriginal: "photo/display",
                               width: 100, height: 100, bytesOriginal: 100, hash: "photo")
        try await messages.saveChatMessages([
            GRDBTestFixtures.message(roomID: "one", attachments: [video, photo]),
            GRDBTestFixtures.message(roomID: "two", attachments: [photo])
        ])
        let indexed = ChatRoomMediaIndexEntry(
            roomID: "one", messageID: "gallery-only", idx: 0, seq: 2, senderUID: "user-1", type: .video,
            thumbKey: "thumb", originalKey: "original", thumbURL: "gallery/thumb", originalURL: "gallery/display",
            width: 10, height: 10, bytesOriginal: 100, duration: 10, hash: "gallery", isDeleted: false, sentAt: Date()
        )
        try GRDBChatMediaIndexStore(database: database).upsertMediaIndexEntries([indexed])
        #expect(try await cleanup.videoOriginalPaths(roomID: "one") == [video.originalResourcePath, "gallery/display"])
        #expect(try await cleanup.videoOriginalPaths(roomID: "two").isEmpty)
    }

    @Test func transientCleanupKeepsOutboxAndProfileCache() async throws {
        let database = try TemporaryAppDatabase.make()
        let messageStore = GRDBChatMessageStore(database: database)
        let outboxStore = GRDBChatOutgoingOutboxStore(database: database)
        let profileStore = GRDBChatProfileCacheStore(database: database)
        let cleanupStore = GRDBChatRoomLocalDataStore(database: database)
        try await seedRoom(database: database, messageStore: messageStore, outboxStore: outboxStore, profileStore: profileStore)

        try cleanupStore.cleanTransientRoomData(roomID: "room-1")

        #expect(try await messageStore.fetchMessage(id: "message-1", inRoom: "room-1") == nil)
        #expect(try await outboxStore.fetchOutgoingOutboxRecord(messageID: "message-1") != nil)
        #expect(try profileStore.countRoomProfileDisplayCache(roomID: "room-1") == 1)
        #expect(try await searchSessionCount(database) == 0)
    }

    @Test func exitCleanupDeletesOutboxAndPrunesOnlyOrphanUsers() async throws {
        let database = try TemporaryAppDatabase.make()
        let messageStore = GRDBChatMessageStore(database: database)
        let outboxStore = GRDBChatOutgoingOutboxStore(database: database)
        let profileStore = GRDBChatProfileCacheStore(database: database)
        let cleanupStore = GRDBChatRoomLocalDataStore(database: database)
        try await seedRoom(database: database, messageStore: messageStore, outboxStore: outboxStore, profileStore: profileStore)
        try profileStore.upsertLocalChatUser(userID: "current-user", nickname: "Me", profileImagePath: nil)
        try profileStore.upsertLocalChatUser(userID: "other-user", nickname: "Other", profileImagePath: nil)
        try profileStore.upsertRoomProfileDisplayCache(
            roomID: "room-2", userID: "other-user", lastSeenAt: Date(),
            lastMessageSeq: 1, lastMessageID: "other-message", updatedAt: Date(), maxEntriesPerRoom: 20
        )

        try cleanupStore.cleanRoomDataAfterExit(roomID: "room-1", currentUserID: "current-user")

        #expect(try await outboxStore.fetchOutgoingOutboxRecord(messageID: "message-1") == nil)
        #expect(try profileStore.fetchLocalChatUser(userID: "user-1") == nil)
        #expect(try profileStore.fetchLocalChatUser(userID: "other-user") != nil)
        #expect(try profileStore.fetchLocalChatUser(userID: "current-user") != nil)
        #expect(try await searchSessionCount(database) == 0)
    }

    @Test func exitCleanupFailureRollsBackAllRoomDeletes() async throws {
        let database = try TemporaryAppDatabase.make()
        let messageStore = GRDBChatMessageStore(database: database)
        let outboxStore = GRDBChatOutgoingOutboxStore(database: database)
        let profileStore = GRDBChatProfileCacheStore(database: database)
        let cleanupStore = GRDBChatRoomLocalDataStore(database: database)
        try await seedRoom(database: database, messageStore: messageStore, outboxStore: outboxStore, profileStore: profileStore)
        try await database.dbPool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_room_profile_delete
                BEFORE DELETE ON RoomProfileDisplayCache
                BEGIN
                    SELECT RAISE(ABORT, 'forced cleanup failure');
                END
            """)
        }

        #expect(throws: (any Error).self) {
            try cleanupStore.cleanRoomDataAfterExit(roomID: "room-1", currentUserID: "current-user")
        }

        #expect(try await messageStore.fetchMessage(id: "message-1", inRoom: "room-1") != nil)
        #expect(try await outboxStore.fetchOutgoingOutboxRecord(messageID: "message-1") != nil)
        #expect(try profileStore.countRoomProfileDisplayCache(roomID: "room-1") == 1)
        #expect(try await searchSessionCount(database) == 1)
    }

    private func seedRoom(
        database: AppDatabase,
        messageStore: GRDBChatMessageStore,
        outboxStore: GRDBChatOutgoingOutboxStore,
        profileStore: GRDBChatProfileCacheStore
    ) async throws {
        let search = GRDBChatSearchStore(database: database)
        let scope = try SearchStoreFixture.scope()
        try await search.createSession(scope: scope, visibilityRevision: 0, blockedAuthorIDs: ["blocked"])
        _ = try await SearchStoreFixture.commit(search, scope, hits: [SearchStoreFixture.hit("search-only", 1)])
        // 확정 seq의 outbox 재생성은 거부되므로 정리 대상은 실제 미전송 상태로 만든다.
        try await messageStore.saveChatMessages([GRDBTestFixtures.message(id: "message-1", seq: 0, isFailed: true)])
        try await outboxStore.saveOutgoingOutboxRecord(ChatOutgoingOutboxRecord(
            messageID: "message-1", roomID: "room-1", kind: .text, stage: .failed,
            createdAt: Date(), updatedAt: Date(), localPayloadJSON: nil,
            uploadedPayloadJSON: nil, lastError: nil
        ))
        #expect(try await outboxStore.fetchOutgoingOutboxRecord(messageID: "message-1") != nil)
        try profileStore.upsertLocalChatUser(userID: "user-1", nickname: "User", profileImagePath: nil)
        try profileStore.upsertRoomProfileDisplayCache(
            roomID: "room-1", userID: "user-1", lastSeenAt: Date(),
            lastMessageSeq: 1, lastMessageID: "message-1", updatedAt: Date(), maxEntriesPerRoom: 20
        )
    }

    private func searchSessionCount(_ database: AppDatabase) async throws -> Int {
        try await database.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chatSearchSession WHERE roomID = 'room-1'") ?? 0
        }
    }
}
