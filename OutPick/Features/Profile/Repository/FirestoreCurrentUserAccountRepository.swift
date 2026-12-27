import FirebaseFirestore
import Foundation

final class FirestoreCurrentUserAccountRepository: CurrentUserAccountRepositoryProtocol {
    private let db: Firestore

    init(db: Firestore) {
        self.db = db
    }

    func fetchAccount(userID: String) async throws -> UserAccount? {
        let snapshot = try await accountDocument(userID: userID).getDocument()
        guard snapshot.exists else { return nil }
        guard let data = snapshot.data(),
              let dto = UserAccountDTO(userID: snapshot.documentID, data: data) else {
            throw FirebaseError.FailedToFetchProfile
        }
        return try UserAccountMapper.toDomain(dto)
    }

    func confirmPendingDeletion(userID: String) async throws -> Bool {
        let snapshot = try await accountDocument(userID: userID).getDocument(source: .server)
        return !snapshot.metadata.isFromCache && !snapshot.metadata.hasPendingWrites &&
            snapshot.get("accountStatus") as? String == UserAccountStatus.deletionPending.rawValue
    }

    private func accountDocument(userID: String) throws -> DocumentReference {
        let normalizedUserID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedUserID.isEmpty == false, normalizedUserID.contains("/") == false else {
            throw FirebaseError.FailedToFetchProfile
        }

        return db.collection("users").document(normalizedUserID)
    }
}
