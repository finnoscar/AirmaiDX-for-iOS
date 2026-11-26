import Foundation
import CryptoKit

public struct MusicChartReplacement: Sendable {
    public let chartID: Int
    public let side: String?
    public let data: Data
    public let original: Data?
    public init(chartID: Int, side: String?, data: Data, original: Data?) {
        self.chartID = chartID; self.side = side; self.data = data; self.original = original
    }
}

/// All writes are confined to the selected managed HDD. Backups live outside
/// StreamingAssets, and stale files are rejected instead of being overwritten.
public struct MusicMutations: Sendable {
    public let package: URL
    public let backupRoot: URL
    private let optionDirectory: URL
    public init(package: URL, backupRoot: URL, contentRoot: URL? = nil, optionDirectory: URL? = nil) {
        self.package = (contentRoot ?? package).resolvingSymlinksInPath().standardizedFileURL
        self.backupRoot = backupRoot
        self.optionDirectory = optionDirectory ?? package.appendingPathComponent("option", isDirectory: true)
    }
    private struct Change { let url: URL; let old: Data?; let new: Data }
    private struct Backup: Codable {
        struct File: Codable { let relative: String; let existed: Bool; let file: String; let afterHash: String }
        let xmlPath: String
        let files: [File]
    }
    private func local(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path.hasPrefix(package.path + "/") && url.resolvingSymlinksInPath().standardizedFileURL.path == path
    }
    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public func save(item: MusicItem, originalXML: Data, replacements: [MusicChartReplacement]) throws {
        let xmlURL = URL(fileURLWithPath: item.xmlPath).standardizedFileURL
        guard local(xmlURL), MusicLibrary.isRegularFile(xmlURL, under: package),
              try Data(contentsOf: xmlURL) == originalXML else {
            throw MusicLibraryError.message("文件已变化，请重新打开曲目后再编辑。")
        }
        let xml = try MusicLibrary.editedXML(item: item, originalData: originalXML)
        var changes: [Change] = []
        if xml != originalXML { changes.append(Change(url: xmlURL, old: originalXML, new: xml)) }
        var targets: Set<String> = [xmlURL.path]
        for replacement in replacements {
            guard replacement.data.count <= 8 * 1024 * 1024,
                  let chart = item.charts.first(where: { $0.id == replacement.chartID }),
                  MusicLibrary.sides(dual: item.isDoubleUtage).contains(replacement.side),
                  let target = MusicLibrary.chartURL(chart, in: xmlURL.deletingLastPathComponent(), side: replacement.side),
                  local(target), targets.insert(target.path).inserted else {
                throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。")
            }
            try MA2Chart(text: String(decoding: replacement.data, as: UTF8.self)).validateForImport()
            let exists = FileManager.default.fileExists(atPath: target.path)
            guard !exists || MusicLibrary.isRegularFile(target, under: package) else {
                throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。")
            }
            let current = exists ? try Data(contentsOf: target) : nil
            guard current == replacement.original else { throw MusicLibraryError.message("文件已变化，请重新打开曲目后再编辑。") }
            changes.append(Change(url: target, old: current, new: replacement.data))
        }
        guard !changes.isEmpty else { return }
        try Task.checkCancellation()
        let backup = backupRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let files = try changes.enumerated().map { index, change -> Backup.File in
            let name = "\(index).original"
            if let original = change.old { try original.write(to: backup.appendingPathComponent(name), options: .atomic) }
            return Backup.File(relative: String(change.url.path.dropFirst(package.path.count + 1)), existed: change.old != nil,
                               file: name, afterHash: hash(change.new))
        }
        let manifest = Backup(xmlPath: String(xmlURL.path.dropFirst(package.path.count + 1)), files: files)
        try JSONEncoder().encode(manifest).write(to: backup.appendingPathComponent("manifest.json"), options: .atomic)
        do {
            for change in changes {
                try FileManager.default.createDirectory(at: change.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try change.new.write(to: change.url, options: .atomic)
            }
            try Data().write(to: backup.appendingPathComponent("committed"))
        } catch {
            var rollbackFailed = false
            for change in changes.reversed() {
                do {
                    if let old = change.old { try old.write(to: change.url, options: .atomic) }
                    else if FileManager.default.fileExists(atPath: change.url.path) { try FileManager.default.removeItem(at: change.url) }
                } catch { rollbackFailed = true }
            }
            if rollbackFailed { throw MusicLibraryError.message("保存失败；原件备份已保留，请导出诊断后联系支持。") }
            throw error
        }
    }

    public func restoreLatest(xmlURL: URL) throws {
        let xmlURL = xmlURL.standardizedFileURL
        guard local(xmlURL) else { throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。") }
        let relative = String(xmlURL.path.dropFirst(package.path.count + 1))
        let folders = (try? FileManager.default.contentsOfDirectory(at: backupRoot,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let sorted = folders.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for folder in sorted {
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("committed").path),
                  !FileManager.default.fileExists(atPath: folder.appendingPathComponent("restored").path),
                  let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
                  let backup = try? JSONDecoder().decode(Backup.self, from: data), backup.xmlPath == relative else { continue }
            let changes = try backup.files.map { file -> (url: URL, restored: Data?, current: Data) in
                let url = package.appendingPathComponent(file.relative).standardizedFileURL
                let saved = folder.appendingPathComponent(file.file)
                guard local(url), !file.existed || MusicLibrary.isRegularFile(saved, under: folder) else {
                    throw MusicLibraryError.message("曲目备份无法读取。")
                }
                guard let current = try? Data(contentsOf: url), hash(current) == file.afterHash else {
                    throw MusicLibraryError.message("文件已变化，请重新打开曲目后再编辑。")
                }
                return (url, file.existed ? try Data(contentsOf: saved) : nil, current)
            }
            do {
                for change in changes {
                    if let data = change.restored { try data.write(to: change.url, options: .atomic) }
                    else { try FileManager.default.removeItem(at: change.url) }
                }
                try Data().write(to: folder.appendingPathComponent("restored"), options: .atomic)
            } catch {
                var rollbackFailed = false
                for change in changes { do { try change.current.write(to: change.url, options: .atomic) } catch { rollbackFailed = true } }
                if rollbackFailed { throw MusicLibraryError.message("保存失败；原件备份已保留，请导出诊断后联系支持。") }
                throw error
            }
            return
        }
        throw MusicLibraryError.message("这首曲目没有可恢复的修改备份。")
    }

    /// Accept a song folder or a complete option asset folder. A staging copy
    /// is validated before it becomes visible to either the game or the index.
    public func importFolder(_ source: URL) throws {
        let source = source.standardizedFileURL.resolvingSymlinksInPath()
        guard !source.path.hasPrefix(package.path + "/"), !package.path.hasPrefix(source.path + "/"), source != package else {
            throw MusicLibraryError.message("请选择应用外的曲目或资源包文件夹。")
        }
        let fm = FileManager.default
        let single = MusicLibrary.isRegularFile(source.appendingPathComponent("Music.xml"), under: source)
        let songRoot = single ? source : source.appendingPathComponent("music")
        let songs = single ? [source] : try fm.contentsOfDirectory(at: songRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { MusicLibrary.isRegularFile($0.appendingPathComponent("Music.xml"), under: source) }
        guard !songs.isEmpty else { throw MusicLibraryError.message("请选择含 Music.xml 的曲目文件夹，或含 music 目录的资源包。") }
        guard let enumerator = fm.enumerator(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
                                             options: []) else { throw MusicLibraryError.message("曲目资料无法读取。") }
        var count = 0
        for case let url as URL in enumerator {
            try Task.checkCancellation(); count += 1
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            guard count <= 50_000, values.isSymbolicLink != true, url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
                  values.isRegularFile == true || values.isDirectory == true else {
                throw MusicLibraryError.message("资源包包含链接、特殊文件或过多文件。")
            }
        }
        for folder in songs {
            let song = try MusicLibrary.read(folder.appendingPathComponent("Music.xml"))
            guard !song.charts.isEmpty, song.problems.isEmpty else { throw MusicLibraryError.message("资源包缺少可用的谱面文件。") }
            for chart in song.charts where chart.enabled {
                for side in MusicLibrary.sides(dual: song.isDoubleUtage) {
                    guard let url = MusicLibrary.chartURL(chart, in: folder, side: side),
                          let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024 else {
                        throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。")
                    }
                    try MA2Chart(text: String(contentsOf: url, encoding: .utf8)).validateForImport()
                }
            }
        }
        let options = optionDirectory
        guard local(options) else { throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。") }
        try fm.createDirectory(at: options, withIntermediateDirectories: true)
        guard let target = (900...999).map({ options.appendingPathComponent(String(format: "A%03d", $0)) })
            .first(where: { !fm.fileExists(atPath: $0.path) }) else { throw MusicLibraryError.message("没有空闲的资源包目录。") }
        let staging = options.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        if single {
            let destination = staging.appendingPathComponent("music/music\(try MusicLibrary.read(source.appendingPathComponent("Music.xml")).number)")
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
        } else { try fm.copyItem(at: source, to: staging) }
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: target)
    }
}
