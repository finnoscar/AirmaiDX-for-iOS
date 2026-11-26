import SwiftUI
import UniformTypeIdentifiers
import AirmaiDXRuntimeCore

private struct ChartSlot: Hashable, Identifiable {
    let chartID: Int
    let side: String?
    var id: String { "\(chartID):\(side ?? "single")" }
}
private struct StagedMA2 { let data: Data; let original: Data?; let filename: String }
private struct MusicExportFile: Identifiable { let url: URL; var id: URL { url } }

struct MusicDetailView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var runtime: WineRuntimeController
    @EnvironmentObject private var jit: LocalJITController
    @Environment(\.dismiss) private var dismiss
    @State var item: MusicItem
    let catalog: MusicCatalog
    let onUpdated: () -> Void
    @State private var base: MusicItem?
    @State private var originalXML = Data()
    @State private var gameID: UUID?
    @State private var editing = false
    @State private var importing = false
    @State private var slot: ChartSlot?
    @State private var staged: [ChartSlot: StagedMA2] = [:]
    @State private var preview: ChartPreviewRequest?
    @State private var exportFile: MusicExportFile?
    @State private var failure: String?
    @State private var working = false
    @State private var discard = false
    @State private var restore = false

    private var dirty: Bool { base != nil && (base != item || !staged.isEmpty) }
    private var canModify: Bool {
        !working && model.hasManagedHDD && !model.managingHDD && !runtime.running && !runtime.starting && !jit.busy && model.importedHDD?.id == gameID
    }
    private var folder: URL { URL(fileURLWithPath: item.xmlPath).deletingLastPathComponent() }
    private var genreChoices: [MusicDefinition] { choices(catalog.genres, id: \.genreID, name: \.genre) }
    private var versionChoices: [MusicDefinition] { choices(catalog.versions, id: \.versionID, name: \.version) }

    var body: some View {
        Form {
            metadata
            Section("难度与谱面") {
                if base == nil { ProgressView("正在读取曲目…") }
                ForEach($item.charts) { $chart in
                    DisclosureGroup {
                        chartEditor($chart)
                    } label: {
                        HStack {
                            Text(verbatim: chart.name).font(.headline)
                            Spacer()
                            Text(verbatim: chart.displayLevel).foregroundStyle(.secondary).monospacedDigit()
                            if !chart.enabled { Text("未启用").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if !item.problems.isEmpty {
                Section("检查结果") { ForEach(item.problems, id: \.self) { Text($0).foregroundStyle(.orange) } }
            }
            Section("文件") {
                LabeledContent("资源包", value: item.source)
                Text(verbatim: "music/\(folder.lastPathComponent)/Music.xml").font(.caption.monospaced()).textSelection(.enabled)
                Text("保存会备份修改前的文件，只影响当前 HDD 的应用内副本。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("导出曲目与资源", systemImage: "square.and.arrow.up") { export() }.disabled(!canModify || dirty || base == nil)
                Button("恢复上次修改", systemImage: "arrow.uturn.backward") { restore = true }.disabled(!canModify || dirty || base == nil)
            }
        }
        .scrollContentBackground(.hidden)
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty)
        .toolbar {
            if dirty { ToolbarItem(placement: .cancellationAction) { Button("取消") { discard = true } } }
            ToolbarItem(placement: .primaryAction) {
                if working { ProgressView() }
                else if editing { Button("保存") { save() }.disabled(!dirty || !canModify) }
                else { Button("编辑") { editing = true }.disabled(!canModify || base == nil) }
            }
        }
        .task {
            gameID = model.importedHDD?.id
            await load()
        }
        .onChange(of: model.importedHDD?.id) { _, id in if id != gameID { dismiss() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "ma2") ?? .data]) { result in importChart(result) }
        .sheet(item: $preview) { ChartPreviewView(request: $0) }
        .sheet(item: $exportFile) { file in
            NavigationStack {
                VStack(spacing: 20) {
                    Image(systemName: "doc.zipper").font(.largeTitle).foregroundStyle(.cyan)
                    Text(verbatim: file.url.lastPathComponent).font(.headline)
                    Text("在文件 App 中解压后，可导入其中的资源包文件夹。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    ShareLink(item: file.url) { Label("保存或分享 ZIP", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                }.padding(24).navigationTitle("导出曲目")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { exportFile = nil } } }
            }.presentationDetents([.medium])
        }
        .confirmationDialog("放弃尚未保存的修改？", isPresented: $discard, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { if let base { item = base }; staged = [:]; editing = false }
            Button("继续编辑", role: .cancel) {}
        }
        .confirmationDialog("恢复这首曲目上次修改前的文件？", isPresented: $restore, titleVisibility: .visible) {
            Button("恢复上次修改", role: .destructive) { restoreLast() }
            Button("取消", role: .cancel) {}
        }
        .alert("未能完成", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var metadata: some View {
        Section("曲目信息") {
            LabeledContent("曲目编号", value: item.number)
            if editing {
                TextField("曲名", text: $item.title)
                TextField("曲师", text: $item.artist)
                if item.sortName != nil { TextField("排序名", text: optionalText(\.sortName)) }
                if item.bpm != nil { TextField("BPM", text: optionalText(\.bpm)).keyboardType(.decimalPad) }
                Picker("分类", selection: Binding(get: { item.genreID }, set: { id in
                    item.genreID = id; item.genre = genreChoices.first { $0.id == id }?.name ?? item.genre
                })) { ForEach(genreChoices) { Text(verbatim: $0.name).tag($0.id) } }
                Picker("版本分类", selection: Binding(get: { item.versionID }, set: { id in
                    item.versionID = id; item.version = versionChoices.first { $0.id == id }?.name ?? item.version
                })) { ForEach(versionChoices) { Text(verbatim: $0.name).tag($0.id) } }
                if item.longMusic != nil { Toggle("长乐曲", isOn: Binding(get: { item.longMusic ?? false }, set: { item.longMusic = $0 })) }
                if item.versionValue != nil {
                    TextField("版本值", value: Binding(get: { item.versionValue ?? 0 }, set: { item.versionValue = $0 }), format: .number.grouping(.never)).keyboardType(.numberPad)
                }
            } else {
                LabeledContent("曲名", value: item.title)
                LabeledContent("曲师", value: item.artist)
                LabeledContent("分类", value: item.genre)
                LabeledContent("版本分类", value: item.version)
                if let bpm = item.bpm { LabeledContent("BPM", value: bpm) }
            }
        }.disabled(editing && !canModify)
    }

    private func chartEditor(_ chart: Binding<ChartItem>) -> some View {
        let value = chart.wrappedValue
        return VStack(alignment: .leading, spacing: 12) {
            if editing {
                Toggle("在游戏中启用", isOn: chart.enabled)
                TextField("内部定数", text: Binding(get: { chart.wrappedValue.level }, set: {
                    chart.wrappedValue.level = $0; chart.wrappedValue.displayLevelID = nil
                })).keyboardType(.decimalPad)
                TextField("谱师", text: chart.designer)
            } else {
                LabeledContent("内部定数", value: value.level)
                LabeledContent("谱师", value: value.designer)
            }
            if let count = value.maxNotes { LabeledContent("音符数", value: count.formatted()) }
            ForEach(MusicLibrary.sides(dual: item.isDoubleUtage).map { ChartSlot(chartID: value.id, side: $0) }) { slot in
                VStack(alignment: .leading, spacing: 8) {
                    if let side = slot.side { Text(side == "L" ? "左侧谱面" : "右侧谱面").font(.subheadline.bold()) }
                    if let staged = staged[slot] { Label(staged.filename, systemImage: "doc.badge.arrow.up").font(.caption).foregroundStyle(.orange) }
                    else { Text(verbatim: MusicLibrary.chartURL(value, in: folder, side: slot.side)?.lastPathComponent ?? value.path).font(.caption.monospaced()).foregroundStyle(.secondary) }
                    HStack {
                        Button("预览", systemImage: "play.circle") { previewChart(slot) }.buttonStyle(.bordered).disabled(!canModify || base == nil)
                        if editing {
                            Button("导入 MA2", systemImage: "square.and.arrow.down") { self.slot = slot; importing = true }
                                .buttonStyle(.bordered).disabled(!canModify)
                            if staged[slot] != nil { Button("撤销") { staged.removeValue(forKey: slot) }.buttonStyle(.borderless) }
                        }
                    }
                }
            }
        }.padding(.vertical, 8).disabled(editing && !canModify)
    }

    private func choices(_ definitions: [MusicDefinition], id: KeyPath<MusicItem, Int>, name: KeyPath<MusicItem, String>) -> [MusicDefinition] {
        var names = Dictionary(definitions.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for row in catalog.items where names[row[keyPath: id]] == nil { names[row[keyPath: id]] = row[keyPath: name] }
        names[item[keyPath: id]] = item[keyPath: name]
        return names.sorted { $0.key < $1.key }.map { MusicDefinition(id: $0.key, name: $0.value.isEmpty ? String($0.key) : $0.value) }
    }
    private func optionalText(_ key: WritableKeyPath<MusicItem, String?>) -> Binding<String> {
        Binding(get: { item[keyPath: key] ?? "" }, set: { item[keyPath: key] = $0 })
    }

    private func load() async {
        let previous = item
        do {
            let result = try await Task.detached(priority: .userInitiated) { () -> (MusicItem, Data) in
                let url = URL(fileURLWithPath: previous.xmlPath)
                guard MusicLibrary.isRegularFile(url, under: url.deletingLastPathComponent()),
                      (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 8 * 1024 * 1024 else { throw MusicLibraryError.message("曲目资料无法读取。") }
                let data = try Data(contentsOf: url)
                var fresh = try MusicLibrary.read(url, data: data); fresh.source = previous.source; fresh.assets = previous.assets
                return (fresh, data)
            }.value
            try Task.checkCancellation()
            item = result.0; base = result.0; originalXML = result.1; staged = [:]
        } catch is CancellationError {} catch { failure = error.localizedDescription }
    }

    private func importChart(_ result: Result<URL, Error>) {
        guard canModify, let slot, var chart = item.charts.first(where: { $0.id == slot.chartID }) else { return }
        if chart.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chart.path = item.number + String(format: "_%02d.ma2", chart.id) }
        guard let target = MusicLibrary.chartURL(chart, in: folder, side: slot.side) else {
            failure = String(localized: "曲目资料指定的 MA2 路径无效。"); return
        }
        let proposedPath = chart.path
        Task {
            working = true; defer { working = false }
            do {
                let url = try result.get(), access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let original = staged[slot]?.original
                let wasStaged = staged[slot] != nil
                let replacement = try await Task.detached(priority: .userInitiated) {
                    guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 8 * 1024 * 1024 else {
                        throw MusicLibraryError.message("谱面文件过大。")
                    }
                    let data = try Data(contentsOf: url)
                    try MA2Chart(text: String(decoding: data, as: UTF8.self)).validateForImport()
                    let old = wasStaged ? original : (MusicLibrary.isRegularFile(target, under: target.deletingLastPathComponent()) ? try Data(contentsOf: target) : nil)
                    return (data, old)
                }.value
                staged[slot] = StagedMA2(data: replacement.0, original: replacement.1, filename: url.lastPathComponent)
                if let index = item.charts.firstIndex(where: { $0.id == slot.chartID }) { item.charts[index].path = proposedPath }
            } catch { failure = error.localizedDescription }
        }
    }

    private func previewChart(_ slot: ChartSlot) {
        guard canModify, let chart = item.charts.first(where: { $0.id == slot.chartID }) else { return }
        let stagedData = staged[slot]?.data, url = MusicLibrary.chartURL(chart, in: folder, side: slot.side)
        Task {
            working = true; defer { working = false }
            do {
                let ma2 = try await Task.detached(priority: .userInitiated) {
                    let data: Data
                    if let stagedData { data = stagedData }
                    else if let url, MusicLibrary.isRegularFile(url, under: url.deletingLastPathComponent()),
                            (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 8 * 1024 * 1024 { data = try Data(contentsOf: url) }
                    else { throw MusicLibraryError.message("谱面文件无法读取或过大。") }
                    return try MA2Chart(text: String(decoding: data, as: UTF8.self))
                }.value
                preview = ChartPreviewRequest(title: item.title + " · " + chart.name, chart: ma2)
            } catch { failure = error.localizedDescription }
        }
    }
    private func save() {
        guard canModify, let game = model.importedHDD else { return }
        let draft = item, original = originalXML, overrides = model.rawConfigurations
        let replacements = staged.map { slot, file in MusicChartReplacement(chartID: slot.chartID, side: slot.side, data: file.data, original: file.original) }
        Task {
            working = true; defer { working = false }
            do {
                try await model.manageMusic {
                    let location = try musicLocation(game, overrides: overrides)
                    try location.mutations(backupRoot: musicBackupRoot(game)).save(item: draft, originalXML: original, replacements: replacements)
                }
                editing = false; await load(); onUpdated()
            } catch { failure = error.localizedDescription }
        }
    }
    private func restoreLast() {
        guard canModify, let game = model.importedHDD else { return }
        let overrides = model.rawConfigurations, url = URL(fileURLWithPath: item.xmlPath)
        Task {
            working = true; defer { working = false }
            do {
                try await model.manageMusic {
                    let location = try musicLocation(game, overrides: overrides)
                    try location.mutations(backupRoot: musicBackupRoot(game)).restoreLatest(xmlURL: url)
                }
                await load(); onUpdated()
            }
            catch { failure = error.localizedDescription }
        }
    }
    private func export() {
        guard canModify, let game = model.importedHDD else { return }
        let song = item, overrides = model.rawConfigurations
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("AirmaiChartExports/\(UUID().uuidString)/music\(item.number).zip")
        Task {
            working = true; defer { working = false }
            do {
                try await model.manageMusic {
                    let location = try musicLocation(game, overrides: overrides)
                    try MusicExport.archive(item: song, package: location.contentRoot, destination: output)
                }
                exportFile = MusicExportFile(url: output)
            } catch { failure = error.localizedDescription }
        }
    }
}
