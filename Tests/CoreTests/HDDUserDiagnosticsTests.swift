import Foundation
import XCTest
@testable import AirmaiDXRuntimeCore

final class HDDUserDiagnosticsTests: XCTestCase {
    func testNetworkDiagnosticsExcludesUnknownKeysAndPrivateValues() {
        let input = "lan=False;wan=True;auth=True;AllnetAuth=Done/Good;Aime=Busy/None;host=private.example;KeyChip=secret;LanDns=private.example;IpAddress=192.0.2.17"
        XCTAssertEqual(HDDUserDiagnostics.networkChecks(input), ["lan": "False", "wan": "True", "auth": "True", "AllnetAuth": "Done/Good", "Aime": "Busy/None"])
    }

    func testDaemonDiagnosticsRetainsPreReadyErrorAndRejectsFreeformData() {
        XCTAssertEqual(HDDUserDiagnostics.daemonChecks("ready=False;occurred=True;number=4102;subNumber=0;message=private;host=secret;number=-1;subNumber=99999999999"),
                       ["ready": "False", "occurred": "True", "number": "4102", "subNumber": "0"])
    }

    func testAddressSpaceExhaustionRequiresRepeatedNativeMapFailures() {
        let otherNoise = "E 40 Unhandled JIT SIGBUS\n[alloc-fail] status=c0000017"
        let failedScan = "\n[mmap-place] ml1027 NO GAP FITS size=0x404000 after 73575 regions"
        XCTAssertFalse(HDDUserDiagnostics.sawRepeatedAddressSpaceExhaustion(in: Data((otherNoise + failedScan).utf8)))
        XCTAssertTrue(HDDUserDiagnostics.sawRepeatedAddressSpaceExhaustion(in: Data((otherNoise + failedScan + failedScan).utf8)))
    }

    func testFailureDetailsKeepKnownFilesButNeverSourcePathsOrErrorMessages() {
        XCTAssertEqual(HDDUserDiagnostics.failure(HDDLaunchError.missingFile("vfs.amfs")), ["reason": "missingFile", "requiredItem": "vfs.amfs"])
        XCTAssertEqual(HDDUserDiagnostics.failure(HDDLaunchError.missingFile("/private/game/Sinmai.exe")), ["reason": "missingFile"])
        let error = NSError(domain: "personal.path", code: 27, userInfo: [NSLocalizedDescriptionKey: "private data"])
        XCTAssertEqual(HDDUserDiagnostics.failure(error), ["reason": "systemError", "domain": "other", "code": "27"])
    }

    func testHistoryIsBoundedAndRefreshDoesNotAppendRepeatedSamples() {
        var log = HDDUserDiagnostics()
        for i in 0..<64 { log.append("step\(i)") }
        log.refresh("step63", details: ["frames": "648"])
        XCTAssertEqual(log.entries.count, 32)
        XCTAssertEqual(log.entries.first?.state, "step32")
        XCTAssertEqual(log.entries.last?.details["frames"], "648")
    }

    func testDaemonAndGameExitCodesAreIndependent() {
        let log = "AMDAEMON_INJECTED\r\nSINMAI_PROCESS_CREATED\r\nAMDAEMON_EXIT error=3221225477\r\nSINMAI_EXIT error=0\r\n"
        let outcome = HDDLaunchOutcome(previous: .startingWine, launcherLog: log, frames: 3)
        XCTAssertEqual(outcome.daemonExitHex, "0xC0000005")
        XCTAssertEqual(outcome.windowsExitHex, "0x00000000")
        XCTAssertEqual(outcome.stage, .firstFrame)
    }
}
