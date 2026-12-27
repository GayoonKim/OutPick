import Foundation
import Testing
@testable import OutPick

struct GRDBChatOutgoingOutboxStoreTests {
    @Test func sessionChangeDropsOnlyPendingMessagesAndRejectsLateWrites() async throws {
        let db = try TemporaryAppDatabase.make()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GRDBChatOutgoingOutboxStore(database: db, pendingRoot: root)
        let a = ChatLocalSession(accountID: "a", version: 1)
        let old = GRDBChatOutgoingOutboxStore(database: db, session: a)
        try await store.activate(a)
        let draft = ChatOutgoingOutboxRecord(messageID: "draft", roomID: "room-1", kind: .images,
            stage: .uploading, createdAt: Date(), updatedAt: Date(), localPayloadJSON: "{}",
            uploadedPayloadJSON: nil, lastError: nil)
        try await old.saveOutgoingOutboxRecord(draft)
        let waiting = ChatOutgoingOutboxRecord(messageID: "waiting", roomID: "room-1", kind: .images,
            stage: .waitingForTurn, createdAt: Date(), updatedAt: Date(), localPayloadJSON: "{}",
            uploadedPayloadJSON: nil, lastError: nil)
        try await old.saveOutgoingOutboxRecord(waiting)
        try await store.activate(a)
        let reopened = GRDBChatOutgoingOutboxStore(database: db, session: a)
        let restored = try await reopened.fetchOutgoingOutboxRecords(roomID: "room-1")
        #expect(restored.map(\.messageID) == ["draft", "waiting"])
        var queued = try #require(restored.last)
        #expect(queued.canResumeWaitingUpload(sessionVersion: a.version))
        #expect(!queued.canResumeWaitingUpload(sessionVersion: nil))
        #expect(!queued.canResumeWaitingUpload(sessionVersion: a.version + 1))
        queued.stage = .needsUpload
        #expect(!queued.canResumeWaitingUpload(sessionVersion: a.version))
        #expect(queued.requiresManualMediaRetryAfterRestore)
        queued.stage = .failed
        #expect(!queued.canResumeWaitingUpload(sessionVersion: a.version))
        queued.stage = .canceled
        #expect(!queued.canResumeWaitingUpload(sessionVersion: a.version))
        let messages = GRDBChatMessageStore(database: db, localSession: a)
        try await messages.saveChatMessages([GRDBTestFixtures.message(id: "confirmed", seq: 42)])
        let directory = root.appendingPathComponent("ChatOutgoingOutbox/room-1/draft")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await store.activate(a)
        #expect(try await old.fetchOutgoingOutboxRecord(messageID: "draft")?.sessionVersion == 1)
        #expect(FileManager.default.fileExists(atPath: directory.path))
        try await store.end(a)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try await store.activate(.init(accountID: "a", version: 2))
        #expect(try await store.fetchOutgoingOutboxRecord(messageID: "draft") == nil)
        #expect(try await messages.fetchMessage(id: "confirmed", inRoom: "room-1")?.seq == 42)
        await #expect(throws: CancellationError.self) { try await old.saveOutgoingOutboxRecord(draft) }
        try await store.activate(.init(accountID: "b", version: 1))
        #expect(try await messages.fetchMessage(id: "confirmed", inRoom: "room-1") == nil)
    }

    @Test func lateStatusWriteCannotResurrectConfirmedOutbox() async throws {
        let database = try TemporaryAppDatabase.make()
        let store = GRDBChatOutgoingOutboxStore(database: database)
        let stale = ChatOutgoingOutboxRecord(messageID: "confirmed", roomID: "room-1", kind: .images,
            stage: .failed, createdAt: Date(), updatedAt: Date(), localPayloadJSON: "{}",
            uploadedPayloadJSON: nil, lastError: "timeout")
        try await store.saveOutgoingOutboxRecord(stale)
        try await GRDBChatMessageStore(database: database).saveChatMessages([GRDBTestFixtures.message(id: "confirmed", seq: 42)])
        try await store.deleteOutgoingOutboxRecord(messageID: "confirmed")
        try await store.saveOutgoingOutboxRecord(stale)
        #expect(try await store.fetchOutgoingOutboxRecord(messageID: "confirmed") == nil)
    }

    @Test func outboxRecordRoundTripsAndDeletes() async throws {
        let store = GRDBChatOutgoingOutboxStore(database: try TemporaryAppDatabase.make())
        let record = ChatOutgoingOutboxRecord(
            messageID: "message-1", roomID: "room-1", kind: .images, stage: .needsUpload,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2),
            localPayloadJSON: "{}", uploadedPayloadJSON: nil, lastError: "error"
        )

        try await store.saveOutgoingOutboxRecord(record)
        let restored = try await store.fetchOutgoingOutboxRecord(messageID: "message-1")
        #expect(restored == record)

        try await store.deleteOutgoingOutboxRecord(messageID: "message-1")
        #expect(try await store.fetchOutgoingOutboxRecord(messageID: "message-1") == nil)
    }


    @Test func roomScopedFetchAndDeleteDoNotTouchOtherRooms() async throws {
        let store = GRDBChatOutgoingOutboxStore(database: try TemporaryAppDatabase.make())
        for (messageID, roomID) in [("message-1", "room-1"), ("message-2", "room-2")] {
            try await store.saveOutgoingOutboxRecord(ChatOutgoingOutboxRecord(
                messageID: messageID, roomID: roomID, kind: .text, stage: .failed,
                createdAt: Date(), updatedAt: Date(), localPayloadJSON: nil,
                uploadedPayloadJSON: nil, lastError: nil
            ))
        }
        #expect(try await store.fetchOutgoingOutboxRecords(roomID: "room-1").map(\.messageID) == ["message-1"])
        try await store.deleteOutgoingOutboxRecords(roomID: "room-1")
        #expect(try await store.fetchOutgoingOutboxRecord(messageID: "message-1") == nil)
        #expect(try await store.fetchOutgoingOutboxRecord(messageID: "message-2") != nil)
    }
}
