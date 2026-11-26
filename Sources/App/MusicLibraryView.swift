import SwiftUI
import Observation
import UniformTypeIdentifiers
import AirmaiDXRuntimeCore

private struct MusicFilter: Hashable {
    var query = ""
    var source = ""
    var genre = ""
    var kind = ""
    var problemsOnly = false
    var byTitle = false
}
private struct MusicCatalogSource: Hashable { let id: UUID?; let segatools: String }

@MainActor @Observable
private final class MobileMusicCatalog {
    var catalog = MusicCatalog()
    var visible: [MusicItem] = []
    var loading = false
    var failure: String?
    var sources: [String] = []
    var genres: [String] = []
    var revision = 0
    private var gameID: UUID?
    private var segatools = ""
    @ObservationIgnored private var filterGeneration = 0
    @ObservationIgnored private var scanToken = UUID()

    func scan(game: ImportedHDD?, overrides: [String: String] = [:], force: Bool = false) async {
        guard let game else { catalog = MusicCatalog(); visible = []; gameID = nil; return }
        guard force || gameID != game.id || segatools != overrides["segatools.ini", default: ""] else { return }
        loading = true; failure = nil
        let token = UUID(); scanToken = token
        if gameID != game.id { catalog = MusicCatalog(); visible = []; sources = []; genres = [] }
        let worker = Task.detached(priority: .utility) { try musicLocation(game, overrides: overrides).catalog() }
        defer { if token == scanToken { loading = false } }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard token == scanToken else { return }
            catalog = result; gameID = game.id
            segatools = overrides["segatools.ini", default: ""]
            sources = Set(result.items.map(\.source)).sorted()
            genres = Set(result.items.map(\.genre)).filter { !$0.isEmpty }.sorted()
            revision += 1
        } catch is CancellationError {} catch { failure = error.localizedDescription }
    }

    func filter(_ filter: MusicFilter) async {
        filterGeneration += 1
        let generation = filterGeneration
        let items = catalog.items
        let worker = Task.detached(priority: .userInitiated) {
            try items.filter { item in
                try Task.checkCancellation()
                return (filter.source.isEmpty || item.source == filter.source)
                    && (filter.genre.isEmpty || item.genre == filter.genre)
                    && (filter.kind.isEmpty || item.kind == filter.kind)
                    && (!filter.problemsOnly || !item.problems.isEmpty)
                    && (filter.query.isEmpty || [item.title, item.artist, item.number, item.genre, item.source].contains { $0.localizedStandardContains(filter.query) })
            }.sorted { filter.byTitle ? ($0.title, $0.musicID, $0.id) < ($1.title, $1.musicID, $1.id) : ($0.musicID, $0.id) < ($1.musicID, $1.id) }
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard generation == filterGeneration else { return }
            visible = result
        } catch {}
    }
}

struct MusicLibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var runtime: WineRuntimeController
    @EnvironmentObject private var jit: LocalJITController
    @State private var library = MobileMusicCatalog()
    @State private var filter = MusicFilter()
    @State private var importing = false
    @State private var failure: String?
    @State private var imported = false
    private var canModify: Bool { model.hasManagedHDD && !model.managingHDD && !runtime.running && !runtime.starting && !jit.busy }

    var body: some View {
        Group {
            if model.importedHDD == nil || !model.hasManagedHDD {
                ContentUnavailableView("尚未导入 HDD", systemImage: "music.note.list", description: Text("先在游戏库导入自己的 HDD，再管理其中的谱面。"))
            } else {
                List {
                    Section {
                        HStack {
                            Text("\(library.visible.count) / \(library.catalog.items.count) 首曲目")
                            Spacer()
                            if library.loading || model.managingMusic { ProgressView() }
                        }.font(.subheadline).foregroundStyle(.secondary)
                        if let game = model.importedHDD { Text(verbatim: game.name).font(.caption).foregroundStyle(.secondary) }
                        if !library.catalog.readIssues.isEmpty {
                            NavigationLink {
                                List(library.catalog.readIssues) { issue in
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(issue.message)
                                        Text(verbatim: relative(issue.path)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                }.navigationTitle("无法读取的曲目")
                            } label: { Label("\(library.catalog.readIssues.count) 份曲目资料无法读取", systemImage: "exclamationmark.triangle") }
                        }
                        if !canModify { Text("请先停止游戏，再导入或修改谱面。").font(.footnote).foregroundStyle(.secondary) }
                    }
                    if let error = library.failure { Section { Text(error).foregroundStyle(.red) } }
                    if !library.loading && library.visible.isEmpty {
                        ContentUnavailableView.search(text: filter.query)
                    }
                    ForEach(library.visible) { item in
                        NavigationLink(value: item) { MusicRow(item: item) }
                    }
                }
                .scrollContentBackground(.hidden)
                .searchable(text: $filter.query, prompt: "搜索曲名、曲师或编号")
                .refreshable { await library.scan(game: model.importedHDD, overrides: model.rawConfigurations, force: true) }
            }
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle("谱面管理")
        .navigationDestination(for: MusicItem.self) { item in
            MusicDetailView(item: item, catalog: library.catalog) {
                Task { await library.scan(game: model.importedHDD, overrides: model.rawConfigurations, force: true) }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Picker("曲目类型", selection: $filter.kind) {
                        Text("全部").tag(""); Text("标准").tag("标准"); Text(verbatim: "DX").tag("DX"); Text("宴").tag("宴")
                    }
                    Picker("资源包", selection: $filter.source) {
                        Text("全部").tag(""); ForEach(library.sources, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    Picker("分类", selection: $filter.genre) {
                        Text("全部").tag(""); ForEach(library.genres, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    Toggle("仅显示有问题的曲目", isOn: $filter.problemsOnly)
                    Toggle("按曲名排序", isOn: $filter.byTitle)
                    Button("重置筛选") { filter = MusicFilter() }
                } label: { Label("筛选", systemImage: "line.3.horizontal.decrease") }
                Button("导入曲目", systemImage: "plus") { importing = true }.disabled(!canModify || library.loading)
            }
        }
        .task(id: MusicCatalogSource(id: model.importedHDD?.id, segatools: model.rawConfigurations["segatools.ini", default: ""])) {
            filter = MusicFilter(); await library.scan(game: model.importedHDD, overrides: model.rawConfigurations)
        }
        .task(id: filter) { await library.filter(filter) }
        .task(id: library.revision) { await library.filter(filter) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
            guard canModify, let game = model.importedHDD else { return }
            Task {
                do {
                    let url = try result.get(), access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let overrides = model.rawConfigurations
                    try await model.manageMusic {
                        let location = try musicLocation(game, overrides: overrides)
                        try location.mutations(backupRoot: musicBackupRoot(game)).importFolder(url)
                    }
                    imported = true; await library.scan(game: game, overrides: model.rawConfigurations, force: true)
                } catch { failure = error.localizedDescription }
            }
        }
        .alert("导入完成", isPresented: $imported) { Button("好", role: .cancel) {} } message: {
            Text("曲目已加入当前 HDD。音频和封面需随完整资源包一起导入，下次启动游戏时生效。")
        }
        .alert("未能完成", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func relative(_ path: String) -> String {
        guard let root = model.importedHDD?.packagePath, path.hasPrefix(root + "/") else { return URL(fileURLWithPath: path).lastPathComponent }
        return String(path.dropFirst(root.count + 1))
    }
}

private struct MusicRow: View {
    let item: MusicItem
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note").font(.title2).frame(width: 48, height: 48)
                .foregroundStyle(.cyan).background(.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.title.isEmpty ? item.number : item.title).font(.headline).lineLimit(2)
                Text(verbatim: item.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: item.number).monospacedDigit()
                    Text(LocalizedStringKey(item.kind))
                    Text(verbatim: item.source)
                    if !item.problems.isEmpty { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("存在问题") }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }
}

func musicLocation(_ game: ImportedHDD, overrides: [String: String]) throws -> HDDMusicLocation {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let library = HDDLibrary(root: support.appendingPathComponent("AirmaiDX/Library", isDirectory: true))
    return try HDDMusicLocation(library: library, id: game.id, overrides: overrides)
}

func musicBackupRoot(_ game: ImportedHDD) -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AirmaiDX/ChartBackups/\(game.id.uuidString)", isDirectory: true)
}
