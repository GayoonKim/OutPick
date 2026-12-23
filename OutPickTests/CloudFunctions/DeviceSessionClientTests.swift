import Foundation
import Testing
@testable import OutPick

struct DeviceSessionClientTests {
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

    private final class SessionTransport: CloudFunctionsTransporting {
        private let confirmation: String?
        private let state: String
        private(set) var calls: [String] = []

        init(confirmation: String?, state: String) {
            self.confirmation = confirmation
            self.state = state
        }

        func call(_ name: String, data: [String: Any]) async throws -> [String: Any] {
            calls.append(name)
            if name == "confirmDeviceSession" {
                guard let confirmation else { throw URLError(.timedOut) }
                return ["state": confirmation]
            }
            return ["state": state]
        }
    }
}
