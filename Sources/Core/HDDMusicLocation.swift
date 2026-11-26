import Foundation

/// Use the launcher's actual VFS resolution. An option folder can be beside
/// Package, and editing a different folder would never reach the game.
public struct HDDMusicLocation: Sendable {
    public let package: URL
    public let contentRoot: URL
    public let optionDirectory: URL?
    public init(library: HDDLibrary, id: UUID, overrides: [String: String] = [:]) throws {
        let game = try library.resolve(id)
        package = URL(fileURLWithPath: game.packagePath).standardizedFileURL
        contentRoot = library.root.appendingPathComponent(id.uuidString).appendingPathComponent("HDD").standardizedFileURL
        guard package == contentRoot || package.path.hasPrefix(contentRoot.path + "/") else { throw HDDLaunchError.unsafePath }
        optionDirectory = try HDDRuntimeLayout(package: package, hdd: contentRoot, overrides: overrides).vfs["option"]
    }
    public func catalog() throws -> MusicCatalog {
        try MusicLibrary.catalog(package: package, contentRoot: contentRoot, optionDirectory: optionDirectory)
    }
    public func mutations(backupRoot: URL) -> MusicMutations {
        MusicMutations(package: package, backupRoot: backupRoot, contentRoot: contentRoot, optionDirectory: optionDirectory)
    }
}
