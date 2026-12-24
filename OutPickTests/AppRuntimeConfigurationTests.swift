import Foundation
import Testing
@testable import OutPick

struct AppRuntimeConfigurationTests {
    private let developmentSocketURL =
        "https://outpick-socket-development-xyenspjiwa-du.a.run.app"
    private let productionSocketURL =
        "https://outpick-socket-2w7zhxurhq-du.a.run.app"
    private let developmentKakaoNativeAppKey = "development-kakao-fixture"
    private let productionKakaoNativeAppKey = "production-kakao-fixture"

    @Test func developmentConfigurationAcceptsOnlyDevelopmentBoundaries() throws {
        let configuration = try makeConfiguration(
            environment: "development",
            bundleIdentifier: "GayoonKim.OutPick.dev",
            projectID: "outpick-test",
            socketURL: developmentSocketURL
        )

        #expect(configuration.environment == .development)
        #expect(configuration.socketURL.absoluteString == developmentSocketURL)
        #expect(configuration.chatMediaRead == nil)
    }

    @Test func authenticatedMediaReadRequiresDevelopmentHTTPSOriginAndRangeSize() throws {
        let settings = ["OUTPICK_CHAT_MEDIA_URL": "https://media.invalid", "OUTPICK_CHAT_MEDIA_RANGE_BYTES": "512"]
        let config = try makeConfiguration(environment: "development", bundleIdentifier: "GayoonKim.OutPick.dev",
            projectID: "outpick-test", socketURL: developmentSocketURL, media: settings)
        #expect(config.chatMediaRead?.rangeBytes == 512)
        #expect(config.chatMediaRead?.origin.absoluteString == "https://media.invalid")
        for media in [
            ["OUTPICK_CHAT_MEDIA_URL": "https://media.invalid"],
            ["OUTPICK_CHAT_MEDIA_URL": "http://media.invalid", "OUTPICK_CHAT_MEDIA_RANGE_BYTES": "512"],
            ["OUTPICK_CHAT_MEDIA_URL": productionSocketURL, "OUTPICK_CHAT_MEDIA_RANGE_BYTES": "512"],
            ["OUTPICK_CHAT_MEDIA_URL": "https://media.invalid", "OUTPICK_CHAT_MEDIA_RANGE_BYTES": "0"]
        ] {
            expectError(.invalidURL("OUTPICK_CHAT_MEDIA_URL")) {
                _ = try makeConfiguration(environment: "development", bundleIdentifier: "GayoonKim.OutPick.dev",
                    projectID: "outpick-test", socketURL: developmentSocketURL, media: media)
            }
        }
        expectError(.invalidURL("OUTPICK_CHAT_MEDIA_URL")) {
            _ = try makeConfiguration(environment: "production", bundleIdentifier: "GayoonKim.OutPick",
                projectID: "outpick-664ae", socketURL: productionSocketURL, media: settings)
        }
    }

    @Test func productionConfigurationRequiresCanonicalSocket() throws {
        let configuration = try makeConfiguration(
            environment: "production",
            bundleIdentifier: "GayoonKim.OutPick",
            projectID: "outpick-664ae",
            socketURL: productionSocketURL
        )

        #expect(configuration.environment == .production)
        #expect(configuration.socketURL.absoluteString == productionSocketURL)
    }

    @Test func developmentRejectsProductionSocket() {
        expectError(.developmentSocketMismatch) {
            _ = try makeConfiguration(
                environment: "development",
                bundleIdentifier: "GayoonKim.OutPick.dev",
                projectID: "outpick-test",
                socketURL: productionSocketURL
            )
        }
    }

    @Test func developmentRejectsProductionSocketURLVariants() {
        let variants = [
            "\(productionSocketURL)/",
            "\(productionSocketURL)?source=development",
            "\(productionSocketURL)#development",
            "https://outpick-socket-2w7zhxurhq-du.a.run.app:443"
        ]

        for socketURL in variants {
            expectError(.invalidURL("OUTPICK_SOCKET_URL")) {
                _ = try makeConfiguration(
                    environment: "development",
                    bundleIdentifier: "GayoonKim.OutPick.dev",
                    projectID: "outpick-test",
                    socketURL: socketURL
                )
            }
        }
    }

    @Test func developmentRequiresCanonicalSocket() {
        expectError(.developmentSocketMismatch) {
            _ = try makeConfiguration(
                environment: "development",
                bundleIdentifier: "GayoonKim.OutPick.dev",
                projectID: "outpick-test",
                socketURL: "https://other-development-socket.example.com"
            )
        }
    }

    @Test func productionRejectsCanonicalSocketVariant() {
        expectError(.invalidURL("OUTPICK_SOCKET_URL")) {
            _ = try makeConfiguration(
                environment: "production",
                bundleIdentifier: "GayoonKim.OutPick",
                projectID: "outpick-664ae",
                socketURL: "\(productionSocketURL)/"
            )
        }
    }

    @Test func firebaseBundleAndProjectMustMatchRuntimeEnvironment() throws {
        let configuration = try makeConfiguration(
            environment: "development",
            bundleIdentifier: "GayoonKim.OutPick.dev",
            projectID: "outpick-test",
            socketURL: developmentSocketURL
        )
        let wrongBundle = try FirebaseClientConfiguration(dictionary: [
            "BUNDLE_ID": "GayoonKim.OutPick",
            "PROJECT_ID": "outpick-test",
            "CLIENT_ID": "development.apps.googleusercontent.com",
            "REVERSED_CLIENT_ID": "com.googleusercontent.apps.development"
        ])

        expectError(.firebaseBundleIdentifierMismatch) {
            try configuration.validate(firebase: wrongBundle)
        }
    }

    @Test func developmentRejectsProductionFirebaseProject() throws {
        let configuration = try makeConfiguration(
            environment: "development",
            bundleIdentifier: "GayoonKim.OutPick.dev",
            projectID: "outpick-test",
            socketURL: developmentSocketURL
        )
        let productionProject = try FirebaseClientConfiguration(dictionary: [
            "BUNDLE_ID": "GayoonKim.OutPick.dev",
            "PROJECT_ID": "outpick-664ae",
            "CLIENT_ID": "development.apps.googleusercontent.com",
            "REVERSED_CLIENT_ID": "com.googleusercontent.apps.development"
        ])

        expectError(.firebaseProjectMismatch) {
            try configuration.validate(firebase: productionProject)
        }
    }

    @Test func productionRejectsDevelopmentFirebaseProject() throws {
        let configuration = try makeConfiguration(
            environment: "production",
            bundleIdentifier: "GayoonKim.OutPick",
            projectID: "outpick-664ae",
            socketURL: productionSocketURL
        )
        let developmentProject = try FirebaseClientConfiguration(dictionary: [
            "BUNDLE_ID": "GayoonKim.OutPick",
            "PROJECT_ID": "outpick-test",
            "CLIENT_ID": "production.apps.googleusercontent.com",
            "REVERSED_CLIENT_ID": "com.googleusercontent.apps.development"
        ])

        expectError(.firebaseProjectMismatch) {
            try configuration.validate(firebase: developmentProject)
        }
    }

    @Test func googleCallbackMustMatchFirebasePlist() throws {
        let configuration = try makeConfiguration(
            environment: "production",
            bundleIdentifier: "GayoonKim.OutPick",
            projectID: "outpick-664ae",
            socketURL: productionSocketURL
        )
        let wrongCallback = try FirebaseClientConfiguration(dictionary: [
            "BUNDLE_ID": "GayoonKim.OutPick",
            "PROJECT_ID": "outpick-664ae",
            "CLIENT_ID": "production.apps.googleusercontent.com",
            "REVERSED_CLIENT_ID": "com.googleusercontent.apps.wrong"
        ])

        expectError(.googleCallbackMismatch) {
            try configuration.validate(firebase: wrongCallback)
        }
    }

    @Test func kakaoCallbackMustMatchNativeAppKey() {
        expectError(.kakaoCallbackMismatch) {
            _ = try makeConfiguration(
                environment: "development",
                bundleIdentifier: "GayoonKim.OutPick.dev",
                projectID: "outpick-test",
                socketURL: developmentSocketURL,
                kakaoURLScheme: "kakaowrong-key"
            )
        }
    }

    @Test func developmentRejectsProductionKakaoConfiguration() {
        expectError(.kakaoEnvironmentMismatch) {
            _ = try makeConfiguration(
                environment: "development",
                bundleIdentifier: "GayoonKim.OutPick.dev",
                projectID: "outpick-test",
                socketURL: developmentSocketURL,
                kakaoNativeAppKey: productionKakaoNativeAppKey
            )
        }
    }

    @Test func productionRejectsDevelopmentKakaoConfiguration() {
        expectError(.kakaoEnvironmentMismatch) {
            _ = try makeConfiguration(
                environment: "production",
                bundleIdentifier: "GayoonKim.OutPick",
                projectID: "outpick-664ae",
                socketURL: productionSocketURL,
                kakaoNativeAppKey: developmentKakaoNativeAppKey
            )
        }
    }

    @Test func bundledRuntimeUsesApprovedKakaoFingerprint() throws {
        let configuration = try AppRuntimeConfiguration.load()
        #expect(configuration.environment == .development)
    }

    @Test func developmentRejectsUnapprovedKakaoConfiguration() {
        expectError(.kakaoEnvironmentMismatch) {
            _ = try makeConfiguration(
                environment: "development",
                bundleIdentifier: "GayoonKim.OutPick.dev",
                projectID: "outpick-test",
                socketURL: developmentSocketURL,
                kakaoNativeAppKey: "unapproved-kakao-fixture"
            )
        }
    }

    private func makeConfiguration(
        environment: String,
        bundleIdentifier: String,
        projectID: String,
        socketURL: String,
        kakaoNativeAppKey: String? = nil,
        kakaoURLScheme: String? = nil,
        media: [String: String] = [:]
    ) throws -> AppRuntimeConfiguration {
        let resolvedKakaoNativeAppKey = kakaoNativeAppKey ?? expectedKakaoNativeAppKey(
            for: environment
        )
        return try AppRuntimeConfiguration(
            infoDictionary: [
                "OUTPICK_ENVIRONMENT": environment,
                "OUTPICK_EXPECTED_FIREBASE_PROJECT_ID": projectID,
                "OUTPICK_SOCKET_URL": socketURL,
                "OUTPICK_GOOGLE_REVERSED_CLIENT_ID": "com.googleusercontent.apps.development",
                "OUTPICK_KAKAO_NATIVE_APP_KEY": resolvedKakaoNativeAppKey,
                "OUTPICK_KAKAO_URL_SCHEME": kakaoURLScheme ?? "kakao\(resolvedKakaoNativeAppKey)"
            ].merging(media) { _, value in value },
            bundleIdentifier: bundleIdentifier,
            expectedKakaoFingerprint: { environment in
                AppRuntimeConfiguration.kakaoFingerprint(for: expectedKakaoNativeAppKey(
                    for: environment.rawValue
                ))
            }
        )
    }

    private func expectedKakaoNativeAppKey(for environment: String) -> String {
        environment == "production" ? productionKakaoNativeAppKey : developmentKakaoNativeAppKey
    }

    private func expectError(
        _ expectedError: AppEnvironmentError,
        operation: () throws -> Void
    ) {
        do {
            try operation()
            Issue.record("예상한 환경 검증 오류가 발생하지 않았습니다.")
        } catch let error as AppEnvironmentError {
            #expect(error == expectedError)
        } catch {
            Issue.record("예상하지 못한 오류입니다: \(error)")
        }
    }
}
