//
//  ChatViewController.swift
//  OutPick
//
//  Created by 김가윤 on 10/14/24.
//

import Foundation
import UIKit
import Combine
import PhotosUI
import Firebase
import FirebaseStorage
import CryptoKit
import FirebaseFirestore

class ChatViewController: UIViewController, UINavigationControllerDelegate, ChatModalAnimatable {
    typealias Item = ChatMessageListItem
    typealias MessageUpdateType = ChatMessageWindowUpdateType

    // Paging buffer size for scroll triggers
    private var pagingBuffer = 200
    
    private var joinRoomBtn: UIButton = UIButton(type: .system)
    
    var chatMessageCollectionView = ChatMessageCollectionView()
    var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var cancellables = Set<AnyCancellable>()
    private var initialLoadTask: Task<Void, Never>?
    private var realtimeSubscription: ChatRoomRealtimeSubscription?
    private var pageRetryButtons: [ChatMessagePageDirection: UIButton] = [:]
    private var routeLifecycleState = ChatRoomRouteLifecycleState()
    var onRouteRemoved: ((ChatViewController) -> Void)?
    private var chatCustomMemucancellables = Set<AnyCancellable>()
    
    var messageWindowStore = ChatMessageWindowStore()
    
    private var isUserInCurrentRoom = false
    
    private var replyMessage: ReplyPreview?
    private var replyThumbnailTask: Task<Void, Never>?
    private lazy var centeredStatusLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = OutPickTheme.ColorToken.textSecondary
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()
    let chatRoomViewModel: ChatRoomViewModel

    var roomRoleSession: ChatRoomRoleSession? {
        chatRoomViewModel.roomRoleSession
    }
    
    
    enum Section: Hashable {
        case main
    }
    
    var room: ChatRoom?
    var roomID: String?
    var isRoomSaving: Bool = false
    
    var convertImagesTask: Task<Void, Error>? = nil
    var convertVideosTask: Task<Void, Error>? = nil
    private var searchBindings = Set<AnyCancellable>()
    private var renderedSearchHighlight: String?
    private var latestJumpTask: Task<Void, Never>?
    private var latestJumpErrorTask: Task<Void, Never>?
    private var latestJumpPreviewImageTask: Task<Void, Never>?
    private var latestPreviewAutoDismissTask: Task<Void, Never>?
    private var mediaExpiryTimer: Timer?
    private var lastPrunedMediaExpiryMillis: Int64 = 0

    private let latestMessageJumpView = ChatLatestMessageJumpView()
    private lazy var latestJumpErrorLabel: UILabel = {
        let label = UILabel()
        label.text = "최신 메시지를 불러오지 못했어요. 다시 시도해 주세요."
        label.textColor = OutPickTheme.ColorToken.textPrimary
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.backgroundColor = OutPickTheme.ColorToken.surfaceElevated
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        label.isHidden = true
        label.alpha = 0
        label.accessibilityIdentifier = "chat.latestMessageJumpError"
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    typealias PendingImageUploadState = ChatPendingMediaUploadState
    let pendingMediaUploadStore = ChatPendingMediaUploadStore()
    var otherMediaOwner: ((String) -> ChatViewController?)?
    var onMediaStateChanged: ((String, Bool) -> Void)?
    var onMediaPublished: ((ChatMessage) async -> Void)?
    var mediaFeedbackPresenter: (() -> UIViewController?)?
    let mediaUploadUseCase: ChatMediaUploadUseCaseProtocol
    let outgoingOutboxUseCase: ChatOutgoingOutboxUseCaseProtocol
    let mediaSelectionUseCase: ChatMediaSelectionUseCase
    var mediaSelectionTasks: [String: Task<Void, Never>] = [:]
    var mediaStagingIDs: Set<String> = []
    var mediaSessionStopped = false
    var mediaSessionInvalidated = false
    var mediaSessionGeneration = UUID()
    var mediaReconnect = ChatMediaReconnectState()
    var mediaReconnectTask: Task<Void, Never>?
    var mediaRestoreTask: Task<Void, Never>?
    var interruptedMediaTasks: [Task<Void, Never>] = []
    var mediaConfirmationsInFlight: Set<String> = []
    private var mediaRetryTasks: [String: Task<Void, Never>] = [:]
    private var mediaRestartTasks: [String: Task<Void, Never>] = [:]
    var mediaDeletingSelectionIDs: Set<String> = []
    
    // MARK: - Managers (의존성 주입)
    private let attachmentImageLoader: ChatAttachmentImageLoading
    let mediaViewport: ChatMediaViewportController
    var mediaViewportActive = false
    var mediaDiskPreparationActive = false
    var mediaInitialSnapshotPending = false
    var mediaInitialReadBoundary: Int64?
    var mediaLocalPreparationWindow: ChatInitialWindow?
    var mediaViewportMovingDown = true
    var mediaViewportLastY: CGFloat?
    var mediaViewportVelocityY: CGFloat = 0
    var mediaViewportSampleTime: TimeInterval?
    var mediaViewportTargetY: CGFloat?
    var mediaViewportUpdateScheduled = false
    let mediaProcessor: MediaProcessingServiceProtocol
    private lazy var avatarViewport = AvatarCollectionViewport(manager: avatarImageManager)
    private var visibleAvatarMessageIDs = Set<String>()
    private let avatarImageManager: AvatarImageManaging
    private let profileSyncManager: ChatProfileSyncManaging
    weak var router: ChatRoomRouting?

    init(
        mediaSelectionUseCase: ChatMediaSelectionUseCase,
        mediaUploadUseCase: ChatMediaUploadUseCaseProtocol,
        outgoingOutboxUseCase: ChatOutgoingOutboxUseCaseProtocol,
        attachmentImageLoader: ChatAttachmentImageLoading,
        mediaViewport: ChatMediaViewportController,
        mediaProcessor: MediaProcessingServiceProtocol,
        avatarImageManager: AvatarImageManaging,
        profileSyncManager: ChatProfileSyncManaging,
        viewModel: ChatRoomViewModel
    ) {
        self.mediaSelectionUseCase = mediaSelectionUseCase
        self.mediaUploadUseCase = mediaUploadUseCase
        self.outgoingOutboxUseCase = outgoingOutboxUseCase
        self.attachmentImageLoader = attachmentImageLoader
        self.mediaViewport = mediaViewport
        self.mediaProcessor = mediaProcessor
        self.avatarImageManager = avatarImageManager
        self.profileSyncManager = profileSyncManager
        self.chatRoomViewModel = viewModel
        self.room = viewModel.room
        super.init(nibName: nil, bundle: nil)
        chatMessageCollectionView.accessibilityIdentifier = "chat.messages." + viewModel.roomID
    }

    required init?(coder: NSCoder) {
        fatalError("Storyboard initialization is no longer supported for ChatViewController.")
    }

    static var currentRoomID: String? = nil
    
    // 중복 호출 방지를 위한 최근 트리거 인덱스
    private var minTriggerDistance: Int {
        chatRoomViewModel.minTriggerDistance
    }
    private static var lastTriggeredOlderIndex: Int?
    private static var lastTriggeredNewerIndex: Int?
    
    private var needsTransientBindingsRestore = false
    
    private var roomClosedSubscription: ChatRoomRuntimeSubscription?
    private var roomMembershipRemovedSubscription: ChatRoomRuntimeSubscription?
    private var roomRoleSubscription: AnyCancellable?
    private(set) var isMembershipRemovedByModeration = false
    private enum RoomAccessPresentation: Equatable {
        case checking
        case joinable
        case banned
        case closed
        case unavailable
    }
    private var roomAccessPresentation: RoomAccessPresentation = .checking
    private var roomAccessTask: Task<Void, Never>?
    private var roomAccessGeneration = 0
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var didRestoreMediaOutbox = false
    private var retryRestoreWhenFinished = false
    
    deinit {
        mediaReconnectTask?.cancel()
        let realtimeSubscription = realtimeSubscription
        Task { @MainActor in
            realtimeSubscription?.stop()
        }
        convertImagesTask?.cancel()
        replyThumbnailTask?.cancel()
        convertVideosTask?.cancel()
        roomAccessTask?.cancel()
        latestJumpTask?.cancel()
        latestJumpErrorTask?.cancel()
        latestJumpPreviewImageTask?.cancel()
        latestPreviewAutoDismissTask?.cancel()
        mediaExpiryTimer?.invalidate()
        mediaExpiryTimer = nil
        let chatRoomViewModel = chatRoomViewModel
        Task { @MainActor in
            chatRoomViewModel.cancelSearchWork()
        }
        let pendingMediaUploadStore = pendingMediaUploadStore
        Task { @MainActor in
            pendingMediaUploadStore.cancelAllTasks()
            pendingMediaUploadStore.removeAll()
        }
        appLifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        appLifecycleObservers.removeAll()

        stopRoomClosedObservation()
        stopRoomMembershipRemovedObservation()
    }
    
    private lazy var containerView: UIView = {
        let view = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        
        return view
    }()
    
    private lazy var attachmentView: AttachmentView = {
        let view = AttachmentView()
        view.translatesAutoresizingMaskIntoConstraints = false
        
        view.onButtonTapped = { [weak self] identifier in
            guard let self = self else { return }
            self.handleAttachmentButtonTap(identifier: identifier)
        }
        
        return view
    }()
    
    private lazy var chatUIView: ChatUIView = {
        let view = ChatUIView()
        view.isHidden = true
        
        view.onButtonTapped = { [weak self] identifier in
            guard let self = self else { return }
            self.handleAttachmentButtonTap(identifier: identifier)
        }
        
        return view
    }()
    
    private lazy var customNavigationBar: CustomNavigationBarView = {
        let navBar = CustomNavigationBarView()
        navBar.translatesAutoresizingMaskIntoConstraints = false
        
        return navBar
    }()
    
    private lazy var searchUI: ChatSearchUIView = {
        let view = ChatSearchUIView()
        view.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.onPreviousTapped = { [weak self] in
            self?.chatRoomViewModel.search.move(.older)
        }
        view.onNextTapped = { [weak self] in
            self?.chatRoomViewModel.search.move(.newer)
        }
        view.onActionTapped = { [weak self] in self?.chatRoomViewModel.search.retry() }
        
        return view
    }()
    
    private lazy var notiView: ChatNotiView = {
        let view = ChatNotiView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.clipsToBounds = true
        view.isHidden = true
        
        return view
    }()
    
    private lazy var replyView: ChatReplyView = {
        let view = ChatReplyView()
        view.onCancel = { [weak self] in
            self?.replyThumbnailTask?.cancel()
            self?.replyMessage = nil
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.clipsToBounds = true
        view.isHidden = true
        
        return view
    }()
    
    private var settingPanelVC: ChatRoomSettingViewController?
    private lazy var dimView: UIView = {
        //        let v = UIControl(frame: .zero)
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.backgroundColor = OutPickTheme.ColorToken.overlayScrim
        v.alpha = 0
        
        return v
    }()
    
    // 공지 배너 (고정/접기/만료 안내 지원)
    private lazy var announcementBanner: AnnouncementBannerView = {
        let v = AnnouncementBannerView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.isHidden = true
        v.onHeightChange = { [weak self] in
            guard let self = self else { return }
            self.adjustForBannerHeight()
        }
        
        // Long-press on the announcement banner (to show options or toggle expand)
        let bannerLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleAnnouncementBannerLongPress(_:)))
        bannerLongPress.minimumPressDuration = 0.35
        bannerLongPress.cancelsTouchesInView = true
        v.addGestureRecognizer(bannerLongPress)
        return v
    }()
    private var baseTopInsetForBanner: CGFloat?
    
    // Delete confirm overlay
    private var confirmDimView: UIControl?
    private var confirmView: ConfirmView?
    
    private let imagesSubject = CurrentValueSubject<[UIImage], Never>([])
    private var imagesPublishser: AnyPublisher<[UIImage], Never> {
        return imagesSubject.eraseToAnyPublisher()
    }
    
    // Layout 제약 조건 저장
    private var chatConstraints: [NSLayoutConstraint] = []
    private var chatUIViewBottomConstraint: NSLayoutConstraint?
    private var chatMessageCollectionViewBottomConstraint: NSLayoutConstraint?
    private var joinConsraints: [NSLayoutConstraint] = []
    private var joinButtonConstraints: [NSLayoutConstraint] = []
    
    private lazy var backgroundTapGesture: UITapGestureRecognizer = {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTapGesture))
        gesture.delegate = self
        gesture.cancelsTouchesInView = false
        return gesture
    }()
    
    private var searchUIBottomConstraint: NSLayoutConstraint?
    private var searchMessageBottomConstraint: NSLayoutConstraint?
    
    private var scrollTargetIndex: IndexPath?
    
    private var lastContainerViewOriginY: Double = 0

    @MainActor
    var isParticipantPreviewMode: Bool {
        guard let room else { return false }
        return chatRoomViewModel.isCurrentUserParticipant(in: room) == false
    }
    
    // MARK: - Profile sync
    
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? ChatMessageCell)?.setAvatarVisible(false)
    }

    private func updateAvatarViewport() {
        guard avatarViewport.isActive else { return }
        let visibleMessages = chatMessageCollectionView.indexPathsForVisibleItems.compactMap { index -> ChatMessage? in
            guard let item = dataSource?.itemIdentifier(for: index), case .message(let raw) = item,
                  let frame = chatMessageCollectionView.layoutAttributesForItem(at: index)?.frame,
                  frame.intersects(chatMessageCollectionView.bounds) else { return nil }
            return messageWindowStore.message(for: raw.ID) ?? raw
        }
        let newMessages = visibleMessages.filter { !visibleAvatarMessageIDs.contains($0.ID) }
        visibleAvatarMessageIDs = Set(visibleMessages.map(\.ID))
        for message in newMessages where message.senderUID != LoginManager.shared.canonicalUserID && message.messageType != .roomRoleEvent {
            guard let path = message.senderAvatarPath else { continue }
            chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach {
                $0.retryAvatar(path: path, eventID: message.ID)
            }
        }
        avatarViewport.update(chatMessageCollectionView) { index, frame in
            guard let item = self.dataSource?.itemIdentifier(for: index), case .message(let raw) = item else { return [] }
            let message = self.messageWindowStore.message(for: raw.ID) ?? raw
            guard message.senderUID != LoginManager.shared.canonicalUserID,
                  message.messageType != .roomRoleEvent, let path = message.senderAvatarPath else { return [] }
            return [AvatarViewportRow(id: message.ID, path: path, frame: frame, policy: self.avatarImageManager.avatarCachePolicy)]
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.definesPresentationContext = true
        view.backgroundColor = OutPickTheme.ColorToken.backgroundBase
        
        configureDataSource()
        
        if isRoomSaving {
            LoadingIndicator.shared.start(on: self)
            chatUIView.isHidden = false
            joinRoomBtn.isHidden = true
        } else {
            LoadingIndicator.shared.stop()
        }
        
        view.addGestureRecognizer(backgroundTapGesture)
        
        setupCustomNavigationBar()
        setupJoinRoomButtonIfNeeded()
        decideJoinUI()
        setupAttachmentView()
        
        setupInitialMessages()
        setupPageRetryButtons()
        chatRoomViewModel.pageRetryVisibilityPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.renderPageRetryButtons() }
            .store(in: &cancellables)
        
        bindKeyboardPublisher()
        bindSearchEvents()
        bindRoomClosedEvent()
        bindRoomMembershipRemovedEvent()
        bindCurrentRoomRoleSession()
        bindAppLifecycleForLastRead()
        refreshRoomAccessIfNeeded()
        
        chatMessageCollectionView.delegate = self
        
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        ImageCacheMetrics.shared.mark("chatEntry.willAppear")
        mediaViewportActive = true
        scheduleMediaExpiryTimer()
        bindMediaViewport()
        mediaViewport.resume()
        scheduleMediaViewportUpdate()
        mediaDiskPreparationActive = true
        if let window = mediaLocalPreparationWindow {
            prepareInitialDiskImages(readBoundarySeq: window.readBoundarySeq, messages: window.messages)
        } else {
            prepareInitialDiskImages(readBoundarySeq: mediaInitialReadBoundary)
        }
        if !DeviceSessionClient.isEnabled && mediaSessionStopped && !mediaSessionInvalidated {
            mediaSessionStopped = false
            if let room { Task { [weak self] in await self?.restoreMediaSession(room: room) } }
        }
        guard isParticipantPreviewMode == false else {
            refreshRoomAccessIfNeeded()
            return
        }
        chatRoomViewModel.handleRoomWillAppear()
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        mediaExpiryTimer?.invalidate()
        mediaExpiryTimer = nil
        mediaDiskPreparationActive = false
        mediaLocalPreparationWindow = nil
        mediaViewport.stopDiskPreparation()
        if isParticipantPreviewMode == false {
            chatRoomViewModel.handleRoomWillDisappear()
        }
        flushLastReadSeq(trigger: "viewWillDisappear")
        routeLifecycleState.willDisappear(
            isMovingFromParent: isMovingFromParent,
            isBeingDismissed: isBeingDismissed
        )
        // interactive pop 취소도 viewWillDisappear를 거치므로, 실제 복귀 시에는 항상 복원한다.
        needsTransientBindingsRestore = true
        
        isUserInCurrentRoom = false
        
        if let room = self.room {
            if ChatViewController.currentRoomID == room.id {
                ChatViewController.currentRoomID = nil    // ✅ 나갈 때 초기화
            }
        }
        
        initialLoadTask?.cancel()
        initialLoadTask = nil
        chatRoomViewModel.cancelSearchWork()
        if isMovingFromParent || isBeingDismissed { _ = chatRoomViewModel.clearSearch() }
        searchBindings.removeAll()
        latestJumpTask?.cancel()
        latestJumpTask = nil
        latestJumpErrorTask?.cancel()
        latestJumpErrorTask = nil
        chatRoomViewModel.cancelLatestJump()
        clearRealtimePreviewCard()
        cancellables.removeAll()
        
        convertImagesTask?.cancel()
        convertVideosTask?.cancel()
        // 방 내부 사진 보기·정보 화면에 가려져도 전송은 유지한다.
        // 실제 경로 이탈은 viewDidDisappear의 route 판정에서 중단한다.
        profileSyncManager.reset()
        removeReadMarkerIfNeeded()
        
        // 참여하지 않은 방이면 로컬 메시지 삭제 처리 (메인 바깥에서 비동기 실행)
        if let room = self.room,
           !isMembershipRemovedByModeration,
           !chatRoomViewModel.isCurrentUserParticipant(in: room) {
            let roomID = room.id
            Task(priority: .utility) { [chatRoomViewModel] in
                await chatRoomViewModel.cleanTransientLocalRoomData(roomID: roomID)
            }
        }
        
        self.navigationController?.setNavigationBarHidden(true, animated: false)
        
        // push로 다른 화면을 덮은 게 아니라,
        // 네비게이션에서 빠져나가거나 dismiss 된 경우에만 true
    }
    
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        mediaViewportActive = false
        mediaViewport.suspend()
        resetMediaScrollPrediction()
        avatarViewport.clear()
        visibleAvatarMessageIDs.removeAll()
        chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach { $0.setAvatarVisible(false) }
        let isStillInNavigationStack = navigationController?.viewControllers.contains(where: { $0 === self }) ?? false

        if routeLifecycleState.shouldFinishAfterDisappearance(isStillInNavigationStack: isStillInNavigationStack) {
            roomRoleSubscription?.cancel()
            stopRoomMembershipRemovedObservation()
            mediaViewport.endSession()
            chatRoomViewModel.invalidateMessagePages()
            onRouteRemoved?(self)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateAvatarViewport()
        scheduleMediaViewportUpdate()
        self.notiView.layer.cornerRadius = 15
    }
    
    //MARK: 메시지 관련
    @MainActor
    private func setupInitialMessages() {
        initialLoadTask?.cancel()
        initialLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let room = self.room else { return }
            let isParticipant = self.chatRoomViewModel.isCurrentUserParticipant(in: room)
            LoadingIndicator.shared.start(on: self)

            var didStopLoading = false
            func stopLoadingIfNeeded() {
                guard !didStopLoading else { return }
                didStopLoading = true
                LoadingIndicator.shared.stop()
            }

            for await event in self.chatRoomViewModel.startInitialLoadEvents(isParticipant: isParticipant) {
                self.renderPageRetryButtons()
                if Task.isCancelled { break }

                switch event {
                case .prepareLocalMedia(let window):
                    self.mediaLocalPreparationWindow = window
                    ImageCacheMetrics.shared.mark("chatEntry.localMedia", outcome: "messages_\(window.messages.count)")
                    self.prepareInitialDiskImages(readBoundarySeq: window.readBoundarySeq, messages: window.messages)
                case .phaseChanged(let phase):
                    switch phase {
                    case .localVisible, .offlineNoLocal, .ready:
                        stopLoadingIfNeeded()
                    case .failed(let message):
                        self.mediaLocalPreparationWindow = nil
                        self.mediaViewport.stopDiskPreparation()
                        stopLoadingIfNeeded()
                        print("❌ 메시지 초기화 실패:", message)
                    case .idle, .checkingNetwork, .loadingLocal, .serverSyncing:
                        break
                    }

                case .render(let command):
                    switch command {
                    case .replaceWindow(let window):
                        self.setCenteredStatusMessage(nil)
                        await self.setMessageWindow(window)
                        stopLoadingIfNeeded()

                    case .reloadDeleted(let messages):
                        self.addMessages(messages, updateType: .reload)

                    case .showCenteredMessage(let message):
                        self.setCenteredStatusMessage(message)
                        stopLoadingIfNeeded()

                    case .hideCenteredMessage:
                        self.setCenteredStatusMessage(nil)
                    }

                case .participantSessionReady(_, let bindRealtime):
                    self.isUserInCurrentRoom = true
                    self.updateAvatarViewport()
                    self.renderLatestMessageJump()
                    if bindRealtime {
                        self.bindMessagePublishers()
                    }

                case .completed:
                    stopLoadingIfNeeded()
                    self.scheduleMediaViewportUpdate()
                }
            }

            stopLoadingIfNeeded()
        }
    }

    @MainActor
    private func setCenteredStatusMessage(_ message: String?) {
        let isVisible = !(message?.isEmpty ?? true)
        centeredStatusLabel.text = message
        centeredStatusLabel.isHidden = !isVisible
        chatMessageCollectionView.backgroundView?.isHidden = !isVisible
    }

    @MainActor
    private func setMessageWindow(_ window: ChatInitialWindow) async {
        mediaLocalPreparationWindow = nil
        ImageCacheMetrics.shared.mark("chatEntry.renderWindow", outcome: "messages_\(window.messages.count)")
        mediaInitialReadBoundary = window.readBoundarySeq
        let items = messageWindowStore.reset(
            messages: chatRoomViewModel.admitVisibleMessages(from: window.messages),
            readBoundarySeq: window.readBoundarySeq
        )

        prepareInitialDiskImages(readBoundarySeq: window.readBoundarySeq)
        mediaInitialSnapshotPending = true
        defer {
            mediaInitialSnapshotPending = false
            scheduleMediaViewportUpdate()
        }
        await applyInitialWindowSnapshotAndWait(items, readBoundarySeq: window.readBoundarySeq)
        guard !Task.isCancelled else { return }

        scheduleProfileCacheRefresh(for: messageWindowStore.visibleMessages)

        var didApplyInitialPosition = false
        var previousContentHeight: CGFloat?
        var stableLayoutPassCount = 0
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 16_666_667)
            await waitForNextMainRunLoop()
            guard !Task.isCancelled else { return }

            if window.readBoundarySeq != nil {
                didApplyInitialPosition = scrollToReadMarkerIfNeeded()
            } else {
                didApplyInitialPosition = displayLatestMessageIfNeeded()
            }

            chatMessageCollectionView.layoutIfNeeded()
            let contentHeight = chatMessageCollectionView.contentSize.height
            if let previousContentHeight,
               abs(previousContentHeight - contentHeight) < 0.5,
               didApplyInitialPosition {
                stableLayoutPassCount += 1
                if stableLayoutPassCount >= 2 { break }
            } else {
                stableLayoutPassCount = 0
            }
            previousContentHeight = contentHeight
        }
        renderLatestMessageJump()
        DispatchQueue.main.async { [weak self] in
            self?.reportVisibleReadFrontier()
        }
    }

    @MainActor
    private func waitForNextMainRunLoop() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @MainActor
    @discardableResult
    private func displayLatestMessageIfNeeded() -> Bool {
        let items = dataSource.snapshot().itemIdentifiers(inSection: .main)
        guard let index = items.lastIndex(where: { $0.message != nil }) else {
            return false
        }
        return chatMessageCollectionView.displayMessage(
            at: IndexPath(item: index, section: 0)
        )
    }

    @MainActor
    @discardableResult
    private func scrollToReadMarkerIfNeeded() -> Bool {
        chatMessageCollectionView.layoutIfNeeded()
        let items = dataSource.snapshot().itemIdentifiers(inSection: .main)
        guard let index = items.firstIndex(where: {
            if case .readMarker = $0 { return true }
            return false
        }) else { return false }

        let indexPath = IndexPath(item: index, section: 0)
        chatMessageCollectionView.scrollToItem(
            at: indexPath,
            at: .centeredVertically,
            animated: false
        )
        chatMessageCollectionView.layoutIfNeeded()
        return chatMessageCollectionView.indexPathsForVisibleItems.contains(indexPath)
    }

    @MainActor
    private func renderLatestMessageJump() {
        let state = chatRoomViewModel.latestJumpPresentation
        let canPresent = isUserInCurrentRoom
            && !isParticipantPreviewMode
            && searchUI.isHidden
        let presentation = ChatLatestJumpPresentation(
            isVisible: state.isVisible && canPresent,
            isLoading: state.isLoading,
            preview: state.preview,
            unreadAccessibilityText: state.unreadAccessibilityText
        )
        latestMessageJumpView.configure(presentation)
        loadCachedLatestPreviewImage(for: presentation)
    }

    @MainActor
    private func scheduleRealtimePreviewAutoDismiss(targetSeq: Int64) {
        guard chatRoomViewModel.realtimePreviewTargetSeq == targetSeq else { return }
        latestPreviewAutoDismissTask?.cancel()
        latestPreviewAutoDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard let self,
                  self.chatRoomViewModel.dismissRealtimePreview(targetSeq: targetSeq) else {
                return
            }
            self.latestPreviewAutoDismissTask = nil
            self.renderLatestMessageJump()
        }
    }

    @MainActor
    @discardableResult
    private func dismissRealtimePreviewIfVisible(targetSeq: Int64) -> Bool {
        chatMessageCollectionView.layoutIfNeeded()
        let isVisible = chatMessageCollectionView.indexPathsForVisibleItems.contains { indexPath in
            dataSource.itemIdentifier(for: indexPath)?.message?.seq == targetSeq
        }
        guard isVisible,
              chatRoomViewModel.dismissRealtimePreview(targetSeq: targetSeq) else {
            return false
        }
        latestPreviewAutoDismissTask?.cancel()
        latestPreviewAutoDismissTask = nil
        renderLatestMessageJump()
        return true
    }

    @MainActor
    private func clearRealtimePreviewCard() {
        latestPreviewAutoDismissTask?.cancel()
        latestPreviewAutoDismissTask = nil
        chatRoomViewModel.clearRealtimePreview()
    }

    @MainActor
    private func loadCachedLatestPreviewImage(for presentation: ChatLatestJumpPresentation) {
        latestJumpPreviewImageTask?.cancel()
        latestJumpPreviewImageTask = nil
        guard presentation.isVisible,
              let preview = presentation.preview,
              let imageSource = preview.imageSource else {
            return
        }

        latestJumpPreviewImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let image: UIImage?
            switch imageSource {
            case .avatar(let path):
                image = await self.avatarImageManager.cachedAvatar(for: path)
            case .attachment(let path, let generation, let mediaExpiresAt):
                let resource = ChatMediaCacheResource.attachment(
                    path: path,
                    generation: generation,
                    mediaExpiresAt: mediaExpiresAt
                )
                image = await self.attachmentImageLoader.cachedImage(for: resource)
            case .sharedContent(let path):
                image = await self.attachmentImageLoader.cachedImage(for: .sharedContent(path: path))
            }
            guard !Task.isCancelled,
                  self.chatRoomViewModel.latestJumpPresentation.preview?.targetSeq == preview.targetSeq,
                  let image else {
                return
            }
            self.latestMessageJumpView.setCachedPreviewImage(
                image,
                targetSeq: preview.targetSeq
            )
        }
    }

    @MainActor
    @objc private func latestMessageJumpTapped() {
        guard latestJumpTask == nil,
              let request = chatRoomViewModel.beginLatestJump() else {
            return
        }

        latestPreviewAutoDismissTask?.cancel()
        latestPreviewAutoDismissTask = nil
        renderLatestMessageJump()
        latestJumpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.latestJumpTask = nil
                self.renderLatestMessageJump()
                if self.latestPreviewAutoDismissTask == nil,
                   let targetSeq = self.chatRoomViewModel.realtimePreviewTargetSeq {
                    self.scheduleRealtimePreviewAutoDismiss(targetSeq: targetSeq)
                }
            }

            do {
                let window = try await self.chatRoomViewModel.loadLatestMessageWindow(
                    targetSeq: request.targetSeq
                )
                try Task.checkCancellation()
                guard self.chatRoomViewModel.isCurrentLatestJump(request) else { return }

                let didCommit = await self.applyLatestMessageWindow(
                    window,
                    request: request
                )
                guard didCommit else {
                    if self.chatRoomViewModel.failLatestJump(request) {
                        self.showLatestJumpError()
                    }
                    return
                }

                do {
                    try await self.chatRoomViewModel.persistExplicitLatestJumpForCurrentUser()
                } catch {
                    print("⚠️ explicit latest lastReadSeq flush 실패: \(error)")
                }

                self.scheduleMediaViewportUpdate()
                self.reportVisibleReadFrontier()
            } catch is CancellationError {
                _ = self.chatRoomViewModel.failLatestJump(request)
            } catch {
                if self.chatRoomViewModel.failLatestJump(request) {
                    self.showLatestJumpError()
                }
            }
        }
    }

    @MainActor
    private func applyLatestMessageWindow(
        _ window: ChatLatestMessageWindow,
        request: ChatLatestJumpRequest
    ) async -> Bool {
        guard chatRoomViewModel.isCurrentLatestJump(request),
              let targetMessageID = window.messages.first(where: { $0.seq == request.targetSeq })?.ID else {
            return false
        }

        let previousStore = messageWindowStore
        let previousItems = previousStore.items
        let previousOffset = chatMessageCollectionView.contentOffset
        let failedMessages = previousStore.visibleMessages.filter(\.isFailed)
        let replacementItems = messageWindowStore.replaceWithLatestWindow(
            window,
            preservingFailedMessages: failedMessages
        )

        await applyWindowSnapshotAndWait(replacementItems)
        guard chatRoomViewModel.isCurrentLatestJump(request),
              let targetIndex = dataSource.snapshot().itemIdentifiers(inSection: .main).firstIndex(where: {
                  $0.messageID == targetMessageID
              }),
              chatMessageCollectionView.displayMessage(
                  at: IndexPath(item: targetIndex, section: 0)
              ),
              chatRoomViewModel.completeLatestJump(request, didDisplayTarget: true) else {
            messageWindowStore = previousStore
            await applyWindowSnapshotAndWait(previousItems)
            chatMessageCollectionView.setContentOffset(previousOffset, animated: false)
            return false
        }

        scheduleProfileCacheRefresh(for: messageWindowStore.visibleMessages)
        return true
    }

    @MainActor
    private func applyWindowSnapshotAndWait(_ items: [Item]) async {
        await withCheckedContinuation { continuation in
            applyWindowSnapshot(
                items,
                animatingDifferences: false,
                completion: { continuation.resume() }
            )
        }
    }

    @MainActor
    private func applyInitialWindowSnapshotAndWait(_ items: [Item], readBoundarySeq: Int64?) async {
        await withCheckedContinuation { continuation in
            var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
            snapshot.appendSections([.main])
            snapshot.appendItems(items, toSection: .main)
            dataSource.applySnapshotUsingReloadData(
                snapshot,
                completion: { [weak self] in
                    if let self, self.mediaDiskPreparationActive {
                        // 전환 중 첫 프레임이 임시 상단 위치를 보여주지 않게 즉시 기준점을 맞춘다.
                        self.chatMessageCollectionView.layoutIfNeeded()
                        if readBoundarySeq != nil { _ = self.scrollToReadMarkerIfNeeded() }
                        else { _ = self.displayLatestMessageIfNeeded() }
                        self.chatMessageCollectionView.layoutIfNeeded()
                        self.updateMediaViewport()
                        ImageCacheMetrics.shared.mark("chatEntry.firstPosition")
                    }
                    continuation.resume()
                }
            )
        }
    }

    @MainActor
    private func showLatestJumpError() {
        latestJumpErrorTask?.cancel()
        latestJumpErrorLabel.isHidden = false
        UIView.animate(withDuration: 0.2) {
            self.latestJumpErrorLabel.alpha = 1
        }
        UIAccessibility.post(
            notification: .announcement,
            argument: latestJumpErrorLabel.text
        )

        latestJumpErrorTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard let self else { return }
            UIView.animate(withDuration: 0.2, animations: {
                self.latestJumpErrorLabel.alpha = 0
            }, completion: { _ in
                self.latestJumpErrorLabel.isHidden = true
            })
        }
    }

    @MainActor
    private func reportVisibleReadFrontier() {
        guard isUserInCurrentRoom,
              searchUI.isHidden else { return }

        let visibleSeqs = chatMessageCollectionView.indexPathsForVisibleItems
            .compactMap { dataSource.itemIdentifier(for: $0)?.message?.seq }
            .filter { $0 > 0 }
        if let targetSeq = chatRoomViewModel.realtimePreviewTargetSeq {
            _ = dismissRealtimePreviewIfVisible(targetSeq: targetSeq)
        }
        let highestVisibleSeq = visibleSeqs.max()
        guard let highestVisibleSeq else { return }

        let visibleLoadedSeqs = Set(messageWindowStore.visibleMessages.lazy.map(\.seq))
        let contiguousLoadedThroughSeq = chatRoomViewModel.contiguousLoadedThroughSeq(
            visibleLoadedSeqs: visibleLoadedSeqs,
            after: chatRoomViewModel.readFrontierSeq
        )
        if chatRoomViewModel.recordVisibleMessage(
            highestVisibleSeq: highestVisibleSeq,
            contiguousLoadedThroughSeq: contiguousLoadedThroughSeq
        ) != nil {
            renderLatestMessageJump()
        }
    }


    
    @MainActor
    private func removeReadMarkerIfNeeded() {
        var snapshot = dataSource.snapshot()
        if let marker = snapshot.itemIdentifiers.first(where: {
            if case .readMarker = $0 { return true }
            return false
        }) {
            _ = messageWindowStore.removeReadMarker()
            snapshot.deleteItems([marker])
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }
    
    @MainActor
    private func loadOlderMessages(before messageID: String?) async {
        guard let messageID, let seq = messageWindowStore.message(for: messageID)?.seq, seq > 0 else { return }
        do {
            let loadedMessages = try await chatRoomViewModel.loadMessagePage(direction: .older, boundarySeq: seq)
            for id in chatRoomViewModel.consumeRepairedPageMessageIDs() { _ = messageWindowStore.removeMessage(id: id) }
            appendMessagePage(loadedMessages, updateType: .older)
        } catch {
            print("❌ loadOlderMessages 실패:", error)
        }
        renderPageRetryButtons()
    }
    
    @MainActor
    private func loadNewerMessagesIfNeeded(after messageID: String?) async {
        guard let messageID, let seq = messageWindowStore.message(for: messageID)?.seq, seq > 0 else { return }
        do {
            let messages = try await chatRoomViewModel.loadMessagePage(direction: .newer, boundarySeq: seq)
            for id in chatRoomViewModel.consumeRepairedPageMessageIDs() { _ = messageWindowStore.removeMessage(id: id) }
            appendMessagePage(messages, updateType: .newer)
            renderLatestMessageJump()
            DispatchQueue.main.async { [weak self] in
                self?.reportVisibleReadFrontier()
            }
        } catch {
            print("❌ loadNewerMessagesIfNeeded 실패:", error)
        }
        renderPageRetryButtons()
    }

    private func setupPageRetryButtons() {
        for direction in [ChatMessagePageDirection.older, .newer] {
            let button = UIButton(type: .system)
            button.setTitle(direction == .older ? "이전 메시지 다시 불러오기" : "다음 메시지 다시 불러오기", for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.backgroundColor = OutPickTheme.ColorToken.backgroundBase
            button.translatesAutoresizingMaskIntoConstraints = false
            button.isHidden = true
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self, let button else { return }
                Task { @MainActor in
                    button.isEnabled = false
                    defer { button.isEnabled = true }
                    if direction == .older {
                        await self.loadOlderMessages(before: self.messageWindowStore.firstMessageID())
                    } else {
                        await self.loadNewerMessagesIfNeeded(after: self.messageWindowStore.lastMessageID())
                    }
                }
            }, for: .touchUpInside)
            view.addSubview(button)
            NSLayoutConstraint.activate([
                button.centerXAnchor.constraint(equalTo: chatMessageCollectionView.centerXAnchor),
                button.widthAnchor.constraint(lessThanOrEqualTo: chatMessageCollectionView.widthAnchor, constant: -16),
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
                direction == .older
                    ? button.topAnchor.constraint(equalTo: chatMessageCollectionView.topAnchor, constant: 8)
                    : button.bottomAnchor.constraint(equalTo: chatMessageCollectionView.bottomAnchor, constant: -8)
            ])
            pageRetryButtons[direction] = button
        }
    }

    private func renderPageRetryButtons() {
        for (direction, button) in pageRetryButtons {
            button.isHidden = !chatRoomViewModel.pageRetryDirections.contains(direction)
        }
    }

    @MainActor
    private func appendMessagePage(_ messages: [ChatMessage], updateType: MessageUpdateType) {
        // 한 페이지를 여러 번 prepend하면 청크 순서와 화면 기준점이 흔들린다.
        addMessages(messages, updateType: updateType)
    }
    
    @MainActor
    private func bindMessagePublishers() {
        guard mediaReconnect.phase == .ready else { return }
        guard let room = self.room else { return }
        let roomID = room.id
        guard !roomID.isEmpty else { return }

        // Prevent duplicate subscriptions for the same room on repeated UI setup/binding paths.
        guard realtimeSubscription?.roomID != roomID else { return }

        stopRoomMessageStream()
        startRoomMessageStream(for: roomID)
    }

    @MainActor
    private func startRoomMessageStream(for roomID: String) {
        let baselineSeq = max(chatRoomViewModel.entryTailSeq, chatRoomViewModel.windowMaxSeq)
        let subscription = ChatRoomRealtimeSubscription(
            roomID: roomID,
            openSession: { [chatRoomViewModel] in
                try await chatRoomViewModel.openMessageStream(
                    roomID: roomID,
                    baselineSeq: baselineSeq
                )
            },
            onMessage: { [weak self] receivedMessage in
                guard let self else { return }
                await self.handleIncomingMessage(receivedMessage)
            },
            onDeletion: { [weak self] event in
                guard let self else { return }
                await self.handleDeletionSocketEvent(event)
            },
            onFailure: { error in
                #if DEBUG
                print("[ChatViewController] realtime stream failed roomID=\(roomID): \(error)")
                #endif
            },
            onFinish: { [weak self] finishedSubscription in
                guard let self,
                      self.realtimeSubscription === finishedSubscription else { return }
                self.realtimeSubscription = nil
                guard self.mediaReconnect.phase == .ready, !self.mediaSessionInvalidated else { return }
                let generation = self.mediaReconnect.generation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self, self.mediaReconnect.generation == generation, self.mediaReconnect.phase == .ready,
                          self.viewIfLoaded?.window != nil, !self.isParticipantPreviewMode else { return }
                    self.bindMessagePublishers()
                }
            }
        )

        realtimeSubscription = subscription
        subscription.start()
    }

    @MainActor
    private func handleDeletionSocketEvent(_ event: ChatDeletionSocketEvent) async {
        do {
            let deletedIDs = try await chatRoomViewModel.handleDeletionSocketEvent(event)
            try await applyDeletionReconciliation(deletedIDs)
        } catch {
            print("❌ 실시간 삭제 동기화 실패:", error)
        }
    }

    @MainActor
    func reconcileDeletionAfterReport() async {
        do {
            let deletedIDs = try await chatRoomViewModel.reconcileDeletedMessages()
            try await applyDeletionReconciliation(deletedIDs)
        } catch {
            print("❌ 신고 결과 삭제 동기화 실패:", error)
        }
    }

    @MainActor
    private func applyDeletionReconciliation(_ deletedIDs: Set<String>) async throws {
        guard !deletedIDs.isEmpty else { return }
        for message in messageWindowStore.visibleMessages where deletedIDs.contains(message.ID) {
            pendingMediaUploadStore.completeImageUpload(for: message.ID)
            pendingMediaUploadStore.completeVideoUpload(for: message.ID)
        }
        let sanitized = try await chatRoomViewModel.sanitizeForAdmission(
            messageWindowStore.visibleMessages
        )
        addMessages(sanitized, updateType: .reload)
        router?.dismissPresentedMedia(from: self, deletedMessageIDs: deletedIDs)
    }

    @MainActor
    private func stopRoomMessageStream() {
        realtimeSubscription?.stop()
        realtimeSubscription = nil
    }

    @MainActor
    func finishRouteLifecycleForCoordinator() {
        mediaReconnect.end()
        mediaReconnectTask?.cancel()
        chatRoomViewModel.invalidateMessagePages()
        renderPageRetryButtons()
        _ = routeLifecycleState.finishForReplacement()
        mediaViewportActive = false
        mediaViewport.endSession()
        latestJumpTask?.cancel()
        latestJumpTask = nil
        clearRealtimePreviewCard()
        latestJumpPreviewImageTask?.cancel()
        latestJumpPreviewImageTask = nil
        chatRoomViewModel.cancelLatestJump()
        stopRoomMessageStream()
        stopRoomClosedObservation()
    }
    
    // 수신 메시지를 저장 및 UI 반영
    @MainActor
    func handleIncomingMessage(_ message: ChatMessage) async {
        guard self.room != nil, !mediaSessionInvalidated, !Task.isCancelled else { return }
        let generation = mediaSessionGeneration
        if message.roomID != chatRoomViewModel.roomID { return }
        guard !mediaConfirmationsInFlight.contains(message.ID) else { return }
        let isPendingMedia = pendingMediaUploadStore.uploadState(for: message.ID) != nil
        if isPendingMedia { mediaConfirmationsInFlight.insert(message.ID) }
        await admitIncomingMessage(message, generation: generation)
        if isPendingMedia {
            // 수신 도중 세션이 중단돼도 다음 복원이 같은 실행권을 다시 사용할 수 있어야 한다.
            await mediaUploadUseCase.finishImageUploadTurn(uploadID: message.ID)
            mediaConfirmationsInFlight.remove(message.ID)
        }
    }

    private func admitIncomingMessage(_ message: ChatMessage, generation: UUID) async {
        let admittedMessage: ChatMessage
        do {
            admittedMessage = try await chatRoomViewModel.sanitizeForAdmission(message)
        } catch {
            print("❌ 삭제 admission 확인 실패:", error)
            return
        }
        guard !mediaSessionInvalidated, !Task.isCancelled, generation == mediaSessionGeneration else { return }
        guard chatRoomViewModel.shouldAdmitMessage(admittedMessage) else {
            chatRoomViewModel.consumeHiddenLiveMessage(admittedMessage)
            return
        }

        let message = admittedMessage
        if message.seq > 0, messageWindowStore.message(for: message.ID) == nil, mediaReconnect.phase == .ready {
            mediaReconnect.confirm(message)
        }
        if message.messageType == .roomRoleEvent {
            settingPanelVC?.handleRoomRoleEvent()
        }

        if pendingMediaUploadStore.uploadState(for: message.ID) != nil {
            if let local = stagedMessageForOutbox(messageID: message.ID) {
                for attachment in message.attachments {
                    if let old = local.attachments.first(where: { $0.index == attachment.index }) {
                        let resource = ChatMediaCacheResource.attachment(
                            path: attachment.thumbResourcePath,
                            generation: attachment.generationThumb,
                            mediaExpiresAt: message.mediaExpiresAt
                        )
                        await attachmentImageLoader.preserveLocalPreview(from: old.pathThumb, for: resource)
                        guard !mediaSessionInvalidated, !Task.isCancelled, generation == mediaSessionGeneration else { return }
                    }
                }
            }
            pendingMediaUploadStore.completeImageUpload(for: message.ID)
            pendingMediaUploadStore.completeVideoUpload(for: message.ID)
            #if DEBUG
            print("[MediaQA] event=image_pending_cleared messageID=\(message.ID) uptime=\(ProcessInfo.processInfo.systemUptime) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) source=socket")
            #endif
            // 확정 저장과 outbox 정리는 공통 수신 저장 경로에서 수행한다.
        }

        let wasNearBottom = isNearBottom()
        let action = chatRoomViewModel.handleIncomingMessage(message)
        switch action {
        case .persistOnly:
            renderLatestMessageJump()
            scheduleRealtimePreviewAutoDismiss(targetSeq: message.seq)
        case .append:
            if !wasNearBottom {
                renderLatestMessageJump()
                scheduleRealtimePreviewAutoDismiss(targetSeq: message.seq)
            }
            scheduleProfileCacheRefresh(for: [message])
            await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
                addMessages([message]) { [weak self] in
                    defer { completion.resume() }
                    guard let self else { return }
                    if !self.dismissRealtimePreviewIfVisible(targetSeq: message.seq),
                       wasNearBottom {
                        self.renderLatestMessageJump()
                        self.scheduleRealtimePreviewAutoDismiss(targetSeq: message.seq)
                    }
                    self.reportVisibleReadFrontier()
                }
            }
        }

        do {
            try await chatRoomViewModel.persistIncomingMessage(message)
        } catch {
            print("❌ 메시지 저장 실패: \(error)")
        }
    }
    
    // MARK: LocalChatUser + Profile sync 관련 함수
    @MainActor
    private func scheduleProfileCacheRefresh(for messages: [ChatMessage]) {
        guard !messages.isEmpty else { return }
        Task(priority: .utility) { [weak self, profileSyncManager] in
            let changedUserIDs = await profileSyncManager.refreshProfiles(from: messages)
            guard !changedUserIDs.isEmpty else { return }

            await MainActor.run {
                self?.applyProfileRefresh(changedUserIDs: changedUserIDs)
            }
        }
    }

    @MainActor
    private func applyProfileRefresh(changedUserIDs: Set<String>) {
        let normalizedUserIDs = Set(
            changedUserIDs
                .map { normalizedProfileUID($0) }
                .filter { !$0.isEmpty && !$0.contains("/") }
        )
        guard !normalizedUserIDs.isEmpty else { return }

        let updatedMessages = messageWindowStore.updateMessages(where: { message in
            normalizedUserIDs.contains(normalizedProfileUID(message.senderUID))
        }, mutate: { [profileSyncManager] message in
            guard let profile = profileSyncManager.profile(for: message.senderUID) else { return }
            let nickname = profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            if !nickname.isEmpty {
                message.senderNickname = nickname
            }
            message.senderAvatarPath = profile.profileImagePath
        })

        let messageIDs = Set(updatedMessages.map(\.ID))
        guard !messageIDs.isEmpty else { return }
        reconfigureMessageItems(messageIDs: messageIDs)
    }

    private func normalizedProfileUID(_ uid: String) -> String {
        uid.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private func setupChatUI() {
        chatUIView.isUserInteractionEnabled = canSendInRoom
        searchMessageBottomConstraint?.isActive = false
        // 이전 상태(참여 전)에 설정된 제약을 정리하기 위해, 중복 추가를 방지하고 기존 제약과 충돌하지 않도록 제거
        if chatMessageCollectionView.superview != nil {
            chatMessageCollectionView.removeFromSuperview()
        }
        if chatUIView.superview != nil {
            chatUIView.removeFromSuperview()
        }
        latestMessageJumpView.removeFromSuperview()
        latestJumpErrorLabel.removeFromSuperview()
        
        view.addSubview(chatUIView)
        chatUIView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(chatMessageCollectionView)
        chatMessageCollectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(latestMessageJumpView)
        view.addSubview(latestJumpErrorLabel)
        latestMessageJumpView.removeTarget(self, action: #selector(latestMessageJumpTapped), for: .touchUpInside)
        latestMessageJumpView.addTarget(self, action: #selector(latestMessageJumpTapped), for: .touchUpInside)
        chatUIView.backgroundColor = OutPickTheme.ColorToken.backgroundBase
        chatMessageCollectionView.backgroundColor = OutPickTheme.ColorToken.backgroundBase
        
        chatUIViewBottomConstraint = chatUIView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        NSLayoutConstraint.deactivate(chatConstraints)
        chatMessageCollectionViewBottomConstraint = chatMessageCollectionView.bottomAnchor.constraint(equalTo: chatUIView.topAnchor)
        chatConstraints = [
            chatUIView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chatUIView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chatUIViewBottomConstraint!,
            chatUIView.heightAnchor.constraint(greaterThanOrEqualToConstant: chatUIView.minHeight),
            
            chatMessageCollectionView.topAnchor.constraint(equalTo: customNavigationBar.bottomAnchor),
            chatMessageCollectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chatMessageCollectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chatMessageCollectionViewBottomConstraint!,

            latestMessageJumpView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            latestMessageJumpView.bottomAnchor.constraint(equalTo: chatUIView.topAnchor, constant: -12),
            latestMessageJumpView.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            latestMessageJumpView.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),

            latestJumpErrorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            latestJumpErrorLabel.bottomAnchor.constraint(equalTo: latestMessageJumpView.topAnchor, constant: -8),
            latestJumpErrorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            latestJumpErrorLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            latestJumpErrorLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
            latestJumpErrorLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ]
        NSLayoutConstraint.activate(chatConstraints)
        if searchUI.superview != nil {
            searchMessageBottomConstraint = chatMessageCollectionView.bottomAnchor.constraint(equalTo: searchUI.topAnchor, constant: -8)
            updateSearchMessageBoundary()
        }
        
        view.bringSubviewToFront(chatUIView)
        view.bringSubviewToFront(latestMessageJumpView)
        view.bringSubviewToFront(latestJumpErrorLabel)
        view.bringSubviewToFront(customNavigationBar)
        chatMessageCollectionView.contentInset.top = 5
        chatMessageCollectionView.verticalScrollIndicatorInsets.top = 5
        chatMessageCollectionView.contentInset.bottom = 5
        chatMessageCollectionView.verticalScrollIndicatorInsets.bottom = 5
        
        NSLayoutConstraint.deactivate(joinConsraints)
        setupCopyReplyDeleteView()
        renderLatestMessageJump()
    }
    
    @MainActor
    private func handleSendButtonTap() {
        guard canSendInRoom else { return }
        guard let message = self.chatUIView.messageTextView.text,
              let outgoingMessage = chatRoomViewModel.makeOutgoingTextMessage(
                text: message,
                replyPreview: replyMessage
              ) else { return }
        
        self.chatUIView.messageTextView.text = nil
        self.chatUIView.updateHeight()
        self.chatUIView.sendButton.isEnabled = false
        self.chatUIView.applySendButtonState()
        
        // Optimistic render: sender sees the message immediately.
        addMessages([outgoingMessage], updateType: .newer)
        chatMessageCollectionView.scrollToBottom()
        
        sendTextMessage(outgoingMessage, retry: false)
        
        if self.replyMessage != nil {
            self.replyThumbnailTask?.cancel()
            self.replyMessage = nil
            self.replyView.isHidden = true
        }
    }
    
    //MARK: 첨부파일 관련
    @MainActor
    private func hideOrShowOptionMenu() {
        guard let image = self.chatUIView.attachmentButton.imageView?.image else { return }
        if image != UIImage(systemName: "xmark") {
            self.chatUIView.attachmentButton.setImage(UIImage(systemName: "xmark"), for: .normal)
            
            if self.chatUIView.messageTextView.isFirstResponder {
                self.chatUIView.messageTextView.resignFirstResponder()
            }
            
            self.attachmentView.isHidden = false
            self.attachmentView.alpha = 1
            
            self.chatUIViewBottomConstraint?.constant = -(self.attachmentView.frame.height + 10)
        } else {
            self.chatUIView.attachmentButton.setImage(UIImage(systemName: "plus"), for: .normal)
            self.attachmentView.isHidden = true
            self.attachmentView.alpha = 0
            
            self.chatUIViewBottomConstraint?.constant = -10
        }
    }

    @MainActor
    private func sendTextMessage(_ message: ChatMessage, retry: Bool) {
        let revision = chatRoomViewModel.membershipRevision
        Task { [weak self] in
            guard let self else { return }
            do {
                let receipt = try await self.chatRoomViewModel.sendPreparedMessage(message)
                await self.reconcileServerConfirmedOutgoingMessage(receipt: receipt)
            } catch {
                // 이전 참여 중 시작한 요청은 퇴장이나 재입장 뒤 실패 기록을 되살릴 수 없다.
                guard self.chatRoomViewModel.isCurrentUserParticipant,
                      self.chatRoomViewModel.membershipRevision == revision else { return }
                if retry {
                    await self.outgoingOutboxUseCase.markFailed(message: message, error: error)
                } else {
                    await self.outgoingOutboxUseCase.stageTextMessage(message)
                }
                guard self.chatRoomViewModel.membershipRevision == revision else {
                    await self.outgoingOutboxUseCase.discardLocalDraft(roomID: message.roomID, messageID: message.ID)
                    return
                }
                self.markMessageSendFailed(messageID: message.ID)
            }
        }
    }

    private func openCamera() {
        guard isParticipantPreviewMode == false else { return }
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            let imagePicker = UIImagePickerController()
            imagePicker.delegate = self
            imagePicker.allowsEditing = true
            imagePicker.sourceType = .camera
            
            present(imagePicker, animated: true, completion: nil)
        }
    }
    
    private func openPHPicker() {
        guard isParticipantPreviewMode == false else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 0
        configuration.selection = .ordered
        configuration.preferredAssetRepresentationMode = .current
        
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }
    
    private func setupAttachmentView() {
        DispatchQueue.main.async {
            self.view.addSubview(self.attachmentView)
            
            NSLayoutConstraint.activate([
                self.attachmentView.bottomAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.bottomAnchor),
                self.attachmentView.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 20),
                self.attachmentView.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -20),
                self.attachmentView.heightAnchor.constraint(equalToConstant: 100),
            ])
        }
    }
    
    @MainActor
    private func handleAttachmentButtonTap(identifier: String) {
        guard isParticipantPreviewMode == false else { return }
        switch identifier {
        case "photo":
            print("Photo btn tapped!")
            self.hideOrShowOptionMenu()
            self.openPHPicker()
            
        case "camera":
            print("Camera btn tapped!")
            self.hideOrShowOptionMenu()
            self.openCamera()
            
        case "attachmentButton":
            self.hideOrShowOptionMenu()
            
        case "sendButton":
            self.handleSendButtonTap()
        default:
            return
        }
    }
    
    // MARK: 방 관련
    // Prevent duplicated join flow / duplicated loading HUDs
    private var isJoiningRoom: Bool = false
    
    private func bindRoomClosedEvent() {
        stopRoomClosedObservation()
        // 방 종료는 참여 상태가 아니라 route 생존 여부에 속한다.
        // 미참여 미리보기에서 같은 화면으로 참여 전환해도 observer를 유지해야 한다.
        roomClosedSubscription = chatRoomViewModel.observeRoomClosed { [weak self] event in
            guard let self else { return }
            self.router?.handleRoomClosure(from: self, event: event)
        }
    }
    
    private func stopRoomClosedObservation() {
        roomClosedSubscription?.stop()
        roomClosedSubscription = nil
    }

    private func bindRoomMembershipRemovedEvent() {
        stopRoomMembershipRemovedObservation()
        roomMembershipRemovedSubscription = chatRoomViewModel
            .observeRoomMembershipRemoved { [weak self] event in
                self?.handleRoomMembershipRemoved(event)
            }
    }

    private func stopRoomMembershipRemovedObservation() {
        roomMembershipRemovedSubscription?.stop()
        roomMembershipRemovedSubscription = nil
    }

    private func bindCurrentRoomRoleSession() {
        guard let roomRoleSession else { return }
        roomRoleSubscription = roomRoleSession.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self,
                      state.source == .server || state.source == .mutation,
                      state.status != .member,
                      self.chatRoomViewModel.isCurrentUserParticipant else { return }
                self.handleRoomMembershipProjectionRemoved(roomID: state.roomID)
            }
    }

    @MainActor
    private func handleRoomMembershipProjectionRemoved(roomID: String) {
        guard roomID == room?.id else { return }
        invalidateRoomAccessChecks()
        chatRoomViewModel.handleCurrentUserMembershipRemoved()
        chatRoomViewModel.handleRoomWillDisappear()
        isUserInCurrentRoom = false
        avatarViewport.clear()
        chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach { $0.setAvatarVisible(false) }
        dismissSettingPanel()
        roomAccessPresentation = .checking
        decideJoinUI()
        refreshRoomAccessIfNeeded(force: true)
    }

    @MainActor
    private func handleRoomMembershipRemoved(_ event: RealtimeRoomMembershipRemovalEvent) {
        guard event.roomID == room?.id, event.reason == "room_banned" else { return }
        invalidateRoomAccessChecks()
        isMembershipRemovedByModeration = true
        roomAccessPresentation = .banned
        chatRoomViewModel.handleCurrentUserMembershipRemoved()
        chatRoomViewModel.handleRoomWillDisappear()
        isUserInCurrentRoom = false
        avatarViewport.clear()
        chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach { $0.setAvatarVisible(false) }
        decideJoinUI()
        joinRoomBtn.setTitle("재입장이 제한된 채팅방입니다", for: .normal)
        joinRoomBtn.isEnabled = false
        joinRoomBtn.alpha = 0.6
    }
    
    @MainActor
    private func restoreTransientBindingsIfNeeded() {
        bindSearchEvents()

        guard let room = room,
              chatRoomViewModel.isCurrentUserParticipant(in: room) else {
            return
        }

        isUserInCurrentRoom = true
        updateAvatarViewport()
        scheduleProfileCacheRefresh(for: messageWindowStore.visibleMessages)
        bindMessagePublishers()
        renderLatestMessageJump()
    }
    
    /// 방 정보(old → new) 변경점을 비교하고 필요한 UI/동기화만 수행
    @MainActor
    private func applyRoomDiffs(old: ChatRoom?, new: ChatRoom) async {
        // 최초 바인딩 또는 이전 정보가 없을 때: 전체 초기화 느낌으로 처리
        guard let old = old else {
            updateNavigationTitle(with: new)
            setupAnnouncementBannerIfNeeded()
            updateAnnouncementBanner(with: chatRoomViewModel.visibleAnnouncement(new.activeAnnouncement))
            return
        }
        
        // 1) 타이틀/참여자 수 변경 시 상단 네비바만 갱신
        if old.roomName != new.roomName || old.memberCount != new.memberCount {
            updateNavigationTitle(with: new)
        }
        
        // 2) 공지 변경 감지: ID/업데이트 시각/본문/작성자 중 하나라도 달라지면 배너 갱신
        let announcementChanged: Bool = {
            if old.activeAnnouncementID != new.activeAnnouncementID { return true }
            if old.announcementUpdatedAt != new.announcementUpdatedAt { return true }
            if old.activeAnnouncement?.text != new.activeAnnouncement?.text { return true }
            if old.activeAnnouncement?.authorID != new.activeAnnouncement?.authorID { return true }
            return false
        }()
        if announcementChanged {
            setupAnnouncementBannerIfNeeded()
            updateAnnouncementBanner(with: chatRoomViewModel.visibleAnnouncement(new.activeAnnouncement))
        }
    }
    
    @MainActor
    func handleRoomCreationSaveCompleted(savedRoom: ChatRoom) {
        chatRoomViewModel.handleRoomSaveCompleted(savedRoom)
        room = chatRoomViewModel.room
        isRoomSaving = false
        updateNavigationTitle(with: savedRoom)
        LoadingIndicator.shared.stop()
        view.isUserInteractionEnabled = true
    }

    // MARK: 초기 UI 설정 관련
    @MainActor
    private func decideJoinUI() {
        let currentRoom = chatRoomViewModel.room

        if chatRoomViewModel.isCurrentUserParticipant {
            setupChatUI()
            customNavigationBar.rightStack.isUserInteractionEnabled = true
            chatUIView.isHidden = false
            joinRoomBtn.isHidden = true
            self.setupAnnouncementBannerIfNeeded()
            self.updateAnnouncementBanner(
                with: self.chatRoomViewModel.visibleAnnouncement(currentRoom.activeAnnouncement)
            )
        } else {
            setJoinRoombtn()
            joinRoomBtn.isHidden = false
            chatUIView.isHidden = true
            self.customNavigationBar.rightStack.isUserInteractionEnabled = false
            switch roomAccessPresentation {
            case .banned:
                joinRoomBtn.setTitle("재입장이 제한된 채팅방입니다", for: .normal)
                joinRoomBtn.isEnabled = false
                joinRoomBtn.alpha = 0.6
            case .closed:
                joinRoomBtn.setTitle("종료된 채팅방입니다", for: .normal)
                joinRoomBtn.isEnabled = false
                joinRoomBtn.alpha = 0.6
            case .checking:
                joinRoomBtn.setTitle("참여 가능 여부 확인 중…", for: .normal)
                joinRoomBtn.isEnabled = false
                joinRoomBtn.alpha = 0.6
            case .unavailable:
                joinRoomBtn.setTitle("참여 상태 다시 확인", for: .normal)
                joinRoomBtn.isEnabled = true
                joinRoomBtn.alpha = 1
            case .joinable:
                joinRoomBtn.setTitle("채팅 참여하기", for: .normal)
                joinRoomBtn.isEnabled = true
                joinRoomBtn.alpha = 1
            }
        }
        
        updateNavigationTitle(with: currentRoom)
    }
    
    @MainActor
    private func setupJoinRoomButtonIfNeeded() {
        if joinRoomBtn.superview == nil {
            joinRoomBtn.translatesAutoresizingMaskIntoConstraints = false
            joinRoomBtn.setTitle("채팅 참여하기", for: .normal)
            joinRoomBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
            joinRoomBtn.setTitleColor(OutPickTheme.ColorToken.backgroundBase, for: .normal)
            joinRoomBtn.backgroundColor = OutPickTheme.ColorToken.accent
            joinRoomBtn.clipsToBounds = true
            joinRoomBtn.layer.cornerRadius = 20
            joinRoomBtn.isHidden = true
            joinRoomBtn.addTarget(self, action: #selector(joinRoomBtnTapped(_:)), for: .touchUpInside)
            view.addSubview(joinRoomBtn)
        }
        
        if joinButtonConstraints.isEmpty {
            joinButtonConstraints = [
                joinRoomBtn.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 10),
                joinRoomBtn.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -10),
                joinRoomBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
                joinRoomBtn.heightAnchor.constraint(equalToConstant: 50)
            ]
            NSLayoutConstraint.activate(joinButtonConstraints)
        }
        
        view.bringSubviewToFront(joinRoomBtn)
        view.bringSubviewToFront(customNavigationBar)
    }
    
    private func setJoinRoombtn() {
        searchMessageBottomConstraint?.isActive = false
        self.joinRoomBtn.clipsToBounds = true
        self.joinRoomBtn.layer.cornerRadius = 20
        self.joinRoomBtn.backgroundColor = OutPickTheme.ColorToken.accent
        self.joinRoomBtn.setTitleColor(OutPickTheme.ColorToken.backgroundBase, for: .normal)
        
        if chatMessageCollectionView.superview == nil {
            view.addSubview(chatMessageCollectionView)
            chatMessageCollectionView.translatesAutoresizingMaskIntoConstraints = false
            chatMessageCollectionView.backgroundColor = OutPickTheme.ColorToken.backgroundBase
            
            NSLayoutConstraint.activate([
                chatMessageCollectionView.topAnchor.constraint(equalTo: customNavigationBar.bottomAnchor),
                chatMessageCollectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                chatMessageCollectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        
        NSLayoutConstraint.deactivate(chatConstraints)
        
        joinConsraints = [
            chatMessageCollectionView.bottomAnchor.constraint(equalTo: joinRoomBtn.topAnchor)
        ]
        NSLayoutConstraint.activate(joinConsraints)
    }
    
    @MainActor
    @objc private func joinRoomBtnTapped(_ sender: UIButton) {
        if roomAccessPresentation == .unavailable {
            refreshRoomAccessIfNeeded(force: true)
            return
        }
        // Prevent double taps / duplicated HUDs
        guard !isJoiningRoom,
              !isMembershipRemovedByModeration,
              roomAccessPresentation == .joinable else { return }
        isJoiningRoom = true

        LoadingIndicator.shared.stop()
        LoadingIndicator.shared.start(on: self)

        joinRoomBtn.isEnabled = false
        joinRoomBtn.setTitle("참여 중…", for: .normal)

        Task {
            do {
                let updated = try await self.chatRoomViewModel.joinCurrentRoom()
                self.invalidateRoomAccessChecks()
                self.room = updated
                
                await MainActor.run {
                    self.setupChatUI()
                    // 참여 전 버튼이 입력창 뒤와 접근성 트리에 남지 않도록 정리한다.
                    self.joinRoomBtn.isHidden = true
                    self.chatUIView.isHidden = false
                    self.chatMessageCollectionView.isHidden = false
                    self.setupInitialMessages()
                    self.view.layoutIfNeeded()
                    self.roomAccessPresentation = .joinable
                    self.customNavigationBar.rightStack.isUserInteractionEnabled = true
                    self.refreshVideoPreviews()
                }
                self.isJoiningRoom = false
                print(#function, "✅ 방 참여 성공, UI 업데이트 완료")

            } catch {
                print("❌ 방 참여 처리 실패: \(error)")
                await MainActor.run {
                    LoadingIndicator.shared.stop()
                    self.isJoiningRoom = false
                    if self.chatRoomViewModel.isCurrentUserParticipant {
                        // 재연결이 먼저 참여를 확인한 경우 늦은 응답으로 미리보기 화면을 다시 열지 않는다.
                        self.decideJoinUI()
                        return
                    }
                    self.roomAccessPresentation = .checking
                    self.refreshRoomAccessIfNeeded(force: true)
                }
            }
        }
    }

    @MainActor
    private func invalidateRoomAccessChecks() {
        roomAccessGeneration += 1
        roomAccessTask?.cancel()
        roomAccessTask = nil
        guard mediaReconnectTask != nil else { return }
        mediaReconnectTask?.cancel()
        mediaReconnectTask = nil
        mediaReconnect.begin(preservingConfirmed: true)
        recoverMediaAfterReconnect()
    }

    @MainActor
    private func refreshRoomAccessIfNeeded(force: Bool = false) {
        guard chatRoomViewModel.isCurrentUserParticipant == false else { return }
        guard mediaReconnectTask == nil, force || roomAccessTask == nil else { return }
        roomAccessTask?.cancel()
        roomAccessGeneration += 1
        let generation = roomAccessGeneration
        roomAccessPresentation = .checking
        decideJoinUI()
        roomAccessTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.roomAccessGeneration == generation {
                    self.roomAccessTask = nil
                }
            }
            do {
                let status = try await self.chatRoomViewModel.loadMyRoomAccess()
                guard !Task.isCancelled, self.roomAccessGeneration == generation, !self.mediaSessionInvalidated else { return }
                self.chatRoomViewModel.confirmRoomAccess(status)
                switch status {
                case .banned:
                    self.isMembershipRemovedByModeration = true
                    self.roomAccessPresentation = .banned
                case .closed:
                    self.roomAccessPresentation = .closed
                case .joinable:
                    self.isMembershipRemovedByModeration = false
                    self.roomAccessPresentation = .joinable
                case .member:
                    self.isMembershipRemovedByModeration = false
                    self.roomAccessPresentation = .joinable
                    self.refreshVideoPreviews()
                }
            } catch {
                guard !Task.isCancelled else { return }
                print("❌ 채팅방 참여 상태 확인 실패: \(error)")
                self.roomAccessPresentation = .unavailable
            }
            self.decideJoinUI()
        }
    }

    @MainActor
    func loadRoomAccessAfterOutgoingFailure() async -> ChatRoomAccessStatus? {
        let generation = roomAccessGeneration
        guard let status = try? await chatRoomViewModel.loadMyRoomAccess(),
              generation == roomAccessGeneration, !mediaSessionInvalidated, !Task.isCancelled else { return nil }
        if status != .member, chatRoomViewModel.isCurrentUserParticipant {
            if status == .banned {
                isMembershipRemovedByModeration = true
                roomAccessPresentation = .banned
            }
            handleRoomMembershipProjectionRemoved(roomID: chatRoomViewModel.roomID)
        }
        return status
    }
    
    //MARK: 커스텀 내비게이션 바
    @MainActor
    @objc private func backButtonTapped() {
        guard let nav = self.navigationController else {
            if self.presentingViewController != nil {
                self.dismiss(animated: true)
            }
            return
        }

        // 바로 아래가 RoomCreateViewController이면, 그 이전 화면(또는 루트)로 복귀
        if let idx = nav.viewControllers.firstIndex(of: self), idx > 0, nav.viewControllers[idx-1] is RoomCreateViewController {
            if idx >= 2 {
                let target = nav.viewControllers[idx-2]
                nav.popToViewController(target, animated: true)
            } else {
                nav.popToRootViewController(animated: true)
            }
        } else {
            nav.popViewController(animated: true)
        }
    }

    @MainActor
    private func pruneRoomCreateFromNavStackIfNeeded() {
        guard let nav = self.navigationController,
              let idx = nav.viewControllers.firstIndex(of: self),
              idx > 0, nav.viewControllers[idx-1] is RoomCreateViewController else { return }
        var vcs = nav.viewControllers
        vcs.remove(at: idx-1)
        nav.setViewControllers(vcs, animated: false)
    }

    @MainActor
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ImageCacheMetrics.shared.mark("chatEntry.didAppear")
        mediaViewportActive = true
        scheduleMediaExpiryTimer()
        bindMediaViewport()
        mediaViewport.resume()
        scheduleMediaViewportUpdate()
        avatarViewport.activate()
        updateAvatarViewport()
        chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach { $0.setAvatarVisible(true) }
        routeLifecycleState.didAppear(
            isNavigationOwned: navigationController?
                .viewControllers
                .contains(where: { $0 === self }) ?? false
        )
        guard routeLifecycleState.canRestoreTransientState else {
            needsTransientBindingsRestore = false
            return
        }
        if needsTransientBindingsRestore {
            restoreTransientBindingsIfNeeded()
            needsTransientBindingsRestore = false
        }
        
        if let room = self.room {
            ChatViewController.currentRoomID = room.id
            restoreMediaOutboxIfNeeded(room: room)
        } // ✅ 현재 방 ID 저장
        pruneRoomCreateFromNavStackIfNeeded()
    }
    
    @objc private func settingButtonTapped() {
        guard isParticipantPreviewMode == false else { return }
        guard room != nil, let router else {
            assertionFailure("ChatViewController requires ChatRoomRouting for settings navigation.")
            return
        }
        router.showSettings(from: self)
    }

    @MainActor
    func applyUpdatedRoom(_ updatedRoom: ChatRoom) {
        let previousRoom = room
        self.room = updatedRoom
        self.chatRoomViewModel.applyRoomUpdate(updatedRoom)
        self.updateNavigationTitle(with: updatedRoom)
        Task { @MainActor in
            await self.applyRoomDiffs(old: previousRoom, new: updatedRoom)
        }
    }

    @MainActor
    func presentSettingPanel(_ VC: ChatRoomSettingViewController) {
        guard settingPanelVC == nil else { return }
        VC.chatController = self
        settingPanelVC = VC
        
        if dimView.superview == nil {
            view.addSubview(dimView)
            
            let dimTap = UITapGestureRecognizer(target: self, action: #selector(didTapDimView))
            dimTap.cancelsTouchesInView = true
            dimView.addGestureRecognizer(dimTap)
            
            NSLayoutConstraint.activate([
                dimView.topAnchor.constraint(equalTo: view.topAnchor),
                dimView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                dimView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                dimView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }
        
        addChild(VC)
        view.addSubview(VC.view)
        VC.didMove(toParent: self)
        
        let width = floor(view.bounds.width * 0.7)
        let height = view.bounds.height
        let targetX = view.bounds.width - width
        
        VC.view.layer.cornerRadius = 16
        VC.view.clipsToBounds = true
        VC.view.frame = CGRect(x: view.bounds.width, y: 0, width: width, height: height)
        
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
            self.dimView.alpha = 1
            VC.view.frame.origin.x = targetX
        }
    }
    
    @objc private func didTapDimView() {
        dismissSettingPanel()
    }
    
    @MainActor
    func dismissSettingPanel(completion: (() -> Void)? = nil) {
        guard let VC = settingPanelVC else {
            completion?()
            return
        }
        
        print(#function, "호출")
        
        VC.willMove(toParent: nil)
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseIn]) {
            self.dimView.alpha = 0
            VC.view.frame.origin.x = self.view.bounds.width
        } completion: { _ in
            VC.view.removeFromSuperview()
            VC.removeFromParent()
            self.settingPanelVC = nil
            completion?()
        }
        
    }

    @MainActor
    func isCurrentRoom(roomID: String) -> Bool {
        room?.id == roomID
    }

    @MainActor
    private func updateNavigationTitle(with room: ChatRoom) {
        // ✅ 커스텀 내비게이션 바 타이틀 업데이트
        customNavigationBar.configureForChatRoom(
            roomTitle: room.roomName,
            participantCount: room.memberCount,
            target: self,
            onBack: #selector(backButtonTapped),
            onSearch: #selector(searchButtonTapped),
            onSetting: #selector(settingButtonTapped)
        )
    }
    
    //MARK: 대화 내용 검색
    private func bindSearchEvents() {
        searchBindings.removeAll()
        let search = chatRoomViewModel.search
        search.onChange = { [weak self] in self?.renderSearch() }
        search.display = { [weak self] messages, target, isCurrent in
            guard let self, self.isUserInCurrentRoom else { return false }
            return await self.displaySearchWindow(messages, target: target, isCurrent: isCurrent)
        }
        customNavigationBar.searchKeywordPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] keyword in
                guard let self, !self.isParticipantPreviewMode else { return }
                self.chatRoomViewModel.search.start(keyword ?? "")
            }.store(in: &searchBindings)
        customNavigationBar.cancelSearchPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.exitSearchMode() }
            .store(in: &searchBindings)
        search.resume()
        renderSearch()
    }

    private func renderSearch() {
        let search = chatRoomViewModel.search
        searchUI.updateSearchResult(search.state)
        let previous = renderedSearchHighlight
        renderedSearchHighlight = search.highlightedID
        if previous != renderedSearchHighlight {
            reconfigureMessageItems(messageIDs: Set([previous, renderedSearchHighlight].compactMap { $0 }))
            if renderedSearchHighlight == nil {
                chatMessageCollectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.forEach { $0.highlightKeyword(nil) }
            }
        }
        if case .failed(let failure) = search.snapshot?.count {
            if failure == .accessLost || failure == .roomClosed { refreshRoomAccessIfNeeded(force: true) }
        }
    }

    private func displaySearchWindow(_ messages: [ChatMessage], target: String,
                                     isCurrent: @escaping @MainActor () -> Bool) async -> Bool {
        guard isCurrent(), !searchUI.isHidden else { return false }
        let admitted = chatRoomViewModel.admitVisibleMessages(from: messages)
        guard admitted.contains(where: { $0.ID == target && !$0.isDeleted }) else { return false }
        let previous = messageWindowStore
        let offset = chatMessageCollectionView.contentOffset
        let items = messageWindowStore.reset(messages: admitted, readBoundarySeq: nil)
        await applyWindowSnapshotAndWait(items)
        guard isCurrent(), !searchUI.isHidden else { return false }
        guard let indexPath = indexPath(ofMessageID: target),
              chatMessageCollectionView.displayMessage(at: indexPath) else {
            messageWindowStore = previous
            await applyWindowSnapshotAndWait(previous.items)
            if isCurrent() { chatMessageCollectionView.setContentOffset(offset, animated: false) }
            return false
        }
        guard isCurrent() else { return false }
        chatRoomViewModel.applyVisibleWindowAfterSearchJump(admitted)
        scheduleProfileCacheRefresh(for: admitted)
        (chatMessageCollectionView.cellForItem(at: indexPath) as? ChatMessageCell)?.shakeHorizontally()
        return true
    }

    @MainActor
    private func clearPreviousHighlightIfNeeded() {
        _ = chatRoomViewModel.clearSearch()
        scrollTargetIndex = nil
        renderSearch()
    }
    
    @MainActor
    private func exitSearchMode() {
        // 🔹 Search UI 숨기고 Chat UI 복원
        self.searchUI.isHidden = true
        self.chatUIView.isHidden = false
        
        updateSearchMessageBoundary()
        clearPreviousHighlightIfNeeded()
        renderLatestMessageJump()
    }
    
    @MainActor
    private func setupSearchUI() {
        if searchUI.superview == nil {
            view.addSubview(searchUI)
            searchUIBottomConstraint = searchUI.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -10)
            
            NSLayoutConstraint.activate([
                searchUI.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
                searchUI.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
                searchUIBottomConstraint!
            ])
            searchMessageBottomConstraint = chatMessageCollectionView.bottomAnchor.constraint(equalTo: searchUI.topAnchor, constant: -8)
        }
    }

    private func updateSearchMessageBoundary() {
        // 검색 바를 대화 위에 겹치지 않고 목록 바깥의 하단 영역으로 확보한다.
        chatMessageCollectionViewBottomConstraint?.isActive = false
        searchMessageBottomConstraint?.isActive = false
        if searchUI.isHidden { chatMessageCollectionViewBottomConstraint?.isActive = true }
        else { searchMessageBottomConstraint?.isActive = true }
        view.setNeedsLayout()
    }
    
    @MainActor
    @objc private func searchButtonTapped() {
        guard isParticipantPreviewMode == false else { return }
        latestJumpTask?.cancel()
        latestJumpTask = nil
        chatRoomViewModel.cancelLatestJump()
        clearRealtimePreviewCard()
        customNavigationBar.switchToSearchMode()
        setupSearchUI()
        
        searchUI.isHidden = false
        chatUIView.isHidden = true
        updateSearchMessageBoundary()
        renderLatestMessageJump()
    }
    
    private func indexPath(ofMessageID messageID: String) -> IndexPath? {
        let snapshot = dataSource.snapshot()
        let items = snapshot.itemIdentifiers(inSection: .main)
        if let row = items.firstIndex(where: { item in
            if case let .message(message) = item { return message.ID == messageID }
            return false
        }) {
            return IndexPath(item: row, section: 0)
        } else {
            return nil
        }
    }
    
    // MARK: 메시지 context menu
    @MainActor
    private func makeMessageContextMenu(
        message: ChatMessage,
        policy: ChatMessageActionPolicy
    ) -> UIMenu? {
        var primaryActions: [UIAction] = []
        var moderationActions: [UIAction] = []

        func appendAction(
            _ action: ChatMessageAction,
            title: String,
            systemImageName: String,
            attributes: UIMenuElement.Attributes = []
        ) {
            guard policy.allows(action) else { return }
            let menuAction = UIAction(
                title: title,
                image: UIImage(systemName: systemImageName),
                attributes: attributes
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let latestMessage = self.messageWindowStore.message(for: message.ID) ?? message
                    let latestPolicy: ChatMessageActionPolicy
                    if action == .delete || action == .removeMember {
                        guard let resolved = try? await self.chatRoomViewModel
                            .resolvedMessageActionPolicy(for: latestMessage) else { return }
                        latestPolicy = resolved
                    } else {
                        latestPolicy = self.chatRoomViewModel.messageActionPolicy(for: latestMessage)
                    }
                    guard latestPolicy.allows(action) else { return }
                    self.handleMessageMenuAction(action, message: latestMessage)
                }
            }

            switch action {
            case .reply, .copy, .announce:
                primaryActions.append(menuAction)
            case .report, .delete, .block, .removeMember:
                moderationActions.append(menuAction)
            }
        }

        appendAction(.reply, title: "답장", systemImageName: "arrowshape.turn.up.right.fill")
        appendAction(.copy, title: "복사", systemImageName: "document.on.clipboard")
        appendAction(.announce, title: "공지", systemImageName: "megaphone.fill")
        appendAction(
            .report,
            title: "신고",
            systemImageName: "exclamationmark.bubble",
            attributes: .destructive
        )
        appendAction(.delete, title: "삭제", systemImageName: "trash", attributes: .destructive)
        appendAction(
            .block,
            title: "차단",
            systemImageName: "person.crop.circle.badge.xmark",
            attributes: .destructive
        )
        appendAction(
            .removeMember,
            title: "내보내기",
            systemImageName: "person.crop.circle.badge.minus",
            attributes: .destructive
        )

        let groups = [primaryActions, moderationActions]
            .filter { !$0.isEmpty }
            .map { UIMenu(title: "", options: .displayInline, children: $0) }
        guard !groups.isEmpty else { return nil }
        return UIMenu(title: "", children: groups)
    }
    
    @MainActor
    private func handleMessageMenuAction(_ action: ChatMessageAction, message: ChatMessage) {
        guard isParticipantPreviewMode == false else { return }
        switch action {
        case .reply:
            handleReply(message: message)
        case .copy:
            handleCopy(message: message)
        case .delete:
            guard otherMediaOwner?(message.ID) == nil else { return }
            if message.isFailed {
                ConfirmView.present(
                    in: view,
                    message: "전송 실패 메시지를 이 기기에서 삭제합니다.",
                    onConfirm: { [weak self] in
                        self?.performLocalFailedMessageDelete(message)
                    }
                )
            } else {
                ConfirmView.present(
                    in: view,
                    message: "삭제 시 모든 사용자의 채팅창에서 메시지가 삭제되며\n‘삭제된 메시지입니다’로 표기됩니다.",
                    onConfirm: { [weak self] in
                        self?.performMessageServerAction(.delete, message: message)
                    }
                )
            }
        case .report:
            handleReport(message: message)
        case .block:
            guard !chatRoomViewModel.isBlockedUser(message.senderUID) else {
                showSuccess("먼저 차단을 해제해 주세요")
                return
            }
            ConfirmView.present(
                in: view,
                message: "이 사용자의 새 메시지를 더 이상 표시하지 않습니다.",
                onConfirm: { [weak self] in
                    self?.performBlockUser(message: message)
                }
            )
        case .announce:
            print(#function, "공지:", message.msg ?? "")
            ConfirmView.presentAnnouncement(in: view, onConfirm: { [weak self] in
                let authorID = self?.chatRoomViewModel.currentUserNickname ?? ""
                self?.performMessageServerAction(
                    .announce(authorID: authorID),
                    message: message,
                    successMessage: "공지를 등록했습니다.",
                    failureMessage: "공지 등록에 실패했습니다."
                )
            })
        case .removeMember:
            presentRemovalReasons(for: message)
        }
    }

    @MainActor
    private func presentRemovalReasons(for message: ChatMessage) {
        let displayName = message.senderNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let sheet = UIAlertController(
            title: "내보내기 사유",
            message: displayName.isEmpty
                ? "이 사용자는 해제하기 전까지 다시 참여할 수 없어요."
                : "\(displayName)님은 해제하기 전까지 다시 참여할 수 없어요.",
            preferredStyle: .actionSheet
        )
        for reason in ChatRoomMemberRemovalReason.allCases {
            sheet.addAction(UIAlertAction(title: reason.title, style: .destructive) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try await self.chatRoomViewModel.removeRoomMember(
                            targetUID: message.senderUID,
                            reason: reason
                        )
                        self.showSuccess("내보냈어요.")
                    } catch {
                        AlertManager.showAlertNoHandler(
                            title: "처리하지 못했어요",
                            message: "잠시 후 다시 시도해 주세요.",
                            viewController: self
                        )
                    }
                }
            })
        }
        sheet.addAction(UIAlertAction(title: "취소", style: .cancel))
        present(sheet, animated: true)
    }

    @MainActor
    private func handleReport(message: ChatMessage) {
        router?.showMessageReport(from: self, messageID: message.ID)
    }

    @MainActor
    private func performBlockUser(message: ChatMessage) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.chatRoomViewModel.blockMessageAuthor(message)
                self.showSuccess("사용자를 차단했습니다")
            } catch {
                self.showSuccess("사용자를 차단하지 못했습니다")
            }
        }
    }
    
    @MainActor
    private func handleReply(message: ChatMessage) {
        guard !chatRoomViewModel.isBlockedUser(message.senderUID) else {
            showSuccess("먼저 차단을 해제해 주세요")
            return
        }
        print(#function, "답장:", message)
        replyThumbnailTask?.cancel()
        let attachments = message.displayableAttachments
        self.replyMessage = ReplyPreview(messageID: message.ID, sender: message.senderNickname,
            text: ChatReplyView.previewText(for: message),
            imagesCount: attachments.filter { $0.type == .image }.count,
            videosCount: attachments.filter { $0.type == .video }.count,
            firstThumbPath: attachments.first?.thumbResourcePath,
            senderAvatarPath: message.senderAvatarPath, sentAt: message.sentAt,
            mediaExpiresAt: message.mediaExpiresAt, isDeleted: message.isDeleted)
        replyView.configure(with: message)
        replyView.isHidden = false
        guard !message.isDeleted, let attachment = attachments.first else { return }
        let resource = ChatMediaCacheResource.attachment(path: attachment.thumbResourcePath,
            generation: attachment.generationThumb, mediaExpiresAt: message.mediaExpiresAt)
        guard !resource.path.isEmpty, resource.isAvailable(at: Date()) else { return }
        let loader = attachmentImageLoader
        replyThumbnailTask = Task { @MainActor [weak self] in
            let image: UIImage?
            if let cached = await loader.cachedImage(for: resource) {
                image = cached
            } else {
                image = try? await loader.loadImage(for: resource, maxBytes: 15 * 1024 * 1024)
            }
            guard !Task.isCancelled, resource.isAvailable(at: Date()),
                  let self, self.replyMessage?.messageID == message.ID, let image else { return }
            self.replyView.setThumbnail(image, messageID: message.ID)
        }
    }
    
    private func handleCopy(message: ChatMessage) {
        UIPasteboard.general.string = message.msg
        print(#function, "복사:", message)
        // 필요 시 UI 피드백
        showSuccess("메시지가 복사되었습니다.")
    }
    
    private func performMessageServerAction(
        _ action: ChatMessageServerAction,
        message: ChatMessage,
        successMessage: String? = nil,
        failureMessage: String? = nil
    ) {
        guard isParticipantPreviewMode == false else { return }
        Task { @MainActor in
            do {
                try await self.chatRoomViewModel.performMessageServerAction(action, for: message)
                if case .delete = action {
                    let sanitized = try await self.chatRoomViewModel.sanitizeForAdmission(
                        self.messageWindowStore.visibleMessages
                    )
                    self.addMessages(sanitized, updateType: .reload)
                }
                if let successMessage {
                    showSuccess(successMessage)
                }
            } catch {
                if let failureMessage {
                    showSuccess(failureMessage)
                }
                print("❌ 메시지 서버 액션 실패:", error)
            }
        }
    }

    @MainActor
    private func performLocalFailedMessageDelete(
        _ message: ChatMessage, canceling: Bool = false, feedbackPresenter: UIViewController? = nil
    ) {
        guard let current = messageWindowStore.message(for: message.ID), current.seq <= 0,
              otherMediaOwner?(message.ID) == nil,
              !mediaConfirmationsInFlight.contains(message.ID),
              !mediaSessionInvalidated, !pendingMediaUploadStore.isServerReady(message.ID) else { return }
        if canceling {
            guard canCancelMediaUpload(current) else { return }
        } else {
            guard current.isFailed || pendingMediaUploadStore.uploadState(for: message.ID) == .expired else { return }
        }
        guard mediaDeletingSelectionIDs.insert(message.ID).inserted else { return }
        Task { [weak self, weak feedbackPresenter] in
            guard let self else { return }
            defer { self.mediaDeletingSelectionIDs.remove(message.ID) }
            if canceling {
                do {
                    try await self.outgoingOutboxUseCase.recordMediaCancellation(messageID: current.ID)
                } catch {
                    guard !self.mediaSessionInvalidated else { return }
                    AlertManager.showAlertNoHandler(title: "전송 취소를 저장하지 못했어요",
                        message: "전송이 계속될 수 있어요. 저장 공간을 확인한 뒤 다시 시도해 주세요.",
                        viewController: feedbackPresenter ?? self)
                    return
                }
            }
            guard !self.mediaSessionInvalidated, !self.mediaConfirmationsInFlight.contains(current.ID),
                  (self.stagedMessageForOutbox(messageID: current.ID)?.seq ?? 0) <= 0 else { return }
            let selectionTask = self.mediaSelectionTasks[message.ID]
            selectionTask?.cancel()
            let uploadTask = self.pendingMediaUploadStore.cancelTask(for: message.ID)
            self.pendingMediaUploadStore.completeImageUpload(for: current.ID)
            self.pendingMediaUploadStore.completeVideoUpload(for: current.ID)
            self.removeMessageFromWindow(messageID: current.ID)
            self.onMediaStateChanged?(current.ID, true)
            await selectionTask?.value
            await uploadTask?.value
            guard !self.mediaSessionInvalidated else { return }
            if let selection = try? await self.mediaSelectionUseCase.selection(message.ID) {
                try? await self.mediaSelectionUseCase.deleteSelection(selection.selectionID)
                return
            }
            let published = await self.outgoingOutboxUseCase.deleteLocalFailedMessage(current)
            guard published, !self.mediaSessionInvalidated, !self.mediaSessionStopped else { return }
            await self.restorePublishedMedia(roomID: current.roomID, messageID: current.ID)
        }
    }
    
    @objc private func handleAnnouncementBannerLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began,
              isParticipantPreviewMode == false,
              let room = self.room,
              chatRoomViewModel.isCurrentUserAdmin(of: room) else { return }
        
        // 확인 팝업 → 삭제 실행
        ConfirmView.present(
            in: self.view,
            message: "현재 공지를 삭제할까요?\n삭제 시 모든 사용자의 배너에서 사라집니다.",
            style: .prominent,
            onConfirm: { [weak self] in
                guard let self = self else { return }
                Task { @MainActor in
                    do {
                        try await self.chatRoomViewModel.clearAnnouncement()
                        self.updateAnnouncementBanner(with: nil)   // 배너 숨김 + 인셋 복원
                        self.showSuccess("공지를 삭제했습니다.")
                    } catch {
                        self.showSuccess("공지 삭제에 실패했습니다.")
                        print("❌ 공지 삭제 실패:", error)
                    }
                }
            }
        )
    }
    
    @MainActor
    func showRoutingFailure(_ text: String) {
        showSuccess(text)
    }

    @MainActor
    private func showSuccess(_ text: String) {
        notiView.configure(text)
        
        if notiView.isHidden { notiView.isHidden = false }
        
        // 초기 상태: 보이지 않고, 약간 축소 상태
        self.notiView.alpha = 0
        self.notiView.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        
        // fade-in + 확대 애니메이션
        UIView.animate(withDuration: 0.5, animations: {
            self.notiView.alpha = 1
            self.notiView.transform = .identity
        }) { _ in
            // fade-out만, scale 변화 없이 진행
            UIView.animate(withDuration: 0.5, delay: 0.6, options: [], animations: {
                self.notiView.alpha = 0
            }, completion: { _ in
                // 초기 상태로 transform은 유지 (확대 상태 유지)
                self.notiView.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            })
        }
    }
    
    @MainActor
    private func setupAnnouncementBannerIfNeeded() {
        guard announcementBanner.superview == nil else { return }
        
        view.addSubview(announcementBanner)
        NSLayoutConstraint.activate([
            announcementBanner.topAnchor.constraint(equalTo: customNavigationBar.bottomAnchor),
            announcementBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            announcementBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        // 기본 인셋 저장 (최초 한 번)
        if baseTopInsetForBanner == nil {
            baseTopInsetForBanner = chatMessageCollectionView.contentInset.top
        }
        view.bringSubviewToFront(announcementBanner)
    }
    
    /// 현재 활성 공지 배너를 갱신 (고정 배너 사용)
    @MainActor
    private func updateAnnouncementBanner(with payload: AnnouncementPayload?) {
        setupAnnouncementBannerIfNeeded()
        
        guard let payload = payload else {
            // 공지 없음 → 배너 숨김 및 인셋 복원
            if !announcementBanner.isHidden {
                announcementBanner.isHidden = true
                view.layoutIfNeeded()
                adjustForBannerHeight()
            }
            return
        }
        // 배너 구성 및 표시
        announcementBanner.configure(text: payload.text,
                                     authorID: payload.authorID,
                                     createdAt: payload.createdAt,
                                     pinned: true)
        if announcementBanner.isHidden { announcementBanner.isHidden = false }
        view.layoutIfNeeded()
        adjustForBannerHeight()
    }
    
    @MainActor
    private func adjustForBannerHeight() {
        guard let base = baseTopInsetForBanner else { return }
        let height = announcementBanner.isHidden ? 0 : announcementBanner.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
        let extra = height > 0 ? height + 8 : 0
        var inset = chatMessageCollectionView.contentInset
        inset.top = base + extra
        chatMessageCollectionView.contentInset = inset
        chatMessageCollectionView.verticalScrollIndicatorInsets.top = inset.top
    }
    
    private func setupCopyReplyDeleteView() {
        view.addSubview(notiView)
        NSLayoutConstraint.activate([
            notiView.widthAnchor.constraint(equalToConstant: UIScreen.main.bounds.width * 0.7),
            notiView.heightAnchor.constraint(equalTo: chatUIView.heightAnchor),
            
            notiView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            notiView.bottomAnchor.constraint(equalTo: chatUIView.topAnchor, constant: -10),
        ])
        view.bringSubviewToFront(notiView)
        
        view.addSubview(replyView)
        NSLayoutConstraint.activate([
            replyView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            replyView.bottomAnchor.constraint(equalTo: chatUIView.topAnchor, constant: -10),
            replyView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            replyView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            replyView.heightAnchor.constraint(equalToConstant: 43)
        ])
        view.bringSubviewToFront(replyView)
    }
    
    private func isCurrentUser(_ userID: String?) -> Bool {
        chatRoomViewModel.isCurrentUser(userID)
    }
    private func isCurrentUserAdmin(of room: ChatRoom) -> Bool {
        chatRoomViewModel.isCurrentUserAdmin(of: room)
    }

    @MainActor
    func finishStagedMediaPresentation() async {
        guard !mediaSessionInvalidated else { return }
        await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
            dataSource.apply(dataSource.snapshot(), animatingDifferences: false) {
                completion.resume()
            }
        }
    }

    @MainActor
    func stagePendingImageMessage(
        room: ChatRoom,
        roomID: String,
        messageID: String,
        pairs: [ProcessedImage]
    ) -> Bool {
        guard !mediaSessionInvalidated else { return false }
        guard let pendingMessage = mediaUploadUseCase.makePendingImageMessage(
            roomID: roomID,
            messageID: messageID,
            pairs: pairs
        ) else {
            return false
        }
        guard pendingMediaUploadStore.stageImageUpload(
            room: room,
            roomID: roomID,
            messageID: messageID,
            pairs: pairs
        ) else {
            return false
        }

        if stagedMessageForOutbox(messageID: messageID) == nil {
            addMessages([pendingMessage], updateType: .newer)
        } else {
            _ = messageWindowStore.updateMessage(id: messageID) { $0.attachments = pendingMessage.attachments }
        }
        reconfigureMessageItem(messageID: messageID)
        chatMessageCollectionView.scrollToBottom()
        return true
    }

    @MainActor
    func setPendingImageUploadState(_ state: PendingImageUploadState, for messageID: String) {
        guard !mediaSessionInvalidated else { return }
        if pendingMediaUploadStore.isServerReady(messageID), state.presentationState == .failure { return }
        guard pendingMediaUploadStore.imageUploadState(for: messageID) != nil,
              (messageWindowStore.message(for: messageID)?.seq ?? 0) == 0 else { return }
        let previousPresentation = pendingMediaUploadStore.uploadState(for: messageID)?.presentationState
        pendingMediaUploadStore.setImageUploadState(state, for: messageID)
        onMediaStateChanged?(messageID, false)
        _ = messageWindowStore.updateMessage(id: messageID) { message in
            message.isFailed = (state == .failed)
        }
        if updateVisibleRecoveryIfPossible(messageID: messageID) { return }
        guard previousPresentation != state.presentationState else { return }
        reconfigureMessageItem(messageID: messageID)
    }

    @MainActor
    func setUploadedImageAttachments(_ attachments: [Attachment], for messageID: String) {
        pendingMediaUploadStore.setUploadedImageAttachments(attachments, for: messageID)
    }

    @MainActor
    func stagedMessageForOutbox(messageID: String) -> ChatMessage? {
        messageWindowStore.message(for: messageID)
    }

    func stageOutgoingImageOutbox(message: ChatMessage, pairs: [ProcessedImage]) async {
        await outgoingOutboxUseCase.stageImageMessage(message, pairs: pairs)
    }

    func stageOutgoingVideoOutbox(message: ChatMessage, prepared: PreparedVideo) async {
        await outgoingOutboxUseCase.stageVideoMessage(message, prepared: prepared)
    }

    func markOutgoingImageUploadCompleted(messageID: String, attachments: [Attachment]) async {
        await outgoingOutboxUseCase.markImageUploadCompleted(messageID: messageID, attachments: attachments)
    }

    func markOutgoingVideoUploadCompleted(messageID: String, payload: VideoMetaPayload) async {
        await outgoingOutboxUseCase.markVideoUploadCompleted(messageID: messageID, payload: payload)
    }

    func markOutgoingMediaReservation(
        messageID: String,
        reservation: ChatMediaUploadReservation
    ) async {
        guard !mediaSessionInvalidated else { return }
        await outgoingOutboxUseCase.markMediaReservation(messageID: messageID, reservation: reservation)
    }

    func markOutgoingMediaProcessing(
        messageID: String,
        snapshot: ChatMediaProcessingSnapshot
    ) async {
        guard !mediaSessionInvalidated else { return }
        await outgoingOutboxUseCase.markMediaProcessing(messageID: messageID, snapshot: snapshot)
    }

    @discardableResult
    func markOutgoingMessageFailed(_ message: ChatMessage, error: Error?) async -> Bool {
        guard !mediaSessionInvalidated, (messageWindowStore.message(for: message.ID)?.seq ?? 0) == 0 else { return false }
        if await outgoingOutboxUseCase.markFailed(message: message, error: error) { return true }
        guard canContinuePendingMedia(message.ID), !mediaDeletingSelectionIDs.contains(message.ID) else { return false }
        // 실패 기록까지 저장하지 못하면 기존 대기 기록이 복원될 수 있다.
        AlertManager.showAlertNoHandler(
            title: "전송 상태를 저장하지 못했어요",
            message: "저장 공간을 확인해 주세요. 같은 계정으로 채팅방을 다시 열면 전송이 이어질 수 있어요.",
            viewController: mediaFeedbackPresenter?() ?? self
        )
        return false
    }

    @MainActor
    func stagePendingVideoMessage(
        roomID: String,
        messageID: String,
        prepared: PreparedVideo
    ) -> Bool {
        guard !mediaSessionInvalidated else { return false }
        guard let pendingMessage = mediaUploadUseCase.makePendingVideoMessage(
            roomID: roomID,
            messageID: messageID,
            prepared: prepared
        ) else {
            return false
        }
        guard pendingMediaUploadStore.stageVideoUpload(
            roomID: roomID,
            messageID: messageID,
            prepared: prepared
        ) else {
            return false
        }

        addMessages([pendingMessage], updateType: .newer)
        reconfigureMessageItem(messageID: messageID)
        chatMessageCollectionView.scrollToBottom()
        return true
    }

    @MainActor
    func setPendingVideoUploadState(_ state: PendingImageUploadState, for messageID: String) {
        guard !mediaSessionInvalidated else { return }
        if pendingMediaUploadStore.isServerReady(messageID), state.presentationState == .failure { return }
        guard pendingMediaUploadStore.videoUploadState(for: messageID) != nil,
              (messageWindowStore.message(for: messageID)?.seq ?? 0) == 0 else { return }
        let previousPresentation = pendingMediaUploadStore.uploadState(for: messageID)?.presentationState
        pendingMediaUploadStore.setVideoUploadState(state, for: messageID)
        onMediaStateChanged?(messageID, false)
        _ = messageWindowStore.updateMessage(id: messageID) { message in
            message.isFailed = (state == .failed)
        }
        if updateVisibleRecoveryIfPossible(messageID: messageID) { return }
        guard previousPresentation != state.presentationState else { return }
        reconfigureMessageItem(messageID: messageID)
    }

    @MainActor
    func setUploadedVideoPayload(_ payload: VideoMetaPayload, for messageID: String) {
        pendingMediaUploadStore.setUploadedVideoPayload(payload, for: messageID)
    }

    @MainActor
    func schedulePendingImageUpload(
        roomID: String,
        messageID: String,
        pairs: [ProcessedImage],
        clientMutationID: String = UUID().uuidString
    ) {
        guard !mediaSessionInvalidated else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.uploadPendingImageMessage(
                roomID: roomID,
                messageID: messageID,
                pairs: pairs,
                clientMutationID: clientMutationID
            )
            await MainActor.run {
                self.pendingMediaUploadStore.finishImageUploadTask(for: messageID)
            }
        }
        if !pendingMediaUploadStore.startImageUploadTask(task, for: messageID) {
            task.cancel()
        }
    }

    @MainActor
    func schedulePendingVideoUpload(
        roomID: String,
        messageID: String,
        prepared: PreparedVideo,
        clientMutationID: String = UUID().uuidString
    ) {
        guard !mediaSessionInvalidated else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.uploadPendingVideoMessage(
                roomID: roomID,
                messageID: messageID,
                prepared: prepared,
                clientMutationID: clientMutationID
            )
            await MainActor.run {
                self.pendingMediaUploadStore.finishVideoUploadTask(for: messageID)
            }
        }
        if !pendingMediaUploadStore.startVideoUploadTask(task, for: messageID) {
            task.cancel()
        }
    }

    @MainActor
    func pauseMediaForSessionCheck() {
        guard !mediaSessionInvalidated else { return }
        stopRoomMessageStream()
        chatRoomViewModel.invalidateMessagePages()
        mediaReconnectTask?.cancel()
        mediaReconnect.begin()
        mediaRestoreTask?.cancel()
        retryRestoreWhenFinished = false
        didRestoreMediaOutbox = false
        stopMediaSelectionSession(reason: "session_check", markFailed: false)
        pendingMediaUploadStore.removeAll()
        updatePresentedMediaAccess()
    }

    @MainActor
    func resumeMediaAfterSessionCheck() {
        guard !mediaSessionInvalidated else { return }
        if mediaReconnect.phase == .checking || mediaReconnect.phase == .unavailable {
            recoverMediaAfterReconnect()
            return
        }
        resumeRoomAfterMediaCheck()
    }

    @MainActor
    private func resumeRoomAfterMediaCheck() {
        // 뷰어 뒤에 가려진 방도 세션 확인 결과를 보관하고 화면이 다시 열릴 때 복원한다.
        mediaSessionStopped = false
        guard !isParticipantPreviewMode, let room, viewIfLoaded?.window != nil else { return }
        chatRoomViewModel.handleRoomWillAppear()
        restoreMediaOutboxIfNeeded(room: room)
    }

    @MainActor
    private func restoreMediaOutboxIfNeeded(room: ChatRoom) {
        guard !mediaSessionInvalidated, !mediaSessionStopped, !isParticipantPreviewMode,
              mediaReconnect.phase == .ready else { return }
        if DeviceSessionClient.isEnabled {
            guard LoginManager.shared.activeSessionVersion != nil,
                  viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else { return }
        }
        if let current = mediaRestoreTask {
            retryRestoreWhenFinished = current.isCancelled
            return
        }
        guard !didRestoreMediaOutbox else { return }
        didRestoreMediaOutbox = true
        mediaRestoreTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.mediaRestoreTask = nil
                if self.retryRestoreWhenFinished {
                    self.retryRestoreWhenFinished = false
                    if !self.mediaSessionStopped { self.restoreMediaOutboxIfNeeded(room: room) }
                }
            }
            guard !Task.isCancelled else { return }
            let interrupted = self.interruptedMediaTasks
            self.interruptedMediaTasks.removeAll()
            for task in interrupted { await task.value }
            // 퇴장 정리가 이 복원 작업을 기다리는 경우 서로 기다리지 않도록 먼저 종료한다.
            guard !Task.isCancelled else { return }
            do {
                try await self.chatRoomViewModel.waitForRoomExitCleanup()
            } catch {
                self.didRestoreMediaOutbox = false
                if !Task.isCancelled { self.deferMediaConfirmation() }
                return
            }
            guard !Task.isCancelled, !self.mediaSessionStopped, !self.mediaSessionInvalidated,
                  self.chatRoomViewModel.isCurrentUserParticipant(in: room) else { return }
            let records = await self.restoreMediaSession(room: room)
            for record in records where record.processingStatus != "ready" {
                guard !Task.isCancelled, !self.mediaSessionInvalidated else { return }
                guard let retry = await self.outgoingOutboxUseCase.retryPayload(
                    messageID: record.messageID,
                    room: room
                ) else { continue }

                let session = await self.outgoingOutboxUseCase.mediaSessionPayload(messageID: record.messageID)
                // 방을 나갔다 다시 열어도 이전 화면의 전송은 공용 대기열에서 계속 진행된다.
                let hasOwner = await self.mediaUploadUseCase.hasUploadInProgress(uploadID: record.messageID)
                // 조회 중 취소된 작업과 진행 중인 전송은 어떤 복원 경로에서도 다시 등록하지 않는다.
                guard !Task.isCancelled, !self.mediaSessionInvalidated, !self.mediaSessionStopped else { return }
                if hasOwner || self.otherMediaOwner?(record.messageID) != nil {
                    self.reconfigureMessageItem(messageID: record.messageID)
                    continue
                }
                guard !self.mediaDeletingSelectionIDs.contains(record.messageID),
                      self.pendingMediaUploadStore.uploadState(for: record.messageID) == nil else { continue }
                if session == nil, record.canResumeWaitingUpload(sessionVersion: LoginManager.shared.activeSessionVersion) {
                    guard self.stageRestoredPendingMedia(retry, room: room) else { continue }
                    self.resumePendingUpload(retry, clientMutationID: record.clientMutationID ?? UUID().uuidString)
                    continue
                }
                guard !record.requiresManualMediaRetryAfterRestore, let session else {
                    self.restoreFailedMediaRetryPayload(retry, room: room)
                    continue
                }
                guard self.stageRestoredPendingMedia(retry, room: room) else { continue }

                let reconciliation = await self.mediaUploadUseCase.reconcileRestoredMediaProcessing(
                    roomID: room.id,
                    uploadID: session.uploadID,
                    clientMutationID: session.clientMutationID
                )
                guard !Task.isCancelled, !self.mediaSessionInvalidated, !self.mediaSessionStopped else { return }
                guard !self.mediaDeletingSelectionIDs.contains(record.messageID),
                      self.pendingMediaUploadStore.uploadState(for: record.messageID) != nil,
                      (self.stagedMessageForOutbox(messageID: record.messageID)?.seq ?? 0) <= 0 else { continue }
                switch reconciliation {
                case .resume(let snapshot):
                    await self.outgoingOutboxUseCase.markMediaProcessing(
                        messageID: record.messageID,
                        snapshot: snapshot
                    )
                    guard !Task.isCancelled, !self.mediaSessionInvalidated, !self.mediaSessionStopped else { return }
                    guard !self.mediaDeletingSelectionIDs.contains(record.messageID),
                          self.pendingMediaUploadStore.uploadState(for: record.messageID) != nil else { continue }
                    self.resumeRestoredMediaMonitoring(retry, session: session, snapshot: snapshot)
                case .resumeUpload:
                    self.resumePendingUpload(retry, clientMutationID: session.clientMutationID)
                case .awaitingConfirmation:
                    self.deferMediaConfirmation()
                    return
                case .manualRetry:
                    await self.outgoingOutboxUseCase.markMediaRestoreRequiresManualRetry(
                        messageID: record.messageID
                    )
                    guard !Task.isCancelled, !self.mediaSessionInvalidated, !self.mediaSessionStopped else { return }
                    guard !self.mediaDeletingSelectionIDs.contains(record.messageID),
                          self.pendingMediaUploadStore.uploadState(for: record.messageID) != nil else { continue }
                    self.restoreFailedMediaRetryPayload(retry, room: room)
                }
            }
        }
    }

    @MainActor
    private func resumePendingUpload(_ retry: ChatOutgoingOutboxRetryPayload, clientMutationID: String) {
        switch retry {
        case .uploadImages(let room, let id, let pairs):
            schedulePendingImageUpload(roomID: room.id, messageID: id, pairs: pairs, clientMutationID: clientMutationID)
        case .uploadVideo(let roomID, let id, let prepared):
            schedulePendingVideoUpload(roomID: roomID, messageID: id, prepared: prepared, clientMutationID: clientMutationID)
        default: break
        }
    }

    @MainActor
    private func stageRestoredPendingMedia(
        _ retry: ChatOutgoingOutboxRetryPayload,
        room: ChatRoom
    ) -> Bool {
        switch retry {
        case .uploadImages(_, let messageID, let pairs):
            let staged = pendingMediaUploadStore.stageImageUpload(
                room: room,
                roomID: room.id,
                messageID: messageID,
                pairs: pairs
            )
            guard staged else { return false }
            setPendingImageUploadState(.uploading(0), for: messageID)
            reconfigureMessageItem(messageID: messageID)
            return true
        case .uploadVideo(let roomID, let messageID, let prepared):
            let staged = pendingMediaUploadStore.stageVideoUpload(
                roomID: roomID,
                messageID: messageID,
                prepared: prepared
            )
            guard staged else { return false }
            setPendingVideoUploadState(.uploading(0), for: messageID)
            reconfigureMessageItem(messageID: messageID)
            return true
        case .finalizeImages, .finalizeVideo, .text:
            return false
        }
    }

    @MainActor
    private func resumeRestoredMediaMonitoring(
        _ retry: ChatOutgoingOutboxRetryPayload,
        session: ChatMediaUploadSessionPayload,
        snapshot: ChatMediaProcessingSnapshot
    ) {
        switch retry {
        case .uploadImages(let room, let messageID, _):
            resumeStatusMonitoring(
                roomID: room.id,
                messageID: messageID,
                clientMutationID: session.clientMutationID,
                isVideo: false,
                snapshot: snapshot
            )
        case .uploadVideo(let roomID, let messageID, _):
            resumeStatusMonitoring(
                roomID: roomID,
                messageID: messageID,
                clientMutationID: session.clientMutationID,
                isVideo: true,
                snapshot: snapshot
            )
        case .finalizeImages, .finalizeVideo, .text:
            break
        }
    }

    @MainActor
    private func restoreFailedMediaRetryPayload(
        _ retry: ChatOutgoingOutboxRetryPayload,
        room: ChatRoom
    ) {
        switch retry {
        case .uploadImages(_, let messageID, let pairs):
            guard pendingMediaUploadStore.stageImageUpload(
                room: room,
                roomID: room.id,
                messageID: messageID,
                pairs: pairs
            ) else { return }
            setPendingImageUploadState(.failed, for: messageID)

        case .finalizeImages(_, let messageID, let attachments):
            guard pendingMediaUploadStore.stageUploadedImageFinalize(
                room: room,
                roomID: room.id,
                messageID: messageID,
                attachments: attachments
            ) else { return }
            setPendingImageUploadState(.failed, for: messageID)

        case .uploadVideo(let roomID, let messageID, let prepared):
            guard pendingMediaUploadStore.stageVideoUpload(
                roomID: roomID,
                messageID: messageID,
                prepared: prepared
            ) else { return }
            setPendingVideoUploadState(.failed, for: messageID)

        case .finalizeVideo(let roomID, let messageID, let payload):
            guard pendingMediaUploadStore.stageUploadedVideoFinalize(
                roomID: roomID,
                messageID: messageID,
                payload: payload
            ) else { return }
            setPendingVideoUploadState(.failed, for: messageID)

        case .text:
            break
        }
    }

    @MainActor
    func resumeStatusMonitoring(
        roomID: String,
        messageID: String,
        clientMutationID: String,
        isVideo: Bool,
        snapshot: ChatMediaProcessingSnapshot
    ) {
        guard !mediaSessionInvalidated else { return }
        if isVideo { setPendingVideoUploadState(.waitingForTurn, for: messageID) }
        else { setPendingImageUploadState(.waitingForTurn, for: messageID) }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performQueuedMediaContinuation(messageID: messageID, isVideo: isVideo) {
                await self.monitorMediaProcessing(
                roomID: roomID,
                messageID: messageID,
                clientMutationID: clientMutationID,
                isVideo: isVideo,
                initial: snapshot
                )
            }
            await MainActor.run {
                if isVideo {
                    self.pendingMediaUploadStore.finishVideoUploadTask(for: messageID)
                } else {
                    self.pendingMediaUploadStore.finishImageUploadTask(for: messageID)
                }
            }
        }
        let started = isVideo
            ? pendingMediaUploadStore.startVideoUploadTask(task, for: messageID)
            : pendingMediaUploadStore.startImageUploadTask(task, for: messageID)
        if !started { task.cancel() }
    }

    @MainActor
    func scheduleUploadedImageFinalize(room: ChatRoom, messageID: String, attachments: [Attachment]) {
        setPendingImageUploadState(.waitingForTurn, for: messageID)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performQueuedMediaContinuation(messageID: messageID, isVideo: false) {
                await self.finalizeUploadedImageMessage(room: room, messageID: messageID, attachments: attachments)
            }
            await MainActor.run {
                self.pendingMediaUploadStore.finishImageUploadTask(for: messageID)
            }
        }
        if !pendingMediaUploadStore.startImageUploadTask(task, for: messageID) {
            task.cancel()
        }
    }

    @MainActor
    func scheduleUploadedVideoFinalize(roomID: String, messageID: String, payload: VideoMetaPayload) {
        setPendingVideoUploadState(.waitingForTurn, for: messageID)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performQueuedMediaContinuation(messageID: messageID, isVideo: true) {
                await self.finalizeUploadedVideoMessage(roomID: roomID, messageID: messageID, payload: payload)
            }
            await MainActor.run {
                self.pendingMediaUploadStore.finishVideoUploadTask(for: messageID)
            }
        }
        if !pendingMediaUploadStore.startVideoUploadTask(task, for: messageID) {
            task.cancel()
        }
    }

    @MainActor
    func markPendingImageUploadFailed(messageID: String) {
        setPendingImageUploadState(.failed, for: messageID)
    }

    @MainActor
    func markMessageSendFailed(messageID: String) {
        guard messageWindowStore.message(for: messageID)?.seq ?? 0 <= 0 else { return }
        _ = messageWindowStore.updateMessage(id: messageID) { message in
            message.isFailed = true
        }
        reconfigureMessageItem(messageID: messageID)
    }

    func reconcileServerConfirmedOutgoingMessage(
        receipt: ChatMessageSendReceipt,
        confirmedAttachments: [Attachment]? = nil
    ) async {
        let confirmedMessage = await MainActor.run { () -> ChatMessage? in
            guard let current = self.messageWindowStore.message(for: receipt.messageID),
                  let confirmed = ChatOutgoingMessageReceiptMerger.merge(
                    message: current,
                    receipt: receipt,
                    confirmedAttachments: confirmedAttachments
                  ) else {
                return nil
            }

            _ = self.messageWindowStore.updateMessage(id: receipt.messageID) { message in
                message = confirmed
            }
            self.reconfigureMessageItem(messageID: receipt.messageID)
            return confirmed
        }

        guard let confirmedMessage else { return }
        await outgoingOutboxUseCase.completeServerConfirmedMessage(confirmedMessage)
    }

    @MainActor
    func finishPendingImageUpload(messageID: String) {
        #if DEBUG
        let hadPendingState = pendingMediaUploadStore.imageUploadState(for: messageID) != nil
        #endif
        pendingMediaUploadStore.completeImageUpload(for: messageID)
        onMediaStateChanged?(messageID, false)
        if !updateVisibleRecoveryIfPossible(messageID: messageID) {
            reconfigureMessageItem(messageID: messageID)
        }
        #if DEBUG
        if hadPendingState {
            print("[MediaQA] event=image_pending_cleared messageID=\(messageID) uptime=\(ProcessInfo.processInfo.systemUptime) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
        }
        #endif
    }

    @MainActor
    func finishPendingVideoUpload(messageID: String) {
        pendingMediaUploadStore.completeVideoUpload(for: messageID)
        onMediaStateChanged?(messageID, false)
        if !updateVisibleRecoveryIfPossible(messageID: messageID) {
            reconfigureMessageItem(messageID: messageID)
        }
    }

    @MainActor
    func markPendingVideoUploadFailed(messageID: String) {
        setPendingVideoUploadState(.failed, for: messageID)
    }

    func cleanupPendingImageOriginalFiles(_ pairs: [ProcessedImage]) {
        mediaUploadUseCase.cleanupImageOriginalFiles(pairs)
    }

    @MainActor
    func canContinuePendingMedia(_ messageID: String) -> Bool {
        guard !mediaSessionInvalidated, !mediaDeletingSelectionIDs.contains(messageID),
              pendingMediaUploadStore.uploadState(for: messageID) != nil,
              let message = stagedMessageForOutbox(messageID: messageID) else { return false }
        return message.seq <= 0 && !pendingMediaUploadStore.isServerReady(messageID)
    }

    @MainActor
    private func canCancelMediaUpload(_ message: ChatMessage) -> Bool {
        guard canSendInRoom, message.seq <= 0, !message.isFailed,
              !mediaStagingIDs.contains(message.ID),
              !mediaConfirmationsInFlight.contains(message.ID),
              isCurrentUser(message.senderUID), !pendingMediaUploadStore.isServerReady(message.ID),
              !mediaDeletingSelectionIDs.contains(message.ID) else { return false }
        return pendingMediaUploadStore.uploadState(for: message.ID)?.presentationState == .inProgress
    }

    @MainActor
    private func deletePendingMediaUpload(for messageID: String) {
        guard let message = messageWindowStore.message(for: messageID) else { return }
        let owner = otherMediaOwner?(messageID) ?? self
        let canceling = owner.stagedMessageForOutbox(messageID: messageID).map { owner.canCancelMediaUpload($0) } ?? false
        guard owner === self || canceling else { return }
        guard canceling || message.isFailed || pendingMediaUploadStore.uploadState(for: messageID) == .expired else { return }
        ConfirmView.present(
            in: view,
            message: canceling ? "이 메시지의 전송을 취소할까요?" : "이 실패 메시지를 삭제할까요? 삭제하면 다시 복구할 수 없어요.",
            negativeTitle: canceling ? "계속 전송" : "취소",
            positiveTitle: canceling ? "전송 취소" : "삭제",
            style: .destructive,
            identifier: canceling ? "CancelMediaUploadConfirmView" : "DeleteFailedMediaUploadConfirmView",
            onConfirm: { [weak owner, weak self] in
                Task { @MainActor in
                    owner?.performLocalFailedMessageDelete(message, canceling: canceling, feedbackPresenter: self)
                }
            }
        )
    }

    @MainActor
    private func retryPendingMediaUpload(for messageID: String) {
        guard canSendInRoom, otherMediaOwner?(messageID) == nil else { return }
        guard let message = messageWindowStore.message(for: messageID),
              message.isFailed || pendingMediaUploadStore.uploadState(for: messageID) == .expired else {
            return
        }
        ConfirmView.present(
            in: view,
            message: "이 메시지를 다시 전송할까요?",
            negativeTitle: "취소",
            positiveTitle: "다시 시도",
            style: .prominent,
            identifier: "RetryMediaUploadConfirmView",
            onConfirm: { [weak self] in
                Task { @MainActor in
                    self?.performPendingMediaUploadRetry(for: messageID)
                }
            }
        )
    }

    @MainActor
    private func performPendingMediaUploadRetry(for messageID: String) {
        guard canSendInRoom, otherMediaOwner?(messageID) == nil else { return }
        guard mediaRetryTasks[messageID] == nil else { return }
        let generation = mediaReconnect.generation
        mediaRetryTasks[messageID] = Task { [weak self] in
            guard let self else { return }
            defer { self.mediaRetryTasks[messageID] = nil }
            guard let room = self.room, !Task.isCancelled else { return }
            if let selection = try? await self.mediaSelectionUseCase.selection(messageID) {
                guard self.mediaReconnect.generation == generation, self.canSendInRoom else { return }
                self.retryMediaSelection(selection, room: room)
                return
            }
            guard self.mediaReconnect.generation == generation, self.canSendInRoom else { return }
            guard await self.canRestartMedia(messageID: messageID, roomID: room.id) else { return }
            guard self.mediaReconnect.generation == generation, self.canSendInRoom, !Task.isCancelled else { return }
            guard let payload = self.pendingMediaUploadStore.mediaRetryPayload(for: messageID) else {
                self.retryOutgoingOutboxMessage(for: messageID)
                return
            }
            self.scheduleRetryPayload(payload)
        }
    }

    @MainActor
    private func scheduleRetryPayload(_ payload: ChatPendingMediaRetryPayload) {
        switch payload {
        case .uploadImages(let payload):
            restartImageUploadWithNewIdentity(
                room: payload.room,
                oldMessageID: payload.messageID,
                pairs: payload.pairs
            )
        case .finalizeImages(let room, _, let messageID, let attachments):
            setPendingImageUploadState(.uploading(1), for: messageID)
            scheduleUploadedImageFinalize(room: room, messageID: messageID, attachments: attachments)
        case .uploadVideo(let roomID, let messageID, let prepared):
            restartVideoUploadWithNewIdentity(
                roomID: roomID,
                oldMessageID: messageID,
                prepared: prepared
            )
        case .finalizeVideo(let roomID, let messageID, let payload):
            setPendingVideoUploadState(.uploading(1), for: messageID)
            scheduleUploadedVideoFinalize(roomID: roomID, messageID: messageID, payload: payload)
        }
    }

    @MainActor
    private func retryOutgoingOutboxMessage(for messageID: String) {
        guard isParticipantPreviewMode == false else { return }
        guard let room, let message = messageWindowStore.message(for: messageID) else { return }
        let generation = mediaSessionGeneration
        Task { [weak self] in
            guard let self else { return }
            guard let payload = await self.outgoingOutboxUseCase.retryPayload(for: message, room: room),
                  self.mediaSessionGeneration == generation, self.canSendInRoom else { return }
            self.scheduleOutgoingOutboxRetryPayload(payload)
        }
    }

    @MainActor
    private func scheduleOutgoingOutboxRetryPayload(_ payload: ChatOutgoingOutboxRetryPayload) {
        switch payload {
        case .text(let message):
            sendTextMessage(message, retry: true)

        case .uploadImages(let room, let messageID, let pairs):
            restartImageUploadWithNewIdentity(room: room, oldMessageID: messageID, pairs: pairs)

        case .finalizeImages(let room, let messageID, let attachments):
            _ = pendingMediaUploadStore.stageUploadedImageFinalize(
                room: room,
                roomID: room.id,
                messageID: messageID,
                attachments: attachments
            )
            setPendingImageUploadState(.uploading(1), for: messageID)
            scheduleUploadedImageFinalize(room: room, messageID: messageID, attachments: attachments)

        case .uploadVideo(let roomID, let messageID, let prepared):
            restartVideoUploadWithNewIdentity(
                roomID: roomID,
                oldMessageID: messageID,
                prepared: prepared
            )

        case .finalizeVideo(let roomID, let messageID, let payload):
            _ = pendingMediaUploadStore.stageUploadedVideoFinalize(roomID: roomID, messageID: messageID, payload: payload)
            setPendingVideoUploadState(.uploading(1), for: messageID)
            scheduleUploadedVideoFinalize(roomID: roomID, messageID: messageID, payload: payload)
        }
    }

    @MainActor
    private func restartImageUploadWithNewIdentity(
        room: ChatRoom,
        oldMessageID: String,
        pairs: [ProcessedImage]
    ) {
        guard mediaRestartTasks[oldMessageID] == nil else { return }
        let newMessageID = UUID().uuidString
        guard stagePendingImageMessage(
            room: room,
            roomID: room.id,
            messageID: newMessageID,
            pairs: pairs
        ), let newMessage = stagedMessageForOutbox(messageID: newMessageID) else {
            return
        }
        let oldMessage = stagedMessageForOutbox(messageID: oldMessageID)
        mediaStagingIDs.insert(newMessageID)
        mediaRestartTasks[oldMessageID] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.mediaRestartTasks[oldMessageID] = nil
                self.finishMediaStaging(newMessageID)
            }
            guard !Task.isCancelled else { return }
            await self.stageOutgoingImageOutbox(message: newMessage, pairs: pairs)
            guard self.canContinuePendingMedia(newMessageID) else { return }
            guard case .uploadImages(_, _, let preservedPairs) = await self.outgoingOutboxUseCase.retryPayload(messageID: newMessageID, room: room) else {
                self.setPendingImageUploadState(.failed, for: newMessageID)
                return
            }
            guard self.canContinuePendingMedia(newMessageID) else { return }
            if let oldMessage, await self.outgoingOutboxUseCase.deleteLocalFailedMessage(oldMessage) {
                self.mediaStagingIDs.remove(newMessageID)
                self.performLocalFailedMessageDelete(newMessage, canceling: true)
                await self.restorePublishedMedia(roomID: room.id, messageID: oldMessageID)
                return
            }
            await MainActor.run {
                guard self.canContinuePendingMedia(newMessageID), self.canSendInRoom else { return }
                self.pendingMediaUploadStore.completeImageUpload(for: oldMessageID)
                self.removeMessageFromWindow(messageID: oldMessageID)
                _ = self.stagePendingImageMessage(room: room, roomID: room.id, messageID: newMessageID, pairs: preservedPairs)
                guard !self.mediaSessionStopped else {
                    self.setPendingImageUploadState(.failed, for: newMessageID)
                    return
                }
                self.schedulePendingImageUpload(
                    roomID: room.id,
                    messageID: newMessageID,
                    pairs: preservedPairs
                )
            }
        }
    }

    @MainActor
    private func restartVideoUploadWithNewIdentity(
        roomID: String,
        oldMessageID: String,
        prepared: PreparedVideo
    ) {
        guard mediaRestartTasks[oldMessageID] == nil else { return }
        let newMessageID = UUID().uuidString
        guard stagePendingVideoMessage(
            roomID: roomID,
            messageID: newMessageID,
            prepared: prepared
        ), let newMessage = stagedMessageForOutbox(messageID: newMessageID) else {
            return
        }
        let oldMessage = stagedMessageForOutbox(messageID: oldMessageID)
        mediaStagingIDs.insert(newMessageID)
        mediaRestartTasks[oldMessageID] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.mediaRestartTasks[oldMessageID] = nil
                self.finishMediaStaging(newMessageID)
            }
            guard !Task.isCancelled else { return }
            await self.stageOutgoingVideoOutbox(message: newMessage, prepared: prepared)
            guard self.canContinuePendingMedia(newMessageID) else { return }
            guard let room = self.room,
                  case .uploadVideo(_, _, let preservedVideo) = await self.outgoingOutboxUseCase.retryPayload(messageID: newMessageID, room: room) else {
                self.setPendingVideoUploadState(.failed, for: newMessageID)
                return
            }
            guard self.canContinuePendingMedia(newMessageID) else { return }
            if let oldMessage, await self.outgoingOutboxUseCase.deleteLocalFailedMessage(oldMessage) {
                self.mediaStagingIDs.remove(newMessageID)
                self.performLocalFailedMessageDelete(newMessage, canceling: true)
                await self.restorePublishedMedia(roomID: roomID, messageID: oldMessageID)
                return
            }
            await MainActor.run {
                guard self.canContinuePendingMedia(newMessageID), self.canSendInRoom else { return }
                self.pendingMediaUploadStore.completeVideoUpload(for: oldMessageID)
                self.removeMessageFromWindow(messageID: oldMessageID)
                _ = self.stagePendingVideoMessage(roomID: roomID, messageID: newMessageID, prepared: preservedVideo)
                guard !self.mediaSessionStopped else {
                    self.setPendingVideoUploadState(.failed, for: newMessageID)
                    return
                }
                self.schedulePendingVideoUpload(
                    roomID: roomID,
                    messageID: newMessageID,
                    prepared: preservedVideo
                )
            }
        }
    }

    @MainActor
    func finishMediaStaging(_ messageID: String) {
        mediaStagingIDs.remove(messageID)
        guard !mediaSessionInvalidated, !mediaSessionStopped else { return }
        reconfigureMessageItem(messageID: messageID)
    }

    private func pendingRecoveryState(for messageID: String) -> ChatMessageCell.MediaUploadRecoveryState? {
        if mediaStagingIDs.contains(messageID) { return .preparing }
        if pendingMediaUploadStore.isServerReady(messageID) || mediaSelectionTasks[messageID] != nil { return .confirming }
        let owner = otherMediaOwner?(messageID) ?? self
        guard let state = owner.pendingMediaUploadStore.uploadState(for: messageID) else {
            guard let message = messageWindowStore.message(for: messageID), message.isFailed,
                  !message.attachments.isEmpty else { return nil }
            return .failed
        }
        switch state {
        case .waitingForTurn:
            return .waiting(messageWindowStore.message(for: messageID)?.attachments.count ?? 0)
        case .uploading(let fraction):
            return .uploading(fraction)
        case .waitingForSlot, .queued, .processing:
            return .processing
        case .failed, .expired:
            return .failed
        }
    }

    @MainActor
    private func updateVisibleRecoveryIfPossible(messageID: String) -> Bool {
        let snapshot = dataSource.snapshot()
        guard let itemIndex = snapshot.itemIdentifiers.firstIndex(where: { item in
            if case let .message(message) = item { return message.ID == messageID }
            return false
        }) else { return false }

        let indexPath = IndexPath(item: itemIndex, section: 0)
        guard let cell = chatMessageCollectionView.cellForItem(at: indexPath) as? ChatMessageCell else {
            return false
        }

        if let state = pendingRecoveryState(for: messageID) {
            cell.applyMediaUploadRecoveryState(state)
        } else {
            cell.applyMediaUploadRecoveryState(.none)
        }
        return true
    }

    @MainActor
    func reconfigureMessageItem(messageID: String) {
        reconfigureMessageItems(messageIDs: [messageID])
    }

    @MainActor
    private func reconfigureMessageItems(messageIDs: Set<String>) {
        var snapshot = dataSource.snapshot()
        let targets = snapshot.itemIdentifiers.filter { item in
            guard case let .message(message) = item else { return false }
            return messageIDs.contains(message.ID)
        }
        guard !targets.isEmpty else { return }
        snapshot.reconfigureItems(targets)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    @MainActor
    func removeMessageFromWindow(messageID: String) {
        let mutation = messageWindowStore.removeMessage(id: messageID)
        applyWindowSnapshot(mutation.items, animatingDifferences: true)
    }
    
    //MARK: Diffable Data Source
    private func configureDataSource() {
        dataSource = UICollectionViewDiffableDataSource<Section, Item>(collectionView: chatMessageCollectionView) { [unowned self] collectionView, indexPath, item in
            switch item {
            case .message(let message):
                let latestMessage = self.messageWindowStore.message(for: message.ID) ?? message
                if latestMessage.messageType == .roomRoleEvent,
                   let payload = latestMessage.roleEvent {
                    let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: RoomRoleEventCollectionViewCell.reuseIdentifier,
                        for: indexPath
                    ) as! RoomRoleEventCollectionViewCell
                    cell.configure(with: payload)
                    return cell
                }

                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ChatMessageCell.reuseIdentifier, for: indexPath) as! ChatMessageCell
                
                // 메시지 최신 상태 반영
                if latestMessage.isLookbookShareMessage {
                    cell.configureWithLookbookShare(with: latestMessage, avatarLoader: { [weak self] path in
                        guard let self else { return nil }
                        return try await self.avatarImage(for: path)
                    })
                } else if latestMessage.hasDisplayableAttachments {
                    let canUseCache = !self.mediaReconnect.requiresCheck(latestMessage)
                    cell.configureWithImage(with: latestMessage, canPlayVideo: self.canPlayRoomVideo, cachedImage: { [weak self] resource in
                        guard canUseCache else { return nil }
                        return self?.attachmentImageLoader.cachedMemoryImageImmediately(for: resource)
                    }, avatarLoader: { [weak self] path in
                        guard let self else { return nil }
                        return try await self.avatarImage(for: path)
                    })
                } else {
                    cell.configureWithMessage(with: latestMessage, avatarLoader: { [weak self] path in
                        guard let self else { return nil }
                        return try await self.avatarImage(for: path)
                    })
                }
                if let state = self.pendingRecoveryState(for: latestMessage.ID) {
                    cell.applyMediaUploadRecoveryState(state)
                } else {
                    cell.applyMediaUploadRecoveryState(.none)
                }
                
                cell.commands = ChatMessageCellCommands(
                    openMedia: { [weak self] messageID, attachmentIndex in
                        self?.openMedia(messageID: messageID, attachmentIndex: attachmentIndex)
                    },
                    openSenderProfile: { [weak self] messageID in
                        guard self?.isParticipantPreviewMode == false else { return }
                        self?.openSenderProfile(messageID: messageID)
                    },
                    retryUpload: { [weak self] messageID in
                        guard let self else { return }
                        guard self.isParticipantPreviewMode == false else { return }
                        Task { @MainActor in
                            self.retryPendingMediaUpload(for: messageID)
                        }
                    },
                    deleteUpload: { [weak self] messageID in
                        guard let self else { return }
                        guard self.isParticipantPreviewMode == false else { return }
                        Task { @MainActor in
                            self.deletePendingMediaUpload(for: messageID)
                        }
                    },
                    openLookbookShare: { [weak self] sharedContent in
                        guard self?.isParticipantPreviewMode == false else { return }
                        self?.handleLookbookShareCardTap(sharedContent)
                    }
                )
                
                let keyword = (self.chatRoomViewModel.isHighlightedMessage(id: latestMessage.ID) == true)
                    ? self.chatRoomViewModel.currentSearchKeyword
                    : nil
                cell.highlightKeyword(keyword)
                // 동일 크기의 경로 교체도 다음 배치 시점에 수요에 반영한다.
                self.scheduleMediaViewportUpdate()
                
                return cell
            case .dateSeparator(let date, _):
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: DateSeperatorCell.reuseIdentifier, for: indexPath) as! DateSeperatorCell
                
                let dateText = self.formatDateToDayString(date)
                cell.configureWithDate(dateText)
                
                return cell
                
            case .readMarker:
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: readMarkCollectionViewCell.reuseIdentifier, for: indexPath) as! readMarkCollectionViewCell
                
                cell.configure()
                return cell
            }
        }
        
        chatMessageCollectionView.setCollectionViewDataSource(dataSource)
        chatMessageCollectionView.prefetchDataSource = nil
        if chatMessageCollectionView.backgroundView == nil {
            let container = UIView()
            container.addSubview(centeredStatusLabel)
            NSLayoutConstraint.activate([
                centeredStatusLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                centeredStatusLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                centeredStatusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
                centeredStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24)
            ])
            chatMessageCollectionView.backgroundView = container
            chatMessageCollectionView.backgroundView?.isHidden = true
        }
        applyWindowSnapshot([], animatingDifferences: false)
    }
    
    // MARK: - Diffable animation heuristics
    private func shouldAnimateDifferences(for updateType: MessageUpdateType, newItemCount: Int) -> Bool {
        switch updateType {
        case .newer:
            // 사용자가 거의 바닥(최근 메시지 근처)에 있고, 새 항목이 소량일 때만 애니메이션
            return newItemCount > 0 && newItemCount <= 20 && isNearBottom()
        case .older, .reload, .initial:
            return false
        }
    }
    
    private func isNearBottom(threshold: CGFloat = 120) -> Bool {
        let contentHeight = chatMessageCollectionView.contentSize.height
        let visibleMaxY = chatMessageCollectionView.contentOffset.y + chatMessageCollectionView.bounds.height
        return (contentHeight - visibleMaxY) <= threshold
    }
    
    @MainActor
    func addMessages(
        _ messages: [ChatMessage],
        updateType: MessageUpdateType = .initial,
        completion: (() -> Void)? = nil
    ) {
        guard !messages.isEmpty else {
            completion?()
            return
        }
        let windowSize = 300

        // 페이지를 추가하기 직전 보이는 메시지와 화면 내 위치를 유지한다.
        let anchor: (id: String, offset: CGFloat)? = updateType == .older
            ? chatMessageCollectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath in
                guard let item = dataSource.itemIdentifier(for: indexPath),
                      let id = item.messageID,
                      let attributes = chatMessageCollectionView.layoutAttributesForItem(at: indexPath) else { return nil }
                return (id: id, offset: attributes.frame.minY - chatMessageCollectionView.contentOffset.y)
            }.first
            : nil

        let mutation = messageWindowStore.apply(
            messages: messages,
            updateType: updateType,
            isUserInCurrentRoom: isUserInCurrentRoom,
            windowSize: windowSize
        )

        for replacement in mutation.replacements {
            mediaUploadUseCase.cleanupReplacedLocalPreviewFiles(
                previous: replacement.previous,
                next: replacement.next
            )
        }

        if updateType != .reload {
            scheduleProfileCacheRefresh(for: messages)
        }

        guard mutation.hasSnapshotChanges else {
            completion?()
            return
        }

        let animate = shouldAnimateDifferences(
            for: updateType,
            newItemCount: mutation.insertedItems.count
        )
        applyWindowSnapshot(
            mutation.items,
            reconfiguring: mutation.reconfiguredItems,
            animatingDifferences: animate,
            completion: { [weak self] in
                if let self, let anchor,
                   let item = self.dataSource.snapshot().itemIdentifiers.first(where: { $0.messageID == anchor.id }),
                   let indexPath = self.dataSource.indexPath(for: item) {
                    self.chatMessageCollectionView.layoutIfNeeded()
                    if let attributes = self.chatMessageCollectionView.layoutAttributesForItem(at: indexPath) {
                        self.chatMessageCollectionView.setContentOffset(
                            CGPoint(x: self.chatMessageCollectionView.contentOffset.x, y: attributes.frame.minY - anchor.offset),
                            animated: false
                        )
                    }
                }
                completion?()
            }
        )
    }

    private func applyWindowSnapshot(
        _ items: [Item],
        reconfiguring reconfiguredItems: [Item] = [],
        animatingDifferences: Bool,
        completion: (() -> Void)? = nil
    ) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.main])
        snapshot.appendItems(items, toSection: .main)

        let visibleReconfiguredItems = reconfiguredItems.filter { items.contains($0) }
        if !visibleReconfiguredItems.isEmpty {
            snapshot.reconfigureItems(visibleReconfiguredItems)
        }

        dataSource.apply(
            snapshot,
            animatingDifferences: animatingDifferences,
            completion: { [weak self] in
                self?.scheduleMediaViewportUpdate()
                self?.scheduleMediaExpiryTimer()
                completion?()
            }
        )
    }

    @MainActor
    private func scheduleMediaExpiryTimer() {
        mediaExpiryTimer?.invalidate()
        mediaExpiryTimer = nil
        guard viewIfLoaded?.window != nil else { return }
        let now = Date()
        let messages = messageWindowStore.visibleMessages
        let mediaExpiries = messages.flatMap { message -> [Date] in
            var dates: [Date] = []
            if !message.attachments.isEmpty, let expiry = message.mediaExpiresAt { dates.append(expiry) }
            if (message.replyPreview?.attachmentsCount ?? 0) > 0,
               let expiry = message.replyPreview?.mediaExpiresAt { dates.append(expiry) }
            return dates
        }
        let expiredIDs = Set(messages.compactMap { message -> String? in
            let ownMediaExpired = !message.attachments.isEmpty &&
                (message.mediaExpiresAt.map { $0 <= now } ?? false)
            let replyAttachmentCount = message.replyPreview?.attachmentsCount ?? 0
            let replyMediaExpired = replyAttachmentCount > 0 &&
                (message.replyPreview?.mediaExpiresAt.map { $0 <= now } ?? false)
            return ownMediaExpired || replyMediaExpired ? message.ID : nil
        })
        if !expiredIDs.isEmpty {
            reconfigureMessageItems(messageIDs: expiredIDs)
            scheduleMediaViewportUpdate()
            let latestExpiredMillis = mediaExpiries
                .filter { $0 <= now }
                .map { Int64(($0.timeIntervalSince1970 * 1_000).rounded(.down)) }
                .max() ?? 0
            if latestExpiredMillis > lastPrunedMediaExpiryMillis {
                lastPrunedMediaExpiryMillis = latestExpiredMillis
                let attachmentImageLoader = attachmentImageLoader
                Task { await attachmentImageLoader.pruneExpiredCacheEntries(at: now) }
            }
        }
        guard let nextExpiry = mediaExpiries.filter({ $0 > now }).min() else { return }
        mediaExpiryTimer = Timer.scheduledTimer(withTimeInterval: max(0.01, nextExpiry.timeIntervalSince(now)), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleMediaExpiryTimer() }
        }
        if let mediaExpiryTimer { RunLoop.main.add(mediaExpiryTimer, forMode: .common) }
    }
    
    // 캐시된 포맷터
    private lazy var dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy년 M월 d일 EEEE"
        return f
    }()
    private func formatDateToDayString(_ date: Date) -> String {
        return dayFormatter.string(from: date)
    }
    
    //MARK: Tap Gesture
    @MainActor
    @objc private func handleTapGesture() {
        
        if settingPanelVC != nil { return }
        view.endEditing(true)
        
        if !self.attachmentView.isHidden {
            chatUIView.attachmentButton.setImage(UIImage(systemName: "plus"), for: .normal)
            self.attachmentView.isHidden = true
            self.attachmentView.alpha = 0
            
            self.chatUIViewBottomConstraint?.constant = -10
            
            UIView.animate(withDuration: 0.25) {
                self.view.layoutIfNeeded()
            }
        }
        
    }
    
    //MARK: 키보드 관련
    private func bindKeyboardPublisher() {
        NotificationCenter.default.publisher(for: UIApplication.keyboardWillShowNotification)
            .sink { [weak self] notification in
                guard let self = self else { return }
                self.keyboardWillShow(notification)
            }
            .store(in: &cancellables)
        
        NotificationCenter.default.publisher(for: UIApplication.keyboardWillHideNotification)
            .sink { [weak self] notification in
                guard let self = self else { return }
                self.keyboardWillHide(notification)
            }
            .store(in: &cancellables)
    }
    
    @objc private func keyboardWillShow(_ sender: Notification) {
        guard let animationDuration = sender.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double else { return }
        
        // Hide attachment view if visible
        if !self.attachmentView.isHidden {
            self.attachmentView.isHidden = true
            self.chatUIView.attachmentButton.setImage(UIImage(systemName: "plus"), for: .normal)
            self.chatUIViewBottomConstraint?.constant = 0
        }
        UIView.animate(withDuration: animationDuration) {
            self.view.layoutIfNeeded()
        }
    }
    
    @objc private func keyboardWillHide(_ sender: Notification) {
        guard let animationDuration = sender.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double else { return }
        
        UIView.animate(withDuration: animationDuration) {
            self.view.layoutIfNeeded()
        }
    }
    
    //MARK: 기타
    private func showAlert(error: RoomCreationError) {
        var title: String
        var message: String
        
        switch error {
        case .saveFailed:
            title = "저장 실패"
            message = "채팅방 정보 저장에 실패했습니다. 다시 시도해주세요."
        case .imageUploadFailed:
            title = "이미지 업로드 실패"
            message = "방 이미지 업로드에 실패했습니다. 다시 시도해주세요."
        default:
            title = "오류"
            message = "알 수 없는 오류가 발생했습니다."
        }
        
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "확인", style: .default) { [weak self] _ in
            guard let self = self else { return }
            guard let nav = self.navigationController, nav.viewControllers.count > 1 else {
                if self.presentingViewController != nil {
                    self.dismiss(animated: true)
                }
                return
            }
            nav.popViewController(animated: true)
        })
        present(alert, animated: true)
    }
    
    // MARK: 이미지 뷰어 관련
    // 이미지 뷰어 오픈 시 원본 프리패치 task
    private func avatarImage(for path: String) async throws -> UIImage? {
        guard !path.isEmpty else { return nil }

        if let cached = await avatarImageManager.cachedAvatar(for: path) {
            return cached
        }

        return try await avatarImageManager.loadAvatar(
            for: path,
            maxBytes: 3 * 1024 * 1024
        )
    }

    @MainActor
    private func handleLookbookShareCardTap(_ sharedContent: LookbookSharedContent) {
        guard isParticipantPreviewMode == false else { return }
        guard let router else { return }
        router.openLookbookSharedContent(from: self, sharedContent: sharedContent)
    }

    @MainActor
    private func openMedia(messageID: String, attachmentIndex: Int) {
        guard !mediaSessionInvalidated, roomAccessPresentation != .closed,
              let currentMessage = messageForCommand(messageID: messageID), !currentMessage.isDeleted else { return }
        let attachments = currentMessage.displayableAttachments
        guard attachmentIndex >= 0, attachmentIndex < attachments.count else { return }
        if let expiry = currentMessage.mediaExpiresAt, expiry <= Date() {
            reconfigureMessageItems(messageIDs: [messageID])
            return
        }
        let attachment = attachments[attachmentIndex]
        if attachment.type == .video && !canPlayRoomVideo {
            AlertManager.showAlertNoHandler(
                title: "영상 재생",
                message: isMembershipRemovedByModeration ? "재입장이 제한된 채팅방입니다" : "채팅방에 참여하면 영상을 볼 수 있어요.",
                viewController: self
            )
            return
        }
        if mediaReconnect.requiresCheck(currentMessage) {
            guard mediaReconnect.phase != .offline else { return }
            verifyNewMediaIfNeeded()
        }
        if let id = attachment.attachmentID,
           mediaReconnect.deferSelection(.init(messageID: messageID, attachmentID: id)) { return }
        guard mediaReconnect.phase != .checking, mediaReconnect.phase != .unavailable,
              mediaReconnect.phase != .ended else { return }

        if attachment.type == .video {
            let path = attachment.originalResourcePath
            guard !path.isEmpty, let router else { return }
            let resource = ChatVideoPlaybackResource(roomID: currentMessage.roomID, messageID: messageID,
                attachmentID: attachment.attachmentID, path: path,
                generation: attachment.generationOriginal, mediaExpiresAt: currentMessage.mediaExpiresAt)
            router.showVideoPlayer(from: self, messageID: messageID, path: path, resource: resource)
        } else {
            presentImageViewer(messageID: messageID, tappedIndex: attachmentIndex)
        }
    }

    @MainActor
    func pauseForNetworkLoss() {
        guard !mediaSessionInvalidated else { return }
        mediaReconnectTask?.cancel()
        mediaReconnect.offline()
        stopRoomMessageStream()
        chatRoomViewModel.invalidateMessagePages()
        mediaRestoreTask?.cancel()
        didRestoreMediaOutbox = false
        stopMediaSelectionSession(reason: "network_lost", markFailed: false)
        pendingMediaUploadStore.removeAll()
        updatePresentedMediaAccess()
    }

    @MainActor
    func beginMediaReconnection() {
        guard !mediaSessionInvalidated else { return }
        mediaSessionStopped = true
        mediaReconnectTask?.cancel()
        mediaReconnect.begin()
        mediaViewport.suspend()
        roomAccessTask?.cancel()
        roomAccessTask = nil
        updatePresentedMediaAccess()
    }

    @MainActor
    func mediaReconnectionFailed() {
        mediaReconnect.failed(mediaReconnect.generation)
        updatePresentedMediaAccess()
    }

    var canOpenMedia: Bool { mediaReconnect.phase == .ready || mediaReconnect.phase == .offline }
    var canPlayRoomVideo: Bool {
        room != nil && !mediaSessionInvalidated && !isParticipantPreviewMode && !isMembershipRemovedByModeration
    }

    func cancelRoomUploads() -> [Task<Void, Never>] {
        let wasStopped = mediaSessionStopped
        mediaRestoreTask?.cancel()
        didRestoreMediaOutbox = false
        retryRestoreWhenFinished = false
        convertImagesTask?.cancel()
        convertVideosTask?.cancel()
        stopMediaSelectionSession(reason: "room_exit", markFailed: false)
        mediaSessionStopped = wasStopped
        var tasks = interruptedMediaTasks
        interruptedMediaTasks.removeAll()
        tasks.append(contentsOf: mediaSelectionTasks.values)
        tasks.append(contentsOf: mediaRetryTasks.values)
        tasks.append(contentsOf: mediaRestartTasks.values)
        if let mediaRestoreTask { tasks.append(mediaRestoreTask) }
        tasks.forEach { $0.cancel() }
        let ids = pendingMediaUploadStore.activeMessageIDs
        pendingMediaUploadStore.removeAll()
        if isViewLoaded, dataSource != nil {
            for id in ids where stagedMessageForOutbox(messageID: id)?.seq == 0 {
                removeMessageFromWindow(messageID: id)
            }
        }
        return tasks
    }

    func stopRoomVideos() {
        if let selection = mediaReconnect.pending,
           let message = messageForCommand(messageID: selection.messageID),
           message.attachments.contains(where: { $0.attachmentID == selection.attachmentID && $0.type == .video }) {
            mediaReconnect.discardPendingSelection()
        }
        (presentedViewController as? ChatVideoPlayerViewController)?.stopForRoomExit()
        (presentedViewController as? MediaGalleryViewController)?.stopRoomVideos()
        refreshVideoPreviews()
    }

    private func refreshVideoPreviews() {
        guard isViewLoaded, dataSource != nil else { return }
        let ids = Set(messageWindowStore.visibleMessages.filter { message in
            message.attachments.contains { $0.type == .video }
        }.map(\.ID))
        if !ids.isEmpty { reconfigureMessageItems(messageIDs: ids) }
    }
    var canSendInRoom: Bool {
        !mediaSessionStopped && !mediaSessionInvalidated && !isParticipantPreviewMode &&
            (!DeviceSessionClient.isEnabled || LoginManager.shared.activeSessionVersion != nil)
    }

    private func updatePresentedMediaAccess() {
        if isViewLoaded { chatUIView.isUserInteractionEnabled = canSendInRoom }
        (presentedViewController as? ChatRoomMediaAccessControlling)?.setRoomMediaAccess(canOpenMedia)
        settingPanelVC?.updateMediaAccess()
    }

    @MainActor
    func verifyNewMediaIfNeeded() {
        guard mediaReconnect.phase == .ready,
              messageWindowStore.visibleMessages.contains(where: { mediaReconnect.requiresCheck($0) }) else { return }
        mediaReconnect.begin(preservingConfirmed: true)
        updatePresentedMediaAccess()
        recoverMediaAfterReconnect()
    }

    @MainActor
    private func recoverMediaAfterReconnect() {
        guard let room, mediaReconnect.phase != .ended, mediaReconnectTask?.isCancelled != false else { return }
        if mediaReconnect.phase == .unavailable { mediaReconnect.begin() }
        let id = mediaReconnect.generation
        mediaReconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.mediaReconnect.generation == id { self.mediaReconnectTask = nil }
            }
            do {
                let access = try await chatRoomViewModel.loadMyRoomAccess()
                try Task.checkCancellation()
                guard mediaReconnect.generation == id, !mediaSessionInvalidated else { return }
                roomAccessTask?.cancel()
                roomAccessTask = nil
                roomAccessGeneration += 1
                if !chatRoomViewModel.isCurrentUserParticipant {
                    chatRoomViewModel.confirmRoomAccess(access)
                    if access == .member {
                        isMembershipRemovedByModeration = false
                        roomAccessPresentation = .joinable
                        decideJoinUI()
                        refreshVideoPreviews()
                    }
                }
                if access == .closed {
                    roomAccessPresentation = .closed
                    mediaReconnect.end()
                    updatePresentedMediaAccess()
                    presentedViewController?.dismiss(animated: true)
                    if chatRoomViewModel.isCurrentUserParticipant { chatRoomViewModel.handleCurrentUserMembershipRemoved() }
                    decideJoinUI()
                    return
                }
                if access != .member {
                    if chatRoomViewModel.isCurrentUserParticipant {
                        chatRoomViewModel.handleCurrentUserMembershipRemoved()
                        chatRoomViewModel.handleRoomWillDisappear()
                    }
                    try await chatRoomViewModel.waitForRoomExitCleanup()
                    guard mediaReconnect.generation == id, !chatRoomViewModel.isCurrentUserParticipant else { return }
                    roomAccessPresentation = access == .banned ? .banned : .joinable
                    isMembershipRemovedByModeration = access == .banned
                    isUserInCurrentRoom = false
                    if isViewLoaded, settingPanelVC != nil {
                        (presentedViewController as? MediaGalleryViewController)?.dismiss(animated: false)
                        dismissSettingPanel()
                    }
                    decideJoinUI()
                }
                let deleted = try await chatRoomViewModel.reconcileDeletedMessages()
                try Task.checkCancellation()
                try await applyDeletionReconciliation(deleted)
                if let panel = settingPanelVC, access == .member {
                    try await chatRoomViewModel.refreshGalleryMedia(panel.galleryMedia) { previous, current in
                        guard self.mediaReconnect.generation == id, !Task.isCancelled else { throw CancellationError() }
                        panel.updateGalleryItems(previous: previous, current: current)
                    }
                }
                while true {
                    try Task.checkCancellation()
                    guard mediaReconnect.generation == id, !mediaSessionInvalidated, self.room?.id == room.id else { return }
                    let candidates = messageWindowStore.visibleMessages.filter { self.mediaReconnect.requiresCheck($0) }
                    if candidates.isEmpty { break }
                    try await chatRoomViewModel.refreshMediaMessages(candidates) { previous, message in
                        guard self.mediaReconnect.generation == id, !Task.isCancelled else { return }
                        self.mediaReconnect.confirm(message)
                        _ = self.messageWindowStore.updateMessage(id: message.ID) { $0 = message }
                        if !ChatMediaReconnectState.sameMedia(previous, message) {
                            self.router?.reconcilePresentedMedia(from: self, message: message)
                        }
                        self.reconfigureMessageItem(messageID: message.ID)
                    }
                }
                let selection = mediaReconnect.finish(id)
                mediaViewport.resume()
                scheduleMediaViewportUpdate()
                resumeRoomAfterMediaCheck()
                updatePresentedMediaAccess()
                if messageWindowStore.visibleMessages.isEmpty, viewIfLoaded?.window != nil {
                    setupInitialMessages()
                } else if access == .member, realtimeSubscription == nil, viewIfLoaded?.window != nil {
                    startRoomMessageStream(for: room.id)
                    // 오프라인 진입 시 방 목록의 최신 순번이 저장된 대화보다 앞설 수 있다.
                    if chatRoomViewModel.liveMode == .catchingUp {
                        let lastConfirmedID = messageWindowStore.visibleMessages.last(where: { $0.seq > 0 })?.ID
                        Task { @MainActor [weak self] in
                            guard let self, self.mediaReconnect.generation == id, self.mediaReconnect.phase == .ready else { return }
                            await self.loadNewerMessagesIfNeeded(after: lastConfirmedID)
                        }
                    }
                }
                guard let selection, !Task.isCancelled, mediaReconnect.generation == id,
                      viewIfLoaded?.window != nil, presentedViewController == nil,
                      let latest = messageWindowStore.message(for: selection.messageID), !mediaReconnect.requiresCheck(latest),
                      let index = selection.confirmedIndex(in: latest) else { return }
                openMedia(messageID: selection.messageID, attachmentIndex: index)
            } catch {
                guard !Task.isCancelled, mediaReconnect.generation == id else { return }
                mediaReconnect.failed(id)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, mediaReconnect.generation == id else { return }
                mediaReconnectTask = nil
                recoverMediaAfterReconnect()
            }
        }
    }

    @MainActor
    private func openSenderProfile(messageID: String) {
        guard isParticipantPreviewMode == false else { return }
        guard let currentMessage = messageForCommand(messageID: messageID) else { return }
        let senderUID = currentMessage.senderUID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !senderUID.isEmpty else { return }

        router?.showUserProfile(
            from: self,
            userID: senderUID,
            nickname: currentMessage.senderNickname,
            avatarPath: currentMessage.senderAvatarPath
        )
    }

    @MainActor
    private func messageForCommand(messageID: String) -> ChatMessage? {
        if let message = messageWindowStore.message(for: messageID) {
            return message
        }

        return dataSource.snapshot().itemIdentifiers.compactMap { item in
            guard case .message(let message) = item, message.ID == messageID else {
                return nil
            }
            return message
        }.first
    }

    @MainActor
    private func visibleChatMessageCell(messageID: String) -> ChatMessageCell? {
        chatMessageCollectionView.visibleCells.compactMap { cell in
            guard let cell = cell as? ChatMessageCell,
                  cell.representedMessageID == messageID else {
                return nil
            }
            return cell
        }.first
    }

    @MainActor
    private func presentImageViewer(messageID: String, tappedIndex: Int) {
        guard let latestMessage = messageForCommand(messageID: messageID) else { return }
        let displayableAttachments = latestMessage.displayableAttachments
        guard tappedIndex >= 0, tappedIndex < displayableAttachments.count else { return }
        let tappedAttachment = displayableAttachments[tappedIndex]
        guard tappedAttachment.type == .image else { return }

        let imageEntries: [(mediaIndex: Int, attachment: Attachment)] = displayableAttachments.enumerated().compactMap { offset, attachment in
            guard attachment.type == .image else { return nil }
            return (offset, attachment)
        }
        guard !imageEntries.isEmpty else { return }

        let start = imageEntries.firstIndex { $0.mediaIndex == tappedIndex } ?? 0

        let previewImages = visibleChatMessageCell(messageID: messageID)?.currentPreviewImages() ?? []
        let pages: [SimpleImageViewerVC.ProgressivePage] = imageEntries.map { entry in
            let att = entry.attachment
            let thumbImage: UIImage?
            if entry.mediaIndex >= 0, entry.mediaIndex < previewImages.count {
                thumbImage = previewImages[entry.mediaIndex]
            } else {
                thumbImage = nil
            }

            let thumbnailPath: String?
            if !att.thumbResourcePath.isEmpty {
                thumbnailPath = att.thumbResourcePath
            } else if !att.originalResourcePath.isEmpty {
                thumbnailPath = att.originalResourcePath
            } else {
                thumbnailPath = nil
            }

            let originalPath = att.originalResourcePath.isEmpty ? nil : att.originalResourcePath
            return SimpleImageViewerVC.ProgressivePage(
                thumbnailImage: thumbImage,
                thumbnailPath: thumbnailPath,
                originalPath: originalPath,
                isAnimated: att.isAnimatedGIF,
                attachmentPosition: entry.mediaIndex,
                attachmentID: att.attachmentID,
                generationThumb: att.generationThumb,
                generationOriginal: att.generationOriginal,
                mediaExpiresAt: latestMessage.mediaExpiresAt
            )
        }
        guard !pages.isEmpty else { return }

        let cacheResourceForPath: (String) -> ChatMediaCacheResource? = { path in
            for entry in imageEntries {
                let attachment = entry.attachment
                if path == attachment.thumbResourcePath {
                    return .attachment(
                        path: path,
                        generation: attachment.generationThumb,
                        mediaExpiresAt: latestMessage.mediaExpiresAt
                    )
                }
                if path == attachment.originalResourcePath {
                    return .attachment(
                        path: path,
                        generation: attachment.generationOriginal,
                        mediaExpiresAt: latestMessage.mediaExpiresAt
                    )
                }
            }
            return nil
        }

        router?.showImageViewer(
            from: self,
            messageID: messageID,
            canReport: chatRoomViewModel.messageActionPolicy(for: latestMessage).canReport,
            pages: pages,
            startIndex: start,
            cachedImageProvider: { [weak self] path in
                guard let self, let resource = cacheResourceForPath(path) else { return nil }
                return await self.attachmentImageLoader.cachedImage(for: resource)
            },
            loadImageProvider: { [weak self] path, maxBytes in
                guard let self, let resource = cacheResourceForPath(path) else { return nil }
                return try? await self.attachmentImageLoader.loadImage(for: resource, maxBytes: maxBytes)
            },
            loadImageDataProvider: { [weak self] path, maxBytes in
                guard let self, let resource = cacheResourceForPath(path) else { return nil }
                return try? await self.attachmentImageLoader.loadImageData(for: resource, maxBytes: maxBytes)
            }
        )

    }
    
    
}

private extension ChatViewController {
    @MainActor
    func setupCustomNavigationBar() {
        self.view.addSubview(customNavigationBar)
        NSLayoutConstraint.activate([
            customNavigationBar.topAnchor.constraint(equalTo: self.view.topAnchor),
            customNavigationBar.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            customNavigationBar.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
        ])
        
        guard let room = self.room else { return }
        customNavigationBar.configureForChatRoom(
            roomTitle: room.roomName,
            participantCount: room.memberCount,
            target: self,
            onBack: #selector(backButtonTapped),
            onSearch: #selector(searchButtonTapped),
            onSetting: #selector(settingButtonTapped)
        )
    }
}

extension ChatViewController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateAvatarViewport()
        guard scrollView === chatMessageCollectionView else { return }
        recordMediaScrollPrediction(scrollView)
        updateMediaViewport()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === chatMessageCollectionView else { return }
        resetMediaScrollPrediction()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard scrollView === chatMessageCollectionView else { return }
        mediaViewportTargetY = targetContentOffset.pointee.y + scrollView.adjustedContentInset.top
        updateMediaViewport()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === chatMessageCollectionView else { return }
        resetMediaScrollPrediction()
        triggerShakeIfNeeded()
        reportVisibleReadFrontier()
        updateMediaViewport()
    }
    
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === chatMessageCollectionView else { return }
        resetMediaScrollPrediction()
        triggerShakeIfNeeded()
        reportVisibleReadFrontier()
        updateMediaViewport()
    }
    
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === chatMessageCollectionView else { return }
        if !decelerate {
            resetMediaScrollPrediction()
            triggerShakeIfNeeded()
            reportVisibleReadFrontier()
            updateMediaViewport()
        }
    }
    
    @MainActor
    private func triggerShakeIfNeeded() {
        guard let indexPath = scrollTargetIndex,
              let cell = chatMessageCollectionView.cellForItem(at: indexPath) as? ChatMessageCell else {
            return
        }
        cell.shakeHorizontally()
        scrollTargetIndex = nil  // 초기화
    }
}

extension ChatViewController: UICollectionViewDelegate {
    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard collectionView === chatMessageCollectionView,
              isParticipantPreviewMode == false,
              let room,
              chatRoomViewModel.isCurrentUserParticipant(in: room),
              let item = dataSource.itemIdentifier(for: indexPath),
              case let .message(message) = item else {
            return nil
        }

        let latestMessage = messageWindowStore.message(for: message.ID) ?? message
        let initialPolicy = chatRoomViewModel.messageActionPolicy(for: latestMessage)
        guard makeMessageContextMenu(message: latestMessage, policy: initialPolicy) != nil else {
            return nil
        }

        return UIContextMenuConfiguration(
            identifier: latestMessage.ID as NSString,
            previewProvider: nil
        ) { [weak self] _ in
            guard let self else { return nil }
            let refreshedMessage = self.messageWindowStore.message(for: latestMessage.ID) ?? latestMessage
            let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
                Task { @MainActor [weak self] in
                    guard let self else {
                        completion([])
                        return
                    }
                    let policy = (try? await self.chatRoomViewModel
                        .resolvedMessageActionPolicy(for: refreshedMessage))
                        ?? self.chatRoomViewModel.messageActionPolicy(for: refreshedMessage)
                    completion(self.makeMessageContextMenu(
                        message: refreshedMessage,
                        policy: policy
                    )?.children ?? [])
                }
            }
            return UIMenu(title: "", children: [deferred])
        }
    }

    func collectionView(_ collectionView: UICollectionView,
                        willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        scheduleMediaViewportUpdate()
        (cell as? ChatMessageCell)?.setAvatarVisible(true)
        guard mediaReconnect.phase == .ready || mediaReconnect.phase == .offline else { return }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        
        // ✅ Older 메시지 로드
        if indexPath.item < 5, chatRoomViewModel.hasMoreOlder, !chatRoomViewModel.isLoadingOlder {
            if let lastIndex = Self.lastTriggeredOlderIndex,
               abs(lastIndex - indexPath.item) < minTriggerDistance {
                return // 너무 가까운 위치에서 또 호출 → 무시
            }
            Self.lastTriggeredOlderIndex = indexPath.item
            
            let firstID = messageWindowStore.firstMessageID()
            Task {
                await loadOlderMessages(before: firstID)
            }
        }
        
        // ✅ Newer 메시지 로드
        if indexPath.item > itemCount - 5, chatRoomViewModel.hasMoreNewer, !chatRoomViewModel.isLoadingNewer {
            if let lastIndex = Self.lastTriggeredNewerIndex,
               abs(lastIndex - indexPath.item) < minTriggerDistance {
                return
            }
            Self.lastTriggeredNewerIndex = indexPath.item
            
            let lastID = messageWindowStore.lastMessageID()
            Task {
                await loadNewerMessagesIfNeeded(after: lastID)
            }
        }
    }

}

//MARK: seq 업데이트 헬퍼
extension ChatViewController {
    private func flushLastReadSeq(trigger: String) {
        guard let room,
              chatRoomViewModel.isCurrentUserParticipant(in: room) else { return }
        Task {
            do {
                try await self.chatRoomViewModel.persistFinalLastReadSeqForCurrentUser()
            } catch {
                print("⚠️ \(trigger) lastReadSeq flush 실패: \(error)")
            }
        }
    }

    private func bindAppLifecycleForLastRead() {
        guard appLifecycleObservers.isEmpty else { return }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification,
            UIApplication.didBecomeActiveNotification
        ]

        for name in names {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if name == UIApplication.didBecomeActiveNotification {
                    Task { @MainActor [weak self] in
                        if let self, self.mediaViewportActive { self.mediaViewport.resume(); self.scheduleMediaViewportUpdate() }
                        self?.scheduleMediaExpiryTimer()
                        self?.refreshRoomAccessIfNeeded(force: true)
                        if !DeviceSessionClient.isEnabled, let self, self.mediaSessionStopped,
                           !self.mediaSessionInvalidated, self.viewIfLoaded?.window != nil {
                            self.mediaSessionStopped = false
                            if let room = self.room { await self.restoreMediaSession(room: room) }
                        }
                    }
                } else {
                    self?.flushLastReadSeq(trigger: name.rawValue)
                    if name == UIApplication.didEnterBackgroundNotification {
                        Task { @MainActor [weak self] in
                            self?.mediaViewport.suspend()
                            if DeviceSessionClient.isEnabled {
                                self?.pauseMediaForSessionCheck()
                            } else {
                                self?.stopMediaSelectionSession(reason: "app_background")
                            }
                        }
                    }
                }
            }
            appLifecycleObservers.append(observer)
        }
    }
}
