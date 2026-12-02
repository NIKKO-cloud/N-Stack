#!/usr/bin/env python3
"""Package N Stack using a verified official Electron macOS binary."""
import argparse
import hashlib
import json
import os
import plistlib
import platform
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "electron"
VERSION = "45.6.0"
CHECKSUMS = {
    "arm64": "991f1fd0f39a7583f5699db441b706972b9dc8a7bfebf729f0ce1de8e4f49a41",
    "x86_64": "46449a1acf41cb4e42a6439007051af20217df58c71db7edd502f2f749ddffa4",
}
BUNDLE_ID = "local.nikko.BurstPhotoCompare.Electron"
MAIN_FILES = ("package.json", "main.cjs", "engine.cjs", "preload.cjs")


def run(*args):
    subprocess.run([str(arg) for arg in args], check=True, cwd=ROOT)


def modify_plist(path, fn):
    data = plistlib.loads(path.read_bytes())
    fn(data)
    path.write_bytes(plistlib.dumps(data))


def write_icon(assets, destination):
    pngs = {
        "icp4": "16x16", "icp5": "32x32", "icp6": "32x32@2x", "ic07": "128x128",
        "ic08": "256x256", "ic09": "512x512", "ic10": "512x512@2x", "ic11": "16x16@2x",
        "ic12": "32x32@2x", "ic13": "128x128@2x", "ic14": "256x256@2x",
    }
    blocks = []
    for tag, size in pngs.items():
        data = (assets / f"icon_{size}.png").read_bytes()
        blocks.append(struct.pack(">4sI", tag.encode(), len(data) + 8) + data)
    payload = b"".join(blocks)
    destination.write_bytes(struct.pack(">4sI", b"icns", len(payload) + 8) + payload)


def sign(bundle, identity, entitlements):
    flags = ["--timestamp", "--options", "runtime"] if identity != "-" else ["--timestamp=none"]
    contents = bundle / "Contents"
    frameworks = contents / "Frameworks"
    for binary in sorted(frameworks.rglob("*.dylib")):
        if not binary.is_symlink():
            run("/usr/bin/codesign", "--force", "--sign", identity, *flags, binary)
    for component in sorted(frameworks.glob("*.framework")):
        run("/usr/bin/codesign", "--force", "--sign", identity, *flags, component)
    run("/usr/bin/codesign", "--force", "--sign", identity, *flags, contents / "Resources/native/BurstWorker")
    for helper in sorted(frameworks.glob("*.app")):
        run("/usr/bin/codesign", "--force", "--sign", identity, *flags, "--entitlements", entitlements, helper)
    run("/usr/bin/codesign", "--force", "--sign", identity, *flags, "--entitlements", entitlements, bundle)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", bundle)


def package(runtime, directory, arch, identity, stage):
    sha256 = hashlib.sha256()
    with runtime.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            sha256.update(chunk)
    if sha256.hexdigest() != CHECKSUMS[arch]:
        raise SystemExit(f"Checksum mismatch. Use the official Electron {VERSION} {arch} archive.")
    run("/usr/bin/ditto", "-x", "-k", runtime, stage)
    app = stage / "Electron.app"
    contents = app / "Contents"
    resources = contents / "Resources"
    payload = resources / "app"
    (resources / "default_app.asar").unlink(missing_ok=True)
    payload.mkdir()
    for name in MAIN_FILES:
        shutil.copy2(APP / name, payload / name)
    (payload / "scripts").mkdir()
    shutil.copy2(APP / "scripts/analyze-burst.cjs", payload / "scripts")
    launcher = resources / "burst-analyze"
    shutil.copy2(APP / "scripts/burst-analyze", launcher)
    launcher.chmod(0o755)
    shutil.copytree(APP / "renderer", payload / "renderer")
    worker = APP / f".build/native-{arch}/worker"
    if not (worker / "BurstWorker").is_file():
        raise SystemExit(f"Build the {arch} Swift worker first.")
    shutil.copytree(worker, resources / "native")

    assets = ROOT / "burstphoto/Assets.xcassets"
    shutil.copy2(assets / "AppIcon.appiconset/icon_128x128.png", payload / "renderer/icon.png")
    shutil.copy2(assets / "drop_icon.imageset/drop_icon.svg", payload / "renderer/drop.svg")
    write_icon(assets / "AppIcon.appiconset", resources / "BurstPhoto.icns")

    notices = resources / "Licenses"
    notices.mkdir()
    for source, name in [
        (ROOT / "LICENSE", "Burst Photo GPL-3.0.txt"),
        (ROOT / "NOTICES.md", "Third-party notices.md"),
        (ROOT / "burstphoto/Credits.rtf", "Burst Photo Credits.rtf"),
        (ROOT / "dng_sdk/libjpeg/README.md", "libjpeg.txt"),
        (stage / "LICENSE", "Electron.txt"),
        (stage / "LICENSES.chromium.html", "Chromium.html"),
    ]:
        shutil.copy2(source, notices / name)

    config = json.loads((APP / "package.json").read_text())
    title = config["productName"]
    version = config["version"]
    upstream = plistlib.loads((ROOT / "burstphoto/Info.plist").read_bytes())
    modify_plist(contents / "Info.plist", lambda data: data.update(
        CFBundleIdentifier=BUNDLE_ID, CFBundleDisplayName=title, CFBundleName=title,
        CFBundleVersion=version, CFBundleShortVersionString=version, CFBundleIconFile="BurstPhoto.icns",
        CFBundleDocumentTypes=upstream["CFBundleDocumentTypes"],
        LSApplicationCategoryType=upstream["LSApplicationCategoryType"],
        NSHumanReadableCopyright=upstream["NSHumanReadableCopyright"],
    ))
    for helper in sorted((contents / "Frameworks").glob("*.app")):
        modify_plist(helper / "Contents/Info.plist", lambda data: data.update(
            CFBundleIdentifier=data["CFBundleIdentifier"].replace("com.github.Electron", BUNDLE_ID, 1)))
    entitlements = stage / "entitlements.plist"
    entitlements.write_bytes(plistlib.dumps({"com.apple.security.cs.allow-jit": True}))
    sign(app, identity, entitlements)
    destination = directory / (title + ".app")
    app.rename(destination)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--electron-zip", type=Path, required=True)
    parser.add_argument("--arch", choices=CHECKSUMS, default=platform.machine())
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--identity", default=os.environ.get("BURST_PHOTO_SIGNING_IDENTITY", "-"))
    parser.add_argument("--zip", action="store_true")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    config = json.loads((APP / "package.json").read_text())
    if (out / (config["productName"] + ".app")).exists():
        raise SystemExit("The destination already contains an app. Choose a new output directory.")
    with tempfile.TemporaryDirectory(prefix=".assembly-", dir=out) as scratch:
        bundle = package(args.electron_zip.resolve(), out, args.arch, args.identity, Path(scratch))
    if args.zip:
        arch = "x64" if args.arch == "x86_64" else args.arch
        archive = out / f"{config['productName'].replace(' ', '-')}-{config['version']}-mac-{arch}.zip"
        run("/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", bundle, archive)
        print(archive)
    print(bundle)


if __name__ == "__main__":
    main()
