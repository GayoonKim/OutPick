import Foundation
import CryptoKit

enum OutPickEnvironment: String, Equatable, Sendable {
    case development
    case production

    var expectedKakaoFingerprint: String {
        switch self {
        case .development:
            "b606c5e3111e808919a746abf27ae8934a936d67089794d24292006821701589"
        case .production:
            "a8defd938f01ac550a5ef88186028be93bb2ed271b67ec585dcf979076682dde"
        }
    }

    var expectedSocketURL: String {
        switch self {
        case .development:
            "https://outpick-socket-development-xyenspjiwa-du.a.run.app"
        case .production:
            "https://outpick-socket-2w7zhxurhq-du.a.run.app"
        }
    }
}

struct FirebaseClientConfiguration: Equatable, Sendable {
    let bundleIdentifier: String
    let projectID: String
    let clientID: String?
    let reversedClientID: String?

    init(dictionary: [String: Any]) throws {
        bundleIdentifier = try Self.requiredString("BUNDLE_ID", in: dictionary)
        projectID = try Self.requiredString("PROJECT_ID", in: dictionary)
        clientID = Self.optionalString("CLIENT_ID", in: dictionary)
        reversedClientID = Self.optionalString("REVERSED_CLIENT_ID", in: dictionary)
    }

    init(contentsOfFile path: String) throws {
        guard let dictionary = NSDictionary(contentsOfFile: path) as? [String: Any] else {
            throw AppEnvironmentError.invalidFirebasePlist
        }
        try self.init(dictionary: dictionary)
    }

    private static func requiredString(_ key: String, in dictionary: [String: Any]) throws -> String {
        guard let value = optionalString(key, in: dictionary) else {
            throw AppEnvironmentError.missingFirebaseValue(key)
        }
        return value
    }

    private static func optionalString(_ key: String, in dictionary: [String: Any]) -> String? {
        guard let rawValue = dictionary[key] as? String else { return nil }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

struct AppRuntimeConfiguration: Equatable, Sendable {
    struct ChatMediaRead: Equatable, Sendable {
        let origin: URL
        let rangeBytes: Int
    }

    let environment: OutPickEnvironment
    let bundleIdentifier: String
    let expectedFirebaseProjectID: String
    let socketURL: URL
    let chatMediaRead: ChatMediaRead?
    let googleReversedClientID: String
    let kakaoNativeAppKey: String
    let kakaoURLScheme: String

    init(
        infoDictionary: [String: Any],
        bundleIdentifier: String,
        expectedKakaoFingerprint: ((OutPickEnvironment) -> String)? = nil
    ) throws {
        guard let environment = OutPickEnvironment(
            rawValue: try Self.requiredString("OUTPICK_ENVIRONMENT", in: infoDictionary)
        ) else {
            throw AppEnvironmentError.unsupportedEnvironment
        }

        let expectedFirebaseProjectID = try Self.requiredString(
            "OUTPICK_EXPECTED_FIREBASE_PROJECT_ID",
            in: infoDictionary
        )
        let socketURL = try Self.httpsOriginURL("OUTPICK_SOCKET_URL", in: infoDictionary)
        let googleReversedClientID = try Self.requiredString(
            "OUTPICK_GOOGLE_REVERSED_CLIENT_ID",
            in: infoDictionary
        )
        let kakaoNativeAppKey = try Self.requiredString(
            "OUTPICK_KAKAO_NATIVE_APP_KEY",
            in: infoDictionary
        )
        let kakaoURLScheme = try Self.requiredString(
            "OUTPICK_KAKAO_URL_SCHEME",
            in: infoDictionary
        )
        let fingerprint = expectedKakaoFingerprint?(environment) ?? environment.expectedKakaoFingerprint
        guard Self.kakaoFingerprint(for: kakaoNativeAppKey) == fingerprint else {
            throw AppEnvironmentError.kakaoEnvironmentMismatch
        }
        guard kakaoURLScheme == "kakao\(kakaoNativeAppKey)" else {
            throw AppEnvironmentError.kakaoCallbackMismatch
        }

        switch environment {
        case .development:
            guard bundleIdentifier == "GayoonKim.OutPick.dev" else {
                throw AppEnvironmentError.bundleIdentifierMismatch
            }
            guard expectedFirebaseProjectID == "outpick-test" else {
                throw AppEnvironmentError.firebaseProjectMismatch
            }
            guard socketURL.absoluteString == environment.expectedSocketURL else {
                throw AppEnvironmentError.developmentSocketMismatch
            }
        case .production:
            guard bundleIdentifier == "GayoonKim.OutPick" else {
                throw AppEnvironmentError.bundleIdentifierMismatch
            }
            guard expectedFirebaseProjectID == "outpick-664ae" else {
                throw AppEnvironmentError.firebaseProjectMismatch
            }
            guard socketURL.absoluteString == environment.expectedSocketURL else {
                throw AppEnvironmentError.productionSocketMismatch
            }
        }

        self.environment = environment
        self.bundleIdentifier = bundleIdentifier
        self.expectedFirebaseProjectID = expectedFirebaseProjectID
        self.socketURL = socketURL
        let mediaOrigin = infoDictionary["OUTPICK_CHAT_MEDIA_URL"] as? String ?? ""
        let rangeSize = infoDictionary["OUTPICK_CHAT_MEDIA_RANGE_BYTES"] as? String ?? ""
        if mediaOrigin.isEmpty && rangeSize.isEmpty {
            chatMediaRead = nil
        } else {
            guard environment == .development, let bytes = Int(rangeSize), bytes > 0,
                  bytes <= AVAssetExportVideoCompressor.maxChatSourceBytes else {
                throw AppEnvironmentError.invalidURL("OUTPICK_CHAT_MEDIA_URL")
            }
            let origin = try Self.httpsOriginURL("OUTPICK_CHAT_MEDIA_URL", in: infoDictionary)
            guard origin.absoluteString != OutPickEnvironment.production.expectedSocketURL else {
                throw AppEnvironmentError.invalidURL("OUTPICK_CHAT_MEDIA_URL")
            }
            chatMediaRead = ChatMediaRead(origin: origin, rangeBytes: bytes)
        }
        self.googleReversedClientID = googleReversedClientID
        self.kakaoNativeAppKey = kakaoNativeAppKey
        self.kakaoURLScheme = kakaoURLScheme
    }

    static func kakaoFingerprint(for value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(bundle: Bundle = .main) throws -> AppRuntimeConfiguration {
        guard let infoDictionary = bundle.infoDictionary,
              let bundleIdentifier = bundle.bundleIdentifier else {
            throw AppEnvironmentError.missingBundleConfiguration
        }
        return try AppRuntimeConfiguration(
            infoDictionary: infoDictionary,
            bundleIdentifier: bundleIdentifier
        )
    }

    func validate(
        firebase: FirebaseClientConfiguration,
        allowsMissingGoogleOAuth: Bool = false
    ) throws {
        guard firebase.bundleIdentifier == bundleIdentifier else {
            throw AppEnvironmentError.firebaseBundleIdentifierMismatch
        }
        guard firebase.projectID == expectedFirebaseProjectID else {
            throw AppEnvironmentError.firebaseProjectMismatch
        }

        if allowsMissingGoogleOAuth, firebase.clientID == nil, firebase.reversedClientID == nil {
            return
        }

        guard firebase.clientID != nil else {
            throw AppEnvironmentError.missingFirebaseValue("CLIENT_ID")
        }
        guard firebase.reversedClientID == googleReversedClientID else {
            throw AppEnvironmentError.googleCallbackMismatch
        }
    }

    private static func requiredString(_ key: String, in dictionary: [String: Any]) throws -> String {
        guard let rawValue = dictionary[key] as? String else {
            throw AppEnvironmentError.missingInfoValue(key)
        }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw AppEnvironmentError.missingInfoValue(key)
        }
        return value
    }

    private static func httpsOriginURL(_ key: String, in dictionary: [String: Any]) throws -> URL {
        let value = try requiredString(key, in: dictionary)
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.path.isEmpty,
              url.query == nil,
              url.fragment == nil else {
            throw AppEnvironmentError.invalidURL(key)
        }
        return url
    }
}

enum AppEnvironmentError: LocalizedError, Equatable {
    case missingBundleConfiguration
    case missingInfoValue(String)
    case unsupportedEnvironment
    case invalidURL(String)
    case bundleIdentifierMismatch
    case firebaseBundleIdentifierMismatch
    case firebaseProjectMismatch
    case developmentSocketMismatch
    case productionSocketMismatch
    case missingFirebasePlist
    case invalidFirebasePlist
    case missingFirebaseValue(String)
    case googleCallbackMismatch
    case kakaoEnvironmentMismatch
    case kakaoCallbackMismatch

    var errorDescription: String? {
        switch self {
        case .missingBundleConfiguration:
            "앱 Bundle 환경 설정을 읽을 수 없습니다."
        case .missingInfoValue(let key):
            "Info.plist의 \(key) 값이 없습니다."
        case .unsupportedEnvironment:
            "지원하지 않는 OutPick 환경입니다."
        case .invalidURL(let key):
            "Info.plist의 \(key) URL이 올바르지 않습니다."
        case .bundleIdentifierMismatch:
            "앱 환경과 Bundle ID가 일치하지 않습니다."
        case .firebaseBundleIdentifierMismatch:
            "앱 Bundle ID와 Firebase plist의 BUNDLE_ID가 일치하지 않습니다."
        case .firebaseProjectMismatch:
            "앱 환경과 Firebase project가 일치하지 않습니다."
        case .developmentSocketMismatch:
            "Development Socket URL이 canonical URL과 일치하지 않습니다."
        case .productionSocketMismatch:
            "Production Socket URL이 canonical URL과 일치하지 않습니다."
        case .missingFirebasePlist:
            "앱 번들에 GoogleService-Info.plist가 없습니다."
        case .invalidFirebasePlist:
            "GoogleService-Info.plist를 읽을 수 없습니다."
        case .missingFirebaseValue(let key):
            "Firebase plist의 \(key) 값이 없습니다."
        case .googleCallbackMismatch:
            "Google OAuth callback scheme이 Firebase plist와 일치하지 않습니다."
        case .kakaoEnvironmentMismatch:
            "Kakao Native App Key가 앱 환경과 일치하지 않습니다."
        case .kakaoCallbackMismatch:
            "Kakao callback scheme이 앱 환경의 Native App Key와 일치하지 않습니다."
        }
    }
}
