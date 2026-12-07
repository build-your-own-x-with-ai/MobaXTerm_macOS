#!/usr/bin/env python3
"""Write an icns that includes the 512 and 1024 images the Dock reads."""

import struct
import sys
from pathlib import Path

# OSType -> source file. The Dock on this system uses the 512 and 1024 slots.
SLOTS = {
    b"ic11": "icon_16x16@2x.png",
    b"ic12": "icon_32x32@2x.png",
    b"ic07": "icon_128x128.png",
    b"ic13": "icon_128x128@2x.png",
    b"ic08": "icon_256x256.png",
    b"ic14": "icon_256x256@2x.png",
    b"ic09": "icon_512x512.png",
    b"ic10": "icon_512x512@2x.png",
}


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: fill_app_icon.py AppIcon.appiconset AppIcon.icns")
    source = Path(sys.argv[1])
    destination = Path(sys.argv[2])
    chunks = bytearray()
    for ostype, name in SLOTS.items():
        blob = (source / name).read_bytes()
        chunks += ostype + struct.pack(">I", len(blob) + 8) + blob
    destination.write_bytes(b"icns" + struct.pack(">I", len(chunks) + 8) + chunks)


if __name__ == "__main__":
    main()
