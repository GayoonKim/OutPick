struct ChatPersistenceProvider {
    private let database: AppDatabase
    let messageStore: GRDBChatMessageStore
    let outboxStore: GRDBChatOutgoingOutboxStore
    let mediaStore: GRDBChatMediaIndexStore
    let profileStore: GRDBChatProfileCacheStore
    let roomLocalDataStore: GRDBChatRoomLocalDataStore
    let deletionSyncStore: GRDBChatDeletionSyncStore
    let searchStore: GRDBChatSearchStore
    let searchLocalReader: GRDBChatSearchLocalReader

    init(database: AppDatabase, session: ChatLocalSession? = nil) {
        self.database = database
        messageStore = GRDBChatMessageStore(database: database, localSession: session)
        outboxStore = GRDBChatOutgoingOutboxStore(database: database, session: session)
        mediaStore = GRDBChatMediaIndexStore(database: database)
        profileStore = GRDBChatProfileCacheStore(database: database)
        roomLocalDataStore = GRDBChatRoomLocalDataStore(database: database)
        deletionSyncStore = GRDBChatDeletionSyncStore(database: database)
        searchStore = GRDBChatSearchStore(database: database)
        searchLocalReader = GRDBChatSearchLocalReader(database: database)
    }

    func forSession(_ session: ChatLocalSession) -> Self {
        Self(database: database, session: session)
    }
}
