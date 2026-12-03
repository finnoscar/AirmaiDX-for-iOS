#!/usr/bin/env python3
"""Stage the generated runtime resources from the verified Build 26 IPA."""

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import shutil
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUILD_26_SHA256 = "d0baae167f90de65a318f30edd9c9516f498915b03696490accab221ae0ba353"
APP = "Payload/AirmaiDX.app/"
RUNTIME_DIRS = {"aarch64-windows", "arm64ec-windows", "nls"}
RUNTIME_FILES = {"prefix-template.tar.gz", "cacert.pem"}


def target(name):
    if not name.startswith(APP):
        return None
    rel = PurePosixPath(name[len(APP):])
    if rel.is_absolute() or not rel.parts or ".." in rel.parts:
        return None
    if rel.parts[0] in RUNTIME_DIRS or str(rel) in RUNTIME_FILES:
        return ROOT / "Payload/Madeira.app" / rel
    if rel.parts[0] == "RuntimeProbes" and rel.suffix in {".exe", ".dll"}:
        return ROOT / "Resources" / rel
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    args = parser.parse_args()
    with args.ipa.open("rb") as binary:
        if hashlib.file_digest(binary, "sha256").hexdigest() != BUILD_26_SHA256:
            parser.error("This is not the exact public LocalDevVPN Build 26 IPA.")
    count = 0
    with zipfile.ZipFile(args.ipa) as ipa:
        for entry in ipa.infolist():
            if entry.is_dir() or (output := target(entry.filename)) is None:
                continue
            output.parent.mkdir(parents=True, exist_ok=True)
            with ipa.open(entry) as source, output.open("wb") as destination:
                shutil.copyfileobj(source, destination)
            count += 1
    print(f"Staged {count} generated resource files.")


if __name__ == "__main__":
    main()
