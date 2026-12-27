import Foundation
import FirebaseAuth
import FirebaseFirestore
import UIKit

enum DeviceSessionError: LocalizedError {
    case missingProviderProof
    case identityChanged
    case sessionNotActive
    case sessionUnavailable

    var errorDescription: String? {
        switch self {
        case .missingProviderProof:
            return "이번 로그인에서 발급된 자격을 확인하지 못했습니다."
        case .identityChanged:
            return "기존 계정과 연결되지 않았습니다."
        case .sessionNotActive:
            return "이 기기의 세션을 활성화하지 못했습니다. 다시 로그인해 주세요."
        case .sessionUnavailable:
            return "기기 상태를 확인하지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요."
        }
    }
}

struct DeviceSessionClient {
    struct Session: Equatable, Sendable {
        let version: Int
        let deviceID: String
        let createdAt: Date
        let isCurrent: Bool
    }

    enum Status: Equatable {
        case active
        case pending
        case ended
        case unavailable
        case deletionPending
    }

    struct GoogleCredential {
        let firebaseCustomToken: String
        let identityKey: String
    }

    private let transport: any CloudFunctionsTransporting

    init(transport: any CloudFunctionsTransporting) {
        self.transport = transport
    }

    static var isEnabled: Bool {
        Bundle.main.bundleIdentifier == "GayoonKim.OutPick.dev"
            && (Bundle.main.object(forInfoDictionaryKey: "OUTPICK_EXPECTED_FIREBASE_PROJECT_ID") as? String) == "outpick-test"
    }

    func begin(provider: AuthProvider, deviceID: String) async throws -> String {
        let response = try await transport.call(
            "beginDeviceSession", data: ["provider": provider.rawValue, "deviceID": deviceID]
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

    @discardableResult
    func confirm(allowPendingDeletion: Bool = false) async throws -> Status {
        let response: [String: Any]
        do {
            response = try await transport.call("confirmDeviceSession", data: [:])
        } catch {
            // 응답을 받지 못해도 서버에서 이미 확정됐을 수 있습니다.
            let current = try await status()
            guard current == .active || (allowPendingDeletion && current == .deletionPending) else { throw error }
            return current
        }
        guard try CloudFunctionResponseDecoder(dictionary: response).string("state") == "active" else {
            throw DeviceSessionError.sessionNotActive
        }
        return .active
    }

    func isActive() async throws -> Bool {
        try await status() == .active
    }

    func status() async throws -> Status {
        try await sessionState().status
    }

    func sessionState() async throws -> (status: Status, version: Int?) {
        let response = try await transport.call("getDeviceSessionState", data: [:])
        let decoder = CloudFunctionResponseDecoder(dictionary: response)
        switch try decoder.string("state") {
        case "active": return (.active, try? decoder.int("version"))
        case "pending": return (.pending, nil)
        case "stale": return (.ended, nil)
        case "deletionPending": return (.deletionPending, nil)
        default: return (.unavailable, nil)
        }
    }

    func listSessions() async throws -> [Session] {
        let response = try await transport.call("listDeviceSessions", data: [:])
        return try CloudFunctionResponseDecoder(dictionary: response).dictionaries("sessions").map { row in
            let decoder = CloudFunctionResponseDecoder(dictionary: row)
            return try Session(
                version: decoder.int("version"),
                deviceID: decoder.string("deviceID"),
                createdAt: Date(timeIntervalSince1970: decoder.double("createdAtMillis") / 1000),
                isCurrent: decoder.bool("isCurrent")
            )
        }
    }

    func endSession(version: Int? = nil) async throws {
        var data: [String: Any] = [:]
        if let version { data["version"] = version }
        let response = try await transport.call("endDeviceSession", data: data)
        guard try CloudFunctionResponseDecoder(dictionary: response).string("state") == "ended" else {
            throw DeviceSessionError.sessionUnavailable
        }
    }

    func finishLocalLogout() async -> Status {
        do {
            try await endSession()
            return .ended
        } catch {
            // 종료 요청을 다시 보내기 전에 서버에서 실제로 적용된 결과를 확인한다.
            let current = try? await status()
            return current == .pending ? .unavailable : current ?? .unavailable
        }
    }

    enum WatchEvent: Equatable {
        case recheck
        case ended
        case logins([Int])
    }

    static func watchEvent(isCached: Bool, state: String?, versions: [Int]?) -> WatchEvent? {
        guard !isCached else { return nil }
        switch state {
        case "replaced": return .ended
        case "committed": return .logins(versions ?? [])
        default: return .recheck
        }
    }

    static func loginNoticeKey(uid: String) -> String {
        "OutPick.loginNotice.\(uid).\(UIDevice.persistentDeviceID)"
    }

    @MainActor
    static func observeReplacement(
        for uid: String,
        onLogin: @escaping @MainActor (Int) -> Void,
        onUnconfirmed: @escaping @MainActor () -> Void,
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
                let event = watchEvent(isCached: snapshot?.metadata.isFromCache == true,
                                       state: snapshot?.get("state") as? String,
                                       versions: snapshot?.get("loginVersions") as? [Int])
                Task { @MainActor in
                    guard let event else { return }
                    switch event {
                    case .recheck: onUnconfirmed()
                    case .ended: onReplacement()
                    case .logins(let versions):
                        let seen = UserDefaults.standard.integer(forKey: loginNoticeKey(uid: uid))
                        for version in versions.sorted() where version > seen {
                            onLogin(version)
                        }
                    }
                }
            }
    }
}
