//
//  ChatRoomViewModel.swift
//  OutPick
//
//  Created by Codex on 2/11/26.
//

import Foundation
import Combine

@MainActor
final class ChatRoomViewModel {
    enum LiveMode: Equatable {
        case catchingUp
        case live
    }

    struct NewerMessagesResult {
        let messages: [ChatMessage]
    }

    enum IncomingMessageAction: Equatable {
        case persistOnly
        case append
    }

    private(set) var room: ChatRoom

    private let initialLoadUseCase: ChatInitialLoadUseCaseProtocol
    private let messageUseCase: ChatRoomMessageUseCaseProtocol
    private let realtimeUseCase: ChatRoomRealtimeUseCaseProtocol
    private let runtimeUseCase: ChatRoomRuntimeUseCaseProtocol
    let search: ChatSearchPresentationController
    private let lifecycleUseCase: ChatRoomLifecycleUseCaseProtocol
    private let currentUserProvider: CurrentUserProviding
    private let networkStatusProvider: NetworkStatusProviding?
    private let mediaRepository: FirebaseMessageRepositoryProtocol?
    private let mediaCleaner: ChatDeletionMediaCleaning?
    private let joinedRoomsStore: JoinedRoomsSessionStoring?
    private let roomReadStateStore: ChatRoomReadStateStore?
    private let userBlockVisibilityStore: any UserBlockVisibilityChecking
    private let blockUserUseCase: (any BlockUserUseCaseProtocol)?
    private let memberModerationUseCase: ChatRoomMemberModerationUseCaseProtocol?
    private let deletionSyncUseCase: ChatDeletionSyncUseCaseProtocol?
    private let roomRoleUseCase: ObserveChatRoomRoleUseCaseProtocol?
    let roomRoleSession: ChatRoomRoleSession?

    private(set) var isInitialLoading: Bool = true
    private(set) var isLoadingOlder: Bool = false
    private(set) var isLoadingNewer: Bool = false
    private(set) var hasMoreOlder: Bool = true
    private(set) var hasMoreNewer: Bool = true

    var highlightedMessageIDs: Set<String> { search.highlightedID.map { [$0] } ?? [] }
    var currentSearchKeyword: String? { search.keyword }

    private(set) var liveMode: LiveMode = .live
    private(set) var entryTailSeq: Int64 = 0
    private(set) var windowMaxSeq: Int64 = 0
    private(set) var initialReadBoundarySeq: Int64? = nil

    private var readStateStore = ChatReadStateStore()
    private(set) var unreadCatchUpState = ChatUnreadCatchUpState()
    private var lastReadFlushTask: Task<Void, Never>?
    private var olderRawCursor: String?
    private var newerRawCursor: String?
    private var pageGeneration: UInt64 = 0
    private var pageBoundaries: [ChatMessagePageDirection: Int64] = [:]
    private var pendingPageRequests: [ChatMessagePageDirection: ChatMessagePageRequest] = [:]
    private var activePageDirections: Set<ChatMessagePageDirection> = []
    private var pendingPageRetryDirections: Set<ChatMessagePageDirection> = []
    var pageRetryDirections: Set<ChatMessagePageDirection> {
        networkStatusProvider?.currentStatus.isOnline == false ? [] : pendingPageRetryDirections
    }
    var pageRetryVisibilityPublisher: AnyPublisher<Void, Never> {
        networkStatusProvider?.statusPublisher.map { _ in () }.eraseToAnyPublisher()
            ?? Empty<Void, Never>().eraseToAnyPublisher()
    }
    private var repairedPageMessageIDs: Set<String> = []

    func consumeRepairedPageMessageIDs() -> Set<String> {
        defer { repairedPageMessageIDs.removeAll() }
        return repairedPageMessageIDs
    }

    func invalidateMessagePages() {
        pageGeneration &+= 1
        pageBoundaries.removeAll()
        pendingPageRequests.removeAll()
        activePageDirections.removeAll()
        pendingPageRetryDirections.removeAll()
        repairedPageMessageIDs.removeAll()
    }

    func loadMessagePage(direction: ChatMessagePageDirection, boundarySeq: Int64) async throws -> [ChatMessage] {
        guard !activePageDirections.contains(direction) else { return [] }
        let generation = pageGeneration
        let accountID = currentUserUID
        activePageDirections.insert(direction)
        defer { if generation == pageGeneration { activePageDirections.remove(direction) } }
        var boundary = pageBoundaries[direction] ?? boundarySeq
        for _ in 0..<3 {
            let request = try pendingPageRequests[direction] ?? ChatMessagePageRequest(roomID: roomID, direction: direction,
                boundarySeq: boundary, upperSeq: max(entryTailSeq, unreadCatchUpState.knownLatestSeq))
            let result: ChatMessagePageResult
            do {
                result = try await messageUseCase.loadMessagePage(request)
            } catch {
                guard generation == pageGeneration, accountID == currentUserUID else { throw CancellationError() }
                pendingPageRetryDirections.insert(direction)
                throw error
            }
            guard generation == pageGeneration, accountID == currentUserUID, !Task.isCancelled else {
                throw CancellationError()
            }
            if result.isComplete {
                pendingPageRetryDirections.remove(direction)
                pendingPageRequests.removeValue(forKey: direction)
            } else {
                pendingPageRetryDirections.insert(direction)
                pendingPageRequests[direction] = request
            }
            boundary = result.nextBoundarySeq
            repairedPageMessageIDs.formUnion(result.replacedMessageIDs)
            pageBoundaries[direction] = boundary
            if direction == .older { hasMoreOlder = boundary > 1 }
            else {
                windowMaxSeq = max(windowMaxSeq, boundary)
                hasMoreNewer = boundary < unreadCatchUpState.knownLatestSeq
                if !hasMoreNewer && result.isComplete { liveMode = .live }
            }
            let visible = admitVisibleMessages(from: result.contiguousMessages)
            if !visible.isEmpty || !result.isComplete || request.range == nil { return visible }
        }
        return []
    }
    private var admittedHiddenSeqs = Set<Int64>()
    private var unreadMessageSeqByTimelineSeq: [Int64: Int64] = [:]
    private let lastReadFlushDebounceNanoseconds: UInt64 = 3_000_000_000

    let minTriggerDistance: Int = 3

    var latestJumpPresentation: ChatLatestJumpPresentation {
        let unreadCount = unreadCatchUpState.unreadCount
        let preview = unreadCatchUpState.presentedPreview
        let isVisible = isCurrentUserParticipant
            && unreadCount > 0
            && preview != nil
        return ChatLatestJumpPresentation(
            isVisible: isVisible,
            isLoading: unreadCatchUpState.isJumpLoading,
            preview: preview,
            unreadAccessibilityText: isVisible
                ? "읽지 않은 메시지 \(unreadCount)개"
                : nil
        )
    }

    var readFrontierSeq: Int64 {
        readStateStore.frontierSeq
    }

    var realtimePreviewTargetSeq: Int64? {
        unreadCatchUpState.latestPreview?.targetSeq
    }

    init(
        room: ChatRoom,
        initialLoadUseCase: ChatInitialLoadUseCaseProtocol,
        messageUseCase: ChatRoomMessageUseCaseProtocol,
        search: ChatSearchPresentationController,
        lifecycleUseCase: ChatRoomLifecycleUseCaseProtocol,
        realtimeUseCase: ChatRoomRealtimeUseCaseProtocol = ChatRoomRealtimeUseCase(),
        runtimeUseCase: ChatRoomRuntimeUseCaseProtocol,
        currentUserProvider: CurrentUserProviding,
        joinedRoomsStore: JoinedRoomsSessionStoring? = nil,
        roomReadStateStore: ChatRoomReadStateStore? = nil,
        userBlockVisibilityStore: any UserBlockVisibilityChecking = UserBlockVisibilityStore(),
        blockUserUseCase: (any BlockUserUseCaseProtocol)? = nil,
        memberModerationUseCase: ChatRoomMemberModerationUseCaseProtocol? = nil,
        deletionSyncUseCase: ChatDeletionSyncUseCaseProtocol? = nil,
        roomRoleSession: ChatRoomRoleSession? = nil,
        roomRoleUseCase: ObserveChatRoomRoleUseCaseProtocol? = nil,
        networkStatusProvider: NetworkStatusProviding? = nil,
        mediaRepository: FirebaseMessageRepositoryProtocol? = nil,
        mediaCleaner: ChatDeletionMediaCleaning? = nil
    ) {
        self.room = room
        self.initialLoadUseCase = initialLoadUseCase
        self.messageUseCase = messageUseCase
        self.realtimeUseCase = realtimeUseCase
        self.runtimeUseCase = runtimeUseCase
        self.search = search
        self.lifecycleUseCase = lifecycleUseCase
        self.currentUserProvider = currentUserProvider
        self.networkStatusProvider = networkStatusProvider
        self.mediaRepository = mediaRepository
        self.mediaCleaner = mediaCleaner
        self.joinedRoomsStore = joinedRoomsStore
        self.roomReadStateStore = roomReadStateStore
        self.userBlockVisibilityStore = userBlockVisibilityStore
        self.blockUserUseCase = blockUserUseCase
        self.memberModerationUseCase = memberModerationUseCase
        self.deletionSyncUseCase = deletionSyncUseCase
        self.roomRoleSession = roomRoleSession
        self.roomRoleUseCase = roomRoleUseCase
        seedRoomReadLatest(from: room)
        roomRoleSession?.start()
    }

    deinit {
        lastReadFlushTask?.cancel()
    }

    var roomID: String { room.id }

    var currentUserUID: String {
        currentUserProvider.canonicalUserID
    }

    var currentUserDocumentID: String {
        currentUserProvider.canonicalUserID
    }

    var currentUserNickname: String? {
        currentUserProvider.nickname
    }

    var membershipRevision: UInt64 {
        joinedRoomsStore?.membershipRevision(for: roomID) ?? 0
    }

    var isCurrentUserParticipant: Bool {
        isCurrentUserParticipant(in: room)
    }

    func isCurrentUserParticipant(in room: ChatRoom) -> Bool {
        let roomID = room.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !roomID.isEmpty else {
            return false
        }
        if let joinedRoomsStore {
            return joinedRoomsStore.contains(roomID)
        }
        return room.participants.contains(currentUserUID)
    }

    func isCurrentUser(_ userID: String?) -> Bool {
        (userID ?? "") == currentUserUID
    }

    func isCurrentUserAdmin(of room: ChatRoom) -> Bool {
        room.ownerUID == currentUserUID
    }

    func applyRoomUpdate(_ updatedRoom: ChatRoom) {
        room = updatedRoom
        seedRoomReadLatest(from: updatedRoom)
    }

    func handleRoomSaveCompleted(_ savedRoom: ChatRoom) {
        room = savedRoom
        seedRoomReadLatest(from: savedRoom)
        lifecycleUseCase.handleRoomSaved(roomID: savedRoom.id)
    }

    func joinCurrentRoom() async throws -> ChatRoom {
        let updatedRoom = try await lifecycleUseCase.joinRoom(roomID: roomID)
        room = updatedRoom
        seedRoomReadLatest(from: updatedRoom)
        return updatedRoom
    }

    func loadMyRoomAccess() async throws -> ChatRoomAccessStatus {
        guard let memberModerationUseCase else {
            return isCurrentUserParticipant ? .member : .joinable
        }
        // 같은 방을 다른 화면에서 다시 참여한 경우 이전 참여 상태의 응답을 폐기한다.
        let revision = joinedRoomsStore?.membershipRevision(for: roomID)
        let status = try await memberModerationUseCase.loadMyRoomAccess(roomID: roomID)
        if status == .member {
            try await joinedRoomsStore?.waitForRoomExitCleanup(roomID)
        }
        guard lifecycleUseCase.isSessionActive, revision == joinedRoomsStore?.membershipRevision(for: roomID) else {
            throw CancellationError()
        }
        return status
    }

    func refreshMediaMessages(_ messages: [ChatMessage], onUpdate: (ChatMessage, ChatMessage) -> Void) async throws {
        guard let mediaRepository, let mediaCleaner else { throw ChatVideoPlaybackError.temporarilyUnavailable }
        let candidates = messages.filter(ChatMediaReconnectState.needsCheck)
        for offset in stride(from: 0, to: candidates.count, by: 30) {
            try Task.checkCancellation()
            let batch = candidates.dropFirst(offset).prefix(30)
            let current = try await mediaRepository.fetchConfirmedMediaMessages(
                roomID: roomID, messageIDs: batch.map(\.ID)
            )
            try Task.checkCancellation()
            for previous in batch {
                var message = current[previous.ID] ?? previous
                guard message.roomID == roomID, message.seq == previous.seq else {
                    throw ChatMessagePageError.identityConflict
                }
                if current[previous.ID] == nil || message.isDeleted || message.mediaExpiresAt.map({ $0 <= Date() }) == true {
                    message.attachments = []
                }
                // 다음 조회가 실패하더라도 이미 확인한 숨김은 화면에서 즉시 반영한다.
                onUpdate(previous, message)
                try await refreshMediaCache(previous: previous, current: message, cleaner: mediaCleaner)
                try Task.checkCancellation()
                if isCurrentUserParticipant { try await persistIncomingMessage(message) }
            }
        }
    }

    func refreshGalleryMedia(_ items: [ChatRoomSettingMediaItem],
                             onUpdate: ([ChatRoomSettingMediaItem], [ChatRoomSettingMediaItem]) throws -> Void) async throws {
        guard let mediaRepository, let mediaCleaner else { throw ChatVideoPlaybackError.temporarilyUnavailable }
        let groups = Dictionary(grouping: items, by: \.messageID)
        let ids = Array(groups.keys)
        for offset in stride(from: 0, to: ids.count, by: 30) {
            try Task.checkCancellation()
            let batch = Array(ids.dropFirst(offset).prefix(30))
            let confirmed = try await mediaRepository.fetchConfirmedMediaMessages(roomID: roomID, messageIDs: batch)
            try Task.checkCancellation()
            for id in batch {
                let previous = groups[id] ?? []
                let entries = confirmed[id].map {
                    ChatRoomMediaIndexEntry.entries(from: $0, fallbackSentAt: previous.first?.sentAt)
                } ?? []
                let current = previous.compactMap { $0.confirmed(in: entries) }
                try onUpdate(previous, current)
                for item in previous where !current.contains(where: {
                    $0.id == item.id && $0.generationThumb == item.generationThumb &&
                        $0.generationOriginal == item.generationOriginal
                }) {
                    if let thumb = item.thumbURL { try await mediaCleaner.clean(.init(kind: .image, path: thumb)) }
                    if let original = item.originalURL {
                        try await mediaCleaner.clean(.init(kind: item.isVideo ? .video : .image, path: original))
                    }
                }
                try Task.checkCancellation()
                if let message = confirmed[id], !message.isDeleted {
                    await confirmVisibleMedia(message, cleaner: mediaCleaner)
                }
            }
        }
    }

    private func refreshMediaCache(previous: ChatMessage, current: ChatMessage, cleaner: ChatDeletionMediaCleaning) async throws {
        let updated = current.attachments
        for attachment in previous.attachments {
            let thumb = attachment.thumbResourcePath
            let original = attachment.originalResourcePath
            if !thumb.isEmpty, !updated.contains(where: {
                $0.thumbResourcePath == thumb && $0.generationThumb == attachment.generationThumb
            }) {
                try await cleaner.clean(.init(kind: .image, path: thumb))
            }
            if !original.isEmpty, !updated.contains(where: {
                $0.originalResourcePath == original && $0.generationOriginal == attachment.generationOriginal
            }) {
                try await cleaner.clean(.init(kind: attachment.type == .video ? .video : .image, path: original))
            }
        }
        try Task.checkCancellation()
        await confirmVisibleMedia(current, cleaner: cleaner)
    }

    private func confirmVisibleMedia(_ current: ChatMessage, cleaner: ChatDeletionMediaCleaning) async {
        guard let expiry = current.mediaExpiresAt, expiry > Date() else { return }
        for attachment in current.attachments {
            if let version = attachment.generationThumb, !attachment.thumbResourcePath.isEmpty {
                await cleaner.confirmVisible(.init(path: attachment.thumbResourcePath, version: version, mediaExpiresAt: expiry))
            }
            if attachment.type == .video && !isCurrentUserParticipant { continue }
            if let version = attachment.generationOriginal, !attachment.originalResourcePath.isEmpty {
                await cleaner.confirmVisible(.init(path: attachment.originalResourcePath, version: version,
                    maximumBytes: attachment.bytesOriginal, mediaExpiresAt: expiry, isVideo: attachment.type == .video))
            }
        }
    }

    func removeRoomMember(targetUID: String, reason: ChatRoomMemberRemovalReason) async throws {
        guard let memberModerationUseCase else {
            throw CloudFunctionsClientError.invalidResponse
        }
        _ = try await memberModerationUseCase.removeMember(
            roomID: roomID,
            targetUID: targetUID,
            reasonCode: reason.rawValue
        )
    }

    func makeOutgoingTextMessage(text: String, replyPreview: ReplyPreview?) -> ChatMessage? {
        messageUseCase.makeTextMessage(text: text, replyPreview: replyPreview, room: room)
    }

    func sendPreparedMessage(_ message: ChatMessage) async throws -> ChatMessageSendReceipt {
        try await messageUseCase.sendPreparedMessage(message, room: room)
    }

    func openMessageStream(
        roomID: String,
        baselineSeq: Int64
    ) async throws -> ChatRoomRealtimeSession {
        let session = try await realtimeUseCase.openMessageStream(
            roomID: roomID,
            baselineSeq: baselineSeq
        )
        do {
            if let deletionSyncUseCase {
                _ = try await deletionSyncUseCase.reconcile(
                    roomID: roomID,
                    accountID: currentUserUID,
                    allowEmptyLocalBootstrap: false
                )
            }
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    func observeRoomClosed(onClosed: @escaping (RealtimeRoomClosureEvent) -> Void) -> ChatRoomRuntimeSubscription? {
        guard !roomID.isEmpty else { return nil }
        return runtimeUseCase.observeRoomClosed(roomID: roomID, onClosed: onClosed)
    }

    func observeRoomMembershipRemoved(
        onRemoved: @escaping (RealtimeRoomMembershipRemovalEvent) -> Void
    ) -> ChatRoomRuntimeSubscription? {
        guard !roomID.isEmpty else { return nil }
        return runtimeUseCase.observeRoomMembershipRemoved(roomID: roomID, onRemoved: onRemoved)
    }

    func handleCurrentUserMembershipRemoved() {
        guard lifecycleUseCase.isSessionActive else { return }
        search.stop()
        messageUseCase.invalidateMessageCache(roomID: roomID)
        invalidateMessagePages()
        joinedRoomsStore?.confirmNonmember(roomID)
    }

    func confirmRoomAccess(_ status: ChatRoomAccessStatus) {
        guard lifecycleUseCase.isSessionActive else { return }
        if status == .member {
            lifecycleUseCase.restoreConfirmedMembership(roomID: roomID)
        } else {
            joinedRoomsStore?.confirmNonmember(roomID)
        }
    }

    func waitForRoomExitCleanup() async throws {
        try await joinedRoomsStore?.waitForRoomExitCleanup(roomID)
    }

    func handleRoomWillAppear() {
        runtimeUseCase.enterVisibleRoom(roomID: roomID)
    }

    func handleRoomWillDisappear() {
        runtimeUseCase.leaveVisibleRoom(roomID: roomID)
    }

    func cleanTransientLocalRoomData(roomID: String) async {
        await runtimeUseCase.cleanTransientLocalRoomData(roomID: roomID)
    }

    func startInitialLoadEvents(
        isParticipant: Bool
    ) -> AsyncStream<ChatInitialLoadEvent> {
        invalidateMessagePages()
        let generation = pageGeneration
        return AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self, generation == self.pageGeneration, !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                self.isInitialLoading = true
                self.admittedHiddenSeqs.removeAll()
                self.unreadMessageSeqByTimelineSeq.removeAll()
                defer {
                    if generation == self.pageGeneration {
                        self.isInitialLoading = false
                    }
                    continuation.finish()
                }

                for await event in self.initialLoadUseCase.execute(room: self.room, isParticipant: isParticipant) {
                    if Task.isCancelled || generation != self.pageGeneration { return }

                    if isParticipant {
                        switch event {
                        case .participantSessionReady(let state, _):
                            self.applyInitialMessageSyncState(state)

                        default:
                            break
                        }
                    }

                    continuation.yield(event)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    func loadOlderMessages(before messageID: String?) async throws -> [ChatMessage] {
        guard !isLoadingOlder, hasMoreOlder else { return [] }

        isLoadingOlder = true
        defer { isLoadingOlder = false }

        var cursor = olderRawCursor ?? messageID
        // 차단 메시지만 이어지는 긴 구간을 한 번의 스크롤로 끝까지 조회하지 않는다.
        // 원본 커서는 계속 전진하므로 다음 페이지 요청에서 자연스럽게 이어진다.
        for _ in 0..<3 where hasMoreOlder {
            let loaded = try await messageUseCase.loadOlderMessages(room: room, before: cursor)
            guard !loaded.isEmpty else {
                hasMoreOlder = false
                return []
            }
            guard let nextCursor = loaded.first?.ID, nextCursor != cursor else {
                hasMoreOlder = false
                return admitVisibleMessages(from: loaded)
            }
            cursor = nextCursor
            olderRawCursor = nextCursor
            let visible = admitVisibleMessages(from: loaded)
            if !visible.isEmpty { return visible }
        }
        return []
    }

    func loadNewerMessages(after messageID: String?) async throws -> NewerMessagesResult {
        guard !isLoadingNewer else {
            return NewerMessagesResult(messages: [])
        }

        isLoadingNewer = true
        defer { isLoadingNewer = false }

        var cursor = newerRawCursor ?? messageID
        // 새 메시지 방향도 한 번에 조회하는 원본 페이지 수를 제한한다.
        for _ in 0..<3 where hasMoreNewer {
            let loaded = try await messageUseCase.loadNewerMessages(room: room, after: cursor)
            guard !loaded.isEmpty else {
                hasMoreNewer = false
                return NewerMessagesResult(messages: [])
            }
            guard let nextCursor = loaded.last?.ID, nextCursor != cursor else {
                hasMoreNewer = false
                return NewerMessagesResult(messages: admitVisibleMessages(from: loaded))
            }
            cursor = nextCursor
            newerRawCursor = nextCursor
            if let pageMax = loaded.last?.seq, pageMax > windowMaxSeq {
                windowMaxSeq = pageMax
            }
            if liveMode == .catchingUp && windowMaxSeq >= unreadCatchUpState.knownLatestSeq {
                liveMode = .live
                hasMoreNewer = false
            }
            let visible = admitVisibleMessages(from: loaded)
            if !visible.isEmpty || !hasMoreNewer {
                return NewerMessagesResult(messages: visible)
            }
        }
        return NewerMessagesResult(messages: [])
    }

    func loadLatestMessageWindow(targetSeq: Int64) async throws -> ChatLatestMessageWindow {
        try await messageUseCase.loadLatestMessageWindow(room: room, targetSeq: targetSeq)
    }

    func beginLatestJump() -> ChatLatestJumpRequest? {
        guard let request = unreadCatchUpState.beginLatestJump() else { return nil }
        invalidateMessagePages()
        return request
    }

    func isCurrentLatestJump(_ request: ChatLatestJumpRequest) -> Bool {
        unreadCatchUpState.isCurrentJump(request)
    }

    @discardableResult
    func completeLatestJump(
        _ request: ChatLatestJumpRequest,
        didDisplayTarget: Bool
    ) -> Bool {
        guard let approvedTarget = unreadCatchUpState.completeLatestJump(
            generation: request.generation,
            didDisplayTarget: didDisplayTarget
        ) else {
            return false
        }

        let unreadFrontier = unreadMessageFrontier(through: approvedTarget)
        _ = readStateStore.queueExplicitJumpTarget(
            approvedTarget,
            unreadMessageSeq: unreadFrontier
        )
        unreadCatchUpState.syncReadFrontier(
            approvedTarget,
            unreadMessageSeq: unreadFrontier
        )
        windowMaxSeq = approvedTarget
        liveMode = approvedTarget >= unreadCatchUpState.knownLatestSeq ? .live : .catchingUp
        hasMoreOlder = true
        hasMoreNewer = liveMode == .catchingUp
        return true
    }

    @discardableResult
    func failLatestJump(_ request: ChatLatestJumpRequest) -> Bool {
        unreadCatchUpState.failLatestJump(generation: request.generation)
    }

    func cancelLatestJump() {
        unreadCatchUpState.cancelLatestJump()
    }

    @discardableResult
    func dismissRealtimePreview(targetSeq: Int64) -> Bool {
        unreadCatchUpState.dismissRealtimePreview(targetSeq: targetSeq)
    }

    func clearRealtimePreview() {
        unreadCatchUpState.clearRealtimePreview()
    }

    @discardableResult
    func recordVisibleMessage(
        highestVisibleSeq: Int64,
        contiguousLoadedThroughSeq: Int64
    ) -> Int64? {
        guard !search.isActive else { return nil }
        let candidateLimit = min(highestVisibleSeq, contiguousLoadedThroughSeq)
        let unreadFrontier = unreadMessageFrontier(through: candidateLimit)
        guard let candidate = readStateStore.queueVisibleCandidate(
            highestVisibleSeq,
            contiguousLoadedThroughSeq: contiguousLoadedThroughSeq,
            unreadMessageSeq: unreadFrontier
        ) else {
            return nil
        }

        unreadCatchUpState.syncReadFrontier(candidate, unreadMessageSeq: unreadFrontier)
        scheduleDebouncedLastReadFlush(userUID: currentUserDocumentID)
        return candidate
    }

    func handleIncomingMessage(_ message: ChatMessage) -> IncomingMessageAction {
        trackUnreadMessageSequence(message)
        if message.messageType == .roomRoleEvent {
            roomReadStateStore?.seedIncomingTimelineEvent(message)
            unreadCatchUpState.observeTimelineEvent(message.seq)
        } else {
            seedRoomReadLatest(from: message)
            unreadCatchUpState.observeLatestMessage(message)
        }

        switch liveMode {
        case .catchingUp:
            return .persistOnly

        case .live:
            if message.seq > windowMaxSeq {
                windowMaxSeq = message.seq
            }
            return .append
        }
    }

    func shouldAdmitMessage(_ message: ChatMessage) -> Bool {
        !userBlockVisibilityStore.isBlocked(message.senderUID)
    }

    func visibleMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter(shouldAdmitMessage)
    }

    func admitVisibleMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        for message in messages where message.seq > 0 {
            trackUnreadMessageSequence(message)
            if !shouldAdmitMessage(message) {
                admittedHiddenSeqs.insert(message.seq)
            }
        }
        return visibleMessages(from: messages)
    }

    func contiguousLoadedThroughSeq(
        visibleLoadedSeqs: Set<Int64>,
        after frontierSeq: Int64
    ) -> Int64 {
        var contiguous = max(Int64(0), frontierSeq)
        while contiguous < Int64.max {
            let next = contiguous + 1
            guard visibleLoadedSeqs.contains(next) || admittedHiddenSeqs.contains(next) else {
                break
            }
            contiguous += 1
        }
        return contiguous
    }

    func consumeHiddenLiveMessage(_ message: ChatMessage) {
        guard message.seq > 0 else { return }
        trackUnreadMessageSequence(message)
        admittedHiddenSeqs.insert(message.seq)
        guard !search.isActive, liveMode == .live, message.seq == readStateStore.frontierSeq + 1 else { return }
        seedRoomReadLatest(from: message)
        windowMaxSeq = max(windowMaxSeq, message.seq)
        let unreadFrontier = unreadMessageFrontier(through: message.seq)
        if let candidate = readStateStore.queueVisibleCandidate(
            message.seq,
            contiguousLoadedThroughSeq: message.seq,
            unreadMessageSeq: unreadFrontier
        ) {
            unreadCatchUpState.syncReadFrontier(candidate, unreadMessageSeq: unreadFrontier)
            scheduleDebouncedLastReadFlush(userUID: currentUserDocumentID)
        }
    }

    func isBlockedUser(_ userID: String) -> Bool {
        userBlockVisibilityStore.isBlocked(userID)
    }

    func blockMessageAuthor(_ message: ChatMessage) async throws {
        guard let blockUserUseCase else { return }
        _ = try await blockUserUseCase.execute(
            blockerUserID: UserID(value: currentUserUID),
            blockedUserID: UserID(value: message.senderUID),
            blockedUserNicknameSnapshot: message.senderNickname,
            source: .chat
        )
    }

    func applyInitialMessageSyncState(_ state: ChatInitialSessionState) {
        entryTailSeq = state.latestSeq
        windowMaxSeq = state.windowMaxSeq
        initialReadBoundarySeq = state.readBoundarySeq
        hasMoreOlder = state.hasMoreOlder
        hasMoreNewer = state.hasMoreNewer
        olderRawCursor = nil
        newerRawCursor = nil
        liveMode = (windowMaxSeq >= entryTailSeq) ? .live : .catchingUp
        let persistedFrontier = state.readBoundarySeq ?? 0
        let persistedUnreadFrontier = roomReadStateStore?
            .snapshot(for: roomID)?.lastReadUnreadMessageSeq ?? persistedFrontier
        readStateStore.reset(
            persistedLastReadSeq: persistedFrontier,
            persistedLastReadUnreadMessageSeq: persistedUnreadFrontier
        )
        unreadCatchUpState = ChatUnreadCatchUpState(
            knownLatestSeq: state.latestSeq,
            readFrontierSeq: persistedFrontier,
            knownLatestUnreadMessageSeq: room.unreadMessageSeq,
            readUnreadMessageFrontierSeq: persistedUnreadFrontier
        )
        roomReadStateStore?.seed(
            ChatRoomReadSnapshot(
                roomID: roomID,
                latestSeq: state.latestSeq,
                latestUnreadMessageSeq: room.unreadMessageSeq,
                lastReadSeq: state.readBoundarySeq,
                lastReadUnreadMessageSeq: persistedUnreadFrontier,
                lastMessageSenderUID: room.lastMessageSenderUID
            )
        )
        lastReadFlushTask?.cancel()
        lastReadFlushTask = nil
    }

    func persistIncomingMessage(_ message: ChatMessage) async throws {
        try await messageUseCase.handleIncomingMessage(message, room: room)
    }

    func sanitizeForAdmission(_ message: ChatMessage) async throws -> ChatMessage {
        try await messageUseCase.sanitizeForAdmission([message], roomID: roomID).first ?? message
    }

    func sanitizeForAdmission(_ messages: [ChatMessage]) async throws -> [ChatMessage] {
        try await messageUseCase.sanitizeForAdmission(messages, roomID: roomID)
    }

    func handleDeletionSocketEvent(_ event: ChatDeletionSocketEvent) async throws -> Set<String> {
        guard let deletionSyncUseCase else { return [] }
        return try await deletionSyncUseCase.handleSocketEvent(
            event,
            accountID: currentUserUID
        )
    }

    func reconcileDeletedMessages() async throws -> Set<String> {
        guard let deletionSyncUseCase else { return [] }
        return try await deletionSyncUseCase.reconcile(
            roomID: roomID,
            accountID: currentUserUID,
            allowEmptyLocalBootstrap: false
        )
    }

    func messageActionPolicy(for message: ChatMessage) -> ChatMessageActionPolicy {
        ChatMessageActionPolicy.make(
            for: message,
            currentUserID: currentUserUID,
            roomCreatorID: room.ownerUID,
            actorRole: roomRoleSession?.state.role,
            isRoleManagementEnabled: roomRoleSession?.state.isManagementEnabled ?? true
        )
    }

    func resolvedMessageActionPolicy(for message: ChatMessage) async throws -> ChatMessageActionPolicy {
        let actorRole = roomRoleSession?.state.role
        guard roomRoleSession?.state.isManagementEnabled == true,
              actorRole == .moderator,
              message.senderUID != currentUserUID,
              !message.senderUID.isEmpty,
              let roomRoleUseCase else {
            return messageActionPolicy(for: message)
        }
        let targetRole = try await roomRoleUseCase.fetchMemberRole(
            roomID: roomID,
            userID: message.senderUID
        )
        return ChatMessageActionPolicy.make(
            for: message,
            currentUserID: currentUserUID,
            roomCreatorID: room.ownerUID,
            actorRole: actorRole,
            targetRole: targetRole,
            isTargetRoleResolved: true,
            isRoleManagementEnabled: true
        )
    }

    func performMessageServerAction(_ action: ChatMessageServerAction, for message: ChatMessage) async throws {
        switch action {
        case .delete:
            try await deleteMessage(message)
        case .announce(let authorID):
            try await saveAnnouncement(message: message, authorID: authorID)
        }
    }

    func deleteMessage(_ message: ChatMessage) async throws {
        try await messageUseCase.deleteMessage(message: message, room: room)
    }

    func cancelSearchWork() { search.suspend() }

    func applyVisibleWindowAfterSearchJump(_ messages: [ChatMessage]) {
        invalidateMessagePages()
        hasMoreOlder = true
        hasMoreNewer = true

        let newWindowMax = messages.map(\.seq).max() ?? 0
        windowMaxSeq = newWindowMax
        liveMode = (windowMaxSeq >= entryTailSeq) ? .live : .catchingUp
    }

    func clearSearch() -> Set<String> {
        let previous = highlightedMessageIDs
        search.stop()
        return previous
    }

    func isHighlightedMessage(id: String) -> Bool {
        highlightedMessageIDs.contains(id)
    }

    func saveAnnouncement(message: ChatMessage, authorID: String) async throws {
        let payload = AnnouncementPayload(
            text: message.msg ?? "",
            authorID: authorID,
            authorUID: currentUserUID,
            createdAt: Date()
        )
        try await lifecycleUseCase.setActiveAnnouncement(
            roomID: roomID,
            messageID: message.ID,
            payload: payload
        )
    }

    func clearAnnouncement() async throws {
        try await lifecycleUseCase.clearActiveAnnouncement(roomID: roomID)
    }

    func visibleAnnouncement(_ payload: AnnouncementPayload?) -> AnnouncementPayload? {
        guard let payload else { return nil }
        guard let authorUID = payload.authorUID else { return payload }
        return userBlockVisibilityStore.isBlocked(authorUID) ? nil : payload
    }

    func finalLastReadSeqForSessionEnd() -> Int64 {
        readStateStore.finalSeqForSessionEnd()
    }

    func persistFinalLastReadSeq(userUID: String) async throws {
        let finalSeq = finalLastReadSeqForSessionEnd()
        readStateStore.queue(
            finalSeq,
            unreadMessageSeq: unreadMessageFrontier(through: finalSeq)
        )
        lastReadFlushTask?.cancel()
        lastReadFlushTask = nil
        try await flushPendingLastReadSeq(userUID: userUID)
    }

    func persistFinalLastReadSeqForCurrentUser() async throws {
        try await persistFinalLastReadSeq(userUID: currentUserDocumentID)
    }

    func persistExplicitLatestJumpForCurrentUser() async throws {
        lastReadFlushTask?.cancel()
        lastReadFlushTask = nil
        let userUID = currentUserDocumentID
        let requestedSeq = readStateStore.pendingFlushSeq()
        print(
            "[ChatReadPersistence][explicit-preflight] "
                + "room=\(maskedIdentifier(roomID)) "
                + "user=\(maskedIdentifier(userUID)) "
                + "requested=\(requestedSeq.map(String.init) ?? "nil") "
                + "pending=\(readStateStore.pendingLastReadSeq) "
                + "persisted=\(readStateStore.persistedLastReadSeq) "
                + "frontier=\(readStateStore.frontierSeq)"
        )
        try await flushPendingLastReadSeq(userUID: userUID)
        print(
            "[ChatReadPersistence][explicit-write-success] "
                + "room=\(maskedIdentifier(roomID)) "
                + "user=\(maskedIdentifier(userUID)) "
                + "requested=\(requestedSeq.map(String.init) ?? "nil")"
        )
        do {
            let authoritativeSeq = try await lifecycleUseCase.fetchAuthoritativeLastReadSeq(
                roomID: roomID,
                userUID: userUID
            )
            print(
                "[ChatReadPersistence][explicit-readback] "
                    + "room=\(maskedIdentifier(roomID)) "
                    + "user=\(maskedIdentifier(userUID)) "
                    + "requested=\(requestedSeq.map(String.init) ?? "nil") "
                    + "authoritative=\(authoritativeSeq.map(String.init) ?? "unsupported")"
            )
        } catch {
            print(
                "[ChatReadPersistence][explicit-readback-failure] "
                    + "room=\(maskedIdentifier(roomID)) "
                    + "user=\(maskedIdentifier(userUID)) error=\(error)"
            )
        }
    }

    private func scheduleDebouncedLastReadFlush(userUID: String) {
        guard !userUID.isEmpty else { return }

        lastReadFlushTask?.cancel()
        lastReadFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: self.lastReadFlushDebounceNanoseconds)
            } catch {
                return
            }
            if Task.isCancelled { return }
            do {
                try await self.flushPendingLastReadSeq(userUID: userUID)
            } catch {
                print("⚠️ debounced lastReadSeq flush 실패(roomID=\(self.roomID)): \(error)")
            }
        }
    }

    private func flushPendingLastReadSeq(userUID: String) async throws {
        guard !userUID.isEmpty else { return }

        guard let frontier = readStateStore.pendingFlushFrontier() else { return }

        try await lifecycleUseCase.updateReadFrontier(
            roomID: roomID,
            userUID: userUID,
            lastReadSeq: frontier.timelineSeq,
            lastReadUnreadMessageSeq: frontier.unreadMessageSeq
        )
        readStateStore.markFlushed(
            frontier.timelineSeq,
            unreadMessageSeq: frontier.unreadMessageSeq
        )
        roomReadStateStore?.markReadFlushed(
            roomID: roomID,
            lastReadSeq: frontier.timelineSeq,
            lastReadUnreadMessageSeq: frontier.unreadMessageSeq
        )
    }

    private func seedRoomReadLatest(from room: ChatRoom) {
        let roomID = room.id
        guard !roomID.isEmpty else { return }
        roomReadStateStore?.seedLatest(
            roomID: roomID,
            latestSeq: room.seq,
            latestUnreadMessageSeq: room.unreadMessageSeq,
            lastMessageSenderUID: room.lastMessageSenderUID
        )
    }

    private func maskedIdentifier(_ value: String) -> String {
        guard value.count > 4 else { return "***" }
        return "\(value.prefix(2))…\(value.suffix(2))"
    }

    private func seedRoomReadLatest(from message: ChatMessage) {
        guard message.seq > 0 else { return }
        roomReadStateStore?.seedLatest(
            roomID: roomID,
            latestSeq: message.seq,
            latestUnreadMessageSeq: message.effectiveUnreadMessageSeq,
            lastMessageSenderUID: message.senderUID
        )
    }

    private func trackUnreadMessageSequence(_ message: ChatMessage) {
        guard message.seq > 0,
              let unreadMessageSeq = message.effectiveUnreadMessageSeq else { return }
        unreadMessageSeqByTimelineSeq[message.seq] = unreadMessageSeq
    }

    private func unreadMessageFrontier(through timelineSeq: Int64) -> Int64 {
        let observed = unreadMessageSeqByTimelineSeq
            .filter { $0.key <= timelineSeq }
            .map(\.value)
            .max() ?? 0
        return max(readStateStore.frontierUnreadMessageSeq, observed)
    }

}
