import Foundation

#if DEBUG
@_silgen_name("airmai_jit_probe_entry")
private func airmaiJITProbeEntry()

@_silgen_name("airmai_fex_probe_entry")
private func airmaiFEXProbeEntry()

@_silgen_name("airmai_wine_probe_entry")
private func airmaiWineProbeEntry()

func runRequestedDebugProbe() {
    switch ProcessInfo.processInfo.environment["AIRMAI_PROBE_MODE"] {
    case "jit": airmaiJITProbeEntry()
    case "fex": airmaiFEXProbeEntry()
    case "wine": airmaiWineProbeEntry()
    default: break
    }
}
#endif
