import FirebaseFirestore
import Foundation

final class FirestoreCurrentUserAccountRepository: CurrentUserAccountRepositoryProtocol {
    private let db: Firestore

    init(db: Firestore) {
        self.db = db
    }

    func fetchAccount(userID: String) async throws -> UserAccount? {
        let normalizedUserID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedUserID.isEmpty == false, normalizedUserID.contains("/") == false else {
            throw FirebaseError.FailedToFetchProfile
        }

        let document = db.collection("users").document(normalizedUserID)
        var snapshot = try await document.getDocument()
        // 탈퇴 여부는 캐시나 아직 서버에 반영되지 않은 쓰기만으로 판단하지 않는다.
        if snapshot.get("accountStatus") as? String == UserAccountStatus.deletionPending.rawValue,
           snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites {
            snapshot = try await document.getDocument(source: .server)
            guard !snapshot.metadata.isFromCache, !snapshot.metadata.hasPendingWrites else {
                throw FirebaseError.FailedToFetchProfile
            }
        }
        guard snapshot.exists else { return nil }
        guard let data = snapshot.data(),
              let dto = UserAccountDTO(userID: normalizedUserID, data: data) else {
            throw FirebaseError.FailedToFetchProfile
        }
        return try UserAccountMapper.toDomain(dto)
    }
}
