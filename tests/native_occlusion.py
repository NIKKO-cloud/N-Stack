"""Paired native-DNG test. All input sensor samples outside the marked sites and
the original DNG capture metadata are preserved. Uses an independent outer-ring
correspondence for scoring; the application never receives these positions.
Usage: python3 tests/native_occlusion.py CLI STAGE1_FIXTURE BURST_DIR NEW_DIR
"""

import argparse
import json
from pathlib import Path
import re
import subprocess

import numpy as np


def execute(args):
    job = subprocess.run(list(map(str, args)), capture_output=True, text=True)
    if job.returncode:
        raise RuntimeError(job.stderr[-2000:])
    return job.stdout


def merge(cli, mode, folder, target):
    target.mkdir(exist_ok=True, parents=True)
    log = execute([cli, mode, folder, target, "13", "Off"])
    (target / "run.log").write_text(log)
    path = Path(log.strip().splitlines()[-1])
    idx = int(re.search(r"(?:N|Frame )(\d+)", path.name)[1])
    return path, idx


def read_plane(helper, path, output):
    meta = np.fromstring(execute([helper, "read", path, output]).strip().splitlines()[-1], sep=" ")
    w, h = int(meta[0]), int(meta[1])
    return np.memmap(output, dtype="<u2", mode="r+", shape=(h, w)), meta[2:]


def cells(raw, y, x, r):
    patch = raw[2 * (y - r) : 2 * (y + r + 1), 2 * (x - r) : 2 * (x + r + 1)]
    return patch.reshape(2 * r + 1, 2, 2 * r + 1, 2).transpose(0, 2, 1, 3).reshape(2 * r + 1, 2 * r + 1, 4)


def correspond(raw, ref, y, x):
    # Match only an annulus, so an object's appearance inside the spot never
    # affects the independent placement or the scoring coordinates.
    r = 11
    search = 12
    outer = cells(raw, y, x, r + search).astype(np.float32).mean(-1)
    target = cells(ref, y, x, r).astype(np.float32).mean(-1)
    win = np.lib.stride_tricks.sliding_window_view(outer, target.shape)
    ring = np.ones(target.shape, bool)
    ring[5:-5, 5:-5] = False
    delta = win[..., ring] - target[ring]
    cost = np.mean(
        np.minimum(abs(delta), max(10, float(np.percentile(target, 90) - np.percentile(target, 10)))),
        axis=-1,
    )
    # A tiny preference for the nearest equally good displacement on flat sky.
    dy, dx = np.indices(cost.shape) - search
    i, j = np.unravel_index(np.argmin(cost + 0.003 * (dx**2 + dy**2)), cost.shape)
    return int(i - search), int(j - search)


def test(cli, helper, burst, root):
    files = sorted(burst.glob("*.dng"))[:7]
    if len(files) != 7:
        raise ValueError("Seven native DNG files required")
    root.mkdir(exist_ok=True, parents=True)
    altered = root / "input"
    altered.mkdir(exist_ok=True)
    cubes = []
    meta = []
    for i, f in enumerate(files):
        raw, params = read_plane(helper, f, root / f"plane-{i}.bin")
        cubes.append(raw)
        meta.append(params)
    original = {mode: merge(cli, mode, burst, root / "original" / mode) for mode in ("hq", "clean")}
    anchor = original["clean"][1]
    first = max(0, min(4, min(anchor, 3)))
    covered = range(first, first + 3)
    h, w = cubes[3].shape
    yy, xx = np.indices((13, 13)) - 6
    radius = (xx / 3.5) ** 2 + (yy / 2.6) ** 2
    alpha = np.clip(2 - radius, 0, 1)
    core = alpha == 1
    sites = []
    for y in np.linspace(48, h // 2 - 50, 5, dtype=int):
        for x in np.linspace(48, w // 2 - 50, 6, dtype=int):
            offsets = [(0, 0) if i == 3 else correspond(raw, cubes[3], y, x) for i, raw in enumerate(cubes)]
            stack = np.stack(
                [cells(raw, y + dy, x + dx, 6) for raw, (dy, dx) in zip(cubes, offsets)]
            ).astype(float)
            signal = np.median(stack, axis=0)
            white = meta[3][0]
            shot = meta[3][1:5]
            read = meta[3][5:9]
            black = meta[3][9:13]
            span = white - black
            if np.all(shot > 0):
                noise = np.sqrt(np.maximum(1, shot * span * np.maximum(0, signal - black) + read * span**2))
            else:
                # Temporal MAD across real samples also includes scene/registration error.
                noise = np.maximum(2, 1.4826 * np.median(abs(stack - signal), axis=0))
            amplitude = np.minimum(12 * noise, 0.7 * np.maximum(0, signal - black))
            resolved = (
                core
                & (np.median(amplitude / noise, axis=-1) >= 6)
                & np.all(stack.max(0) < white - 2, axis=-1)
            )
            sites.append((int(y), int(x), offsets, amplitude, resolved))
    # All positions were chosen on the unmodified burst. Apply marks only now.
    for i, (raw, path) in enumerate(zip(cubes, files)):
        if i in covered:
            for y, x, offsets, amplitude, _ in sites:
                dy, dx = offsets[i]
                cy, cx = y + dy, x + dx
                patch = cells(raw, cy, cx, 6).astype(float)
                black = meta[i][9:13]
                attenuation = np.minimum(amplitude, np.maximum(0, patch - black))
                changed = np.rint(patch - attenuation * alpha[..., None]).astype(np.uint16)
                out = changed.reshape(13, 13, 2, 2).transpose(0, 2, 1, 3).reshape(26, 26)
                raw[2 * (cy - 6) : 2 * (cy + 7), 2 * (cx - 6) : 2 * (cx + 7)] = out
            raw.flush()
        execute([helper, "write", path, root / f"plane-{i}.bin", altered / path.name])
        verified, params = read_plane(helper, altered / path.name, root / "verification.bin")
        if not np.array_equal(verified, raw) or not np.allclose(params, meta[i]):
            raise AssertionError("Native fixture failed its pixel and calibration round trip")
        del verified
    metrics = {"covered": list(covered), "sites": 30, "visible_cells": int(sum(q[-1].sum() for q in sites))}
    for mode, (beforePath, index) in original.items():
        afterPath, actual = merge(cli, mode, altered, root / "injected" / mode)
        before, _ = read_plane(helper, beforePath, root / (mode + "-before.bin"))
        after, _ = read_plane(helper, afterPath, root / (mode + "-after.bin"))
        change = signalSum = 0.0
        for y, x, offsets, amp, resolved in sites:
            a, b = offsets[index], offsets[actual]
            one = cells(before, y + a[0], x + a[1], 6).astype(float)
            two = cells(after, y + b[0], x + b[1], 6).astype(float)
            change += abs(two - one)[resolved].sum()
            signalSum += amp[resolved].sum()
        metrics[mode] = {
            "anchor_before": index,
            "anchor_after": actual,
            "paired_change_pct": round(100 * change / signalSum, 2) if signalSum else None,
        }
    (root / "native.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(burst.name, metrics, flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("cli", "helper", "burst", "directory"):
        p.add_argument(name, type=Path)
    a = p.parse_args()
    test(a.cli, a.helper, a.burst, a.directory)
