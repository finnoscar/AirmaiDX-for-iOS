"""LLDB command that verifies debugger-backed executable memory on an iOS device."""

import re
import os
import lldb
import json
import time
from datetime import datetime, timezone
from pathlib import Path


PROBE_CODE = bytes.fromhex("5f2403d540058052c0035fd6")  # bti c; mov w0, #42; ret


class WineStopHook:
    def __init__(self, target, extra_args, internal_dict):
        pass

    def handle_stop(self, exe_ctx, stream):
        frame = exe_ctx.GetFrame()
        process = exe_ctx.GetProcess()
        pc = frame.GetPC()
        error = lldb.SBError()
        instruction = process.ReadMemory(pc, 4, error)
        if error.Fail() or instruction != bytes.fromhex("a0013ed4"):
            return True
        command = frame.FindRegister("x16").GetValueAsUnsigned()
        # Madeira asks its debugger to map page zero (protocol command 3).
        # Xcode does not implement that StikDebug extension. Return its
        # documented failure value and let Wine use its Mach TEB handler.
        if command != 3 or "init_syscall_frame" not in (frame.GetFunctionName() or ""):
            return True
        if not frame.FindRegister("x0").SetValueFromCString("0"):
            return True
        if not frame.FindRegister("pc").SetValueFromCString(hex(pc + 4)):
            return True
        stream.Print("AirmaiDX: page-zero debugger request unsupported; Wine Mach-handler fallback.\n")
        return False


def wine_entry_callback(frame, breakpoint_location, internal_dict):
    result = lldb.SBCommandReturnObject()
    run_wine_pool(lldb.debugger, os.environ.get("AIRMAI_DEBUG_POOL_MIB", "128"), result, internal_dict)
    output = result.GetOutput() or ""
    error = result.GetError() or ""
    if output:
        print(output, flush=True)
    if error:
        print(error, flush=True)
    return "AIRMAI_WINE_POOL_READY" not in output


def record_evidence(kind, process, passed, message):
    destination = Path(__file__).resolve().parents[1] / "build/probe-results.jsonl"
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with destination.open("a") as output:
            output.write(json.dumps({"time": datetime.now(timezone.utc).isoformat(),
                                     "kind": kind, "pid": process.GetProcessID(),
                                     "passed": passed, "message": message}) + "\n")
    except OSError as error:
        print(f"AirmaiDX: could not save the host probe log: {error}", flush=True)


def run_probe(debugger, command, result, internal_dict):
    target = debugger.GetSelectedTarget()
    process = target.GetProcess() if target.IsValid() else None
    if process is None or not process.IsValid() or process.GetState() != lldb.eStateStopped:
        result.SetError("AirmaiDX JIT probe requires a stopped iOS process under LLDB.")
        return

    packet_result = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(
        "process plugin packet send '_M4000,rx'", packet_result
    )
    packet_output = (packet_result.GetOutput() or "") + (packet_result.GetError() or "")
    match = re.search(r"response:\s*([0-9a-fA-F]+)", packet_output)
    if not packet_result.Succeeded() or match is None:
        result.SetError("debugserver did not allocate an RX page: " + packet_output.strip())
        return

    address = int(match.group(1), 16)
    write_error = lldb.SBError()
    written = process.WriteMemory(address, PROBE_CODE, write_error)
    if write_error.Fail() or written != len(PROBE_CODE):
        result.SetError(f"debugserver wrote {written}/{len(PROBE_CODE)} bytes: {write_error}")
        return

    region = lldb.SBMemoryRegionInfo()
    region_error = process.GetMemoryRegionInfo(address, region)
    if region_error.Fail() or not region.IsExecutable():
        result.SetError(f"allocated page at 0x{address:x} is not executable: {region_error}")
        return

    options = lldb.SBExpressionOptions()
    options.SetLanguage(lldb.eLanguageTypeC)
    options.SetIgnoreBreakpoints(True)
    options.SetUnwindOnError(True)
    options.SetTimeoutInMicroSeconds(10_000_000)
    value = target.EvaluateExpression(
        f"((unsigned int (*)(void))0x{address:x})()", options
    )
    if value.GetError().Fail():
        result.SetError("RX page execution failed: " + str(value.GetError()))
        return
    returned = value.GetValueAsUnsigned(0)
    if returned != 42:
        result.SetError(f"JIT probe returned {returned}, expected 42.")
        return

    # Publish evidence into this process only; restarting the app clears it.
    symbols = target.FindSymbols("airmai_jit_probe_record")
    if symbols.GetSize() == 0:
        result.SetError("RX execution passed, but this app lacks the probe status bridge. Rebuild AirmaiDX.")
        return
    record_address = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    # LLDB can report an invalid SBValue for a successful void expression.
    # Return a scalar, then read the app's evidence back independently.
    recorded = target.EvaluateExpression(
        f"(((void (*)(unsigned long long))0x{record_address:x})(0x{address:x}ULL), 1)", options
    )
    if recorded.GetError().Fail():
        result.SetError("RX execution passed, but publishing its status failed: " + str(recorded.GetError()))
        return

    readers = target.FindSymbols("airmai_jit_probe_address")
    if readers.GetSize() == 0:
        result.SetError("RX execution passed, but this app lacks the status reader. Rebuild AirmaiDX.")
        return
    reader_address = readers.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    evidence = target.EvaluateExpression(
        f"((unsigned long long (*)(void))0x{reader_address:x})()", options
    )
    if evidence.GetError().Fail() or evidence.GetValueAsUnsigned(0) != address:
        result.SetError("RX execution passed, but app status readback did not match the probe address.")
        return

    result.AppendMessage(
        f"AIRMAI_JIT_PROBE_PASS: RX page 0x{address:x} executed on device and returned 42; app status verified."
    )
    record_evidence("arm64", process, True, result.GetOutput())
    result.SetStatus(lldb.eReturnStatusSuccessFinishResult)


def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add --overwrite -f AirmaiDXJITProbe.read_wine_report airmai-wine-report")
    debugger.HandleCommand("command script add --overwrite -f AirmaiDXJITProbe.read_wine_log airmai-wine-log")
    debugger.HandleCommand(
        "command script add --overwrite -f AirmaiDXJITProbe.run_probe airmai-jit-probe"
    )
    debugger.HandleCommand(
        "command script add --overwrite -f AirmaiDXJITProbe.run_launch_probe airmai-jit-launch"
    )
    debugger.HandleCommand(
        "command script add --overwrite -f AirmaiDXJITProbe.run_fex_probe airmai-fex-probe"
    )
    debugger.HandleCommand(
        "command script add --overwrite -f AirmaiDXJITProbe.run_dualmap_probe airmai-dualmap-probe"
    )
    debugger.HandleCommand(
        "command script add --overwrite -f AirmaiDXJITProbe.run_wine_pool airmai-wine-pool"
    )


def read_wine_log(debugger, command, result, internal_dict):
    target = debugger.GetSelectedTarget()
    symbols = target.FindSymbols("airmai_debug_log_tail")
    if symbols.GetSize() == 0:
        result.SetError("This app has no native diagnostic log snapshot.")
        return
    address = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    error = lldb.SBError()
    data = target.GetProcess().ReadMemory(address, 65536, error)
    if error.Fail():
        result.SetError(str(error))
        return
    destination = Path(__file__).resolve().parents[1] / "build/device-reports"
    destination.mkdir(parents=True, exist_ok=True)
    path = destination / (datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S") + "-wine-tail.log")
    path.write_bytes(data.split(b"\0", 1)[0])
    result.AppendMessage(str(path))


def read_wine_report(debugger, command, result, internal_dict):
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    symbols = target.FindSymbols("airmai_debug_report")
    if symbols.GetSize() == 0:
        result.SetError("This app has no direct diagnostic report buffer.")
        return
    address = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    error = lldb.SBError()
    data = process.ReadMemory(address, 16384, error)
    if error.Fail():
        result.SetError(str(error))
        return
    try:
        report = json.loads(data.split(b"\0", 1)[0].decode())
    except (ValueError, UnicodeError):
        result.SetError("No complete Windows probe report has been published yet.")
        return
    root = Path(__file__).resolve().parents[1] / "build/device-reports"
    root.mkdir(parents=True, exist_ok=True)
    destination = root / (datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S-") + report["kind"] + ".json")
    destination.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    result.AppendMessage(json.dumps(report, ensure_ascii=False))
    record_evidence(report["kind"], process, report.get("passed") is True, str(destination))


def run_wine_pool(debugger, command, result, internal_dict):
    """Prepare a separate executable pool for Wine's native PE images/FEX code."""
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    if not process.IsValid() or process.GetState() != lldb.eStateStopped:
        result.SetError("Wine pool preparation requires a stopped device process.")
        return
    try:
        megabytes = int(command.strip() or "256")
        if megabytes not in (64, 128, 256, 512, 896):
            raise ValueError()
    except ValueError:
        result.SetError("Choose a Wine RX pool size: 64, 128, 256, 512 or 896 MiB.")
        return
    symbols = target.FindSymbols("airmai_wine_pool_prepare")
    if symbols.GetSize() == 0:
        result.SetError("This app lacks the Wine pool bridge.")
        return
    size = megabytes * 1024 * 1024
    packet = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(f"process plugin packet send '_M{size:x},rx'", packet)
    output = (packet.GetOutput() or "") + (packet.GetError() or "")
    match = re.search(r"response:\s*([0-9a-fA-F]+)", output)
    if not packet.Succeeded() or match is None:
        result.SetError("Wine RX pool allocation failed: " + output.strip())
        return
    address = int(match.group(1), 16)
    block = bytes(1024 * 1024)
    for offset in range(0, size, len(block)):
        error = lldb.SBError()
        written = process.WriteMemory(address + offset, block, error)
        if error.Fail() or written != len(block):
            result.SetError(f"Wine pool priming failed at +0x{offset:x}: {error}. Restart this process.")
            return
        if (offset + len(block)) % (16 * 1024 * 1024) == 0:
            print(f"AirmaiDX: primed {(offset + len(block)) // (1024 * 1024)}/{megabytes} MiB Wine RX pool.", flush=True)
    entry = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    options = lldb.SBExpressionOptions()
    options.SetLanguage(lldb.eLanguageTypeC_plus_plus)
    options.SetIgnoreBreakpoints(True)
    options.SetUnwindOnError(True)
    options.SetTimeoutInMicroSeconds(30_000_000)
    value = target.EvaluateExpression(
        f"((long long (*)(unsigned long long, unsigned long long))0x{entry:x})(0x{address:x}ULL, 0x{size:x}ULL)", options)
    if value.GetError().Fail() or value.GetValueAsSigned(-998) != 1:
        result.SetError("Wine pool bridge failed: " + str(value.GetError()) + "; result=" + str(value.GetValueAsSigned(-998)))
        return
    message = f"AIRMAI_WINE_POOL_READY: {megabytes} MiB at 0x{address:x}; app-written ARM64 code returned 42."
    result.AppendMessage(message)
    record_evidence("wine-pool", process, True, message)
    debugger.HandleCommand("process handle SIGUSR1 SIGUSR2 SIGSEGV SIGBUS -s false -n false -p true")
    debugger.HandleCommand("target stop-hook add -P AirmaiDXJITProbe.WineStopHook")


def run_launch_probe(debugger, command, result, internal_dict):
    for probe in ([run_probe, run_fex_probe] if command.strip() == "fex" else [run_probe]):
        step = lldb.SBCommandReturnObject()
        probe(debugger, "", step, internal_dict)
        if not step.Succeeded():
            message = step.GetError() or "Probe failed."
            record_evidence(command.strip(), debugger.GetSelectedTarget().GetProcess(), False, message)
            result.SetError(message + " Stop and restart this test process before retrying.")
            return
        result.AppendMessage(step.GetOutput() or "")
    # Xcode owns the symbolic breakpoint actions; resume only after success.
    was_async = debugger.GetAsync()
    debugger.SetAsync(True)
    try:
        error = debugger.GetSelectedTarget().GetProcess().Continue()
    finally:
        debugger.SetAsync(was_async)
    if error.Fail():
        result.SetError("Could not resume the app after its probe: " + str(error))
        return
    result.SetStatus(lldb.eReturnStatusSuccessContinuingResult)


def run_fex_probe(debugger, command, result, internal_dict):
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    if not process.IsValid() or process.GetState() != lldb.eStateStopped:
        result.SetError("FEX probe requires a stopped iOS process under LLDB.")
        return
    options = lldb.SBExpressionOptions()
    options.SetLanguage(lldb.eLanguageTypeC_plus_plus)
    options.SetIgnoreBreakpoints(True)
    options.SetUnwindOnError(True)
    options.SetTimeoutInMicroSeconds(30_000_000)
    for name, expected in [("airmai_fex_probe_available", 1), ("airmai_fex_probe_result", -999)]:
        readers = target.FindSymbols(name)
        if readers.GetSize() == 0:
            result.SetError("This app lacks the FEX probe status bridge. Rebuild it first.")
            return
        reader = readers.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
        return_type = "bool" if name.endswith("available") else "long long"
        value = target.EvaluateExpression(f"(({return_type} (*)(void))0x{reader:x})()", options)
        if value.GetError().Fail() or value.GetValueAsSigned(-998) != expected:
            result.SetError("FEX probe is unavailable or has already been attempted. Stop and restart this Debug device process.")
            return
    symbols = target.FindSymbols("airmai_fex_probe_run")
    if symbols.GetSize() == 0:
        result.SetError("This app does not include the FEX debug probe. Rebuild it first.")
        return
    packet = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(
        "process plugin packet send '_M4000000,rx'", packet
    )
    output = (packet.GetOutput() or "") + (packet.GetError() or "")
    match = re.search(r"response:\s*([0-9a-fA-F]+)", output)
    if not packet.Succeeded() or match is None:
        result.SetError("Could not allocate the 64 MiB FEX RX pool: " + output.strip())
        return
    address = int(match.group(1), 16)
    entry = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
    # On this iOS 27 device, _M alone leaves virgin RX pages subject to
    # KERN_CODESIGN_ERROR after native writes through a RW alias. A debugserver
    # write first establishes executable pages; the small dual-map A/B probe
    # verifies that later native writes can change and execute their contents.
    block = bytes(1024 * 1024)
    for offset in range(0, 64 * 1024 * 1024, len(block)):
        error = lldb.SBError()
        written = process.WriteMemory(address + offset, block, error)
        if error.Fail() or written != len(block):
            result.SetError(f"FEX RX pool priming failed at +0x{offset:x}: {error}; wrote {written} bytes.")
            return
        if (offset + len(block)) % (16 * 1024 * 1024) == 0:
            print(f"AirmaiDX: primed {(offset + len(block)) // (1024 * 1024)}/64 MiB RX pool.", flush=True)
    value = target.EvaluateExpression(
        f"((long long (*)(unsigned long long, unsigned long long))0x{entry:x})(0x{address:x}ULL, 0x4000000ULL)",
        options
    )
    if value.GetError().Fail():
        result.SetError("FEX execution failed: " + str(value.GetError()))
        return
    returned = value.GetValueAsSigned(-999)
    if returned != 0:
        result.SetError(f"FEX x86-64 Hello World returned {returned}; expected exit status 0.")
        return
    result.AppendMessage(
        f"AIRMAI_FEX_PROBE_PASS: dual-mapped 64 MiB pool at 0x{address:x}; x86-64 Hello World exited with 0."
    )
    record_evidence("fex", process, True, result.GetOutput())
    result.SetStatus(lldb.eReturnStatusSuccessFinishResult)


def run_dualmap_probe(debugger, command, result, internal_dict):
    target = debugger.GetSelectedTarget()
    process = target.GetProcess()
    if not process.IsValid() or process.GetState() != lldb.eStateStopped:
        result.SetError("Dual-map probe requires a stopped device process.")
        return
    sparse = command.strip() == "sparse"
    allocation_size = 1024 * 1024 if sparse else 0x4000
    packet = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(f"process plugin packet send '_M{allocation_size:x},rx'", packet)
    output = (packet.GetOutput() or "") + (packet.GetError() or "")
    match = re.search(r"response:\s*([0-9a-fA-F]+)", output)
    if not packet.Succeeded() or match is None:
        result.SetError("RX allocation failed: " + output.strip())
        return
    address = int(match.group(1), 16)
    sparse_seconds = None
    if sparse:
        started = time.monotonic()
        for offset in range(0, allocation_size, 0x4000):
            error = lldb.SBError()
            if process.WriteMemory(address + offset, b"\0", error) != 1 or error.Fail():
                result.SetError("Sparse debugger page preparation failed: " + str(error))
                return
        sparse_seconds = time.monotonic() - started
        # Execute app-written code on the LAST sparsely prepared page, not
        # merely a debugger-written instruction on the allocation's first page.
        address += allocation_size - 0x4000
    if command.strip() == "prime":
        error = lldb.SBError()
        # Prime with a different return value; native RW writes must change it.
        priming_code = bytes.fromhex("5f2403d520058052c0035fd6")
        written = process.WriteMemory(address, priming_code, error)
        if error.Fail() or written != len(priming_code):
            result.SetError("Debugger priming write failed: " + str(error))
            return
    options = lldb.SBExpressionOptions()
    options.SetLanguage(lldb.eLanguageTypeC_plus_plus)
    options.SetIgnoreBreakpoints(True)
    options.SetUnwindOnError(True)
    options.SetTimeoutInMicroSeconds(10_000_000)
    for name, arguments, expected in [
        ("airmai_dualmap_probe_prepare", f"0x{address:x}ULL", 1),
        ("airmai_dualmap_probe_execute", "", 42),
    ]:
        symbols = target.FindSymbols(name)
        if symbols.GetSize() == 0:
            result.SetError("Missing debug probe symbol: " + name)
            return
        entry = symbols.GetContextAtIndex(0).GetSymbol().GetStartAddress().GetLoadAddress(target)
        parameter = "unsigned long long" if arguments else "void"
        value = target.EvaluateExpression(f"((long long (*)({parameter}))0x{entry:x})({arguments})", options)
        if value.GetError().Fail() or value.GetValueAsSigned(-999) != expected:
            result.SetError(f"Dual-map {name} at RX 0x{address:x} failed: {value.GetError()}; value={value.GetValue()}")
            return
    result.AppendMessage(f"AIRMAI_DUALMAP_PROBE_PASS: native RW write executed at RX 0x{address:x}, returned 42; primed={command.strip() in ('prime', 'sparse')}.")
    if sparse:
        result.AppendMessage(f"SPARSE_PRIME_TIMING: 64 pages/1 MiB prepared with 64 debugger bytes in {sparse_seconds:.3f}s; last page executed.")
    record_evidence("dualmap-sparse" if sparse else "dualmap", process, True, result.GetOutput())
    result.SetStatus(lldb.eReturnStatusSuccessFinishResult)

