//
//  RoomSearchViewModelTests.swift
//  OutPickTests
//
//  Created by Codex on 6/30/26.
//

import Foundation
import Testing
@testable import OutPick

struct RoomSearchViewModelTests {
    @MainActor
    @Test func switchingAccountsKeepsEachRecentSearchListPrivate() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = RoomRecentSearchStore(defaults: defaults)
        let first = openSearch(store, accountID: "A")
        first.recordRecentSearch("tata")

        let second = openSearch(store, accountID: "B")
        #expect(second.state.recentSearches.isEmpty)
        second.recordRecentSearch("QA-G-A1")

        let returned = openSearch(RoomRecentSearchStore(defaults: defaults), accountID: "A")
        #expect(returned.state.recentSearches == ["tata"])
        #expect(openSearch(store, accountID: "B").state.recentSearches == ["QA-G-A1"])
    }

    @MainActor
    @Test func disablingSearchOnlyClearsTheCurrentAccount() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomRecentSearchStore(defaults: defaults)
        let a = openSearch(store, accountID: "A")
        a.recordRecentSearch("first")
        a.recordRecentSearch("second")
        a.recordRecentSearch(" first ")
        #expect(a.state.recentSearches == ["first", "second"])
        a.removeRecentSearch(at: 1)
        #expect(a.state.recentSearches == ["first"])
        let b = openSearch(store, accountID: "B")
        b.recordRecentSearch("other")
        b.setRecentSearchEnabled(false)
        b.recordRecentSearch("ignored")
        #expect(b.state.recentSearches.isEmpty)
        #expect(openSearch(store, accountID: "A").state.recentSearches == ["first"])
        let resumed = openSearch(store, accountID: "B")
        #expect(!resumed.state.isRecentSearchEnabled)
        #expect(resumed.state.recentSearches.isEmpty)
        resumed.setRecentSearchEnabled(true)
        resumed.recordRecentSearch("new")
        #expect(openSearch(store, accountID: "B").state.recentSearches == ["new"])
    }

    @MainActor
    @Test func legacySearchesAreDiscardedAndDisabledDefaultSurvivesRestarts() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["unowned"], forKey: "recentSearches")
        defaults.set(false, forKey: "isRecentSearchEnabled")
        let a = openSearch(RoomRecentSearchStore(defaults: defaults), accountID: "A")
        #expect(!a.state.isRecentSearchEnabled)
        #expect(a.state.recentSearches.isEmpty)
        #expect(defaults.object(forKey: "recentSearches") == nil)
        #expect(defaults.object(forKey: "isRecentSearchEnabled") == nil)
        a.setRecentSearchEnabled(true)
        a.recordRecentSearch("new")
        let restarted = RoomRecentSearchStore(defaults: defaults)
        let b = openSearch(restarted, accountID: "B")
        #expect(!b.state.isRecentSearchEnabled)
        #expect(b.state.recentSearches.isEmpty)
        let returned = openSearch(restarted, accountID: "A")
        #expect(returned.state.isRecentSearchEnabled)
        #expect(returned.state.recentSearches == ["new"])
    }

    @MainActor
    @Test func staleScreensCannotRestoreHistoryAfterSwitchOrDeletion() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomRecentSearchStore(defaults: defaults)
        let first = openSearch(store, accountID: "A")
        first.recordRecentSearch("old")
        let b = openSearch(store, accountID: "B")
        b.recordRecentSearch("other")
        let returned = openSearch(store, accountID: "A")
        returned.removeRecentSearch(at: 0)
        returned.recordRecentSearch("new")
        first.setRecentSearchEnabled(false)
        first.recordRecentSearch("late")
        first.removeRecentSearch(at: 0)
        #expect(first.selectRecentSearch(at: 0) == nil)
        let saved = openSearch(store, accountID: "A")
        #expect(saved.state.recentSearches == ["new"])
        store.recordConfirmedDeletion(accountID: "A")
        saved.recordRecentSearch("late")
        #expect(openSearch(store, accountID: "A").state.recentSearches.isEmpty)
        #expect(openSearch(store, accountID: "B").state.recentSearches == ["other"])
    }

    @MainActor
    @Test func missingAccountCannotUseSharedKeys() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["unowned"], forKey: "recentSearches")
        let viewModel = openSearch(RoomRecentSearchStore(defaults: defaults), accountID: " ")
        viewModel.setRecentSearchEnabled(true)
        viewModel.recordRecentSearch("new")
        #expect(viewModel.state.recentSearches.isEmpty)
        #expect(defaults.stringArray(forKey: "recentSearches") == ["unowned"])
    }

    @MainActor
    @Test func selectingADeletedTermInAnotherScreenDoesNotRestoreIt() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomRecentSearchStore(defaults: defaults)
        let session = try #require(store.beginSession(accountID: "A"))
        let first = RoomSearchViewModel(useCase: RoomSearchUseCaseSpy(), recentSearchSession: session)
        let second = RoomSearchViewModel(useCase: RoomSearchUseCaseSpy(), recentSearchSession: session)
        first.recordRecentSearch("old")
        second.loadInitialState()
        second.removeRecentSearch(at: 0)
        #expect(first.selectRecentSearch(at: 0) == nil)
        #expect(session.load()?.searches.isEmpty == true)
    }

    @MainActor
    @Test func interruptedCleanupOnlyRemovesTheRecordedAccountOnce() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RoomRecentSearchStore(defaults: defaults)
        let a = openSearch(store, accountID: "A")
        a.recordRecentSearch("old")
        let b = openSearch(store, accountID: "B")
        b.recordRecentSearch("other")
        let key = "chat.recentSearch.pendingDeletionAccountID"
        defaults.set("A", forKey: key)
        let restarted = RoomRecentSearchStore(defaults: defaults)
        restarted.resumePendingDeletion()
        #expect(defaults.object(forKey: key) == nil)
        #expect(openSearch(restarted, accountID: "B").state.recentSearches == ["other"])
        let returned = openSearch(restarted, accountID: "A")
        #expect(returned.state.recentSearches.isEmpty)
        returned.recordRecentSearch("new")
        defaults.set(true, forKey: "AccountDeletionLocalCleanupPending")
        restarted.resumePendingDeletion()
        #expect(openSearch(restarted, accountID: "A").state.recentSearches == ["new"])
        #expect(openSearch(restarted, accountID: "B").state.recentSearches == ["other"])
    }

    @MainActor
    @Test func deletionBeforeFirstSearchPreservesLegacyOptOutForOtherAccounts() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["unowned"], forKey: "recentSearches")
        defaults.set(false, forKey: "isRecentSearchEnabled")
        let store = RoomRecentSearchStore(defaults: defaults)
        store.recordConfirmedDeletion(accountID: "A")
        let b = openSearch(store, accountID: "B")
        #expect(!b.state.isRecentSearchEnabled)
        #expect(b.state.recentSearches.isEmpty)
        #expect(defaults.object(forKey: "recentSearches") == nil)
    }

    @MainActor
    private func openSearch(_ store: RoomRecentSearchStore, accountID: String) -> RoomSearchViewModel {
        let viewModel = RoomSearchViewModel(
            useCase: RoomSearchUseCaseSpy(),
            recentSearchSession: store.beginSession(accountID: accountID)
        )
        viewModel.loadInitialState()
        return viewModel
    }

    @MainActor
    @Test func latestSearchResultWinsWhenQueriesChangeQuickly() async throws {
        let firstRoom = makeRoom(id: "room-a", name: "Alpha")
        let latestRoom = makeRoom(id: "room-ab", name: "Alpha Beta")
        let useCase = RoomSearchUseCaseSpy()
        useCase.searchHandler = { keyword, _, _ in
            if keyword == "a" {
                try await Task.sleep(nanoseconds: 200_000_000)
                return RoomSearchPage(rooms: [firstRoom], hasMore: false)
            }
            return RoomSearchPage(rooms: [latestRoom], hasMore: false)
        }
        let viewModel = RoomSearchViewModel(useCase: useCase, recentSearchSession: nil)

        viewModel.submitSearchText("a")
        viewModel.submitSearchText("ab")

        try await waitUntil {
            viewModel.state.searchResults.map(\.id) == ["room-ab"]
        }
        #expect(viewModel.state.query == "ab")
        #expect(viewModel.state.isLoading == false)
        #expect(viewModel.state.errorMessage == nil)
    }

    @MainActor
    @Test func emptyQueryClearsSearchState() async throws {
        let room = makeRoom(id: "room-1", name: "Denim")
        let useCase = RoomSearchUseCaseSpy()
        useCase.searchHandler = { _, _, _ in
            RoomSearchPage(rooms: [room], hasMore: true)
        }
        let viewModel = RoomSearchViewModel(useCase: useCase, recentSearchSession: nil)

        viewModel.submitSearchText("denim")
        try await waitUntil {
            viewModel.state.searchResults.map(\.id) == ["room-1"]
        }
        viewModel.submitSearchText(" ")

        #expect(viewModel.state.query == "")
        #expect(viewModel.state.searchResults.isEmpty)
        #expect(viewModel.state.isLoading == false)
        #expect(viewModel.state.isLoadingMore == false)
        #expect(viewModel.state.hasMore == false)
        #expect(viewModel.state.hasSearched == false)
    }

    @MainActor
    @Test func loadMoreDeduplicatesRoomsAndIgnoresConcurrentRequests() async throws {
        let firstRoom = makeRoom(id: "room-1", name: "Minimal")
        let secondRoom = makeRoom(id: "room-2", name: "Street")
        let useCase = RoomSearchUseCaseSpy()
        useCase.searchHandler = { _, _, _ in
            RoomSearchPage(rooms: [firstRoom], hasMore: true)
        }
        useCase.loadMoreHandler = { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return RoomSearchPage(rooms: [firstRoom, secondRoom], hasMore: false)
        }
        let viewModel = RoomSearchViewModel(useCase: useCase, recentSearchSession: nil)

        viewModel.submitSearchText("style")
        try await waitUntil {
            viewModel.state.searchResults.map(\.id) == ["room-1"]
        }

        viewModel.loadMore()
        viewModel.loadMore()

        try await waitUntil {
            viewModel.state.searchResults.map(\.id) == ["room-1", "room-2"]
        }
        #expect(useCase.loadMoreRequests.count == 1)
        #expect(viewModel.state.hasMore == false)
        #expect(viewModel.state.isLoadingMore == false)
    }
}

struct ChatRoomSearchIndexTests {
    @MainActor
    @Test func koreanRoomNameMatchesSingleCharacterAndPrefixQueries() {
        let room = makeRoom(id: "hatching-room", name: "해칭룸 룩북 공유방")

        #expect(ChatRoomSearchIndex.queryToken(for: "해")?.field == "roomSearchChars")
        #expect(ChatRoomSearchIndex.queryToken(for: "해")?.token == "해")
        #expect(ChatRoomSearchIndex.queryToken(for: "해칭")?.field == "roomSearchNgrams2")
        #expect(ChatRoomSearchIndex.queryToken(for: "해칭")?.token == "해칭")
        #expect(ChatRoomSearchIndex.contains(room: room, keyword: "해"))
        #expect(ChatRoomSearchIndex.contains(room: room, keyword: "해칭"))
        #expect(ChatRoomSearchIndex.contains(room: room, keyword: "해칭룸"))
    }
}

@MainActor
private func makeRoom(id: String, name: String, description: String = "") -> ChatRoom {
    ChatRoom(
        id: id,
        roomName: name,
        roomDescription: description,
        participants: [],
        creatorUID: "owner@example.com",
        createdAt: Date(timeIntervalSince1970: 0),
        thumbPath: nil,
        originalPath: nil,
        lastMessageAt: Date(timeIntervalSince1970: 10),
        lastMessage: nil,
        lastMessageSenderUID: nil
    )
}

@MainActor
private func waitUntil(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    condition: @escaping @MainActor () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutNanoseconds) / 1_000_000_000)
    while !condition() {
        if Date() >= deadline {
            Issue.record("조건을 시간 안에 만족하지 못했습니다.")
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

private final class RoomSearchUseCaseSpy: RoomSearchUseCaseProtocol {
    var searchRequests: [(keyword: String, limit: Int, reset: Bool)] = []
    var loadMoreRequests: [Int] = []

    var searchHandler: (String, Int, Bool) async throws -> RoomSearchPage = { _, _, _ in
        RoomSearchPage(rooms: [], hasMore: false)
    }
    var loadMoreHandler: (Int) async throws -> RoomSearchPage = { _ in
        RoomSearchPage(rooms: [], hasMore: false)
    }

    func searchRooms(keyword: String, limit: Int, reset: Bool) async throws -> RoomSearchPage {
        searchRequests.append((keyword, limit, reset))
        return try await searchHandler(keyword, limit, reset)
    }

    func loadMoreSearchRooms(limit: Int) async throws -> RoomSearchPage {
        loadMoreRequests.append(limit)
        return try await loadMoreHandler(limit)
    }
}
