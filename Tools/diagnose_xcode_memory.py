"""Open this project alone and record physical footprint with an upper limit."""
import argparse
import ctypes
import json
from pathlib import Path
import signal
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
XCODE = "/Applications/Xcode.app/Contents/MacOS/Xcode"


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16), ("counters", ctypes.c_uint64 * 10)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--source-control-off", action="store_true")
    args = parser.parse_args()
    output = ROOT / "build/xcode-memory-current" / ("scm-off" if args.source_control_off else "baseline")
    output.mkdir(parents=True, exist_ok=True)
    existing = subprocess.check_output(["ps", "-axo", "comm="], text=True).splitlines()
    if XCODE in existing:
        raise SystemExit("Close Xcode before starting the isolated memory observation.")
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    command = [XCODE, "-ApplePersistenceIgnoreState", "YES"]
    if args.source_control_off:
        command += ["-IDESourceControlEnable", "NO"]
    command.append(str(ROOT / "AirmaiDXiOS.xcodeproj"))
    with (output / "console.log").open("w") as console:
        process = subprocess.Popen(command, stdout=console, stderr=subprocess.STDOUT)
    started = time.monotonic()
    captured = False
    with (output / "memory.jsonl").open("w") as log:
        while process.poll() is None and time.monotonic() - started < args.seconds:
            elapsed = round(time.monotonic() - started, 1)
            rows = []
            for line in subprocess.check_output(["ps", "-axo", "pid=,rss=,pcpu=,comm="], text=True).splitlines():
                parts = line.strip().split(None, 3)
                if len(parts) != 4:
                    continue
                pid, rss, cpu, name = parts
                if name != XCODE and not any(word in name for word in ["SourceKit", "WorkingCopyScanner", "XCBBuildService"]):
                    continue
                usage = Usage()
                ok = lib.proc_pid_rusage(int(pid), 0, ctypes.byref(usage)) == 0
                rows.append({"pid": int(pid), "name": Path(name).name, "rssMiB": round(int(rss) / 1024, 1),
                             "footprintMiB": round(usage.counters[7] / 1048576, 1) if ok else None, "cpu": float(cpu)})
            record = {"elapsed": elapsed, "processes": rows}
            log.write(json.dumps(record) + "\n"); log.flush()
            if int(elapsed) % 15 < 3:
                print(json.dumps(record), flush=True)
            footprint = sum(row["footprintMiB"] or row["rssMiB"] for row in rows)
            main_footprint = next((row["footprintMiB"] or row["rssMiB"] for row in rows if row["pid"] == process.pid), 0)
            if not captured and elapsed >= 35:
                subprocess.run(["sample", str(process.pid), "2", "10", "-file", str(output / "xcode.sample")],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
                captured = True
            if main_footprint > 3 * 1024 or footprint > 4 * 1024:
                subprocess.run(["sample", str(process.pid), "2", "10", "-file", str(output / "threshold.sample")],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
                process.send_signal(signal.SIGTERM)
                print("Stopped this Xcode instance at the physical-memory safety threshold.", flush=True)
                break
            time.sleep(3)
    print("Observation finished; Xcode PID", process.pid, "exit", process.poll(), flush=True)


if __name__ == "__main__":
    main()
