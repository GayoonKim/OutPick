//
//  ChatContainer.swift
//  OutPick
//
//  Created by Codex on 2/10/26.
//

import Foundation

/// Chat feature DI container.
@MainActor
final class ChatContainer {
    private let messageCacheSession = ChatMessageCacheSession()
    private let chatControllers = NSHashTable<ChatViewController>.weakObjects()
    private var networkPhase: ChatMediaReconnectState.Phase = .ready

    func trackMediaSession(of controller: ChatViewController) {
        chatControllers.add(controller)
        controller.mediaFeedbackPresenter = { [weak self, weak controller] in
            guard let self, let controller else { return nil }
            return self.chatControllers.allObjects.first {
                $0.room?.id == controller.room?.id && $0.viewIfLoaded?.window != nil && !$0.mediaSessionInvalidated
            }
        }
        // 같은 방을 다시 열어도 먼저 시작한 작업의 소유자는 기존 화면이다.
        controller.otherMediaOwner = { [weak self, weak controller] messageID in
            guard let self, let controller else { return nil }
            return self.chatControllers.allObjects.first {
                $0 !== controller && $0.room?.id == controller.room?.id && !$0.mediaSessionInvalidated
                    && $0.pendingMediaUploadStore.uploadState(for: messageID)?.presentationState == .inProgress
            }
        }
        controller.onMediaStateChanged = { [weak self, weak controller] messageID, removed in
            guard let self, let controller else { return }
            for other in self.chatControllers.allObjects where other !== controller && other.room?.id == controller.room?.id {
                guard other.viewIfLoaded?.window != nil, !other.mediaSessionInvalidated,
                      other.stagedMessageForOutbox(messageID: messageID)?.seq == 0 else { continue }
                if removed {
                    other.removeMessageFromWindow(messageID: messageID)
                } else {
                    other.reconfigureMessageItem(messageID: messageID)
                }
            }
        }
        controller.onMediaPublished = { [weak self, weak controller] message in
            guard let self, let controller, !controller.mediaSessionInvalidated else { return }
            for other in self.chatControllers.allObjects where other !== controller && other.room?.id == message.roomID {
                // 취소 시 임시 메시지를 먼저 지웠더라도 서버에서 게시가 확인되면 수신 경로로 복원한다.
                guard other.viewIfLoaded?.window != nil, !other.mediaSessionInvalidated, !other.mediaSessionStopped,
                      (other.stagedMessageForOutbox(messageID: message.ID)?.seq ?? 0) == 0 else { continue }
                await other.handleIncomingMessage(message)
            }
        }
        switch networkPhase {
        case .offline: controller.pauseForNetworkLoss()
        case .checking: controller.beginMediaReconnection()
        case .unavailable:
            controller.beginMediaReconnection()
            controller.mediaReconnectionFailed()
        case .ended: controller.invalidateMediaSession()
        case .ready:
            if DeviceSessionClient.isEnabled { controller.mediaReconnect.requireConfirmationForCachedMedia() }
        }
    }

    func pauseForNetworkLoss() {
        networkPhase = .offline
        for controller in chatControllers.allObjects { controller.pauseForNetworkLoss() }
    }

    func beginMediaReconnection() {
        networkPhase = .checking
        for controller in chatControllers.allObjects { controller.beginMediaReconnection() }
    }

    func mediaReconnectionFailed() {
        networkPhase = .unavailable
        for controller in chatControllers.allObjects { controller.mediaReconnectionFailed() }
    }

    func resumeMediaAfterSessionCheck() {
        networkPhase = .ready
        for controller in chatControllers.allObjects {
            controller.resumeMediaAfterSessionCheck()
        }
    }

    func pauseMediaForSessionCheck() {
        networkPhase = .checking
        for controller in chatControllers.allObjects {
            controller.pauseMediaForSessionCheck()
        }
    }

    func invalidateMessageCacheSession() {
        networkPhase = .ended
        for controller in chatControllers.allObjects {
            controller.invalidateMediaSession()
        }
        chatControllers.removeAllObjects()
        chatRoomSearchSessionUseCase.stop()
        recentSearchSession?.invalidate()
        messageCacheSession.invalidate()
        originalFiles.invalidateSession()
        chatVideoPlaybackResolver.invalidateSession()
        signedDownloads.invalidateSession()
    }

    func handleConfirmedRoomExit(roomID: String) -> Task<Bool, Never>? {
        guard networkPhase != .ended else { return nil }
        signedDownloads.stopRoomVideos(roomID: roomID)
        chatVideoPlaybackResolver.stopRoomVideos(roomID: roomID)
        var interrupted: [Task<Void, Never>] = []
        for controller in chatControllers.allObjects where controller.room?.id == roomID {
            controller.stopRoomVideos()
            interrupted.append(contentsOf: controller.cancelRoomUploads())
        }
        let localData = persistence.roomLocalDataStore
        let outbox = chatOutgoingOutboxUseCase
        return Task { [originalFiles] in
            let paths = (try? await localData.videoOriginalPaths(roomID: roomID)) ?? []
            await originalFiles.removeVideoOriginals(roomID: roomID, legacyPaths: paths)
            // 앱을 다시 열었을 때 가입 목록에 방이 없어도 저장된 전송 기록은 남아 있을 수 있다.
            for task in interrupted { await task.value }
            return await outbox.cancelPendingMessages(roomID: roomID)
        }
    }
    private let originalFiles: ChatOriginalFileService
    private let signedDownloads: ChatMediaSignedDownloadService
    private let mediaCleaner: DefaultChatDeletionMediaCleaner
    let originalFileAccountID: String
    let persistence: ChatPersistenceProvider
    let chatRoomSearchSessionUseCase: any ChatRoomSearchSessionUseCaseProtocol
    private let searchAppLifecycle: ChatSearchAppLifecycleBinding
    let firebaseRepositories: FirebaseRepositoryProviding
    let roomRepository: FirebaseChatRoomRepositoryProtocol
    let userProfileRepository: UserProfileRepositoryProtocol
    let publicProfileRepository: UserPublicProfileRepositoryProtocol
    let joinedRoomsStore: JoinedRoomsSessionStoring
    let joinedRoomsRuntime: JoinedRoomsSessionRuntimeHandling
    let roomReadStateStore: ChatRoomReadStateStore
    let currentUserProvider: CurrentUserProviding
    let realtimeSocketService: RealtimeSocketService
    let userBlockVisibilityStore: any UserBlockVisibilityChecking
    let featureGate: any AppFeatureGateChecking

    private let managers: ChatManagerProvider
    private let avatarImageManager: AvatarImageManaging
    private let roomListUseCase: RoomListUseCaseProtocol
    private let joinedRoomsUseCase: JoinedRoomsUseCaseProtocol
    private let chatVisibleUnreadUseCase: any ChatVisibleUnreadUseCaseProtocol
    private let roomSearchUseCase: RoomSearchUseCaseProtocol
    private let recentSearchSession: RoomRecentSearchStore.Session?
    private let chatRoomMessageUseCase: ChatRoomMessageUseCaseProtocol
    private let chatMessageSendingRepository: ChatMessageSendingRepositoryProtocol
    private let chatMediaMessageSendingRepository: ChatMediaMessageSendingRepositoryProtocol
    private let chatRoomRealtimeUseCase: ChatRoomRealtimeUseCaseProtocol
    private let chatRoomRuntimeUseCase: ChatRoomRuntimeUseCaseProtocol
    private let chatInitialLoadUseCase: ChatInitialLoadUseCaseProtocol
    private let chatDeletionSyncUseCase: ChatDeletionSyncUseCaseProtocol
    private let chatRoomLifecycleUseCase: ChatRoomLifecycleUseCaseProtocol
    private let chatRoomExitUseCase: ChatRoomExitUseCaseProtocol
    let roomClosureAcknowledgementUseCase: ChatRoomClosureAcknowledging
    private let moderationLifecycleRepository: ChatModerationLifecycleRepositoryProtocol
    private let roleMutationRepository: ChatRoomRoleMutationRepositoryProtocol
    private let observeRoomRoleUseCase: ObserveChatRoomRoleUseCaseProtocol
    private let chatMediaUploadUseCase: ChatMediaUploadUseCaseProtocol
    let mediaSelectionUseCase: ChatMediaSelectionUseCase
    private let chatOutgoingOutboxUseCase: ChatOutgoingOutboxUseCaseProtocol
    private let attachmentImageLoader: ChatAttachmentImageLoading
    private let chatVideoThumbnailGenerator: ChatVideoThumbnailGenerating
    private let storageDownloadURLCache: ChatStorageURLResolving
    private let chatVideoPlaybackResolver: DefaultChatVideoPlaybackResolver
    private let photoLibrarySaver: PhotoLibrarySaving
    private let mediaProcessor: MediaProcessingServiceProtocol
    private let loadShareableJoinedRoomsUseCase: LoadShareableJoinedRoomsUseCaseProtocol
    private let shareLookbookContentToChatUseCase: ShareLookbookContentToChatUseCaseProtocol
    private let blockUserUseCase: any BlockUserUseCaseProtocol
    private let submitModerationReportUseCase: any SubmitChatModerationReportUseCaseProtocol

    init(
        persistence: ChatPersistenceProvider,
        roomRepository: FirebaseChatRoomRepositoryProtocol? = nil,
        userProfileRepository: UserProfileRepositoryProtocol? = nil,
        publicProfileRepository: UserPublicProfileRepositoryProtocol,
        joinedRoomsStore: JoinedRoomsSessionStoring,
        joinedRoomsRuntime: JoinedRoomsSessionRuntimeHandling,
        currentUserProvider: CurrentUserProviding,
        recentSearchStore: RoomRecentSearchStore,
        networkStatusProvider: NetworkStatusProviding = NWPathNetworkStatusProvider(),
        realtimeSocketService: RealtimeSocketService,
        avatarImageManager: AvatarImageManaging,
        featureGate: any AppFeatureGateChecking,
        userBlockVisibilityStore: any UserBlockVisibilityChecking = UserBlockVisibilityStore(),
        userBlockRepository: any UserBlockRepositoryProtocol = CloudFunctionsUserBlockRepository(),
        userBlockSessionSynchronizer: (any UserBlockSessionSynchronizing)? = nil,
        roomReadStateStore: ChatRoomReadStateStore? = nil,
        announcementRepository: FirebaseAnnouncementRepositoryProtocol? = nil,
        repositories: FirebaseRepositoryProviding = FirebaseRepositoryProvider.shared
    ) {
        self.persistence = persistence
        let selectionRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatMediaSelections", isDirectory: true)
        let mediaLimits = ChatMediaPipelineLimits.forCurrentProcess()
        let selections = ChatMediaSelectionRepository(persistence: persistence.outboxStore, root: selectionRoot)
        self.mediaSelectionUseCase = ChatMediaSelectionUseCase(repository: selections, limits: mediaLimits)
        self.firebaseRepositories = repositories
        let signedDownloads = ChatMediaSignedDownloadService(canPlayVideo: { joinedRoomsStore.canPlayVideo(in: $0) })
#if DEBUG
        signedDownloads.httpQA = ChatSignedURLHTTPQA.enabledForCurrentProcess()
        signedDownloads.boundaryQA = ChatMediaBoundaryQA.enabledForCurrentProcess()
#endif
        self.signedDownloads = signedDownloads
        let attachmentImageLoader = ChatAttachmentImageService(
            imageStorageRepository: repositories.imageStorageRepository,
            ownerAccountID: currentUserProvider.canonicalUserID,
            signedDownloads: signedDownloads
        )
        self.attachmentImageLoader = attachmentImageLoader
        self.originalFileAccountID = currentUserProvider.canonicalUserID
        self.recentSearchSession = recentSearchStore.beginSession(accountID: originalFileAccountID)
        let originalFiles = ChatOriginalFileService(
            accountID: currentUserProvider.canonicalUserID,
            store: .shared,
            transport: FirebaseChatOriginalFileTransport(repository: repositories.imageStorageRepository, signedDownloads: signedDownloads)
        )
        self.originalFiles = originalFiles
        let playbackResolver = DefaultChatVideoPlaybackResolver(
            repository: SignedChatVideoPlaybackURLRepository(service: signedDownloads),
            originalFiles: originalFiles, readClient: signedDownloads,
            isParticipant: { joinedRoomsStore.canPlayVideo(in: $0) })
        self.chatVideoPlaybackResolver = playbackResolver
        self.storageDownloadURLCache = playbackResolver
        let searchDeletionFence = ChatSearchDeletionFence()
        let mediaCleaner = DefaultChatDeletionMediaCleaner(
            imageLoader: attachmentImageLoader,
            videoDiskCache: OPVideoDiskCache.shared,
            storageURLResolver: playbackResolver,
            originalFiles: originalFiles,
            signedDownloads: signedDownloads
        )
        self.mediaCleaner = mediaCleaner
        let deletionSyncUseCase = ChatDeletionSyncUseCase(
            repository: FirebaseChatDeletionSyncRepository(
                messageRepository: repositories.messageRepository
            ),
            persistence: persistence.deletionSyncStore,
            mediaCleaner: mediaCleaner,
            searchFence: searchDeletionFence
        )
        self.chatDeletionSyncUseCase = deletionSyncUseCase
        let moderationLifecycleRepository = CloudFunctionsChatModerationLifecycleRepository(
            currentUserID: { currentUserProvider.canonicalUserID }
        )
        self.moderationLifecycleRepository = moderationLifecycleRepository
        self.roleMutationRepository = moderationLifecycleRepository
        self.observeRoomRoleUseCase = ObserveChatRoomRoleUseCase(
            repository: FirestoreChatRoomRoleRepository()
        )
        let managers = ChatManagerProvider(
            repositories: repositories,
            publicProfileRepository: publicProfileRepository,
            persistence: persistence,
            moderationLifecycleRepository: moderationLifecycleRepository,
            deletionSanitizer: deletionSyncUseCase,
            searchVisibility: userBlockVisibilityStore as? any UserBlockVisibilityObserving,
            searchDeletionFence: searchDeletionFence,
            cacheSession: messageCacheSession,
            currentAccountID: { currentUserProvider.canonicalUserID },
            networkStatusProvider: networkStatusProvider
        )
        self.managers = managers
        self.avatarImageManager = avatarImageManager
        self.roomRepository = roomRepository ?? repositories.chatRoomRepository
        self.userProfileRepository = userProfileRepository ?? repositories.userProfileRepository
        self.publicProfileRepository = publicProfileRepository
        self.joinedRoomsStore = joinedRoomsStore
        self.joinedRoomsRuntime = joinedRoomsRuntime
        self.currentUserProvider = currentUserProvider
        self.realtimeSocketService = realtimeSocketService
        self.featureGate = featureGate
        self.userBlockVisibilityStore = userBlockVisibilityStore
        self.blockUserUseCase = BlockUserUseCase(
            repository: userBlockRepository,
            sessionSynchronizer: userBlockSessionSynchronizer
        )
        self.submitModerationReportUseCase = SubmitChatModerationReportUseCase(
            repository: CloudFunctionsChatModerationReportingRepository()
        )
        let resolvedRoomReadStateStore = roomReadStateStore ?? ChatRoomReadStateStore()
        self.roomReadStateStore = resolvedRoomReadStateStore
        BannerManager.shared.configure(
            roomReadStateStore: resolvedRoomReadStateStore,
            roomRepository: self.roomRepository
        )
        let announcementRepository = announcementRepository ?? repositories.announcementRepository
        self.roomListUseCase = RoomListUseCase(
            roomRepository: self.roomRepository,
            profileSyncManager: managers.profileSyncManager,
            sanitizeCachedMessages: { messages, roomID in
                let accountID = currentUserProvider.canonicalUserID
                let sanitized = try await persistence.deletionSyncStore.sanitize(
                    messages, accountID: accountID, roomID: roomID
                )
                guard accountID == currentUserProvider.canonicalUserID else { throw CancellationError() }
                return sanitized
            }
        )
        let roomLocalExitCleaner = DefaultChatRoomLocalExitCleaner(
            localDataStore: persistence.roomLocalDataStore,
            joinedRoomsStore: joinedRoomsStore,
            joinedRoomsRuntime: joinedRoomsRuntime,
            roomRepository: self.roomRepository,
            currentUserProvider: currentUserProvider,
            cacheSession: messageCacheSession
        )
        self.chatRoomExitUseCase = ChatRoomExitUseCase(
            repository: DefaultChatRoomExitRepository(
                socket: realtimeSocketService,
                moderationLifecycleRepository: moderationLifecycleRepository,
                roleMutationRepository: moderationLifecycleRepository,
                currentUserID: { currentUserProvider.canonicalUserID }
            ),
            localCleaner: roomLocalExitCleaner,
            roleMutationRepository: moderationLifecycleRepository
        )
        self.roomClosureAcknowledgementUseCase = ChatRoomClosureAcknowledgementUseCase(
            repository: moderationLifecycleRepository,
            localCleaner: roomLocalExitCleaner
        )
        self.joinedRoomsUseCase = JoinedRoomsUseCase(
            roomRepository: self.roomRepository,
            userProfileRepository: self.userProfileRepository,
            exitUseCase: self.chatRoomExitUseCase
        )
        self.chatVisibleUnreadUseCase = ChatVisibleUnreadUseCase(
            messageRepository: repositories.messageRepository
        )
        self.roomSearchUseCase = RoomSearchUseCase(roomRepository: self.roomRepository)
        self.chatMessageSendingRepository = SocketChatMessageSendingRepository(
            socketManager: realtimeSocketService
        )
        let chatOutgoingOutboxUseCase = ChatOutgoingOutboxUseCase(
            outboxPersistence: persistence.outboxStore,
            messagePersistence: persistence.messageStore,
            imageStorageRepository: repositories.imageStorageRepository,
            videoStorageRepository: repositories.videoStorageRepository,
            mediaSendingRepository: SocketChatMediaMessageSendingRepository(socketManager: realtimeSocketService),
            mediaSelections: selections
        )
        self.chatOutgoingOutboxUseCase = chatOutgoingOutboxUseCase
        managers.messageManager.configureConfirmedMessageSaving(
            queue: ChatMessageSaveQueue(session: messageCacheSession), reconciler: chatOutgoingOutboxUseCase)
        self.chatRoomMessageUseCase = ChatRoomMessageUseCase(
            messageManager: managers.messageManager,
            sendingRepository: chatMessageSendingRepository,
            serverConfirmedMessageReconciler: nil,
            currentUserProvider: {
                ChatMessageSenderSnapshot(
                    senderUID: currentUserProvider.canonicalUserID,
                    senderNickname: currentUserProvider.nickname ?? "",
                    senderAvatarPath: currentUserProvider.avatarPath
                )
            }
        )
        self.chatRoomRealtimeUseCase = ChatRoomRealtimeUseCase(
            repository: SocketChatRoomRealtimeRepository(socketManager: realtimeSocketService)
        )
        self.chatRoomRuntimeUseCase = ChatRoomRuntimeUseCase(
            repository: SocketChatRoomRuntimeRepository(socketObserver: realtimeSocketService),
            visibilityRuntimeManager: DefaultChatRoomVisibilityRuntimeManager(),
            transientLocalDataCleaner: DefaultChatRoomTransientLocalDataCleaner(
                localDataStore: persistence.roomLocalDataStore
            )
        )
        self.chatInitialLoadUseCase = DefaultChatInitialLoadUseCase(
            messageManager: managers.messageManager,
            userProfileRepository: self.userProfileRepository,
            chatRoomRepository: self.roomRepository,
            networkStatusProvider: managers.networkStatusProvider,
            deletionSyncUseCase: deletionSyncUseCase,
            serverConfirmedMessageReconciler: nil,
            currentUserUIDProvider: { currentUserProvider.canonicalUserID },
            roomReadStateStore: resolvedRoomReadStateStore
        )
        self.chatRoomSearchSessionUseCase = ChatRoomSearchSessionUseCase(manager: managers.searchSessionManager)
        self.searchAppLifecycle = ChatSearchAppLifecycleBinding(manager: managers.searchSessionManager)
        self.chatRoomLifecycleUseCase = ChatRoomLifecycleUseCase(
            chatRoomRepository: self.roomRepository,
            userProfileRepository: self.userProfileRepository,
            joinedRoomsStore: joinedRoomsStore,
            joinedRoomsRuntime: joinedRoomsRuntime,
            announcementRepository: announcementRepository,
            realtimeService: realtimeSocketService,
            cacheSession: messageCacheSession
        )
        self.chatMediaMessageSendingRepository = SocketChatMediaMessageSendingRepository(
            socketManager: realtimeSocketService
        )
        self.chatMediaUploadUseCase = ChatMediaUploadUseCase(
            imageStorageRepository: repositories.imageStorageRepository,
            videoStorageRepository: repositories.videoStorageRepository,
            messageRepository: repositories.messageRepository,
            sendingRepository: chatMediaMessageSendingRepository,
            attachmentImageLoader: attachmentImageLoader,
            currentUserProvider: {
                ChatMessageSenderSnapshot(
                    senderUID: currentUserProvider.canonicalUserID,
                    senderNickname: currentUserProvider.nickname ?? "",
                    senderAvatarPath: currentUserProvider.avatarPath
                )
            },
            uploadTurnQueue: ChatMediaUploadTurnQueue(),
            filesPerBatch: mediaLimits.filesPerBatch
        )
        self.chatVideoThumbnailGenerator = DefaultChatVideoThumbnailGenerator()
        self.photoLibrarySaver = DefaultPhotoLibrarySaver()
        self.mediaProcessor = DefaultMediaProcessingService()
        let lookbookChatShareSendingRepository = SocketLookbookChatShareSendingRepository(
            socketManager: realtimeSocketService
        )
        self.loadShareableJoinedRoomsUseCase = LoadShareableJoinedRoomsUseCase(
            joinedRoomsUseCase: self.joinedRoomsUseCase
        )
        self.shareLookbookContentToChatUseCase = ShareLookbookContentToChatUseCase(
            repository: lookbookChatShareSendingRepository
        )
        Task { await deletionSyncUseCase.resumePendingCleanup() }
    }

    func makeRoomListsViewModel() -> RoomListsViewModel {
        RoomListsViewModel(
            useCase: roomListUseCase,
            roomReadStateStore: roomReadStateStore
        )
    }

    func makeJoinedRoomsViewModel() -> JoinedRoomsViewModel {
        JoinedRoomsViewModel(
            useCase: joinedRoomsUseCase,
            roomReadStateStore: roomReadStateStore,
            joinedRoomsStore: joinedRoomsStore,
            moderationLifecycleRepository: moderationLifecycleRepository,
            closureAcknowledgementUseCase: roomClosureAcknowledgementUseCase,
            userBlockVisibilityStore: userBlockVisibilityStore,
            visibleUnreadUseCase: chatVisibleUnreadUseCase
        )
    }

    func makeRoomSearchViewModel() -> RoomSearchViewModel {
        RoomSearchViewModel(useCase: roomSearchUseCase, recentSearchSession: recentSearchSession)
    }

    func makeChatRoomViewModel(room: ChatRoom) -> ChatRoomViewModel {
        messageCacheSession.activate(roomID: room.id)
        let currentUserID = currentUserProvider.canonicalUserID
        let cachedRole: ChatRoomMemberRole? = room.ownerUID == currentUserID
            ? .owner
            : (joinedRoomsStore.contains(room.id) ? .member : nil)
        let roleSession = ChatRoomRoleSession(
            roomID: room.id,
            userID: currentUserID,
            cachedRole: cachedRole,
            observeUseCase: observeRoomRoleUseCase
        )
        let context = ChatSearchContextUseCase(repository: firebaseRepositories.messageRepository,
            persistence: persistence.messageStore, messages: chatRoomMessageUseCase)
        let search = ChatSearchPresentationController(roomID: room.id, session: chatRoomSearchSessionUseCase) { target, source in
            try await context.load(room: room, target: target, source: source)
        }
        return ChatRoomViewModel(
            room: room,
            initialLoadUseCase: chatInitialLoadUseCase,
            messageUseCase: chatRoomMessageUseCase,
            search: search,
            lifecycleUseCase: chatRoomLifecycleUseCase,
            realtimeUseCase: chatRoomRealtimeUseCase,
            runtimeUseCase: chatRoomRuntimeUseCase,
            currentUserProvider: currentUserProvider,
            joinedRoomsStore: joinedRoomsStore,
            roomReadStateStore: roomReadStateStore,
            userBlockVisibilityStore: userBlockVisibilityStore,
            blockUserUseCase: blockUserUseCase,
            memberModerationUseCase: makeChatRoomMemberModerationUseCase(),
            deletionSyncUseCase: chatDeletionSyncUseCase,
            roomRoleSession: roleSession,
            roomRoleUseCase: observeRoomRoleUseCase,
            networkStatusProvider: managers.networkStatusProvider,
            mediaRepository: firebaseRepositories.messageRepository,
            mediaCleaner: mediaCleaner
        )
    }

    func makeLoadShareableJoinedRoomsUseCase() -> LoadShareableJoinedRoomsUseCaseProtocol {
        loadShareableJoinedRoomsUseCase
    }

    func makeShareLookbookContentToChatUseCase() -> ShareLookbookContentToChatUseCaseProtocol {
        shareLookbookContentToChatUseCase
    }

    func makeChatRoomExitUseCase() -> ChatRoomExitUseCaseProtocol {
        chatRoomExitUseCase
    }

    func makeChatRoomMemberModerationUseCase() -> ChatRoomMemberModerationUseCaseProtocol {
        ChatRoomMemberModerationUseCase(repository: moderationLifecycleRepository)
    }

    func makeManageChatRoomRoleUseCase() -> ManageChatRoomRoleUseCaseProtocol {
        ManageChatRoomRoleUseCase(repository: roleMutationRepository)
    }

    func makeChatRoomBannedUsersViewModel(roomID: String) -> ChatRoomBannedUsersViewModel {
        ChatRoomBannedUsersViewModel(
            roomID: roomID,
            useCase: makeChatRoomMemberModerationUseCase()
        )
    }

    func makeBlockUserUseCase() -> any BlockUserUseCaseProtocol {
        blockUserUseCase
    }

    func makeMessageReportViewModel(
        roomID: String,
        messageID: String,
        isMediaContext: Bool
    ) -> ChatMessageReportViewModel {
        ChatMessageReportViewModel(
            roomID: roomID,
            messageID: messageID,
            isMediaContext: isMediaContext,
            useCase: submitModerationReportUseCase
        )
    }

    func makeChatMediaUploadUseCase() -> ChatMediaUploadUseCaseProtocol {
        chatMediaUploadUseCase
    }

    func makeChatOutgoingOutboxUseCase() -> ChatOutgoingOutboxUseCaseProtocol {
        chatOutgoingOutboxUseCase
    }

    func makeLocalParticipantsRepository() -> ChatRoomParticipantsRepositoryProtocol {
        persistence.profileStore
    }

    func makeLocalMediaRepository() -> ChatRoomMediaIndexRepositoryProtocol {
        persistence.mediaStore
    }

    func makeChatMediaViewportController() -> ChatMediaViewportController {
        let loader = attachmentImageLoader
        return ChatMediaViewportController(cached: { loader.cachedMemoryImageImmediately(for: $0) }, load: { path, priority in
            try await loader.loadImage(for: path, maxBytes: ChatPhotoSizePolicy.maximumFileBytes, priority: priority)
        }, cachedResource: { loader.cachedMemoryImageImmediately(for: $0) },
        loadResource: { resource, priority in
            try await loader.loadImage(for: resource, maxBytes: ChatPhotoSizePolicy.maximumFileBytes, priority: priority)
        }, canPrepareDisk: { loader.canPrepareDiskImage }, prepareDisk: { await loader.prepareDiskImage(for: $0) },
        prepareResource: { await loader.prepareDiskImage(for: $0) })
    }

    func makeAttachmentImageLoader() -> ChatAttachmentImageLoading {
        attachmentImageLoader
    }

    func makeChatVideoThumbnailGenerator() -> ChatVideoThumbnailGenerating {
        chatVideoThumbnailGenerator
    }

    func makeStorageURLResolver() -> ChatStorageURLResolving {
        storageDownloadURLCache
    }

    func makeChatVideoPlaybackResolver() -> ChatVideoPlaybackResolving {
        chatVideoPlaybackResolver
    }

    func makeChatOriginalFiles() -> any ChatOriginalFileLoading { originalFiles }

    func makePhotoLibrarySaver() -> PhotoLibrarySaving {
        photoLibrarySaver
    }

    func makeMediaProcessor() -> MediaProcessingServiceProtocol {
        mediaProcessor
    }

    func makeAvatarImageManager(roomID: String? = nil) -> AvatarImageManaging {
        avatarImageManager.scoped { [joinedRoomsStore] in
            guard let roomID, joinedRoomsStore.contains(roomID) else { return .memoryOnly }
            return .memoryAndDisk
        }
    }

    func makeProfileSyncManager() -> ChatProfileSyncManaging {
        managers.profileSyncManager
    }

    func makeRoomImageManager() -> RoomImageManaging {
        managers.roomImageManager
    }

    func makeNetworkStatusProvider() -> NetworkStatusProviding {
        managers.networkStatusProvider
    }
}
