//
//  JoinedRoomsSessionStore.swift
//  OutPick
//
//  Created by Codex on 6/25/26.
//

import Foundation

@MainActor
protocol JoinedRoomsSessionStoring: AnyObject {
    var joined: Set<String> { get }

    func replace<S: Sequence>(with ids: S) where S.Element == String
    func add(_ roomID: String)
    func remove(_ roomID: String)
    @discardableResult func confirmNonmember(_ roomID: String) -> Task<Bool, Never>?
    func waitForRoomExitCleanup(_ roomID: String) async throws
    func canPlayVideo(in roomID: String) -> Bool
    func membershipRevision(for roomID: String) -> UInt64
    func contains(_ id: String) -> Bool
    func clear()
    func changeStream() -> AsyncStream<Set<String>>
}

extension JoinedRoomsSessionStoring {
    @discardableResult func confirmNonmember(_ roomID: String) -> Task<Bool, Never>? {
        remove(roomID)
        return nil
    }

    func waitForRoomExitCleanup(_ roomID: String) async throws {}
    func canPlayVideo(in roomID: String) -> Bool { contains(roomID) }
    func membershipRevision(for roomID: String) -> UInt64 { 0 }
}

@MainActor
final class JoinedRoomsSessionStore: JoinedRoomsSessionStoring {
    private(set) var joined: Set<String> = []
    var onConfirmedRoomExit: ((String) -> Task<Bool, Never>?)?
    private var roomExitCleanups: [String: (id: UUID, task: Task<Bool, Never>)] = [:]
    private var failedRoomExits: Set<String> = []
    private var membershipRevisions: [String: UInt64] = [:]
    private var continuations: [UUID: AsyncStream<Set<String>>.Continuation] = [:]

    func replace<S: Sequence>(with ids: S) where S.Element == String {
        let new = Set(ids)
        guard new != joined else { return }

        for roomID in joined.symmetricDifference(new) { membershipRevisions[roomID, default: 0] &+= 1 }
        joined = new
        emitSnapshot()
    }

    func add(_ roomID: String) {
        guard !roomID.isEmpty else { return }
        guard !joined.contains(roomID) else { return }
        joined.insert(roomID)
        membershipRevisions[roomID, default: 0] &+= 1
        emitSnapshot()
    }

    func remove(_ roomID: String) {
        guard joined.contains(roomID) else { return }
        confirmNonmember(roomID)
    }

    @discardableResult
    func confirmNonmember(_ roomID: String) -> Task<Bool, Never>? {
        guard !roomID.isEmpty else { return nil }
        // 미리보기 상태에서 확인한 미참여도 다른 화면에서 시작한 이전 응답을 무효화한다.
        membershipRevisions[roomID, default: 0] &+= 1
        if joined.remove(roomID) != nil { emitSnapshot() }
        return startRoomExitCleanup(roomID)
    }

    @discardableResult
    private func startRoomExitCleanup(_ roomID: String) -> Task<Bool, Never>? {
        if let current = roomExitCleanups[roomID] { return current.task }
        guard let cleanup = onConfirmedRoomExit?(roomID) else { return nil }
        let id = UUID()
        let task = Task { [weak self] in
            let completed = await cleanup.value
            guard let self, self.roomExitCleanups[roomID]?.id == id else { return completed }
            self.roomExitCleanups[roomID] = nil
            if completed {
                self.failedRoomExits.remove(roomID)
            } else {
                self.failedRoomExits.insert(roomID)
            }
            return completed
        }
        roomExitCleanups[roomID] = (id, task)
        return task
    }

    func waitForRoomExitCleanup(_ roomID: String) async throws {
        try Task.checkCancellation()
        if failedRoomExits.contains(roomID) {
            startRoomExitCleanup(roomID)
            // 재시도 과정에서 호출한 복원 작업도 취소 대상이 될 수 있다.
            try Task.checkCancellation()
        }
        await roomExitCleanups[roomID]?.task.value
        try Task.checkCancellation()
        guard !failedRoomExits.contains(roomID) else { throw ChatRoomExitError.cleanupPending }
    }

    func canPlayVideo(in roomID: String) -> Bool {
        joined.contains(roomID) && roomExitCleanups[roomID] == nil && !failedRoomExits.contains(roomID)
    }

    func membershipRevision(for roomID: String) -> UInt64 { membershipRevisions[roomID] ?? 0 }

    func contains(_ id: String) -> Bool { joined.contains(id) }

    func clear() {
        roomExitCleanups.removeAll()
        failedRoomExits.removeAll()
        membershipRevisions.removeAll()
        guard !joined.isEmpty else { return }
        joined.removeAll()
        emitSnapshot()
    }

    func changeStream() -> AsyncStream<Set<String>> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(joined)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    private func emitSnapshot() {
        let snapshot = joined
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }
}
