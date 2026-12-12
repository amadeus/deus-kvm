"""Build both downloads together, or verify the checked-in pair without rebuilding."""

import argparse
from datetime import date
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MAC = "DeusKVM-mac-arm64.zip"
WINDOWS = "DeusKVM-Companion-win-x64.zip"
MANIFEST = Path("protocol/release-pair.json")


def handshake():
    """Compare the two HELLO advertisements with the Mac's required versions."""
    mac = Path("DeusKVM/Companion/CompanionService.swift").read_text()
    pc = Path("windows/DeusKVM.Companion/ControlSession.cs").read_text()
    result = {}
    for name in ("inputNetwork", "multiInput", "clipboardSnapshot"):
        values = [re.search(pattern, source) for pattern, source in (
            (rf"\b{name}:\s*(\d+)", mac),
            (rf"hello\.{name}\s*==\s*(\d+)", mac),
            (rf"\b{name}\s*=\s*(\d+)", pc),
        )]
        if not all(values) or len({match[1] for match in values}) != 1:
            raise SystemExit(f"Incompatible or missing HELLO capability: {name}")
        result[name] = int(values[0][1])
    return result


def manifest(directory):
    return {"hello": handshake(), "sha256": {
        name: hashlib.sha256((directory / name).read_bytes()).hexdigest()
        for name in (MAC, WINDOWS)
    }}


def build():
    handshake()
    subprocess.run(["./windows/publish.sh", "win-x64"], check=True)
    installer = Path(".build/windows/win-x64-launcher/DeusKVM.exe")
    subprocess.run(["./scripts/publish-mac.sh", "arm64"], check=True)
    with tempfile.TemporaryDirectory(dir=".build") as temp:
        stage = Path(temp)
        shutil.copyfile(Path("releases") / MAC, stage / MAC)
        subprocess.run(["ditto", "-x", "-k", stage / MAC, stage], check=True)
        app = stage / "DeusKVM.app"
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        arch = subprocess.check_output(["lipo", "-archs", app / "Contents/MacOS/DeusKVM"], text=True)
        if arch.strip() != "arm64":
            raise SystemExit(f"Unexpected architecture: {arch}")
        with zipfile.ZipFile(stage / WINDOWS, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.write(installer, f"DeusKVM-Companion-win-x64-{date.today()}.exe")
        with zipfile.ZipFile(stage / WINDOWS) as archive:
            if archive.read(archive.namelist()[0]) != installer.read_bytes():
                raise SystemExit("Packaged installer differs from the verified launcher")
        record = json.dumps(manifest(stage), indent=2) + "\n"
        for name in (MAC, WINDOWS):
            (stage / name).replace(name)
        MANIFEST.write_text(record)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", action="store_true", help="Rebuild and replace both root ZIPs")
    args = parser.parse_args()
    os.chdir(ROOT)
    if args.build:
        build()
    if manifest(ROOT) != json.loads(MANIFEST.read_text()):
        raise SystemExit("Downloads or HELLO versions changed. Run python3 scripts/release-pair.py --build")
    print("Verified the paired Mac and Windows downloads.")
