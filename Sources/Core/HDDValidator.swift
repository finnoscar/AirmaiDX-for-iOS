import Foundation

public enum HDDValidationError: LocalizedError, Equatable {
    case inaccessible
    case packageNotFound
    case missingExecutable
    case missingUnityPlayer
    case unsupportedExecutable
    case ambiguousPackages

    public var errorDescription: String? {
        switch self {
        case .inaccessible: return String(localized: "无法读取选中的文件夹。")
        case .packageNotFound: return String(localized: "没有找到 HDD/Package 或 Package 目录。")
        case .missingExecutable: return String(localized: "Package 中缺少 Sinmai.exe。")
        case .missingUnityPlayer: return String(localized: "Package 中缺少 UnityPlayer.dll。")
        case .unsupportedExecutable: return String(localized: "Sinmai.exe 不是支持的 x86-64 Windows PE 程序。")
        case .ambiguousPackages: return String(localized: "文件夹中有多个游戏包，请选择其中一个 HDD 文件夹。")
        }
    }
}

public struct HDDValidator: Sendable {
    public init() {}

    public func inspect(_ selectedURL: URL) throws -> ImportedHDD {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: selectedURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HDDValidationError.inaccessible
        }
        let package = try locatePackage(in: selectedURL)
        let executable = child("Sinmai.exe", in: package)
        guard fileManager.fileExists(atPath: executable.path) else { throw HDDValidationError.missingExecutable }
        guard fileManager.fileExists(atPath: child("UnityPlayer.dll", in: package).path) else {
            throw HDDValidationError.missingUnityPlayer
        }
        try Self.validateX64(at: executable)
        return ImportedHDD(
            name: selectedURL.lastPathComponent,
            packagePath: package.path,
            unityVersion: unityVersion(in: package),
            hasMelonLoader: fileManager.fileExists(atPath: package.appendingPathComponent("MelonLoader").path),
            hasAquaMai: fileManager.fileExists(atPath: package.appendingPathComponent("Mods/AquaMai.dll").path),
            hasSegatools: fileManager.fileExists(atPath: package.appendingPathComponent("segatools.ini").path)
        )
    }

    public func locatePackage(in selectedURL: URL) throws -> URL {
        // Prefer conventional layouts; allow one named distribution wrapper.
        // Never recurse through the game's potentially enormous asset tree.
        var level = [selectedURL]
        for depth in 0...3 {
            let matches = level.filter { FileManager.default.fileExists(atPath: child("Sinmai.exe", in: $0).path) }
            if matches.count == 1 { return matches[0].standardizedFileURL }
            if matches.count > 1 { throw HDDValidationError.ambiguousPackages }
            guard depth < 3 else { break }
            var next: [URL] = []
            for folder in level {
                let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                for item in children {
                    let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if values.isDirectory == true && values.isSymbolicLink != true { next.append(item) }
                }
            }
            guard next.count <= 128 else { throw HDDValidationError.packageNotFound }
            level = next
        }
        throw HDDValidationError.packageNotFound
    }

    static func validateX64(at executable: URL) throws {
        let handle = try FileHandle(forReadingFrom: executable)
        defer { try? handle.close() }
        // e_lfanew is not constrained to the first 512 bytes of a PE file.
        let dos = Array(try handle.read(upToCount: 64) ?? Data())
        guard dos.count == 64, dos[0] == 0x4D, dos[1] == 0x5A else {
            throw HDDValidationError.unsupportedExecutable
        }
        let offset = UInt64(dos[0x3C]) | UInt64(dos[0x3D]) << 8 | UInt64(dos[0x3E]) << 16 | UInt64(dos[0x3F]) << 24
        let length = try handle.seekToEnd()
        guard offset >= 64, offset + 26 <= length else { throw HDDValidationError.unsupportedExecutable }
        try handle.seek(toOffset: offset)
        guard isPE64(Array(try handle.read(upToCount: 26) ?? Data())) else { throw HDDValidationError.unsupportedExecutable }
    }

    private static func isPE64(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 26, bytes[0...3].elementsEqual([0x50, 0x45, 0, 0]) else { return false }
        let machine = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        let optionalMagic = UInt16(bytes[24]) | UInt16(bytes[25]) << 8
        return machine == 0x8664 && optionalMagic == 0x20B
    }

    private func unityVersion(in package: URL) -> String? {
        for name in ["Sinmai_Data/globalgamemanagers", "Sinmai_Data/Resources/unity_builtin_extra"] {
            guard let handle = try? FileHandle(forReadingFrom: package.appendingPathComponent(name)) else { continue }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 4096), let text = String(data: data, encoding: .isoLatin1) else { continue }
            if let range = text.range(of: #"20[0-9]{2}\.[0-9]+\.[0-9]+[abfp][0-9]+"#, options: .regularExpression) { return String(text[range]) }
        }
        return nil
    }

    private func child(_ name: String, in directory: URL) -> URL {
        let exact = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: exact.path) { return exact }
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame } ?? exact
    }
}

