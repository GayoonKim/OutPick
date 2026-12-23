import Foundation
import FirebaseAuth
import FirebaseFirestore

enum DeviceSessionError: LocalizedError {
    case missingProviderProof
    case identityChanged
    case sessionNotActive
    case deliveryStillDraining

    var errorDescription: String? {
        switch self {
        case .missingProviderProof:
            return "이번 로그인에서 발급된 자격을 확인하지 못했습니다."
        case .identityChanged:
            return "기존 계정과 연결되지 않았습니다."
        case .sessionNotActive:
            return "이 기기의 세션을 활성화하지 못했습니다. 다시 로그인해 주세요."
        case .deliveryStillDraining:
            return "이전 기기의 메시지 전송이 아직 끝나지 않았어요. 잠시 후 다시 로그인해 주세요."
        }
    }
}

struct DeviceSessionClient {
    struct GoogleCredential {
        let firebaseCustomToken: String
        let identityKey: String
    }

    private let transport: any CloudFunctionsTransporting

    init(transport: any CloudFunctionsTransporting) {
        self.transport = transport
    }

    static var isEnabled: Bool {
        #if DEBUG
        Bundle.main.bundleIdentifier == "GayoonKim.OutPick.dev"
            && (Bundle.main.object(forInfoDictionaryKey: "OUTPICK_EXPECTED_FIREBASE_PROJECT_ID") as? String) == "outpick-test"
            && ProcessInfo.processInfo.arguments.contains("--outpick-device-session-phase1")
        #else
        false
        #endif
    }

    func begin(provider: AuthProvider) async throws -> String {
        let response = try await transport.call(
            "beginDeviceSession", data: ["provider": provider.rawValue]
        )
        return try CloudFunctionResponseDecoder(dictionary: response).string("operationID")
    }

    func prepareGoogle(operationID: String, idToken: String) async throws -> GoogleCredential {
        let response = try await transport.call(
            "prepareGoogleDeviceSession",
            data: ["operationID": operationID, "idToken": idToken]
        )
        let decoder = CloudFunctionResponseDecoder(dictionary: response)
        return try GoogleCredential(
            firebaseCustomToken: decoder.string("firebaseCustomToken"),
            identityKey: decoder.string("identityKey")
        )
    }

    func prepareKakao(
        operationID: String,
        idToken: String,
        accessToken: String
    ) async throws -> KakaoFirebaseAuthBridgeResponse {
        let response = try await transport.call(
            "prepareKakaoDeviceSession",
            data: ["operationID": operationID, "idToken": idToken, "accessToken": accessToken]
        )
        let decoder = CloudFunctionResponseDecoder(dictionary: response)
        return try KakaoFirebaseAuthBridgeResponse(
            firebaseCustomToken: decoder.string("firebaseCustomToken"),
            identityKey: decoder.string("identityKey"),
            providerUserID: decoder.string("providerUserID"),
            email: decoder.optionalString("email")
        )
    }

    func confirm() async throws {
        for attempt in 0..<5 {
            let state = try await confirmState()
            if state == "active" { return }
            guard state == "draining" else { throw DeviceSessionError.sessionNotActive }
            if attempt < 4 {
                try await Task.sleep(nanoseconds: 350_000_000)
            }
        }
        throw DeviceSessionError.deliveryStillDraining
    }

    private func confirmState() async throws -> String {
        let response: [String: Any]
        do {
            response = try await transport.call("confirmDeviceSession", data: [:])
        } catch {
            // 응답을 받지 못해도 서버에서 이미 확정됐을 수 있습니다.
            guard try await isActive() else { throw error }
            return "active"
        }
        return try CloudFunctionResponseDecoder(dictionary: response).string("state")
    }

    func isActive() async throws -> Bool {
        let response = try await transport.call("getDeviceSessionState", data: [:])
        return try CloudFunctionResponseDecoder(dictionary: response).string("state") == "active"
    }

    @MainActor
    static func observeReplacement(
        for uid: String,
        onReplacement: @escaping @MainActor () -> Void
    ) async -> ListenerRegistration? {
        guard let user = Auth.auth().currentUser, user.uid == uid,
              let token = try? await user.getIDTokenResult(),
              let operationID = token.claims["outpickDeviceSession"] as? String,
              operationID.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
              Auth.auth().currentUser === user else { return nil }

        return Firestore.firestore().collection("deviceSessionTransitions")
            .document(operationID)
            .addSnapshotListener(includeMetadataChanges: true) { snapshot, _ in
                guard let snapshot, !snapshot.metadata.isFromCache,
                      snapshot.get("state") as? String == "replaced" else { return }
                Task { @MainActor in onReplacement() }
            }
    }
}
