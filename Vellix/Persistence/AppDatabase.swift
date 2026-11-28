//
//  AppDatabase.swift
//  Vellix
//

import Foundation
import GRDB
import os

nonisolated enum PennedCrashLog {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "im.lystaria.Vellix",
                                       category: "DatabaseConcurrency")

    static func failure(_ context: String, _ error: Error, outcome: String) {
        let code: Int
        if let databaseError = error as? DatabaseError { code = Int(databaseError.extendedResultCode.rawValue) }
        else { code = (error as NSError).code }
        // Error descriptions can contain SQL arguments, attachment paths, or CloudKit payload details.
        logger.error("📻 [PENNED-CRASH-LOGS] \(context, privacy: .public) outcome=\(outcome, privacy: .public) error=\(String(describing: type(of: error)), privacy: .public) code=\(code, privacy: .public)")
    }

    static func deferred(_ context: String, seconds: TimeInterval) {
        logger.notice("📻 [PENNED-CRASH-LOGS] \(context, privacy: .public) outcome=retryScheduled delaySeconds=\(seconds, privacy: .public)")
    }

    static func recovered(_ context: String) {
        logger.notice("📻 [PENNED-CRASH-LOGS] \(context, privacy: .public) outcome=recovered")
    }

    static func isTemporarySQLiteError(_ error: Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.resultCode == .SQLITE_BUSY || error.resultCode == .SQLITE_INTERRUPT
    }
}

enum VellixError: LocalizedError, Equatable {
    case database(String)
    case nestedDatabaseAccess(attempted: String, current: String)
    case documentNotFound(String)
    case invalidEditorJSON(String)
    case editorBridge(String)
    case attachmentImport(String)
    case snapshotRestore(String)
    case search(String)
    case tagging(String)
    case impossibleMove(String)

    var errorDescription: String? {
        switch self {
        case .database(let message):
            return "Database error: \(message)"
        case .nestedDatabaseAccess(let attempted, let current):
            return "Database error: Nested \(attempted) during \(current); use the existing database connection."
        case .documentNotFound(let id):
            return "Document was not found: \(id)"
        case .invalidEditorJSON(let message):
            return "Invalid editor JSON: \(message)"
        case .editorBridge(let message):
            return "Editor bridge error: \(message)"
        case .attachmentImport(let message):
            return "Attachment import failed: \(message)"
        case .snapshotRestore(let message):
            return "Snapshot restore failed: \(message)"
        case .search(let message):
            return "Search failed: \(message)"
        case .tagging(let message): return message
        case .impossibleMove(let message):
            return "Move is not allowed: \(message)"
        }
    }
}

final class AppDatabase: @unchecked Sendable {
    private nonisolated static let accessThreadKey = "im.lystaria.Penned.AppDatabase.access"
    private let writer: any DatabaseWriter
    let isInMemory: Bool
    let libraryID: String
    private let lease = LibraryLease()
    private let syncTrace: PennedSyncTrace.DatabaseObserver?
    private let railwayFixtureRoot: URL?

    convenience init(_ writer: any DatabaseWriter, isInMemory: Bool = false) throws {
        try self.init(writer, isInMemory: isInMemory, migrator: .vellixMigrator)
    }

    private nonisolated init(_ writer: any DatabaseWriter, isInMemory: Bool = false, migrator: DatabaseMigrator) throws {
        try Self.requireTopLevelAccess("initialize")
        self.writer = writer
        self.isInMemory = isInMemory
        self.libraryID = LibraryRecord.localID
        self.railwayFixtureRoot = isInMemory ? FileManager.default.temporaryDirectory.appendingPathComponent("PennedRailwayFixture-"+UUID().uuidString,isDirectory:true) : nil
        let syncTrace = PennedSyncTrace.DatabaseObserver(inMemory: isInMemory)
        self.syncTrace = syncTrace
        writer.writeWithoutTransaction { db in
            LibraryAccess.configure(db, libraryID: "*")
            RailwayWorkspaceIntegration.configureConnection(db)
            syncTrace?.install(in: db)
        }
        let wasEmpty = try writer.read { db in
            for table in ["spaces", "documents", "folders", "templates"] where try db.tableExists(table) {
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) LIMIT 1)") == true { return false }
            }
            return true
        }
        try migrator.migrate(writer)
        if let syncTrace { writer.writeWithoutTransaction { syncTrace.completedMigration(in: $0) } }
        // Only a known-empty install can identify migration-created scaffolding.
        // Never classify an existing user's Spaces by title or apparent emptiness.
        if wasEmpty {
            try writer.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO bootstrapSpaces SELECT id FROM spaces WHERE libraryID='local'")
            }
        }
    }

    nonisolated private init(sharing database: AppDatabase, libraryID: String) {
        writer = database.writer
        isInMemory = database.isInMemory
        syncTrace = database.syncTrace
        railwayFixtureRoot = database.railwayFixtureRoot
        self.libraryID = libraryID
    }

    nonisolated func scoped(to libraryID: String) -> AppDatabase { AppDatabase(sharing: self, libraryID: libraryID) }
    nonisolated func invalidate() { lease.invalidate() }
    nonisolated var isAccessible: Bool { lease.isValid }

    nonisolated func observeSyncJournal(libraryID: String, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                       onCommit: @escaping @MainActor @Sendable () -> Void) throws -> AnyDatabaseCancellable {
        try Self.requireTopLevelAccess("observeSyncJournal")
        try lease.check()
        // Window environments share the writer, but not their NotificationCenter identities.
        let request = SQLRequest<String>(sql: "SELECT mutationID FROM librarySyncItems WHERE libraryID=?",
                                         arguments: [libraryID])
        // GRDB calls both closures on the writer. Only deliver a wakeup, never
        // invoke app or sync code synchronously from that connection.
        return DatabaseRegionObservation(tracking: request).start(in: writer, onError: { error in
            DispatchQueue.main.async { onError(error) }
        }) { _ in
            DispatchQueue.main.async { onCommit() }
        }
    }

    // Registers Vellix's custom SQL on a connection:
    //   - LOCALIZED_STANDARD: Finder-style, locale- and numeric-aware string
    //     comparison matching the gallery's historical `localizedStandardCompare`,
    //     so database-level keyset title ordering is identical to the old in-memory
    //     ordering.
    //   - penned_contains: case/diacritic-insensitive substring test matching
    //     `localizedCaseInsensitiveContains`, used for exact title search (body
    //     search uses the FTS index instead).
    // Constructed locally per connection so nothing is captured across isolation.
    nonisolated static func registerCustomSQL(_ db: Database) {
        db.add(collation: DatabaseCollation("LOCALIZED_STANDARD") { lhs, rhs in
            lhs.localizedStandardCompare(rhs)
        })
        db.add(function: DatabaseFunction("penned_contains", argumentCount: 2, pure: true) { values in
            guard let haystack = String.fromDatabaseValue(values[0]) else { return false }
            guard let needle = String.fromDatabaseValue(values[1]), !needle.isEmpty else { return true }
            return haystack.localizedCaseInsensitiveContains(needle)
        })
    }

    static func makeShared() throws -> AppDatabase {
        try makeShared(migrator: .vellixMigrator)
    }

    static func openSharedInBackground() async throws -> AppDatabase {
        let migrator = DatabaseMigrator.vellixMigrator
        return try await Task.detached(priority: .userInitiated) {
            try makeShared(migrator: migrator)
        }.value
    }

    private nonisolated static func makeShared(migrator: DatabaseMigrator) throws -> AppDatabase {
        var configuration = Configuration()
        // GRDB serializes in-process writers. This bounded wait is for file
        // contention, not permission to replay an arbitrary write closure.
        configuration.busyMode = .timeout(0.15)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            registerCustomSQL(db)
            RailwayWorkspaceIntegration.configureConnection(db)
        }

        do {
            try requireTopLevelAccess("initialize")
            let directory = try applicationSupportDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let databaseURL = directory.appendingPathComponent("Vellix.sqlite")
            let poolStart = PennedDiagnostics.markStartup("db-pool.start")
            let pool = try DatabasePool(path: databaseURL.path, configuration: configuration)
            PennedDiagnostics.markStartup("db-pool.ready", since: poolStart)
            let migrateStart = PennedDiagnostics.markStartup("db-migrate.start")
            let opened = try AppDatabase(pool, migrator: migrator)
            PennedDiagnostics.markStartup("db-migrate.ready", since: migrateStart)
            return opened
        } catch {
            PennedCrashLog.failure("category=database access=startup", error, outcome: "openFailed")
            throw error
        }
    }

    static func makeInMemory() throws -> AppDatabase {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            registerCustomSQL(db)
            RailwayWorkspaceIntegration.configureConnection(db)
        }

        let queue = try DatabaseQueue(configuration: configuration)
        return try AppDatabase(queue, isInMemory: true)
    }

    nonisolated static func applicationSupportDirectory() throws -> URL {
        let baseURL = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )

        return baseURL.appendingPathComponent(
            "Vellix",
            isDirectory: true
        )
    }

    // These markers describe only the synchronous SQL closure on the executing
    // thread, never a Task or a whole queue. Independent WAL readers still run in
    // parallel. A nested caller must use the Database it was already handed.
    private nonisolated static func requireTopLevelAccess(_ access: String) throws {
        if let outer = Thread.current.threadDictionary[accessThreadKey] as? String {
            throw VellixError.nestedDatabaseAccess(attempted: access, current: outer)
        }
    }

    private nonisolated func withConnection<T>(_ access: String, _ db: Database, _ body: () throws -> T) throws -> T {
        let context = Thread.current.threadDictionary
        context[Self.accessThreadKey] = access
        defer { context.removeObject(forKey: Self.accessThreadKey) }
        try lease.check()
        LibraryAccess.configure(db, libraryID: libraryID)
        RailwayWorkspaceIntegration.configureConnection(db)
        return try body()
    }

    private nonisolated static func reportFailure(_ error: Error, access: String, file: StaticString, line: UInt) {
        let nested: Bool
        if let error = error as? VellixError, case .nestedDatabaseAccess = error { nested = true }
        else { nested = false }
        guard nested || error is DatabaseError else { return }
        var context = "category=database access=\(access) site=\(file):\(line)"
        if let outer = Thread.current.threadDictionary[accessThreadKey] as? String { context += " nestedIn=\(outer)" }
        PennedCrashLog.failure(context, error, outcome: "returnedError")
    }

    nonisolated func read<T>(file: StaticString = #fileID, line: UInt = #line,
                             _ value: (Database) throws -> T) throws -> T {
        do {
            try Self.requireTopLevelAccess("read")
            return try writer.read { db in try withConnection("read", db) { try value(db) } }
        } catch {
            Self.reportFailure(error, access: "read", file: file, line: line)
            throw error
        }
    }

    nonisolated func readAsync<T: Sendable>(file: StaticString = #fileID, line: UInt = #line,
                                            _ value: @Sendable (Database) throws -> T) async throws -> T {
        do {
            try Self.requireTopLevelAccess("asyncRead")
            try Task.checkCancellation()
            return try await writer.read { [self] db in
                try withConnection("asyncRead", db) { try value(db) }
            }
        } catch {
            Self.reportFailure(error, access: "asyncRead", file: file, line: line)
            throw error
        }
    }

    // Used by the eventual native sender as well as automatic transaction capture.
    nonisolated func railwayCaptureStorage() throws -> (attachments:AttachmentStore,staging:URL) {
        guard libraryID != "*", libraryID != LibraryRecord.localID else { throw RailwayError.accountMismatch }
        let support = try railwayFixtureRoot ?? Self.applicationSupportDirectory()
        return (AttachmentStore(rootURL:support.appendingPathComponent("Attachments",isDirectory:true)),
                support.appendingPathComponent("RailwaySync",isDirectory:true).appendingPathComponent("Outbox",isDirectory:true).appendingPathComponent(libraryID,isDirectory:true))
    }

    private nonisolated func transaction<T>(access: String, file: StaticString, line: UInt, function: StaticString,
                                             _ updates: (Database) throws -> T) throws -> T {
        var stagedCaptures: [(RailwayNativeRecordCapture,String)] = []
        do {
            try Self.requireTopLevelAccess(access)
            return try writer.writeWithoutTransaction { db in
                // Keep the guard active during COMMIT and its GRDB observers too.
                try withConnection(access, db) {
                    var result: T?
                    try db.inTransaction {
                        syncTrace?.markOrigin(file: file, line: line, function: function)
                        // No capture for metadata writes, remote imports, local-only
                        // libraries, or libraries still using CloudKit.
                        if access == "write" {
                            for capture in try RailwayNativeRecordCapture.preparedAll(database:self,in:db) {
                                stagedCaptures.append((capture,try capture.begin(in:db)))
                            }
                        }
                        result = try updates(db)
                        for (capture,batchID) in stagedCaptures {try capture.finish(in:db,batchID:batchID)}
                        try lease.check()
                        return .commit
                    }
                    return result!
                }
            }
        } catch {
            for (capture,batchID) in stagedCaptures {capture.discardStaging(batchID:batchID)}
            Self.reportFailure(error, access: access, file: file, line: line)
            throw error
        }
    }

    nonisolated func writeMetadata<T>(file: StaticString = #fileID, line: UInt = #line,
                                      function: StaticString = #function, _ updates: (Database) throws -> T) throws -> T {
        try transaction(access: "metadataWrite", file: file, line: line, function: function, updates)
    }

    nonisolated func write<T>(file: StaticString = #fileID, line: UInt = #line,
                              function: StaticString = #function, _ updates: (Database) throws -> T) throws -> T {
        var tasksChanged = false
        var tagsChanged = false
        let value = try transaction(access: "write", file: file, line: line, function: function) { db in
            let value = try updates(db)
            tasksChanged = try DocumentTaskIndex.reconcile(in: db)
            tagsChanged = try DocumentTagIndex.reconcile(in: db)
            // The preview descriptor index mirrors the task/tag indexes: its triggers
            // mark changed documents dirty, and draining here keeps it current after
            // every local save and every synchronization import, with no path able to
            // forget it. Normally the dirty set holds only the just-written documents.
            _ = try DocumentPreviewDescriptorIndex.reconcile(in: db)
            return value
        }
        let notify: @Sendable () -> Void = { [self, tasksChanged, tagsChanged] in
            guard isAccessible else { return }
            if tasksChanged { NotificationCenter.default.post(name: .vellixTasksChanged, object: self) }
            if tagsChanged { NotificationCenter.default.post(name: .pennedTagsChanged, object: self) }
            NotificationCenter.default.post(name: .pennedCollectionsChanged, object: self)
        }
        // Never invoke a subscriber inline, including when GCD runs a database
        // closure on the main thread. Subscribers can immediately read or write.
        DispatchQueue.main.async(execute: notify)
        return value
    }
}

extension DatabaseMigrator {
    static var vellixMigrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_local_document_system") { db in
            try db.create(table: "spaces") { table in
                table.column("id", .text).primaryKey()
                table.column("title", .text).notNull()
                table.column("spaceDescription", .text)
                table.column("icon", .text)
                table.column("isArchived", .boolean).notNull().defaults(to: false)
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
                table.column("sortOrder", .double).notNull().defaults(to: 0)
            }

            try db.create(table: "folders") { table in
                table.column("id", .text).primaryKey()
                table.column("spaceID", .text).references("spaces", onDelete: .setNull)
                table.column("parentFolderID", .text).references("folders", onDelete: .setNull)
                table.column("title", .text).notNull()
                table.column("icon", .text)
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
                table.column("sortOrder", .double).notNull().defaults(to: 0)
            }

            try db.create(table: "templates") { table in
                table.column("id", .text).primaryKey()
                table.column("title", .text).notNull()
                table.column("templateDescription", .text).notNull()
                table.column("icon", .text)
                table.column("tipTapJSON", .text).notNull()
                table.column("category", .text).notNull()
                table.column("isBuiltIn", .boolean).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
            }

            try db.create(table: "documents") { table in
                table.column("id", .text).primaryKey()
                table.column("title", .text).notNull()
                table.column("subtitle", .text)
                table.column("icon", .text)
                table.column("cover", .text)
                table.column("appearanceJSON", .text)
                table.column("tipTapJSON", .text).notNull()
                table.column("plainText", .text).notNull().defaults(to: "")
                table.column("previewText", .text).notNull().defaults(to: "")
                table.column("spaceID", .text).references("spaces", onDelete: .setNull)
                table.column("folderID", .text).references("folders", onDelete: .setNull)
                table.column("parentDocumentID", .text).references("documents", onDelete: .setNull)
                table.column("isFavorite", .boolean).notNull().defaults(to: false)
                table.column("isArchived", .boolean).notNull().defaults(to: false)
                table.column("isTrashed", .boolean).notNull().defaults(to: false)
                table.column("trashedAt", .datetime)
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
                table.column("lastOpenedAt", .datetime)
                table.column("revision", .integer).notNull().defaults(to: 1)
                table.column("documentSchemaVersion", .integer).notNull().defaults(to: 1)
                table.column("wordCount", .integer).notNull().defaults(to: 0)
                table.column("characterCount", .integer).notNull().defaults(to: 0)
                table.column("estimatedReadingMinutes", .integer).notNull().defaults(to: 0)
                table.column("sortOrder", .double).notNull().defaults(to: 0)
                table.column("templateOriginID", .text).references("templates", onDelete: .setNull)
                table.check(sql: "parentDocumentID IS NULL OR parentDocumentID <> id")
            }

            try db.create(index: "documents_space_index", on: "documents", columns: ["spaceID"])
            try db.create(index: "documents_folder_index", on: "documents", columns: ["folderID"])
            try db.create(index: "documents_parent_index", on: "documents", columns: ["parentDocumentID"])
            try db.create(index: "documents_recent_index", on: "documents", columns: ["lastOpenedAt"])
            try db.create(index: "documents_trash_index", on: "documents", columns: ["isTrashed"])

            try db.create(table: "documentSnapshots") { table in
                table.column("id", .text).primaryKey()
                table.column("documentID", .text).notNull().references("documents", onDelete: .cascade)
                table.column("tipTapJSON", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("revision", .integer).notNull()
                table.column("reason", .text).notNull()
                table.column("isAutomatic", .boolean).notNull()
            }

            try db.create(index: "snapshots_document_index", on: "documentSnapshots", columns: ["documentID", "createdAt"])

            try db.create(table: "attachments") { table in
                table.column("id", .text).primaryKey()
                table.column("documentID", .text).notNull().references("documents", onDelete: .cascade)
                table.column("originalFileName", .text).notNull()
                table.column("storedFileName", .text).notNull()
                table.column("relativePath", .text).notNull()
                table.column("mimeType", .text)
                table.column("uti", .text)
                table.column("fileSize", .integer).notNull()
                table.column("thumbnailRelativePath", .text)
                table.column("createdAt", .datetime).notNull()
            }

            try db.create(index: "attachments_document_index", on: "attachments", columns: ["documentID"])

            try db.execute(sql: """
                CREATE VIRTUAL TABLE documentSearch USING fts5(
                    documentID UNINDEXED,
                    title,
                    subtitle,
                    content,
                    preview,
                    tokenize='porter unicode61'
                )
                """
            )
        }

        migrator.registerMigration("v2_document_appearance") { db in
            if try !db.columns(in: "documents").contains(where: { $0.name == "appearanceJSON" }) {
                try db.alter(table: "documents") { table in
                    table.add(column: "appearanceJSON", .text)
                }
            }
        }

        migrator.registerMigration("v3_tiptap_editor_storage") { db in
            try renameEditorColumnIfNeeded(in: db, table: "documents")
            try renameEditorColumnIfNeeded(in: db, table: "documentSnapshots")
            try renameEditorColumnIfNeeded(in: db, table: "templates")
        }

        migrator.registerMigration("v4_nested_page_trash_ownership") { db in
            try db.alter(table: "documents") { table in
                table.add(column: "trashBatchID", .text)
            }
        }

        migrator.registerMigration("v5_inline_page_references") { db in
            let parents = try DocumentRecord.fetchAll(db, sql: """
                SELECT * FROM documents WHERE id IN (
                    SELECT parentDocumentID FROM documents WHERE parentDocumentID IS NOT NULL
                    AND isTrashed = 0 AND isArchived = 0
                )
                """)
            for var parent in parents {
                let children = try String.fetchAll(db, sql: """
                    SELECT id FROM documents WHERE parentDocumentID = ? AND isTrashed = 0 AND isArchived = 0
                    ORDER BY sortOrder ASC, createdAt ASC, id ASC
                    """, arguments: [parent.id])
                let placed = TipTapContentAnalyzer.pageReferenceIDs(in: parent.tipTapJSON)
                guard children.contains(where: { !placed.contains($0) }) else { continue }
                // The old header-only implementation did not save positions. Preserve those pages at the end.
                parent.tipTapJSON = try TipTapContentAnalyzer.appendingPageReferences(to: parent.tipTapJSON, documentIDs: children)
                parent.revision += 1
                try db.execute(sql: "UPDATE documents SET tipTapJSON = ?, revision = ? WHERE id = ?",
                               arguments: [parent.tipTapJSON, parent.revision, parent.id])
            }
        }

        migrator.registerMigration("v6_page_card_style") { db in
            try db.alter(table: "documents") { table in
                table.add(column: "cardStyleJSON", .text)
            }
        }

        migrator.registerMigration("v7_folder_icon_colors") { db in
            try db.alter(table: "folders") { table in
                table.add(column: "iconColorHex", .text)
            }
            try db.create(index: "folders_parent_index", on: "folders", columns: ["parentFolderID"])
        }

        migrator.registerMigration("v8_user_templates_only") { _ in
            // Retain this identifier for existing installations, but never remove legacy templates.
        }

        migrator.registerMigration("v9_structured_templates") { db in
            try db.alter(table: "documents") { table in
                table.add(column: "templateID", .text).references("templates", onDelete: .setNull)
            }
            try db.alter(table: "templates") { table in
                table.add(column: "rootDocumentID", .text).references("documents", onDelete: .setNull)
            }
            try db.create(index: "documents_template_index", on: "documents", columns: ["templateID"])
        }

        migrator.registerMigration("v10_document_styles") { db in
            try db.create(table: "documentStyles") { table in
                table.column("id", .text).primaryKey()
                table.column("title", .text).notNull()
                table.column("styleJSON", .text).notNull()
                table.column("fingerprint", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("v11_document_tasks") { db in
            try DocumentTaskIndex.install(in: db)
        }

        migrator.registerMigration("v12_calendar_event_notes") { db in
            try CalendarEventNoteRepository.install(in: db)
        }

        migrator.registerMigration("v13_document_collections") { db in
            try CollectionRepository.install(in: db)
        }

        migrator.registerMigration("v14_embedded_collections") { db in
            try CollectionMigration.embedInOwningDocuments(db)
        }

        let plainAppearanceJSON = DocumentAppearance.plain.encodedJSON()!
        migrator.registerMigration("v15_independent_collection_entry_styles") { db in
            try CollectionMigration.removeInheritedEntryStyles(db, defaultAppearanceJSON: plainAppearanceJSON)
        }

        migrator.registerMigration("v16_independent_spaces") { db in
            try SpaceOwnership.install(in: db)
        }

        migrator.registerMigration("v17_space_images") { db in
            try db.alter(table: "spaces") { table in
                table.add(column: "iconImageData", .blob)
            }
        }

        migrator.registerMigration("v18_daily_notes") { db in
            try DailyNoteMigration.install(in: db)
        }

        migrator.registerMigration("v19_document_tags") { db in
            try DocumentTagIndex.install(in: db)
        }

        migrator.registerMigration("v20_account_library_ownership") { db in
            try LibraryOwnership.install(in: db)
        }
        migrator.registerMigration("v21_library_access_guards") { db in
            try LibraryAccess.install(in: db)
        }
        migrator.registerMigration("v22_cloudkit_record_journal") { db in
            try LibrarySyncSchema.install(in: db)
        }
        migrator.registerMigration("v23_bootstrap_space_provenance") { db in
            try SpaceOwnership.installBootstrapTracking(in: db)
        }
        migrator.registerMigration("v24_task_history_pages") { db in
            try db.execute(sql: "INSERT OR IGNORE INTO taskDocumentChanges SELECT id FROM documents")
            _ = try DocumentTaskIndex.reconcile(in: db)
        }
        migrator.registerMigration("v25_publication_queue") { db in
            try db.execute(sql: """
                CREATE TABLE publicationJobs (
                  ownerKey TEXT NOT NULL, libraryID TEXT NOT NULL REFERENCES libraries(id) ON DELETE CASCADE, documentID TEXT NOT NULL,
                  statusJSON TEXT NOT NULL, intent TEXT NOT NULL DEFAULT 'active',
                  dirty INTEGER NOT NULL DEFAULT 1, sequence INTEGER NOT NULL DEFAULT 1,
                  attempts INTEGER NOT NULL DEFAULT 0, retryAt DOUBLE NOT NULL DEFAULT 0,
                  error TEXT, blocked INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY(ownerKey,libraryID,documentID)
                );
                """)
            // Include dependencies and imports, not just editor body revisions. These
            // marks commit/roll back with the original save; hashes coalesce no-ops.
            for table in ["documents", "attachments", "spaces", "documentStyles", "collections", "collectionFields", "collectionViews", "collectionEntries", "collectionValues"] {
                for event in ["INSERT", "UPDATE", "DELETE"] {
                    try db.execute(sql: """
                        CREATE TRIGGER publication_dirty_\(table)_\(event) AFTER \(event) ON \(table)
                        BEGIN UPDATE publicationJobs SET dirty=1,sequence=sequence+1,retryAt=0
                        WHERE intent='active' AND (libraryID=penned_library() OR penned_library()='*'); END;
                        """)
                }
            }
        }
        migrator.registerMigration("v26_publication_revocations") { db in
            try db.execute(sql: """
                CREATE TRIGGER publication_trash AFTER UPDATE OF isTrashed,isArchived ON documents
                WHEN NEW.isTrashed=1 OR NEW.isArchived=1
                BEGIN UPDATE publicationJobs SET intent='stop',dirty=1,blocked=0,retryAt=0,sequence=sequence+1
                WHERE documentID=NEW.id AND intent<>'inactive' AND (libraryID=penned_library() OR penned_library()='*'); END;
                CREATE TRIGGER publication_delete AFTER DELETE ON documents
                BEGIN UPDATE publicationJobs SET intent='stop',dirty=1,blocked=0,retryAt=0,sequence=sequence+1
                WHERE documentID=OLD.id AND intent<>'inactive' AND (libraryID=penned_library() OR penned_library()='*'); END;
                UPDATE publicationJobs SET intent='stop',dirty=1,blocked=0,retryAt=0
                WHERE intent='active' AND (NOT EXISTS(SELECT 1 FROM documents WHERE id=documentID)
                  OR documentID IN (SELECT id FROM documents WHERE isTrashed=1 OR isArchived=1));
                """)
        }

        migrator.registerMigration("v27_publication_collection_views") { db in
            try db.execute(sql: """
                UPDATE publicationJobs SET dirty=1,sequence=sequence+1,retryAt=0
                WHERE intent='active' AND blocked=0;
                """)
        }

        migrator.registerMigration("v28_publication_author_avatar") { db in
            try db.execute(sql: "UPDATE publicationJobs SET dirty=1,sequence=sequence+1,retryAt=0 WHERE intent='active' AND blocked=0 AND json_extract(statusJSON,'$.settings.showAuthor')=1")
        }
        migrator.registerMigration("v29_publication_linked_pages") { db in
            try db.execute(sql: "UPDATE publicationJobs SET dirty=1,sequence=sequence+1,retryAt=0 WHERE intent='active' AND blocked=0 AND json_extract(statusJSON,'$.settings.allowFollowLinkedContent')=1")
        }

        migrator.registerMigration("v30_safari_clip_receipts") { db in
            // Local delivery receipts prevent duplicate imports after a crash. The actual
            // article, source metadata, tags and image records use normal document sync.
            try db.execute(sql: """
                CREATE TABLE webClipImports (
                  id TEXT PRIMARY KEY NOT NULL,
                  libraryID TEXT NOT NULL REFERENCES libraries(id) ON DELETE CASCADE,
                  documentID TEXT REFERENCES documents(id) ON DELETE SET NULL,
                  sourceURL TEXT NOT NULL, author TEXT NOT NULL, siteName TEXT NOT NULL,
                  createdAt DATETIME NOT NULL
                );
                """)
        }

        migrator.registerMigration("v31_template_gallery_cache") { db in
            // Public gallery metadata is a local cache, not part of private library sync.
            try db.execute(sql: """
                CREATE TABLE galleryCategories (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    sortOrder DOUBLE NOT NULL,
                    createdAt DATETIME NOT NULL,
                    updatedAt DATETIME NOT NULL
                );
                CREATE TABLE galleryTemplates (
                    id TEXT PRIMARY KEY NOT NULL,
                    categoryID TEXT NOT NULL REFERENCES galleryCategories(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    templateDescription TEXT NOT NULL,
                    revision INTEGER NOT NULL,
                    sortOrder DOUBLE NOT NULL,
                    createdAt DATETIME NOT NULL,
                    updatedAt DATETIME NOT NULL
                );
                CREATE INDEX galleryTemplates_category_order
                    ON galleryTemplates(categoryID, sortOrder);
                """)
        }

        migrator.registerMigration("v32_cloudkit_document_baselines") { db in
            // Older conflict handling could transplant a current tag onto a
            // draft it never merged. Force those queued drafts to reconcile.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS librarySyncBaselines (
                  libraryID TEXT NOT NULL, recordName TEXT NOT NULL,
                  payload BLOB NOT NULL, PRIMARY KEY(libraryID,recordName)
                );
                INSERT OR IGNORE INTO librarySyncBaselines(libraryID,recordName,payload)
                SELECT libraryID,recordName,payload FROM librarySyncItems
                WHERE recordName LIKE 'documents-%' AND deleted=0 AND dirty=0
                  AND mutationID=ackMutation AND length(systemFields)>0;
                UPDATE librarySyncItems SET systemFields=NULL, ackMutation=''
                WHERE dirty=1 AND deleted=0 AND recordName LIKE 'documents-%'
                  AND EXISTS (
                    SELECT 1 FROM librarySyncConflicts AS retained
                    WHERE retained.libraryID=librarySyncItems.libraryID
                      AND retained.recordName=librarySyncItems.recordName
                      AND retained.deleted=0
                      AND retained.reason='Incoming remote revision retained; unsynced local changes protected'
                  );
                """)
        }

        migrator.registerMigration("v33_preview_descriptors") { db in
            // A local-only derived index of preview-relevant document facts. It is
            // deliberately outside LibrarySyncSchema.tables (no sync triggers are
            // created for it) so the sync record validator's exact column-set match
            // against `documents` is never affected. Existing descriptors
            // are filled in separately after the workspace is mounted.
            try DocumentPreviewDescriptorIndex.install(in: db)
        }

        migrator.registerMigration("v34_shared_reminder_references") { db in
            try DocumentTaskIndex.installReferences(in: db)
        }

        migrator.registerMigration("v35_railway_native_journal") { db in
            try RailwayWorkspaceIntegration.install(in:db)
        }

        migrator.registerMigration("v36_railway_migration_fence") { db in
            try RailwayMigrationFence.install(in:db)
        }

        migrator.registerMigration("v37_penned_cloud_fence_messages") { db in
            try RailwayMigrationFence.refreshTriggers(in:db)
        }

        migrator.registerMigration("v38_penned_cloud_retirement") { db in
            try db.execute(sql:"CREATE TABLE IF NOT EXISTS pennedCloudRetirement(libraryID TEXT PRIMARY KEY,ownerKey TEXT NOT NULL)")
        }

        return migrator
    }

    private nonisolated static func renameEditorColumnIfNeeded(
        in db: Database,
        table: String
    ) throws {
        let columns = try db.columns(in: table)
        let hasLegacyColumn = columns.contains { $0.name == "blockNoteJSON" }
        let hasTipTapColumn = columns.contains { $0.name == "tipTapJSON" }

        guard hasLegacyColumn, !hasTipTapColumn else {
            return
        }

        try db.execute(sql: "ALTER TABLE \(table) RENAME COLUMN blockNoteJSON TO tipTapJSON")
    }
}
