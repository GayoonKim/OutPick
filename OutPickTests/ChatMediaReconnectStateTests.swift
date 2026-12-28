import XCTest
@testable import OutPick

final class ChatMediaReconnectStateTests: XCTestCase {
    private let target = ChatMediaReconnectState.Selection(messageID: "m", attachmentID: "a")

    func testSelectionFollowsAttachmentAfterHideAndNeverOpensReplacementAtSameIndex() {
        let now = Date()
        var message = ChatMessage(ID: "m", seq: 1, roomID: "r", senderUID: "sender", senderNickname: "",
            messageType: .image, msg: nil, sentAt: now, mediaExpiresAt: now.addingTimeInterval(600),
            attachments: (1...30).map { index in
                Attachment(attachmentID: String(index), type: .image, index: index,
                    pathThumb: "thumb-\(index)", pathOriginal: "original-\(index)", width: 1, height: 1,
                    bytesOriginal: 1, hash: String(index))
            }, replyPreview: nil)
        let hidden = ChatMediaReconnectState.Selection(messageID: "m", attachmentID: "12")
        let visible = ChatMediaReconnectState.Selection(messageID: "m", attachmentID: "13")
        message.attachments.remove(at: 11)
        XCTAssertEqual(message.attachments.count, 29)
        XCTAssertNil(hidden.confirmedIndex(in: message, at: now))
        XCTAssertEqual(visible.confirmedIndex(in: message, at: now), 11)
        XCTAssertNil(visible.confirmedIndex(in: message, at: now.addingTimeInterval(600)))
    }

    func testSecondDisconnectKeepsPendingSelectionBlockedUntilNextConfirmation() {
        var state = ChatMediaReconnectState()
        state.begin()
        let check = state.generation
        XCTAssertTrue(state.deferSelection(target))
        state.failed(check)
        state.offline()
        XCTAssertEqual(state.phase, .unavailable)
        XCTAssertEqual(state.pending, target)
        XCTAssertNil(state.finish(check))
        state.begin()
        XCTAssertEqual(state.finish(state.generation), target)
    }

    func testHiddenMessageAndChangedGenerationRequireNewServerConfirmation() {
        var state = ChatMediaReconnectState()
        var message = ChatMessage(ID: "m", seq: 1, roomID: "r", senderUID: "sender", senderNickname: "",
            messageType: .image, msg: nil, sentAt: Date(), mediaExpiresAt: Date().addingTimeInterval(600),
            attachments: [], replyPreview: nil)
        state.begin()
        XCTAssertTrue(state.requiresCheck(message))
        state.confirm(message)
        XCTAssertFalse(state.requiresCheck(message))
        message.attachments = [Attachment(attachmentID: "a", type: .image, index: 0, generationOriginal: "1",
            pathThumb: "thumb", pathOriginal: "original", width: 1, height: 1, bytesOriginal: 1, hash: "same")]
        XCTAssertTrue(state.requiresCheck(message))
        state.confirm(message)
        message.attachments = [Attachment(attachmentID: "a", type: .image, index: 0, generationOriginal: "2",
            pathThumb: "thumb", pathOriginal: "original", width: 1, height: 1, bytesOriginal: 1, hash: "same")]
        XCTAssertTrue(state.requiresCheck(message))
    }

    func testPendingSelectionOpensOnceAfterServerConfirmation() {
        var state = ChatMediaReconnectState()
        state.offline()
        XCTAssertFalse(state.deferSelection(target))
        state.begin()
        let check = state.generation
        XCTAssertTrue(state.deferSelection(target))
        XCTAssertEqual(state.finish(check), target)
        XCTAssertNil(state.finish(check))
        XCTAssertEqual(state.phase, .ready)
    }

    func testForegroundVerificationFailureBlocksNewSelectionUntilConfirmed() {
        var state = ChatMediaReconnectState()
        state.requireConfirmationForCachedMedia()
        state.failed(state.generation)
        XCTAssertEqual(state.phase, .unavailable)
        XCTAssertTrue(state.deferSelection(target))
        state.begin()
        XCTAssertEqual(state.finish(state.generation), target)
        XCTAssertEqual(state.phase, .ready)
    }

    func testUnavailableCheckKeepsSelectionAndIgnoresLateResult() {
        var state = ChatMediaReconnectState()
        state.begin()
        let old = state.generation
        XCTAssertTrue(state.deferSelection(target))
        state.failed(old)
        XCTAssertEqual(state.pending, target)
        state.begin()
        XCTAssertNil(state.finish(old))
        XCTAssertEqual(state.phase, .checking)
        XCTAssertEqual(state.finish(state.generation), target)
    }

    func testEndingSessionOrLeavingRoomDropsPendingSelection() {
        var state = ChatMediaReconnectState()
        state.begin()
        XCTAssertTrue(state.deferSelection(target))
        let previous = state.generation
        state.end()
        state.begin()
        XCTAssertNil(state.finish(previous))
        XCTAssertEqual(state.phase, .ended)
        XCTAssertNil(state.pending)
    }
}
