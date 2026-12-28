import UIKit

protocol AccountDeletionReauthenticating {
    var deviceSessions: DeviceSessionClient? { get }
    @MainActor
    func reauthenticateForAccountDeletion(
        expectedUser: AuthenticatedUser,
        presenter: UIViewController
    ) async throws

    @MainActor
    func authenticatePendingAccount(
        provider: AuthProvider,
        presenter: UIViewController
    ) async throws -> AuthenticatedUser
}

extension AccountDeletionReauthenticating {
    var deviceSessions: DeviceSessionClient? { nil }
}
