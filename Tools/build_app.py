#!/usr/bin/env python3
"""Build a local, ad-hoc-signed app without bundling ROMs or disk images."""
import pathlib
import plistlib
import shutil
import subprocess

root = pathlib.Path(__file__).resolve().parent.parent
subprocess.run(["swift", "build", "-c", "release"], cwd=root, check=True)
binary_dir = subprocess.check_output(
    ["swift", "build", "-c", "release", "--show-bin-path"], cwd=root, text=True
).strip()
app = root / ".build" / "MacClassic.app"
contents = app / "Contents"
(contents / "MacOS").mkdir(parents=True, exist_ok=True)
(contents / "Resources").mkdir(exist_ok=True)
shutil.copy2(pathlib.Path(binary_dir) / "Classic", contents / "MacOS" / "Classic")
info = {
    "CFBundleExecutable": "Classic",
    "CFBundleIdentifier": "com.agentiloop.MacClassic",
    "CFBundleName": "MacClassic",
    "CFBundleDisplayName": "MacClassic",
    "CFBundlePackageType": "APPL",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleShortVersionString": "0.1.0",
    "CFBundleVersion": "1",
    "LSMinimumSystemVersion": "13.0",
    "NSHighResolutionCapable": True,
    "NSRemovableVolumesUsageDescription": "Read Macintosh disk images and optical discs you select.",
}
with (contents / "Info.plist").open("wb") as stream:
    plistlib.dump(info, stream)
subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
print(app)