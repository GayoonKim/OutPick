//
//  ChatRoomViewModelMessageActionTests.swift
//  OutPickTests
//
//  Created by Codex on 6/17/26.
//

import Foundation
import Combine
import Testing
@testable import OutPick

@MainActor
struct ChatRoomViewModelMessageActionTests {
    @Test func confirmedNonmemberInvalidatesEarlierMemberResponseEvenWithoutLocalMembership() async {
        let store = JoinedRoomsSessionStore()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (replies, reply) = AsyncStream<ChatRoomAccessStatus>.makeStream()
        let access = DelayedRoomAccess {
            signal.yield()
            return await replies.first(where: { _ in true }) ?? .closed
        }
        let first = makeViewModel(joinedRoomsStore: store, memberModerationUseCase: access)
        let second = makeViewModel(joinedRoomsStore: store)
        let pending = Task { try await first.loadMyRoomAccess() }
        for await _ in started { break }
        signal.finish()
        second.confirmRoomAccess(.banned)
        reply.yield(.member)
        reply.finish()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(!store.contains("room-1"))
    }

    @Test func lateAccessResultCannotRemoveMembershipRestoredByAnotherScreen() async throws {
        let store = JoinedRoomsSessionStore()
        store.add("room-1")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (replies, reply) = AsyncStream<ChatRoomAccessStatus>.makeStream()
        let access = DelayedRoomAccess {
            signal.yield()
            return await replies.first(where: { _ in true }) ?? .closed
        }
        let original = makeViewModel(joinedRoomsStore: store, memberModerationUseCase: access)
        let second = makeViewModel(joinedRoomsStore: store, memberModerationUseCase: access)
        let request = Task { try await original.loadMyRoomAccess() }
        for await _ in started { break }
        signal.finish()
        store.remove("room-1")
        store.add("room-1")
        reply.yield(.joinable)
        reply.finish()
        do { _ = try await request.value; Issue.record("이전 참여 상태가 반환됨") }
        catch { #expect(error is CancellationError) }
        #expect(second.isCurrentUserParticipant)
        #expect(store.canPlayVideo(in: "room-1"))
    }

    @Test func backgroundSuspensionKeepsRoomRemovalHandlerUntilLoginChanges() async {
        let socket = RealtimeSocketService(gapRecoveryLoader: UnavailableChatRealtimeGapRecoveryLoader())
        let runtime = AppSessionRuntime(realtimeSocketService: socket, currentUserProvider: CurrentUserProviderStub(),
                                        bannerManager: BannerManager())
        let store = JoinedRoomsSessionStore()
        let event = RealtimeRoomMembershipRemovalEvent(roomID: "room-1", reason: "room_banned", stateVersion: 1)
        store.add(event.roomID)
        let handler = runtime.makeRoomRemovalHandler(for: store)
        #expect(await runtime.suspendForSessionEnd())
        handler("user-1", event)
        #expect(!store.contains(event.roomID))
        store.add(event.roomID)
        let current = runtime.makeRoomRemovalHandler(for: store)
        handler("user-1", event)
        current("user-2", event)
        #expect(store.contains(event.roomID))
        current("user-1", event)
        #expect(!store.contains(event.roomID))
    }

    @Test func offlineHidesPartialRetryAndReconnectRestoresPendingRange() async throws {
        let network = PageNetworkStatusStub()
        let spy = ChatRoomMessageUseCaseSpy()
        spy.pageHandler = { request in
            ChatMessagePageResult(messages: [], contiguousMessages: [], nextBoundarySeq: request.boundarySeq,
                unresolvedRanges: [ChatMessageSequenceRange(lower: 101, upper: 200)!])
        }
        let viewModel = makeViewModel(messageUseCase: spy, networkStatusProvider: network)
        _ = try await viewModel.loadMessagePage(direction: .older, boundarySeq: 201)
        #expect(viewModel.pageRetryDirections.isEmpty)
        var changes = 0
        let subscription = viewModel.pageRetryVisibilityPublisher.sink { changes += 1 }
        network.setOnline(true)
        #expect(changes >= 2)
        #expect(viewModel.pageRetryDirections == [.older])
        spy.pageHandler = { _ in
            ChatMessagePageResult(messages: [], contiguousMessages: [], nextBoundarySeq: 101, unresolvedRanges: [])
        }
        _ = try await viewModel.loadMessagePage(direction: .older, boundarySeq: 201)
        #expect(spy.pageRequests[0] == spy.pageRequests[1])
        #expect(viewModel.pageRetryDirections.isEmpty)
        withExtendedLifetime(subscription) {}
    }

    @Test func latePageFailureAfterGoingOfflineDoesNotExposeRetryButton() async throws {
        let network = PageNetworkStatusStub()
        network.setOnline(true)
        let spy = ChatRoomMessageUseCaseSpy()
        var response: CheckedContinuation<ChatMessagePageResult, Error>?
        var started: CheckedContinuation<Void, Never>?
        spy.pageHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                response = continuation
                started?.resume()
            }
        }
        let viewModel = makeViewModel(messageUseCase: spy, networkStatusProvider: network)
        let task = Task { try await viewModel.loadMessagePage(direction: .newer, boundarySeq: 1) }
        if response == nil { await withCheckedContinuation { started = $0 } }
        network.setOnline(false)
        response?.resume(throwing: ChatMessagePageError.incomplete)
        await #expect(throws: ChatMessagePageError.incomplete) { try await task.value }
        #expect(viewModel.pageRetryDirections.isEmpty)
        network.setOnline(true)
        #expect(viewModel.pageRetryDirections == [.newer])
    }
    @Test func localMediaPreparationIsForwardedWithoutRenderingMessages() async {
        let window = ChatInitialWindow(messages: [], readBoundarySeq: nil, latestSeq: 10, hasMoreOlder: false, hasMoreNewer: false)
        let viewModel = makeViewModel(initialLoadUseCase: ChatInitialLoadUseCaseStub(events: [.prepareLocalMedia(window), .completed]))
        var preparations = 0
        var renders = 0
        for await event in viewModel.startInitialLoadEvents(isParticipant: true) {
            switch event {
            case .prepareLocalMedia(let received):
                #expect(received == window)
                preparations += 1
            case .render: renders += 1
            default: break
            }
        }
        #expect(preparations == 1)
        #expect(renders == 0)
    }

    @Test func stalePageCannotChangeRetryStateAfterGenerationReset() async throws {
        let spy = ChatRoomMessageUseCaseSpy()
        var response: CheckedContinuation<ChatMessagePageResult, Error>?
        var started: CheckedContinuation<Void, Never>?
        spy.pageHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                response = continuation
                started?.resume()
            }
        }
        let viewModel = makeViewModel(messageUseCase: spy)
        let task = Task { try await viewModel.loadMessagePage(direction: .older, boundarySeq: 201) }
        if response == nil { await withCheckedContinuation { started = $0 } }
        viewModel.invalidateMessagePages()
        response?.resume(returning: ChatMessagePageResult(messages: [], contiguousMessages: [],
            nextBoundarySeq: 201, unresolvedRanges: [ChatMessageSequenceRange(lower: 101, upper: 200)!]))
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(viewModel.pageRetryDirections.isEmpty)
    }

    @Test func partialPageRetryUsesOriginalRangeAndClearsRetryOnSuccess() async throws {
        let spy = ChatRoomMessageUseCaseSpy()
        let partial = makeMessage(senderUID: "sender-uid", msg: "QA", seq: 200)
        spy.pageHandler = { request in
            ChatMessagePageResult(messages: [partial], contiguousMessages: [partial], nextBoundarySeq: 200,
                unresolvedRanges: [ChatMessageSequenceRange(lower: 101, upper: 199)!])
        }
        let viewModel = makeViewModel(messageUseCase: spy)
        _ = try await viewModel.loadMessagePage(direction: .older, boundarySeq: 201)
        #expect(viewModel.pageRetryDirections.contains(.older))
        spy.pageHandler = { _ in
            ChatMessagePageResult(messages: [partial], contiguousMessages: [partial], nextBoundarySeq: 101, unresolvedRanges: [])
        }
        _ = try await viewModel.loadMessagePage(direction: .older, boundarySeq: 200)
        #expect(spy.pageRequests.count == 2)
        #expect(spy.pageRequests[0] == spy.pageRequests[1])
        #expect(viewModel.pageRetryDirections.isEmpty)
    }
    @Test func roomCreatorCanModerateAndReportAnotherUsersMessage() {
        let viewModel = makeViewModel(
            room: makeRoom(id: "room-1", creatorUID: "admin-uid"),
            currentUserProvider: CurrentUserProviderStub(email: "admin@example.com", canonicalUserID: "admin-uid")
        )
        let message = makeMessage(senderUID: "sender-uid", msg: "공지 후보")

        let policy = viewModel.messageActionPolicy(for: message)

        #expect(policy.canAnnounce)
        #expect(policy.canDelete)
        #expect(policy.canReport)
    }

    @Test func performDeleteServerActionDelegatesToMessageUseCase() async throws {
        let messageUseCase = ChatRoomMessageUseCaseSpy()
        let viewModel = makeViewModel(messageUseCase: messageUseCase)
        let message = makeMessage(senderUID: "me@example.com", msg: "삭제할 메시지")

        try await viewModel.performMessageServerAction(.delete, for: message)

        #expect(messageUseCase.deletedMessages.map(\.ID) == ["message-1"])
        #expect(messageUseCase.deletedRooms.map(\.id) == ["room-1"])
    }

    @Test func performAnnounceServerActionDelegatesToLifecycleUseCase() async throws {
        let lifecycleUseCase = ChatRoomLifecycleUseCaseSpy()
        let viewModel = makeViewModel(lifecycleUseCase: lifecycleUseCase)
        let message = makeMessage(senderUID: "me@example.com", msg: "공지할 메시지")

        try await viewModel.performMessageServerAction(
            .announce(authorID: "관리자"),
            for: message
        )

        let call = try #require(lifecycleUseCase.setAnnouncementCalls.first)
        #expect(call.roomID == "room-1")
        #expect(call.messageID == "message-1")
        #expect(call.payload?.text == "공지할 메시지")
        #expect(call.payload?.authorID == "관리자")
    }

    @Test func persistFinalLastReadSeqMarksSharedReadStateStoreAfterFlush() async throws {
        let lifecycleUseCase = ChatRoomLifecycleUseCaseSpy()
        let readStateStore = ChatRoomReadStateStore()
        let viewModel = makeViewModel(
            lifecycleUseCase: lifecycleUseCase,
            roomReadStateStore: readStateStore
        )
        let message = makeMessage(senderUID: "other@example.com", msg: "새 메시지", seq: 12)

        viewModel.applyVisibleWindowAfterSearchJump([message])
        _ = viewModel.recordVisibleMessage(
            highestVisibleSeq: 12,
            contiguousLoadedThroughSeq: 12
        )
        try await viewModel.persistFinalLastReadSeq(userUID: "user-1")

        let call = try #require(lifecycleUseCase.lastReadSeqCalls.first)
        #expect(call.roomID == "room-1")
        #expect(call.lastReadSeq == 12)
        #expect(readStateStore.snapshot(for: "room-1")?.lastReadSeq == 12)
    }

    @Test func currentUserProviderDrivesParticipantAndAdminChecks() {
        let viewModel = makeViewModel(
            room: makeRoom(id: "room-1", creatorUID: "me-uid"),
            currentUserProvider: CurrentUserProviderStub(email: "me@example.com", canonicalUserID: "me-uid")
        )

        #expect(viewModel.isCurrentUserParticipant)
        #expect(viewModel.isCurrentUser("me-uid"))
        #expect(viewModel.isCurrentUserAdmin(of: viewModel.room))
    }

    @Test func currentUserProviderSuppliesLastReadSeqUserID() async throws {
        let lifecycleUseCase = ChatRoomLifecycleUseCaseSpy()
        let viewModel = makeViewModel(
            lifecycleUseCase: lifecycleUseCase,
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "document-123")
        )
        let message = makeMessage(senderUID: "other@example.com", msg: "새 메시지", seq: 9)

        viewModel.applyVisibleWindowAfterSearchJump([message])
        _ = viewModel.recordVisibleMessage(
            highestVisibleSeq: 9,
            contiguousLoadedThroughSeq: 9
        )
        try await viewModel.persistFinalLastReadSeqForCurrentUser()

        let call = try #require(lifecycleUseCase.lastReadSeqCalls.first)
        #expect(call.userUID == "document-123")
        #expect(call.lastReadSeq == 9)
    }

    @Test func reconnectRecoversRoomTailWhenLocalWindowEndsOneMessageEarlier() async throws {
        let spy = ChatRoomMessageUseCaseSpy()
        let viewModel = makeViewModel(messageUseCase: spy)
        let previous = makeMessage(senderUID: "sender", msg: "이전", seq: 100)
        let missing = makeMessage(senderUID: "sender", msg: "누락", seq: 101)
        viewModel.applyInitialMessageSyncState(ChatInitialSessionState(window: ChatInitialWindow(
            messages: [previous], readBoundarySeq: 99, latestSeq: 101, hasMoreOlder: true, hasMoreNewer: true
        )))
        spy.pageHandler = { request in
            #expect(request.range == ChatMessageSequenceRange(lower: 101, upper: 101))
            return ChatMessagePageResult(messages: [missing], contiguousMessages: [missing],
                nextBoundarySeq: 101, unresolvedRanges: [])
        }
        let recovered = try await viewModel.loadMessagePage(direction: .newer, boundarySeq: previous.seq)
        #expect(recovered.map(\.seq) == [101])
        #expect(viewModel.liveMode == .live)
        #expect(viewModel.windowMaxSeq == 101)
    }

    @Test func catchingUpIncomingKeepsOnlyScalarHighWatermark() {
        let viewModel = makeViewModel()
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 10_010,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )

        var lastAction: ChatRoomViewModel.IncomingMessageAction?
        for seq in Int64(10_011)...Int64(20_010) {
            lastAction = viewModel.handleIncomingMessage(
                makeMessage(senderUID: "other", msg: "message", seq: seq)
            )
        }

        #expect(lastAction == .persistOnly)
        #expect(viewModel.liveMode == .catchingUp)
        #expect(viewModel.unreadCatchUpState.knownLatestSeq == 20_010)
        #expect(viewModel.unreadCatchUpState.unreadCount == 20_000)
    }

    @Test func initialEntryTailDoesNotShowLatestJumpWithoutRealtimeEvent() {
        let viewModel = makeViewModel(
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid")
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 10_010,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )

        #expect(viewModel.latestJumpPresentation.isVisible == false)
        #expect(viewModel.latestJumpPresentation.preview == nil)
        #expect(viewModel.latestJumpPresentation.unreadAccessibilityText == nil)
        #expect(viewModel.latestJumpPresentation.isLoading == false)
    }

    @Test func realtimeMessageShowsSenderAndContentUntilDismissed() throws {
        let viewModel = makeViewModel(
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid")
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )
        let message = makeMessage(senderUID: "sender-uid", msg: "새로 도착한 내용", seq: 101)

        _ = viewModel.handleIncomingMessage(message)
        let preview = try #require(viewModel.latestJumpPresentation.preview)
        #expect(viewModel.latestJumpPresentation.isVisible)
        #expect(preview.senderName == "sender")
        #expect(preview.text == "새로 도착한 내용")
        #expect(viewModel.dismissRealtimePreview(targetSeq: 101))
        #expect(viewModel.latestJumpPresentation.isVisible == false)
        #expect(viewModel.latestJumpPresentation.preview == nil)
        #expect(viewModel.readFrontierSeq == 10)
    }

    @Test func realtimeMessageUsesGenericSenderFallbackOnlyWhenNicknameIsMissing() throws {
        let viewModel = makeViewModel(
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid")
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )

        _ = viewModel.handleIncomingMessage(
            makeMessage(
                senderUID: "sender-uid",
                senderNickname: "   ",
                msg: "내용은 있어요",
                seq: 101
            )
        )

        let preview = try #require(viewModel.latestJumpPresentation.preview)
        #expect(preview.senderName == nil)
        #expect(preview.text == "내용은 있어요")
    }

    @Test func visibleReadRequiresContiguousLoadedRange() {
        let viewModel = makeViewModel()
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 20)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )

        let gapResult = viewModel.recordVisibleMessage(
            highestVisibleSeq: 20,
            contiguousLoadedThroughSeq: 10
        )
        let contiguousResult = viewModel.recordVisibleMessage(
            highestVisibleSeq: 15,
            contiguousLoadedThroughSeq: 15
        )

        #expect(gapResult == nil)
        #expect(contiguousResult == 15)
        #expect(viewModel.readFrontierSeq == 15)
        #expect(viewModel.finalLastReadSeqForSessionEnd() == 15)
    }

    @Test func hiddenSeqBetweenFrontierAndVisibleMessageKeepsReadRangeContiguous() {
        let visibilityStore = UserBlockVisibilityStore(blockedUserIDs: ["blocked"])
        let viewModel = makeViewModel(userBlockVisibilityStore: visibilityStore)
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [],
                readBoundarySeq: 10,
                latestSeq: 12,
                hasMoreOlder: true,
                hasMoreNewer: false
            ))
        )

        let admitted = viewModel.admitVisibleMessages(from: [
            makeMessage(senderUID: "blocked", msg: "숨김", seq: 11),
            makeMessage(senderUID: "visible", msg: "표시", seq: 12)
        ])
        let contiguous = viewModel.contiguousLoadedThroughSeq(
            visibleLoadedSeqs: Set(admitted.map(\.seq)),
            after: 10
        )

        #expect(admitted.map(\.seq) == [12])
        #expect(contiguous == 12)
    }

    @Test func latestJumpApprovesOnlyFrozenDisplayedTarget() throws {
        let viewModel = makeViewModel(
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid")
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )
        _ = viewModel.handleIncomingMessage(
            makeMessage(senderUID: "other", msg: "현재 realtime", seq: 100)
        )

        let request = try #require(viewModel.beginLatestJump())
        _ = viewModel.handleIncomingMessage(
            makeMessage(senderUID: "other", msg: "new", seq: 101)
        )

        #expect(viewModel.latestJumpPresentation.preview?.targetSeq == 100)

        let approved = viewModel.completeLatestJump(request, didDisplayTarget: true)

        #expect(approved)
        #expect(request.targetSeq == 100)
        #expect(viewModel.readFrontierSeq == 100)
        #expect(viewModel.unreadCatchUpState.unreadCount == 1)
        #expect(viewModel.liveMode == .catchingUp)
        #expect(viewModel.latestJumpPresentation.isVisible)
        #expect(viewModel.latestJumpPresentation.preview?.targetSeq == 101)
        #expect(viewModel.latestJumpPresentation.preview?.text == "new")
    }

    @Test func explicitLatestJumpPersistsFrozenTargetImmediately() async throws {
        let lifecycleUseCase = ChatRoomLifecycleUseCaseSpy()
        let readStateStore = ChatRoomReadStateStore()
        let viewModel = makeViewModel(
            lifecycleUseCase: lifecycleUseCase,
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid"),
            roomReadStateStore: readStateStore
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )
        _ = viewModel.handleIncomingMessage(
            makeMessage(senderUID: "other", msg: "현재 realtime", seq: 100)
        )

        let request = try #require(viewModel.beginLatestJump())
        #expect(viewModel.completeLatestJump(request, didDisplayTarget: true))
        try await viewModel.persistExplicitLatestJumpForCurrentUser()

        let call = try #require(lifecycleUseCase.lastReadSeqCalls.last)
        #expect(call.userUID == "me-uid")
        #expect(call.lastReadSeq == 100)
        let readbackCall = try #require(lifecycleUseCase.authoritativeLastReadSeqCalls.last)
        #expect(readbackCall.roomID == "room-1")
        #expect(readbackCall.userUID == "me-uid")
        #expect(readStateStore.snapshot(for: "room-1")?.lastReadSeq == 100)
    }

    @Test func failedExplicitReadPersistenceKeepsPendingAndDoesNotAdvanceSharedRead() async throws {
        let lifecycleUseCase = ChatRoomLifecycleUseCaseSpy()
        lifecycleUseCase.lastReadSeqError = MessageActionTestError.unimplemented
        let readStateStore = ChatRoomReadStateStore()
        let viewModel = makeViewModel(
            lifecycleUseCase: lifecycleUseCase,
            currentUserProvider: CurrentUserProviderStub(canonicalUserID: "me-uid"),
            roomReadStateStore: readStateStore
        )
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )
        _ = viewModel.handleIncomingMessage(
            makeMessage(senderUID: "other", msg: "현재 realtime", seq: 100)
        )

        let request = try #require(viewModel.beginLatestJump())
        #expect(viewModel.completeLatestJump(request, didDisplayTarget: true))
        do {
            try await viewModel.persistExplicitLatestJumpForCurrentUser()
            Issue.record("read persistence 실패가 전달되어야 합니다.")
        } catch {
            // 예상된 실패
        }

        #expect(viewModel.finalLastReadSeqForSessionEnd() == 100)
        #expect(readStateStore.snapshot(for: "room-1")?.lastReadSeq == 10)
        #expect(lifecycleUseCase.authoritativeLastReadSeqCalls.isEmpty)
    }

    @Test func failedLatestJumpKeepsFrontierAndAllowsRetry() throws {
        let viewModel = makeViewModel()
        viewModel.applyInitialMessageSyncState(
            ChatInitialSessionState(window: ChatInitialWindow(
                messages: [makeMessage(senderUID: "other", msg: "anchor", seq: 80)],
                readBoundarySeq: 10,
                latestSeq: 100,
                hasMoreOlder: true,
                hasMoreNewer: true
            ))
        )
        _ = viewModel.handleIncomingMessage(
            makeMessage(senderUID: "other", msg: "현재 realtime", seq: 100)
        )

        let first = try #require(viewModel.beginLatestJump())
        #expect(viewModel.failLatestJump(first))
        let retry = try #require(viewModel.beginLatestJump())

        #expect(viewModel.readFrontierSeq == 10)
        #expect(retry.targetSeq == 100)
        #expect(retry.generation != first.generation)
    }

    static func makeSearchTestViewModel(search: ChatSearchPresentationController) -> ChatRoomViewModel {
        Self().makeViewModel(search: search)
    }

    private func makeViewModel(
        room: ChatRoom? = nil,
        search: ChatSearchPresentationController? = nil,
        initialLoadUseCase: ChatInitialLoadUseCaseProtocol = ChatInitialLoadUseCaseStub(),
        messageUseCase: ChatRoomMessageUseCaseProtocol = ChatRoomMessageUseCaseSpy(),
        lifecycleUseCase: ChatRoomLifecycleUseCaseProtocol = ChatRoomLifecycleUseCaseSpy(),
        currentUserProvider: CurrentUserProviding = CurrentUserProviderStub(),
        joinedRoomsStore: JoinedRoomsSessionStoring? = nil,
        memberModerationUseCase: ChatRoomMemberModerationUseCaseProtocol? = nil,
        roomReadStateStore: ChatRoomReadStateStore? = nil,
        userBlockVisibilityStore: any UserBlockVisibilityChecking = UserBlockVisibilityStore(),
        networkStatusProvider: NetworkStatusProviding? = nil
    ) -> ChatRoomViewModel {
        ChatRoomViewModel(
            room: room ?? makeRoom(id: "room-1", creatorUID: "owner@example.com"),
            initialLoadUseCase: initialLoadUseCase,
            messageUseCase: messageUseCase,
            search: search ?? ChatSearchPresentationController(roomID: "room-1", session: ChatSearchSessionStub()) { _, _ in [] },
            lifecycleUseCase: lifecycleUseCase,
            realtimeUseCase: ChatRoomRealtimeUseCaseStub(),
            runtimeUseCase: ChatRoomRuntimeUseCaseStub(),
            currentUserProvider: currentUserProvider,
            joinedRoomsStore: joinedRoomsStore,
            roomReadStateStore: roomReadStateStore,
            userBlockVisibilityStore: userBlockVisibilityStore,
            memberModerationUseCase: memberModerationUseCase,
            networkStatusProvider: networkStatusProvider
        )
    }

    private func makeRoom(
        id: String,
        creatorUID: String,
        lastMessage: String? = nil,
        lastMessageSenderUID: String? = nil,
        seq: Int64 = 0
    ) -> ChatRoom {
        ChatRoom(
            id: id,
            roomName: "Test Room",
            roomDescription: "Test Description",
            participants: ["me-uid", "sender-uid"],
            creatorUID: creatorUID,
            createdAt: Date(timeIntervalSince1970: 0),
            thumbPath: nil,
            originalPath: nil,
            lastMessageAt: nil,
            lastMessage: lastMessage,
            lastMessageSenderUID: lastMessageSenderUID,
            seq: seq,
            isClosed: false,
            activeAnnouncementID: nil,
            activeAnnouncement: nil,
            announcementUpdatedAt: nil
        )
    }

    private func makeMessage(
        senderUID: String,
        senderNickname: String = "sender",
        msg: String?,
        seq: Int64 = 1
    ) -> ChatMessage {
        ChatMessage(
            ID: "message-1",
            seq: seq,
            roomID: "room-1",
            senderUID: senderUID,
            senderNickname: senderNickname,
            senderAvatarPath: nil,
            msg: msg,
            sentAt: Date(timeIntervalSince1970: 123),
            attachments: [],
            replyPreview: nil
        )
    }
}

private final class PageNetworkStatusStub: NetworkStatusProviding {
    private let subject = CurrentValueSubject<NetworkStatus, Never>(.offline)
    var currentStatus: NetworkStatus { subject.value }
    var statusPublisher: AnyPublisher<NetworkStatus, Never> { subject.eraseToAnyPublisher() }
    func startMonitoring() {}
    func stopMonitoring() {}
    func setOnline(_ online: Bool) {
        subject.send(NetworkStatus(isOnline: online, isExpensive: false, isConstrained: false,
            accessClass: online ? .wifi : .unknown, updatedAt: Date()))
    }
}

private final class ChatRoomMessageUseCaseSpy: ChatRoomMessageUseCaseProtocol {
    var pageHandler: ((ChatMessagePageRequest) async throws -> ChatMessagePageResult)?
    private(set) var pageRequests: [ChatMessagePageRequest] = []
    func loadMessagePage(_ request: ChatMessagePageRequest) async throws -> ChatMessagePageResult {
        pageRequests.append(request)
        guard let pageHandler else { throw MessageActionTestError.unimplemented }
        return try await pageHandler(request)
    }
    private(set) var deletedMessages: [ChatMessage] = []
    private(set) var deletedRooms: [ChatRoom] = []

    func makeTextMessage(text: String, replyPreview: ReplyPreview?, room: ChatRoom) -> ChatMessage? {
        nil
    }

    func sendPreparedMessage(
        _ message: ChatMessage,
        room: ChatRoom
    ) async throws -> ChatMessageSendReceipt {
        ChatMessageSendReceipt(roomID: room.id, messageID: message.ID, seq: 42)
    }

    func loadMessagesAroundAnchor(
        room: ChatRoom,
        anchor: ChatMessage,
        beforeLimit: Int,
        afterLimit: Int
    ) async throws -> [ChatMessage] {
        throw MessageActionTestError.unimplemented
    }

    func loadOlderMessages(room: ChatRoom, before messageID: String?) async throws -> [ChatMessage] {
        throw MessageActionTestError.unimplemented
    }

    func loadNewerMessages(room: ChatRoom, after messageID: String?) async throws -> [ChatMessage] {
        throw MessageActionTestError.unimplemented
    }

    func loadLatestMessageWindow(room: ChatRoom, targetSeq: Int64) async throws -> ChatLatestMessageWindow {
        throw MessageActionTestError.unimplemented
    }

    func handleIncomingMessage(_ message: ChatMessage, room: ChatRoom) async throws {
        throw MessageActionTestError.unimplemented
    }

    func deleteMessage(message: ChatMessage, room: ChatRoom) async throws {
        deletedMessages.append(message)
        deletedRooms.append(room)
    }
}

private final class ChatRoomLifecycleUseCaseSpy: ChatRoomLifecycleUseCaseProtocol {
    struct SetAnnouncementCall {
        let roomID: String
        let messageID: String?
        let payload: AnnouncementPayload?
    }

    struct LastReadSeqCall {
        let roomID: String
        let userUID: String
        let lastReadSeq: Int64
    }

    struct AuthoritativeLastReadSeqCall {
        let roomID: String
        let userUID: String
    }

    private(set) var setAnnouncementCalls: [SetAnnouncementCall] = []
    private(set) var lastReadSeqCalls: [LastReadSeqCall] = []
    private(set) var authoritativeLastReadSeqCalls: [AuthoritativeLastReadSeqCall] = []
    var lastReadSeqError: Error?
    var authoritativeLastReadSeq: Int64? = 100

    @MainActor
    func handleRoomSaved(roomID: String) {}

    @MainActor
    func joinRoom(roomID: String) async throws -> ChatRoom {
        throw MessageActionTestError.unimplemented
    }

    func updateLastReadSeq(roomID: String, userUID: String, lastReadSeq: Int64) async throws {
        if let lastReadSeqError {
            throw lastReadSeqError
        }
        lastReadSeqCalls.append(
            LastReadSeqCall(
                roomID: roomID,
                userUID: userUID,
                lastReadSeq: lastReadSeq
            )
        )
    }

    func fetchAuthoritativeLastReadSeq(roomID: String, userUID: String) async throws -> Int64? {
        authoritativeLastReadSeqCalls.append(
            AuthoritativeLastReadSeqCall(roomID: roomID, userUID: userUID)
        )
        return authoritativeLastReadSeq
    }

    @MainActor
    func setActiveAnnouncement(roomID: String, messageID: String?, payload: AnnouncementPayload?) async throws {
        setAnnouncementCalls.append(
            SetAnnouncementCall(
                roomID: roomID,
                messageID: messageID,
                payload: payload
            )
        )
    }

    @MainActor
    func clearActiveAnnouncement(roomID: String) async throws {}
}

private struct ChatInitialLoadUseCaseStub: ChatInitialLoadUseCaseProtocol {
    var events: [ChatInitialLoadEvent] = []
    func execute(
        room: ChatRoom,
        isParticipant: Bool
    ) -> AsyncStream<ChatInitialLoadEvent> {
        AsyncStream { continuation in
            events.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }
}

@MainActor private final class ChatSearchSessionStub: ChatRoomSearchSessionUseCaseProtocol {
    var snapshot: ChatSearchSessionSnapshot? { nil }
    func observe(_ callback: @escaping @MainActor (ChatSearchSessionSnapshot?) -> Void) -> UUID { callback(nil); return UUID() }
    func removeObserver(_ id: UUID) {}
    func search(roomID: String, keyword: String) {}
    func continueSearch(session: ChatSearchSessionIdentity) {}
    func prefetchIfNeeded(session: ChatSearchSessionIdentity) {}
    func prepareNavigation(session: ChatSearchSessionIdentity, direction: ChatSearchDirection) async throws -> ChatSearchPendingNavigation? { nil }
    func commitNavigation(_ navigation: ChatSearchPendingNavigation) async throws {}
    func cancel(session: ChatSearchSessionIdentity) async {}
    func retry() {}
    func setForeground(_ foreground: Bool) {}
    func stop() {}
}

@MainActor
private struct ChatRoomRuntimeUseCaseStub: ChatRoomRuntimeUseCaseProtocol {
    func observeRoomClosed(
        roomID: String,
        onClosed: @escaping (RealtimeRoomClosureEvent) -> Void
    ) -> ChatRoomRuntimeSubscription {
        ChatRoomRuntimeSubscription()
    }

    func observeRoomMembershipRemoved(
        roomID: String,
        onRemoved: @escaping (RealtimeRoomMembershipRemovalEvent) -> Void
    ) -> ChatRoomRuntimeSubscription {
        ChatRoomRuntimeSubscription()
    }

    func enterVisibleRoom(roomID: String) {}

    func leaveVisibleRoom(roomID: String) {}

    func cleanTransientLocalRoomData(roomID: String) async {}
}

private struct ChatRoomRealtimeUseCaseStub: ChatRoomRealtimeUseCaseProtocol {
    func openMessageStream(
        roomID: String,
        baselineSeq: Int64
    ) async throws -> ChatRoomRealtimeSession {
        ChatRoomRealtimeSession(
            roomID: roomID,
            messages: AsyncStream { continuation in
                continuation.finish()
            },
            close: {}
        )
    }
}

private enum MessageActionTestError: Error {
    case unimplemented
}

private struct DelayedRoomAccess: ChatRoomMemberModerationUseCaseProtocol {
    let receive: () async -> ChatRoomAccessStatus

    func loadMyRoomAccess(roomID: String) async throws -> ChatRoomAccessStatus { await receive() }
    func removeMember(roomID: String, targetUID: String, reasonCode: String) async throws -> ChatRoomMemberRemovalReceipt {
        throw MessageActionTestError.unimplemented
    }
    func loadBans(roomID: String, cursor: String?) async throws -> ChatRoomBanPage { throw MessageActionTestError.unimplemented }
    func unban(roomID: String, token: String) async throws { throw MessageActionTestError.unimplemented }
}

private struct CurrentUserProviderStub: CurrentUserProviding {
    var email: String = "me@example.com"
    var canonicalUserID: String = "user-1"
    var nickname: String? = "me"
    var avatarPath: String? = nil
    var profile: UserPublicProfile? = nil
}
