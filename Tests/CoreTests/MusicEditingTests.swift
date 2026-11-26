import Foundation
import XCTest
@testable import AirmaiDXRuntimeCore

final class MusicEditingTests: XCTestCase {
    private let ma2 = "VERSION\t0.00.00\t1.04.00\nRESOLUTION\t384\nBPM_DEF\t120\nTAP\t0\t0\t0\nT_NUM_ALL\t1\n"
    private var fixture: String { """
    <?xml version="1.0" encoding="utf-8"?>
    <MusicData><name><id>12345</id><str>Song &amp; Test</str></name><artistName><str /></artistName>
    <genreName><id>1</id><str>Original</str></genreName><AddVersion><id>2</id><str>Version</str></AddVersion>
    <!-- opaque comment --><customField attr="a &gt; b"><![CDATA[x<y]]></customField><bpm>120</bpm>
    <notesData><Notes><level>12</level><levelDecimal>0</levelDecimal><musicLevelID>17</musicLevelID>
    <notesDesigner><str>Designer</str></notesDesigner><file><path>test.ma2</path></file><isEnable>true</isEnable><maxNotes>1</maxNotes>
    </Notes></notesData></MusicData>
    """ }
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }; return root
    }
    private func song(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("Package/option/A001/music/music012345/Music.xml")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(fixture.utf8).write(to: url)
        try Data(ma2.utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("test.ma2"))
        return url
    }

    func testPortableXMLPatchesOnlyChangedLeavesIncludingSelfClosingAndEscapes() throws {
        let root = try temporary(), url = try song(root)
        var item = try MusicLibrary.read(url)
        XCTAssertEqual(item.title, "Song & Test")
        XCTAssertEqual(try MusicLibrary.editedXML(item: item), Data(fixture.utf8))
        item.title = "<&>🎵"; item.artist = "Artist"; item.charts[0].level = "12.8"
        let data = try MusicLibrary.editedXML(item: item)
        let raw = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(raw.contains("<!-- opaque comment --><customField attr=\"a &gt; b\"><![CDATA[x<y]]></customField>"))
        XCTAssertTrue(raw.contains("<musicLevelID>18</musicLevelID>"))
        let result = try MusicLibrary.read(url, data: data)
        XCTAssertEqual(result.title, "<&>🎵"); XCTAssertEqual(result.artist, "Artist")
    }

    func testLegacyMA2AcceptsEquivalentMeasureBoundaryEncoding() throws {
        let source = "VERSION\t0.00.00\t1.03.00\nRESOLUTION\t384\nBPM_DEF\t120\nSTR\t0\t384\t5\nSCR\t0\t384\t5\t96\t192\t1\nT_NUM_ALL\t2\n"
        let boundary = try MA2Chart(text: source)
        let normalized = try MA2Chart(text: source.replacingOccurrences(of: "\t0\t384\t", with: "\t1\t0\t"))
        try boundary.validateForImport()
        XCTAssertTrue(boundary.warnings.isEmpty)
        XCTAssertEqual(boundary.notes.first?.seconds, normalized.notes.first?.seconds)
        XCTAssertEqual(boundary.slides.first?.end, normalized.slides.first?.end)
    }

    func testDTDPathTraversalAndSymlinkAreRejected() throws {
        let root = try temporary(), url = try song(root)
        XCTAssertThrowsError(try MusicLibrary.read(url, data: Data("<!DOCTYPE MusicData [<!ENTITY x 'expansion'>]><MusicData>&x;</MusicData>".utf8)))
        var chart = try MusicLibrary.read(url).charts[0]; chart.path = "../outside.ma2"
        XCTAssertNil(MusicLibrary.chartURL(chart, in: url.deletingLastPathComponent()))
        let external = root.appendingPathComponent("external.ma2"); try Data(ma2.utf8).write(to: external)
        let link = url.deletingLastPathComponent().appendingPathComponent("linked.ma2")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        chart.path = "linked.ma2"; XCTAssertNil(MusicLibrary.chartURL(chart, in: url.deletingLastPathComponent()))
    }

    func testSaveCreatesRecoverableBackupAndRejectsStaleXML() throws {
        let root = try temporary(), url = try song(root)
        let package = root.appendingPathComponent("Package"), backup = root.appendingPathComponent("Backups")
        let editor = MusicMutations(package: package, backupRoot: backup), original = try Data(contentsOf: url)
        var item = try MusicLibrary.read(url); item.title = "Edited"
        try editor.save(item: item, originalXML: original, replacements: [])
        XCTAssertEqual(try MusicLibrary.read(url).title, "Edited")
        XCTAssertThrowsError(try editor.save(item: item, originalXML: original, replacements: []))
        try editor.restoreLatest(xmlURL: url)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertThrowsError(try editor.restoreLatest(xmlURL: url))
    }

    func testChartReplacementValidationAndRestore() throws {
        let root = try temporary(), url = try song(root), item = try MusicLibrary.read(url), original = try Data(contentsOf: url)
        let editor = MusicMutations(package: root.appendingPathComponent("Package"), backupRoot: root.appendingPathComponent("Backups"))
        let path = url.deletingLastPathComponent().appendingPathComponent("test.ma2"), old = try Data(contentsOf: path)
        let replacement = Data(ma2.replacingOccurrences(of: "120", with: "150").utf8)
        try editor.save(item: item, originalXML: original, replacements: [.init(chartID: 0, side: nil, data: replacement, original: old)])
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        try editor.restoreLatest(xmlURL: url); XCTAssertEqual(try Data(contentsOf: path), old)
        XCTAssertThrowsError(try editor.save(item: item, originalXML: original, replacements: [.init(chartID: 0, side: nil, data: Data("invalid".utf8), original: old)]))
        XCTAssertEqual(try Data(contentsOf: path), old)
    }

    func testAddsChartPathAndRestoreRemovesNewFile() throws {
        let root = try temporary(), url = try song(root), original = try Data(contentsOf: url)
        var item = try MusicLibrary.read(url); item.charts[0].path = "new.ma2"
        let editor = MusicMutations(package: root.appendingPathComponent("Package"), backupRoot: root.appendingPathComponent("Backups"))
        try editor.save(item: item, originalXML: original, replacements: [.init(chartID: 0, side: nil, data: Data(ma2.utf8), original: nil)])
        XCTAssertEqual(try MusicLibrary.read(url).charts[0].path, "new.ma2")
        let newFile = url.deletingLastPathComponent().appendingPathComponent("new.ma2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
        try editor.restoreLatest(xmlURL: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFile.path))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testImportsValidateThenCopyWithoutChangingSource() throws {
        let root = try temporary(), url = try song(root)
        let target = root.appendingPathComponent("OtherPackage"), source = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let editor = MusicMutations(package: target, backupRoot: root.appendingPathComponent("Backups"))
        try editor.importFolder(source)
        let catalog = try MusicLibrary.catalog(package: target)
        XCTAssertEqual(catalog.items.count, 1); XCTAssertEqual(catalog.items.first?.source, "option/A900")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), fixture)
        // Hidden links must be rejected as well, since copyItem includes them.
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent(".outside"), withDestinationURL: root)
        XCTAssertThrowsError(try editor.importFolder(source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("option/A901").path))
    }

    func testSiblingVFSOptionFolderIsUsedForScanImportAndEdits() throws {
        let root = try temporary(), source = try song(root).deletingLastPathComponent()
        let hdd = root.appendingPathComponent("ManagedHDD"), package = hdd.appendingPathComponent("Package")
        let options = hdd.appendingPathComponent("options")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: options, withIntermediateDirectories: true)
        let editor = MusicMutations(package: package, backupRoot: root.appendingPathComponent("Backups"), contentRoot: hdd, optionDirectory: options)
        try editor.importFolder(source)
        let catalog = try MusicLibrary.catalog(package: package, contentRoot: hdd, optionDirectory: options)
        var item = try XCTUnwrap(catalog.items.first)
        XCTAssertEqual(item.source, "options/A900")
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.appendingPathComponent("option").path))
        let xml = URL(fileURLWithPath: item.xmlPath), original = try Data(contentsOf: xml)
        item.title = "Changed in active VFS"
        try editor.save(item: item, originalXML: original, replacements: [])
        XCTAssertEqual(try MusicLibrary.read(xml).title, item.title)
        try editor.restoreLatest(xmlURL: xml)
        XCTAssertEqual(try Data(contentsOf: xml), original)
    }

    func testZIPExportsCanBeReadBySystemUnzip() throws {
        let root = try temporary(), url = try song(root), item = try MusicLibrary.read(url)
        let output = root.appendingPathComponent("export.zip")
        try MusicExport.archive(item: item, package: root.appendingPathComponent("Package"), destination: output)
        #if os(macOS)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-t", output.path]; process.standardOutput = Pipe(); process.standardError = Pipe()
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        #endif
    }
}

final class ConfigurationEditingTests: XCTestCase {
    func testJSONPreservesTypesNestedArraysNullAndUnknownFields() throws {
        var document = try JSONSettingsDocument(text: #"{"Enabled":true,"Machine":{"id":"00123","values":[1,1.5,false,null]},"Unknown":{"x/y~":9007199254740993}}"#)
        let string = try XCTUnwrap(document.fields.first { $0.key == "id" })
        try document.set(string, value: "00077")
        let number = try XCTUnwrap(document.fields.first { $0.kind == .number && $0.value == "1.5" })
        XCTAssertThrowsError(try document.set(number, value: "2x"))
        try document.set(number, value: "2.75")
        let result = try JSONSettingsDocument(text: document.text)
        XCTAssertEqual(result.fields.first { $0.key == "Enabled" }?.kind, .boolean)
        XCTAssertEqual(result.fields.first { $0.key == "Enabled" }?.value, "true")
        XCTAssertEqual(result.fields.first { $0.key == "id" }?.value, "00077")
        XCTAssertTrue(result.fields.contains { $0.kind == .null })
        XCTAssertTrue(result.fields.contains { $0.value == "9007199254740993" })
        XCTAssertEqual(Set(result.fields.map(\.id)).count, result.fields.count)
    }
    func testCommentedTOMLSectionDoesNotActivateWhileEditingDefault() throws {
        let source = "Version = 2\r\n#[Test.Mod]\r\n# Disabled = false\r\n# Size = 1.0 # keep\r\n"
        var document = SettingsDocument(text: source, isTOML: true)
        let section = try XCTUnwrap(document.sections.first { $0.name == "Test.Mod" })
        let entry = try XCTUnwrap(section.entries.first { $0.key == "Size" })
        document.set(entry, value: "2.0", active: false)
        XCTAssertTrue(document.text.contains("#Size = 2.0 # keep"))
        XCTAssertTrue(document.text.contains("#[Test.Mod]\r\n"))
        document.set(entry, value: "3.0", active: true)
        XCTAssertTrue(document.text.contains("#Size = 2.0 # keep"))
        document.setSectionEnabled(section, enabled: true)
        XCTAssertTrue(document.text.contains("[Test.Mod]\r\n")); XCTAssertEqual(document.value(section: "Test.Mod", key: "Disabled"), "false")
    }

    func testMultilineTOMLIsKeptOutOfScalarEditor() {
        let source = "[Mod]\nText = \"\"\"\nFake = 123\n\"\"\"\nSize = 1\n"
        let document = SettingsDocument(text: source, isTOML: true)
        XCTAssertEqual(document.sections.flatMap(\.entries).map(\.key), ["Text", "Size"])
        XCTAssertEqual(document.text, source)
    }
}
