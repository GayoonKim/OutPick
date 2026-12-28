//
//  JoinedRoomsSessionStoreTests.swift
//  OutPickTests
//
//  Created by Codex on 6/25/26.
//

import Testing
@testable import OutPick

@MainActor
struct JoinedRoomsSessionStoreTests {
    @Test func confirmedExitIsDistinctFromClearingTheSession() {
        let store = JoinedRoomsSessionStore()
        var exits: [String] = []
        store.onConfirmedRoomExit = { roomID in
            #expect(!store.contains(roomID))
            exits.append(roomID)
            return nil
        }
        store.replace(with: ["one", "two", "three"])
        store.remove("one")
        store.remove("one")
        store.replace(with: ["three"])
        #expect(exits == ["one"])
        store.confirmNonmember("two")
        store.clear()
        #expect(exits == ["one", "two"])
    }

    @Test func rejoiningWaitsForPreviousVideoCleanup() async {
        let store = JoinedRoomsSessionStore()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        var exits = 0
        store.onConfirmedRoomExit = { _ in
            exits += 1
            return Task {
                for await _ in stream {}
                return true
            }
        }
        store.add("one")
        let cleanup = store.confirmNonmember("one")
        store.confirmNonmember("one")
        store.add("one")
        #expect(!store.canPlayVideo(in: "one"))
        #expect(exits == 1)
        continuation.finish()
        await cleanup?.value
        #expect(store.canPlayVideo(in: "one"))
    }

    @Test func failedCleanupBlocksRejoinUntilRetrySucceeds() async throws {
        let store = JoinedRoomsSessionStore()
        var attempts = 0
        store.onConfirmedRoomExit = { _ in
            attempts += 1
            let completed = attempts == 3
            return Task { completed }
        }
        let cleanup = store.confirmNonmember("one")
        #expect(await cleanup?.value == false)
        await #expect(throws: ChatRoomExitError.cleanupPending) {
            try await store.waitForRoomExitCleanup("one")
        }
        #expect(attempts == 2)
        try await store.waitForRoomExitCleanup("one")
        #expect(attempts == 3)
        store.add("one")
        #expect(store.canPlayVideo(in: "one"))
    }

    @Test func canceledRestoreDoesNotWaitForItsOwnExitCleanup() async throws {
        let store = JoinedRoomsSessionStore()
        let (stream, release) = AsyncStream<Void>.makeStream()
        let restore = Task { @MainActor in
            for await _ in stream {}
            try await store.waitForRoomExitCleanup("one")
        }
        store.onConfirmedRoomExit = { _ in
            restore.cancel()
            return Task {
                do {
                    try await restore.value
                    return false
                } catch {
                    return error is CancellationError
                }
            }
        }
        let cleanup = store.confirmNonmember("one")
        release.finish()
        #expect(await cleanup?.value == true)
        try await store.waitForRoomExitCleanup("one")
    }

    @Test func cleanupRetryCanCancelTheRestoreThatStartedIt() async throws {
        let store = JoinedRoomsSessionStore()
        store.onConfirmedRoomExit = { _ in Task { false } }
        let first = store.confirmNonmember("one")
        #expect(await first?.value == false)
        let (stream, release) = AsyncStream<Void>.makeStream()
        let restore = Task { @MainActor in
            for await _ in stream {}
            try await store.waitForRoomExitCleanup("one")
        }
        store.onConfirmedRoomExit = { _ in
            restore.cancel()
            return Task {
                do {
                    try await restore.value
                    return false
                } catch {
                    return error is CancellationError
                }
            }
        }
        release.finish()
        await #expect(throws: CancellationError.self) { try await restore.value }
        try await store.waitForRoomExitCleanup("one")
    }

    @Test func replaceAddRemoveAndClearUpdateSnapshot() {
        let store = JoinedRoomsSessionStore()

        store.replace(with: ["room-1", "room-2", "room-1"])
        #expect(store.joined == ["room-1", "room-2"])
        #expect(store.contains("room-1"))

        store.add("room-3")
        #expect(store.joined == ["room-1", "room-2", "room-3"])

        store.remove("room-2")
        #expect(store.joined == ["room-1", "room-3"])

        store.clear()
        #expect(store.joined.isEmpty)
    }

    @Test func duplicateChangesDoNotMutateSnapshot() {
        let store = JoinedRoomsSessionStore()

        store.replace(with: ["room-1"])
        store.replace(with: ["room-1"])
        store.add("room-1")
        store.remove("missing-room")
        #expect(store.joined == ["room-1"])

        store.remove("room-1")
        #expect(store.joined.isEmpty)
    }

    @Test func changeStreamPublishesSnapshotsAfterMutations() async {
        let store = JoinedRoomsSessionStore()
        var iterator = store.changeStream().makeAsyncIterator()

        let initial = await iterator.next()
        #expect(initial == [])

        store.replace(with: ["room-1", "room-2"])
        let replaced = await iterator.next()
        #expect(replaced == ["room-1", "room-2"])

        store.remove("room-1")
        let removed = await iterator.next()
        #expect(removed == ["room-2"])

        store.clear()
        let cleared = await iterator.next()
        #expect(cleared == [])
    }
}
