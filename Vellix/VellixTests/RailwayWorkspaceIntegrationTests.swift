import Foundation
import GRDB
import Testing
@testable import Vellix

nonisolated private struct RailwayFixtureApplier: RailwayRowApplying {
    func apply(_ records:[RailwayRecord],in db:Database,libraryID:String)throws {
        for record in records {
            try db.execute(sql:"INSERT OR REPLACE INTO railwayWorkspaceFixture VALUES (?,?)",
                arguments:[record.key.stable,record.revision])
        }
    }
}

@Suite @MainActor
struct RailwayWorkspaceIntegrationTests {
    @Test func providerSelectionRequiresDurableVerifiedCutover() throws {
        let root=try AppDatabase.makeInMemory()
        let owner="apple:workspace-fixture"
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:owner)
        let database=root.scoped(to:library.id)
        #expect(RailwayWorkspaceRoute.read(database,ownerKey:owner) == .legacy)
        let log=try RailwayMigrationLogStore(database:database,libraryID:library.id)
        let manifest=RailwayMigrationManifest(rows:0,assets:0,digest:String(repeating:"a",count:64))
        let receipt=RailwayMigrationReceipt(migrationID:"fixture",libraryID:library.id,manifest:manifest,pending:0,headCursor:"1",verified:true,status:"applied",authoritative:nil)
        var state=RailwayMigrationState(migrationID:"fixture",libraryID:library.id,ownerKey:owner,confirmedAt:RailwayJSON.timestamp(),phase:.verified,package:nil,receipt:receipt)
        try log.save(state,event:"fixture")
        #expect(RailwayWorkspaceRoute.read(database,ownerKey:owner) == .blocked)
        state.phase = .cutover
        try log.save(state,event:"fixture")
        #expect(RailwayWorkspaceRoute.read(database,ownerKey:owner) == .railway)
        #expect(RailwayWorkspaceRoute.read(database,ownerKey:"apple:other") == .blocked)
        state.receipt=nil
        try log.save(state,event:"fixture")
        #expect(RailwayWorkspaceRoute.read(database,ownerKey:owner) == .blocked)
        #expect(RailwayWorkspaceRoute.read(root.scoped(to:"local"),ownerKey:owner) == .local)
    }

    @Test func retirementIsDurableOwnerScopedAndDoesNotEraseLocalEdits() throws {
        let root=try AppDatabase.makeInMemory()
        let owner="apple:retired-fixture"
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:owner)
        let db=root.scoped(to:library.id)
        let other=try LibraryRepository(database:root).accountLibrary(ownerKey:"apple:other-retirement")
        let space=try SpaceRepository(database:db).create(title:"Before retirement")
        let legacy=LibrarySyncStore(database:root,libraryID:library.id,ownerKey:owner,cloudAccountID:"fixture")
        try legacy.enable(confirmed:true)
        #expect(RailwayWorkspaceRoute.read(db,ownerKey:owner) == .legacy)
        try PennedCloudRollout.recordRetirement(database:db,ownerKey:owner)
        #expect(try PennedCloudRollout.isRetired(database:db,libraryID:library.id))
        #expect(RailwayWorkspaceRoute.read(db,ownerKey:owner) == .blocked)
        #expect(RailwayWorkspaceRoute.read(root.scoped(to:other.id),ownerKey:"apple:other-retirement") == .legacy)
        #expect(throws: LibrarySyncError.self) {try legacy.enable(confirmed:true)}
        #expect(throws: LibrarySyncError.self) {try db.read {try legacy.requireBinding(in:$0)}}
        try db.write {try $0.execute(sql:"UPDATE spaces SET title='Offline edit preserved' WHERE id=?",arguments:[space.id])}
        #expect(try SpaceRepository(database:db).space(id:space.id)?.title=="Offline edit preserved")
        #expect(throws: RailwayError.accountMismatch) {try PennedCloudRollout.recordRetirement(database:db,ownerKey:"apple:wrong")}
        #expect(try PennedCloudRollout.isRetired(database:root.scoped(to:library.id),libraryID:library.id))
        #expect(!PennedCloudRollout.shouldMigrate(enabled:PennedCloudRollout.automaticMigrationEnabled,accountReady:true,legacy:false,fenced:false,hasEditor:false))
    }

    @Test func protectedEditorKeepsRemoteRowsDurableUntilSafeToApply() throws {
        let root=try AppDatabase.makeInMemory()
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:"apple:editor-fixture")
        let database=root.scoped(to:library.id)
        try database.writeMetadata { db in
            try db.execute(sql:"CREATE TABLE railwayWorkspaceFixture (recordName TEXT PRIMARY KEY,revision TEXT NOT NULL)")
        }
        let device=UUID().uuidString
        let journal=try RailwayJournal(database:database,libraryID:library.id,deviceID:device,applier:RailwayFixtureApplier())
        let row=RailwayRecord(resource:"folders",record_key:["id":"fixture"],revision:"1",payload:.object(["title":.string("Remote")]),deleted:false,changed_at:nil,edit_source:nil,ordinal:nil,cursor:nil)
        let snapshot=RailwaySnapshot(snapshotID:UUID().uuidString,cursor:"1",itemCount:"1",expiresAt:RailwayJSON.timestamp())
        try journal.stageSnapshot(snapshot)
        try journal.stagePage(.init(items:[row],nextAfter:"1",hasMore:false,cursor:"1"),id:snapshot.snapshotID)
        #expect(try !journal.finishSnapshot(snapshot,allowApply:false))
        #expect(try journal.localDiagnostics().deferredRecords == 1)
        #expect(try journal.checkpoint().pendingAck == "snapshot:"+snapshot.snapshotID)
        #expect(try database.read {try Int.fetchOne($0,sql:"SELECT count(*) FROM railwayWorkspaceFixture")} == 0)
        try journal.didAcknowledge("1",pending:"snapshot:"+snapshot.snapshotID)

        // Recreate the journal to prove this is persisted SQLite state, not an
        // in-memory editor queue that vanishes on process termination.
        let reopened=try RailwayJournal(database:database,libraryID:library.id,deviceID:device,applier:RailwayFixtureApplier())
        let empty=RailwayPull(transactions:[],nextCursor:"1",hasMore:false)
        #expect(try reopened.apply(empty,after:"1",allowApply:true))
        #expect(try reopened.localDiagnostics().deferredRecords == 0)
        #expect(try database.read {try String.fetchOne($0,sql:"SELECT revision FROM railwayWorkspaceFixture")} == "1")
        #expect(try !reopened.apply(empty,after:"1",allowApply:true))
    }
}


extension RailwayWorkspaceIntegrationTests {
    @Test func secondaryAdoptionKeepsCloudChangesAndQueuesLocalOnlyRecords() throws {
        let root=try AppDatabase.makeInMemory(),owner="apple:secondary-fixture"
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:owner)
        let db=root.scoped(to:library.id),device="secondary-fixture"
        let space=try SpaceRepository(database:db).create(title:"Old shared space")
        let other=try SpaceRepository(database:db).create(title:"Offline-only space")
        let storage=try db.railwayCaptureStorage()
        let capture=RailwayLegacyCapture(database:db,attachments:storage.attachments)
        let local=try capture.capture(libraryID:library.id,ownerKey:owner)
        let shared=try #require(local.rows.first{$0.resource=="spaces" && $0.key["id"]==space.id})
        var cloud=try #require(shared.payload?.object);cloud["title"] = .string("Newer cloud space")
        let remote=RailwayRecord(resource:shared.resource,record_key:shared.key,revision:"7",payload:.object(cloud),deleted:false,changed_at:RailwayJSON.timestamp(Date().addingTimeInterval(60)),edit_source:nil,ordinal:nil,cursor:nil)
        let defaults=local.rows.filter{$0.resource=="librarySpaceDefaults"}.map{RailwayRecord(resource:$0.resource,record_key:$0.key,revision:"8",payload:$0.payload,deleted:false,changed_at:$0.changedAt,edit_source:nil,ordinal:nil,cursor:nil)}
        let snapshot=RailwaySnapshot(snapshotID:"fixture",cursor:"8",itemCount:String(1+defaults.count),expiresAt:RailwayJSON.timestamp())
        let journal=try RailwayJournal(database:db,libraryID:library.id,deviceID:device,applier:RailwayGRDBRows(deviceID:device,editorProtected:{_,_ in false}))
        try db.writeMetadata{try $0.execute(sql:"INSERT INTO railwayLocalBinding VALUES (?,?)",arguments:[library.id,device])}
        try db.writeMetadata{sql in
            let fetched=try Row.fetchOne(sql,sql:"SELECT * FROM spaces WHERE id=?",arguments:[space.id])
            let row=try #require(fetched)
            let native=SyncRow(table:"spaces",row:row)
            try sql.execute(sql:"UPDATE librarySyncItems SET dirty=0 WHERE libraryID=? AND recordName=?",arguments:[library.id,native.recordName])
        }
        try PennedCloudRollout.recordRetirement(database:db,ownerKey:owner)
        try journal.stageSnapshot(snapshot);try journal.stagePage(.init(items:[remote]+defaults,nextAfter:snapshot.itemCount,hasMore:false,cursor:snapshot.cursor),id:snapshot.snapshotID)
        let receipt=RailwayMigrationReceipt(migrationID:"primary",libraryID:library.id,manifest:.init(rows:1,assets:0,digest:String(repeating:"a",count:64)),pending:0,headCursor:"7",verified:true,status:"applied",authoritative:nil)
        let archive=storage.staging.deletingLastPathComponent().appendingPathComponent("fixture-recovery")
        defer{try? FileManager.default.removeItem(at:archive)}
        #expect(throws:RailwayError.accountMismatch){try RailwaySecondaryAdoption.complete(database:db,ownerKey:"apple:wrong",deviceID:device,receipt:receipt,snapshot:snapshot,remoteAssets:[:],attachments:storage.attachments,staging:storage.staging,recovery:archive)}
        try RailwaySecondaryAdoption.complete(database:db,ownerKey:owner,deviceID:device,receipt:receipt,snapshot:snapshot,remoteAssets:[:],attachments:storage.attachments,staging:storage.staging,recovery:archive)
        #expect(RailwayWorkspaceRoute.read(db,ownerKey:owner) == .railway)
        let queued=try db.read{try Data.fetchAll($0,sql:"SELECT payload FROM railwayNativeRowOutbox WHERE libraryID=?",arguments:[library.id])}.map{try JSONDecoder().decode(RailwayNativePendingBatch.self,from:$0)}
        #expect(queued.count==1)
        #expect(queued.first?.package.rows.contains{$0.key["id"]==other.id && $0.baseRevision=="0"} == true)
        #expect(queued.first?.package.rows.contains{$0.key["id"]==space.id} == false)
        #expect(try db.read{try Int.fetchOne($0,sql:"SELECT count(*) FROM librarySyncConflicts WHERE libraryID=?",arguments:[library.id])} ?? 0 > 0)
        #expect(try !journal.finishSnapshot(snapshot))
        #expect(try SpaceRepository(database:db).space(id:space.id)?.title=="Old shared space")
        let batch=try #require(queued.first)
        let result=RailwayMigrationReceipt(migrationID:batch.id,libraryID:library.id,manifest:try batch.package.manifest(),pending:0,headCursor:"9",verified:true,status:"applied",authoritative:nil)
        try journal.receiveNativeRecordBatch(batch,receipt:result)
        let incoming=batch.package.rows.map{RailwayRecord(resource:$0.resource,record_key:$0.key,revision:"9",payload:$0.payload,deleted:false,changed_at:$0.changedAt,edit_source:nil,ordinal:nil,cursor:nil)}
        #expect(try journal.apply(.init(transactions:[.init(id:"local-merge",changes:incoming)],nextCursor:"9",hasMore:false),after:"8"))
        #expect(try SpaceRepository(database:db).space(id:space.id)?.title=="Newer cloud space")
        #expect(try SpaceRepository(database:db).space(id:other.id)?.title=="Offline-only space")
        #expect(try journal.localDiagnostics().pendingMutations==0)
    }
}

extension RailwayWorkspaceIntegrationTests {
    @Test func secondaryConditionalChangesRespectCloudBaselineAndTombstones() throws {
        let root=try AppDatabase.makeInMemory(),owner="apple:conditional-fixture"
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:owner),db=root.scoped(to:library.id)
        let space=try SpaceRepository(database:db).create(title:"Base")
        let storage=try db.railwayCaptureStorage()
        let local=try RailwayLegacyCapture(database:db,attachments:storage.attachments).capture(libraryID:library.id,ownerKey:owner)
        let baseline=try #require(local.rows.first{$0.resource=="spaces" && $0.key["id"]==space.id})
        var updated=try #require(baseline.payload?.object);updated["title"] = .string("Offline edit")
        let changed=RailwayMigrationRow(resource:baseline.resource,key:baseline.key,changedAt:baseline.changedAt,deleted:false,payload:.object(updated))
        let cloud=RailwayRecord(resource:baseline.resource,record_key:baseline.key,revision:"7",payload:baseline.payload,deleted:false,changed_at:RailwayJSON.timestamp(Date().addingTimeInterval(60)),edit_source:nil,ordinal:nil,cursor:nil)
        #expect(try RailwaySecondaryAdoption.conditionalRow(changed,remote:cloud,dirty:true,baseline:baseline)?.baseRevision=="7")
        #expect(try RailwaySecondaryAdoption.conditionalRow(changed,remote:cloud,dirty:false,baseline:baseline)==nil)
        #expect(try RailwaySecondaryAdoption.conditionalRow(changed,remote:cloud,dirty:true,baseline:nil)==nil)
        let tombstone=RailwayRecord(resource:baseline.resource,record_key:baseline.key,revision:"8",payload:nil,deleted:true,changed_at:cloud.changed_at,edit_source:nil,ordinal:nil,cursor:nil)
        #expect(try RailwaySecondaryAdoption.conditionalRow(changed,remote:tombstone,dirty:true,baseline:baseline)==nil)
        #expect(try RailwaySecondaryAdoption.conditionalRow(changed,remote:nil,dirty:true,baseline:nil)?.baseRevision=="0")
    }
    @Test func verifiedAttachmentReplacementPreservesBothByteVersions() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let stage=directory.appendingPathComponent("stage"),destination=directory.appendingPathComponent("fixture.txt"),recovery=directory.appendingPathComponent("recovery")
        let original=Data("offline original".utf8),canonical=Data("verified cloud file".utf8)
        try original.write(to:destination);try canonical.write(to:stage)
        let digest=try RailwayFileIntegrity.digest(stage)
        #expect(throws:RailwayError.corruptFile){try RailwayAttachmentCache.installVerified(stage:stage,destination:destination,sha256:String(repeating:"0",count:64),bytes:digest.bytes,recovery:recovery)}
        #expect(try Data(contentsOf:destination)==original)
        try RailwayAttachmentCache.installVerified(stage:stage,destination:destination,sha256:digest.sha256,bytes:digest.bytes,recovery:recovery)
        #expect(try Data(contentsOf:destination)==canonical)
        let files=try FileManager.default.contentsOfDirectory(at:recovery,includingPropertiesForKeys:nil)
        #expect(files.count==1)
        #expect(try Data(contentsOf:files[0])==original)
    }
    @Test func definitiveAdoptionConflictDoesNotBlockSubsequentSync() throws {
        let root=try AppDatabase.makeInMemory(),owner="apple:adoption-conflict-fixture"
        let library=try LibraryRepository(database:root).accountLibrary(ownerKey:owner),db=root.scoped(to:library.id),device="fixture"
        let journal=try RailwayJournal(database:db,libraryID:library.id,deviceID:device,applier:RailwayFixtureApplier())
        let row=RailwayMigrationRow(resource:"spaces",key:["id":"fixture"],changedAt:RailwayJSON.timestamp(),deleted:false,payload:.object([:]),baseRevision:"0")
        let batch=RailwayNativePendingBatch(id:"fixture",package:.init(rows:[row],assets:[]))
        try db.writeMetadata{try $0.execute(sql:"INSERT INTO railwayNativeRowOutbox VALUES(?,?,?,?,?)",arguments:[library.id,device,batch.id,try RailwayJSON.encoder.encode(batch),Date().timeIntervalSince1970])}
        try journal.retainRejectedAdoption(batch)
        #expect(try journal.localDiagnostics().pendingMutations==0)
        #expect(try journal.localDiagnostics().recoveryRecords==1)
        #expect(try db.read{try Data.fetchOne($0,sql:"SELECT payload FROM railwayRecovery WHERE libraryID=? AND deviceID=?",arguments:[library.id,device])}==RailwayJSON.encoder.encode(batch))
    }
}
