import Darwin
import Foundation

@_silgen_name("airmai_fex_probe_available")
private func fexProbeAvailable() -> Bool

@_silgen_name("airmai_fex_probe_result")
private func fexProbeResult() -> Int64

/// Evidence belongs to this process and is never restored from preferences.
struct DebuggerJITStatus: Equatable {
    let debuggerAttached: Bool
    let probeAddress: UInt64?
    let fexAvailable: Bool
    let fexResult: Int64

    var probePassed: Bool { probeAddress != nil }

    static func current() -> Self {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = name.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), &info, &size, nil, 0)
        }
        return Self(
            debuggerAttached: result == 0 && (info.kp_proc.p_flag & P_TRACED) != 0,
            probeAddress: probeEvidence.address,
            fexAvailable: fexProbeAvailable(),
            fexResult: fexProbeResult()
        )
    }
}

private final class ProbeEvidence {
    private let lock = NSLock()
    private var storedAddress: UInt64?

    var address: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return storedAddress
    }

    func record(_ address: UInt64) {
        lock.lock()
        storedAddress = address
        lock.unlock()
    }
}

private let probeEvidence = ProbeEvidence()

/// Called by LLDB only after executing the debugger-allocated RX page and
/// confirming its return value. It does not enable the Wine/FEX runtime.
@_cdecl("airmai_jit_probe_record")
func airmaiJITProbeRecord(_ address: UInt64) {
    guard address != 0 else { return }
    probeEvidence.record(address)
}

@_cdecl("airmai_jit_probe_address")
func airmaiJITProbeAddress() -> UInt64 {
    probeEvidence.address ?? 0
}
