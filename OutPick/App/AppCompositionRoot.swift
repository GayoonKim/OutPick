//
//  AppCompositionRoot.swift
//  OutPick
//
//  Created by Codex on 6/25/26.
//

import FirebaseFirestore
import UIKit

@MainActor
enum AppCompositionRoot {
    typealias DatabaseFactory = () throws -> AppDatabase

    static func makeCoordinator(
        window: UIWindow,
        makeDatabase: DatabaseFactory = AppDatabase.live
    ) throws -> AppCoordinator {
        let appDatabase: AppDatabase
        do {
            appDatabase = try makeDatabase()
        } catch {
            throw AppBootstrapError.localDatabaseInitializationFailed(underlying: error)
        }

        let db = Firestore.firestore()
        let avatarImageManager = AvatarImageService(
            imageStorageRepository: FirebaseRepositoryProvider.shared.imageStorageRepository,
            promotionEncoding: ImageCachePromotionEncoding(
                maximumBytes: AvatarImageRequest.thumbnailMaximumBytes,
                encode: { $0.jpegData(compressionQuality: 0.8) }
            ),
            requiresSession: true,
            sessionOwnerDefaults: .standard
        )
        let publicProfileRepository = AvatarObservingPublicProfileRepository(
            base: FirestoreUserPublicProfileRepository(db: db), images: avatarImageManager
        )
        let userProfileRepository: UserProfileRepositoryProtocol = UserProfileRepository(db: db)
        let currentUserSessionStore = CurrentUserSessionStore()
        let currentUserStylePreferenceStore = CurrentUserStylePreferenceStore()
        let currentUserProvider = LoginManagerCurrentUserProvider(
            sessionStore: currentUserSessionStore
        )
        let cloudFunctionsTransport = FirebaseCloudFunctionsTransport(
            preservingErrorDetailsForCalls: ["submitBrandRequest", "listMyBrandRequests"]
        )
        #if DEBUG
        let brandRequestEvidenceTransport = DevelopmentBrandRequestEvidenceTransport.makeIfEnabled(
            base: cloudFunctionsTransport
        )
        #else
        let brandRequestEvidenceTransport: (any CloudFunctionsTransporting)? = nil
        #endif
        let accountRepository = FirestoreCurrentUserAccountRepository(db: db)
        let moderationRepository = CloudFunctionsCurrentUserModerationRepository(
            transport: cloudFunctionsTransport
        )
        let profileMutationRepository = CloudFunctionsProfileMutationRepository(
            transport: cloudFunctionsTransport
        )
        let styleMoodRepository = FirestoreStyleMoodRepository(db: db)
        let loadCurrentUserBootstrapUseCase = LoadCurrentUserBootstrapUseCase(
            moderationRepository: moderationRepository,
            accountRepository: accountRepository,
            publicProfileRepository: publicProfileRepository
        )
        let completeOnboardingUseCase = CompleteOnboardingUseCase(
            mutationRepository: profileMutationRepository,
            avatarUploader: FirebaseProfileAvatarUploader(
                imageRepository: FirebaseRepositoryProvider.shared.imageStorageRepository
            )
        )
        let updatePublicProfileUseCase = UpdatePublicProfileUseCase(
            mutationRepository: profileMutationRepository,
            avatarUploader: FirebaseProfileAvatarUploader(
                imageRepository: FirebaseRepositoryProvider.shared.imageStorageRepository
            ),
            avatarImages: avatarImageManager
        )
        let updateStylePreferencesUseCase = UpdateStylePreferencesUseCase(
            mutationRepository: profileMutationRepository
        )
        let checkNicknameAvailabilityUseCase = CheckNicknameAvailabilityUseCase(
            mutationRepository: profileMutationRepository
        )
        let recentSearchStore = RoomRecentSearchStore()
        let socialAuthRepository = DefaultSocialAuthRepository.live(
            transport: cloudFunctionsTransport,
            onPendingDeletion: recentSearchStore.recordConfirmedDeletion
        )
        let accountDeletionRepository = CloudFunctionsAccountDeletionRepository(
            transport: cloudFunctionsTransport
        )
        let accountDeletionReceiptStore = AccountDeletionReceiptStore()
        let accountDeletionLocalDataScrubber = AccountDeletionLocalDataScrubber(
            database: appDatabase,
            avatarImages: avatarImageManager
        )
        let requestAccountDeletionUseCase = RequestAccountDeletionUseCase(
            repository: accountDeletionRepository,
            reauthenticator: socialAuthRepository,
            receiptStore: accountDeletionReceiptStore,
            localDataScrubber: accountDeletionLocalDataScrubber,
            recentSearchStore: recentSearchStore
        )
        let cancelAccountDeletionUseCase = CancelAccountDeletionUseCase(
            repository: accountDeletionRepository,
            reauthenticator: socialAuthRepository,
            receiptStore: accountDeletionReceiptStore
        )
        let loadAccountDeletionStatusUseCase = LoadAccountDeletionStatusUseCase(
            repository: accountDeletionRepository,
            receiptStore: accountDeletionReceiptStore
        )
        let userBlockVisibilityStore = UserBlockVisibilityStore()
        let userBlockRepository = CloudFunctionsUserBlockRepository(
            transport: cloudFunctionsTransport,
            db: db
        )
        let userBlockSessionController = UserBlockSessionController(
            repository: userBlockRepository,
            snapshotStore: UserDefaultsUserBlockSnapshotStore(),
            visibilityStore: userBlockVisibilityStore
        )
        let lookbookProvider = LookbookRepositoryProvider.live(
            transport: cloudFunctionsTransport,
            brandRequestTransport: brandRequestEvidenceTransport,
            userBlockRepository: userBlockRepository,
            importRequestStore: GRDBLookbookImportRequestStore(database: appDatabase),
            currentUserUIDProvider: { currentUserProvider.canonicalUserID }
        )
        let realtimeSocketService = RealtimeSocketService(
            gapRecoveryLoader: FirebaseChatRealtimeGapRecoveryLoader(db: db),
            userBlockVisibilityStore: userBlockVisibilityStore,
            onSessionReplaced: { uid, operationID in
                await LoginManager.shared.handleDeviceReplacement(uid: uid, operationID: operationID)
            },
            onSessionVerificationNeeded: { uid in
                await LoginManager.shared.recheckDeviceSession(uid: uid) == .active
            },
            canSendForSession: { uid in
                guard DeviceSessionClient.isEnabled else { return true }
                let login = LoginManager.shared
                return login.authenticatedUser?.identityKey == uid && login.activeSessionVersion != nil
            },
            onSessionConnected: { uid in
                AppCoordinator.activeCoordinator?.resumeInterruptedUploads(uid: uid)
            }
        )
        BannerManager.shared.configure(
            realtimeSocketService: realtimeSocketService,
            userBlockVisibilityStore: userBlockVisibilityStore
        )
        let joinedRoomsStore = JoinedRoomsSessionStore()
        let appSessionRuntime = AppSessionRuntime(
            realtimeSocketService: realtimeSocketService,
            currentUserProvider: currentUserProvider
        )
        let chatPersistence = ChatPersistenceProvider(database: appDatabase)
        let appFeatureGateStore = AppFeatureGateStore()
        let rolloutDecisionUseCase = LoadAppRolloutDecisionUseCase(
            repository: FirebaseRemoteConfigAppRolloutRepository()
        )

        return AppCoordinator(
            window: window,
            lookbookProvider: lookbookProvider,
            userProfileRepository: userProfileRepository,
            publicProfileRepository: publicProfileRepository,
            loadCurrentUserBootstrapUseCase: loadCurrentUserBootstrapUseCase,
            styleMoodRepository: styleMoodRepository,
            checkNicknameAvailabilityUseCase: checkNicknameAvailabilityUseCase,
            completeOnboardingUseCase: completeOnboardingUseCase,
            updatePublicProfileUseCase: updatePublicProfileUseCase,
            updateStylePreferencesUseCase: updateStylePreferencesUseCase,
            requestAccountDeletionUseCase: requestAccountDeletionUseCase,
            cancelAccountDeletionUseCase: cancelAccountDeletionUseCase,
            loadAccountDeletionStatusUseCase: loadAccountDeletionStatusUseCase,
            accountDeletionLocalDataScrubber: accountDeletionLocalDataScrubber,
            accountRepository: accountRepository,
            joinedRoomsStore: joinedRoomsStore,
            socialAuthRepository: socialAuthRepository,
            currentUserSessionStore: currentUserSessionStore,
            currentUserStylePreferenceStore: currentUserStylePreferenceStore,
            currentUserProvider: currentUserProvider,
            recentSearchStore: recentSearchStore,
            realtimeSocketService: realtimeSocketService,
            avatarImageManager: avatarImageManager,
            appSessionRuntime: appSessionRuntime,
            chatPersistence: chatPersistence,
            rolloutDecisionUseCase: rolloutDecisionUseCase,
            appFeatureGateStore: appFeatureGateStore,
            userBlockVisibilityStore: userBlockVisibilityStore,
            userBlockSessionController: userBlockSessionController,
            userBlockRepository: userBlockRepository
        )
    }
}
