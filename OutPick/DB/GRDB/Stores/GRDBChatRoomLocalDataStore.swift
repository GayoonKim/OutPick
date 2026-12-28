import GRDB

final class GRDBChatRoomLocalDataStore: ChatRoomLocalDataPersisting {
    private let database: AppDatabase

    init(database: AppDatabase) {
        self.database = database
    }

    func videoOriginalPaths(roomID: String) async throws -> Set<String> {
        try await database.dbPool.read { db in
            let rows = try String.fetchAll(db, sql: "SELECT attachments FROM chatMessage WHERE roomID = ? AND isDeleted = 0",
                                           arguments: [roomID])
            var paths = Set(try String.fetchAll(db, sql: "SELECT originalURL FROM videoIndex WHERE roomID = ? AND originalURL IS NOT NULL",
                                                arguments: [roomID]))
            for row in rows {
                let attachments = ChatMessageRecordMapper.decode([Attachment].self, from: row) ?? []
                for attachment in attachments where attachment.type == .video {
                    paths.insert(attachment.originalResourcePath)
                }
            }
            return paths
        }
    }

    func cleanTransientRoomData(roomID: String) throws {
        try database.dbPool.write { db in
            try ChatRoomCleanupSQL.deleteTransientRoomData(roomID: roomID, in: db)
        }
    }

    func cleanRoomDataAfterExit(roomID: String, currentUserID: String) throws {
        try database.dbPool.write { db in
            try ChatRoomCleanupSQL.deleteRoomDataAfterExit(roomID: roomID, currentUserID: currentUserID, in: db)
        }
    }
}
