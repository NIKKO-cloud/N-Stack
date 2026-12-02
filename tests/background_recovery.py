"""End-to-end RAW regression for the Swift CLI. Requires numpy and rawpy.
Run: python3 tests/background_recovery.py /path/to/burst-cli /tmp/new-directory
Optional --source path/to/unseen.dng uses measured scene texture. Ground truth is
known only for the injected occlusion and the controlled integer camera shifts.
"""

import argparse
import json
from pathlib import Path
import re
import struct
import subprocess
import tempfile

import numpy as np
import rawpy


def write_dng(path, raw, profile=True, exposure=None, orientation=1):
    """Small uncompressed RGGB fixture with explicitly calibrated linear DN."""
    height, width = raw.shape
    tags = {}

    def tag(number, fmt, values):
        codes = {"B": 1, "s": 2, "H": 3, "I": 4, "d": 12}
        if fmt == "s":
            blob = values.encode() + b"\0"
            tags[number] = (2, len(blob), blob)
        else:
            tags[number] = (codes[fmt], len(values), struct.pack("<" + fmt * len(values), *values))

    for number, value in [
        (254, 0),
        (256, width),
        (257, height),
        (273, 0),
        (278, height),
        (279, raw.nbytes),
        (50717, 4095),
    ]:
        tag(number, "I", [value])
    for number, value in [
        (258, 16),
        (259, 1),
        (262, 32803),
        (274, orientation),
        (277, 1),
        (284, 1),
        (50711, 1),
        (50778, 21),
    ]:
        tag(number, "H", [value])
    for number, values in [(33421, [2, 2]), (50713, [2, 2]), (50714, [64] * 4)]:
        tag(number, "H", values)
    for number, values in [
        (33422, [0, 1, 1, 2]),
        (50706, [1, 4, 0, 0]),
        (50707, [1, 1, 0, 0]),
        (50710, [0, 1, 2]),
    ]:
        tag(number, "B", values)
    tag(50708, "s", "Nikko synthetic Bayer")
    tag(271, "s", "Nikko")
    tag(272, "s", "Synthetic Bayer")
    tag(50829, "I", [0, 0, height, width])
    tag(50720, "I", [width, height])
    tag(50719, "I", [0, 0])
    matrix = [9020, -2890, -715, -4535, 12436, 2348, -935, 1819, 6638]
    tags[50721] = (10, 9, b"".join(struct.pack("<ii", v, 10000) for v in matrix))
    tags[50728] = (5, 3, b"".join(struct.pack("<II", a, b) for a, b in [(1, 2), (1, 1), (2, 3)]))
    if profile:
        tag(51041, "d", [0.10 / 4031, 16 / 4031**2])
    if exposure is not None:
        tag(34665, "I", [0])
    offset = 8 + 2 + 12 * len(tags) + 4
    extra = bytearray()
    entries = []
    for number, (kind, n, blob) in sorted(tags.items()):
        if len(blob) > 4:
            field = struct.pack("<I", offset + len(extra))
            extra.extend(blob + b"\0" * (len(blob) % 2))
        else:
            field = blob.ljust(4, b"\0")
        entries.append([number, kind, n, field])
    if exposure is not None:
        duration, bias = exposure
        exif_offset = offset + len(extra)
        next(e for e in entries if e[0] == 34665)[3] = struct.pack("<I", exif_offset)
        data_offset = exif_offset + 2 + 3 * 12 + 4
        extra.extend(struct.pack("<H", 3))
        extra.extend(struct.pack("<HHII", 33434, 5, 1, data_offset))  # ExposureTime
        extra.extend(struct.pack("<HHIHH", 34855, 3, 1, 100, 0))  # ISO
        extra.extend(struct.pack("<HHII", 37380, 10, 1, data_offset + 8))  # ExposureBiasValue
        extra.extend(bytes(4) + struct.pack("<IIii", duration, 100, bias, 1))
    next(e for e in entries if e[0] == 273)[3] = struct.pack("<I", offset + len(extra))
    header = b"II*\0" + struct.pack("<IH", 8, len(entries))
    path.write_bytes(
        header
        + b"".join(struct.pack("<HHI4s", *e) for e in entries)
        + bytes(4)
        + extra
        + raw.astype("<u2").tobytes()
    )


def pack(cells):
    h, w, _ = cells.shape
    return cells.reshape(h, w, 2, 2).transpose(0, 2, 1, 3).reshape(h * 2, w * 2)


def unpack(raw):
    h, w = raw.shape
    return raw.reshape(h // 2, 2, w // 2, 2).transpose(0, 2, 1, 3).reshape(h // 2, w // 2, 4)


def fixture(root, source, n, blur, seed, profile, bright=False, point=False):
    folder = root / "input"
    folder.mkdir(parents=True, exist_ok=True)
    h, w = 192, 256
    y, x = np.indices((h, w))
    signal = 500 + 120 * np.sin(x / 13) + 65 * np.cos(y / 8) + 50 * np.sin((y + x) / 5)
    signal += 180 * ((x + 2 * y) % 57 < 2) + 85 * ((x // 28 + y // 31) % 2)
    scene = signal[..., None] * np.array([0.76, 1, 0.93, 0.67])
    if source:
        with rawpy.imread(str(source)) as f:
            raw = f.raw_image_visible
            # Use a fixed central region; preserve its real, independent texture.
            top = (raw.shape[0] // 2 - h) & ~1
            left = (raw.shape[1] // 2 - w) & ~1
            crop = unpack(raw[top : top + 2 * h, left : left + 2 * w].copy()).astype(float)
        q1, q99 = np.percentile(crop, [1, 99])
        scene = np.clip(260 + (crop - q1) * 1300 / max(1, q99 - q1), 100, 2400)
    camera = [(-1, 1), (1, 0), (0, -1), (0, 0), (-1, -1), (1, 1), (0, 1)]
    shifts = [camera[i % len(camera)] for i in range(n)]
    clean = []
    masks = []
    contrast = []
    roles = {}
    center = n // 2
    event_sets = {
        "main": [center - 1, center, center + 1],
        "moving": [center - 1, center, center + 1],
        "other": [0, n - 1],
        "persistent": list(range(n)),
        "majority": [
            i for i in range(n) if i < (n // 2 + 1) // 2 or i >= n - ((n // 2 + 1) - (n // 2 + 1) // 2)
        ],
    }
    for name in event_sets:
        roles[name] = np.zeros((h, w), bool)
    exclusion = np.zeros((h, w), bool)
    for f in range(n):
        rng = np.random.default_rng(seed + f)
        background = scene
        if blur and f == n // 2:
            background = sum(np.roll(scene, i, axis=1) for i in range(-2, 3)) / 5
        raw = np.rint(
            64 + background + rng.normal(size=scene.shape) * np.sqrt(16 + 0.10 * background)
        ).clip(0, 4095)
        delta = np.zeros_like(raw)
        for row in range(4):
            for col, name in enumerate(event_sets):
                cx = 27 + 49 * col
                cy = 26 + 43 * row
                dx = 4 * (f - center) if name == "moving" else 0
                rad = ((x - cx - dx) / 3.5) ** 2 + ((y - cy) / 2.6) ** 2
                if point:
                    rad = np.where((x == cx + dx) & (y == cy), 0.0, 1000.0)
                alpha = np.clip(2 - rad, 0, 1)
                if f in event_sets[name]:
                    patch = (13 * np.sqrt(16 + 0.10 * scene)) * alpha[..., None]
                    delta += patch if bright else -patch
                    roles[name] |= rad <= 1
                    exclusion |= rad < 22
        clean.append(raw)
        masks.append(delta != 0)
        contrast.append(abs(delta))
        dy, dx = shifts[f]
        dirty = np.roll(np.rint(raw + delta).clip(0, 4095), (dy, dx), axis=(0, 1)).astype(np.uint16)
        write_dng(folder / f"Frame {f:02}.dng", pack(dirty), profile)
    return folder, np.stack(clean), np.stack(masks), np.stack(contrast), shifts, roles, exclusion


def run(cli, mode, folder, root, strength=13):
    output = root / mode
    output.mkdir(exist_ok=True)
    result = subprocess.run(
        [str(cli), mode, str(folder), str(output), str(strength), "Off"], capture_output=True, text=True
    )
    (root / (mode + ".log")).write_text(result.stdout + result.stderr)
    if result.returncode:
        raise RuntimeError(f"{mode} failed: {result.stderr[-1500:]}")
    path = Path(result.stdout.strip().splitlines()[-1])
    anchor = int(re.search(r"Frame (\d+)", path.name)[1])
    # LibRaw 0.22 alone misorders rows in some small multi-component lossless JPEG
    # DNG tiles. Independently unpack the exported DNG with Adobe before scoring.
    converter = Path("/Applications/Adobe DNG Converter.app/Contents/MacOS/Adobe DNG Converter")
    with tempfile.TemporaryDirectory(dir=root) as temporary:
        decoded = Path(temporary)
        subprocess.run(
            [converter, "--args", "-u", "-p0", "-d", decoded, path], check=True, capture_output=True
        )
        with rawpy.imread(str(decoded / path.name)) as raw:
            cells = unpack(raw.raw_image_visible.copy()).astype(float)
    return cells, anchor


def benchmark(args):
    root = args.directory
    root.mkdir(parents=True, exist_ok=True)
    folder, clean, obscured, amplitude, shifts, roles, exclusion = fixture(
        root, args.source, args.frames, args.blur, args.seed, not args.no_profile, args.bright, args.point
    )
    available = ~obscured
    oracle = (clean * available).sum(axis=0) / available.sum(axis=0).clip(1)
    reference_amplitude = amplitude.max(axis=0)
    baseline = None
    guided = None
    stats = {}
    for mode in args.modes.split(","):
        cells, anchor = run(args.cli, mode, folder, root)
        dy, dx = shifts[anchor]
        result = np.roll(cells, (-dy, -dx), axis=(0, 1))
        if mode == "hq":
            baseline = (anchor, result)
        if mode == "guided-hq":
            guided = (anchor, result)
        metrics = {"anchor": anchor}
        for name, region in roles.items():
            if name not in ("persistent", "majority"):
                metrics[name + "_error_pct"] = round(
                    100 * abs(result - oracle)[region].sum() / reference_amplitude[region].sum(), 3
                )
        control = guided if mode == "clean" and guided is not None else baseline
        static = ~exclusion
        static[:15] = False
        static[-15:] = False
        static[:, :15] = False
        static[:, -15:] = False
        metrics["static_rmse_dn"] = round(
            float(np.sqrt(np.mean((result[static] - oracle[static]) ** 2))), 3
        )
        if control is not None and control[0] == anchor:
            delta = abs(result - control[1]).max(axis=-1)
            for key, region in [
                ("static", static),
                ("persistent", roles["persistent"]),
                ("majority", roles["majority"]),
                ("main", roles["main"]),
            ]:
                metrics[key + "_changed_pct"] = round(100 * float((delta[region] > 1).mean()), 4)
        stats[mode] = metrics
        print(mode, metrics, flush=True)
    (root / "metrics.json").write_text(json.dumps(stats, indent=2) + "\n")
    return stats


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("directory", type=Path)
    p.add_argument("--source", type=Path)
    p.add_argument("--frames", type=int, choices=[6, 7, 17], default=7)
    p.add_argument("--bright", action="store_true")
    p.add_argument("--point", action="store_true")
    p.add_argument("--blur", action="store_true")
    p.add_argument("--no-profile", action="store_true")
    p.add_argument("--seed", type=int, default=332)
    p.add_argument("--modes", default="hq,clean-fixed,clean-edges,anchor-hq,clean-auto,guided-hq,clean")
    p.add_argument(
        "--release-gate",
        action="store_true",
        help="Enforce the predeclared 10%% core and 0.1%% static limits",
    )
    args = p.parse_args()
    results = benchmark(args)
    if args.release_gate:
        clean = results["clean"]
        if args.frames == 6:
            assert clean["main_changed_pct"] == 0, "tie changed"
        else:
            assert clean["main_error_pct"] < 10 and clean["moving_error_pct"] < 10, "core recovery gate"
        assert clean["static_changed_pct"] < 0.1, "static mask gate"
