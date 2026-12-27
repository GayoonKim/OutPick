import Foundation

protocol CurrentUserAccountRepositoryProtocol {
    func fetchAccount(userID: String) async throws -> UserAccount?
    func confirmPendingDeletion(userID: String) async throws -> Bool
}
