"""Build the native DNG test reader/writer on macOS using the project's own SDK sources."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import tempfile


def build(output):
    root = Path(__file__).resolve().parents[1]
    sdk = root / "dng_sdk"
    if not (sdk / "dng_sdk/dng_image.h").is_file():
        raise SystemExit("Missing DNG SDK. Run git submodule update --init from the repository root.")
    directories = [sdk / "dng_sdk", sdk / "libjpeg", root / "burstphoto" / "io_dng"]
    project = (root / "burstphoto.xcodeproj" / "project.pbxproj").read_text()
    names = sorted(set(re.findall(r"/\* ([\w.-]+\.(?:cpp|c)) in Sources \*/", project)))
    if "dng_sdk_wrapper.cpp" not in names:
        raise ValueError("The Xcode project must contain its DNG bridge")
    sources = [next(p / name for p in directories if (p / name).is_file()) for name in names]
    defines = (
        "qDispatchQueueManager=0 qMacOS=1 qWinOS=0 qDNGUseStdInt=1 Macintosh=1 MAC_ENV=1 "
        "BIB_MULTI_THREAD=1 ENABLE_CPP_DOM_MODEL=0 XML_STATIC=1 HAVE_EXPAT_CONFIG_H=1 XMP_StaticBuild=1 "
        "XMP_64=1 qDNGDebug=0 qDNGValidate=1 qDNGValidateTarget=1 qDNGUseLibJPEG=1"
    ).split()
    flags = [f"-D{value}" for value in defines] + [
        f"-I{path}" for path in directories + [sdk / "xmp_headers"]
    ]
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temporary:

        def compile_source(source):
            obj = Path(temporary) / (source.name + ".o")
            compiler = ["clang++", "-std=c++11"] if source.suffix == ".cpp" else ["clang", "-std=c11"]
            subprocess.run(["xcrun", *compiler, "-O2", "-w", *flags, "-c", source, "-o", obj], check=True)
            return obj

        with ThreadPoolExecutor(max_workers=4) as workers:
            objects = list(workers.map(compile_source, sources))
        subprocess.run(
            [
                "xcrun",
                "clang++",
                "-std=c++11",
                "-O2",
                f"-I{directories[-1]}",
                root / "tests" / "stage1_fixture.cpp",
                *objects,
                f"-L{sdk / 'xmp_lib'}",
                "-lXMPFilesStaticRelease",
                "-lXMPCoreStaticRelease",
                "-lz",
                "-framework",
                "Carbon",
                "-o",
                output,
            ],
            check=True,
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    build(parser.parse_args().output)
