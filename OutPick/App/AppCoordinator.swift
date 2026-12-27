//
//  AppCoordinator.swift
//  OutPick
//
//  Created by 김가윤 on 2/3/26.
//

import Combine
import UIKit
import FirebaseAuth

@MainActor
final class AppCoordinator {
    static weak var activeCoordinator: AppCoordinator?

    private let window: UIWindow
    private weak var currentWindowScene: UIWindowScene?
    private weak var mainTabController: MainTabBarController?

    private let lookbookProvider: LookbookRepositoryProvider
    private var lookbookContainer: LookbookContainer?
    private var chatContainer: ChatContainer?
    private let joinedRoomsStore: JoinedRoomsSessionStore
    private let socialAuthRepository: SocialAuthRepositoryProtocol
    private let currentUserSessionStore: CurrentUserSessionStore
    private let currentUserStylePreferenceStore: CurrentUserStylePreferenceStore
    private let currentUserProvider: any CurrentUserProviding
    private let recentSearchStore: RoomRecentSearchStore
    private let realtimeSocketService: RealtimeSocketService
    private let avatarImageManager: AvatarImageManaging
    private let appSessionRuntime: AppSessionRuntime
    private var logoutRouteID: UUID?
    private var logoutCheckID: UUID?
    private var logoutReconnect: AnyCancellable?
    private weak var logoutRetryAlert: UIAlertController?
    private weak var loginNoticeAlert: UIAlertController?
    private var loginNoticeRetry: Task<Void, Never>?
    private let network = NWPathNetworkStatusProvider()
    private var reconnectObserver: AnyCancellable?
    private var needsForegroundRecovery = false
    private var sceneGeneration = 0
    private let chatPersistence: ChatPersistenceProvider
    private var localChatSession: ChatLocalSession?
    private let rolloutDecisionUseCase: LoadAppRolloutDecisionUseCase
    private let appFeatureGateStore: AppFeatureGateStore
    private let userBlockVisibilityStore: UserBlockVisibilityStore
    private let userBlockSessionController: UserBlockSessionController
    private let userBlockRepository: any UserBlockRepositoryProtocol
    private var sessionResetTask: Task<Void, Never>?
    private var authenticatedRouteID = UUID()
    private var hasCompletedInitialRolloutCheck = false
    
    private var profileCoordinator: ProfileCoordinator?

    // Profile flow DI
    private let userProfileRepository: UserProfileRepositoryProtocol
    private let publicProfileRepository: UserPublicProfileRepositoryProtocol
    private let loadCurrentUserBootstrapUseCase: LoadCurrentUserBootstrapUseCase
    private let styleMoodRepository: StyleMoodRepositoryProtocol
    private let checkNicknameAvailabilityUseCase: CheckNicknameAvailabilityUseCase
    private let completeOnboardingUseCase: CompleteOnboardingUseCase
    private let updatePublicProfileUseCase: UpdatePublicProfileUseCase
    private let updateStylePreferencesUseCase: UpdateStylePreferencesUseCase
    private let requestAccountDeletionUseCase: RequestAccountDeletionUseCase
    private let cancelAccountDeletionUseCase: CancelAccountDeletionUseCase
    private let loadAccountDeletionStatusUseCase: LoadAccountDeletionStatusUseCase
    private let accountDeletionLocalDataScrubber: AccountDeletionLocalDataScrubbing
    private let accountRepository: CurrentUserAccountRepositoryProtocol

    // 로그인 화면이 이미 떠있는데 또 showLogin()을 타는 걸 막기 위한 플래그
    private var isShowingLogin: Bool = false

    init(
        window: UIWindow,
        lookbookProvider: LookbookRepositoryProvider,
        userProfileRepository: UserProfileRepositoryProtocol,
        publicProfileRepository: UserPublicProfileRepositoryProtocol,
        loadCurrentUserBootstrapUseCase: LoadCurrentUserBootstrapUseCase,
        styleMoodRepository: StyleMoodRepositoryProtocol,
        checkNicknameAvailabilityUseCase: CheckNicknameAvailabilityUseCase,
        completeOnboardingUseCase: CompleteOnboardingUseCase,
        updatePublicProfileUseCase: UpdatePublicProfileUseCase,
        updateStylePreferencesUseCase: UpdateStylePreferencesUseCase,
        requestAccountDeletionUseCase: RequestAccountDeletionUseCase,
        cancelAccountDeletionUseCase: CancelAccountDeletionUseCase,
        loadAccountDeletionStatusUseCase: LoadAccountDeletionStatusUseCase,
        accountDeletionLocalDataScrubber: AccountDeletionLocalDataScrubbing,
        accountRepository: CurrentUserAccountRepositoryProtocol,
        joinedRoomsStore: JoinedRoomsSessionStore,
        socialAuthRepository: SocialAuthRepositoryProtocol,
        currentUserSessionStore: CurrentUserSessionStore,
        currentUserStylePreferenceStore: CurrentUserStylePreferenceStore,
        currentUserProvider: any CurrentUserProviding,
        recentSearchStore: RoomRecentSearchStore,
        realtimeSocketService: RealtimeSocketService,
        avatarImageManager: AvatarImageManaging,
        appSessionRuntime: AppSessionRuntime,
        chatPersistence: ChatPersistenceProvider,
        rolloutDecisionUseCase: LoadAppRolloutDecisionUseCase,
        appFeatureGateStore: AppFeatureGateStore,
        userBlockVisibilityStore: UserBlockVisibilityStore,
        userBlockSessionController: UserBlockSessionController,
        userBlockRepository: any UserBlockRepositoryProtocol
    ) {
        self.window = window
        self.lookbookProvider = lookbookProvider
        self.userProfileRepository = userProfileRepository
        self.publicProfileRepository = publicProfileRepository
        self.loadCurrentUserBootstrapUseCase = loadCurrentUserBootstrapUseCase
        self.styleMoodRepository = styleMoodRepository
        self.checkNicknameAvailabilityUseCase = checkNicknameAvailabilityUseCase
        self.completeOnboardingUseCase = completeOnboardingUseCase
        self.updatePublicProfileUseCase = updatePublicProfileUseCase
        self.updateStylePreferencesUseCase = updateStylePreferencesUseCase
        self.requestAccountDeletionUseCase = requestAccountDeletionUseCase
        self.cancelAccountDeletionUseCase = cancelAccountDeletionUseCase
        self.loadAccountDeletionStatusUseCase = loadAccountDeletionStatusUseCase
        self.accountDeletionLocalDataScrubber = accountDeletionLocalDataScrubber
        self.accountRepository = accountRepository
        self.joinedRoomsStore = joinedRoomsStore
        self.socialAuthRepository = socialAuthRepository
        self.currentUserSessionStore = currentUserSessionStore
        self.currentUserStylePreferenceStore = currentUserStylePreferenceStore
        self.currentUserProvider = currentUserProvider
        self.recentSearchStore = recentSearchStore
        self.realtimeSocketService = realtimeSocketService
        self.avatarImageManager = avatarImageManager
        self.appSessionRuntime = appSessionRuntime
        self.chatPersistence = chatPersistence
        self.rolloutDecisionUseCase = rolloutDecisionUseCase
        self.appFeatureGateStore = appFeatureGateStore
        self.userBlockVisibilityStore = userBlockVisibilityStore
        self.userBlockSessionController = userBlockSessionController
        self.userBlockRepository = userBlockRepository
        self.window.backgroundColor = OutPickTheme.ColorToken.backgroundBase
        Self.activeCoordinator = self
        network.startMonitoring()
        reconnectObserver = network.statusPublisher.map(\.isOnline).removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] online in
                Task { @MainActor in
                    guard let self, self.logoutRouteID == nil else { return }
                    if !online {
                        guard self.localChatSession != nil else { return }
                        self.sceneGeneration += 1
                        self.needsForegroundRecovery = true
                        self.chatContainer?.pauseForNetworkLoss()
                        return
                    }
                    guard self.needsForegroundRecovery else { return }
                    self.chatContainer?.beginMediaReconnection()
                    await self.resumeForegroundSession()
                }
            }
    }

    @MainActor
    func start(windowScene: UIWindowScene) {
        self.currentWindowScene = windowScene
        recentSearchStore.resumePendingDeletion()

        // 앱 시작 시 강제 로그아웃 콜백 설치(메인 탭/프로필 플로우에서 사용)
        installForceLogoutHandler()

        setRoot(BootLoadingViewController(), animated: true)

        #if DEBUG
        if routeForUITestAuthenticatedSessionIfNeeded() {
            return
        }
        #endif

        Task { [weak self] in
            guard let self else { return }

            await ChatAttachmentImageService.removeExpiredCacheEntries(at: Date())

            guard await self.applyCurrentRolloutDecision() else { return }
            self.hasCompletedInitialRolloutCheck = true

            if self.accountDeletionLocalDataScrubber.requiresRetry {
                try? await self.accountDeletionLocalDataScrubber.scrub()
            }

            do {
                if let receipt = try self.loadAccountDeletionStatusUseCase.storedReceipt() {
                    self.showDeletionPending(
                        receipt: receipt,
                        expectedUser: nil,
                        provider: receipt.provider
                    )
                    return
                }
            } catch {
                print("[AppCoordinator] deletion receipt load failed. error=\(error)")
            }

            let ok = await LoginManager.shared.checkExistingLogin()
            if ok {
                await self.routeAfterAuthenticated()
            } else {
                await MainActor.run { self.showLogin(windowScene: windowScene) }
            }
        }
    }

    private func installForceLogoutHandler() {
        LoginManager.shared.onNewDeviceLogin = { [weak self] _ in
            self?.showNextLoginNotice()
        }
        LoginManager.shared.onDeviceSessionUnconfirmed = { [weak self] in
            guard let self, self.localChatSession != nil, self.logoutRouteID == nil else { return }
            self.needsForegroundRecovery = true
            self.chatContainer?.pauseMediaForSessionCheck()
            let generation = self.sceneGeneration
            Task { @MainActor [weak self] in
                guard let self, generation == self.sceneGeneration, self.needsForegroundRecovery,
                      self.network.currentStatus.isOnline else { return }
                await self.resumeForegroundSession()
            }
        }
        LoginManager.shared.onDeviceSessionReplaced = { [weak self] in
            guard let self else { return }
            chatContainer?.invalidateMessageCacheSession()
            if localChatSession == nil {
                let account = LoginManager.shared.canonicalUserID
                let previous = sessionResetTask
                sessionResetTask = Task { [weak self] in
                    await previous?.value
                    try? await self?.chatPersistence.outboxStore.endStoredSession(accountID: account)
                }
            }
        }
        // 강제 로그아웃 이벤트는 콜백으로 수신해 루트 라우팅을 변경
        LoginManager.shared.onForceLogout = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // 이미 로그인 화면이면 중복 라우팅 방지
                if self.isShowingLogin { return }

                guard let scene = self.window.windowScene ?? self.currentWindowScene else { return }
                self.showLogin(windowScene: scene)
            }
        }
    }

    private func showNextLoginNotice() {
        let login = LoginManager.shared
        guard let version = login.pendingLoginVersions.min(), let sessions = login.deviceSessions,
              login.activeSessionVersion != nil, logoutRouteID == nil, loginNoticeAlert == nil,
              let tab = mainTabController, window.rootViewController === tab,
              window.windowScene?.activationState == .foregroundActive else { return }
        guard let presenter = tab.activeContentViewController, presenter.viewIfLoaded?.window === window,
              !(presenter is UIAlertController), !presenter.isBeingDismissed, !presenter.isBeingPresented,
              presenter.presentedViewController == nil else {
            // 시트와 다른 알림이 닫혀도 메인 탭의 viewDidAppear가 다시 호출되지 않을 수 있다.
            guard loginNoticeRetry == nil else { return }
            loginNoticeRetry = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.loginNoticeRetry = nil
                self.showNextLoginNotice()
            }
            return
        }
        let alert = UIAlertController(
            title: "새 기기에서 로그인했어요",
            message: "본인이 아니라면 로그인한 기기 목록에서 해당 기기를 로그아웃해 주세요.",
            preferredStyle: .alert
        )
        let finish: (Bool) -> Void = { [weak self, weak alert, weak tab] showDevices in
            guard let self, let alert, let tab, self.loginNoticeAlert === alert,
                  self.window.rootViewController === tab else { return }
            // 화면 전환으로 사라진 안내는 다음 화면에서 다시 표시할 수 있게 남겨 둔다.
            login.acknowledgeLoginNotice(version: version)
            Task { @MainActor in
                await self.dismissAlert(alert)
                guard self.loginNoticeAlert === alert, self.window.rootViewController === tab else { return }
                self.loginNoticeAlert = nil
                if showDevices, let presenter = tab.activeContentViewController {
                    MyPageCoordinator.showDevices(from: presenter, sessions: sessions)
                }
                self.showNextLoginNotice()
            }
        }
        alert.addAction(UIAlertAction(title: "닫기", style: .cancel) { _ in finish(false) })
        alert.addAction(UIAlertAction(title: "기기 목록", style: .default) { _ in finish(true) })
        loginNoticeAlert = alert
        presenter.present(alert, animated: true)
    }

    private func routeAfterAuthenticated() async {
        let routeID = UUID()
        authenticatedRouteID = routeID
        print("[AppCoordinator] routeAfterAuthenticated identity=\(LoginManager.shared.canonicalUserID)")
        await sessionResetTask?.value
        guard routeID == authenticatedRouteID else { return }
        sessionResetTask = nil
        isShowingLogin = false
        installForceLogoutHandler()
        let status = await LoginManager.shared.recheckDeviceSession(uid: LoginManager.shared.canonicalUserID)
        guard routeID == authenticatedRouteID else { return }
        if status == .deletionPending, let user = LoginManager.shared.authenticatedUser {
            recentSearchStore.recordConfirmedDeletion(accountID: user.identityKey)
            showDeletionPending(receipt: try? loadAccountDeletionStatusUseCase.storedReceipt(),
                                expectedUser: user, provider: user.provider)
            return
        }
        if status == .unavailable {
            await MainActor.run { self.showAuthenticatedBootstrapFailure() }
            return
        }
        guard status == .active else { return }
        await MainActor.run { self.setRoot(BootLoadingViewController(), animated: false) }

        do {
            let userID = try await LoginManager.shared.ensureUserDocumentID()
            guard routeID == authenticatedRouteID else { return }
            if let version = LoginManager.shared.activeSessionVersion, LoginManager.shared.deviceSessions != nil {
                let session = ChatLocalSession(accountID: userID, version: version)
                try await chatPersistence.outboxStore.activate(session)
                guard routeID == authenticatedRouteID else { return }
                localChatSession = session
            }
            await avatarImageManager.transitionAvatarSession(to: userID)
            let outcome = try await loadCurrentUserBootstrapUseCase.execute(userID: userID)

            if outcome.canEnterUserGeneratedContent {
                try await userBlockSessionController.bootstrap(userID: userID)
            }
            guard routeID == authenticatedRouteID else { return }

            switch outcome {
            case .ready(let account, let publicProfile):
            print("[AppCoordinator] complete profile found. Showing main tab.")
            await MainActor.run {
                self.currentUserSessionStore.replaceProfile(publicProfile)
                self.currentUserStylePreferenceStore.replace(
                    selectedMoodIDs: account.selectedMoodIDs
                )
                _ = self.ensureChatContainer()
                self.prewarmLookbookHome()
            }

            // 새 기기 로그인 = 기존 기기 로그아웃 정책 시작점
            if !DeviceSessionClient.isEnabled {
                do {
                    try await LoginManager.shared.updateLogDevID()
                } catch {
                    print("updateLogDevID 실패: \(error)")
                }
            }

            do {
                try await LoginManager.shared.bootstrapAfterLogin(
                    joinedRoomsStore: joinedRoomsStore,
                    joinedRoomsRuntime: appSessionRuntime,
                )
            } catch {
                print("bootstrapAfterLogin 실패: \(error)")
            }

            guard routeID == authenticatedRouteID else { return }
            await MainActor.run { self.showMainTab() }

            case .restricted(let state, let account, let publicProfile):
                print("[AppCoordinator] account activity is restricted.")
                if let account, let publicProfile {
                    await MainActor.run {
                        self.currentUserSessionStore.replaceProfile(publicProfile)
                        self.currentUserStylePreferenceStore.replace(
                            selectedMoodIDs: account.selectedMoodIDs
                        )
                        _ = self.ensureChatContainer()
                        self.showMainTab()
                        self.showRestrictionNotice(state)
                    }
                } else {
                    await MainActor.run { self.showModerationNotice(state) }
                }

            case .suspended(let state):
                print("[AppCoordinator] account is suspended.")
                await MainActor.run { self.showModerationNotice(state) }

            case .needsOnboarding:
                print("[AppCoordinator] account is missing/incomplete. Showing onboarding.")
                await MainActor.run { self.showProfileFlow(userID: userID) }

            case .deletionPending:
                print("[AppCoordinator] account deletion is pending.")
                recentSearchStore.recordConfirmedDeletion(accountID: userID)
                await MainActor.run {
                    guard let authenticatedUser = LoginManager.shared.authenticatedUser else {
                        if let scene = self.window.windowScene ?? self.currentWindowScene {
                            self.showLogin(windowScene: scene)
                        }
                        return
                    }
                    let receipt = try? self.loadAccountDeletionStatusUseCase.storedReceipt()
                    self.showDeletionPending(
                        receipt: receipt,
                        expectedUser: authenticatedUser,
                        provider: receipt?.provider ?? authenticatedUser.provider
                    )
                }
            }
        } catch {
            guard routeID == authenticatedRouteID else { return }
            print("[AppCoordinator] bootstrap failed. error=\(error)")
            await MainActor.run { self.showAuthenticatedBootstrapFailure() }
        }
    }

    @MainActor
    func requestLogout() {
        guard logoutRouteID == nil else { return }
        guard network.currentStatus.isOnline else {
            showLogoutFailure()
            return
        }
        installForceLogoutHandler()
        guard let sessions = LoginManager.shared.deviceSessions else {
            LoginManager.shared.logout()
            return
        }
        let routeID = authenticatedRouteID
        logoutRouteID = routeID
        sceneGeneration += 1
        needsForegroundRecovery = false
        window.rootViewController?.view.isUserInteractionEnabled = false
        chatContainer?.pauseMediaForSessionCheck()
        Task { [weak self] in
            guard let self else { return }
            await appSessionRuntime.suspendForSessionEnd()
            guard routeID == authenticatedRouteID else { return }
            let status = await sessions.finishLocalLogout()
            guard routeID == authenticatedRouteID else { return }
            // 종료 요청 전에 시작한 조회가 뒤늦게 도착해도 송수신을 재개하지 않는다.
            LoginManager.shared.invalidateSessionChecks()
            if status == .unavailable {
                logoutReconnect = network.statusPublisher.map(\.isOnline).removeDuplicates()
                    .dropFirst().filter { $0 }.sink { [weak self] _ in
                        Task { @MainActor in await self?.resolvePendingLogout() }
                    }
                showPendingLogoutRetry()
            } else {
                await finishLogout(status)
            }
        }
    }

    private func resolvePendingLogout() async {
        guard let routeID = logoutRouteID, routeID == authenticatedRouteID,
              logoutReconnect != nil, logoutCheckID == nil else { return }
        // 네트워크 복구, 직접 재시도와 전면 복귀가 겹쳐도 현재 종료 요청만 재확인한다.
        let checkID = UUID()
        logoutCheckID = checkID
        let status = await LoginManager.shared.recheckDeviceSession(uid: LoginManager.shared.canonicalUserID)
        guard logoutCheckID == checkID, logoutRouteID == routeID, routeID == authenticatedRouteID else { return }
        logoutCheckID = nil
        if status == .unavailable {
            showPendingLogoutRetry()
            return
        }
        await finishLogout(status)
    }

    private func finishLogout(_ status: DeviceSessionClient.Status) async {
        logoutCheckID = nil
        logoutReconnect = nil
        logoutRouteID = nil
        window.rootViewController?.view.isUserInteractionEnabled = true
        let retryAlert = logoutRetryAlert
        logoutRetryAlert = nil
        guard status == .active, window.windowScene?.activationState == .foregroundActive else {
            retryAlert?.dismiss(animated: false)
            if status == .ended, LoginManager.shared.hasAuthenticatedIdentity { LoginManager.shared.logout() }
            return
        }
        await resumeAfterFailedLogout(dismissing: retryAlert)
    }

    func resumeAfterFailedLogout(dismissing retryAlert: UIAlertController?) async {
        let routeID = authenticatedRouteID
        let generation = sceneGeneration
        async let dismissal: Void = dismissAlert(retryAlert)
        await resumeForegroundSession(confirmed: true)
        await dismissal
        guard routeID == authenticatedRouteID, generation == sceneGeneration, logoutRouteID == nil,
              !isShowingLogin, window.windowScene?.activationState == .foregroundActive else { return }
        showLogoutFailure()
    }

    private func dismissAlert(_ alert: UIAlertController?) async {
        guard let alert, alert.presentingViewController != nil else { return }
        if alert.isBeingDismissed, let transition = alert.transitionCoordinator {
            await withCheckedContinuation { continuation in
                let registered = transition.animate(alongsideTransition: nil) { _ in continuation.resume() }
                if !registered { continuation.resume() }
            }
            return
        }
        // 닫히는 안내창이 새 안내의 표시 대상으로 선택되지 않도록 완료를 기다린다.
        await withCheckedContinuation { continuation in
            alert.dismiss(animated: false) { continuation.resume() }
        }
    }

    private func showLogoutFailure() {
        guard let presenter = AlertManager.topViewController(base: window.rootViewController) else { return }
        AlertManager.showAlertNoHandler(title: "로그아웃 실패",
            message: "로그아웃하지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요.", viewController: presenter)
    }

    private func showPendingLogoutRetry() {
        guard let presenter = AlertManager.topViewController(base: window.rootViewController),
              presenter !== logoutRetryAlert else { return }
        let alert = UIAlertController(title: "로그아웃 상태 확인",
            message: "인터넷 연결을 확인한 뒤 다시 시도해 주세요.", preferredStyle: .alert)
        logoutRetryAlert = alert
        alert.addAction(UIAlertAction(title: "다시 시도", style: .default) { [weak self] _ in
            self?.logoutRetryAlert = nil
            Task { @MainActor in await self?.resolvePendingLogout() }
        })
        presenter.present(alert, animated: true)
    }

    @MainActor
    func handleLoginSuccess(_ authenticatedUser: AuthenticatedUser) {
        LoginManager.shared.setAuthenticatedUser(authenticatedUser)
        Task { [weak self] in
            guard let self else { return }
            await self.routeAfterAuthenticated()
        }
    }

    // MARK: - 화면 전환

    @MainActor
    private func showLogin(windowScene: UIWindowScene) {
        logoutCheckID = nil
        logoutRouteID = nil
        logoutReconnect = nil
        window.rootViewController?.view.isUserInteractionEnabled = true
        needsForegroundRecovery = false
        authenticatedRouteID = UUID()
        self.joinedRoomsStore.clear()
        self.appSessionRuntime.clearJoinedRooms()
        self.currentUserSessionStore.clear()
        self.currentUserStylePreferenceStore.clear()
        self.userBlockSessionController.stop()

        let closingSession = localChatSession
        localChatSession = nil
        let previousReset = sessionResetTask
        sessionResetTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await previousReset?.value
            await self.avatarImageManager.transitionAvatarSession(to: nil)
            await self.appSessionRuntime.stopAuthenticatedSession()
            if let closingSession {
                // 정리를 끝내지 못하면 다음 세션 활성화 시 같은 작업을 다시 수행한다.
                try? await self.chatPersistence.outboxStore.end(closingSession)
            }
        }

        self.profileCoordinator = nil
        self.lookbookContainer = nil
        self.chatContainer?.invalidateMessageCacheSession()
        self.chatContainer = nil
        self.mainTabController = nil
        // 로그인 화면으로 들어갈 땐 강제로그아웃 콜백을 해제해도 됨(이미 로그아웃 상태/또는 루트가 로그인)
        // 중복 라우팅(콜백 재호출) 방지 목적
        LoginManager.shared.onForceLogout = nil
        LoginManager.shared.onDeviceSessionReplaced = nil
        LoginManager.shared.onNewDeviceLogin = nil

        // 이미 로그인 화면이면 또 갈 필요 없음
        if isShowingLogin { return }
        isShowingLogin = true

        if window.windowScene == nil { window.windowScene = windowScene }

        let loginVC = LoginCompositionRoot.makeLoginViewController(
            authRepository: socialAuthRepository,
            sessionExitNotice: LoginManager.shared.takeSessionExitNotice(),
            onLoginSuccess: { [weak self] authenticatedUser in
                guard let self else { return }
                LoginManager.shared.setAuthenticatedUser(authenticatedUser)

                Task { [weak self] in
                    guard let self else { return }
                    await self.routeAfterAuthenticated()
                }
            }
        )

        let nav = UINavigationController(rootViewController: loginVC)
        nav.isNavigationBarHidden = true
        setRoot(nav, animated: true)
    }

    @MainActor
    private func showMainTab(initialTabIndex: Int? = nil) {
        // 메인 탭으로 들어가면 다시 콜백을 설치(강제 로그아웃 처리 활성화)
        isShowingLogin = false
        self.profileCoordinator = nil
        installForceLogoutHandler()

        // 메인 탭 수명 동안 LookbookContainer(공유 VM/캐시)를 유지
        let lbcontainer = ensureLookbookContainer()
        let chatContainer = ensureChatContainer()

        // 탭 조립은 MainTabCompositionRoot가 담당 (CustomTabBarVC는 룩북을 모름)
        let tab = MainTabCompositionRoot.makeMainTab(
            lookbookContainer: lbcontainer,
            chatContainer: chatContainer,
            currentUserProvider: currentUserProvider,
            myPageContainer: makeMyPageContainer()
        )
        self.mainTabController = tab
        tab.onDidAppear = { [weak self] in self?.showNextLoginNotice() }

        setRoot(tab, animated: true)
        if let initialTabIndex {
            tab.selectTab(initialTabIndex)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.appSessionRuntime.startAuthenticatedSession(
                joinedRoomsStore: self.joinedRoomsStore,
            )
            self.consumePendingNotificationRouteIfPossible()
        }
    }

    @MainActor
    private func showProfileFlow(userID: String) {
        let routeID = authenticatedRouteID
        print("[AppCoordinator] showProfileFlow")
        isShowingLogin = false
        installForceLogoutHandler()

        let nav = UINavigationController()
        nav.isNavigationBarHidden = true
        nav.view.backgroundColor = OutPickTheme.ColorToken.backgroundBase

        self.profileCoordinator = ProfileCoordinator(
            navigationController: nav,
            userID: userID,
            moodRepository: styleMoodRepository,
            checkNicknameAvailabilityUseCase: checkNicknameAvailabilityUseCase,
            completeOnboardingUseCase: completeOnboardingUseCase,
            onCompleted: { [weak self] outcome in
                Task { @MainActor [weak self] in
                    guard let self, routeID == self.authenticatedRouteID,
                          LoginManager.shared.hasAuthenticatedIdentity else { return }
                    self.currentUserSessionStore.replaceProfile(outcome.publicProfile)
                    self.currentUserStylePreferenceStore.replace(
                        selectedMoodIDs: outcome.account.selectedMoodIDs
                    )
                    _ = self.ensureChatContainer()
                    do {
                        try await LoginManager.shared.bootstrapAfterLogin(
                            joinedRoomsStore: self.joinedRoomsStore,
                            joinedRoomsRuntime: self.appSessionRuntime,
                        )
                    } catch {
                        print("bootstrapAfterLogin 실패(프로필 완료): \(error)")
                    }
                    guard routeID == self.authenticatedRouteID,
                          LoginManager.shared.hasAuthenticatedIdentity else { return }
                    self.prewarmLookbookHome()
                    self.showMainTab()
                    if outcome.avatarUploadFailed {
                        self.showAvatarUploadWarning()
                    }
                }
            }
        )
        self.profileCoordinator?.start()

        setRoot(nav, animated: true)
    }

    @MainActor
    private func showAuthenticatedBootstrapFailure() {
        let failure = AppBootstrapFailureViewController { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                await self?.routeAfterAuthenticated()
            }
        }
        setRoot(failure, animated: true)
    }

    @MainActor
    private func showRestrictionNotice(_ state: CurrentUserModerationState) {
        guard let presenter = mainTabController else { return }
        let message: String
        if let restrictedUntil = state.restrictedUntil {
            message = "새 게시물과 메시지 작성은 \(restrictedUntil.formatted(date: .long, time: .shortened))까지 제한돼요."
        } else {
            message = "새 게시물과 메시지 작성이 일시적으로 제한돼요."
        }
        let alert = UIAlertController(
            title: "활동이 제한되었어요",
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "확인", style: .default))
        presenter.present(alert, animated: true)
    }

    @MainActor
    private func showModerationNotice(_ state: CurrentUserModerationState) {
        clearAuthenticatedRuntimeForDeletionPending()
        installForceLogoutHandler()
        let navigationController = UINavigationController()
        let notice = ModerationNoticeViewController(
            state: state,
            onDeleteAccount: { [weak self, weak navigationController] in
                guard let self,
                      let navigationController,
                      let authenticatedUser = LoginManager.shared.authenticatedUser else { return }
                let viewModel = AccountDeletionViewModel(
                    expectedUser: authenticatedUser,
                    requestUseCase: self.requestAccountDeletionUseCase
                )
                viewModel.onAccepted = { [weak self] outcome, expectedUser in
                    self?.handleAccountDeletionAccepted(
                        outcome: outcome,
                        expectedUser: expectedUser
                    )
                }
                navigationController.pushViewController(
                    AccountDeletionConfirmationViewController(viewModel: viewModel),
                    animated: true
                )
            },
            onLogout: { [weak self] in
                self?.requestLogout()
            }
        )
        navigationController.setViewControllers([notice], animated: false)
        setRoot(navigationController, animated: true)
    }

    @MainActor
    private func showDeletionPending(
        receipt: AccountDeletionReceipt?,
        expectedUser: AuthenticatedUser?,
        provider: AuthProvider
    ) {
        clearAuthenticatedRuntimeForDeletionPending()

        let viewModel = AccountDeletionPendingViewModel(
            receipt: receipt,
            expectedUser: expectedUser,
            provider: provider,
            loadStatusUseCase: loadAccountDeletionStatusUseCase,
            cancelUseCase: cancelAccountDeletionUseCase
        )
        viewModel.onCancelled = { [weak self] outcome in
            guard let self else { return }
            LoginManager.shared.setAuthenticatedUser(outcome.authenticatedUser)
            Task { [weak self] in
                await self?.routeAfterAuthenticated()
            }
        }
        viewModel.onFinished = { [weak self] in
            guard let self,
                  let scene = self.window.windowScene ?? self.currentWindowScene else { return }
            self.showLogin(windowScene: scene)
        }
        let controller = AccountDeletionPendingViewController(viewModel: viewModel)
        setRoot(controller, animated: true)
    }

    private func clearAuthenticatedRuntimeForDeletionPending() {
        authenticatedRouteID = UUID()
        localChatSession = nil
        joinedRoomsStore.clear()
        appSessionRuntime.clearJoinedRooms()
        currentUserSessionStore.clear()
        currentUserStylePreferenceStore.clear()
        userBlockSessionController.stop()
        profileCoordinator = nil
        lookbookContainer = nil
        chatContainer?.invalidateMessageCacheSession()
        chatContainer = nil
        mainTabController = nil
        isShowingLogin = false
        LoginManager.shared.onForceLogout = nil

        let previousReset = sessionResetTask
        sessionResetTask = Task { @MainActor [weak self] in
            await previousReset?.value
            await self?.avatarImageManager.transitionAvatarSession(to: nil)
            await self?.appSessionRuntime.stopAuthenticatedSession()
        }
    }

    private func handleAccountDeletionAccepted(
        outcome: AccountDeletionRequestOutcome,
        expectedUser: AuthenticatedUser
    ) {
        showDeletionPending(
            receipt: outcome.receipt,
            expectedUser: expectedUser,
            provider: outcome.receipt.provider
        )
    }

    @MainActor
    private func showAvatarUploadWarning() {
        guard let presenter = mainTabController else { return }
        let alert = UIAlertController(
            title: "프로필 사진을 저장하지 못했어요",
            message: "계정과 관심 스타일은 저장됐어요. 프로필 사진은 나중에 다시 설정할 수 있어요",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "확인", style: .default))
        presenter.present(alert, animated: true)
    }

    @MainActor
    func setRoot(_ vc: UIViewController, animated: Bool) {
        loginNoticeRetry?.cancel()
        loginNoticeRetry = nil
        loginNoticeAlert = nil
        if animated {
            UIView.transition(with: window, duration: 0.2, options: .transitionCrossDissolve) {
                self.window.rootViewController = vc
            }
        } else {
            self.window.rootViewController = vc
        }

        self.window.makeKeyAndVisible()
    }

    @MainActor
    private func prewarmLookbookHome() {
        ensureLookbookContainer().preloadLookbook()
    }

    @MainActor
    private func ensureLookbookContainer() -> LookbookContainer {
        if let lookbookContainer {
            return lookbookContainer
        }

        let created = LookbookContainer(
            provider: lookbookProvider,
            currentUserProvider: currentUserProvider,
            stylePreferenceStore: currentUserStylePreferenceStore,
            publicProfileRepository: publicProfileRepository,
            avatarImageManager: avatarImageManager.scoped { .memoryOnly },
            blockSessionSynchronizer: userBlockSessionController,
            userBlockVisibilityStore: userBlockVisibilityStore
        )
        self.lookbookContainer = created
        return created
    }

    private func makeMyPageContainer() -> MyPageContainer {
        MyPageContainer(
            userID: currentUserProvider.canonicalUserID,
            accountRepository: accountRepository,
            publicProfileRepository: publicProfileRepository,
            moodRepository: styleMoodRepository,
            updatePublicProfileUseCase: updatePublicProfileUseCase,
            updateStylePreferencesUseCase: updateStylePreferencesUseCase,
            requestAccountDeletionUseCase: requestAccountDeletionUseCase,
            onAccountDeletionAccepted: { [weak self] outcome, expectedUser in
                self?.handleAccountDeletionAccepted(
                    outcome: outcome,
                    expectedUser: expectedUser
                )
            },
            sessionStore: currentUserSessionStore,
            stylePreferenceStore: currentUserStylePreferenceStore,
            currentUserProvider: currentUserProvider,
            avatarImageManager: avatarImageManager.scoped { .memoryAndDisk },
            userBlockRepository: userBlockRepository,
            userBlockSessionSynchronizer: userBlockSessionController
        )
    }

    @MainActor
    private func ensureChatContainer() -> ChatContainer {
        if let chatContainer, chatContainer.originalFileAccountID == currentUserProvider.canonicalUserID {
            return chatContainer
        }

        chatContainer?.invalidateMessageCacheSession()

        let created = ChatContainer(
            persistence: localChatSession.map { chatPersistence.forSession($0) } ?? chatPersistence,
            publicProfileRepository: publicProfileRepository,
            joinedRoomsStore: joinedRoomsStore,
            joinedRoomsRuntime: appSessionRuntime,
            currentUserProvider: currentUserProvider,
            recentSearchStore: recentSearchStore,
            networkStatusProvider: network,
            realtimeSocketService: realtimeSocketService,
            avatarImageManager: avatarImageManager,
            featureGate: appFeatureGateStore,
            userBlockVisibilityStore: userBlockVisibilityStore,
            userBlockRepository: userBlockRepository,
            userBlockSessionSynchronizer: userBlockSessionController
        )
        self.chatContainer = created
        joinedRoomsStore.onConfirmedRoomExit = { [weak created] roomID in
            created?.handleConfirmedRoomExit(roomID: roomID)
        }
        return created
    }

    @MainActor
    func consumePendingNotificationRouteIfPossible() {
        guard LoginManager.shared.hasAuthenticatedIdentity else { return }
        guard let route = NotificationRouter.shared.consumePendingRoute() else { return }
        guard let mainTabController else {
            NotificationRouter.shared.setPendingRoute(route)
            return
        }

        mainTabController.selectTab(1)

        guard let builder = mainTabController.tabBuilder as? DefaultMainTabBuilder,
              let presenter = mainTabController.activeContentViewController else {
            NotificationRouter.shared.setPendingRoute(route)
            return
        }

        Task { @MainActor in
            do {
                try await builder.openChatRoom(roomID: route.roomID, from: presenter)
            } catch {
                print("[AppCoordinator] failed to open push route room(\(route.roomID)): \(error)")
            }
        }
    }

    @MainActor
    func handleSceneDidBecomeActive() async {
        sceneGeneration += 1
        let generation = sceneGeneration
        await ChatAttachmentImageService.removeExpiredCacheEntries(at: Date())
        guard generation == sceneGeneration, hasCompletedInitialRolloutCheck else { return }
        guard await applyCurrentRolloutDecision(), generation == sceneGeneration else { return }
        if logoutRouteID != nil {
            await resolvePendingLogout()
            return
        }
        await resumeForegroundSession()
    }

    private func resumeForegroundSession(confirmed: Bool = false) async {
        let routeID = authenticatedRouteID
        let generation = sceneGeneration
        guard logoutRouteID == nil, window.windowScene?.activationState == .foregroundActive else { return }
        if localChatSession != nil, !network.currentStatus.isOnline {
            needsForegroundRecovery = true
            chatContainer?.pauseForNetworkLoss()
            return
        }
        needsForegroundRecovery = false
        let resumed = confirmed
            ? await appSessionRuntime.resumeConfirmedSession()
            : await appSessionRuntime.handleSceneDidBecomeActive()
        guard generation == sceneGeneration, routeID == authenticatedRouteID, logoutRouteID == nil else { return }
        guard resumed else {
            needsForegroundRecovery = true
            chatContainer?.mediaReconnectionFailed()
            guard localChatSession != nil, network.currentStatus.isOnline else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.sceneGeneration == generation, self.authenticatedRouteID == routeID,
                      self.needsForegroundRecovery, self.network.currentStatus.isOnline, self.logoutRouteID == nil else { return }
                self.chatContainer?.beginMediaReconnection()
                await self.resumeForegroundSession()
            }
            return
        }
        chatContainer?.resumeMediaAfterSessionCheck()
        consumePendingNotificationRouteIfPossible()
        showNextLoginNotice()
    }

    func resumeInterruptedUploads(uid: String) {
        guard logoutRouteID == nil, window.windowScene?.activationState == .foregroundActive,
              network.currentStatus.isOnline, !needsForegroundRecovery,
              localChatSession?.accountID == uid,
              let version = LoginManager.shared.activeSessionVersion,
              localChatSession?.version == version else { return }
        chatContainer?.resumeMediaAfterSessionCheck()
    }

    private func applyCurrentRolloutDecision() async -> Bool {
        switch await rolloutDecisionUseCase.execute() {
        case .available(let isModeratorDelegationEnabled):
            appFeatureGateStore.replace(
                isChatRoomModeratorDelegationEnabled: isModeratorDelegationEnabled
            )
            return true
        case .updateRequired(let appStoreURL):
            appFeatureGateStore.replace(isChatRoomModeratorDelegationEnabled: false)
            await appSessionRuntime.stopAuthenticatedSession()
            showUpdateRequired(appStoreURL: appStoreURL)
            return false
        }
    }

    private func showUpdateRequired(appStoreURL: URL?) {
        let controller = AppUpdateRequiredViewController(
            appStoreURL: appStoreURL,
            onRetry: { [weak self] in
                guard let self,
                      let scene = self.window.windowScene ?? self.currentWindowScene else { return }
                self.start(windowScene: scene)
            }
        )
        setRoot(controller, animated: true)
    }

    @MainActor
    func handleSceneWillResignActive() async {
        await appSessionRuntime.handleSceneWillResignActive()
    }

    @MainActor
    func handleSceneDidEnterBackground() async {
        sceneGeneration += 1
        needsForegroundRecovery = false
        if localChatSession != nil { chatContainer?.beginMediaReconnection() }
        await appSessionRuntime.handleSceneDidEnterBackground()
    }

    #if DEBUG
    @MainActor
    private func routeForUITestAuthenticatedSessionIfNeeded(
        processInfo: ProcessInfo = .processInfo
    ) -> Bool {
        guard processInfo.environment["UITESTS"] == "1",
              processInfo.arguments.contains("--uitest-authenticated") else {
            return false
        }

        let shouldUseFixture = processInfo.arguments.contains("--uitest-lookbook-fixture")
        if processInfo.arguments.contains("--uitest-test-firebase") {
            Task { [weak self] in
                await self?.routeForTestFirebaseUITestSession(processInfo: processInfo)
            }
            return true
        }

        let authenticatedUser = AuthenticatedUser(
            identityKey: "uitest-user",
            provider: .google,
            providerUserID: "uitest-user",
            email: "uitest@outpick.local"
        )
        LoginManager.shared.setAuthenticatedUser(authenticatedUser)
        currentUserSessionStore.replaceProfile(
            UserPublicProfile(
                userID: authenticatedUser.identityKey,
                nickname: "UI 테스트",
                avatarThumbPath: nil,
                avatarOriginalPath: nil,
                createdAt: Date(),
                updatedAt: Date()
            )
        )
        let hasNoStylePreference = shouldUseFixture &&
            processInfo.arguments.contains("--uitest-lookbook-no-style-preference")
        currentUserStylePreferenceStore.replace(selectedMoodIDs: hasNoStylePreference ? [] : ["minimal"])

        if shouldUseFixture {
            let fixtureProvider = LookbookUITestFixtureRepositoryProviderFactory.makeProvider()
            lookbookContainer = LookbookContainer(
                provider: fixtureProvider,
                currentUserProvider: currentUserProvider,
                stylePreferenceStore: currentUserStylePreferenceStore,
                avatarImageManager: avatarImageManager
            )
        }

        prewarmLookbookHome()
        showMainTab(initialTabIndex: 2)
        return true
    }

    private func routeForTestFirebaseUITestSession(processInfo: ProcessInfo) async {
        let email = processInfo.environment["OUTPICK_TEST_FIREBASE_USER_EMAIL"] ?? "uitest@outpick.local"
        let password = processInfo.environment["OUTPICK_TEST_FIREBASE_USER_PASSWORD"] ?? "OutPickUITest-2026"

        do {
            let firebaseUser = try await signInTestFirebaseUser(email: email, password: password)
            let authenticatedUser = AuthenticatedUser(
                identityKey: firebaseUser.uid,
                provider: .google,
                providerUserID: firebaseUser.uid,
                email: firebaseUser.email ?? email
            )
            LoginManager.shared.setAuthenticatedUser(authenticatedUser)
            currentUserSessionStore.replaceProfile(
                UserPublicProfile(
                    userID: firebaseUser.uid,
                    nickname: firebaseUser.displayName ?? "UI 테스트",
                    avatarThumbPath: nil,
                    avatarOriginalPath: nil,
                    createdAt: Date(),
                    updatedAt: Date()
                )
            )
        } catch {
            print("[AppCoordinator] Test Firebase Auth sign-in failed: \(error)")
        }

        prewarmLookbookHome()
        showMainTab(initialTabIndex: 2)
    }

    private func signInTestFirebaseUser(email: String, password: String) async throws -> FirebaseAuth.User {
        try await withCheckedThrowingContinuation { continuation in
            Auth.auth().signIn(withEmail: email, password: password) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let user = result?.user else {
                    continuation.resume(throwing: TestFirebaseAuthError.missingUser)
                    return
                }

                continuation.resume(returning: user)
            }
        }
    }

    private enum TestFirebaseAuthError: Error {
        case missingUser
    }
    #endif
}
