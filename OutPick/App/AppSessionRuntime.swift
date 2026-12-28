//
//  AppSessionRuntime.swift
//  OutPick
//
//  Created by Codex on 6/24/26.
//

import Foundation

@MainActor
protocol JoinedRoomsSessionRuntimeHandling: AnyObject {
    func replaceJoinedRooms(_ roomIDs: Set<String>)
    func addJoinedRoom(_ roomID: String)
    func removeJoinedRoom(_ roomID: String)
    func clearJoinedRooms()
}

@MainActor
final class AppSessionRuntime {
    private let realtimeSocketService: RealtimeSocketService
    private let currentUserProvider: CurrentUserProviding
    private let presenceManager: PresenceManager
    private let bannerManager: BannerManager

    private var runtimeJoinedRooms = Set<String>()
    private var sessionGeneration = 0
    // 백그라운드 전환으로 연결 세대가 바뀌어도 로그인 세션의 강퇴 관찰은 계속 유지한다.
    private var roomRemovalSessionID: UUID?

    init(
        realtimeSocketService: RealtimeSocketService = .shared,
        currentUserProvider: CurrentUserProviding = LoginManagerCurrentUserProvider(),
        presenceManager: PresenceManager? = nil,
        bannerManager: BannerManager? = nil
    ) {
        self.realtimeSocketService = realtimeSocketService
        self.currentUserProvider = currentUserProvider
        self.presenceManager = presenceManager ?? .shared
        self.bannerManager = bannerManager ?? .shared
    }

    func startAuthenticatedSession(
        joinedRoomsStore: JoinedRoomsSessionStoring
    ) async {
        sessionGeneration += 1
        let generation = sessionGeneration
        await realtimeSocketService.setRoomRemovalHandler(makeRoomRemovalHandler(for: joinedRoomsStore))
        guard generation == sessionGeneration else { return }
        let identity: SocketSessionIdentity
        do {
            identity = try await SocketSessionIdentity.current(currentUserProvider: currentUserProvider)
        } catch {
            print("SocketSessionIdentity 생성 실패: \(error.localizedDescription)")
            return
        }

        guard generation == sessionGeneration else { return }
        await connectSocketWithRetry(identity: identity, generation: generation)
        guard generation == sessionGeneration else { return }

        syncJoinedRooms(joinedRoomsStore.joined)

        await presenceManager.startAuthenticatedSession()
    }

    func makeRoomRemovalHandler(for joinedRoomsStore: JoinedRoomsSessionStoring)
        -> @MainActor @Sendable (String, RealtimeRoomMembershipRemovalEvent) -> Void {
        let sessionID = UUID()
        roomRemovalSessionID = sessionID
        return { [weak self, weak joinedRoomsStore] uid, event in
            guard let self, self.roomRemovalSessionID == sessionID, self.currentUserProvider.canonicalUserID == uid,
                  event.reason == "room_banned" else { return }
            joinedRoomsStore?.confirmNonmember(event.roomID)
            self.removeJoinedRoom(event.roomID)
        }
    }

    private func connectSocketWithRetry(identity: SocketSessionIdentity, generation: Int) async {
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            guard generation == sessionGeneration else { return }
            do {
                try await realtimeSocketService.connect(identity: identity)
                return
            } catch {
                print("RealtimeSocketService connect 실패(\(attempt)/\(maxAttempts)): \(error.localizedDescription)")
                guard attempt < maxAttempts else { return }
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            }
        }
    }

    private func reconnectSocketForForeground(generation: Int) async {
        guard LoginManager.shared.hasAuthenticatedIdentity else { return }

        let identity: SocketSessionIdentity
        do {
            identity = try await SocketSessionIdentity.current(currentUserProvider: currentUserProvider)
        } catch {
            print("포그라운드 소켓 identity 생성 실패: \(error.localizedDescription)")
            return
        }

        print("포그라운드 복귀로 소켓 재연결 확인")
        await connectSocketWithRetry(identity: identity, generation: generation)
        guard generation == sessionGeneration else { return }
        rejoinRuntimeRooms()
    }

    func stopAuthenticatedSession() async {
        roomRemovalSessionID = nil
        sessionGeneration += 1
        let generation = sessionGeneration
        runtimeJoinedRooms.removeAll()
        bannerManager.stopAll()
        await presenceManager.handleLogout()
        guard generation == sessionGeneration else { return }
        await realtimeSocketService.disconnect()
        await realtimeSocketService.resetMembership()
    }

    @discardableResult
    func handleSceneDidBecomeActive() async -> Bool {
        let generation = sessionGeneration
        if LoginManager.shared.hasAuthenticatedIdentity {
            let status = await LoginManager.shared.recheckDeviceSession(uid: currentUserProvider.canonicalUserID)
            guard generation == sessionGeneration, status == .active else { return false }
        }
        return await resumeConfirmedSession()
    }

    func resumeConfirmedSession() async -> Bool {
        let generation = sessionGeneration
        await presenceManager.handleAppDidBecomeActive()
        guard generation == sessionGeneration else { return false }
        await reconnectSocketForForeground(generation: generation)
        return generation == sessionGeneration
    }

    func handleSceneWillResignActive() async {
        await presenceManager.handleAppWillResignActive()
    }

    @discardableResult
    func suspendForSessionEnd() async -> Bool {
        sessionGeneration += 1
        let generation = sessionGeneration
        await realtimeSocketService.suspendForBackground()
        return generation == sessionGeneration
    }

    func handleSceneDidEnterBackground() async {
        guard await suspendForSessionEnd() else { return }
        await presenceManager.handleAppDidEnterBackground()
    }

    private func syncJoinedRooms(_ joinedSet: Set<String>) {
        let toJoin = joinedSet.subtracting(runtimeJoinedRooms)
        let toLeave = runtimeJoinedRooms.subtracting(joinedSet)
        runtimeJoinedRooms = joinedSet

        bannerManager.start(for: Array(joinedSet))

        for roomID in toJoin {
            Task {
                await realtimeSocketService.joinRoom(roomID)
            }
        }

        for roomID in toLeave {
            Task {
                await realtimeSocketService.leaveRoom(roomID)
            }
        }
    }

    private func rejoinRuntimeRooms() {
        for roomID in runtimeJoinedRooms {
            Task {
                await realtimeSocketService.joinRoom(roomID)
            }
        }
    }
}

extension AppSessionRuntime: JoinedRoomsSessionRuntimeHandling {
    func replaceJoinedRooms(_ roomIDs: Set<String>) {
        syncJoinedRooms(roomIDs)
    }

    func addJoinedRoom(_ roomID: String) {
        guard !roomID.isEmpty else { return }
        syncJoinedRooms(runtimeJoinedRooms.union([roomID]))
    }

    func removeJoinedRoom(_ roomID: String) {
        guard !roomID.isEmpty else { return }
        syncJoinedRooms(runtimeJoinedRooms.subtracting([roomID]))
    }

    func clearJoinedRooms() {
        syncJoinedRooms([])
    }
}
