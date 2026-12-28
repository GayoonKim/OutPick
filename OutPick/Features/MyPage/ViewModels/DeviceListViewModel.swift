import Foundation

@MainActor
final class DeviceListViewModel {
    private let sessions: DeviceSessionClient
    private var refreshPending = false
    private(set) var devices: [DeviceSessionClient.Session] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    var onChange: (() -> Void)?

    init(sessions: DeviceSessionClient) {
        self.sessions = sessions
    }

    func load(afterLogin: Bool = false) async {
        guard !isLoading else {
            // 로그인 전에 시작한 조회에는 새 기기가 빠져 있을 수 있다.
            if afterLogin { refreshPending = true }
            return
        }
        isLoading = true
        errorMessage = nil
        onChange?()
        repeat {
            refreshPending = false
            do {
                let latest = try await sessions.listSessions()
                guard !refreshPending else { continue }
                devices = latest.sorted { $0.version > $1.version }
            } catch {
                guard !refreshPending else { continue }
                errorMessage = "기기 목록을 확인하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요."
            }
        } while refreshPending
        isLoading = false
        onChange?()
    }

    func end(_ device: DeviceSessionClient.Session) async {
        guard !isLoading, !device.isCurrent, devices.contains(device) else { return }
        isLoading = true
        onChange?()
        do {
            try await sessions.endSession(version: device.version)
        } catch {
            // 요청의 응답이 끊겨도 서버에서 이미 종료됐을 수 있다.
        }
        isLoading = false
        await load()
        if errorMessage == nil, devices.contains(device) {
            errorMessage = "로그아웃하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요."
            onChange?()
        }
    }
}
