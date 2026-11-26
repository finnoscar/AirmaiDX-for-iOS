import Foundation

public enum MusicExport {
    /// Standard ZIP, stored entries. Stream user-owned media rather than loading
    /// an entire option pack into memory on a phone.
    public static func archive(item: MusicItem, package: URL, destination: URL) throws {
        let folder = URL(fileURLWithPath: item.xmlPath).deletingLastPathComponent().resolvingSymlinksInPath()
        let sourceRoot = folder.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard MusicLibrary.isRegularFile(URL(fileURLWithPath: item.xmlPath), under: package),
              let enumeration = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
            throw MusicLibraryError.message("曲目资料无法读取。")
        }
        var files: [URL] = []
        for case let url as URL in enumeration {
            try Task.checkCancellation()
            if MusicLibrary.isRegularFile(url, under: package) { files.append(url) }
            else if (try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
                throw MusicLibraryError.message("资源包包含链接、特殊文件或过多文件。")
            }
        }
        files = Array(Set(files)).sorted { $0.path < $1.path }
        var entries: [(url: URL, path: String)] = try files.map { file in
            let file = file.standardizedFileURL
            guard file.path.hasPrefix(sourceRoot.path + "/") else { throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。") }
            return (file, "A999/" + file.path.dropFirst(sourceRoot.path.count + 1))
        }
        var usedPaths = Set(entries.map(\.path))
        // Standard/DX songs can share assets across option packs. Prefer this
        // song's own pack, then add one copy of each referenced media filename.
        let assets = item.assets.sorted {
            let left = $0.path.hasPrefix(sourceRoot.path + "/"), right = $1.path.hasPrefix(sourceRoot.path + "/")
            return left == right ? $0.path < $1.path : left
        }
        for asset in assets {
            let file = URL(fileURLWithPath: asset.path).standardizedFileURL
            guard MusicLibrary.isRegularFile(file, under: package) else { continue }
            let subfolder = asset.kind == "音频" ? "SoundData" : asset.kind == "视频" ? "MovieData" : "AssetBundleImages/jacket"
            let path = "A999/\(subfolder)/\(file.lastPathComponent)"
            if usedPaths.insert(path).inserted { entries.append((file, path)) }
        }
        guard entries.count <= 65_535 else { throw MusicLibraryError.message("资源包包含链接、特殊文件或过多文件。") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        var finished = false
        defer { try? output.close(); if !finished { try? FileManager.default.removeItem(at: destination) } }
        var directory = Data()
        for (file, relative) in entries {
            try Task.checkCancellation()
            let name = Data(relative.utf8)
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let offset = try output.offset()
            guard offset <= UInt32.max, name.count <= UInt16.max else { throw MusicLibraryError.message("导出内容超过 ZIP 大小限制。") }
            var header = Data()
            header.u32(0x04034b50); header.u16(20); header.u16(0x0808); header.u16(0)
            header.u16(0); header.u16(0x21); header.u32(0); header.u32(0); header.u32(0)
            header.u16(UInt16(name.count)); header.u16(0); header.append(name)
            try output.write(contentsOf: header)
            var crc: UInt32 = 0xffffffff, size: UInt64 = 0
            while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
                try Task.checkCancellation(); size += UInt64(data.count)
                guard size <= UInt32.max else { throw MusicLibraryError.message("导出内容超过 ZIP 大小限制。") }
                for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
                try output.write(contentsOf: data)
            }
            crc ^= 0xffffffff
            var descriptor = Data(); descriptor.u32(0x08074b50); descriptor.u32(crc); descriptor.u32(UInt32(size)); descriptor.u32(UInt32(size))
            try output.write(contentsOf: descriptor)
            directory.u32(0x02014b50); directory.u16(20); directory.u16(20); directory.u16(0x0808); directory.u16(0)
            directory.u16(0); directory.u16(0x21); directory.u32(crc); directory.u32(UInt32(size)); directory.u32(UInt32(size))
            directory.u16(UInt16(name.count)); directory.u16(0); directory.u16(0); directory.u16(0); directory.u16(0)
            directory.u32(0); directory.u32(UInt32(offset)); directory.append(name)
        }
        let centralOffset = try output.offset()
        guard centralOffset + UInt64(directory.count) <= UInt32.max else { throw MusicLibraryError.message("导出内容超过 ZIP 大小限制。") }
        try output.write(contentsOf: directory)
        var footer = Data(); footer.u32(0x06054b50); footer.u16(0); footer.u16(0)
        footer.u16(UInt16(entries.count)); footer.u16(UInt16(entries.count)); footer.u32(UInt32(directory.count)); footer.u32(UInt32(centralOffset)); footer.u16(0)
        try output.write(contentsOf: footer)
        finished = true
    }
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 0 ? value >> 1 : (value >> 1) ^ 0xedb88320 }
        return value
    }
}

private extension Data {
    mutating func u16(_ value: UInt16) { var value = value.littleEndian; Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { var value = value.littleEndian; Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) } }
}
