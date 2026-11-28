import AppKit
import Combine
import SwiftUI

struct MacDocumentBrowser: View {
    @ObservedObject var workspace: MacWorkspaceModel
    @ObservedObject var tab: MacWorkspaceTab
    @ObservedObject var environment: AppEnvironment
    @ObservedObject private var browser: MacBrowserState
    @ObservedObject private var store: LibraryBrowseStore
    @FocusState private var searchFocused: Bool
    @State private var width: CGFloat = 800
    @State private var boundedMatches: Set<String>?
    private let previewHeightFraction: CGFloat = 0.65
    init(workspace: MacWorkspaceModel, tab: MacWorkspaceTab) {
        self.workspace = workspace; self.tab = tab; environment = workspace.environment; browser = tab.browser; store = tab.browser.library
    }
    private var paginatedScope: LibraryBrowseStore.Scope? {
        if !tab.location.tagIDs.isEmpty { return nil }
        if let folder = tab.location.folderID { return .folder(folder == "__unsorted" ? nil : folder) }
        switch tab.location.destination {
        case .trash, .starred, .recents, .home, .templates: return nil
        case .collections: return .collections
        default: return .all
        }
    }
    private var boundedSummaries: [DocumentSummary] {
        let overview = environment.overview
        if !tab.location.tagIDs.isEmpty { return (try? environment.tags.snapshot(selected: tab.location.tagIDs).documents.map { DocumentSummary($0.document) }) ?? [] }
        switch tab.location.destination {
        case .trash: return overview.trashed
        case .starred: return overview.favorites
        case .recents, .home: return overview.recent
        case .templates: return overview.templates.compactMap { overview.templateDocuments[$0.id].map(DocumentSummary.init) }
        default: return []
        }
    }
    private var records: [DocumentSummary] {
        if paginatedScope != nil { return store.items }
        let query = browser.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return browser.sort.sorted(boundedSummaries.filter {
            query.isEmpty || (boundedMatches?.contains($0.id) ?? $0.title.localizedCaseInsensitiveContains(query))
        })
    }
    private var configurationKey: String {
        [tab.location.destination.rawValue, tab.location.folderID ?? "-", tab.location.tagIDs.sorted().joined(separator: ","),
         browser.sort.rawValue, browser.query, environment.activeSpace?.id ?? "-", String(environment.libraryGeneration),
         String(describing: ObjectIdentifier(environment.documents))].joined(separator: "|")
    }
    private func refreshDocuments() {
        if let scope = paginatedScope {
            store.attach(environment.documents)
            if !store.configure(scope: scope, sort: browser.sort.summarySort, query: browser.query, searchesBody: true) { store.refresh() }
        } else if tab.location.destination == .templates && tab.location.tagIDs.isEmpty {
            let query = browser.query.trimmingCharacters(in: .whitespacesAndNewlines)
            boundedMatches = Set(environment.overview.templateDocuments.values.filter {
                query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.plainText.localizedCaseInsensitiveContains(query)
            }.map(\.id))
        } else {
            boundedMatches = try? environment.documents.fullTextMatches(amongst: boundedSummaries.map(\.id), query: browser.query, searchesBody: true)
        }
    }
    private func loadMoreIfNeeded(_ document: DocumentSummary) {
        if paginatedScope != nil { store.loadMoreIfNeeded(current: document) }
    }
    private var folders: [FolderRecord] {
        guard [.allDocuments, .folders].contains(tab.location.destination) else { return [] }
        return FolderHierarchy(folders: environment.overview.folders).children(of: tab.location.folderID == "__unsorted" ? nil : tab.location.folderID)
            .filter { browser.query.isEmpty || $0.title.localizedCaseInsensitiveContains(browser.query) }
    }
    private var columns: Int { max(1, Int((width - 36 + 14) / 224)) }
    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if tab.location.destination == .tags && tab.location.tagIDs.isEmpty { tags }
            else if browser.showsList { list }
            else { gallery }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: configurationKey) { refreshDocuments() }
        .onReceive(NotificationCenter.default.publisher(for: .pennedCollectionsChanged, object: environment.database)) { _ in
            if tab.location.destination == .collections { refreshDocuments() }
        }
        .onChange(of: environment.isLibrarySearchRequested) { _, requested in if requested && tab.id == workspace.activeID { searchFocused = true; environment.isLibrarySearchRequested = false } }
        .onChange(of: records.map(\.id)) { _, ids in browser.selectedIDs.formIntersection(Set(ids)) }
    }
    private var toolbar: some View {
        HStack(spacing: 12) {
            Text(workspace.title(tab)).font(.system(size: 16, weight: .heavy, design: .rounded)).lineLimit(1)
            Spacer(minLength: 8)
            MacOptionPicker("Sort", selection: $browser.sort, options: MacDocumentSort.allCases, label: { $0.rawValue }).frame(width: 130)
            MacSegmentedControl("Presentation", selection: $browser.showsList, options: [false, true], label: { $0 ? "List" : "Gallery" }, icon: { $0 ? "listcircle" : "layoutgal" }).frame(width: 76)
            TextField("Search", text: $browser.query).textFieldStyle(MacInputStyle()).frame(minWidth: 100, idealWidth: 170, maxWidth: 230).focused($searchFocused)
            MacPopoverMenu {
                Button("New Document") { workspace.createDocument() }
                Button("New Folder") { environment.requestFolderCreation(parentFolderID: tab.location.folderID) }
                Button("New Template") { environment.createTemplate() }
                if !browser.selectedIDs.isEmpty {
                    Divider()
                    Button("Star Selected") { environment.starDocuments(browser.selectedIDs) }
                    Button("Move Selected") { environment.requestMove(documentIDs: browser.selectedIDs) }
                    Button("Move Selected to Trash", role: .destructive) { workspace.requestTrash(browser.selectedIDs) }
                }
            } label: { LibraryIcon(name: "addwavy", size: 20).frame(width: 28, height: 32) }.help("Create or Manage Documents")
        }.controlSize(.small).padding(.horizontal, 18).frame(height: 52)
    }
    private var gallery: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !folders.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160))], spacing: 10) {
                        ForEach(folders) { folder in
                            Button { workspace.perform { try await workspace.navigate(.allDocuments, folderID: folder.id) } } label: {
                                HStack(spacing: 10) {
                                    LibraryFolderIcon(folder: folder, size: 22)
                                    Text(folder.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                    Text(String(FolderHierarchy(folders: environment.overview.folders).itemCount(in: folder.id, documentCountsByFolder: environment.overview.documentCountsByFolder))).foregroundStyle(.secondary)
                                }.padding(12).background(VellixSurface.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain).contextMenu { FolderContextMenu(folder: folder) }
                        }
                    }
                }
                if records.isEmpty && folders.isEmpty {
                    ContentUnavailableView {
                        Label { Text(browser.query.isEmpty ? "No Documents" : "No Results") } icon: { LibraryIcon(name: "linedpages", size: 30) }
                    } actions: {
                        if browser.query.isEmpty && tab.location.destination != .trash { Button("New Document") { workspace.createDocument() } }
                    }.frame(maxWidth: .infinity, minHeight: 350)
                } else {
                    let grouped = documentColumns
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(grouped.indices, id: \.self) { column in
                            LazyVStack(spacing: 14) {
                                ForEach(grouped[column]) { document in card(document) }
                            }.frame(maxWidth: .infinity, alignment: .top)
                        }
                    }
                }
            }.padding(18)
        }
        .scrollPosition($browser.scroll).focusable()
        .focusEffectDisabled()
        .onKeyPress(.return) { openSelection(); return .handled }
        .onKeyPress(.rightArrow) { moveSelection(1); return .handled }
        .onKeyPress(.leftArrow) { moveSelection(-1); return .handled }
        .onKeyPress(.downArrow) { moveSelection(columns); return .handled }
        .onKeyPress(.upArrow) { moveSelection(-columns); return .handled }
        .onDeleteCommand { workspace.requestTrash(browser.selectedIDs) }
    }
    private var documentColumns: [[DocumentSummary]] {
        let count = columns
        var result = Array(repeating: [DocumentSummary](), count: count)
        // Preview arrival must not move a document to a different column mid-click.
        for (index, document) in records.enumerated() {
            result[index % count].append(document)
        }
        return result
    }
    private func card(_ document: DocumentSummary) -> some View {
        LibraryDocumentCell(summary: document, visibleHeightFraction: previewHeightFraction)
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(browser.selectedIDs.contains(document.id) ? VellixSurface.violet : .clear, lineWidth: 2) }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { open(document) }
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.command) {
                    if !browser.selectedIDs.insert(document.id).inserted { browser.selectedIDs.remove(document.id) }
                } else { browser.selectedIDs = [document.id] }
            }
            .draggable("penned-document:" + document.id)
            .contextMenu { MacDocumentMenu(document: document, workspace: workspace) }
            .accessibilityAction(named: "Open") { open(document) }
            .onAppear { loadMoreIfNeeded(document) }
    }
    private var list: some View {
        List(selection: $browser.selectedIDs) {
            ForEach(records) { document in
                HStack(spacing: 12) {
                    LibraryDocumentCell(summary: document, fixedAspectRatio: 0.72, showsStar: false, cornerRadius: 3).frame(width: 30, height: 42)
                    Text(document.title).fontWeight(.bold).frame(maxWidth: .infinity, alignment: .leading)
                    if document.isFavorite { LibraryIcon(name: "starfill", size: 13).foregroundStyle(VellixSurface.gold) }
                    Text(document.updatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                }.tag(document.id).padding(.vertical, 3).contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(document) }
                    .contextMenu { MacDocumentMenu(document: document, workspace: workspace) }
                    .onAppear { loadMoreIfNeeded(document) }
            }
        }.scrollContentBackground(.hidden)
            .onKeyPress(.return) { openSelection(); return .handled }.onDeleteCommand { workspace.requestTrash(browser.selectedIDs) }
    }
    private var tags: some View {
        List((try? environment.tags.catalogue()) ?? []) { tag in
            Button { workspace.perform { try await workspace.navigate(.tags, tags: [tag.id]) } } label: {
                Label { Text(tag.name) } icon: { LibraryIcon(name: "hashtagwavy", size: 16) }
            }.buttonStyle(.plain)
        }.scrollContentBackground(.hidden)
    }
    private func open(_ document: DocumentSummary) {
        if document.isTrashed { return }
        if tab.location.destination == .templates, let template = environment.overview.templates.first(where: { environment.overview.templateDocuments[$0.id]?.id == document.id }) {
            if template.isBuiltIn {
                if let created = environment.createDocument(title: template.title, from: template) { workspace.perform { try await workspace.open(created, newTab: true) } }
            } else {
                workspace.perform {
                    let editable = try environment.documentForTemplateEditing(template)
                    try await workspace.open(editable, newTab: NSEvent.modifierFlags.contains(.command))
                }
            }
        } else { workspace.perform { try await workspace.open(document, newTab: NSEvent.modifierFlags.contains(.command)) } }
    }
    private func openSelection() { if let document = records.first(where: { browser.selectedIDs.contains($0.id) }) { open(document) } }
    private func moveSelection(_ offset: Int) {
        guard !records.isEmpty else { return }
        if let current = records.first(where: { browser.selectedIDs.contains($0.id) }) { loadMoreIfNeeded(current) }
        let index = records.firstIndex(where: { browser.selectedIDs.contains($0.id) }) ?? (offset > 0 ? -1 : records.count)
        browser.selectedIDs = [records[min(max(index + offset, 0), records.count - 1)].id]
    }
}

struct MacDocumentMenu: View {
    let document: DocumentSummary
    @ObservedObject var workspace: MacWorkspaceModel
    init(document: DocumentSummary, workspace: MacWorkspaceModel) {
        self.document = document; self.workspace = workspace
    }
    init(document: DocumentRecord, workspace: MacWorkspaceModel) {
        self.init(document: DocumentSummary(document), workspace: workspace)
    }
    var body: some View {
        if document.isTrashed {
            Button("Restore") { workspace.perform { workspace.environment.restore(try resolvedDocument()) } }
            Button("Delete Permanently", role: .destructive) { workspace.perform { workspace.environment.documentPendingDeletion = try resolvedDocument() } }
        } else {
            Button("Open") { open(newTab: false) }
            Button("Open in New Tab") { open(newTab: true) }
            Button(document.isFavorite ? "Remove Star" : "Star") { workspace.environment.starDocuments([document.id], isFavorite: !document.isFavorite) }
            Button("Move to Folder") { workspace.environment.requestMove(documentIDs: [document.id]) }.disabled(document.parentDocumentID != nil)
            SpaceTransferActions(item: .document(document.id))
            Button("Duplicate") {
                workspace.perform {
                    try await workspace.flush()
                    let copy = try workspace.environment.documents.duplicate(id: document.id, attachmentStore: workspace.environment.attachmentStore)
                    workspace.environment.refresh(); try await workspace.open(copy, newTab: true)
                }
            }
            Button("Move to Trash", role: .destructive) { workspace.requestTrash([document.id]) }
        }
    }

    private func resolvedDocument() throws -> DocumentRecord {
        guard workspace.isAuthorized else { throw LibraryError.wrongOwner }
        if let templateDocument = workspace.environment.overview.templateDocuments.values.first(where: { $0.id == document.id }) { return templateDocument }
        return try workspace.environment.documents.requireDocument(id: document.id)
    }

    private func open(newTab: Bool) {
        workspace.perform {
            let environment = workspace.environment
            let target: DocumentRecord
            if workspace.activeTab.location.destination == .templates,
               let template = environment.overview.templates.first(where: { environment.overview.templateDocuments[$0.id]?.id == document.id }),
               !template.isBuiltIn {
                target = try environment.documentForTemplateEditing(template)
            } else { target = try resolvedDocument() }
            try await workspace.open(target, newTab: newTab)
        }
    }
}
