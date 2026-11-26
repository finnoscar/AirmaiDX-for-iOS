#!/usr/bin/env python3
"""Get the pinned upstream runtime and apply this release's source changes."""

import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DESTINATION = ROOT / "Engine" / "Madeira"


def git(directory, *args):
    return subprocess.run(["git", "-C", str(directory), *args], check=True,
                          text=True, stdout=subprocess.PIPE).stdout.strip()


def main():
    pins = json.loads((ROOT / "runtime/source-pins.json").read_text())
    base = pins[0]
    if DESTINATION.exists() or DESTINATION.is_symlink():
        raise SystemExit(f"Move the existing runtime checkout first: {DESTINATION}")
    DESTINATION.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".runtime-", dir=DESTINATION.parent) as stage:
        checkout = Path(stage) / "Madeira"
        checkout.mkdir()
        git(checkout, "init", "--quiet")
        git(checkout, "remote", "add", "origin", base["repository"])
        git(checkout, "fetch", "--depth=1", "origin", base["commit"])
        git(checkout, "checkout", "--detach", base["commit"])
        git(checkout, "submodule", "update", "--init", "--recursive", "--jobs", "2")
        for pin in pins:
            project = checkout / pin["path"]
            if git(project, "rev-parse", "HEAD") != pin["commit"]:
                raise SystemExit(f"Unexpected revision for {pin['project']}")
            if pin["patch"]:
                patch = str(ROOT / pin["patch"])
                git(project, "apply", "--check", patch)
                git(project, "apply", patch)
        checkout.rename(DESTINATION)
    print(f"Runtime sources and release patches prepared at {DESTINATION}")


if __name__ == "__main__":
    main()
