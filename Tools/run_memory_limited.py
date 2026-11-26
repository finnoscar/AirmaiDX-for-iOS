"""Run a development command with a physical-memory limit on its process tree."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import signal
import subprocess
import time


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16), ("counters", ctypes.c_uint64 * 10)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--limit-mib", type=int, default=4096)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command or args.limit_mib <= 0:
        parser.error("a command and positive memory limit are required")
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    args.log.parent.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen(command, start_new_session=True)
    known = {process.pid}
    started = time.monotonic()
    stopped = False
    try:
        with args.log.open("w") as log:
            while process.poll() is None:
                table = []
                for line in subprocess.check_output(["ps", "-axo", "pid=,ppid=,rss=,comm="], text=True).splitlines():
                    parts = line.strip().split(None, 3)
                    if len(parts) == 4:
                        table.append((int(parts[0]), int(parts[1]), int(parts[2]), parts[3]))
                # Include descendants even if the parent exits between snapshots.
                changed = True
                while changed:
                    children = {pid for pid, parent, _, _ in table if parent in known}
                    changed = not children.issubset(known)
                    known.update(children)
                rows = []
                for pid, _, rss, name in table:
                    if pid not in known:
                        continue
                    usage = Usage()
                    ok = lib.proc_pid_rusage(pid, 0, ctypes.byref(usage)) == 0
                    rows.append({"pid": pid, "name": Path(name).name,
                                 "footprintMiB": round(usage.counters[7] / 1048576, 1) if ok else round(rss / 1024, 1)})
                total = round(sum(row["footprintMiB"] for row in rows), 1)
                elapsed = round(time.monotonic() - started, 1)
                log.write(json.dumps({"elapsed": elapsed, "totalMiB": total, "processes": rows}) + "\n")
                log.flush()
                if total > args.limit_mib:
                    stopped = True
                    print(f"Memory limit reached: {total} MiB > {args.limit_mib} MiB; stopping only this command.", flush=True)
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                    break
                time.sleep(1)
        code = process.wait()
    except BaseException:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
        raise
    raise SystemExit(125 if stopped else code)


if __name__ == "__main__":
    main()
