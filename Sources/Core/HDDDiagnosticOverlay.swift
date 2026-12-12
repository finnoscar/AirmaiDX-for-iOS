import Foundation
import CryptoKit

/// Session-local compatibility files for imported HDDs.
public enum HDDDiagnosticOverlay {
    public static func supportsKnownAPIRepair(package: URL) -> Bool {
        guard let data = try? Data(contentsOf: package.appendingPathComponent("Sinmai_Data/Plugins/amdaemon_api.dll")) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            == "b9075a825c70386657d78c5a2d91d2a5913288df7071924bf9ab1fabe24a24bc"
    }
    public static func prepare(package: URL, session: URL, repairAPI: Bool, skipEOS: Bool,
                               mobileAdapter: URL? = nil, mobileReader: URL? = nil,
                               aquaMaiConfiguration: String? = nil,
                               legacyPluginRepairs: [String: Data] = [:],
                               legacyDaemonImage: Data? = nil,
                               omittedDesktopMods: Set<String> = []) throws -> URL {
        let fm = FileManager.default
        let root = session.appendingPathComponent("Game", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func mirror(_ source: URL, _ target: URL, exceptions: Set<String>) throws {
            let lowercased = Set(exceptions.map { $0.lowercased() })
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                if lowercased.contains(item.lastPathComponent.lowercased()) { continue }
                try fm.createSymbolicLink(at: target.appendingPathComponent(item.lastPathComponent), withDestinationURL: item)
            }
        }
        var repairedPlugins = legacyPluginRepairs
        if repairAPI {
            let api = try Data(contentsOf: package.appendingPathComponent("Sinmai_Data/Plugins/amdaemon_api.dll"))
            repairedPlugins["amdaemon_api.dll"] = try reconstructKnownAPIRelocations(api)
        }
        var exceptions = Set([repairedPlugins.isEmpty ? "" : "Sinmai_Data", skipEOS ? "MelonLoader" : ""])
        if mobileAdapter != nil || !omittedDesktopMods.isEmpty { exceptions.insert("Mods") }
        if mobileReader != nil { exceptions.insert("segatools.ini") }
        if aquaMaiConfiguration != nil { exceptions.insert("AquaMai.toml") }
        if legacyDaemonImage != nil { exceptions.insert("amdaemon.exe") }
        try mirror(package, root, exceptions: exceptions)
        if let legacyDaemonImage {
            try legacyDaemonImage.write(to: root.appendingPathComponent("amdaemon.exe"), options: .atomic)
        }
        if let aquaMaiConfiguration {
            try Data(aquaMaiConfiguration.utf8).write(to: root.appendingPathComponent("AquaMai.toml"), options: .atomic)
        }
        if mobileAdapter != nil || !omittedDesktopMods.isEmpty {
            let mods = root.appendingPathComponent("Mods", isDirectory: true)
            let originals = child("Mods", in: package)
            try fm.createDirectory(at: mods, withIntermediateDirectories: true)
            var excluded = omittedDesktopMods
            if let mobileAdapter { excluded.insert(mobileAdapter.lastPathComponent) }
            if fm.fileExists(atPath: originals.path) { try mirror(originals, mods, exceptions: excluded) }
            if let mobileAdapter {
                try fm.copyItem(at: mobileAdapter, to: mods.appendingPathComponent(mobileAdapter.lastPathComponent))
            }
        }
        if let mobileReader {
            let original = try Data(contentsOf: child("segatools.ini", in: package))
            guard let text = String(data: original, encoding: .utf16) else {
                throw HDDLaunchError.unreadableConfiguration("segatools.ini")
            }
            var settings = SettingsDocument(text: text)
            settings.set(section: "aimeio", key: "path", value: "C:\\AirmaiMobile\\" + mobileReader.lastPathComponent)
            settings.set(section: "aime", key: "enable", value: "1")
            settings.set(section: "aime", key: "aimeGen", value: "0")
            settings.set(section: "aime", key: "felicaGen", value: "0")
            try (Data([0xff, 0xfe]) + (settings.text.data(using: .utf16LittleEndian) ?? Data()))
                .write(to: root.appendingPathComponent("segatools.ini"), options: .atomic)
        }
        if !repairedPlugins.isEmpty {
            let data = package.appendingPathComponent("Sinmai_Data")
            let overlayData = root.appendingPathComponent("Sinmai_Data")
            try mirror(data, overlayData, exceptions: ["Plugins"])
            let plugins = data.appendingPathComponent("Plugins")
            let overlayPlugins = overlayData.appendingPathComponent("Plugins")
            try mirror(plugins, overlayPlugins, exceptions: Set(repairedPlugins.keys))
            for (name, image) in repairedPlugins {
                try image.write(to: overlayPlugins.appendingPathComponent(name), options: .atomic)
            }
        }
        if skipEOS {
            let loader = package.appendingPathComponent("MelonLoader")
            let overlayLoader = root.appendingPathComponent("MelonLoader")
            try mirror(loader, overlayLoader, exceptions: ["Dependencies"])
            let deps = loader.appendingPathComponent("Dependencies")
            let overlayDeps = overlayLoader.appendingPathComponent("Dependencies")
            try mirror(deps, overlayDeps, exceptions: ["CompatibilityLayers"])
            try mirror(deps.appendingPathComponent("CompatibilityLayers"), overlayDeps.appendingPathComponent("CompatibilityLayers"), exceptions: ["EOS.dll"])
        }
        return root
    }

    public struct MobileLaunch: Sendable {
        public let package: String
        public let ioDirectory: URL?
        public let touchEnabled: Bool
        public let readerEnabled: Bool
        public let qrEnabled: Bool
        public let coinEnabled: Bool
        public let needsLegacyFrameGuard: Bool
        public let usesLegacyWineCRT: Bool
        public let repairedLegacyDaemon: Bool
        public let daemonSHA256: String?
        public let omittedDesktopModCount: Int
    }

    public static func prepareMobileLaunch(_ launch: PreparedHDDLaunch, repairAPI: Bool, skipEOS: Bool,
                                           adapter: URL?, touch: Bool, reader: URL?, qrCamera: Bool = false,
                                           omitLegacyDesktopMods: Bool = true,
                                           skipLegacyAquaMaiCommon: Bool = false,
                                           freePlay: Bool = false,
                                           coinBridge: Bool = false,
                                           legacyBootTrace: Bool = false) throws -> MobileLaunch {
        let fm = FileManager.default
        let loader = child("MelonLoader", in: launch.package).appendingPathComponent("net35/MelonLoader.dll")
        let gameAssembly = child("Sinmai_Data", in: launch.package).appendingPathComponent("Managed/Assembly-CSharp.dll")
        let supportsManagedAdapter = adapter != nil && fm.fileExists(atPath: loader.path)
            && fm.fileExists(atPath: gameAssembly.path)
        let supportsTouch = supportsManagedAdapter && touch
        let bridgeCoins = supportsManagedAdapter && coinBridge
        let managed = gameAssembly.deletingLastPathComponent()
        let chime = child("ChimeLib.NET.dll", in: managed)
        let usesChime = fm.fileExists(atPath: chime.path) && (try? Data(contentsOf: gameAssembly, options: .mappedIfSafe)).map { assembly in
            ["ChimeDevice", "GetDecodeStrings"].allSatisfy { assembly.range(of: Data($0.utf8)) != nil }
        } == true
        let supportsQR = supportsManagedAdapter && usesChime && qrCamera
        let supportsReader: Bool
        if !usesChime, reader != nil, let hook = try? Data(contentsOf: child("mai2hook.dll", in: launch.package), options: .mappedIfSafe) {
            supportsReader = ["aime_io_get_api_version", "aime_io_nfc_get_felica_id"].allSatisfy {
                hook.range(of: Data($0.utf8)) != nil
            }
        } else { supportsReader = false }
        let needsLegacyDrive = usesLegacyCabinetPaths(launch.package)
        let coinPassword = bridgeCoins ? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() : nil
        let aquaMaiConfiguration = try sessionAquaMaiConfiguration(
            package: launch.package, freePlay: freePlay, coinPassword: coinPassword,
            skipLegacyCommon: needsLegacyDrive && skipLegacyAquaMaiCommon)
        var desktopMods = needsLegacyDrive && omitLegacyDesktopMods ? legacyDesktopMods(package: launch.package) : []
        let collectBootTrace = needsLegacyDrive && legacyBootTrace && desktopMods.remove("AirmaiBootTrace.dll") != nil
        let pluginRepairs = try legacyRelocations(package: launch.package)
        let daemon = child("amdaemon.exe", in: launch.package)
        let daemonImage = try? Data(contentsOf: daemon, options: .mappedIfSafe)
        let daemonSHA256 = daemonImage.map(digest)
        // A data import must refer to initialized storage of the same ABI.
        // Choose our pinned Wine x64 VC11 pair by actual imports, independently
        // of the chart/game version. This does not patch an unknown executable.
        let needsX64CRT = needsLegacyDrive || daemonImage.map { PEImports($0).contains(symbol: "_wcmdln", library: "msvcr110.dll") } == true
        let legacyDaemonImage: Data?
        if needsLegacyDrive, let daemonImage, let daemonSHA256 {
            legacyDaemonImage = try legacyDaemonRelocations(daemonImage, fingerprint: daemonSHA256)
        } else {
            legacyDaemonImage = nil
        }
        if needsLegacyDrive { try mountLegacyCabinetDrive(launch: launch) }
        guard repairAPI || skipEOS || supportsTouch || supportsReader || supportsQR || bridgeCoins || aquaMaiConfiguration != nil || !pluginRepairs.isEmpty || legacyDaemonImage != nil || !desktopMods.isEmpty || collectBootTrace else {
            return MobileLaunch(package: launch.windowsPackage, ioDirectory: nil, touchEnabled: false, readerEnabled: false, qrEnabled: false,
                                coinEnabled: false,
                                needsLegacyFrameGuard: needsLegacyDrive, usesLegacyWineCRT: needsX64CRT,
                                repairedLegacyDaemon: false, daemonSHA256: daemonSHA256, omittedDesktopModCount: 0)
        }
        func mount(_ destination: URL, at path: URL) throws {
            if (try? fm.destinationOfSymbolicLink(atPath: path.path)) != nil { try fm.removeItem(at: path) }
            else if fm.fileExists(atPath: path.path) { throw HDDLaunchError.unsafePath }
            try fm.createSymbolicLink(at: path, withDestinationURL: destination)
        }
        let drive = launch.prefix.appendingPathComponent("drive_c")
        let desktopTraceMount = drive.appendingPathComponent("AirmaiDX/Package")
        if collectBootTrace {
            let diagnostics = launch.session.appendingPathComponent("LegacyBootTrace", isDirectory: true)
            try fm.createDirectory(at: diagnostics, withIntermediateDirectories: false)
            try mount(diagnostics, at: desktopTraceMount)
        } else if let target = try? fm.destinationOfSymbolicLink(atPath: desktopTraceMount.path),
                  target.hasPrefix(launch.prefix.deletingLastPathComponent().appendingPathComponent("Sessions").path + "/"),
                  target.hasSuffix("/LegacyBootTrace") {
            try fm.removeItem(at: desktopTraceMount)
        }
        let io = launch.session.appendingPathComponent("MobileIO", isDirectory: true)
        if supportsTouch || supportsReader || supportsQR || bridgeCoins {
            try fm.createDirectory(at: io, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            if supportsReader, let reader {
                try fm.copyItem(at: reader, to: io.appendingPathComponent(reader.lastPathComponent))
            }
            if let coinPassword {
                try Data(coinPassword.utf8).write(to: io.appendingPathComponent("coin-password"), options: .atomic)
            }
            try mount(io, at: drive.appendingPathComponent("AirmaiMobile"))
        }
        let overlay = try prepare(package: launch.package, session: launch.session,
                                  repairAPI: repairAPI, skipEOS: skipEOS,
                                  mobileAdapter: supportsTouch || supportsReader || supportsQR || bridgeCoins ? adapter : nil,
                                  mobileReader: supportsReader ? reader : nil,
                                  aquaMaiConfiguration: aquaMaiConfiguration,
                                  legacyPluginRepairs: pluginRepairs, legacyDaemonImage: legacyDaemonImage,
                                  omittedDesktopMods: desktopMods)
        try mount(overlay, at: drive.appendingPathComponent("AirmaiDX/Game"))
        return MobileLaunch(package: "C:\\AirmaiDX\\Game", ioDirectory: supportsTouch || supportsReader || supportsQR || bridgeCoins ? io : nil,
                            touchEnabled: supportsTouch, readerEnabled: supportsReader, qrEnabled: supportsQR,
                            coinEnabled: bridgeCoins,
                            needsLegacyFrameGuard: needsLegacyDrive, usesLegacyWineCRT: needsX64CRT,
                            repairedLegacyDaemon: legacyDaemonImage != nil, daemonSHA256: daemonSHA256,
                            omittedDesktopModCount: desktopMods.count)
    }

    private static func usesLegacyCabinetPaths(_ package: URL) -> Bool {
        let assembly = package.appendingPathComponent("Sinmai_Data/Managed/Assembly-CSharp.dll")
        guard let image = try? Data(contentsOf: assembly, options: .mappedIfSafe) else { return false }
        return digest(image) == "a6000f8cb59629c6b4827796397b9efece900b8f6a3a61ca36dc0f4af5ee95a0"
    }

    private static func legacyDesktopMods(package: URL) -> Set<String> {
        // Match binaries from the desktop trials, not filenames supplied by arbitrary HDDs.
        let desktopProfiles = [
            "AirmaiBootTrace.dll": "db75acbcb1ef3e4f0481cadb84606baf49392b7665336a72333c7ca7964c2d3d",
            "AirmaiDisplayBridge.dll": "07d18af12fc4e97477068a5fad90578f3f986f6a416d6bb017ae698e38db3c3a",
            "AirmaiDisplayTrace.dll": "75aeb90ccbe87a4b1dec8ab44e5d0cfb1a3fb326781cacb16f5e3f7371e94600",
            "AirmaiMouseInput.dll": "33e62395444d55db6f966625772f409792563230fe4765da3905d781e81d823a",
        ]
        let mods = child("Mods", in: package)
        return Set(desktopProfiles.compactMap { name, fingerprint in
            let url = child(name, in: mods)
            guard let image = try? Data(contentsOf: url, options: .mappedIfSafe), digest(image) == fingerprint else { return nil }
            return name
        })
    }

    private static func mountLegacyCabinetDrive(launch: PreparedHDDLaunch) throws {
        let fm = FileManager.default
        let drive = launch.prefix.appendingPathComponent("drive_y", isDirectory: true)
        let cabinet = drive.appendingPathComponent("SDEZ", isDirectory: true)
        for name in ["Errorlog", "FaceIconCapture", "UploadData"] {
            try fm.createDirectory(at: cabinet.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let dosdevices = launch.prefix.appendingPathComponent("dosdevices", isDirectory: true)
        try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
        func link(_ url: URL, to path: String) throws {
            if let previous = try? fm.destinationOfSymbolicLink(atPath: url.path) {
                if previous == path { return }
                try fm.removeItem(at: url)
            } else if fm.fileExists(atPath: url.path) {
                throw HDDLaunchError.unsafePath
            }
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: path)
        }
        for name in ["bin", "firm"] {
            let source = child(name, in: launch.package)
            var directory: ObjCBool = false
            if fm.fileExists(atPath: source.path, isDirectory: &directory), directory.boolValue {
                try link(cabinet.appendingPathComponent(name), to: source.path)
            } else {
                try fm.createDirectory(at: cabinet.appendingPathComponent(name), withIntermediateDirectories: true)
            }
        }
        try link(dosdevices.appendingPathComponent("y:"), to: "../drive_y")
    }

    private static func sessionAquaMaiConfiguration(package: URL, freePlay: Bool,
                                                     coinPassword: String?,
                                                     skipLegacyCommon: Bool) throws -> String? {
        let module = child("AquaMai.dll", in: child("Mods", in: package))
        let legacyModule = (try? Data(contentsOf: module, options: .mappedIfSafe)).map {
            digest($0) == "7d447c328852f68a1dd1784ec6eba6c46f5a84fd9f0d933e2f9435e6aac9c87c"
        } == true
        guard FileManager.default.fileExists(atPath: module.path) else { return nil }
        let source = child("AquaMai.toml", in: package)
        var document: SettingsDocument
        if FileManager.default.fileExists(atPath: source.path) {
            let bytes = try Data(contentsOf: source)
            guard let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .utf16) else {
                throw HDDLaunchError.unreadableConfiguration("AquaMai.toml")
            }
            document = SettingsDocument(text: text, isTOML: true)
        } else {
            document = SettingsDocument(text: "", isTOML: true)
        }
        if freePlay {
            // A live TOML key below a commented heading belongs to the preceding
            // table, so activate the exact section before writing IsFreePlay.
            document.enableTOMLSection("GameSettings.CreditConfig")
            document.set(section: "GameSettings.CreditConfig", key: "IsFreePlay", value: "true")
        }
        if let coinPassword {
            document.enableTOMLSection("GameSystem.VirtualCoin")
            document.set(section: "GameSystem.VirtualCoin", key: "CoinKey", value: #""None""#)
            document.set(section: "GameSystem.VirtualCoin", key: "IsUseRemote", value: "true")
            document.set(section: "GameSystem.VirtualCoin", key: "Port", value: "7654")
            document.set(section: "GameSystem.VirtualCoin", key: "Password", value: "\"\(coinPassword)\"")
        }
        if skipLegacyCommon && legacyModule {
            // This AquaMai build stalls applying Fix.Common on the older game assembly.
            document.enableTOMLSection("Fix.Common")
            document.set(section: "Fix.Common", key: "Disabled", value: "true")
        }
        return document.text
    }

    private static func child(_ name: String, in folder: URL) -> URL {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
            ?? folder.appendingPathComponent(name)
    }

    private struct ImageRelocations {
        let digest: String
        let base: UInt64
        let imageSize: UInt32
        let referenceLimit: UInt64
        let counts: [String: Int]
        var resetCapturedGuard = false
    }

    private static func legacyRelocations(package: URL) throws -> [String: Data] {
        let profiles = [
            "amdaemon_api.dll": ImageRelocations(
                digest: "50a3ab6721bc344d5266d457aafc6ff6098fc42911bf2f983d1499ec6a7c350a",
                base: 0x180000000, imageSize: 0x347000, referenceLimit: 0x180347000,
                counts: [".rdata": 5554, ".data": 1198]),
            "Cake.dll": ImageRelocations(
                digest: "91412abf7860c4014482382340ea3c0797e303b71c185d1c34edbed7920c3bdb",
                base: 0x1a0000000, imageSize: 0x10b000, referenceLimit: 0x1a010b000,
                counts: [".rdata": 5321, ".data": 432, "_RDATA": 228])
        ]
        let plugins = package.appendingPathComponent("Sinmai_Data/Plugins")
        var repaired: [String: Data] = [:]
        for (name, profile) in profiles {
            let file = child(name, in: plugins)
            if let image = try? Data(contentsOf: file, options: .mappedIfSafe),
               digest(image) == profile.digest {
                repaired[name] = try reconstructRelocations(image, profile: profile)
            }
        }
        return repaired
    }

    private static func legacyDaemonRelocations(_ image: Data, fingerprint: String) throws -> Data? {
        // This daemon was copied with its base relocation directory absent. On the
        // mobile Wine layout it maps outside its preferred base; a function
        // pointer at RVA 0x5b2908 still targets 0x1402c5f3c and stops self-check.
        let profile = ImageRelocations(
            digest: "96acd85271ac25a4ef464c5a548ba5ff10a3ba9e567b9e1ad051b77238434baf",
            base: 0x140000000, imageSize: 0xba8000, referenceLimit: 0x140ba8000,
            counts: [".rdata": 15110, ".data": 3040])
        guard fingerprint == profile.digest else { return nil }
        return try reconstructRelocations(image, profile: profile)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // These counts and sections were verified against exact source bytes.
    // The scanner does not infer relocations for unknown binaries.
    static func reconstructKnownAPIRelocations(_ original: Data) throws -> Data {
        let profile = ImageRelocations(
            digest: "b9075a825c70386657d78c5a2d91d2a5913288df7071924bf9ab1fabe24a24bc",
            base: 0x180000000, imageSize: 0x300000, referenceLimit: 0x1802a5000,
            counts: [".rdata": 5038, ".data": 1098], resetCapturedGuard: true)
        guard digest(original) == profile.digest else {
            throw HDDLaunchError.unreadableConfiguration(String(localized: "amdaemon_api.dll：实验修复仅适用于已核验版本"))
        }
        return try reconstructRelocations(original, profile: profile)
    }

    private static func reconstructRelocations(_ original: Data, profile: ImageRelocations) throws -> Data {
        var bytes = [UInt8](original)
        func u16(_ p: Int) -> UInt16 { UInt16(bytes[p]) | UInt16(bytes[p+1]) << 8 }
        func u32(_ p: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[p+$1]) << ($1*8) } }
        func u64(_ p: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(bytes[p+$1]) << ($1*8) } }
        func put(_ p: Int, _ value: UInt64, _ size: Int) {
            for i in 0..<size { bytes[p+i] = UInt8(truncatingIfNeeded: value >> (i*8)) }
        }
        let pe = Int(u32(60)), optional = pe + 24
        let count = Int(u16(pe+6)), sections = optional + Int(u16(pe+20))
        guard u16(pe+4) == 0x8664, u64(optional+24) == profile.base,
              u32(optional+56) == profile.imageSize, u32(optional+112+5*8) == 0,
              u32(optional+32) == 4096, u32(optional+36) == 512,
              sections+(count+1)*40 <= Int(u32(optional+60)) else { throw HDDLaunchError.unsafePath }
        var references: [UInt32] = []
        var capturedQueueGuard: Int?
        for i in 0..<count {
            let s = sections+i*40
            let name = String(bytes: bytes[s..<s+8].prefix(while: { $0 != 0 }), encoding: .ascii) ?? ""
            guard let expectedCount = profile.counts[name] else { continue }
            let rva = u32(s+12), raw = Int(u32(s+20))
            let rawSize = Int(min(u32(s+8), u32(s+16)))
            let before = references.count
            for p in stride(from: raw, to: raw+rawSize-7, by: 8) {
                let address = u64(p)
                let lowerBound = profile.base + (profile.resetCapturedGuard ? 4096 : 0)
                if address >= lowerBound && address < profile.referenceLimit {
                    references.append(rva + UInt32(p - raw))
                }
            }
            guard references.count - before == expectedCount else { throw HDDLaunchError.unsafePath }
            if name == ".data", profile.resetCapturedGuard {
                let queue = raw + Int(0x2a3850 - rva), flag = raw + Int(0x2a3878 - rva)
                // The dumped image contains an old process's deque proxy, with
                // its local-static guard already set. The real crash read this
                // exact stale pointer from Core_setExceptionHook_check. Clear
                // only the guard; the existing 0x9e30 constructor zeros the
                // deque and allocates a fresh proxy on its next normal access.
                guard u64(queue) == 0x0e7c3bc0, u64(queue+0x20) == 0, u32(flag) == 1 else {
                    throw HDDLaunchError.unsafePath
                }
                capturedQueueGuard = flag
            }
        }
        guard references.count == profile.counts.values.reduce(0, +) else { throw HDDLaunchError.unsafePath }
        if profile.resetCapturedGuard {
            guard let capturedQueueGuard else { throw HDDLaunchError.unsafePath }
            put(capturedQueueGuard, 0, 4)
        }
        var reloc: [UInt8] = []
        func append(_ value: UInt32, _ size: Int) { for i in 0..<size { reloc.append(UInt8(truncatingIfNeeded: value >> (i*8))) } }
        for (page, values) in Dictionary(grouping: references, by: { $0 & ~UInt32(4095) }).sorted(by: { $0.key < $1.key }) {
            let alignedCount = (values.count+1) & ~1
            append(page, 4); append(UInt32(8+alignedCount*2), 4)
            for rva in values.sorted() { append(0xa000 | (rva & 4095), 2) }
            if values.count != alignedCount { append(0, 2) }
        }
        let raw = (bytes.count+511) & ~511, rawSize = (reloc.count+511) & ~511
        bytes += Array(repeating: 0, count: raw+rawSize-bytes.count)
        bytes.replaceSubrange(raw..<raw+reloc.count, with: reloc)
        let s = sections+count*40
        bytes.replaceSubrange(s..<s+8, with: Array(".amrloc\0".utf8))
        put(s+8, UInt64(reloc.count), 4); put(s+12, UInt64(profile.imageSize), 4)
        put(s+16, UInt64(rawSize), 4); put(s+20, UInt64(raw), 4); put(s+36, 0x42000040, 4)
        put(pe+6, UInt64(count+1), 2)
        put(optional+8, UInt64(u32(optional+8))+UInt64(rawSize), 4)
        put(optional+56, UInt64((Int(profile.imageSize) + reloc.count + 4095) & ~4095), 4)
        put(optional+64, 0, 4)
        put(optional+70, UInt64(u16(optional+70) | 0x40), 2)
        put(optional+112+5*8, UInt64(profile.imageSize), 4); put(optional+116+5*8, UInt64(reloc.count), 4)
        return Data(bytes)
    }
}
