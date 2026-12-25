import Foundation

@MainActor
final class DeviceListViewModel {
    private let sessions: DeviceSessionClient
    private(set) var devices: [DeviceSessionClient.Session] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    var onChange: (() -> Void)?

    init(sessions: DeviceSessionClient) {
        self.sessions = sessions
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        onChange?()
        defer {
            isLoading = false
            onChange?()
        }
        do {
            devices = try await sessions.listSessions().sorted { $0.version > $1.version }
        } catch {
            errorMessage = "기기 목록을 확인하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요."
        }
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
