import Foundation
import GRDB

// Release-controlled, not a user preference. The automatic rollout is enabled;
// account, editor, ownership, and migration verification gates still apply.
nonisolated enum PennedCloudRollout {
    static let automaticMigrationEnabled=true
    // Console-only diagnostic metadata; never print document contents, paths,
    // account IDs, tokens, or raw server messages.
    static func traceFailure(_ error:Error) {
        PennedMigrationDiagnostics.shared.record("migration_failure",fields:["errors":PennedMigrationDiagnostics.errorChain(error)])
        if case RailwayError.http(let status,_,_)=error {
            print("[Penned Cloud Migration] request failed HTTP \(status)")
        } else if let urlError=error as? URLError {
            print("[Penned Cloud Migration] transport error code=\(urlError.code.rawValue)")
        } else if error is CancellationError {
            print("[Penned Cloud Migration] cancelled; consult durable migration state for retry")
        } else {
            print("[Penned Cloud Migration] failure type=\(String(reflecting:type(of:error)))")
        }
    }

    static func isRetired(in db:Database,libraryID:String)throws->Bool {
        try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM pennedCloudRetirement WHERE libraryID=?)",arguments:[libraryID]) ?? false
    }
    static func isRetired(database:AppDatabase,libraryID:String)throws->Bool {
        try database.read{try isRetired(in:$0,libraryID:libraryID)}
    }
    // Retirement is monotonic. A stale, offline, or unauthenticated response
    // must never clear an observed account-wide cutover.
    static func recordRetirement(database:AppDatabase,ownerKey:String)throws {
        let id=LibraryRecord.accountID(ownerKey:ownerKey)
        try database.writeMetadata{db in
            guard try LibraryAccess.allows(id,in:db),
                  try String.fetchOne(db,sql:"SELECT ownerKey FROM libraries WHERE id=?",arguments:[id])==ownerKey else{throw RailwayError.accountMismatch}
            try db.execute(sql:"INSERT OR IGNORE INTO pennedCloudRetirement VALUES(?,?)",arguments:[id,ownerKey])
        }
    }

    static func shouldMigrate(enabled:Bool,accountReady:Bool,legacy:Bool,fenced:Bool,hasEditor:Bool)->Bool {
        enabled && accountReady && (legacy || fenced) && !hasEditor
    }
}

// The server's verified account receipt authorizes adoption, not a second
// legacy import. Capture local edits and immutable recovery bytes before any
// cloud snapshot can replace this device's old graph.
nonisolated enum RailwaySecondaryAdoption {
    private static let derivedDocumentFields:Set<String>=["lastOpenedAt","plainText","previewText","wordCount","characterCount","estimatedReadingMinutes"]
    static func equivalent(_ row:RailwayMigrationRow,_ remote:RailwayRecord)throws->Bool{
        guard !row.deleted,!remote.isDeleted,row.name==remote.key.stable,
              let local=row.payload?.object,let cloud=remote.payload?.object,
              let def=RailwayNativeSchema.tables[row.resource] else{return false}
        for (key,type) in def.types where !(row.resource=="documents" && derivedDocumentFields.contains(key)){
            guard let a=local[key],let b=cloud[key] else{return false}
            if a==b{continue}
            // PostgreSQL and SQLite encode timestamps, bytea and integers
            // differently. Compare actual typed values, not wire formatting.
            if try RailwayGRDBConversion.databaseValue(a,type:type) != RailwayGRDBConversion.databaseValue(b,type:type){return false}
        }
        return true
    }
    static func conditionalRow(_ row:RailwayMigrationRow,remote:RailwayRecord?,dirty:Bool,baseline:RailwayMigrationRow?)throws->RailwayMigrationRow?{
        let base:String
        if let remote {
            guard !remote.isDeleted,try !equivalent(row,remote),dirty else{return nil}
            // A matching CloudKit document baseline proves a causal edit.
            // Other authored records can use their persisted edit time only
            // when it is strictly newer; unresolved branches remain archived.
            let causal=try baseline.map{try equivalent($0,remote)} ?? false
            let newer:Bool
            if !row.deleted,let timestamp=remote.changed_at{
                newer=(try RailwayJSON.date(row.changedAt)) > (try RailwayJSON.date(timestamp))
            }else{newer=false}
            guard baseline != nil ? causal:newer else{return nil}
            base=remote.revision
        }else{
            // A zero base is a create-only operation; server tombstones
            // reject it, so absent snapshot rows cannot resurrect deletions.
            guard !row.deleted,row.resource != "librarySpaceDefaults" else{return nil}
            base="0"
        }
        _ = try RailwayCursor(base)
        return .init(resource:row.resource,key:row.key,changedAt:row.changedAt,deleted:row.deleted,payload:row.payload,baseRevision:base)
    }

    // Fetch the cloud's complete, device-scoped snapshot before selecting any
    // offline writes. No local transaction or write fence spans network I/O.
    static func fetchSnapshot(account:RailwayAccountSession,journal:RailwayJournal,receipt:RailwayMigrationReceipt)async throws->RailwaySnapshot{
        let api=RailwaySyncAPI(account:account)
        let snapshot=try await RailwayMigrationCommitPolicy.retryStage{try await api.snapshot()}
        guard try RailwayCursor(snapshot.cursor)>=RailwayCursor(receipt.headCursor) else{throw RailwayError.staleCheckpoint}
        try journal.stageSnapshot(snapshot)
        var after=try journal.checkpoint().snapshotAfter
        while try RailwayCursor(after)<RailwayCursor(snapshot.itemCount){
            try Task.checkCancellation()
            let current=try await account.binding()
            guard current.libraryID==journal.libraryID,current.deviceID==journal.deviceID else{throw RailwayError.accountMismatch}
            let page=try await RailwayMigrationCommitPolicy.retryStage{try await api.page(snapshot.snapshotID,after:after)}
            guard page.cursor==snapshot.cursor,try RailwayCursor(page.nextAfter)>RailwayCursor(after) else{throw RailwayError.invalidResponse}
            try journal.stagePage(page,id:snapshot.snapshotID);after=page.nextAfter
        }
        return snapshot
    }
    static func fetchAssets(account:RailwayAccountSession,libraryID:String,deviceID:String)async throws->[String:RailwayAsset]{
        var result:[String:RailwayAsset]=[:],after=""
        while true{
            try Task.checkCancellation()
            let current=try await account.binding()
            guard current.libraryID==libraryID,current.deviceID==deviceID else{throw RailwayError.accountMismatch}
            let page=try await RailwayMigrationCommitPolicy.retryStage{
                try await account.request(RailwayAssetPage.self,"GET",["internal","sync","assets"],query:[.init(name:"after",value:after),.init(name:"limit",value:"200")])
            }
            for asset in page.data{
                guard AttachmentStore.validRelativePath(asset.path),result[asset.path]==nil else{throw RailwayError.invalidResponse}
                result[asset.path]=asset
            }
            if !page.hasMore{return result}
            guard page.nextAfter != after else{throw RailwayError.invalidResponse};after=page.nextAfter
        }
    }

    static func complete(database:AppDatabase,ownerKey:String,deviceID:String,receipt:RailwayMigrationReceipt,
                         snapshot:RailwaySnapshot,remoteAssets:[String:RailwayAsset],attachments:AttachmentStore,
                         staging:URL,recovery:URL)throws{
        let id=database.libraryID
        guard RailwayAccountSession.libraryID(ownerKey:ownerKey)==id,receipt.libraryID==id else{throw RailwayError.accountMismatch}
        let state=RailwayMigrationState(migrationID:receipt.migrationID,libraryID:id,ownerKey:ownerKey,
            confirmedAt:RailwayJSON.timestamp(),phase:.cutover,package:nil,receipt:receipt)
        _ = try RailwayActivationPermit.restore(state,libraryID:id,ownerKey:ownerKey)
        guard try RailwayCursor(snapshot.cursor)>=RailwayCursor(receipt.headCursor) else{throw RailwayError.staleCheckpoint}
        let archiveID=UUID().uuidString,batchID=UUID().uuidString
        let folder=recovery.appendingPathComponent(archiveID,isDirectory:true)
        let files=folder.appendingPathComponent("Attachments",isDirectory:true)
        let queuedFiles=staging.appendingPathComponent(batchID,isDirectory:true)
        let fm=FileManager.default
        try database.writeMetadata{db in
            guard try LibraryAccess.current(in:db)==id,
                  try String.fetchOne(db,sql:"SELECT ownerKey FROM libraries WHERE id=?",arguments:[id])==ownerKey,
                  try String.fetchOne(db,sql:"SELECT deviceID FROM railwayLocalBinding WHERE libraryID=?",arguments:[id])==deviceID,
                  try PennedCloudRollout.isRetired(in:db,libraryID:id) else{throw RailwayError.accountMismatch}
            if let old=try Data.fetchOne(db,sql:"SELECT payload FROM railwayMigrationState WHERE libraryID=?",arguments:[id]){
                let previous=try JSONDecoder().decode(RailwayMigrationState.self,from:old)
                guard previous.ownerKey==ownerKey,previous.phase != .cutover else{throw RailwayError.staleCheckpoint}
            }
            if let fence=try RailwayMigrationFence.owner(in:db),fence != id{throw RailwayError.accountMismatch}
            let checkpoint=try Row.fetchOne(db,sql:"SELECT snapshotID,snapshotCursor,snapshotAfter FROM railwayCheckpoint WHERE libraryID=? AND deviceID=?",arguments:[id,deviceID])
            guard (checkpoint?["snapshotID"] as String?)==snapshot.snapshotID,(checkpoint?["snapshotCursor"] as String?)==snapshot.cursor,
                  (checkpoint?["snapshotAfter"] as String?)==snapshot.itemCount else{throw RailwayError.staleCheckpoint}
            let staged=try Data.fetchAll(db,sql:"SELECT payload FROM railwaySnapshotStage WHERE libraryID=? AND deviceID=? AND snapshotID=?",arguments:[id,deviceID,snapshot.snapshotID])
            guard String(staged.count)==snapshot.itemCount else{throw RailwayError.migrationNotVerified}
            var remote:[String:RailwayRecord]=[:]
            for bytes in staged {
                let row=try JSONDecoder().decode(RailwayRecord.self,from:bytes)
                guard remote.updateValue(row,forKey:row.key.stable)==nil else{throw RailwayError.invalidResponse}
                _ = try RailwayCursor(row.revision)
            }
            let captured=try RailwayLegacyCapture(database:database,attachments:attachments).captureRows(in:db,libraryID:id,ownerKey:ownerKey)
            // The legacy inbox, baselines, conflicts and mutation identities are
            // retained in SQLite. Preserve all available attachment bytes from
            // these records too, even when no current document references them.
            var paths=captured.1
            var dirty=Set<String>(),baselines:[String:RailwayMigrationRow]=[:]
            for table in ["librarySyncItems","librarySyncInbox","librarySyncConflicts","librarySyncBaselines"]{
                let columns=table=="librarySyncItems" ? "payload,deleted,dirty":table=="librarySyncBaselines" ? "payload,0 AS deleted,0 AS dirty":"payload,deleted,0 AS dirty"
                for entry in try Row.fetchAll(db,sql:"SELECT \(columns) FROM \(table) WHERE libraryID=?",arguments:[id]){
                    let native=try JSONDecoder().decode(SyncRow.self,from:entry["payload"])
                    paths.formUnion(native.assetPaths.filter(AttachmentStore.validRelativePath))
                    if let mapped=try? RailwayNativeRecordMapping.convert(native,deleted:entry["deleted"],changedAt:"1970-01-01T00:00:00.000Z"){
                        paths.formUnion(RailwayNativeRecordMapping.assetPaths(mapped))
                        if table=="librarySyncItems",(entry["dirty"] as Bool){dirty.insert(mapped.name)}
                        if table=="librarySyncBaselines"{baselines[mapped.name]=mapped}
                    }
                }
            }
            try fm.createDirectory(at:files,withIntermediateDirectories:true)
            var available:[String:RailwayMigrationAsset]=[:],missing:[String]=[]
            for path in paths.sorted(){
                try Task.checkCancellation()
                let source=try attachments.validatedFileURL(relativePath:path)
                guard fm.fileExists(atPath:source.path) else{missing.append(path);continue}
                let target=files.appendingPathComponent(path)
                try fm.copyItem(at:source,to:target)
                let digest=try RailwayFileIntegrity.digest(source)
                try RailwayFileIntegrity.verify(target,sha256:digest.sha256,bytes:digest.bytes)
                available[path] = .init(path:path,sha256:digest.sha256,bytes:digest.bytes)
            }
            let backup=RailwayMigrationPackage(rows:captured.0,assets:available.values.sorted{$0.path<$1.path})
            try RailwayJSON.encoder.encode(backup).write(to:folder.appendingPathComponent("library.json"),options:.atomic)
            try RailwayJSON.encoder.encode(missing).write(to:folder.appendingPathComponent("uncached-files.json"),options:.atomic)
            var candidates:[RailwayMigrationRow]=[],uploadAssets:[String:RailwayMigrationAsset]=[:]
            var archived=0
            for row in captured.0 {
                let cloud=remote[row.name]
                if let cloud,try equivalent(row,cloud){continue}
                // Keep visible recovery revisions for conflicting authored
                // records, including queued changes that may later be superseded.
                if LibrarySyncSchema.tables.contains(row.resource),let definition=RailwayNativeSchema.tables[row.resource]{
                    var values:[String:SyncValue]=[:]
                    if let body=row.payload?.object{
                        for (column,type) in definition.types{if let value=body[column]{values[column]=try SyncValue(RailwayGRDBConversion.databaseValue(value,type:type))}}
                    }else{
                        for (key,value) in row.key{values[key] = .text(value)}
                    }
                    let native:SyncRow
                    if !row.deleted,let original=try Row.fetchOne(db,sql:"SELECT * FROM \(RailwayGRDBConversion.quoted(row.resource)) WHERE \(definition.keys.map{RailwayGRDBConversion.quoted($0)+"=?"}.joined(separator:" AND "))",arguments:StatementArguments(definition.keys.map{row.key[$0]!.databaseValue})){
                        native=SyncRow(table:row.resource,row:original)
                    }else{native=SyncRow(table:row.resource,values:values)}
                    let bytes=try native.encoded
                    try db.execute(sql:"INSERT INTO librarySyncConflicts(id,libraryID,recordName,payload,deleted,reason,createdAt) SELECT ?,?,?,?,?,?,? WHERE NOT EXISTS(SELECT 1 FROM librarySyncConflicts WHERE libraryID=? AND recordName=? AND payload=? AND deleted=?)",arguments:[UUID().uuidString,id,native.recordName,bytes,row.deleted,"Version retained before Penned Cloud device adoption",Date(),id,native.recordName,bytes,row.deleted])
                    archived+=1
                }
                guard let candidate=try conditionalRow(row,remote:cloud,dirty:dirty.contains(row.name),baseline:baselines[row.name]) else{continue}
                var required:[String:RailwayMigrationAsset]=[:],valid=true
                for path in RailwayNativeRecordMapping.assetPaths(row){
                    if let existing=remoteAssets[path]{
                        if let local=available[path],local.sha256 != existing.sha256{valid=false;break}
                    }else if let local=available[path]{required[path]=local}
                    else{valid=false;break}
                }
                guard valid else{continue}
                candidates.append(candidate);uploadAssets.merge(required){a,_ in a}
            }
            if !candidates.isEmpty{
                if !uploadAssets.isEmpty{try fm.createDirectory(at:queuedFiles,withIntermediateDirectories:true)}
                for asset in uploadAssets.values {
                    let target=queuedFiles.appendingPathComponent(asset.path)
                    try fm.copyItem(at:files.appendingPathComponent(asset.path),to:target)
                    try RailwayFileIntegrity.verify(target,sha256:asset.sha256,bytes:asset.bytes)
                }
                let batch=RailwayNativePendingBatch(id:batchID,package:.init(rows:candidates,assets:uploadAssets.values.sorted{$0.path<$1.path}))
                try db.execute(sql:"INSERT INTO railwayNativeRowOutbox VALUES(?,?,?,?,?)",arguments:[id,deviceID,batchID,try RailwayJSON.encoder.encode(batch),Date().timeIntervalSince1970])
            }
            // Seed only provisional local identities. Snapshot application
            // removes absent legacy rows, but queued offline writes are sent
            // first and reconciled with the resulting authoritative versions.
            for row in captured.0 where !row.deleted{
                let provisional=RailwayRecord(resource:row.resource,record_key:row.key,revision:"0",payload:row.payload,deleted:false,changed_at:row.changedAt,edit_source:nil,ordinal:nil,cursor:nil)
                try db.execute(sql:"INSERT OR IGNORE INTO railwayMirror VALUES(?,?,?,?)",arguments:[id,deviceID,row.name,try RailwayJSON.encoder.encode(provisional)])
            }
            // A prior interrupted legacy attempt may have held this same
            // library's fence. Release it only with the verified provider switch.
            try db.execute(sql:"DELETE FROM railwayMigrationFence WHERE slot=1 AND libraryID=?",arguments:[id])
            try db.execute(sql:"UPDATE libraries SET syncEnabled=0 WHERE id=?",arguments:[id])
            try db.execute(sql:"INSERT INTO railwayMigrationState VALUES(?,?) ON CONFLICT(libraryID) DO UPDATE SET payload=excluded.payload",arguments:[id,try RailwayJSON.encoder.encode(state)])
            try db.execute(sql:"INSERT INTO railwayMigrationLog(libraryID,occurredAt,event,rows,assets) VALUES(?,?,'secondary_adopted',?,?)",arguments:[id,Date().timeIntervalSince1970,candidates.count,uploadAssets.count])
            try db.execute(sql:"INSERT INTO railwayRecovery VALUES(?,?,?,?,?)",arguments:[id,deviceID,"adoption:"+archiveID,try RailwayJSON.encoder.encode(backup),Date().timeIntervalSince1970])
            PennedMigrationDiagnostics.shared.record("secondary_adoption_prepared",fields:["localRows":captured.0.count,"cloudRows":remote.count,"queuedRows":candidates.count,"queuedAssets":uploadAssets.count,"recoveryRows":archived,"uncachedAssets":missing.count])
        }
        PennedMigrationDiagnostics.shared.record("secondary_adoption_committed",fields:["migrationID":receipt.migrationID])
        print("[Penned Cloud Migration] SUCCESS — verified existing cloud library adopted")
    }
}
