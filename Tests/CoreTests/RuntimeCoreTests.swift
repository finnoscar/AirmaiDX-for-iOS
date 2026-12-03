import Foundation
import XCTest
@testable import AirmaiDXRuntimeCore

final class RuntimeCoreTests: XCTestCase {
    func testCabinetReportsFollowMacHDXAndADXValidation() throws {
        let frame: [UInt8] = [0x28, 1, 0, 0, 6, 0, 0, 8, 0x29]
        let expected: UInt64 = 1 | (6 << 15) | (8 << 30)
        XCTAssertEqual(CabinetWire.touch(frame, mode: .adxTouch), expected)
        XCTAssertEqual(CabinetWire.touch(frame, mode: .hdxTouch), expected)
        var hdxStatus = frame
        hdxStatus[1] = 0x81
        XCTAssertEqual(CabinetWire.touch(hdxStatus, mode: .hdxTouch), expected)
        XCTAssertNil(CabinetWire.touch(hdxStatus, mode: .adxTouch))
        hdxStatus[8] = 0x28
        XCTAssertNil(CabinetWire.touch(hdxStatus, mode: .hdxTouch))
        var reserved = frame
        reserved[7] = 16
        XCTAssertNil(CabinetWire.touch(reserved, mode: .adxTouch))
        XCTAssertEqual(CabinetWire.touch(reserved, mode: .hdxTouch), 1 | (6 << 15) | (1 << 34))

        let command: [UInt8] = [0x31, 7, 255, 0xE0, 128]
        let wrapped = try XCTUnwrap(CabinetWire.encode(.hdxLights, command))
        XCTAssertTrue(wrapped.allSatisfy { $0 < 128 })
        XCTAssertEqual(CabinetWire.decode(wrapped)?.0, .hdxLights)
        XCTAssertEqual(CabinetWire.decode(wrapped)?.1, command)
        XCTAssertTrue(CabinetWire.validHDXLight(command))
        XCTAssertFalse(CabinetWire.validHDXLight([0x31, 8, 255, 255, 255]))
        XCTAssertFalse(CabinetWire.validHDXLight([0x10]))
        XCTAssertNil(CabinetWire.decode(Array(wrapped.dropLast())))
        XCTAssertEqual(CabinetWire.buttons([0x81, 1]), (1 << 33) | (1 << 40) | (1 << 41))
        XCTAssertNil(CabinetWire.buttons([0, 2]))
    }

    func testCabinetKeyboardRemapKeepsOuterButtonsAndSelectSeparate() {
        var map = CabinetKeyMap()
        let defaultKeys = [0x1A, 0x08, 0x07, 0x06, 0x1B, 0x1D, 0x04, 0x14, 0x28]
        for (slot, code) in defaultKeys.enumerated() {
            XCTAssertEqual(map.signal(for: code), 1 << (33 + slot))
        }
        map.assign(0x06, to: 0)
        XCTAssertEqual(map.signal(for: 0x06), 1 << 33)
        XCTAssertEqual(map.signal(for: 0x1A), 1 << 36)
        map.assign(0xE0, to: 8) // Modifier keys aren't captured.
        XCTAssertEqual(map.signal(for: 0x28), 1 << 41)
        XCTAssertEqual(map.signal(for: 0xE0), 0)
        XCTAssertEqual(try JSONDecoder().decode(CabinetKeyMap.self, from: JSONEncoder().encode(map)), map)
    }

    func testLaunchTracksActualMilestonesWithoutGuessingReadiness() {
        let starting = HDDLaunchStage.startingWine
        XCTAssertEqual(starting.advanced(launcherLog: "AMDAEMON_CREATE_BEGIN\r\n", frames: 0), .startingDaemon)
        XCTAssertEqual(starting.advanced(launcherLog: "AMDAEMON_INJECTED\r\n", frames: 0), .startingSinmai)
        let unity = starting.advanced(launcherLog: "SINMAI_PROCESS_CREATED\r\n", frames: 0)
        XCTAssertEqual(unity, .initializingUnity)
        XCTAssertEqual(unity.advanced(launcherLog: "", frames: 0), .initializingUnity)
        XCTAssertEqual(unity.advanced(launcherLog: "", frames: 1), .firstFrame)
    }

    func testEarlyWindowsExitStillRecordsLastCheckpointAndNTStatus() {
        let outcome = HDDLaunchOutcome(previous: .startingWine,
                                       launcherLog: "SINMAI_PROCESS_CREATED\r\nSINMAI_EXIT error=2147483904\r\n", frames: 0)
        XCTAssertEqual(outcome.stage, .initializingUnity)
        XCTAssertEqual(outcome.windowsExitHex, "0x80000100")
        XCTAssertNil(outcome.launcherFailure)
        let cannotCreate = HDDLaunchOutcome(previous: .startingDaemon,
                                            launcherLog: "AMDAEMON_INJECTED\r\ngame error=2\r\n", frames: 0)
        XCTAssertEqual(cannotCreate.stage, .startingSinmai)
        XCTAssertEqual(cannotCreate.launcherFailure, "game")
        XCTAssertNil(cannotCreate.windowsExitCode)
    }

    func testCabinetLayoutPreservesAspectAndUsesBottomSquareInLandscape() {
        let render = CGSize(width: 1080, height: 1920)
        let portrait = HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 830, height: 1180),
                                        renderSize: render, playfieldOnly: false)
        XCTAssertEqual(portrait.viewport.height, 1180, accuracy: 0.01)
        XCTAssertEqual(portrait.frame.width / portrait.frame.height, 1080.0 / 1920.0, accuracy: 0.001)
        let landscape = HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 1180, height: 830),
                                         renderSize: render, playfieldOnly: true)
        XCTAssertEqual(landscape.viewport.size, CGSize(width: 830, height: 830))
        XCTAssertLessThan(landscape.frame.minY, 0)
        XCTAssertEqual(landscape.frame.maxY, landscape.viewport.height, accuracy: 0.01)
    }

    func testRotatedCabinetOutputPreservesTheFullPortraitFrame() {
        let render = CGSize(width: 720, height: 1280)
        let horizontalTiming = CGSize(width: 1920, height: 1080)
        let rotated = HDDExternalDisplayLayout(output: horizontalTiming, render: render, rotation: .automatic, fit: .fit)
        XCTAssertEqual(rotated.quarterTurns, 1)
        XCTAssertEqual(rotated.size, CGSize(width: 1080, height: 1920))

        let verticalTiming = CGSize(width: 1080, height: 1920)
        let upright = HDDExternalDisplayLayout(output: verticalTiming, render: render, rotation: .automatic, fit: .fit)
        XCTAssertEqual(upright.quarterTurns, 0)
        XCTAssertEqual(upright.size, rotated.size)

        let widerTiming = CGSize(width: 2560, height: 1080)
        let fit = HDDExternalDisplayLayout(output: widerTiming, render: render, rotation: .counterclockwise, fit: .fit)
        let fill = HDDExternalDisplayLayout(output: widerTiming, render: render, rotation: .counterclockwise, fit: .fill)
        XCTAssertEqual(fit.quarterTurns, 3)
        XCTAssertEqual(fit.size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(fill.size, CGSize(width: 1440, height: 2560))
    }

    func testPadWindowKeepsSideControlsOutsideThePlayfield() {
        for (size, usesSideControls) in [(CGSize(width: 1194, height: 834), true),
                                        (CGSize(width: 1366, height: 1024), true),
                                        (CGSize(width: 834, height: 1194), false),
                                        (CGSize(width: 510, height: 410), false),
                                        (CGSize(width: 700, height: 650), false)] {
            let window = HDDGameWindowLayout(size: size, isPad: true)
            XCTAssertEqual(window.usesSideControls, usesSideControls)
            let surface = CGRect(origin: .zero, size: CGSize(width: size.width - (usesSideControls ? HDDGameWindowLayout.sideControlsWidth : 0), height: size.height))
            let layout = HDDDisplayLayout(bounds: surface, renderSize: CGSize(width: 720, height: 1280), playfieldOnly: window.isWide)
            XCTAssertTrue(surface.insetBy(dx: -0.001, dy: -0.001).contains(layout.viewport))
            let center = CGPoint(x: layout.viewport.midX, y: layout.viewport.maxY - layout.viewport.width / 2)
            XCTAssertEqual(MobilePlayfield.inputBit(at: center, layout: layout), MaimaiTouchSensor(ring: .c, index: 1)?.semanticIndex)
            if usesSideControls {
                XCTAssertNil(MobilePlayfield.inputBit(at: CGPoint(x: surface.maxX + 22, y: surface.midY), layout: layout))
            }
        }
        XCTAssertFalse(HDDGameWindowLayout(size: CGSize(width: 1030, height: 730), isPad: false).usesSideControls)
    }

    func testGameTouchMatchesAllSensorsInFullAndCroppedViewports() {
        let render = CGSize(width: 1080, height: 1920)
        let layouts = [
            HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 402, height: 874), renderSize: render, playfieldOnly: false),
            HDDDisplayLayout(bounds: CGRect(x: 12, y: 18, width: 1194, height: 834), renderSize: render, playfieldOnly: true),
            HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 1050, height: 840), renderSize: render, playfieldOnly: false)
        ]
        for layout in layouts {
            let radius = layout.viewport.width * MaimaiTouchMesh.fieldRadiusScale
            let center = CGPoint(x: layout.viewport.midX, y: layout.viewport.maxY - layout.viewport.width / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: center.x + x * radius, y: center.y + y * radius)
            }
            for sensor in MaimaiTouchSensor.all {
                let target = MaimaiTouchMesh.representativePoint(for: sensor)
                XCTAssertEqual(MobilePlayfield.inputBit(at: point(target.x, target.y), layout: layout), sensor.semanticIndex)
            }
            for index in 0..<8 {
                let angle = -.pi / 2 + (CGFloat(index) + 0.5) * .pi / 4
                XCTAssertEqual(MobilePlayfield.inputBit(at: point(1.10 * cos(angle), 1.10 * sin(angle)), layout: layout), 33 + index)
            }
            XCTAssertNil(MobilePlayfield.inputBit(at: point(0, -2), layout: layout))
        }
    }

    func testTouchAssistFillsGapsWithoutStealingDirectHitsOrEnteringLetterbox() {
        let resolution = CGSize(width: 1080, height: 1920)
        let layouts = [
            HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 410, height: 920), renderSize: resolution, playfieldOnly: false),
            HDDDisplayLayout(bounds: CGRect(x: 0, y: 0, width: 1194, height: 834), renderSize: resolution, playfieldOnly: true)
        ]
        for layout in layouts {
            let radius = layout.viewport.width * MaimaiTouchMesh.fieldRadiusScale
            let center = CGPoint(x: layout.viewport.midX, y: layout.viewport.maxY - layout.viewport.width / 2)
            let assist = MobilePlayfield.assistRadius(layout: layout)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: center.x + x * radius, y: center.y + y * radius)
            }
            let nearCenter = point(0.24, 0)
            XCTAssertNil(MobilePlayfield.inputBit(at: nearCenter, layout: layout))
            XCTAssertEqual(MobilePlayfield.inputBit(at: nearCenter, layout: layout, assistRadius: assist), 16)
            let nearBezel = point(1.18 * cos(-.pi / 3), 1.18 * sin(-.pi / 3))
            XCTAssertNil(MobilePlayfield.inputBit(at: nearBezel, layout: layout))
            XCTAssertEqual(MobilePlayfield.inputBit(at: nearBezel, layout: layout, assistRadius: assist), 33)
            let justOutsideOldAssist = point(1.30 * cos(-.pi / 3), 1.30 * sin(-.pi / 3))
            let oldAssist = min(42, max(18, layout.viewport.width * 0.05))
            XCTAssertNil(MobilePlayfield.inputBit(at: justOutsideOldAssist, layout: layout, assistRadius: oldAssist))
            XCTAssertEqual(MobilePlayfield.inputBit(at: justOutsideOldAssist, layout: layout, assistRadius: assist), 33)
            for sensor in MaimaiTouchSensor.all {
                let target = MaimaiTouchMesh.representativePoint(for: sensor)
                XCTAssertEqual(MobilePlayfield.inputBit(at: point(target.x, target.y), layout: layout, assistRadius: assist), sensor.semanticIndex)
            }
            let outside = CGPoint(x: layout.viewport.minX - 1, y: center.y)
            XCTAssertNil(MobilePlayfield.inputBit(at: outside, layout: layout, assistRadius: assist))
            XCTAssertFalse(MobilePlayfield.canShowAssist(at: outside, layout: layout))
        }
    }

    func testTouchDiskActivatesAllOverlappingSensorsAndSweepsCrossedSensors() {
        for cropped in [true, false] {
            let layout = HDDDisplayLayout(bounds: CGRect(x: 20, y: 30, width: 1000, height: 1200),
                renderSize: CGSize(width: 1080, height: 1920), playfieldOnly: cropped)
            let r = layout.viewport.width * MaimaiTouchMesh.fieldRadiusScale
            let center = CGPoint(x: layout.viewport.midX, y: layout.viewport.maxY - layout.viewport.width / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: center.x + x * r, y: center.y + y * r) }
            func bit(_ ring: MaimaiTouchSensor.Ring, _ index: Int) -> UInt64 { 1 << MaimaiTouchSensor(ring: ring, index: index)!.semanticIndex }
            let disk = MobilePlayfield.inputMask(at: point(0, -0.85), layout: layout, radius: r * 0.22, outerExtension: 0)
            XCTAssertNotEqual(disk & bit(.a, 1), 0)
            XCTAssertNotEqual(disk & bit(.a, 8), 0)
            XCTAssertNotEqual(disk & bit(.d, 1), 0)
            XCTAssertEqual(disk >> 33, 0, "Disk overlap must not press outer buttons")
            let sweep = MobilePlayfield.sweptInputMask(from: point(-0.7, 0), to: point(0.7, 0), layout: layout, radius: r * 0.02)
            XCTAssertNotEqual(sweep & bit(.c, 1), 0, "Fast slide must cross the centre even when both endpoints miss it")
            let endpoint = MobilePlayfield.inputMask(at: point(0.7, 0), layout: layout, radius: r * 0.02)
            XCTAssertEqual(endpoint & bit(.c, 1), 0, "Crossed sensors must release after the pulse")
            let angle: CGFloat = -.pi * 3 / 8
            let outside = point(1.20 * cos(angle), 1.20 * sin(angle))
            XCTAssertEqual(MobilePlayfield.inputMask(at: outside, layout: layout, radius: 0, outerExtension: 0) & bit(.a, 1), 0)
            XCTAssertNotEqual(MobilePlayfield.inputMask(at: outside, layout: layout, radius: 0, outerExtension: 0.20) & bit(.a, 1), 0)
            XCTAssertEqual(MobilePlayfield.inputMask(at: CGPoint(x: layout.viewport.minX - 1, y: center.y), layout: layout, radius: r), 0)
        }
    }

    func testNavigationChoosesOneTargetAndCoversVisibleDetailButton() {
        for size in [CGSize(width: 402, height: 874), CGSize(width: 1180, height: 830), CGSize(width: 1000, height: 1200)] {
            for cropped in [true, false] {
                let layout = HDDDisplayLayout(bounds: CGRect(origin: CGPoint(x: 12, y: 18), size: size),
                    renderSize: CGSize(width: 720, height: 1280), playfieldOnly: cropped)
                let r = layout.viewport.width * MaimaiTouchMesh.fieldRadiusScale
                let center = CGPoint(x: layout.viewport.midX, y: layout.viewport.maxY - layout.viewport.width / 2)
                func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: center.x + x * r, y: center.y + y * r) }
                for sensor in MaimaiTouchSensor.all where sensor.ring != .a {
                    let target = MaimaiTouchMesh.representativePoint(for: sensor)
                    XCTAssertEqual(MobilePlayfield.navigationInputBit(at: point(target.x, target.y), layout: layout), sensor.semanticIndex)
                }
                // Bottom-right Detail is cabinet button 4. Its visible inner
                // portion previously fell into A4, missing the button event.
                let angle: CGFloat = .pi * 3 / 8
                for distance: CGFloat in [0.98, 1.01, 1.10, 1.18] {
                    XCTAssertEqual(MobilePlayfield.navigationInputBit(at: point(distance * cos(angle), distance * sin(angle)), layout: layout), 36)
                }
                let target = point(0, -0.85)
                let gameplay = MobilePlayfield.inputMask(at: target, layout: layout, radius: r * 0.22, outerExtension: 0)
                XCTAssertGreaterThan(gameplay.nonzeroBitCount, 1, "Gameplay retains multi-sensor contact")
                XCTAssertNotNil(MobilePlayfield.navigationInputBit(at: target, layout: layout))
                XCTAssertNil(MobilePlayfield.navigationInputBit(at: CGPoint(x: layout.viewport.minX - 1, y: center.y), layout: layout))
            }
        }
    }

    func testVC11ProfileReadsActualPEImportsAndRejectsMalformedTables() {
        var data = Data(repeating: 0, count: 0x600)
        func put(_ offset: Int, _ value: UInt64, _ width: Int) {
            for i in 0..<width { data[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        func text(_ offset: Int, _ value: String) { data.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8) }
        put(0, 0x5a4d, 2); put(0x3c, 0x80, 4); put(0x80, 0x4550, 4)
        put(0x84, 0x8664, 2); put(0x86, 1, 2); put(0x94, 240, 2); put(0x98, 0x20b, 2)
        put(0x98 + 120, 0x1000, 4); put(0x98 + 124, 40, 4)
        let section = 0x98 + 240
        put(section + 12, 0x1000, 4); put(section + 16, 0x400, 4); put(section + 20, 0x200, 4)
        put(0x200, 0x1080, 4); put(0x20c, 0x1060, 4); put(0x210, 0x1080, 4)
        text(0x260, "MSVCR110.dll"); put(0x280, 0x10a0, 8); text(0x2a2, "_wcmdln")
        XCTAssertTrue(PEImports(data).contains(symbol: "_wcmdln", library: "msvcr110.dll"))
        XCTAssertFalse(PEImports(data).contains(symbol: "_acmdln", library: "msvcr110.dll"))
        XCTAssertFalse(PEImports(data).contains(symbol: "_wcmdln", library: "msvcr120.dll"))
        put(0x280, UInt64.max - 1, 8)
        XCTAssertFalse(PEImports(data).contains(symbol: "_wcmdln", library: "msvcr110.dll"))
        for length in [0, 1, 63, 255, 511] {
            XCTAssertFalse(PEImports(Data(data.prefix(length))).contains(symbol: "_wcmdln", library: "msvcr110.dll"))
        }
    }

    func testGameCardPromptReopensOnlyForANewEntry() {
        var prompt = GameCardPrompt()
        XCTAssertFalse(prompt.shouldOpen(ticket: 0, foreground: true, scannerIdle: true))
        XCTAssertFalse(prompt.shouldOpen(ticket: 1, foreground: false, scannerIdle: true))
        XCTAssertFalse(prompt.shouldOpen(ticket: 1, foreground: true, scannerIdle: false))
        XCTAssertTrue(prompt.shouldOpen(ticket: 1, foreground: true, scannerIdle: true))
        XCTAssertFalse(prompt.shouldOpen(ticket: 1, foreground: true, scannerIdle: true))
        XCTAssertFalse(prompt.shouldOpen(ticket: 0, foreground: true, scannerIdle: true))
        XCTAssertTrue(prompt.shouldOpen(ticket: 2, foreground: true, scannerIdle: true))
        prompt.markOpened(ticket: 3)
        XCTAssertFalse(prompt.shouldOpen(ticket: 3, foreground: true, scannerIdle: true))
    }

    func testDefaultConfigurationIsValid() throws {
        var configuration = AirmaiConfiguration()
        configuration.network.enabled = false
        XCTAssertNoThrow(try configuration.validated())
    }

    func testNetworkRequiresExactKeychipAndHosts() {
        var configuration = AirmaiConfiguration()
        configuration.network.enabled = true
        configuration.network.keychipID = "bad"
        configuration.network.defaultHost = "play.example.net"
        configuration.network.aimeDBHost = "aime.example.net"
        XCTAssertThrowsError(try configuration.validated())
        configuration.network.keychipID = "A123-10000000001"
        XCTAssertNoThrow(try configuration.validated())
    }

    func testLocatesPackageWithoutSearchingUnboundedTree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let package = root.appendingPathComponent("HDD/Package")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("Sinmai.exe"))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(try HDDValidator().locatePackage(in: root).standardizedFileURL, package.standardizedFileURL)
    }

    func testDuoAndCabinetSettingsRoundTrip() throws {
        var configuration = AirmaiConfiguration()
        configuration.render.target = .duoCompanion
        configuration.render.duoLayout = .gameAndControls
        configuration.cabinet.adxEnabled = true
        configuration.cabinet.touchSensitivity = 1.25
        let data = try JSONEncoder().encode(configuration)
        let decoded = try JSONDecoder().decode(AirmaiConfiguration.self, from: data)
        XCTAssertEqual(decoded, configuration)
        XCTAssertNoThrow(try decoded.validated())
    }

    func testSettingsDocumentPreservesUnknownLinesAndEditsScalar() {
        let source = "; keep this comment\n[DNS]\nDefault=old.example.net ; inline\nUnknown = untouched\n"
        var document = SettingsDocument(text: source)
        document.set(section: "DNS", key: "Default", value: "play.example.net")
        XCTAssertTrue(document.text.contains("; keep this comment"))
        XCTAssertTrue(document.text.contains("Default = play.example.net"))
        XCTAssertTrue(document.text.contains("; inline"))
        XCTAssertTrue(document.text.contains("Unknown = untouched"))
        XCTAssertEqual(document.value(section: "dns", key: "default"), "play.example.net")
    }

    func testMaimaiTouchMeshHasExactlyThirtyThreeStableRegions() {
        XCTAssertEqual(MaimaiTouchSensor.all.count, 33)
        XCTAssertEqual(Set(MaimaiTouchSensor.all.map(\.label)).count, 33)
        XCTAssertEqual(Set(MaimaiTouchSensor.all.map(\.semanticIndex)), Set(0..<33))
        XCTAssertEqual(MaimaiTouchSensor.all.filter { $0.ring == .c }.map(\.label), ["C"])
    }

    func testEveryDrawnRegionRepresentativePointHitsTheSameRegion() {
        for sensor in MaimaiTouchSensor.all {
            XCTAssertEqual(
                MaimaiTouchMesh.sensor(at: MaimaiTouchMesh.representativePoint(for: sensor)),
                sensor,
                "\(sensor.label) must use identical geometry for drawing and hit testing"
            )
        }
    }

    func testRectangularScreensDoNotDistortTouchMapping() {
        let layouts = [
            CGRect(x: 0, y: 0, width: 390, height: 844),
            CGRect(x: 0, y: 0, width: 1024, height: 1366),
            CGRect(x: 40, y: 80, width: 1600, height: 720)
        ]
        for bounds in layouts {
            let radius = min(bounds.width, bounds.height) * MaimaiTouchMesh.fieldRadiusScale
            for sensor in MaimaiTouchSensor.all {
                let sample = MaimaiTouchMesh.representativePoint(for: sensor)
                let viewPoint = CGPoint(
                    x: bounds.midX + sample.x * radius,
                    y: bounds.midY + sample.y * radius
                )
                let normalized = MaimaiTouchMesh.normalizedPoint(viewPoint, in: bounds)
                XCTAssertEqual(normalized.flatMap(MaimaiTouchMesh.sensor(at:)), sensor)
            }
        }
    }

    func testEveryRenderedPolygonInteriorMapsBackToItsSensor() {
        for sensor in MaimaiTouchSensor.all {
            for polygon in MaimaiTouchMesh.polygons(for: sensor) {
                let centroid = polygon.reduce(.zero) {
                    CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
                }
                let interior = CGPoint(
                    x: centroid.x / CGFloat(polygon.count),
                    y: centroid.y / CGFloat(polygon.count)
                )
                XCTAssertEqual(MaimaiTouchMesh.sensor(at: interior), sensor)
            }
        }
    }

    func testTouchMeshKeepsOutsideAreaInactive() {
        XCTAssertNil(MaimaiTouchMesh.sensor(at: CGPoint(x: 1.5, y: 1.5)))
    }
    func testMobileStabilityAdjustsOnlyTheActualRenderSize() throws {
        var render = RenderSettings()
        let compact = render.mobileResolution(memoryBudget: 6 << 30, recovering: false)
        XCTAssertEqual([compact.width, compact.height], [720, 1280])
        XCTAssertEqual(compact.preset, "compact")
        let recovery = render.mobileResolution(memoryBudget: 6 << 30, recovering: true)
        XCTAssertEqual([recovery.width, recovery.height], [576, 1024])
        XCTAssertEqual(render.height, 1920)
        XCTAssertEqual(render.mobileResolution(memoryBudget: 10 << 30, recovering: false).preset, "default")
        render.usesAutomaticMobileStability = false
        XCTAssertEqual(render.mobileResolution(memoryBudget: 6 << 30, recovering: true).height, 1920)
    }

}

