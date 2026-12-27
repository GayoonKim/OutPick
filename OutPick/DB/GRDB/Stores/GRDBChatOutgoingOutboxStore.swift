import Foundation
import GRDB

struct ChatLocalSession: Equatable, Sendable {
    let accountID: String
    let version: Int

    func requireCurrent(in db: Database) throws {
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM chatSessionOwner WHERE accountID = ? AND sessionVersion = ?",
                               arguments: [accountID, version]) != nil else { throw CancellationError() }
    }
}

final class GRDBChatOutgoingOutboxStore: ChatOutgoingOutboxPersisting {
    private let database: AppDatabase
    private let session: ChatLocalSession?
    private let pendingRoot: URL?

    init(database: AppDatabase, session: ChatLocalSession? = nil, pendingRoot: URL? = nil) {
        self.database = database
        self.session = session
        self.pendingRoot = pendingRoot
    }

    func activate(_ next: ChatLocalSession) async throws {
        let owner = try await database.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT accountID FROM chatSessionOwner")
        }
        if owner != next.accountID, pendingRoot == nil {
            // 소유자를 알 수 없는 이전 캐시도 새 계정에 노출하지 않는다.
            await ChatAttachmentImageService.clearAccountCaches()
        }
        try await database.dbPool.write { db in
            if owner != next.accountID { try AppDatabase.clearChatData(db) }
            let previous = try Int.fetchOne(db, sql: "SELECT sessionVersion FROM chatSessionOwner")
            guard previous != next.version else { return }
            try self.clearPending(db)
            try db.execute(sql: "DELETE FROM chatSessionOwner")
            try db.execute(sql: "INSERT INTO chatSessionOwner (accountID, sessionVersion) VALUES (?, ?)",
                           arguments: [next.accountID, next.version])
        }
    }

    func end(_ current: ChatLocalSession) async throws {
        try await database.dbPool.write { db in
            try current.requireCurrent(in: db)
            try self.clearPending(db)
            try db.execute(sql: "UPDATE chatSessionOwner SET sessionVersion = NULL")
        }
    }

    func endStoredSession(accountID: String) async throws {
        let version = try await database.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT sessionVersion FROM chatSessionOwner WHERE accountID = ?",
                             arguments: [accountID])
        }
        if let version { try await end(.init(accountID: accountID, version: version)) }
    }

    private func clearPending(_ db: Database) throws {
        let pending = try Row.fetchAll(db, sql: "SELECT roomID, messageID FROM chatOutgoingOutbox")
        for row in pending {
            let roomID: String = row["roomID"]
            let messageID: String = row["messageID"]
            let arguments: StatementArguments = [roomID, messageID]
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM chatMessage WHERE roomID = ? AND id = ? AND seq > 0",
                                   arguments: arguments) == nil else { continue }
            try ChatMediaIndexSQL.deleteProjections(messageID: messageID, roomID: roomID, in: db)
            try db.execute(sql: "DELETE FROM chatMessageFTS WHERE roomID = ? AND id = ?", arguments: arguments)
            try db.execute(sql: "DELETE FROM chatMessage WHERE roomID = ? AND id = ?", arguments: arguments)
        }
        let files = FileManager.default
        let root = try pendingRoot ?? files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        for name in ["ChatOutgoingOutbox", "ChatMediaSelections"] {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        }
        try db.execute(sql: "DELETE FROM chatOutgoingOutbox")
    }

    func saveOutgoingOutboxRecord(_ record: ChatOutgoingOutboxRecord) async throws {
        try await database.dbPool.write { db in
            try self.session?.requireCurrent(in: db)
            // Socket 확정 뒤 늦은 status/error 저장이 outbox를 되살리지 못하게 한다.
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM chatMessage WHERE roomID = ? AND id = ? AND seq > 0",
                arguments: [record.roomID, record.messageID]) == nil else { return }
            var record = record
            if let existing = try Row.fetchOne(db, sql: "SELECT processingStatus, lastError, uploadID, clientMutationID, sessionPayloadJSON FROM chatOutgoingOutbox WHERE messageID = ?",
                arguments: [record.messageID]) {
                if existing["processingStatus"] as String? == "ready",
                   record.processingStatus != "ready" || record.stage == .failed { return }
                if existing["lastError"] as String? == "media_cleanup_pending",
                   record.lastError != "media_cleanup_pending", record.processingStatus != "ready" { return }
                // 취소를 읽은 뒤 예약 식별자가 먼저 저장됐으면 같은 예약으로 취소한다.
                if record.lastError == "media_cleanup_pending", record.sessionPayloadJSON == nil {
                    record.uploadID = existing["uploadID"]
                    record.clientMutationID = existing["clientMutationID"]
                    record.sessionPayloadJSON = existing["sessionPayloadJSON"]
                }
            } else if record.lastError == "media_cleanup_pending" {
                return
            }
            try db.execute(sql: """
                INSERT OR REPLACE INTO chatOutgoingOutbox
                (messageID, roomID, kind, stage, createdAt, updatedAt, localPayloadJSON, uploadedPayloadJSON, lastError,
                 uploadID, clientMutationID, processingStatus, statusCheckedAt, terminalAt, expiresAt, sessionPayloadJSON, sessionVersion)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                record.messageID, record.roomID, record.kind.rawValue, record.stage.rawValue,
                record.createdAt, record.updatedAt, record.localPayloadJSON,
                record.uploadedPayloadJSON, record.lastError, record.uploadID,
                record.clientMutationID, record.processingStatus, record.statusCheckedAt,
                record.terminalAt, record.expiresAt, record.sessionPayloadJSON, self.session?.version ?? record.sessionVersion
            ])
        }
    }

    func fetchOutgoingOutboxRecord(messageID: String) async throws -> ChatOutgoingOutboxRecord? {
        try await database.dbPool.read { db in
            try self.session?.requireCurrent(in: db)
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM chatOutgoingOutbox WHERE messageID = ? LIMIT 1", arguments: [messageID]) else { return nil }
            return ChatOutgoingOutboxRecord(
                messageID: row["messageID"], roomID: row["roomID"],
                kind: ChatOutgoingOutboxKind(rawValue: row["kind"] as String) ?? .text,
                stage: ChatOutgoingOutboxStage(rawValue: row["stage"] as String) ?? .failed,
                createdAt: row["createdAt"], updatedAt: row["updatedAt"],
                localPayloadJSON: row["localPayloadJSON"], uploadedPayloadJSON: row["uploadedPayloadJSON"],
                lastError: row["lastError"], uploadID: row["uploadID"],
                clientMutationID: row["clientMutationID"], processingStatus: row["processingStatus"],
                statusCheckedAt: row["statusCheckedAt"], terminalAt: row["terminalAt"], expiresAt: row["expiresAt"],
                sessionPayloadJSON: row["sessionPayloadJSON"], sessionVersion: row["sessionVersion"]
            )
        }
    }

    func fetchOutgoingOutboxRecords(messageIDs: [String]) async throws -> [ChatOutgoingOutboxRecord] {
        guard !messageIDs.isEmpty else { return [] }
        return try await database.dbPool.read { db in
            try self.session?.requireCurrent(in: db)
            let placeholders = Array(repeating: "?", count: messageIDs.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM chatOutgoingOutbox WHERE messageID IN (\(placeholders))",
                arguments: StatementArguments(messageIDs)
            )
            return rows.map { row in
                ChatOutgoingOutboxRecord(
                    messageID: row["messageID"], roomID: row["roomID"],
                    kind: ChatOutgoingOutboxKind(rawValue: row["kind"] as String) ?? .text,
                    stage: ChatOutgoingOutboxStage(rawValue: row["stage"] as String) ?? .failed,
                    createdAt: row["createdAt"], updatedAt: row["updatedAt"],
                    localPayloadJSON: row["localPayloadJSON"], uploadedPayloadJSON: row["uploadedPayloadJSON"],
                    lastError: row["lastError"], uploadID: row["uploadID"],
                    clientMutationID: row["clientMutationID"], processingStatus: row["processingStatus"],
                    statusCheckedAt: row["statusCheckedAt"], terminalAt: row["terminalAt"], expiresAt: row["expiresAt"],
                    sessionPayloadJSON: row["sessionPayloadJSON"], sessionVersion: row["sessionVersion"]
                )
            }
        }
    }

    func fetchOutgoingOutboxRecords(roomID: String) async throws -> [ChatOutgoingOutboxRecord] {
        try await database.dbPool.read { db in
            try self.session?.requireCurrent(in: db)
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM chatOutgoingOutbox WHERE roomID = ? ORDER BY createdAt, rowid",
                arguments: [roomID]
            )
            return rows.map { row in
                ChatOutgoingOutboxRecord(
                    messageID: row["messageID"], roomID: row["roomID"],
                    kind: ChatOutgoingOutboxKind(rawValue: row["kind"] as String) ?? .text,
                    stage: ChatOutgoingOutboxStage(rawValue: row["stage"] as String) ?? .failed,
                    createdAt: row["createdAt"], updatedAt: row["updatedAt"],
                    localPayloadJSON: row["localPayloadJSON"],
                    uploadedPayloadJSON: row["uploadedPayloadJSON"],
                    lastError: row["lastError"], uploadID: row["uploadID"],
                    clientMutationID: row["clientMutationID"], processingStatus: row["processingStatus"],
                    statusCheckedAt: row["statusCheckedAt"], terminalAt: row["terminalAt"], expiresAt: row["expiresAt"],
                    sessionPayloadJSON: row["sessionPayloadJSON"], sessionVersion: row["sessionVersion"]
                )
            }
        }
    }

    func deleteOutgoingOutboxRecord(messageID: String) async throws {
        try await database.dbPool.write { db in
            try self.session?.requireCurrent(in: db)
            try db.execute(sql: "DELETE FROM chatOutgoingOutbox WHERE messageID = ?", arguments: [messageID])
        }
    }

    func deleteOutgoingOutboxRecords(messageIDs: [String]) async throws {
        guard !messageIDs.isEmpty else { return }
        try await database.dbPool.write { db in
            try self.session?.requireCurrent(in: db)
            let placeholders = Array(repeating: "?", count: messageIDs.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM chatOutgoingOutbox WHERE messageID IN (\(placeholders))",
                arguments: StatementArguments(messageIDs)
            )
        }
    }

    func deleteOutgoingOutboxRecords(roomID: String) async throws {
        try await database.dbPool.write { db in
            try self.session?.requireCurrent(in: db)
            try db.execute(
                sql: "DELETE FROM chatOutgoingOutbox WHERE roomID = ?",
                arguments: [roomID]
            )
        }
    }
}
