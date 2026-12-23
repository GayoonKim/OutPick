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

    @Test func retriesThePreparedSessionAfterDeliveryDrains() async throws {
        let transport = SessionTransport(confirmation: "draining", state: "pending")
        transport.nextConfirmation = "active"

        try await DeviceSessionClient(transport: transport).confirm()

        #expect(transport.calls == ["confirmDeviceSession", "confirmDeviceSession"])
    }

    @Test func repeatedDrainDoesNotCompleteLogin() async {
        let transport = SessionTransport(confirmation: "draining", state: "pending")

        do {
            try await DeviceSessionClient(transport: transport).confirm()
            Issue.record("발신 정리를 확인하기 전에는 로그인 완료로 처리하면 안 됩니다.")
        } catch DeviceSessionError.deliveryStillDraining {
        } catch {
            Issue.record("발신 정리를 기다린 뒤 재시도를 안내해야 합니다.")
        }
        #expect(transport.calls.count == 5)
    }

    private final class SessionTransport: CloudFunctionsTransporting {
        private var confirmation: String?
        var nextConfirmation: String?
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
                if let nextConfirmation { self.confirmation = nextConfirmation }
                return ["state": confirmation]
            }
            return ["state": state]
        }
    }
}
