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
    @discardableResult func confirmNonmember(_ roomID: String) -> Task<Void, Never>?
    func canPlayVideo(in roomID: String) -> Bool
    func contains(_ id: String) -> Bool
    func clear()
    func changeStream() -> AsyncStream<Set<String>>
}

extension JoinedRoomsSessionStoring {
    @discardableResult func confirmNonmember(_ roomID: String) -> Task<Void, Never>? {
        remove(roomID)
        return nil
    }

    func canPlayVideo(in roomID: String) -> Bool { contains(roomID) }
}

@MainActor
final class JoinedRoomsSessionStore: JoinedRoomsSessionStoring {
    private(set) var joined: Set<String> = []
    var onConfirmedRoomExit: ((String) -> Task<Void, Never>?)?
    private var videoCleanups: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var continuations: [UUID: AsyncStream<Set<String>>.Continuation] = [:]

    func replace<S: Sequence>(with ids: S) where S.Element == String {
        let new = Set(ids)
        guard new != joined else { return }

        joined = new
        emitSnapshot()
    }

    func add(_ roomID: String) {
        guard !roomID.isEmpty else { return }
        guard !joined.contains(roomID) else { return }
        joined.insert(roomID)
        emitSnapshot()
    }

    func remove(_ roomID: String) {
        guard joined.contains(roomID) else { return }
        confirmNonmember(roomID)
    }

    @discardableResult
    func confirmNonmember(_ roomID: String) -> Task<Void, Never>? {
        guard !roomID.isEmpty else { return nil }
        if joined.remove(roomID) != nil { emitSnapshot() }
        if let current = videoCleanups[roomID] { return current.task }
        guard let cleanup = onConfirmedRoomExit?(roomID) else { return nil }
        let id = UUID()
        let task = Task { [weak self] in
            await cleanup.value
            guard self?.videoCleanups[roomID]?.id == id else { return }
            self?.videoCleanups[roomID] = nil
        }
        videoCleanups[roomID] = (id, task)
        return task
    }

    func canPlayVideo(in roomID: String) -> Bool { joined.contains(roomID) && videoCleanups[roomID] == nil }

    func contains(_ id: String) -> Bool { joined.contains(id) }

    func clear() {
        videoCleanups.removeAll()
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
