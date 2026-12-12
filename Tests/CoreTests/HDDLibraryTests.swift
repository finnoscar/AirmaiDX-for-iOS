import Foundation
import CryptoKit
import XCTest
@testable import AirmaiDXRuntimeCore

final class HDDLibraryTests: XCTestCase {
    private func fixture(at root: URL, peOffset: Int = 4096) throws -> URL {
        let package = root.appendingPathComponent("HDD/Package")
        try FileManager.default.createDirectory(at: package.appendingPathComponent("Sinmai_Data"), withIntermediateDirectories: true)
        var exe = Data(repeating: 0, count: peOffset + 64)
        exe[0] = 0x4D; exe[1] = 0x5A
        for index in 0..<4 { exe[0x3C + index] = UInt8(truncatingIfNeeded: peOffset >> (index * 8)) }
        exe[peOffset] = 0x50; exe[peOffset + 1] = 0x45
        exe[peOffset + 4] = 0x64; exe[peOffset + 5] = 0x86
        exe[peOffset + 24] = 0x0B; exe[peOffset + 25] = 0x02
        try exe.write(to: package.appendingPathComponent("Sinmai.exe"))
        for name in ["UnityPlayer.dll", "amdaemon.exe", "inject.exe", "mai2hook.dll"] {
            try exe.write(to: package.appendingPathComponent(name))
        }
        for name in ["appdata", "options"] {
            try FileManager.default.createDirectory(at: package.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["config_common.json", "config_server.json", "config_client.json"] {
            try Data("{}".utf8).write(to: package.appendingPathComponent(name))
        }
        for name in ["segatools.ini", "mai2.ini"] { try Data().write(to: package.appendingPathComponent(name)) }
        try Data("\0\0 2019.4.40f1\0".utf8).write(to: package.appendingPathComponent("Sinmai_Data/globalgamemanagers"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("HDD/AMFS"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: root.appendingPathComponent("HDD/AMFS/original.dat"))
        for path in ["Sinmai_Data/Managed/Assembly-CSharp.dll", "Sinmai_Data/Managed/mscorlib.dll",
                     "Sinmai_Data/Resources/unity default resources", "Sinmai_Data/Resources/unity_builtin_extra",
                     "MonoBleedingEdge/EmbedRuntime/mono-2.0-bdwgc.dll", "am_resources/error.japanese.dll"] {
            let file = package.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        return package
    }

    func testQRAdapterIsScopedToChimeAndIndependentOfTouch() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let managed = package.appendingPathComponent("Sinmai_Data/Managed")
        let loader = package.appendingPathComponent("MelonLoader/net35")
        for directory in [managed, loader] { try fs.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Data("ChimeDevice\0GetDecodeStrings".utf8).write(to: managed.appendingPathComponent("Assembly-CSharp.dll"))
        try Data().write(to: loader.appendingPathComponent("MelonLoader.dll"))
        let hook = package.appendingPathComponent("mai2hook.dll")
        var image = try Data(contentsOf: hook)
        image.append(Data("aime_io_get_api_version\0aime_io_nfc_get_felica_id".utf8))
        try image.write(to: hook)
        let daemon = package.appendingPathComponent("amdaemon.exe")
        var daemonImage = try Data(contentsOf: daemon)
        daemonImage.append(0xa5)
        try daemonImage.write(to: daemon)
        let fingerprint = SHA256.hash(data: daemonImage).map { String(format: "%02x", $0) }.joined()
        let chime = managed.appendingPathComponent("ChimeLib.NET.dll")
        let adapter = root.appendingPathComponent("AirmaiMobileInput.dll")
        let reader = root.appendingPathComponent("AirmaiMobileReader.dll")
        for file in [adapter, reader] { try Data().write(to: file) }
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
        func boot(_ deviceCamera: Bool) throws -> HDDDiagnosticOverlay.MobileLaunch {
            let game = try library.importCopy(from: source)
            let launch = try preparation.prepare(id: game.id, configuration: .init())
            return try HDDDiagnosticOverlay.prepareMobileLaunch(launch, repairAPI: false, skipEOS: false,
                adapter: adapter, touch: false, reader: reader, qrCamera: deviceCamera)
        }
        XCTAssertTrue(try boot(true).readerEnabled)
        try Data().write(to: chime)
        let withCamera = try boot(true)
        XCTAssertTrue(withCamera.qrEnabled)
        XCTAssertEqual(withCamera.daemonSHA256, fingerprint)
        XCTAssertFalse(withCamera.readerEnabled)
        XCTAssertFalse(withCamera.touchEnabled)
        XCTAssertNotNil(withCamera.ioDirectory)
        let noCamera = try boot(false)
        XCTAssertEqual(noCamera.daemonSHA256, fingerprint)
        XCTAssertFalse(noCamera.qrEnabled)
        XCTAssertFalse(noCamera.readerEnabled)
    }

    func testImportRejectsSourceTruncationAndKeepsExistingLibrary() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let asset = package.appendingPathComponent("resources.assets.resS")
        try Data(repeating: 1, count: 4096).write(to: asset)
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let previous = try library.importCopy(from: source)
        XCTAssertThrowsError(try library.importCopy(from: source) { progress in
            if progress.copiedBytes == 0 { try? Data([1]).write(to: asset) }
        })
        XCTAssertEqual(try library.entries().map(\.gameID), [previous.id])
    }

    func testImportRejectsMissingMonoAndEmptyManagedAssembly() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let mono = package.appendingPathComponent("MonoBleedingEdge/EmbedRuntime/mono-2.0-bdwgc.dll")
        try fs.removeItem(at: mono)
        XCTAssertThrowsError(try library.importCopy(from: source))
        try Data([1]).write(to: mono)
        try Data().write(to: package.appendingPathComponent("Sinmai_Data/Managed/Assembly-CSharp.dll"))
        XCTAssertThrowsError(try library.importCopy(from: source))
        XCTAssertTrue(try library.entries().isEmpty)
    }

    func testLowMemoryRecoveryUsesEarlierHeadroomAfterGuestExit() {
        var report: [String: Any] = ["stabilityPreset": "compact", "running": false, "frames": UInt64(2800),
                                     "windowsExitCode": "0xC0000005", "exitCode": Int32(1),
                                     "host": ["memoryHeadroomBytes": UInt64(2 << 30), "minimumHeadroomBytes": UInt64(311 << 20)]]
        XCTAssertTrue(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
        report["windowsExitCode"] = "0x00000000"
        report["exitCode"] = Int32(0)
        XCTAssertFalse(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
        report["running"] = true
        XCTAssertTrue(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
        report["frames"] = UInt64(0)
        XCTAssertFalse(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
    }

    func testAddressSpaceRecoveryWithPhysicalMemoryStillAvailable() {
        var report: [String: Any] = ["stabilityPreset": "compact", "running": false, "frames": UInt64(676),
                                     "windowsExitCode": "0xC0000005", "exitCode": Int32(1),
                                     "host": ["minimumHeadroomBytes": UInt64(2_694_081_568)]]
        XCTAssertFalse(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
        report["addressSpaceExhausted"] = true
        XCTAssertTrue(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
        report["windowsExitCode"] = "0x00000000"
        report["exitCode"] = Int32(0)
        XCTAssertFalse(HDDLaunchPreparation.requiresLowerMemoryPreset(report))
    }

    func testLargePEHeaderAndUnityMetadataAreRecognized() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try fixture(at: root)
        let game = try HDDValidator().inspect(root)
        XCTAssertEqual(game.unityVersion, "2019.4.40f1")
    }

    func testManagedImportPreservesSiblingAMFSAndSurvivesContainerRelocation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let originalPackage = try fixture(at: source)
        let libraryRoot = root.appendingPathComponent("Library")
        let library = HDDLibrary(root: libraryRoot)
        let game = try library.importCopy(from: source)
        XCTAssertTrue(library.isManaged(game))
        let copiedPackage = URL(fileURLWithPath: game.packagePath)
        XCTAssertEqual(try Data(contentsOf: copiedPackage.deletingLastPathComponent().appendingPathComponent("AMFS/original.dat")), Data("keep".utf8))
        try Data("changed in copy".utf8).write(to: copiedPackage.appendingPathComponent("UnityPlayer.dll"))
        XCTAssertNoThrow(try HDDValidator.validateX64(at: originalPackage.appendingPathComponent("UnityPlayer.dll")))
        let movedRoot = root.appendingPathComponent("MovedContainer/Library")
        try FileManager.default.createDirectory(at: movedRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: libraryRoot, to: movedRoot)
        let moved = try HDDLibrary(root: movedRoot).resolve(game.id)
        XCTAssertTrue(moved.packagePath.hasPrefix(movedRoot.path + "/"))
        XCTAssertEqual(moved.id, game.id)
    }

    func testLegacyMobileOverlayKeepsOriginalDaemonAndMods() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let package = try fixture(at: root.appendingPathComponent("Source"))
        let mods = package.appendingPathComponent("Mods")
        try fm.createDirectory(at: mods, withIntermediateDirectories: true)
        let desktop = mods.appendingPathComponent("AirmaiDisplayBridge.DLL")
        let userMod = mods.appendingPathComponent("UserMod.dll")
        let adapter = root.appendingPathComponent("AirmaiMobileInput.dll")
        try Data("desktop".utf8).write(to: desktop)
        try Data("user".utf8).write(to: userMod)
        try Data("mobile".utf8).write(to: adapter)
        let daemon = package.appendingPathComponent("amdaemon.exe")
        let originalDaemon = try Data(contentsOf: daemon)
        let repairedDaemon = Data("session daemon".utf8)
        let overlay = try HDDDiagnosticOverlay.prepare(package: package, session: root.appendingPathComponent("Session"),
            repairAPI: false, skipEOS: false, mobileAdapter: adapter,
            legacyDaemonImage: repairedDaemon, omittedDesktopMods: ["AirmaiDisplayBridge.dll"])
        XCTAssertEqual(try Data(contentsOf: overlay.appendingPathComponent("amdaemon.exe")), repairedDaemon)
        XCTAssertEqual(try Data(contentsOf: daemon), originalDaemon)
        let mobileMods = overlay.appendingPathComponent("Mods")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: mobileMods.path)), ["UserMod.dll", "AirmaiMobileInput.dll"])
        XCTAssertEqual(try Data(contentsOf: desktop), Data("desktop".utf8))
        XCTAssertEqual(try Data(contentsOf: mobileMods.appendingPathComponent("UserMod.dll")), Data("user".utf8))
    }

    func testMobileAquaMaiOverlayEnablesFreePlayAndCoinInSessionOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let package = try fixture(at: root.appendingPathComponent("Source"))
        let mods = package.appendingPathComponent("Mods")
        try fm.createDirectory(at: mods, withIntermediateDirectories: true)
        try Data("AquaMai".utf8).write(to: mods.appendingPathComponent("AquaMai.dll"))
        let source = "[GameSettings.CreditConfig]\nDisabled = true\nIsFreePlay = false\n\n#[GameSystem.VirtualCoin]\n#CoinKey = \"Equals\"\n#IsUseRemote = false\n"
        let original = Data(source.utf8)
        try original.write(to: package.appendingPathComponent("AquaMai.toml"))
        let loader = package.appendingPathComponent("MelonLoader/net35")
        try fm.createDirectory(at: loader, withIntermediateDirectories: true)
        try Data().write(to: loader.appendingPathComponent("MelonLoader.dll"))
        let adapter = root.appendingPathComponent("AirmaiMobileInput.dll")
        try Data("mobile".utf8).write(to: adapter)
        try fm.createDirectory(at: root.appendingPathComponent("Session"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Prefix/drive_c/AirmaiDX"), withIntermediateDirectories: true)
        let launch = PreparedHDDLaunch(game: ImportedHDD(name: "Test", packagePath: package.path,
                                                          unityVersion: nil, hasMelonLoader: true,
                                                          hasAquaMai: true, hasSegatools: true),
                                       prefix: root.appendingPathComponent("Prefix"), package: package,
                                       windowsPackage: "C:\\AirmaiDX\\HDD\\Package", session: root.appendingPathComponent("Session"),
                                       network: HDDNetworkProfile(SettingsDocument(text: "")), networkSource: "package")
        let presentation = try HDDDiagnosticOverlay.prepareMobileLaunch(
            launch, repairAPI: false, skipEOS: false, adapter: adapter, touch: false, reader: nil,
            freePlay: true, coinBridge: true)
        XCTAssertTrue(presentation.coinEnabled)
        XCTAssertFalse(presentation.touchEnabled)
        XCTAssertEqual(presentation.ioDirectory, root.appendingPathComponent("Session/MobileIO"))
        XCTAssertEqual(try Data(contentsOf: package.appendingPathComponent("AquaMai.toml")), original)
        let text = try String(contentsOf: root.appendingPathComponent("Session/Game/AquaMai.toml"), encoding: .utf8)
        let document = SettingsDocument(text: text, isTOML: true)
        XCTAssertEqual(document.value(section: "GameSettings.CreditConfig", key: "IsFreePlay"), "true")
        XCTAssertEqual(document.value(section: "GameSettings.CreditConfig", key: "Disabled"), "false")
        XCTAssertEqual(document.value(section: "GameSystem.VirtualCoin", key: "IsUseRemote"), "true")
        XCTAssertEqual(document.value(section: "GameSystem.VirtualCoin", key: "CoinKey"), "None")
        // SettingsDocument strips quotes when reading. Verify the serialized TOML too.
        XCTAssertTrue(text.split(whereSeparator: { $0.isNewline }).contains(#"CoinKey = "None""#))
        XCTAssertEqual(document.value(section: "GameSystem.VirtualCoin", key: "Password").count, 32)
        let password = try String(contentsOf: root.appendingPathComponent("Session/MobileIO/coin-password"), encoding: .utf8)
        XCTAssertEqual(password.count, 32)
        XCTAssertEqual(document.value(section: "GameSystem.VirtualCoin", key: "Password"), password)
    }

    func testFreePlaySettingMigratesForExistingPreferences() throws {
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AirmaiConfiguration())) as! [String: Any]
        var compatibility = old["compatibility"] as! [String: Any]
        compatibility.removeValue(forKey: "freePlay")
        old["compatibility"] = compatibility
        let decoded = try JSONDecoder().decode(AirmaiConfiguration.self,
            from: JSONSerialization.data(withJSONObject: old))
        XCTAssertTrue(decoded.compatibility.freePlay)
    }

    func testLibraryListsOlderCopiesAndDeletionLeavesOriginalAndOtherGame() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let original = try fixture(at: root.appendingPathComponent("Source"))
        let library = HDDLibrary(root: root.appendingPathComponent("AirmaiDX/Library"))
        XCTAssertTrue(try library.entries().isEmpty)
        let source = root.appendingPathComponent("Source")
        let first = try library.importCopy(from: source)
        let second = try library.importCopy(from: source)
        let generated = ["Runtime", "Configuration"].map {
            root.appendingPathComponent("AirmaiDX/\($0)/\(first.id.uuidString)")
        }
        for directory in generated { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let entries = try library.entries()
        XCTAssertEqual(Set(entries.compactMap(\.gameID)), [first.id, second.id])
        XCTAssertTrue(entries.allSatisfy { ($0.byteCount ?? 0) > 0 })
        try library.removeCopy(first.id.uuidString)
        XCTAssertEqual(try library.entries().compactMap(\.gameID), [second.id])
        XCTAssertThrowsError(try library.resolve(first.id))
        XCTAssertEqual(try library.resolve(second.id).id, second.id)
        XCTAssertTrue(fm.fileExists(atPath: original.appendingPathComponent("Sinmai.exe").path))
        XCTAssertTrue(generated.allSatisfy { !fm.fileExists(atPath: $0.path) })
    }

    func testLibraryCanRemoveIncompleteImportWithoutFollowingExternalLinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let original = try fixture(at: root.appendingPathComponent("Source"))
        let library = HDDLibrary(root: root.appendingPathComponent("AirmaiDX/Library"))
        let stage = ".import-\(UUID().uuidString)"
        let directory = library.root.appendingPathComponent(stage)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: directory.appendingPathComponent("external"), withDestinationURL: original)
        let link = UUID().uuidString
        try fm.createSymbolicLink(at: library.root.appendingPathComponent(link), withDestinationURL: original)
        let entries = try library.entries()
        XCTAssertEqual(entries.map(\.id), [stage])
        XCTAssertFalse(try XCTUnwrap(entries.first).canSelect)
        XCTAssertThrowsError(try library.removeCopy(link))
        XCTAssertThrowsError(try library.removeCopy("../../Source"))
        try library.removeCopy(stage)
        XCTAssertTrue(try library.entries().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: original.appendingPathComponent("Sinmai.exe").path))
    }

    func testManagedImportCopiesLockedUnityAssemblyAsWritableData() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Source")
        let relativePath = "Sinmai_Data/Managed/Assembly-CSharp.dll"
        let package = try fixture(at: source)
        let original = package.appendingPathComponent(relativePath)
        defer {
            try? fm.setAttributes([.immutable: false], ofItemAtPath: original.path)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data([0x4d, 0x5a, 0x00, 0xff])
        try contents.write(to: original)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: original.path)

        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let game = try library.importCopy(from: source)
        let copy = URL(fileURLWithPath: game.packagePath).appendingPathComponent(relativePath)
        let copiedAttributes = try fm.attributesOfItem(atPath: copy.path)
        XCTAssertEqual(copiedAttributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(copiedAttributes[.immutable] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: copy), contents)
        try Data("updated".utf8).write(to: copy)

        let originalAttributes = try fm.attributesOfItem(atPath: original.path)
        XCTAssertEqual(originalAttributes[.posixPermissions] as? Int, 0o444)
        XCTAssertEqual(originalAttributes[.immutable] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: original), contents)
    }

    func testExternalSymlinkDoesNotGetCopiedOrCommitted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("outside"), withDestinationURL: root.deletingLastPathComponent())
        let libraryRoot = root.appendingPathComponent("Library")
        XCTAssertThrowsError(try HDDLibrary(root: libraryRoot).importCopy(from: source))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: libraryRoot.path), [])
    }

    func testAmbiguousPackagesRequireASelection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try fixture(at: root.appendingPathComponent("A"))
        _ = try fixture(at: root.appendingPathComponent("B"))
        XCTAssertThrowsError(try HDDValidator().inspect(root)) { error in
            XCTAssertEqual(error as? HDDValidationError, .ambiguousPackages)
        }
    }

    func testLaunchMapsExistingVFSAndPreservesOriginalImport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let original = "[vfs]\namfs=../AMFS\nappdata=appdata\noption=options\n[io4]\nenable=0\n"
        try Data(original.utf8).write(to: package.appendingPathComponent("segatools.ini"))
        try Data("[AM]\nDummyTouchPanel=0\n".utf8).write(to: package.appendingPathComponent("mai2.ini"))
        for name in ["config_common.json", "config_client.json", "config_server.json"] {
            try Data("{\"usb_io\":{\"enable\":true,\"node\":[{\"id\":0}]}}".utf8).write(to: package.appendingPathComponent(name))
        }
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let imported = try library.importCopy(from: source)
        let launch = try HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
            .prepare(id: imported.id, configuration: AirmaiConfiguration())
        XCTAssertEqual(launch.windowsPackage, "C:\\AirmaiDX\\HDD\\HDD\\Package")
        let text = try String(contentsOf: launch.package.appendingPathComponent("segatools.ini"), encoding: .utf16)
        let document = SettingsDocument(text: text)
        XCTAssertEqual(document.value(section: "vfs", key: "amfs"), "C:\\AirmaiDX\\HDD\\HDD\\AMFS")
        XCTAssertEqual(document.value(section: "io4", key: "enable"), "1")
        XCTAssertEqual(try String(contentsOf: package.appendingPathComponent("segatools.ini"), encoding: .utf8), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: launch.session.appendingPathComponent("segatools.ini.before").path))
        let link = launch.prefix.appendingPathComponent("drive_c/AirmaiDX/HDD")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), library.root.appendingPathComponent(imported.id.uuidString).appendingPathComponent("HDD").path)
        // Preparing a later session repairs its mapping and keeps absolute
        // Windows VFS paths stable instead of appending another prefix.
        let again = try HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
            .prepare(id: imported.id, configuration: AirmaiConfiguration())
        XCTAssertEqual(again.windowsPackage, launch.windowsPackage)
    }

    func testCustomVFSPathsAreCaseInsensitiveAndSurviveRepeatedLaunches() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let nested = source.appendingPathComponent("HDD/Shared Resources")
        for name in ["Firmware Data", "Writable Data", "Extra Songs"] {
            try fm.createDirectory(at: nested.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let ini = #"""
        [vfs]
        amfs="..\shared resources\firmware data"
        appdata=..\SHARED RESOURCES\WRITABLE DATA
        option=../shared resources/extra songs
        """#
        try Data(ini.utf8).write(to: package.appendingPathComponent("segatools.ini"))
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let game = try library.importCopy(from: source)
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
        let expectedRoot = #"C:\AirmaiDX\HDD\HDD\Shared Resources\"#
        for _ in 0..<2 {
            let launch = try preparation.prepare(id: game.id, configuration: AirmaiConfiguration())
            let saved = try String(contentsOf: launch.package.appendingPathComponent("segatools.ini"), encoding: .utf16)
            let settings = SettingsDocument(text: saved)
            XCTAssertEqual(settings.value(section: "vfs", key: "amfs"), expectedRoot + "Firmware Data")
            XCTAssertEqual(settings.value(section: "vfs", key: "appdata"), expectedRoot + "Writable Data")
            XCTAssertEqual(settings.value(section: "vfs", key: "option"), expectedRoot + "Extra Songs")
        }
    }

    func testImportRejectsMissingUnityDataBeforeCopying() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let package = try fixture(at: root.appendingPathComponent("Source"))
        try fm.removeItem(at: package.appendingPathComponent("Sinmai_Data"))
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        XCTAssertThrowsError(try library.importCopy(from: package.deletingLastPathComponent())) { error in
            guard case HDDLaunchError.missingFile("Sinmai_Data") = error else {
                return XCTFail("Expected the missing Unity data folder, got \(error)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: library.root.path))
    }

    func testSwitchingHDDsKeepsTheirOwnKeyChipsOnTheSameService() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let original = package.appendingPathComponent("segatools.ini")
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let runtime = root.appendingPathComponent("Runtime")
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: runtime)
        let firstID = "A123-10000000001", secondID = "A123-10000000002"
        func settings(_ id: String, enabled: Int = 1) -> String {
            "[DNS]\nDefault=play.example.net\nAimeDB=aime.example.net\n[KeyChip]\nGameID=SDEZ\nID=\(id)\nenable=\(enabled)\n"
        }
        func prepare(_ game: UUID, _ configuration: AirmaiConfiguration = .init()) throws -> (PreparedHDDLaunch, SettingsDocument) {
            let launch = try preparation.prepare(id: game, configuration: configuration)
            let text = try String(contentsOf: launch.package.appendingPathComponent("segatools.ini"), encoding: .utf16)
            return (launch, SettingsDocument(text: text))
        }
        try settings(firstID).write(to: original, atomically: true, encoding: .utf8)
        let first = try library.importCopy(from: source)
        try settings(secondID).write(to: original, atomically: true, encoding: .utf8)
        let second = try library.importCopy(from: source)

        // A registry saved by the old version must never replace a newly imported ID.
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        let legacy = [["gameHost": "play.example.net", "aimeHost": "aime.example.net", "gameCode": "SDEZ", "keychip": firstID]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: runtime.appendingPathComponent("verified-network-profiles.json"))
        for (game, id) in [(first, firstID), (second, secondID), (first, firstID), (second, secondID)] {
            let (launch, doc) = try prepare(game.id)
            XCTAssertEqual(launch.networkSource, "package")
            XCTAssertEqual(doc.value(section: "keychip", key: "id"), id)
        }

        // Turning off a manual override restores both the original route and machine ID.
        var manual = AirmaiConfiguration()
        manual.network.enabled = true
        manual.network.defaultHost = "manual.example.net"
        manual.network.aimeDBHost = "card.manual.example.net"
        manual.network.keychipID = firstID
        XCTAssertEqual(try prepare(second.id, manual).0.networkSource, "manual")
        let (launch, doc) = try prepare(second.id)
        XCTAssertEqual(launch.network.gameHost, "play.example.net")
        XCTAssertEqual(doc.value(section: "keychip", key: "id"), secondID)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), settings(secondID))
    }

    func testRecoversLegacyOverwrittenKeyChipFromThisHDDsOwnBackup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let original = "[DNS]\nDefault=play.example.net\n[Keychip]\nID=A123-10000000002\nenable=0\n"
        try original.write(to: package.appendingPathComponent("segatools.ini"), atomically: true, encoding: .utf8)
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let game = try library.importCopy(from: source)
        try fm.removeItem(at: library.root.appendingPathComponent(game.id.uuidString).appendingPathComponent(HDDLibrary.importedSegatoolsName))
        let runtime = root.appendingPathComponent("Runtime")
        let session = runtime.appendingPathComponent(game.id.uuidString).appendingPathComponent("Sessions").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        try original.write(to: session.appendingPathComponent("segatools.ini.before"), atomically: true, encoding: .utf8)
        let managed = URL(fileURLWithPath: game.packagePath).appendingPathComponent("segatools.ini")
        let contaminated = "[DNS]\nDefault=wrong.example.net\nStartup=wrong.example.net\n[KeyChip]\nID=A123-10000000001\nenable=1\n[gfx]\nwindowed=1\n"
        try contaminated.write(to: managed, atomically: true, encoding: .utf8)
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: runtime)
        XCTAssertEqual(preparation.importedSegatools(for: game.id), original)
        let launch = try preparation.prepare(id: game.id, configuration: .init())
        let doc = SettingsDocument(text: try String(contentsOf: managed, encoding: .utf16))
        XCTAssertEqual(launch.network.gameHost, "play.example.net")
        XCTAssertFalse(launch.network.hasMachineID)
        XCTAssertEqual(doc.value(section: "keychip", key: "id"), "A123-10000000002")
        XCTAssertEqual(doc.value(section: "keychip", key: "enable"), "0")
        XCTAssertEqual(doc.value(section: "gfx", key: "windowed"), "1")
        XCTAssertEqual(preparation.importedSegatools(for: game.id), original)
    }

    func testManualNetworkProfileReplacesPinnedStartupRoute() {
        var document = SettingsDocument(text: "[DNS]\nDefault=old.example.net\nStartup=boot.old.example.net\nAimeDB=card.old.example.net\n[Keychip]\nenable=0\nID=old\n")
        var network = NetworkSettings()
        network.enabled = true
        network.defaultHost = "GAME.EXAMPLE.NET."
        network.aimeDBHost = "aime.example.net"
        network.keychipID = "A123-10000000001"
        XCTAssertEqual(HDDNetworkProfile.apply(network, to: &document), "manual")
        let profile = HDDNetworkProfile(document)
        XCTAssertEqual(profile.gameHost, "game.example.net")
        XCTAssertEqual(profile.aimeHost, "aime.example.net")
        XCTAssertTrue(profile.hasMachineID)
    }

    func testLaunchAndManualServerSwitchUseFirstWindowsINIEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let ini = package.appendingPathComponent("segatools.ini")
        let original = """
        [ DNS ]
        Default=play.example.net
        ;[Disabled]
        AimeDB=card.example.net
        aimEDB=stale.example.net
        [dns]
        AimeDB=other.example.net
        [KeyChip]
        Enable=0
        Enable=1
        ID=A123-10000000001
        ID=A123-10000000002
        """
        try original.write(to: ini, atomically: true, encoding: .utf8)
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        let game = try library.importCopy(from: source)
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
        func prepare(_ configuration: AirmaiConfiguration) throws -> (HDDNetworkProfile, String) {
            let launch = try preparation.prepare(id: game.id, configuration: configuration)
            let path = launch.package.appendingPathComponent("segatools.ini")
            return (launch.network, try String(contentsOf: path, encoding: .utf16))
        }

        let (automatic, _) = try prepare(.init())
        XCTAssertEqual(automatic.gameHost, "play.example.net")
        XCTAssertEqual(automatic.aimeHost, "card.example.net")
        XCTAssertFalse(automatic.hasMachineID)

        var manual = AirmaiConfiguration()
        manual.network.enabled = true
        manual.network.defaultHost = "play.manual.example.net"
        manual.network.aimeDBHost = "card.manual.example.net"
        manual.network.keychipID = "A123-10000000003"
        let (applied, effectiveINI) = try prepare(manual)
        XCTAssertEqual(applied.gameHost, "play.manual.example.net")
        XCTAssertEqual(applied.aimeHost, "card.manual.example.net")
        XCTAssertEqual(applied.maskedMachineID, "••••0003")
        XCTAssertTrue(effectiveINI.contains("AimeDB = card.manual.example.net\naimEDB=stale.example.net"))

        let (restored, _) = try prepare(.init())
        XCTAssertEqual(restored.gameHost, "play.example.net")
        XCTAssertEqual(restored.aimeHost, "card.example.net")
        XCTAssertFalse(restored.hasMachineID)
        XCTAssertEqual(try String(contentsOf: ini, encoding: .utf8), original)
    }

    func testNetworkRestoreKeepsTheDifferenceBetweenMissingAndBlankEndpoints() {
        let imported = "[DNS]\nDefault=play.example.net\nAimeDB=\n"
        let managed = "[DNS]\nDefault=manual.example.net\nStartup=old.example.net\nStartup=stale.example.net\nAimeDB=old.example.net\n"
        let restored = HDDNetworkProfile.restoringImportedSettings(in: managed, from: imported)
        let profile = HDDNetworkProfile(SettingsDocument(text: restored))
        XCTAssertEqual(profile.gameHost, "play.example.net")
        XCTAssertTrue(profile.aimeHost.isEmpty)
    }

    func testLaunchGuideCanSupplyOnlyTheKeyChipWithoutReplacingHDDServers() throws {
        let text = "[DNS]\nDefault=default.example.net\nStartup=boot.example.net\nAimeDB=card.example.net\n"
        var document = SettingsDocument(text: text)
        let profile = HDDNetworkProfile(document)
        var other = NetworkSettings()
        other.keychipID = "A123-10000000001" // Previously entered, but not active for this HDD.
        var draft = try XCTUnwrap(profile.launchSetup(for: other))
        XCTAssertEqual(draft.keychipID, "")
        XCTAssertEqual(draft.useHDDServerAddresses, true)
        XCTAssertTrue(profile.canLaunchWithCurrentSettings(other))
        draft.keychipID = "A123-10000000002"
        XCTAssertNoThrow(try draft.validateManualFields())
        XCTAssertEqual(HDDNetworkProfile.apply(draft, to: &document), "manual")
        XCTAssertEqual(document.value(section: "dns", key: "default"), "default.example.net")
        XCTAssertEqual(document.value(section: "dns", key: "startup"), "boot.example.net")
        XCTAssertEqual(document.value(section: "dns", key: "aimeDB"), "card.example.net")
        XCTAssertNil(HDDNetworkProfile(document).launchSetup(for: .init()))
        XCTAssertNotNil(HDDNetworkProfile(SettingsDocument(text: "")).launchSetup(for: draft))
    }

    func testImportRejectsBrokenStartupConfigAndCanCreateASeparateOptionsDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let package = try fixture(at: source)
        let configs = package.appendingPathComponent("config_server.json")
        let library = HDDLibrary(root: root.appendingPathComponent("Library"))
        try Data("{broken".utf8).write(to: configs)
        XCTAssertThrowsError(try library.importCopy(from: source)) { error in
            guard case HDDLaunchError.unreadableConfiguration("config_server.json") = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.root.path))
        try Data("{}".utf8).write(to: configs)
        let options = package.appendingPathComponent("options")
        try FileManager.default.removeItem(at: options)
        let amfs = package.deletingLastPathComponent().appendingPathComponent("AMFS")
        let stagedAMFS = package.deletingLastPathComponent().appendingPathComponent("amfs-temp")
        try FileManager.default.moveItem(at: amfs, to: stagedAMFS)
        XCTAssertThrowsError(try library.importCopy(from: source)) { error in
            guard case HDDLaunchError.missingFile("vfs.amfs") = error else { return XCTFail("\(error)") }
        }
        try FileManager.default.moveItem(at: stagedAMFS, to: amfs)
        let game = try library.importCopy(from: source)
        let preparation = HDDLaunchPreparation(library: library, runtimeRoot: root.appendingPathComponent("Runtime"))
        let launch = try preparation.prepare(id: game.id, configuration: AirmaiConfiguration())
        let text = try String(contentsOf: launch.package.appendingPathComponent("segatools.ini"), encoding: .utf16)
        XCTAssertEqual(SettingsDocument(text: text).value(section: "vfs", key: "option"), "C:\\AirmaiDX\\Writable\\options")
        XCTAssertFalse(FileManager.default.fileExists(atPath: options.path))
        let link = launch.prefix.appendingPathComponent("drive_c/AirmaiDX/Session")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), launch.session.path)
    }

}
