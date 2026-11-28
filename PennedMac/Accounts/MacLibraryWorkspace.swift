// Mac-target platform adapter. Based on Vellix/Accounts/LibraryWorkspace.swift.
// iPhone/iPad implementations remain in their original target.
import Combine
import Foundation
import CloudKit
import GRDB

@MainActor
final class LibraryWorkspace: ObservableObject {
    @Published private(set) var environment: AppEnvironment?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isSwitching = false
    @Published private(set) var syncMessage = ""
    @Published private(set) var syncEnabled = false
    @Published private(set) var pendingChanges = 0
    @Published private(set) var pendingDownloads = 0
    @Published private(set) var recoveryCount = 0
    @Published private(set) var syncNeedsRetry = false
    @Published private(set) var cloudZoneRemoved = false
    private var root: AppDatabase?
    private var store: AttachmentStore?
    private var request = UUID()
    private var transition: Task<Void, Never>?
    private var automaticUpgradeMonitor:Task<Void,Never>?
    private var synchronizer: LibrarySyncEngine?
    private let railwayRuntime = RailwayWorkspaceRuntime()
    @Published private(set) var migrationInProgress=false
    var canPrepareRailwayMigration:Bool {
        guard !usesLocalLibrary,let environment,environment.database.isAccessible,
              !environment.database.isInMemory,identity?.libraryOwnerKey==currentOwner(),
              currentOwner() != nil,!migrationInProgress else{return false}
        guard syncRoute != .railway else{return false}
        return syncRoute == .legacy || ((try? RailwayMigrationFence.held(database:environment.database)) == true) ||
            ((try? PennedCloudRollout.isRetired(database:environment.database,libraryID:environment.database.libraryID)) == true)
    }
    var prepareMigrationWindows: (() async throws -> Void)?

    weak var railwayAccount: RailwayNativeAccountBinding?
    var syncRoute: RailwayWorkspaceRoute {
        RailwayWorkspaceRoute.read(environment?.database,ownerKey:currentOwner())
    }
    var syncProviderTitle: String {
        switch syncRoute {
        case .railway: "Penned Cloud Sync"
        case .blocked: "Sync Unavailable"
        default: "iCloud Sync"
        }
    }
    private func reportRailway(_ status:RailwayWorkspaceStatus) {
        if syncEnabled != status.enabled {syncEnabled=status.enabled}
        if pendingChanges != status.pending {pendingChanges=status.pending}
        if pendingDownloads != status.downloads {pendingDownloads=status.downloads}
        if recoveryCount != status.recovery {recoveryCount=status.recovery}
        if syncNeedsRetry != status.needsRetry {syncNeedsRetry=status.needsRetry}
        if cloudZoneRemoved {cloudZoneRemoved=false}
        if syncMessage != status.message {syncMessage=status.message}
    }

    private var syncControl: UUID?
    private let preferences: UserDefaults
    var currentOwner: () -> String? = { nil }
    var beforeLibraryChange: (() async throws -> Void)?
    var importIntoWindows: ((@escaping LibrarySyncEngine.ApplyIncoming, AppEnvironment) async throws -> Bool)?
    var resumeImportsOn: AnyPublisher<Void, Never>?
    private(set) var identity: AccountIdentity?

    init(database: AppDatabase? = nil, attachmentStore: AttachmentStore? = nil, preferences: UserDefaults = .standard) {
        root = database; store = attachmentStore; self.preferences = preferences
    }

    var usesLocalLibrary: Bool { environment?.database.libraryID == LibraryRecord.localID }
    var libraries: LibraryRepository? { root.map(LibraryRepository.init(database:)) }
    var localSpaces: [SpaceRecord] {
        guard let root else { return [] }
        return (try? SpaceRepository(database: root.scoped(to: LibraryRecord.localID)).includingArchived()) ?? []
    }

    func matches(_ identity: AccountIdentity?) -> Bool {
        self.identity == identity && environment != nil && errorMessage == nil && !isSwitching
    }

    func activate(_ identity: AccountIdentity?, local: Bool? = nil, force: Bool = false, assigningLocalLibrary: Bool = true) async {
        automaticUpgradeMonitor?.cancel();automaticUpgradeMonitor=nil
        let token = UUID(); request = token
        isSwitching = true
        let previous = transition
        let work = Task { [weak self] in
            await previous?.value
            guard let self, self.request == token else { return }
            await self.open(identity, local: local, force: force, assigningLocalLibrary: assigningLocalLibrary, token: token)
        }
        transition = work
        await work.value
    }

    private func open(_ identity: AccountIdentity?, local: Bool?, force: Bool, assigningLocalLibrary: Bool, token: UUID) async {
        defer { if request == token { isSwitching = false } }
        do {
            await stopSync()
            if root == nil { root = try AppDatabase.makeShared() }
            if store == nil {
                store = root?.isInMemory == true
                    ? AttachmentStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
                    : try AttachmentStore.liveStore()
            }
            guard let root, let store else { throw LibraryError.unavailable }
            let key = "penned.localLibrary.\(identity.map { LibraryRecord.accountID(ownerKey: $0.libraryOwnerKey) } ?? "local")"
            let savedLocalChoice = preferences.object(forKey: key) as? Bool
            let useLocal = identity == nil || (local ?? savedLocalChoice ?? false)
            let libraries = LibraryRepository(database: root)
            let libraryID = useLocal ? LibraryRecord.localID : identity.map { LibraryRecord.accountID(ownerKey: $0.libraryOwnerKey) } ?? LibraryRecord.localID
            let targetRoute = RailwayWorkspaceRoute.read(root.scoped(to:libraryID),ownerKey:identity?.libraryOwnerKey)
            let claimLocalContent = try assigningLocalLibrary && !useLocal && targetRoute == .legacy && libraries.hasUnownedLocalContent()
            if force || self.identity != identity || environment?.database.libraryID != libraryID || claimLocalContent {
                let localSelection = environment?.database.libraryID == LibraryRecord.localID
                    ? environment?.selectedSpaceID : preferences.string(forKey: "penned.activeSpaceID")
                try await beforeLibraryChange?()
                if let environment, environment.database.isAccessible { try await environment.closeLibrary() }
                guard request == token else { return }
                if !useLocal, let identity {
                    guard currentOwner() == identity.libraryOwnerKey else { throw LibraryError.wrongOwner }
                    if claimLocalContent {
                        let claimed = try libraries.claimLocalLibrary(ownerKey: identity.libraryOwnerKey, preferredSpaceID: localSelection)
                        if let selected = claimed.selectedSpaceID {
                            preferences.set(selected, forKey: "penned.activeSpaceID.\(libraryID)")
                        }
                    } else { try libraries.accountLibrary(ownerKey: identity.libraryOwnerKey) }
                }
                let next = AppEnvironment(database: root.scoped(to: libraryID), attachmentStore: store, preferences: preferences, createsDefaultSpace: useLocal)
                try next.bootstrap()
                environment = next
                next.taskNotifications.refresh()
            }
            guard request == token else { return }
            self.identity = identity
            if local != nil { preferences.set(useLocal, forKey: key) }
            errorMessage = nil
            startAutomaticUpgradeMonitor(token:token)
            refreshSyncStatus()
            Task { [weak self] in
                guard let self, self.request == token else { return }
                await self.startSync()
                guard self.request==token,!self.isSwitching else{return}
                await self.prepareAutomaticCloudMigration()
            }
        } catch {
            if request == token { errorMessage = error.localizedDescription }
        }
    }

    func adopt(spaceIDs: Set<String>, includeSavedStyles: Bool, identity: AccountIdentity) async throws {
        guard !migrationInProgress else{throw RailwayError.staleCheckpoint}
        guard syncRoute == .legacy || syncRoute == .local else { throw RailwayError.releaseDisabled }
        guard self.identity == identity, currentOwner() == identity.libraryOwnerKey, !isSwitching, let root else { throw LibraryError.wrongOwner }
        guard RailwayWorkspaceRoute.read(root.scoped(to:LibraryRecord.accountID(ownerKey:identity.libraryOwnerKey)),ownerKey:identity.libraryOwnerKey) == .legacy else {throw RailwayError.releaseDisabled}
        let token = request
        isSwitching = true
        defer { if request == token { isSwitching = false } }
        await stopSync()
        guard request == token, currentOwner() == identity.libraryOwnerKey else { throw LibraryError.staleWorkspace }
        if let environment { try await environment.closeLibrary() }
        guard request == token, currentOwner() == identity.libraryOwnerKey else { throw LibraryError.staleWorkspace }
        do {
            let libraries = LibraryRepository(database: root)
            let target = try libraries.accountLibrary(ownerKey: identity.libraryOwnerKey)
            try libraries.adopt(spaceIDs: spaceIDs, into: target.id, ownerKey: identity.libraryOwnerKey,
                                includeSavedStyles: includeSavedStyles, confirmed: true)
        } catch {
            await activate(identity, force: true, assigningLocalLibrary: false)
            throw error
        }
        await activate(identity, local: false, force: true, assigningLocalLibrary: false)
    }

    private func syncStore() throws -> LibrarySyncStore {
        guard syncRoute == .legacy else { throw RailwayError.releaseDisabled }
        guard let root, let identity, currentOwner() == identity.libraryOwnerKey,
              let library = try libraries?.library(id: LibraryRecord.accountID(ownerKey: identity.libraryOwnerKey)),
              let cloud = library.cloudAccountID else { throw LibraryError.syncDisabled }
        return LibrarySyncStore(database: root, libraryID: library.id, ownerKey: identity.libraryOwnerKey, cloudAccountID: cloud)
    }

    func refreshSyncStatus() {
        if syncRoute == .railway || syncRoute == .blocked {
            let token=request
            if syncRoute == .blocked {reportRailway(.init(message:"Migration verification required. Neither cloud provider will start."));return}
            Task { [weak self] in
                guard let self else{return}
                let status=await self.railwayRuntime.status()
                guard self.request==token,self.syncRoute == .railway else{return}
                self.reportRailway(status)
            }
            return
        }
        guard let root, let identity else {
            syncEnabled = false; pendingChanges = 0; pendingDownloads = 0; recoveryCount = 0; syncMessage = ""; syncNeedsRetry = false; cloudZoneRemoved = false; return
        }
        let id = LibraryRecord.accountID(ownerKey: identity.libraryOwnerKey)
        do {
            syncEnabled = try libraries?.library(id: id)?.syncEnabled == true
            let counts = try root.read { db in
                try (Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySyncItems WHERE libraryID=? AND dirty=1", arguments: [id]) ?? 0,
                     Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySyncInbox WHERE libraryID=?", arguments: [id]) ?? 0,
                     Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySyncConflicts WHERE libraryID=?", arguments: [id]) ?? 0)
            }
            pendingChanges = counts.0; pendingDownloads = counts.1; recoveryCount = counts.2
            let paused = try root.read { try String.fetchOne($0, sql: "SELECT pausedReason FROM librarySyncState WHERE libraryID=?", arguments: [id]) }
            syncNeedsRetry = paused != nil
            cloudZoneRemoved = paused == LibrarySyncError.zoneRemoved.localizedDescription
        } catch { syncMessage = error.localizedDescription }
    }

    private func verifyLegacyProvider(_ storage:LibrarySyncStore)async throws {
        guard currentOwner()==storage.ownerKey,let environment,
              environment.database.libraryID==storage.libraryID else{throw LibraryError.wrongOwner}
        let token=request
        if try PennedCloudRollout.isRetired(database:environment.database,libraryID:storage.libraryID){throw LibrarySyncError.cloudRetired}
        guard let railwayAccount else{throw LibrarySyncError.cloudVerificationUnavailable}
        let status:RailwaySyncStatus
        do {
            let client=try railwayAccount.client()
            guard let session=try await railwayAccount.restore(),session.ownerKey==storage.ownerKey else{throw LibrarySyncError.cloudVerificationUnavailable}
            status=try await RailwaySyncAPI(account:client).status()
        }catch is CancellationError{throw CancellationError()}
        catch{throw LibrarySyncError.cloudVerificationUnavailable}
        guard request==token,self.environment === environment,currentOwner()==storage.ownerKey else{throw CancellationError()}
        guard let retired=status.legacyMigrationCommitted else{throw LibrarySyncError.cloudVerificationUnavailable}
        if retired{
            try PennedCloudRollout.recordRetirement(database:environment.database,ownerKey:storage.ownerKey)
            throw LibrarySyncError.cloudRetired
        }
    }

    private func startSync(migrationPreparation:Bool=false) async {
        guard !isSwitching,syncControl==nil,(!migrationInProgress || migrationPreparation) else{return}
        let route=syncRoute
        if route != .legacy {
            if let old=synchronizer{await old.stop();if synchronizer === old{synchronizer=nil}}
            guard route == .railway,let environment,let store,let owner=identity?.libraryOwnerKey,let railwayAccount,
                  root?.isInMemory == false else{
                if route == .blocked {reportRailway(.init(message:"Migration verification required. Neither cloud provider will start."))}
                else if route == .railway {reportRailway(.init())}
                return
            }
            let token=request
            do{
                let ready=environment.$isSwitchingSpace.removeDuplicates().dropFirst().filter{!$0}.map{_ in ()}.eraseToAnyPublisher()
                let editors=resumeImportsOn.map{Publishers.Merge($0,ready).eraseToAnyPublisher()} ?? ready
                try await railwayRuntime.start(database:environment.database,ownerKey:owner,attachments:store,binding:railwayAccount,
                    editorChanges:editors,isCurrent:{[weak self,weak environment] in
                        guard let self,let environment else{return false}
                        return self.request==token && self.environment === environment && environment.database.isAccessible && self.currentOwner()==owner && self.syncRoute == .railway
                    },importer:{[weak self,weak environment] apply in
                        guard let self,let environment,self.request==token,self.currentOwner()==owner else{throw LibraryError.staleWorkspace}
                        if let importIntoWindows=self.importIntoWindows{return try await importIntoWindows(apply,environment)}
                        return try await environment.importAutomaticLibraryChanges(apply)
                    },report:{[weak self] status in
                        guard let self,self.request==token,self.currentOwner()==owner else{return}
                        self.reportRailway(status)
                    })
            }catch is CancellationError{}catch{
                if request==token {reportRailway(.init(needsRetry:true,message:"Cloud sync is unavailable. Local edits remain saved."))}
            }
            return
        }
        await railwayRuntime.stop()
        guard syncRoute == .legacy else{return}
        guard !isSwitching, syncControl == nil, root?.isInMemory == false, synchronizer == nil,
              !usesLocalLibrary, syncEnabled, let environment, let store else { return }
        let owner = identity?.libraryOwnerKey
        do {
            let storage = try syncStore()
            let workspaceReady = environment.$isSwitchingSpace.removeDuplicates().dropFirst()
                .filter { !$0 }.map { _ in () }.eraseToAnyPublisher()
            let resume = resumeImportsOn.map { Publishers.Merge($0, workspaceReady).eraseToAnyPublisher() } ?? workspaceReady
            let sync = LibrarySyncEngine(store: storage, attachments: store,
                currentOwner: { [weak self] in
                    guard self?.environment?.database.libraryID == storage.libraryID else { return nil }
                    return self?.currentOwner()
                }, verifyLegacyProvider:{ [weak self] in
                    guard let self else{throw CancellationError()}
                    try await self.verifyLegacyProvider(storage)
                }, resumeImportsOn: resume, importChanges: { [weak self, weak environment] apply in
                    guard let environment else { throw LibraryError.staleWorkspace }
                    if let importIntoWindows = self?.importIntoWindows { return try await importIntoWindows(apply, environment) }
                    return try await environment.importAutomaticLibraryChanges(apply)
                }, report: { [weak self] message in
                    guard let self, self.currentOwner() == storage.ownerKey,
                          self.environment?.database.libraryID == storage.libraryID else { return }
                    self.syncMessage = message; self.refreshSyncStatus()
                })
            synchronizer = sync
            do {
                syncMessage = "Connecting to iCloud"
                try await sync.start()
            } catch {
                await sync.stop()
                if synchronizer === sync { synchronizer = nil; throw error }
            }
        } catch {
            if self.environment === environment, currentOwner() == owner { syncMessage = error.localizedDescription }
        }
    }

    func enableSync(identity: AccountIdentity) async throws {
        guard !migrationInProgress else{throw RailwayError.staleCheckpoint}
        if syncRoute == .railway {
            guard self.identity==identity,currentOwner()==identity.libraryOwnerKey else{throw LibraryError.wrongOwner}
            await startSync()
            try await railwayRuntime.resume()
            refreshSyncStatus()
            return
        }
        guard syncRoute == .legacy else{throw RailwayError.releaseDisabled}
        guard !isSwitching, syncControl == nil, self.identity == identity,
              currentOwner() == identity.libraryOwnerKey, !usesLocalLibrary,
              let root else { throw LibraryError.wrongOwner }
        let token = request
        let cloud = try await AccountCloudStore().accountID()
        guard request == token, !isSwitching, syncControl == nil,
              self.identity == identity, currentOwner() == identity.libraryOwnerKey else { throw LibraryError.wrongOwner }
        let library = try LibraryRepository(database: root).accountLibrary(ownerKey: identity.libraryOwnerKey)
        try LibrarySyncStore(database: root, libraryID: library.id, ownerKey: identity.libraryOwnerKey, cloudAccountID: cloud).enable(confirmed: true)
        refreshSyncStatus()
        await startSync()
    }

    func pauseSync() async throws {
        guard !migrationInProgress else{throw RailwayError.staleCheckpoint}
        if syncRoute == .railway {
            try await railwayRuntime.pause()
            refreshSyncStatus()
            return
        }
        guard syncRoute == .legacy else{throw RailwayError.releaseDisabled}
        try await withStoppedSync { try syncStore().disable() }
        refreshSyncStatus()
        syncMessage = "Sync paused. Your library and queued edits remain on this device."
    }

    func cloudSessionChanged(_ libraryID:String?) async {
        PennedMigrationDiagnostics.shared.record("cloud_session_gate",fields:["workspaceReady":environment != nil,"switching":isSwitching,"authenticated":libraryID != nil,"ownerPresent":currentOwner() != nil,"matchesWorkspace":libraryID != nil && libraryID==environment?.database.libraryID,"route":String(describing:syncRoute)])
        guard let environment,!isSwitching,environment.database.isAccessible,
              let owner=currentOwner(),environment.database.libraryID==RailwayAccountSession.libraryID(ownerKey:owner) else{return}
        if syncRoute == .railway {
            await railwayRuntime.stop()
            if libraryID==environment.database.libraryID{await startSync()}
        }else if libraryID==environment.database.libraryID{
            if let storage=try? syncStore(){
                do{try await verifyLegacyProvider(storage)}
                catch LibrarySyncError.cloudRetired{
                    await stopSync()
                    reportRailway(.init(message:"Adopting your existing Penned Cloud library…"))
                }catch{}
            }
            await prepareAutomaticCloudMigration()
        }
    }

    // The authentication publisher is not a retry mechanism. Reevaluate on
    // editor close, network recovery, and after interrupted verification even
    // if the application remains in the same workspace.
    private func startAutomaticUpgradeMonitor(token:UUID){
        automaticUpgradeMonitor?.cancel()
        automaticUpgradeMonitor=Task{[weak self] in
            while !Task.isCancelled{
                guard let self,self.request==token else{return}
                if !self.isSwitching,(self.syncRoute == .railway || self.syncRoute == .local){return}
                if !self.isSwitching{await self.prepareAutomaticCloudMigration()}
                do{try await Task.sleep(for:.seconds(20))}catch{return}
            }
        }
    }

    private func prepareAutomaticCloudMigration()async{
        let route=syncRoute
        let ready=environment.map{railwayAccount?.connectedLibraryID==$0.database.libraryID} ?? false
        let editor=environment.map{!$0.librarySyncProtection().isEmpty} ?? false
        let fenced=environment.map{(try? RailwayMigrationFence.held(database:$0.database)) == true} ?? false
        PennedMigrationDiagnostics.shared.record("migration_gate",fields:["enabled":PennedCloudRollout.automaticMigrationEnabled,"route":String(describing:route),"authenticated":ready,"editorOpen":editor,"eligible":canPrepareRailwayMigration,"inProgress":migrationInProgress,"fenced":fenced,"switching":isSwitching,"workspaceReady":environment != nil,"localLibrary":usesLocalLibrary,"syncControlActive":syncControl != nil,"ownerMatches":identity?.libraryOwnerKey != nil && identity?.libraryOwnerKey==currentOwner()])
        print("[Penned Cloud Migration] gate enabled=\(PennedCloudRollout.automaticMigrationEnabled) route=\(route) authenticated=\(ready) editorOpen=\(editor) eligible=\(canPrepareRailwayMigration) inProgress=\(migrationInProgress)")
        guard let environment,let owner=currentOwner(),canPrepareRailwayMigration,
              PennedCloudRollout.shouldMigrate(enabled:PennedCloudRollout.automaticMigrationEnabled,
                accountReady:railwayAccount?.connectedLibraryID==environment.database.libraryID,
                legacy:syncRoute == .legacy || ((try? PennedCloudRollout.isRetired(database:environment.database,libraryID:environment.database.libraryID)) == true),
                fenced:(try? RailwayMigrationFence.held(database:environment.database)) == true,
                hasEditor:!environment.librarySyncProtection().isEmpty),
              owner==identity?.libraryOwnerKey else{return}
        print("[Penned Cloud Migration] automatic migration starting")
        do{try await migrateToRailway(confirmed:true)}catch{PennedCloudRollout.traceFailure(error)}
    }

    func synchronize(retry: Bool = false, restoreCloud: Bool = false) async {
        guard !migrationInProgress else{return}
        await prepareAutomaticCloudMigration()
        if syncRoute == .railway {
            guard !isSwitching,syncControl==nil,!restoreCloud else{return}
            let token=request
            await startSync()
            guard request==token,syncRoute == .railway else{return}
            do{try await railwayRuntime.synchronize(retry:retry)}catch{syncNeedsRetry=true}
            refreshSyncStatus()
            return
        }
        guard syncRoute == .legacy else{return}
        guard !isSwitching, retry || syncControl == nil else { return }
        let token = request
        do {
            if retry {
                try await withStoppedSync { try syncStore().prepareRetry(restoringRemovedZone: restoreCloud) }
            }
            if synchronizer == nil { await startSync() }
            guard request == token, syncControl == nil else { return }
            try await synchronizer?.synchronize()
            if request == token { refreshSyncStatus() }
        } catch is CancellationError {
            return
        } catch {
            if request == token { syncMessage = error.localizedDescription }
        }
    }

    func cloudIdentityChanged() async {
        guard !migrationInProgress else{return}
        guard syncRoute == .legacy else{return}
        do { try await withStoppedSync {} } catch { return }
        await startSync()
    }

    // Automatic cutover entrypoint; all ownership and verification gates apply.
    private func migrateToRailway(confirmed:Bool) async throws {
        guard PennedCloudRollout.automaticMigrationEnabled,confirmed,canPrepareRailwayMigration,!isSwitching,syncControl==nil,
              let environment,let store,let owner=identity?.libraryOwnerKey,
              let railwayAccount else{throw RailwayError.migrationConfirmationRequired}
        let database=environment.database,token=request
        migrationInProgress=true
        let current: @MainActor ()throws->Void = { [weak self,weak environment] in
            guard let self,let environment,self.request==token,self.environment === environment,
                  database.isAccessible,self.currentOwner()==owner else{throw LibraryError.staleWorkspace}
        }
        do {
            let account=try railwayAccount.client()
            guard let session=try await railwayAccount.restore(),session.ownerKey==owner else{throw RailwayError.signedOut}
            _ = try await railwayAccount.verify(account,ownerKey:owner)
            try current()
            _ = try await railwayAccount.bind(to:database)
            try current()
            let log=try RailwayMigrationLogStore(database:database,libraryID:database.libraryID)
            let status=try await RailwayMigrationCommitPolicy.retryStage{try await RailwaySyncAPI(account:account).status()}
            try current()
            guard let retired=status.legacyMigrationCommitted else{throw RailwayError.migrationNotVerified}
            if retired {
                guard let receipt=status.legacyMigrationReceipt,receipt.libraryID==database.libraryID,receipt.verified,receipt.status=="applied" else{throw RailwayError.migrationNotVerified}
                try PennedCloudRollout.recordRetirement(database:database,ownerKey:owner)
                // Recover this device's own lost commit normally; all other
                // devices adopt the server's committed library.
                if try log.state()?.migrationID != receipt.migrationID {
                    await stopSync()
                    try current()
                    let binding=try await account.binding()
                    let journal=try RailwayJournal(database:database,libraryID:database.libraryID,deviceID:binding.deviceID,applier:RailwayGRDBRows(deviceID:binding.deviceID,editorProtected:{_,_ in false}))
                    let snapshot=try await RailwaySecondaryAdoption.fetchSnapshot(account:account,journal:journal,receipt:receipt)
                    let assets=try await RailwaySecondaryAdoption.fetchAssets(account:account,libraryID:database.libraryID,deviceID:binding.deviceID)
                    try current()
            try await prepareMigrationWindows?()
                    try await environment.prepareForWorkspaceNavigation()
                    try current()
                    guard environment.librarySyncProtection().isEmpty else{throw RailwayError.staleCheckpoint}
                    let storage=try database.railwayCaptureStorage()
                    let recovery=storage.staging.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Recovery",isDirectory:true).appendingPathComponent(database.libraryID,isDirectory:true)
                    try RailwaySecondaryAdoption.complete(database:database,ownerKey:owner,deviceID:binding.deviceID,receipt:receipt,snapshot:snapshot,remoteAssets:assets,attachments:store,staging:storage.staging,recovery:recovery)
                    migrationInProgress=false
                    syncMessage="Existing Penned Cloud library adopted. Synchronizing this device…"
                    refreshSyncStatus()
                    await startSync()
                    return
                }
            }else if try PennedCloudRollout.isRetired(database:database,libraryID:database.libraryID){throw RailwayError.migrationNotVerified}
            let transport=try RailwayTransport(baseURL:URL(string:"https://api.penned.im")!)
            let storage=try database.railwayCaptureStorage()
            let stage=storage.staging.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Migration",isDirectory:true).appendingPathComponent(database.libraryID,isDirectory:true)
            let source=RailwayLegacyMigrationAdapter(reader:RailwayLegacyCapture(database:database,attachments:store),attachments:store,staging:stage,
                freeze:{ [weak self,weak environment] id in
                    guard let self,let environment else{throw LibraryError.staleWorkspace}
                    try await self.prepareRailwayFence(database:database,environment:environment,owner:owner,id:id,current:current)
                },activate:{receipt in
                    try await current()
                    guard receipt.libraryID==database.libraryID else{throw RailwayError.accountMismatch}
                },unfreeze:{})
            let destination=RailwayMigrationHTTPDestination(account:account,transport:transport,stagingDirectory:stage.appendingPathComponent("multipart",isDirectory:true))
            let coordinator=RailwayMigrationCoordinator(log:log,source:source,destination:destination)
            try await coordinator.confirm(ownerKey:owner,confirmed:true)
            syncMessage="Preparing your cloud library upgrade…"
            _ = try await coordinator.migrate()
            try current()
            try? FileManager.default.removeItem(at:stage)
            syncMessage="Library upgrade verified. Starting Penned Cloud Sync."
            migrationInProgress=false
            refreshSyncStatus()
            await startSync()
        }catch{
            migrationInProgress=false
            if request==token,currentOwner()==owner{
                if (try? RailwayMigrationFence.held(database:database)) == true{
                    syncMessage="Your library upgrade is protected. Verification will resume automatically."
                }else{
                    refreshSyncStatus()
                    syncMessage="Migration did not complete. Your library is retained."
                    await startSync()
                }
            }
            throw error
        }
    }

    private func prepareRailwayFence(database:AppDatabase,environment:AppEnvironment,owner:String,id:String,
                                     current: @MainActor ()throws->Void) async throws {
        try current()
        guard id==database.libraryID else{throw RailwayError.accountMismatch}
        if try RailwayMigrationFence.held(database:database){
            guard environment.librarySyncProtection().isEmpty else{throw RailwayError.staleCheckpoint}
            try await prepareMigrationWindows?()
            await stopSync()
            try current()
            try RailwayMigrationFence.acquire(database:database,ownerKey:owner)
            return
        }
        try await prepareMigrationWindows?()
        try await environment.prepareForWorkspaceNavigation()
        try current()
        guard environment.librarySyncProtection().isEmpty else{throw RailwayError.staleCheckpoint}
        // If the library ever had a CloudKit binding, its final pass must be
        // successful; a paused/offline or unflushed library cannot be migrated.
        let library=try database.read {try LibraryRecord.fetchOne($0,key:id)}
        if library?.cloudAccountID != nil{
            guard library?.syncEnabled==true else{throw RailwayError.staleCheckpoint}
            refreshSyncStatus()
            await startSync(migrationPreparation:true)
            guard let synchronizer else{throw RailwayError.staleCheckpoint}
            try await synchronizer.flushForRailwayMigration()
        }
        try current()
        try await prepareMigrationWindows?()
        guard environment.librarySyncProtection().isEmpty else{throw RailwayError.staleCheckpoint}
        await stopSync()
        try current()
        // Serialized with every SQLite writer. Dirty rows/inbox are rechecked
        // here to catch edits or imports since the CloudKit pass.
        try RailwayMigrationFence.acquire(database:database,ownerKey:owner)
        syncMessage="Uploading your protected library to Penned Cloud…"
    }

    private func stopSync() async {
        await railwayRuntime.stop()
        guard let previous = synchronizer else { return }
        await previous.stop()
        if synchronizer === previous { synchronizer = nil }
    }

    private func withStoppedSync(_ update: () throws -> Void) async throws {
        guard !isSwitching else { throw CancellationError() }
        let control = UUID(), workspace = request
        syncControl = control
        defer { if syncControl == control { syncControl = nil } }
        await stopSync()
        guard syncControl == control, request == workspace, !isSwitching else { throw CancellationError() }
        try update()
    }

    private func recoveryStore()throws->LibrarySyncStore{
        if syncRoute == .legacy{return try syncStore()}
        guard syncRoute == .railway,let root,let owner=identity?.libraryOwnerKey,currentOwner()==owner,
              let environment,environment.database.isAccessible,environment.database.libraryID==LibraryRecord.accountID(ownerKey:owner) else{throw LibraryError.wrongOwner}
        // These methods access only the local archive; never start CloudKit.
        return LibrarySyncStore(database:root,libraryID:environment.database.libraryID,ownerKey:owner,cloudAccountID:"local-recovery")
    }
    func recoveryRevisions() throws -> [LibrarySyncConflict] { try recoveryStore().conflicts() }
    func recover(_ revision: LibrarySyncConflict) async throws {
        let storage = try recoveryStore()
        guard let environment, environment.database.libraryID == storage.libraryID else { throw LibraryError.wrongOwner }
        try await environment.importLibraryChanges { try storage.recover(conflictID: revision.id); return [] }
        refreshSyncStatus()
    }
}
