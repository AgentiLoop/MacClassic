#!/usr/bin/env python3
"""Build a local, ad-hoc-signed Macxine app without ROMs or disk images."""
import pathlib
import plistlib
import shutil
import subprocess

root = pathlib.Path(__file__).resolve().parent.parent
subprocess.run(["swift", "build", "-c", "release", "--product", "Macxine"], cwd=root, check=True)
binary_dir = subprocess.check_output(
    ["swift", "build", "-c", "release", "--show-bin-path"], cwd=root, text=True
).strip()
app = root / ".build" / "Macxine.app"
contents = app / "Contents"
(contents / "MacOS").mkdir(parents=True, exist_ok=True)
(contents / "Resources").mkdir(exist_ok=True)
shutil.copy2(pathlib.Path(binary_dir) / "Macxine", contents / "MacOS" / "Macxine")
icon = root / ".build" / "MacxineIcon.png"
iconset = root / ".build" / "Macxine.iconset"
iconset.mkdir(exist_ok=True)
subprocess.run(["swift", str(root / "Bundle" / "MakeIcon.swift"), str(icon)], check=True)
for size in (16, 32, 128, 256, 512):
    for scale in (1, 2):
        suffix = "@2x" if scale == 2 else ""
        output = iconset / f"icon_{size}x{size}{suffix}.png"
        subprocess.run(["sips", "-z", str(size * scale), str(size * scale), str(icon),
                        "--out", str(output)], check=True, stdout=subprocess.DEVNULL)
subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o",
                str(contents / "Resources" / "AppIcon.icns")], check=True)
info = {
    "CFBundleExecutable": "Macxine",
    # Keep the identifier so existing ROM, disk and per-machine preferences survive.
    "CFBundleIdentifier": "com.agentiloop.MacClassic",
    "CFBundleName": "Macxine",
    "CFBundleDisplayName": "Macxine",
    "CFBundleIconFile": "AppIcon",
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
