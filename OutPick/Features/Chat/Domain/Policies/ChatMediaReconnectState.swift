import Foundation

/// 화면에서 선택한 첨부 ID를 유지한다. 숨김으로 사진 순서가 바뀌어도 다른 사진을 열지 않는다.
struct ChatMediaReconnectState {
    enum Phase { case ready, offline, checking, unavailable, ended }
    struct Selection: Equatable {
        let messageID: String
        let attachmentID: String

        func confirmedIndex(in message: ChatMessage, at now: Date = Date()) -> Int? {
            guard message.ID == messageID, !message.isDeleted, let expiry = message.mediaExpiresAt,
                  expiry > now else { return nil }
            return message.displayableAttachments.firstIndex { $0.attachmentID == attachmentID }
        }
    }

    private(set) var phase: Phase = .ready
    private(set) var generation = UUID()
    private(set) var pending: Selection?
    private var verified: [String: ChatMessage]?

    mutating func requireConfirmationForCachedMedia() {
        verified = [:]
    }

    static func needsCheck(_ message: ChatMessage) -> Bool {
        message.seq > 0 && !message.isDeleted && (message.mediaExpiresAt != nil ||
            message.messageType == .image || message.messageType == .video || !message.attachments.isEmpty)
    }

    func requiresCheck(_ message: ChatMessage) -> Bool {
        guard let verified, Self.needsCheck(message) else { return false }
        guard let current = verified[message.ID] else { return true }
        return !Self.sameMedia(current, message)
    }

    static func sameMedia(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        lhs.ID == rhs.ID && lhs.seq == rhs.seq && lhs.mediaExpiresAt == rhs.mediaExpiresAt &&
            lhs.attachments.count == rhs.attachments.count &&
            zip(lhs.attachments, rhs.attachments).allSatisfy { a, b in
                a.attachmentID == b.attachmentID && a.thumbResourcePath == b.thumbResourcePath &&
                    a.originalResourcePath == b.originalResourcePath &&
                    a.generationThumb == b.generationThumb && a.generationOriginal == b.generationOriginal
            }
    }

    mutating func confirm(_ message: ChatMessage) {
        verified?[message.ID] = message
    }

    mutating func offline() {
        guard phase != .ended else { return }
        generation = UUID()
        phase = phase == .checking || phase == .unavailable ? .unavailable : .offline
    }

    mutating func begin(preservingConfirmed: Bool = false) {
        guard phase != .ended else { return }
        generation = UUID()
        phase = .checking
        if !preservingConfirmed { verified = [:] }
    }

    mutating func deferSelection(_ selection: Selection) -> Bool {
        if phase == .checking || phase == .unavailable { pending = selection }
        return phase == .checking || phase == .unavailable || phase == .ended
    }

    mutating func discardPendingSelection() { pending = nil }

    mutating func failed(_ id: UUID) {
        guard generation == id, phase == .checking || phase == .ready else { return }
        phase = .unavailable
    }

    mutating func finish(_ id: UUID) -> Selection? {
        guard generation == id, phase == .checking else { return nil }
        let result = pending
        pending = nil
        phase = .ready
        return result
    }

    mutating func end() {
        generation = UUID()
        phase = .ended
        pending = nil
        verified = nil
    }
}
