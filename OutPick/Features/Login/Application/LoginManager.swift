//
//  LoginManager.swift
//  OutPick
//
//  Created by 김가윤 on 10/29/24.
//

import Foundation
import FirebaseFirestore
import FirebaseAuth
import GoogleSignIn
import KakaoSDKAuth
import KakaoSDKUser

final class LoginManager {

    static let shared = LoginManager()

    private let authRepository: SocialAuthRepositoryProtocol
    let userProfileRepository: UserProfileRepositoryProtocol
    let chatRoomRepository: FirebaseChatRoomRepositoryProtocol

    private let keychainService = "GayoonKim.OutPick"
    private let authenticatedUserAccount = "AuthenticatedUser"

    // DI를 위한 이니셜라이저(테스트/스테이징에서 Mock 주입 가능)
    // - 참고: 운영 코드에서는 `LoginManager.shared`만 사용하면 됩니다.
    init(
        authRepository: SocialAuthRepositoryProtocol = DefaultSocialAuthRepository.live(),
        repositories: FirebaseRepositoryProviding = FirebaseRepositoryProvider.shared
    ) {
        self.authRepository = authRepository
        self.userProfileRepository = repositories.userProfileRepository
        self.chatRoomRepository = repositories.chatRoomRepository
    }

    private var userEmail: String = ""
    private var authUserKey: String = ""
    private var userDocumentID: String = ""
    private var hasResolvedUserDocumentID: Bool = false
    private(set) var authenticatedUser: AuthenticatedUser?

    var deviceIDListener: ListenerRegistration?
    private var replacementListener: ListenerRegistration?
    private var replacementWatchID: UUID?
    private var watchRecoveryTask: Task<Void, Never>?
    private var watchRetryDelay = 1
    private(set) var sessionCheckID = UUID()
    @MainActor private var sessionCheckTask: Task<DeviceSessionClient.Status, Never>?
    @MainActor private var checkingSessionID: UUID?
    @MainActor private(set) var activeSessionVersion: Int?
    private(set) var pendingLoginVersions = Set<Int>()
    private var sessionExitNotice: String?

    /// 강제 로그아웃이 필요할 때 AppCoordinator로 라우팅을 위임하기 위한 콜백
    /// - 참고: AppCoordinator에서 주입합니다.
    var onForceLogout: (() -> Void)?
    var onDeviceSessionReplaced: (@MainActor () -> Void)?
    var onDeviceSessionUnconfirmed: (@MainActor () -> Void)?
    var onNewDeviceLogin: (@MainActor (Int) -> Void)?
    var deviceSessions: DeviceSessionClient? { authRepository.deviceSessions }

    // MARK: - 중복 로그인 리스너 상태
    // Firestore 리스너는 attach 직후(캐시 → 서버) 여러 번 호출될 수 있어요.
    // 최소 1번이라도 remote deviceID == 내 deviceID를 확인한 뒤에만(활성화 상태 이후) 강제 로그아웃을 수행합니다.
    private var hasSeenOwnDeviceID: Bool = false
    private var didHandleKick: Bool = false

    // 중복 로그인 Alert가 떠있는 동안 재진입 방지
    private var isPresentingDuplicateAlert: Bool = false

    // onForceLogout 콜백은 어떤 경로로든 "최대 1회"만 호출되도록 보장
    private var didInvokeForceLogoutCallback: Bool = false

    var getUserEmail: String { userEmail }
    var canonicalUserID: String {
        if !userDocumentID.isEmpty {
            return userDocumentID
        }
        if !authUserKey.isEmpty {
            return authUserKey
        }
        if let uid = Auth.auth().currentUser?.uid, !uid.isEmpty {
            return uid
        }
        return ""
    }
    var hasAuthenticatedIdentity: Bool { !authUserKey.isEmpty }
    var getRoomStateUserKey: String {
        if !canonicalUserID.isEmpty {
            return canonicalUserID
        }
        return userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func setUserEmail(_ email: String) {
        self.userEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func setAuthenticatedUser(_ user: AuthenticatedUser) {
        sessionCheckID = UUID()
        if authenticatedUser?.identityKey != user.identityKey {
            stopDeviceSessionReplacementWatch()
            sessionExitNotice = nil
        }
        let normalizedIdentityKey = user.identityKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authenticatedUser = user
        self.authUserKey = normalizedIdentityKey
        self.userDocumentID = normalizedIdentityKey
        self.hasResolvedUserDocumentID = false
        self.userEmail = user.email ?? ""
        if let data = try? JSONEncoder().encode(user) {
            KeychainManager.shared.save(data, service: keychainService, account: authenticatedUserAccount)
        }
    }

    func setAuthUserKey(_ key: String) {
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authUserKey = normalizedKey
        self.userDocumentID = normalizedKey
        self.hasResolvedUserDocumentID = false
    }

    func clearAuthUserKey() {
        sessionCheckID = UUID()
        self.authUserKey = ""
        self.userDocumentID = ""
        self.hasResolvedUserDocumentID = false
        self.authenticatedUser = nil
    }

    func setUserDocumentID(_ id: String) {
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.userDocumentID != normalizedID {
            self.hasResolvedUserDocumentID = false
        }
        self.userDocumentID = normalizedID
    }

    func clearUserDocumentID() {
        self.userDocumentID = ""
        self.hasResolvedUserDocumentID = false
    }

    @MainActor
    func logout() {
        activeSessionVersion = nil
        clearSessionAndNotifyForceLogout(localKakaoLogout: deviceSessions != nil)
    }

    @MainActor
    func clearSessionForAccountDeletion() async {
        activeSessionVersion = nil
        sessionCheckID = UUID()
        stopDeviceSessionReplacementWatch()
        sessionExitNotice = nil
        deviceIDListener?.remove()
        deviceIDListener = nil
        hasSeenOwnDeviceID = false
        didHandleKick = false
        isPresentingDuplicateAlert = false
        didInvokeForceLogoutCallback = false

        let cacheAccount = profileCacheAccount(userDocumentID: userDocumentID)
        userEmail = ""
        authUserKey = ""
        userDocumentID = ""
        hasResolvedUserDocumentID = false
        authenticatedUser = nil

        KeychainManager.shared.delete(service: keychainService, account: cacheAccount)
        KeychainManager.shared.delete(service: keychainService, account: "UserProfile")
        KeychainManager.shared.delete(service: keychainService, account: authenticatedUserAccount)
        KeychainManager.shared.delete(service: "OutPick", account: "PersistentDeviceID")

        try? Auth.auth().signOut()
        GIDSignIn.sharedInstance.signOut()
        UserApi.shared.logout { error in
            if let error {
                print("Kakao account deletion logout error: \(error)")
            }
        }
        // 네트워크 응답과 무관하게 기기 안의 Kakao 토큰은 즉시 제거한다.
        AUTH.tokenManager.deleteToken()
    }

    private func profileCacheAccount(userDocumentID: String) -> String {
        let trimmed = userDocumentID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "UserProfile" : "UserProfile:\(trimmed)"
    }

    private func cachedAuthProvider() -> AuthProvider? {
        guard let data = KeychainManager.shared.read(
            service: keychainService,
            account: authenticatedUserAccount
        ) else {
            return nil
        }
        return try? JSONDecoder().decode(AuthenticatedUser.self, from: data).provider
    }

    // MARK: - 자동 로그인 체크

    func checkExistingLogin() async -> Bool {
        clearAuthUserKey()
        clearUserDocumentID()

        // 세션을 발급한 Firebase 사용자는 토큰 갱신이 지연되더라도 서버 상태 확인 경로로 보낸다.
        if deviceSessions != nil, let existing = authenticatedUserFromFirebaseCurrentUser() {
            setAuthenticatedUser(existing)
            return true
        }

        let providers: [AuthProvider]
        switch cachedAuthProvider() {
        case .kakao:
            providers = [.kakao]
        case .google:
            providers = [.google]
        case nil:
            providers = [.google, .kakao]
        }

        for provider in providers {
            let restoredUser: AuthenticatedUser?
            switch provider {
            case .google:
                restoredUser = await authRepository.restoreGoogleUserIfLoggedIn()
            case .kakao:
                restoredUser = await authRepository.restoreKakaoUserIfLoggedIn()
            }

            if let restoredUser {
                setAuthenticatedUser(restoredUser)
                return true
            }
        }
        return false
    }

    func ensureUserDocumentID() async throws -> String {
        if authenticatedUser == nil,
           let recoveredUser = authenticatedUserFromFirebaseCurrentUser() {
            setAuthenticatedUser(recoveredUser)
        }

        if let authenticatedUser, authenticatedUser.identityKey.isEmpty == false {
            let canonicalUserDocumentID = authenticatedUser.identityKey
            if userDocumentID != canonicalUserDocumentID {
                setUserDocumentID(canonicalUserDocumentID)
            }

            guard hasResolvedUserDocumentID == false else {
                return canonicalUserDocumentID
            }

            let resolved = try await userProfileRepository.resolveOrCreateUserDocumentID(
                authenticatedUser: authenticatedUser
            )
            guard self.authenticatedUser?.identityKey == authenticatedUser.identityKey,
                  self.authUserKey == canonicalUserDocumentID else { throw CancellationError() }
            setUserDocumentID(resolved)
            hasResolvedUserDocumentID = true
            return resolved
        }

        if !userDocumentID.isEmpty {
            return userDocumentID
        }

        guard !authUserKey.isEmpty else {
            throw FirebaseError.FailedToFetchProfile
        }

        return authUserKey
    }

    private func authenticatedUserFromFirebaseCurrentUser() -> AuthenticatedUser? {
        guard let currentUser = Auth.auth().currentUser else { return nil }
        let uid = currentUser.uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else { return nil }

        if uid.hasPrefix("kakao:") {
            let providerUserID = String(uid.dropFirst("kakao:".count))
            guard !providerUserID.isEmpty else { return nil }
            return AuthenticatedUser(
                identityKey: uid,
                provider: .kakao,
                providerUserID: providerUserID,
                email: currentUser.email
            )
        }

        if let googleProvider = currentUser.providerData.first(where: { $0.providerID == "google.com" }) {
            return AuthenticatedUser(
                identityKey: uid,
                provider: .google,
                providerUserID: googleProvider.uid,
                email: currentUser.email
            )
        }

        return nil
    }

    // MARK: - 중복 로그인

    /// 새 기기 로그인 시, users/{userDocumentID}/meta/session.deviceID를 내 deviceID로 갱신한다.
    /// 기존 기기는 리스너가 감지해서 로그아웃된다.
    func updateLogDevID() async throws {
        let deviceID = await UIDevice.persistentDeviceID
        let userDocumentID = try await ensureUserDocumentID()

        try await userProfileRepository.upsertDeviceID(
            userDocumentID: userDocumentID,
            email: getUserEmail,
            deviceID: deviceID
        )

        // 덮어쓰기 성공 후에만 리스너를 붙인다
        try await setupDevIDListener()
    }

    func setupDevIDListener() async throws {
        deviceIDListener?.remove()
        deviceIDListener = nil

        let userDocumentID = try await ensureUserDocumentID()

        let currentDeviceID = await UIDevice.persistentDeviceID
        self.hasSeenOwnDeviceID = false
        self.didHandleKick = false
        self.isPresentingDuplicateAlert = false
        self.didInvokeForceLogoutCallback = false

        deviceIDListener = userProfileRepository.listenToDeviceID(
            userDocumentID: userDocumentID,
            onUpdate: { [weak self] remoteDeviceID in
                guard let self else { return }
                
                guard let remote = remoteDeviceID, remote.isEmpty == false else { return }
                
                // 1) remote가 내 deviceID와 일치하면 "활성화 상태"(이후부터 불일치면 킥 처리)
                if remote == currentDeviceID {
                    self.hasSeenOwnDeviceID = true
                    return
                }
                
                // 2) attach 직후(캐시 → 서버) 초기 스냅샷에서 불일치가 먼저 올 수 있어요.
                // remote == local을 1번이라도 확인하기 전까지는 불일치를 무시해서 "새 기기"에서의 자기 킥을 방지합니다.
                if self.hasSeenOwnDeviceID == false {
                    return
                }
                
                // 3) 활성화 상태 이후 불일치가 오면 다른 기기 로그인으로 킥된 것으로 판단
                if self.didHandleKick { return }
                self.didHandleKick = true
                
                Task { @MainActor in
                    self.handleKickedByAnotherDevice()
                }
            },
            onError: { error in
                print("deviceID 리스너 오류: \(error.localizedDescription)")
            }
        )
    }

    // MARK: - 중복 로그인 로그아웃 처리

    @MainActor
    func startDeviceSessionReplacementWatch() {
        guard DeviceSessionClient.isEnabled, let uid = authenticatedUser?.identityKey,
              replacementWatchID == nil else { return }
        let watchID = UUID()
        replacementWatchID = watchID
        Task { @MainActor [weak self] in
            let listener = await DeviceSessionClient.observeReplacement(for: uid, onLogin: { [weak self] version in
                guard let self, self.replacementWatchID == watchID else { return }
                guard self.pendingLoginVersions.insert(version).inserted else { return }
                self.onNewDeviceLogin?(version)
            }, onUnconfirmed: { [weak self] in
                guard let self, self.replacementWatchID == watchID else { return }
                self.recoverSessionWatch(uid: uid, watchID: watchID)
            }) { [weak self] in
                guard let self, self.replacementWatchID == watchID else { return }
                self.handleConfirmedDeviceReplacement()
            }
            guard let self, self.replacementWatchID == watchID else {
                listener?.remove()
                return
            }
            self.replacementListener = listener
            if listener == nil {
                self.recoverSessionWatch(uid: uid, watchID: watchID)
            }
        }
    }

    @MainActor
    func acknowledgeLoginNotice(version: Int) {
        guard let uid = authenticatedUser?.identityKey,
              pendingLoginVersions.remove(version) != nil else { return }
        let key = DeviceSessionClient.loginNoticeKey(uid: uid)
        let defaults = UserDefaults.standard
        defaults.set(max(version, defaults.integer(forKey: key)), forKey: key)
    }

    @MainActor
    private func recoverSessionWatch(uid: String, watchID: UUID) {
        guard watchRecoveryTask == nil else { return }
        if activeSessionVersion != nil {
            activeSessionVersion = nil
            onDeviceSessionUnconfirmed?()
        }
        watchRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.replacementWatchID == watchID {
                let state = await self.recheckDeviceSession(uid: uid)
                guard self.replacementWatchID == watchID, !Task.isCancelled else { return }
                guard state == .active || state == .unavailable else { return }
                let delay = self.watchRetryDelay
                self.watchRetryDelay = min(30, delay * 2)
                do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                catch { return }
                if state == .active {
                    self.replacementListener?.remove()
                    self.replacementListener = nil
                    self.replacementWatchID = nil
                    self.watchRecoveryTask = nil
                    self.startDeviceSessionReplacementWatch()
                    return
                }
            }
        }
    }

    @MainActor
    func recheckDeviceSession(uid: String) async -> DeviceSessionClient.Status {
        guard let sessions = authRepository.deviceSessions else { return .active }
        guard authenticatedUser?.identityKey == uid else { return .unavailable }
        return await sharedSessionCheck { [self] checkID in
            await refreshSessionState(sessions, uid: uid, checkID: checkID)
        }
    }

    @MainActor
    func invalidateSessionChecks() {
        sessionCheckID = UUID()
    }

    @MainActor
    func sharedSessionCheck(
        _ check: @escaping @MainActor (UUID) async -> DeviceSessionClient.Status
    ) async -> DeviceSessionClient.Status {
        let checkID = sessionCheckID
        // 조회를 시작한 작업만 상태를 반영하고 진행 중인 조회를 정리한다.
        let task: Task<DeviceSessionClient.Status, Never>
        if checkingSessionID == checkID, let current = sessionCheckTask {
            task = current
        } else {
            task = Task { @MainActor in
                defer {
                    if checkingSessionID == checkID {
                        sessionCheckTask = nil
                        checkingSessionID = nil
                    }
                }
                return await check(checkID)
            }
            checkingSessionID = checkID
            sessionCheckTask = task
        }
        let status = await task.value
        // 종료를 확인한 작업은 로컬 로그아웃을 수행하면서 조회 세대도 바꾼다.
        if status == .ended, authenticatedUser == nil { return .ended }
        return checkID == sessionCheckID ? status : .unavailable
    }

    @MainActor
    private func refreshSessionState(
        _ sessions: DeviceSessionClient, uid: String, checkID: UUID
    ) async -> DeviceSessionClient.Status {
        let state = try? await sessions.sessionState()
        guard checkID == sessionCheckID, authenticatedUser?.identityKey == uid else { return .unavailable }
        if state == nil, let user = Auth.auth().currentUser, user.uid == uid,
           let token = try? await user.getIDTokenResult(), token.claims["outpickDeviceSession"] == nil,
           checkID == sessionCheckID, Auth.auth().currentUser === user {
            handleConfirmedDeviceReplacement()
            return .ended
        }
        guard checkID == sessionCheckID, authenticatedUser?.identityKey == uid else {
            return .unavailable
        }
        if state?.status == .ended {
            activeSessionVersion = nil
            handleConfirmedDeviceReplacement()
            return .ended
        }
        if state?.status == .pending, activeSessionVersion == nil {
            // 확정되지 않은 로그인만 정리하고 서버에 종료 요청을 보내지 않는다.
            sessionExitNotice = "로그인이 중단됐어요. 다시 로그인해 주세요."
            clearSessionAndNotifyForceLogout(localKakaoLogout: true)
            return .ended
        }
        guard let version = state?.version, version > 0 else {
            let wasActive = activeSessionVersion != nil
            activeSessionVersion = nil
            if wasActive { onDeviceSessionUnconfirmed?() }
            return state?.status == .deletionPending ? .deletionPending : .unavailable
        }
        activeSessionVersion = version
        startDeviceSessionReplacementWatch()
        return .active
    }

    @MainActor
    func writingSessionVersion() throws -> Int? {
        guard deviceSessions != nil else { return nil }
        guard let activeSessionVersion, hasAuthenticatedIdentity else { throw DeviceSessionError.sessionUnavailable }
        return activeSessionVersion
    }

    @MainActor
    func mediaSessionReplacementHandler() -> @MainActor () -> Void {
        let checkID = sessionCheckID
        let uid = authenticatedUser?.identityKey
        return { [weak self] in
            guard let self, DeviceSessionClient.isEnabled, let uid,
                  self.authenticatedUser?.identityKey == uid, self.sessionCheckID == checkID else { return }
            self.handleConfirmedDeviceReplacement()
        }
    }

    @MainActor
    func handleDeviceReplacement(uid: String, operationID: String) async {
        guard DeviceSessionClient.isEnabled, let user = Auth.auth().currentUser,
              authenticatedUser?.identityKey == uid, user.uid == uid,
              let token = try? await user.getIDTokenResult(),
              (token.claims["outpickDeviceSession"] as? String) == operationID,
              Auth.auth().currentUser === user else { return }
        handleConfirmedDeviceReplacement()
    }

    @MainActor
    private func handleConfirmedDeviceReplacement() {
        guard authenticatedUser != nil else { return }
        activeSessionVersion = nil
        onDeviceSessionReplaced?()
        sessionExitNotice = "이 기기의 세션이 종료되어 로그아웃됐어요. 다시 로그인해 주세요."
        clearSessionAndNotifyForceLogout(localKakaoLogout: true)
    }

    func takeSessionExitNotice() -> String? {
        defer { sessionExitNotice = nil }
        return sessionExitNotice
    }

    private func stopDeviceSessionReplacementWatch() {
        pendingLoginVersions.removeAll()
        watchRecoveryTask?.cancel()
        watchRecoveryTask = nil
        watchRetryDelay = 1
        replacementWatchID = nil
        replacementListener?.remove()
        replacementListener = nil
    }

    @MainActor
    private func handleKickedByAnotherDevice() {
        // Alert 표시 중이면 중복 표시/상태 꼬임 방지
        if isPresentingDuplicateAlert { return }
        isPresentingDuplicateAlert = true

        // 중복 호출 방지
        deviceIDListener?.remove()
        deviceIDListener = nil

        AlertManager.showDuplicateLoginAlert { [weak self] in
            guard let self else { return }
            self.clearSessionAndNotifyForceLogout()
        }
    }

    private func clearSessionAndNotifyForceLogout(localKakaoLogout: Bool = false) {
        sessionCheckID = UUID()
        stopDeviceSessionReplacementWatch()
        let cacheAccount = profileCacheAccount(userDocumentID: self.userDocumentID)

        // 세션 정리
        self.userEmail = ""
        self.authUserKey = ""
        self.userDocumentID = ""
        self.hasResolvedUserDocumentID = false
        self.authenticatedUser = nil

        // 콜백 재사용을 위해 플래그 초기화
        self.didInvokeForceLogoutCallback = false

        // 어떤 경로로든(즉시 호출/타임아웃/Kakao completion) onForceLogout는 최대 1회만 실행
        // 비동기 큐/타이머에서 늦게 실행돼도 self가 해제되면 아무 일도 하지 않도록 약한 참조로 보수적으로 캡처
        let invokeForceLogoutOnce: () -> Void = { [weak self] in
            guard let self else { return }
            if self.didInvokeForceLogoutCallback { return }
            self.didInvokeForceLogoutCallback = true

            // 강제 로그아웃 라우팅이 확정되는 시점에 Alert 재진입 방지 플래그도 정리
            self.isPresentingDuplicateAlert = false

            self.onForceLogout?()
        }

        // 캐시 삭제
        KeychainManager.shared.delete(service: keychainService, account: cacheAccount)
        KeychainManager.shared.delete(service: keychainService, account: "UserProfile")
        KeychainManager.shared.delete(service: keychainService, account: authenticatedUserAccount)

        // Firebase/Google 로그아웃
        do { try Auth.auth().signOut() } catch { print("Firebase signOut error: \(error)") }
        GIDSignIn.sharedInstance.signOut()

        if localKakaoLogout {
            AUTH.tokenManager.deleteToken()
            invokeForceLogoutOnce()
            return
        }

        // UX/루트 라우팅은 외부 SDK completion에 묶지 않고 즉시 보장
        DispatchQueue.main.async {
            invokeForceLogoutOnce()
        }

        // 안전망(1초) — Kakao logout completion이 오지 않아도 라우팅이 보장되도록
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            invokeForceLogoutOnce()
        }

        // Kakao 로그아웃 (토큰 없어도 에러 무시)
        UserApi.shared.logout { error in
            if let error { print("Kakao logout error: \(error)") }

            DispatchQueue.main.async {
                invokeForceLogoutOnce()
            }
        }
    }
}
