//
//  LoginManager+Bootstrapping.swift
//  OutPick
//
//  Created by 김가윤 on 2/3/26.
//

import UIKit

extension LoginManager: LoginBootstrappingProtocol {

    /// 초기화만 담당
    /// 호출 위치: AppCoordinator에서 Main(Tab) 라우팅 직후
    func bootstrapAfterLogin(
        joinedRoomsStore: JoinedRoomsSessionStoring,
        joinedRoomsRuntime: JoinedRoomsSessionRuntimeHandling
    ) async throws {
        let checkID = sessionCheckID
        let uid = try await ensureUserDocumentID()
        guard checkID == sessionCheckID, canonicalUserID == uid else { throw CancellationError() }

        // 1) 참여 방 선 주입
        let joinedRoomIDs = try await chatRoomRepository
            .fetchJoinedRoomList(userUID: uid)
            .filter { !$0.room.isClosed }
            .map(\.roomID)

        await MainActor.run {
            guard checkID == self.sessionCheckID, self.canonicalUserID == uid,
                  self.hasAuthenticatedIdentity else { return }
            joinedRoomsStore.replace(with: joinedRoomIDs)
            joinedRoomsRuntime.replaceJoinedRooms(Set(joinedRoomIDs))
        }

        // 2) 소켓 연결은 AppSessionRuntime이 인증 세션 시작 시 담당한다.
    }
}
