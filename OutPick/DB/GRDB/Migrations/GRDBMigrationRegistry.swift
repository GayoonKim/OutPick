import GRDB

enum GRDBMigrationRegistry {
    static let identifiers = [
        "foreignKeysOn",
        "createLocalChatUser",
        "createRoomProfileDisplayCache",
        "createChatMessage",
        "addSeqToChatMessage",
        "migrateChatMessageSenderUID",
        "createChatMessageFTS",
        "addReplyPreviewToChatMessage",
        "addIsDeletedToChatMessage",
        "addSenderAvatarPathToChatMessage",
        "addLookbookShareToChatMessage",
        "rebuildChatMessageSenderUIDSchema",
        "createImageIndex",
        "createVideoIndex",
        "createChatOutgoingOutbox",
        "addSenderUIDToMediaIndexes",
        "removeSenderEmailFromChatMessage",
        "extendChatOutgoingOutboxForMediaV2",
        "storeChatMediaUploadSession",
        "bindChatOutboxToDeviceSession",
        "createChatDeletionSync",
        "addDeletionMarkerSenderPolicy",
        "addRoomRoleEventToChatMessage",
        "addUnreadMessageSeqToChatMessage",
        "addMediaExpiresAtToChatModels",
        "addMediaGenerationsToIndexes",
        "createChatSearchSessions",
        "createLookbookImportRequests"
    ]

    static func migrate(_ writer: some DatabaseWriter) throws {
        let migrator = makeMigrator()
        try migrator.migrate(writer)
    }

    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("foreignKeysOn") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON;")
        }
        migrator.registerMigration("createLocalChatUser") { db in
            try db.create(table: "LocalChatUser", options: [.ifNotExists]) { table in
                table.column("userID", .text).primaryKey()
                table.column("nickname", .text).notNull()
                table.column("profileImagePath", .text)
            }
            try db.create(index: "idx_LocalChatUser_nickname", on: "LocalChatUser", columns: ["nickname"], ifNotExists: true)
        }
        migrator.registerMigration("createRoomProfileDisplayCache") { db in
            try createRoomProfileDisplayCacheTable(in: db)
        }
        migrator.registerMigration("createChatMessage") { db in
            try db.create(table: "chatMessage") { table in
                table.column("id", .text).primaryKey()
                table.column("seq", .integer).notNull().defaults(to: 0)
                table.column("roomID", .text).notNull()
                table.column("senderUID", .text).notNull()
                table.column("senderEmail", .text)
                table.column("senderNickname", .text).notNull()
                table.column("senderAvatarPath", .text)
                table.column("msg", .text)
                table.column("sentAt", .datetime)
                table.column("mediaExpiresAt", .datetime)
                table.column("attachments", .text)
                table.column("isFailed", .boolean).notNull().defaults(to: false)
                table.column("replyTo", .text)
            }
            try createChatMessageIndexes(in: db)
        }
        migrator.registerMigration("addSeqToChatMessage") { db in
            try addColumnIfMissing("seq", to: "chatMessage", in: db) { table in
                table.add(column: "seq", .integer).notNull().defaults(to: 0)
            }
            try db.create(index: "idx_chatMessage_roomID_seq", on: "chatMessage", columns: ["roomID", "seq"], ifNotExists: true)
        }
        migrator.registerMigration("migrateChatMessageSenderUID") { db in
            try addColumnIfMissing("senderUID", to: "chatMessage", in: db) { $0.add(column: "senderUID", .text) }
            try addColumnIfMissing("senderEmail", to: "chatMessage", in: db) { $0.add(column: "senderEmail", .text) }
            let columns = Set(try db.columns(in: "chatMessage").map(\.name))
            if columns.contains("senderID") {
                try db.execute(sql: """
                    UPDATE chatMessage
                       SET senderUID = COALESCE(NULLIF(senderUID, ''), senderID)
                     WHERE senderUID IS NULL OR senderUID = ''
                """)
            }
        }
        migrator.registerMigration("createChatMessageFTS") { db in
            try db.create(virtualTable: "chatMessageFTS", using: FTS5()) { table in
                table.column("msg")
                table.column("roomID")
                table.column("id").notIndexed()
            }
        }
        migrator.registerMigration("addReplyPreviewToChatMessage") { db in
            try addColumnIfMissing("replyPreview", to: "chatMessage", in: db) { $0.add(column: "replyPreview", .text) }
        }
        migrator.registerMigration("addIsDeletedToChatMessage") { db in
            try addColumnIfMissing("isDeleted", to: "chatMessage", in: db) {
                $0.add(column: "isDeleted", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("addSenderAvatarPathToChatMessage") { db in
            try addColumnIfMissing("senderAvatarPath", to: "chatMessage", in: db) { $0.add(column: "senderAvatarPath", .text) }
        }
        migrator.registerMigration("addLookbookShareToChatMessage") { db in
            try addColumnIfMissing("messageType", to: "chatMessage", in: db) { $0.add(column: "messageType", .text) }
            try addColumnIfMissing("sharedContent", to: "chatMessage", in: db) { $0.add(column: "sharedContent", .text) }
        }
        migrator.registerMigration("rebuildChatMessageSenderUIDSchema") { db in
            try ChatMessageSenderUIDSchemaRebuilder.rebuildIfNeeded(in: db)
        }
        migrator.registerMigration("createImageIndex") { db in
            try createImageIndexTable(in: db)
        }
        migrator.registerMigration("createVideoIndex") { db in
            try createVideoIndexTable(in: db)
        }
        migrator.registerMigration("createChatOutgoingOutbox") { db in
            try db.create(table: "chatOutgoingOutbox", options: [.ifNotExists]) { table in
                table.column("messageID", .text).primaryKey()
                table.column("roomID", .text).notNull()
                table.column("kind", .text).notNull()
                table.column("stage", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
                table.column("localPayloadJSON", .text)
                table.column("uploadedPayloadJSON", .text)
                table.column("lastError", .text)
            }
            try db.create(index: "idx_chatOutgoingOutbox_room_updated", on: "chatOutgoingOutbox", columns: ["roomID", "updatedAt"], ifNotExists: true)
        }
        migrator.registerMigration("addSenderUIDToMediaIndexes") { db in
            for tableName in ["imageIndex", "videoIndex"] {
                try addColumnIfMissing("senderUID", to: tableName, in: db) {
                    $0.add(column: "senderUID", .text)
                }
                try db.execute(sql: """
                    UPDATE \(tableName)
                       SET senderUID = (
                           SELECT senderUID
                             FROM chatMessage
                            WHERE chatMessage.roomID = \(tableName).roomID
                              AND chatMessage.id = \(tableName).messageID
                       )
                     WHERE senderUID IS NULL
                """)
            }
        }
        migrator.registerMigration("removeSenderEmailFromChatMessage") { db in
            try ChatMessageSenderUIDSchemaRebuilder.rebuildIfNeeded(in: db)
        }
        migrator.registerMigration("extendChatOutgoingOutboxForMediaV2") { db in
            try addColumnIfMissing("uploadID", to: "chatOutgoingOutbox", in: db) { $0.add(column: "uploadID", .text) }
            try addColumnIfMissing("clientMutationID", to: "chatOutgoingOutbox", in: db) { $0.add(column: "clientMutationID", .text) }
            try addColumnIfMissing("processingStatus", to: "chatOutgoingOutbox", in: db) { $0.add(column: "processingStatus", .text) }
            try addColumnIfMissing("statusCheckedAt", to: "chatOutgoingOutbox", in: db) { $0.add(column: "statusCheckedAt", .datetime) }
            try addColumnIfMissing("terminalAt", to: "chatOutgoingOutbox", in: db) { $0.add(column: "terminalAt", .datetime) }
            try addColumnIfMissing("expiresAt", to: "chatOutgoingOutbox", in: db) { $0.add(column: "expiresAt", .datetime) }
            try db.create(index: "idx_chatOutgoingOutbox_expiry", on: "chatOutgoingOutbox", columns: ["expiresAt"], ifNotExists: true)
        }
        migrator.registerMigration("storeChatMediaUploadSession") { db in
            try addColumnIfMissing("sessionPayloadJSON", to: "chatOutgoingOutbox", in: db) {
                $0.add(column: "sessionPayloadJSON", .text)
            }
        }
        migrator.registerMigration("bindChatOutboxToDeviceSession") { db in
            try db.create(table: "chatSessionOwner") { table in
                table.column("accountID", .text).notNull().primaryKey()
                table.column("sessionVersion", .integer)
            }
            try addColumnIfMissing("sessionVersion", to: "chatOutgoingOutbox", in: db) {
                $0.add(column: "sessionVersion", .integer)
            }
        }
        migrator.registerMigration("createChatDeletionSync") { db in
            try addColumnIfMissing("deletionRevision", to: "chatMessage", in: db) {
                $0.add(column: "deletionRevision", .integer)
            }
            try addColumnIfMissing("deletedAt", to: "chatMessage", in: db) {
                $0.add(column: "deletedAt", .datetime)
            }

            // 계정 탈퇴 tombstone은 작성자 식별정보를 비워야 하므로
            // 기존 NOT NULL 작성자 열을 nullable schema로 한 번 재구성한다.
            try db.execute(sql: "ALTER TABLE chatMessage RENAME TO chatMessage_before_deletion_sync")
            try createCurrentChatMessageTable(in: db)
            try db.execute(sql: """
                INSERT INTO chatMessage(
                    id, seq, roomID, senderUID, senderNickname, senderAvatarPath,
                    messageType, msg, sentAt, attachments, sharedContent, isFailed,
                    replyPreview, isDeleted, deletionRevision, deletedAt
                )
                SELECT id, seq, roomID, senderUID, senderNickname, senderAvatarPath,
                       messageType, msg, sentAt, attachments, sharedContent, isFailed,
                       replyPreview, isDeleted, deletionRevision, deletedAt
                  FROM chatMessage_before_deletion_sync
            """)
            try db.execute(sql: "DROP TABLE chatMessage_before_deletion_sync")
            try createChatMessageIndexes(in: db)

            try db.create(table: "chatDeletionCursor", options: [.ifNotExists]) { table in
                table.column("accountID", .text).notNull()
                table.column("roomID", .text).notNull()
                table.column("revision", .integer).notNull().defaults(to: 0)
                table.primaryKey(["accountID", "roomID"])
            }
            try db.create(table: "chatDeletionCleanup", options: [.ifNotExists]) { table in
                table.column("kind", .text).notNull()
                table.column("path", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.primaryKey(["kind", "path"])
            }
            try db.create(table: "chatDeletedMessageMarker", options: [.ifNotExists]) { table in
                table.column("accountID", .text).notNull()
                table.column("roomID", .text).notNull()
                table.column("messageID", .text).notNull()
                table.column("seq", .integer).notNull().defaults(to: 0)
                table.column("revision", .integer).notNull()
                table.column("deletedAt", .datetime)
                table.primaryKey(["accountID", "roomID", "messageID"])
            }
            try db.create(
                index: "idx_chatDeletedMessageMarker_room_revision",
                on: "chatDeletedMessageMarker",
                columns: ["accountID", "roomID", "revision"],
                ifNotExists: true
            )
        }
        migrator.registerMigration("addDeletionMarkerSenderPolicy") { db in
            try addColumnIfMissing("anonymizesSender", to: "chatDeletedMessageMarker", in: db) {
                // 기존 marker는 최소 tombstone 계약에서 생성됐으므로 개인정보 재노출 방지를 우선한다.
                $0.add(column: "anonymizesSender", .boolean).notNull().defaults(to: true)
            }
        }
        migrator.registerMigration("addRoomRoleEventToChatMessage") { db in
            try addColumnIfMissing("roleEvent", to: "chatMessage", in: db) {
                $0.add(column: "roleEvent", .text)
            }
        }
        migrator.registerMigration("addUnreadMessageSeqToChatMessage") { db in
            try addColumnIfMissing("unreadMessageSeq", to: "chatMessage", in: db) {
                $0.add(column: "unreadMessageSeq", .integer)
            }
            // 역할 이벤트 도입 전 일반 메시지는 timeline seq와 unread seq가 동일하다.
            try db.execute(sql: """
                UPDATE chatMessage
                   SET unreadMessageSeq = seq
                 WHERE unreadMessageSeq IS NULL
                   AND (messageType IS NULL OR messageType != 'roomRoleEvent')
            """)
        }
        migrator.registerMigration("addMediaExpiresAtToChatModels") { db in
            try addColumnIfMissing("mediaExpiresAt", to: "chatMessage", in: db) {
                $0.add(column: "mediaExpiresAt", .datetime)
            }
            for tableName in ["imageIndex", "videoIndex"] {
                try addColumnIfMissing("mediaExpiresAt", to: tableName, in: db) {
                    $0.add(column: "mediaExpiresAt", .datetime)
                }
            }
        }
        migrator.registerMigration("addMediaGenerationsToIndexes") { db in
            for tableName in ["imageIndex", "videoIndex"] {
                try addColumnIfMissing("attachmentID", to: tableName, in: db) {
                    $0.add(column: "attachmentID", .text)
                }
                try addColumnIfMissing("generationThumb", to: tableName, in: db) {
                    $0.add(column: "generationThumb", .text)
                }
                try addColumnIfMissing("generationOriginal", to: tableName, in: db) {
                    $0.add(column: "generationOriginal", .text)
                }
            }
        }

        migrator.registerMigration("createChatSearchSessions") { db in
            try ChatSearchSQL.createSchema(in: db)
        }
        migrator.registerMigration("createLookbookImportRequests") { db in
            try db.create(table: "lookbookImportRequest", options: [.ifNotExists]) { table in
                table.column("ownerUID", .text).notNull()
                table.column("requestID", .text).notNull()
                table.column("contractVersion", .integer).notNull()
                table.column("brandID", .text)
                table.column("kind", .text).notNull()
                table.column("inputJSON", .text).notNull()
                table.column("payloadDigest", .text).notNull()
                table.column("localState", .text).notNull()
                table.column("batchID", .text)
                table.column("receiptJSON", .text)
                table.column("stateRevision", .integer)
                table.column("createdAt", .integer).notNull()
                table.column("updatedAt", .integer).notNull()
                table.column("settledAt", .integer)
                table.column("expiresAt", .integer)
                table.primaryKey(["ownerUID", "requestID"])
            }
            try db.create(
                index: "idx_lookbookImportRequest_owner_state_updated",
                on: "lookbookImportRequest",
                columns: ["ownerUID", "localState", "updatedAt"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_lookbookImportRequest_expiry",
                on: "lookbookImportRequest",
                columns: ["expiresAt"],
                ifNotExists: true
            )
        }
        return migrator
    }

    static func createCurrentChatMessageTable(in db: Database) throws {
        try db.create(table: "chatMessage") { table in
            table.column("id", .text).primaryKey()
            table.column("seq", .integer).notNull().defaults(to: 0)
            table.column("unreadMessageSeq", .integer)
            table.column("roomID", .text).notNull()
            table.column("senderUID", .text)
            table.column("senderNickname", .text)
            table.column("senderAvatarPath", .text)
            table.column("messageType", .text)
            table.column("roleEvent", .text)
            table.column("msg", .text)
            table.column("sentAt", .datetime)
            table.column("mediaExpiresAt", .datetime)
            table.column("attachments", .text)
            table.column("sharedContent", .text)
            table.column("isFailed", .boolean).notNull().defaults(to: false)
            table.column("replyPreview", .text)
            table.column("isDeleted", .boolean).notNull().defaults(to: false)
            table.column("deletionRevision", .integer)
            table.column("deletedAt", .datetime)
        }
    }

    static func createChatMessageIndexes(in db: Database) throws {
        try db.create(index: "idx_chatMessage_roomID_sentAt", on: "chatMessage", columns: ["roomID", "sentAt"], ifNotExists: true)
        try db.create(index: "idx_chatMessage_roomID_seq", on: "chatMessage", columns: ["roomID", "seq"], ifNotExists: true)
    }

    private static func createRoomProfileDisplayCacheTable(in db: Database) throws {
        try db.create(table: "RoomProfileDisplayCache", options: [.ifNotExists]) { table in
            table.column("roomID", .text).notNull()
            table.column("userID", .text).notNull().references("LocalChatUser", column: "userID", onDelete: .cascade)
            table.column("lastSeenAt", .datetime).notNull()
            table.column("lastMessageSeq", .integer)
            table.column("lastMessageID", .text)
            table.column("updatedAt", .datetime).notNull()
            table.primaryKey(["roomID", "userID"])
        }
        try db.create(index: "idx_RoomProfileDisplayCache_room", on: "RoomProfileDisplayCache", columns: ["roomID"], ifNotExists: true)
        try db.create(index: "idx_RoomProfileDisplayCache_room_lru", on: "RoomProfileDisplayCache", columns: ["roomID", "lastSeenAt", "lastMessageSeq", "userID"], ifNotExists: true)
        try db.create(index: "idx_RoomProfileDisplayCache_user", on: "RoomProfileDisplayCache", columns: ["userID"], ifNotExists: true)
    }

    private static func createImageIndexTable(in db: Database) throws {
        try db.create(table: "imageIndex") { table in
            addCommonMediaColumns(to: table)
            table.primaryKey(["roomID", "messageID", "idx"])
        }
        try db.create(index: "idx_imageIndex_room_sentAt", on: "imageIndex", columns: ["roomID", "sentAt"], ifNotExists: true)
        try db.create(index: "idx_imageIndex_messageID", on: "imageIndex", columns: ["messageID"], ifNotExists: true)
    }

    private static func createVideoIndexTable(in db: Database) throws {
        try db.create(table: "videoIndex") { table in
            addCommonMediaColumns(to: table, includeSentAt: false)
            table.column("duration", .double)
            table.column("approxBitrateMbps", .double)
            table.column("preset", .text)
            table.column("sentAt", .datetime).notNull()
            table.primaryKey(["roomID", "messageID", "idx"])
        }
        try db.create(index: "idx_videoIndex_room_sentAt", on: "videoIndex", columns: ["roomID", "sentAt"], ifNotExists: true)
        try db.create(index: "idx_videoIndex_messageID", on: "videoIndex", columns: ["messageID"], ifNotExists: true)
    }

    private static func addCommonMediaColumns(to table: TableDefinition, includeSentAt: Bool = true) {
        table.column("roomID", .text).notNull()
        table.column("messageID", .text).notNull()
        table.column("senderUID", .text)
        table.column("idx", .integer).notNull()
        table.column("thumbKey", .text)
        table.column("originalKey", .text)
        table.column("thumbURL", .text)
        table.column("originalURL", .text)
        table.column("generationThumb", .text)
        table.column("generationOriginal", .text)
        table.column("attachmentID", .text)
        table.column("width", .integer)
        table.column("height", .integer)
        table.column("bytesOriginal", .integer)
        table.column("hash", .text)
        table.column("isFailed", .boolean).notNull().defaults(to: false)
        table.column("localThumb", .text)
        table.column("mediaExpiresAt", .datetime)
        if includeSentAt {
            table.column("sentAt", .datetime).notNull()
        }
    }

    private static func addColumnIfMissing(
        _ column: String,
        to table: String,
        in db: Database,
        change: (TableAlteration) -> Void
    ) throws {
        guard !Set(try db.columns(in: table).map(\.name)).contains(column) else { return }
        try db.alter(table: table, body: change)
    }
}
