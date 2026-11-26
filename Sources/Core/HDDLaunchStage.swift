import Foundation

/// Completed launch checkpoints. The count measures milestones, not time or
/// percentage of Unity initialization; the first rendered frame may be self-test.
public enum HDDLaunchStage: Int, Comparable, Sendable {
    case checkingFiles, startingWine, startingDaemon, startingSinmai, initializingUnity, firstFrame

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public func advanced(launcherLog: String, frames: UInt64) -> Self {
        if frames > 0 { return .firstFrame }
        let markers = Set(launcherLog.split(whereSeparator: \.isNewline))
        if markers.contains("SINMAI_PROCESS_CREATED") { return max(self, .initializingUnity) }
        if markers.contains("AMDAEMON_INJECTED") { return max(self, .startingSinmai) }
        if markers.contains("AMDAEMON_CREATE_BEGIN") { return max(self, .startingDaemon) }
        return self
    }
}

/// Stable codes from the Windows launcher. The host can report a generic 1
/// even when the guest provides a much more useful NTSTATUS.
public struct HDDLaunchOutcome: Equatable, Sendable {
    public let stage: HDDLaunchStage
    public let windowsExitCode: UInt32?
    public let daemonExitCode: UInt32?
    public let launcherFailure: String?
    public var daemonExitHex: String? { daemonExitCode.map { String(format: "0x%08X", $0) } }
    public var windowsExitHex: String? { windowsExitCode.map { String(format: "0x%08X", $0) } }

    public init(previous: HDDLaunchStage, launcherLog: String, frames: UInt64) {
        stage = previous.advanced(launcherLog: launcherLog, frames: frames)
        var exit: UInt32?
        var daemon: UInt32?
        var failure: String?
        let allowed = ["workdir", "game-streams", "inject", "inject-exit", "game-command", "game"]
        for line in launcherLog.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ")
            guard fields.count == 2, fields[1].hasPrefix("error="),
                  let code = UInt32(fields[1].dropFirst(6)) else { continue }
            switch fields[0] {
            case "SINMAI_EXIT": exit = code
            case "AMDAEMON_EXIT": daemon = code
            default:
                let label = String(fields[0])
                if allowed.contains(label) { failure = label }
            }
        }
        windowsExitCode = exit
        daemonExitCode = daemon
        launcherFailure = failure
    }
}
