import Darwin
import Foundation

public struct HDDImportProgress: Sendable {
    public let copiedBytes: Int64
    public let totalBytes: Int64
    public let fileName: String?
    public var fraction: Double { totalBytes > 0 ? Double(copiedBytes) / Double(totalBytes) : 0 }
}

public struct HDDLibraryEntry: Identifiable, Sendable {
    public let id: String
    public let gameID: UUID?
    public let name: String
    public let byteCount: Int64?
    public let importedAt: Date?
    public let canSelect: Bool
}

public enum HDDLibraryError: LocalizedError {
    case symbolicLink(String)
    case unsupportedFile(String)
    case insufficientSpace(Int64)
    case missingCopy
    case fileCopyFailed(String, POSIXError)

    public var errorDescription: String? {
        switch self {
        case .symbolicLink(let name): return String(localized: "游戏包包含符号链接，请先将链接替换为实际文件：\(name)")
        case .unsupportedFile(let name): return String(localized: "游戏包包含不支持的文件：\(name)")
        case .insufficientSpace(let bytes): return String(localized: "存储空间不足，游戏副本需要约 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))。")
        case .missingCopy: return String(localized: "游戏管理副本不完整，请重新导入。")
        case .fileCopyFailed(let path, let error): return String(localized: "无法复制 \(path)。\(error.localizedDescription)")
        }
    }
}

/// Each import is committed as a whole directory. Original files are never changed.
/// The manifest stores relative paths because an iOS sandbox's absolute path may change.
public struct HDDLibrary: Sendable {
    static let importedSegatoolsName = "segatools.imported.ini"
    public let root: URL
    public init(root: URL) { self.root = root }

    private struct Manifest: Codable {
        let game: ImportedHDD
        let packageRelativePath: String
        let byteCount: Int64
    }

    public func importCopy(from source: URL, progress: @Sendable (HDDImportProgress) -> Void = { _ in }) throws -> ImportedHDD {
        let fm = FileManager.default
        let sourceRoot = source.resolvingSymlinksInPath().standardizedFileURL
        let inspected = try HDDValidator().inspect(sourceRoot)
        let sourcePackage = URL(fileURLWithPath: inspected.packagePath).resolvingSymlinksInPath().standardizedFileURL
        _ = try HDDRuntimeLayout(package: sourcePackage, hdd: sourceRoot)
        let relativePackage = String(inspected.packagePath.dropFirst(sourceRoot.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let id = UUID()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".import-\(id.uuidString)", isDirectory: true)
        let committed = root.appendingPathComponent(id.uuidString, isDirectory: true)
        var didCommit = false
        defer { if !didCommit { try? fm.removeItem(at: staging) } }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var traversalError: Error?
        guard let files = fm.enumerator(at: sourceRoot, includingPropertiesForKeys: keys, errorHandler: { _, error in
            traversalError = error
            return false
        }) else { throw HDDValidationError.inaccessible }
        var entries: [(URL, String, Bool, Int64)] = []
        var total: Int64 = 0
        // Do not follow symlinks out of the folder authorized by the file picker.
        for case let file as URL in files {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: Set(keys))
            // DirectoryEnumerator returns /private/var on Darwin while URL
            // standardization may spell the same root /var. Normalize both.
            let normalized = file.resolvingSymlinksInPath().standardizedFileURL
            let relative: String
            if values.isSymbolicLink == true {
                throw HDDLibraryError.symbolicLink(file.lastPathComponent)
            }
            guard normalized.path.hasPrefix(sourceRoot.path + "/") else { throw HDDValidationError.inaccessible }
            relative = String(normalized.path.dropFirst(sourceRoot.path.count + 1))
            guard values.isDirectory == true || values.isRegularFile == true else { throw HDDLibraryError.unsupportedFile(relative) }
            let bytes = values.isRegularFile == true ? Int64(values.fileSize ?? 0) : 0
            total += bytes
            entries.append((file, relative, values.isDirectory == true, bytes))
        }
        if let traversalError { throw traversalError }
        if let free = (try fm.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber)?.int64Value,
           free < total + 512 * 1024 * 1024 { throw HDDLibraryError.insufficientSpace(total) }
        let copyRoot = staging.appendingPathComponent("HDD", isDirectory: true)
        try fm.createDirectory(at: copyRoot, withIntermediateDirectories: true)
        var copied: Int64 = 0
        var lastUpdate = Date.distantPast
        progress(HDDImportProgress(copiedBytes: 0, totalBytes: total, fileName: source.lastPathComponent))
        for (file, relative, isDirectory, bytes) in entries {
            try Task.checkCancellation()
            let destination = copyRoot.appendingPathComponent(relative, isDirectory: isDirectory)
            if isDirectory {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            } else {
                try copyFileContents(from: file, to: destination, relativePath: relative, expectedBytes: bytes)
                copied += bytes
            }
            if Date().timeIntervalSince(lastUpdate) >= 0.15 {
                progress(HDDImportProgress(copiedBytes: copied, totalBytes: total, fileName: relative))
                lastUpdate = Date()
            }
        }
        // Validate the copy before committing; a failed copy never replaces an existing game.
        let copiedPackage = copyRoot.appendingPathComponent(relativePackage, isDirectory: true)
        let copiedLayout = try HDDRuntimeLayout(package: copiedPackage, hdd: copyRoot)
        if let segatools = copiedLayout.files["segatools.ini"] {
            try fm.copyItem(at: segatools, to: staging.appendingPathComponent(Self.importedSegatoolsName))
        }
        var game = inspected
        game = ImportedHDD(id: id, name: game.name,
                           packagePath: committed.appendingPathComponent("HDD").appendingPathComponent(relativePackage).path,
                           unityVersion: game.unityVersion, hasMelonLoader: game.hasMelonLoader,
                           hasAquaMai: game.hasAquaMai, hasSegatools: game.hasSegatools)
        let manifest = Manifest(game: game, packageRelativePath: relativePackage, byteCount: total)
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: committed)
        didCommit = true
        progress(HDDImportProgress(copiedBytes: total, totalBytes: total, fileName: nil))
        return game
    }

    private func copyFileContents(from source: URL, to destination: URL, relativePath: String, expectedBytes: Int64) throws {
        func copyError(_ code: Int32) -> HDDLibraryError {
            .fileCopyFailed(relativePath, POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        }

        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw copyError(errno) }
        defer { close(input) }

        var info = stat()
        guard fstat(input, &info) == 0 else { throw copyError(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw HDDLibraryError.unsupportedFile(relativePath) }
        guard info.st_size == expectedBytes else { throw copyError(EIO) }

        // An HDD's source flags and ACLs can lock a normal Foundation copy
        // before chmod runs. Give the new file its own permissions at creation.
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw copyError(errno) }
        guard fcopyfile(input, output, nil, UInt32(COPYFILE_DATA)) == 0 else {
            let error = copyError(errno)
            close(output)
            throw error
        }
        var after = stat(), copied = stat()
        guard fstat(input, &after) == 0, fstat(output, &copied) == 0 else {
            let error = copyError(errno); close(output); throw error
        }
        guard copied.st_size == expectedBytes, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
            close(output); throw copyError(EIO)
        }
        guard close(output) == 0 else { throw copyError(errno) }
    }

    public func entries() throws -> [HDDLibraryEntry] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return children.compactMap { url -> HDDLibraryEntry? in
            let name = url.lastPathComponent
            guard let (id, isStaging) = Self.parseDirectoryName(name),
                  let info = try? url.resourceValues(forKeys: keys), info.isDirectory == true,
                  info.isSymbolicLink == false else { return nil }
            let manifest = isStaging ? nil : (try? readManifest(id, in: url))
            return HDDLibraryEntry(id: name, gameID: isStaging ? nil : id,
                                   name: manifest?.game.name ?? (isStaging ? String(localized: "未完成的导入") : String(localized: "不完整的 HDD 副本")),
                                   byteCount: manifest?.byteCount,
                                   importedAt: manifest?.game.importedAt ?? info.contentModificationDate,
                                   canSelect: manifest != nil)
        }.sorted {
            let left = $0.importedAt ?? .distantPast
            let right = $1.importedAt ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }

    /// Delete a library entry and its per-game generated files. Never use a package
    /// path supplied by a manifest or user preference to choose what to delete.
    public func removeCopy(_ entryID: String) throws {
        guard let (id, isStaging) = Self.parseDirectoryName(entryID) else { throw HDDLibraryError.missingCopy }
        let fm = FileManager.default
        let support = root.deletingLastPathComponent()
        _ = try checkedDirectory(root.lastPathComponent, in: support)
        let directory = try checkedDirectory(entryID, in: root)
        if !isStaging {
            for name in ["Runtime", "Configuration"] {
                let parent = support.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: parent.path) {
                    _ = try checkedDirectory(name, in: support)
                    let derived = parent.appendingPathComponent(id.uuidString, isDirectory: true)
                    // A link at this final component is unlinked by removeItem.
                    do { try fm.removeItem(at: derived) }
                    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
                }
            }
        }
        try fm.removeItem(at: directory)
    }

    public func resolve(_ id: UUID) throws -> ImportedHDD {
        let directory = try checkedDirectory(id.uuidString, in: root)
        let manifest = try readManifest(id, in: directory)
        let hdd = try checkedDirectory("HDD", in: directory)
        let package = hdd.appendingPathComponent(manifest.packageRelativePath, isDirectory: true).standardizedFileURL
        let canonicalHDD = hdd.resolvingSymlinksInPath().path
        let canonicalPackage = package.resolvingSymlinksInPath().path
        guard (package.path == hdd.path || package.path.hasPrefix(hdd.path + "/")),
              (canonicalPackage == canonicalHDD || canonicalPackage.hasPrefix(canonicalHDD + "/")) else {
            throw HDDLibraryError.missingCopy
        }
        var game = manifest.game
        game.packagePath = package.path
        _ = try HDDValidator().inspect(package)
        return game
    }

    public func isManaged(_ game: ImportedHDD) -> Bool {
        guard let resolved = try? resolve(game.id) else { return false }
        return resolved.packagePath == game.packagePath
    }

    private func readManifest(_ id: UUID, in directory: URL) throws -> Manifest {
        let file = directory.appendingPathComponent("manifest.json")
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false else { throw HDDLibraryError.missingCopy }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
        guard manifest.game.id == id else { throw HDDLibraryError.missingCopy }
        return manifest
    }

    private func checkedDirectory(_ name: String, in parent: URL) throws -> URL {
        let child = parent.appendingPathComponent(name, isDirectory: true)
        let info = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw HDDLibraryError.missingCopy }
        return child
    }

    private static func parseDirectoryName(_ name: String) -> (UUID, Bool)? {
        let staging = name.hasPrefix(".import-")
        let text = staging ? String(name.dropFirst(".import-".count)) : name
        guard let id = UUID(uuidString: text), id.uuidString == text else { return nil }
        return (id, staging)
    }
}
