#!/usr/bin/env python3
"""Build the Swift/Metal worker using the same DNG and JPEG sources as the Xcode GUI."""
import argparse
import concurrent.futures
import hashlib
import json
import os
import platform
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "electron" / ".build"
MINIMUM_MACOS = "12.0"


def run(arguments, **kwargs):
    return subprocess.run([str(arg) for arg in arguments], check=True, cwd=ROOT, **kwargs)


def target_sources():
    if not (ROOT / "dng_sdk/dng_sdk/dng_image.h").is_file():
        raise SystemExit("Missing DNG SDK. Run git submodule update --init from the repository root.")
    project = ROOT / "burstphoto.xcodeproj/project.pbxproj"
    objects = json.loads(run(["/usr/bin/plutil", "-convert", "json", "-o", "-", project], capture_output=True).stdout)["objects"]
    gui = next(obj for obj in objects.values() if obj.get("isa") == "PBXNativeTarget" and obj["name"] == "gui")
    phase = next(objects[key] for key in gui["buildPhases"] if objects[key]["isa"] == "PBXSourcesBuildPhase")
    names = {objects[objects[key]["fileRef"]]["path"] for key in phase["files"]}
    files = {p.name: p for directory in ("burstphoto", "dng_sdk") for p in (ROOT / directory).rglob("*")
             if p.suffix in {".swift", ".metal", ".c", ".cpp"} and p.name in names}
    return [files[name] for name in sorted(names) if name.endswith((".swift", ".metal", ".cpp", ".c"))]


def build_native_objects(sources, arch, directory, sdk):
    headers = sorted(p for d in ("burstphoto/io_dng", "dng_sdk") for p in (ROOT / d).rglob("*.h"))
    definitions = (
        "qDispatchQueueManager=0 qMacOS=1 qWinOS=0 qDNGUseStdInt=1 Macintosh=1 MAC_ENV=1 "
        "BIB_MULTI_THREAD=1 ENABLE_CPP_DOM_MODEL=0 XML_STATIC=1 HAVE_EXPAT_CONFIG_H=1 "
        "XMP_StaticBuild=1 XMP_64=1 qDNGDebug=0 qDNGValidate=1 qDNGValidateTarget=1 qDNGUseLibJPEG=1"
    )
    flags = ["-arch", arch, "-isysroot", sdk, f"-mmacosx-version-min={MINIMUM_MACOS}", "-O2", "-w",
             *["-D" + name for name in definitions.split()],
             *["-I" + str(ROOT / folder) for folder in ("dng_sdk/dng_sdk", "dng_sdk/libjpeg", "dng_sdk/xmp_headers")]]
    fingerprint = hashlib.sha256("\0".join(map(str, flags)).encode())
    for header in headers:
        fingerprint.update(header.read_bytes())

    def compile_source(source):
        cpp = source.suffix == ".cpp"
        obj = directory / (source.name + ".o")
        stamp = obj.with_suffix(".sha256")
        signature = fingerprint.copy()
        signature.update(source.read_bytes())
        digest = signature.hexdigest()
        if obj.is_file() and stamp.is_file() and stamp.read_text() == digest:
            return obj
        run(["/usr/bin/clang++" if cpp else "/usr/bin/clang", "-std=c++11" if cpp else "-std=c11",
             *flags, "-c", source, "-o", obj])
        stamp.write_text(digest)
        return obj

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
        return list(pool.map(compile_source, sources))


def build_metal(sources, build, output):
    metal = subprocess.run(["/usr/bin/xcrun", "--find", "metal"], capture_output=True)
    metallib = subprocess.run(["/usr/bin/xcrun", "--find", "metallib"], capture_output=True)
    if metal.returncode == 0 and metallib.returncode == 0:
        objects = []
        for source in sources:
            air = build / (source.stem + ".air")
            run(["/usr/bin/xcrun", "-sdk", "macosx", "metal", f"-mmacosx-version-min={MINIMUM_MACOS}", "-c", source, "-o", air])
            objects.append(air)
        run(["/usr/bin/xcrun", "-sdk", "macosx", "metallib", *objects, "-o", output / "default.metallib"])
    else:
        # Command Line Tools can build the worker. macOS compiles the same kernel
        # sources on the first processing job when Xcode's offline compiler is absent.
        header = (ROOT / "burstphoto/misc/constants.h").read_text()
        parts = [header]
        for source in sources:
            text = source.read_text()
            text = re.sub(r'^#include "\.\./misc/constants\.h"\s*$', "", text, flags=re.MULTILINE)
            parts.append(text)
        (output / "BurstKernels.metal").write_text("\n".join(parts))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=platform.machine())
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    arch = args.arch
    build = BUILD / f"native-{arch}"
    output = (args.output or build / "worker").resolve()
    objects_dir = build / "objects"
    objects_dir.mkdir(parents=True, exist_ok=True)
    output.mkdir(parents=True, exist_ok=True)
    sdk = run(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    sources = target_sources()
    objects = build_native_objects([p for p in sources if p.suffix in (".c", ".cpp")], arch, objects_dir, sdk)
    print(f"Built {len(objects)} DNG SDK / JPEG objects for {arch}", flush=True)
    swift = [p for p in sources if p.suffix == ".swift" and p.name not in {"App.swift", "ContentView.swift", "ComparisonWindow.swift"}]
    run(["/usr/bin/swiftc", "-sdk", sdk, "-swift-version", "5", "-D", "ELECTRON_WORKER",
         "-target", f"{arch}-apple-macos{MINIMUM_MACOS}", "-module-name", "BurstPhotoWorker", "-O",
         "-module-cache-path", build / "modules", "-suppress-warnings", "-import-objc-header",
         ROOT / "burstphoto/io_dng/bridging_header.h", *swift, *sorted((ROOT / "electron/native").glob("*.swift")),
         *objects, "-L", ROOT / "dng_sdk/xmp_lib", "-lXMPFilesStaticRelease", "-lXMPCoreStaticRelease",
         "-lc++", "-lz", "-framework", "Carbon", "-o", output / "BurstWorker"])
    for name in ("default.metallib", "BurstKernels.metal"):
        (output / name).unlink(missing_ok=True)
    worker_kernels = sorted((ROOT / "electron/native").glob("*.metal"))
    build_metal([p for p in sources if p.suffix == ".metal"] + worker_kernels, build, output)
    print(output / "BurstWorker")


if __name__ == "__main__":
    main()
