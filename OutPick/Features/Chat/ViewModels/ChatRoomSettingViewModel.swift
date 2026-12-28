//
//  ChatRoomSettingViewModel.swift
//  OutPick
//
//  Created by Codex on 3/7/26.
//

import Foundation
import UIKit
import Combine

enum ChatRoomParticipantAction: Equatable {
    case assignModerator
    case revokeModerator
    case resignModerator
    case removeFromRoom
}

enum ChatRoomParticipantActionPolicy {
    static func actions(
        actorRole: ChatRoomMemberRole?,
        actorUserID: String,
        target: ChatRoomParticipant,
        isEnabled: Bool,
        isModeratorDelegationEnabled: Bool = true
    ) -> [ChatRoomParticipantAction] {
        guard isEnabled else { return [] }
        switch (actorRole, target.role, target.userID == actorUserID) {
        case (.owner, .member, false):
            return isModeratorDelegationEnabled ?
                [.assignModerator, .removeFromRoom] : [.removeFromRoom]
        case (.owner, .moderator, false):
            return [.revokeModerator, .removeFromRoom]
        case (.moderator, .moderator, true):
            return [.resignModerator]
        case (.moderator, .member, false):
            return [.removeFromRoom]
        default:
            return []
        }
    }
}

@MainActor
final class ChatRoomSettingViewModel {
    struct GalleryItemModel {
        let id: String
        let image: UIImage
        let isVideo: Bool
        let sentAt: Date
        let thumbnailPath: String?
        let originalPath: String?
        let videoPath: String?
        let generationThumb: String?
        let generationOriginal: String?
        let mediaExpiresAt: Date?
        var playbackResource: ChatVideoPlaybackResource? = nil
    }

    private struct MaterializedMedia {
        let item: ChatRoomSettingMediaItem
        let image: UIImage
    }

    @Published private(set) var roomInfo: ChatRoom
    @Published private(set) var mediaItems: [ChatRoomSettingMediaItem]
    @Published private(set) var participants: [ChatRoomParticipant]
    @Published private(set) var roleState: ChatRoomRoleSessionState

    var localUsers: [LocalChatUser] { participants.map(\.user) }

    var participantsHasMore: Bool { participantsHasMoreStorage }
    var participantsIsLoading: Bool { participantsIsLoadingStorage }
    var mediaHasMore: Bool { mediaHasMoreStorage }
    var mediaIsLoading: Bool { mediaIsLoadingStorage }

    private let loadParticipantsUseCase: LoadChatRoomParticipantsUseCaseProtocol
    private let loadMediaUseCase: LoadChatRoomMediaUseCaseProtocol
    private let exitUseCase: ChatRoomExitUseCaseProtocol
    private let memberModerationUseCase: ChatRoomMemberModerationUseCaseProtocol
    private let manageRoleUseCase: ManageChatRoomRoleUseCaseProtocol
    private let roleSession: ChatRoomRoleSession
    private let currentUserID: String
    private let attachmentImageLoader: ChatAttachmentImageLoading
    private let networkStatusProvider: NetworkStatusProviding
    private let isModeratorDelegationEnabled: Bool
    private let mediaThumbMaxBytes = ChatPhotoSizePolicy.maximumFileBytes

    private var participantsIsLoadingStorage: Bool
    private var participantsHasMoreStorage: Bool

    private var mediaIsLoadingStorage: Bool = false
    private var mediaHasMoreStorage: Bool = false
    private var galleryItemsByID: [String: GalleryItemModel] = [:]
    private var gallerySources: [String: ChatRoomSettingMediaItem] = [:]
    var knownGalleryItems: [ChatRoomSettingMediaItem] { gallerySources.values.filter { !$0.isExpired } }
    var confirmMedia: (([ChatRoomSettingMediaItem]) async throws -> [ChatRoomSettingMediaItem])?
    private var cancellables = Set<AnyCancellable>()

    init(
        room: ChatRoom,
        initialParticipants: ChatRoomParticipantsLoadResult,
        attachmentImageLoader: ChatAttachmentImageLoading,
        loadParticipantsUseCase: LoadChatRoomParticipantsUseCaseProtocol,
        loadMediaUseCase: LoadChatRoomMediaUseCaseProtocol,
        exitUseCase: ChatRoomExitUseCaseProtocol,
        memberModerationUseCase: ChatRoomMemberModerationUseCaseProtocol,
        manageRoleUseCase: ManageChatRoomRoleUseCaseProtocol,
        roleSession: ChatRoomRoleSession,
        currentUserID: String,
        networkStatusProvider: NetworkStatusProviding,
        isModeratorDelegationEnabled: Bool
    ) {
        self.roomInfo = room
        self.mediaItems = []
        self.participants = initialParticipants.participants
        self.roleState = roleSession.state
        self.participantsIsLoadingStorage = true
        self.participantsHasMoreStorage = initialParticipants.hasMore
        self.attachmentImageLoader = attachmentImageLoader
        self.loadParticipantsUseCase = loadParticipantsUseCase
        self.loadMediaUseCase = loadMediaUseCase
        self.exitUseCase = exitUseCase
        self.memberModerationUseCase = memberModerationUseCase
        self.manageRoleUseCase = manageRoleUseCase
        self.roleSession = roleSession
        self.currentUserID = currentUserID
        self.networkStatusProvider = networkStatusProvider
        self.isModeratorDelegationEnabled = isModeratorDelegationEnabled
        roleSession.$state
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                self.roleState = state
                self.applyCurrentUserRole(state.role)
            }
            .store(in: &cancellables)
    }

    func updateRoomInfo(_ room: ChatRoom) {
        roomInfo = room
    }

    func leaveOrCloseRoom() async throws -> ChatRoomExitResult {
        try await exitUseCase.leaveOrClose(room: roomInfo)
    }

    var eligibleOwnershipSuccessors: [ChatRoomParticipant] {
        guard isModeratorDelegationEnabled else { return [] }
        return participants.filter { $0.role == .moderator }
            .sorted {
                let lhsDate = $0.moderatorSince ?? .distantFuture
                let rhsDate = $1.moderatorSince ?? .distantFuture
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return $0.userID < $1.userID
            }
    }

    func transferOwnershipAndLeave(to participant: ChatRoomParticipant) async throws -> ChatRoomExitResult {
        let result = try await exitUseCase.transferOwnershipAndLeave(
            room: roomInfo,
            successorUID: participant.userID
        )
        roleSession.applyConfirmedCurrentRole(nil)
        return result
    }

    func removeParticipant(_ user: LocalChatUser, reasonCode: String) async throws {
        let receipt = try await memberModerationUseCase.removeMember(
            roomID: roomInfo.id,
            targetUID: user.userID,
            reasonCode: reasonCode
        )
        participants.removeAll { $0.userID == user.userID }
        roomInfo.memberCount = receipt.memberCount
    }

    var isRoleManagementEnabled: Bool {
        roleState.isManagementEnabled && networkStatusProvider.currentStatus.isOnline
    }

    func actions(for participant: ChatRoomParticipant) -> [ChatRoomParticipantAction] {
        ChatRoomParticipantActionPolicy.actions(
            actorRole: roleState.role,
            actorUserID: currentUserID,
            target: participant,
            isEnabled: isRoleManagementEnabled,
            isModeratorDelegationEnabled: isModeratorDelegationEnabled
        )
    }

    func assignModerator(_ participant: ChatRoomParticipant) async throws {
        let receipt = try await manageRoleUseCase.assignModerator(
            roomID: roomInfo.id,
            targetUID: participant.userID
        )
        updateParticipantRole(userID: participant.userID, role: .moderator, moderatorSince: Date())
        roomInfo.memberCount = receipt.memberCount ?? roomInfo.memberCount
    }

    func revokeModerator(_ participant: ChatRoomParticipant) async throws {
        _ = try await manageRoleUseCase.revokeModerator(
            roomID: roomInfo.id,
            targetUID: participant.userID
        )
        updateParticipantRole(userID: participant.userID, role: .member, moderatorSince: nil)
    }

    func resignModerator() async throws {
        _ = try await manageRoleUseCase.resignModerator(roomID: roomInfo.id)
        roleSession.applyConfirmedCurrentRole(.member)
    }

    func loadInitialParticipants() async {
        participantsIsLoadingStorage = true
        defer { participantsIsLoadingStorage = false }

        do {
            let room = roomInfo
            let localResult = try loadParticipantsUseCase.loadLocalInitial(room: room)
            participantsHasMoreStorage = localResult.hasMore
            participants = localResult.participants

            guard networkStatusProvider.currentStatus.isOnline else { return }

            let reconciledResult = try await loadParticipantsUseCase.reconcileInitial(room: room)
            participantsHasMoreStorage = reconciledResult.hasMore
            participants = reconciledResult.participants
        } catch {
            print("❌ 초기 참여자 로드 실패:", error)
        }
    }

    func reconcileParticipantsAfterRoleEvent() async {
        guard networkStatusProvider.currentStatus.isOnline,
              !participantsIsLoadingStorage else { return }
        participantsIsLoadingStorage = true
        defer { participantsIsLoadingStorage = false }

        do {
            let result = try await loadParticipantsUseCase.reconcileInitial(room: roomInfo)
            participantsHasMoreStorage = result.hasMore
            participants = result.participants
        } catch {
            print("❌ 역할 변경 후 참여자 동기화 실패:", error)
        }
    }

    func loadMoreParticipantsIfNeeded() async {
        guard participantsHasMoreStorage, !participantsIsLoadingStorage else { return }
        participantsIsLoadingStorage = true
        defer { participantsIsLoadingStorage = false }

        do {
            let result = try await loadParticipantsUseCase.loadMore(room: roomInfo)
            participantsHasMoreStorage = result.hasMore

            if !result.participants.isEmpty {
                mergeParticipants(result.participants)
            }
        } catch {
            print("❌ 참여자 추가 로드 실패:", error)
        }
    }

    func loadInitialMedia() async {
        guard !mediaIsLoadingStorage else { return }
        mediaIsLoadingStorage = true
        defer { mediaIsLoadingStorage = false }

        do {
            let result = try await loadMediaUseCase.loadInitial(room: roomInfo)
            gallerySources = Dictionary(result.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            mediaHasMoreStorage = result.hasMore
            let confirmed = try await confirmMedia?(result.items) ?? result.items
            let uniqueItems = Self.uniqueMediaItems(from: confirmed)
            mediaItems = uniqueItems
            syncGalleryCache(with: uniqueItems)
        } catch {
            print("❌ 초기 미디어 로드 실패:", error)
        }
    }

    func loadMoreMediaIfNeeded() async {
        guard mediaHasMoreStorage, !mediaIsLoadingStorage else { return }
        mediaIsLoadingStorage = true
        defer { mediaIsLoadingStorage = false }

        do {
            let result = try await loadMediaUseCase.loadMore(room: roomInfo)
            mediaHasMoreStorage = result.hasMore

            guard !result.items.isEmpty else { return }

            for item in result.items { gallerySources[item.id] = item }
            let confirmed = try await confirmMedia?(result.items) ?? result.items
            mediaItems = Self.mergeMediaItems(existing: mediaItems, appending: confirmed)
            syncGalleryCache(with: mediaItems)
        } catch {
            print("❌ 미디어 추가 로드 실패:", error)
        }
    }

    func purgeExpiredMediaItems() {
        let available = mediaItems.filter { !$0.isExpired }
        syncGalleryCache(with: available)
        if available.count != mediaItems.count { mediaItems = available }
    }

    func updateGalleryItems(previous: [ChatRoomSettingMediaItem], current: [ChatRoomSettingMediaItem]) -> Set<String> {
        let ids = Set(previous.map(\.id))
        let known = ids.intersection(gallerySources.keys)
        let updated = current.filter { known.contains($0.id) }
        let changed = Set(mediaItems.filter { known.contains($0.id) && !updated.contains($0) }.map(\.id))
        for id in changed { galleryItemsByID[id] = nil }
        for item in updated { gallerySources[item.id] = item }
        let remaining = mediaItems.filter { !known.contains($0.id) }
        if !changed.isEmpty || updated.count != mediaItems.count - remaining.count {
            mediaItems = Self.mergeMediaItems(existing: remaining, appending: updated)
        }
        return changed
    }

    func thumbnailImage(for item: ChatRoomSettingMediaItem) async -> UIImage? {
        guard !item.isExpired else {
            galleryItemsByID[item.id] = nil
            return nil
        }
        if let cached = galleryItemsByID[item.id] {
            return cached.image
        }

        guard let materialized = await materializeMediaThumb(for: item) else {
            return nil
        }
        guard !item.isExpired else { return nil }

        guard mediaItems.contains(item) else { return nil }
        let galleryItem = makeGalleryItem(from: materialized)
        galleryItemsByID[item.id] = galleryItem
        return galleryItem.image
    }

    func buildGalleryItems() async -> [GalleryItemModel] {
        let items = mediaItems.filter { !$0.isExpired }
        let validIDs = Set(items.map(\.id))
        galleryItemsByID = galleryItemsByID.filter { validIDs.contains($0.key) }
        let missingItems = items.filter { galleryItemsByID[$0.id] == nil }

        if !missingItems.isEmpty {
            let materialized = await materializeMediaThumbs(for: missingItems)
            for media in materialized {
                guard !media.item.isExpired, mediaItems.contains(media.item) else { continue }
                galleryItemsByID[media.item.id] = makeGalleryItem(from: media)
            }
        }

        return items.compactMap { galleryItemsByID[$0.id] }
    }

    private func materializeMediaThumbs(for items: [ChatRoomSettingMediaItem]) async -> [MaterializedMedia] {
        guard !items.isEmpty else { return [] }

        return await withTaskGroup(of: (Int, MaterializedMedia?).self, returning: [MaterializedMedia].self) { group in
            for (index, item) in items.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (index, nil) }
                    let materialized = await self.materializeMediaThumb(for: item)
                    return (index, materialized)
                }
            }

            var ordered = Array<MaterializedMedia?>(repeating: nil, count: items.count)
            for await (index, materialized) in group {
                ordered[index] = materialized
            }
            return ordered.compactMap { $0 }
        }
    }

    private func materializeMediaThumb(for item: ChatRoomSettingMediaItem) async -> MaterializedMedia? {
        guard !item.isExpired else { return nil }
        for path in item.previewPaths {
            let resource = mediaCacheResource(for: path, item: item)
            if let image = await attachmentImageLoader.cachedImage(for: resource), !item.isExpired {
                let composed = item.isVideo ? Self.drawPlayBadge(on: image) : image
                return MaterializedMedia(item: item, image: composed)
            }
        }

        for path in item.previewPaths {
            do {
                let resource = mediaCacheResource(for: path, item: item)
                let image = try await attachmentImageLoader.loadImage(for: resource, maxBytes: mediaThumbMaxBytes)
                guard !item.isExpired else { return nil }
                let composed = item.isVideo ? Self.drawPlayBadge(on: image) : image
                return MaterializedMedia(item: item, image: composed)
            } catch {
                continue
            }
        }

        return nil
    }

    private func syncGalleryCache(with items: [ChatRoomSettingMediaItem]) {
        let validIDs = Set(items.filter { !$0.isExpired }.map(\.id))
        galleryItemsByID = galleryItemsByID.filter { validIDs.contains($0.key) }
    }

    private func mediaCacheResource(for path: String, item: ChatRoomSettingMediaItem) -> ChatMediaCacheResource {
        let generation = path == item.originalURL ? item.generationOriginal : item.generationThumb
        return .attachment(path: path, generation: generation, mediaExpiresAt: item.mediaExpiresAt)
    }

    private func applyCurrentUserRole(_ role: ChatRoomMemberRole?) {
        guard let role else { return }
        updateParticipantRole(
            userID: currentUserID,
            role: role,
            moderatorSince: role == .moderator
                ? participants.first(where: { $0.userID == currentUserID })?.moderatorSince
                : nil
        )
    }

    private func updateParticipantRole(
        userID: String,
        role: ChatRoomMemberRole,
        moderatorSince: Date?
    ) {
        guard let index = participants.firstIndex(where: { $0.userID == userID }) else { return }
        participants[index].role = role
        participants[index].moderatorSince = moderatorSince
        participants = sortedParticipants(participants)
    }

    private func mergeParticipants(_ incoming: [ChatRoomParticipant]) {
        participants = ChatRoomParticipantOrdering.deduplicatedAndSorted(
            participants + incoming,
            currentUserID: currentUserID,
            ownerUID: roomInfo.ownerUID
        )
    }

    private func sortedParticipants(_ values: [ChatRoomParticipant]) -> [ChatRoomParticipant] {
        ChatRoomParticipantOrdering.sorted(
            values,
            currentUserID: currentUserID,
            ownerUID: roomInfo.ownerUID
        )
    }

    private func makeGalleryItem(from media: MaterializedMedia) -> GalleryItemModel {
        return GalleryItemModel(
            id: media.item.id,
            image: media.image,
            isVideo: media.item.isVideo,
            sentAt: media.item.sentAt,
            thumbnailPath: media.item.thumbnailPath,
            originalPath: media.item.originalURL,
            videoPath: media.item.isVideo ? media.item.originalURL : nil,
            generationThumb: media.item.generationThumb,
            generationOriginal: media.item.generationOriginal,
            mediaExpiresAt: media.item.mediaExpiresAt,
            playbackResource: media.item.isVideo ? ChatVideoPlaybackResource(
                roomID: roomInfo.id, messageID: media.item.messageID,
                attachmentID: media.item.attachmentID, path: media.item.originalURL,
                generation: media.item.generationOriginal, mediaExpiresAt: media.item.mediaExpiresAt) : nil
        )
    }

    private static func mergeMediaItems(
        existing: [ChatRoomSettingMediaItem],
        appending incoming: [ChatRoomSettingMediaItem]
    ) -> [ChatRoomSettingMediaItem] {
        uniqueMediaItems(from: existing + incoming)
    }

    private static func uniqueMediaItems(from items: [ChatRoomSettingMediaItem]) -> [ChatRoomSettingMediaItem] {
        var knownIDs = Set<String>()
        var knownContentKeys = Set<String>()

        return items.filter { item in
            guard knownIDs.insert(item.id).inserted else { return false }

            let dedupeKeys = item.dedupeKeys
            if !dedupeKeys.isEmpty {
                guard knownContentKeys.isDisjoint(with: dedupeKeys) else { return false }
                knownContentKeys.formUnion(dedupeKeys)
            }

            return true
        }
    }

    private static func drawPlayBadge(on image: UIImage) -> UIImage {
        let scale = image.scale
        let size = image.size
        UIGraphicsBeginImageContextWithOptions(size, false, scale)
        image.draw(in: CGRect(origin: .zero, size: size))

        let minSide = min(size.width, size.height)
        let circleDiameter = minSide * 0.28
        let circleRect = CGRect(
            x: (size.width - circleDiameter) / 2,
            y: (size.height - circleDiameter) / 2,
            width: circleDiameter,
            height: circleDiameter
        )

        let circlePath = UIBezierPath(ovalIn: circleRect)
        UIColor.black.withAlphaComponent(0.35).setFill()
        circlePath.fill()

        let triSide = circleDiameter * 0.5
        let triHeight = triSide * sqrt(3) / 2
        let center = CGPoint(x: circleRect.midX, y: circleRect.midY)
        let triPath = UIBezierPath()
        triPath.move(to: CGPoint(x: center.x - triSide * 0.25, y: center.y - triHeight / 2))
        triPath.addLine(to: CGPoint(x: center.x - triSide * 0.25, y: center.y + triHeight / 2))
        triPath.addLine(to: CGPoint(x: center.x + triSide * 0.5, y: center.y))
        triPath.close()
        UIColor.white.withAlphaComponent(0.9).setFill()
        triPath.fill()

        let composed = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return composed ?? image
    }
}
