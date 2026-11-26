#!/usr/bin/env python3
"""Stage the two pinned x86-64 Wine 11.0 DLLs for the legacy Unity profile."""
from hashlib import sha256
from pathlib import Path
import argparse
import struct

SOURCE = {
    "msvcr110.dll": "6ab1842b0f1015aeffdfbe0fc658b7fe8f20881e48a40d8e69a9f86161b8355b",
    "msvcp110.dll": "640e1be895b75d34c1cef7569efe9a321edf7aa40fb20c275b7b4e9972aeac3c",
}
PATCHED_CRT = "85b3ead8683756e74614f7ceb150c0da518510b5d272c557347a64a16f1db581"
ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wine_x64_directory", type=Path, help="standalone Wine 11.0_1 x86_64-windows directory")
    args = parser.parse_args()
    images = {}
    for name, expected in SOURCE.items():
        image = (args.wine_x64_directory / name).read_bytes()
        if sha256(image).hexdigest() != expected:
            parser.error(f"{name}: source hash does not match the tested standalone Wine build")
        images[name] = image
    # On this exact build, alias debug placement delete to the same CRT's scalar
    # operator delete. The extra x64 arguments are unused; allocator ownership
    # stays within the same Wine DLL. This touches one export entry only.
    runtime = bytearray(images["msvcr110.dll"])
    if struct.unpack_from("<I", runtime, 0xb11f4)[0] != 0x13d8:
        raise ValueError("unexpected msvcr110 export table")
    struct.pack_into("<I", runtime, 0xb11f4, 0x5a790)
    if sha256(runtime).hexdigest() != PATCHED_CRT:
        raise ValueError("unexpected patched msvcr110 image")
    images["msvcr110.dll"] = runtime
    out = ROOT / "Resources/RuntimeProbes/LegacyCRT"
    out.mkdir(parents=True, exist_ok=True)
    for name, data in images.items():
        (out / name).write_bytes(data)


if __name__ == "__main__":
    main()
