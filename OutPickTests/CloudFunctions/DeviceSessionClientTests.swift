import Foundation
import Testing
import UIKit
@testable import OutPick

struct DeviceSessionClientTests {
    @MainActor
    @Test func logoutInvalidatesEarlierSessionCheck() async {
        let manager = LoginManager()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (responses, reply) = AsyncStream<DeviceSessionClient.Status>.makeStream()
        let earlier = Task { @MainActor in
            await manager.sharedSessionCheck { _ in
                signal.yield()
                var iterator = responses.makeAsyncIterator()
                return await iterator.next() ?? .unavailable
            }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        manager.invalidateSessionChecks()
        reply.yield(.active)
        let later = await manager.sharedSessionCheck { _ in .ended }
        reply.finish()
        signal.finish()
        #expect(later == .ended)
        #expect(await earlier.value == .unavailable)
    }

    @Test func resetRequiresServerCheckAndIgnoresCachedReplacement() {
        #expect(DeviceSessionClient.watchEvent(isCached: false, state: nil, versions: nil) == .recheck)
        #expect(DeviceSessionClient.watchEvent(isCached: true, state: "replaced", versions: nil) == nil)
        #expect(DeviceSessionClient.watchEvent(isCached: false, state: "replaced", versions: nil) == .ended)
        #expect(DeviceSessionClient.watchEvent(isCached: false, state: "committed", versions: nil) == .logins([]))
        #expect(DeviceSessionClient.watchEvent(isCached: false, state: "committed", versions: [3, 4]) == .logins([3, 4]))
    }

    @Test func pendingDeletionAllowsOnlyTheCancellationRoute() async throws {
        let transport = SessionTransport(confirmation: nil, state: "deletionPending")
        let client = DeviceSessionClient(transport: transport)
        #expect(try await client.confirm(allowPendingDeletion: true) == .deletionPending)
        #expect(try await client.status() == .deletionPending)
        #expect(try await client.isActive() == false)
        await #expect(throws: URLError.self) { try await client.confirm() }
    }

    @MainActor
    @Test func firstPendingConfirmationClearsOnlyTheAuthenticatedAccount() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomRecentSearchStore(defaults: defaults)
        store.beginSession(accountID: "a")?.save(.init(searches: ["old"], enabled: true))
        store.beginSession(accountID: "b")?.save(.init(enabled: false))
        let transport = SessionTransport(confirmation: nil, state: "deletionPending")
        let repository = DefaultSocialAuthRepository.live(
            transport: transport, onPendingDeletion: store.recordConfirmedDeletion
        )
        let client = DeviceSessionClient(transport: transport)
        try await repository.confirmLogin(client, accountID: "a")
        #expect(transport.calls == ["confirmDeviceSession", "getDeviceSessionState"])
        #expect(store.beginSession(accountID: "a")?.load() == .init(enabled: true))
        #expect(store.beginSession(accountID: "b")?.load() == .init(enabled: false))

        let active = SessionTransport(confirmation: "active", state: "active")
        try await repository.confirmLogin(DeviceSessionClient(transport: active), accountID: "b")
        #expect(store.beginSession(accountID: "b")?.load() == .init(enabled: false))
    }

    @Test func lostLogoutResponseRequiresServerConfirmation() async {
        for (reply, expected) in [("active", DeviceSessionClient.Status.active), ("stale", .ended), ("pending", .unavailable)] {
            let transport = SessionTransport(confirmation: nil, state: reply)
            transport.loseLogoutResponse = true
            let status = await DeviceSessionClient(transport: transport).finishLocalLogout()
            #expect(status == expected)
            #expect(transport.calls == ["endDeviceSession", "getDeviceSessionState"])
        }
    }

    @Test func recoversCommitAfterLostResponse() async throws {
        let transport = SessionTransport(confirmation: nil, state: "active")
        let client = DeviceSessionClient(transport: transport)

        try await client.confirm()

        #expect(transport.calls == ["confirmDeviceSession", "getDeviceSessionState"])
    }

    @Test func staleSessionCannotCompleteLogin() async {
        let transport = SessionTransport(confirmation: "stale", state: "stale")
        let client = DeviceSessionClient(transport: transport)

        do {
            try await client.confirm()
            Issue.record("교체된 세션은 로그인 완료로 처리하면 안 됩니다.")
        } catch {
            #expect(error is DeviceSessionError)
        }
        #expect(transport.calls == ["confirmDeviceSession"])
    }

    @Test func confirmsActiveSessionOnFirstRequest() async throws {
        let transport = SessionTransport(confirmation: "active", state: "active")

        try await DeviceSessionClient(transport: transport).confirm()

        #expect(transport.calls == ["confirmDeviceSession"])
    }

    @Test func doesNotRetryObsoleteDrainResponse() async {
        let transport = SessionTransport(confirmation: "draining", state: "pending")

        do {
            try await DeviceSessionClient(transport: transport).confirm()
            Issue.record("활성 상태가 아닌 응답은 로그인 완료로 처리하면 안 됩니다.")
        } catch DeviceSessionError.sessionNotActive {
        } catch {
            Issue.record("활성 세션을 확인하지 못한 오류가 필요합니다.")
        }
        #expect(transport.calls == ["confirmDeviceSession"])
    }

    @Test func sendsDeviceIDForBothProviders() async throws {
        let transport = SessionTransport(confirmation: "active", state: "active")
        let client = DeviceSessionClient(transport: transport)
        for provider in [AuthProvider.google, .kakao] {
            _ = try await client.begin(provider: provider, deviceID: "fixture-device")
        }
        #expect(transport.deviceIDs == ["fixture-device", "fixture-device"])
    }

    @Test func distinguishesEndedSessionFromUnconfirmedStatus() async throws {
        let ended = SessionTransport(confirmation: nil, state: "stale")
        let pending = SessionTransport(confirmation: nil, state: "pending")
        let unknown = SessionTransport(confirmation: nil, state: "unknown")
        let endedStatus = try await DeviceSessionClient(transport: ended).status()
        let pendingStatus = try await DeviceSessionClient(transport: pending).status()
        let unknownStatus = try await DeviceSessionClient(transport: unknown).status()
        #expect(endedStatus == .ended)
        #expect(pendingStatus == .pending)
        #expect(pending.calls == ["getDeviceSessionState"])
        #expect(unknownStatus == .unavailable)
    }

    @Test func listsDevicesAndEndsOnlySelectedVersion() async throws {
        let transport = SessionTransport(confirmation: "active", state: "active")
        let client = DeviceSessionClient(transport: transport)
        let list = try await client.listSessions()
        #expect(list.map(\.version) == [1, 2])
        #expect(list.map(\.isCurrent) == [true, false])
        try await client.endSession(version: 2)
        try await client.endSession()
        #expect(transport.endedVersions == [2, nil])
    }

    @MainActor
    @Test func showsLogoutFailureAfterRetryAlertIsDismissed() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let screen = UIViewController()
        let tab = UITabBarController()
        tab.viewControllers = [UINavigationController(rootViewController: screen)]
        window.rootViewController = tab
        window.makeKeyAndVisible()
        defer {
            tab.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        let coordinator = try AppCompositionRoot.makeCoordinator(window: window, makeDatabase: TemporaryAppDatabase.make)
        let retry = UIAlertController(title: "로그아웃 상태 확인", message: nil, preferredStyle: .alert)
        retry.addAction(UIAlertAction(title: "다시 시도", style: .default))
        await withCheckedContinuation { continuation in
            screen.present(retry, animated: false) { continuation.resume() }
        }
        try #require(AlertManager.topViewController(base: tab) === retry)

        await coordinator.resumeAfterFailedLogout(dismissing: retry)
        let failure = try #require(AlertManager.topViewController(base: tab) as? UIAlertController)
        #expect(failure !== retry)
        #expect(retry.presentingViewController == nil)
        #expect(failure.title == "로그아웃 실패")
        #expect(failure.actions.map(\.title) == ["확인"])
    }

    @MainActor
    @Test func refreshesOpenDeviceListFromLoginNotice() async throws {
        let transport = SessionTransport(confirmation: "active", state: "active")
        transport.deviceCount = 1
        let client = DeviceSessionClient(transport: transport)
        let presenter = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer {
            presenter.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        let viewModel = DeviceListViewModel(sessions: client)
        let list = DeviceListViewController(viewModel: viewModel)
        let navigation = UINavigationController(rootViewController: list)
        await withCheckedContinuation { continuation in
            presenter.present(navigation, animated: false) { continuation.resume() }
        }
        for _ in 0..<100 where viewModel.devices.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(viewModel.devices.map(\.version) == [1])

        transport.deviceCount = 2
        MyPageCoordinator.showDevices(from: presenter, sessions: client)
        for _ in 0..<100 where viewModel.devices.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(presenter.presentedViewController === navigation)
        #expect(transport.calls == ["listDeviceSessions", "listDeviceSessions"])
        #expect(viewModel.devices.map(\.version) == [2, 1])
        #expect(list.tableView.numberOfRows(inSection: 0) == 2)
    }

    @MainActor
    @Test func refreshesOnceAfterAnEarlierDeviceListRequestFinishes() async {
        let transport = SessionTransport(confirmation: "active", state: "active")
        let viewModel = DeviceListViewModel(sessions: DeviceSessionClient(transport: transport))
        await viewModel.load()
        let visibleDevices = viewModel.devices
        transport.deviceCount = 1
        transport.beforeListResponse = { @MainActor in
            if transport.calls.count == 2 {
                // 이전 목록을 받은 직후 새 로그인 알림을 연속으로 선택한다.
                transport.deviceCount = 2
                transport.otherVersion = 3
                await viewModel.load(afterLogin: true)
                await viewModel.load(afterLogin: true)
                #expect(transport.calls.count == 2)
            }
            // 후속 조회가 끝날 때까지 화면에 표시한 행을 유지한다.
            #expect(viewModel.devices == visibleDevices)
            #expect(viewModel.isLoading)
        }
        await viewModel.load()
        transport.beforeListResponse = nil
        #expect(transport.calls == ["listDeviceSessions", "listDeviceSessions", "listDeviceSessions"])
        #expect(viewModel.devices.map(\.version) == [3, 1])
        #expect(!viewModel.isLoading)
    }

    private final class SessionTransport: CloudFunctionsTransporting {
        var beforeListResponse: (() async -> Void)?
        var deviceCount = 2
        var otherVersion = 2
        var loseLogoutResponse = false
        private(set) var endedVersions: [Int?] = []
        private let confirmation: String?
        private(set) var deviceIDs: [String] = []
        private let state: String
        private(set) var calls: [String] = []

        init(confirmation: String?, state: String) {
            self.confirmation = confirmation
            self.state = state
        }

        func call(_ name: String, data: [String: Any]) async throws -> [String: Any] {
            calls.append(name)
            if name == "listDeviceSessions" {
                let rows: [[String: Any]] = [
                    ["deviceID": "A", "version": 1, "isCurrent": true, "createdAtMillis": 1000],
                    ["deviceID": "B", "version": otherVersion, "isCurrent": false, "createdAtMillis": 2000]
                ]
                let snapshot = Array(rows.prefix(deviceCount))
                await beforeListResponse?()
                return ["sessions": snapshot]
            }
            if name == "endDeviceSession" {
                if loseLogoutResponse { throw URLError(.timedOut) }
                endedVersions.append(data["version"] as? Int)
                return ["state": "ended"]
            }
            if name == "beginDeviceSession" {
                deviceIDs.append(data["deviceID"] as? String ?? "")
                return ["operationID": "fixture-operation"]
            }
            if name == "confirmDeviceSession" {
                guard let confirmation else { throw URLError(.timedOut) }
                return ["state": confirmation]
            }
            return ["state": state]
        }
    }
}
