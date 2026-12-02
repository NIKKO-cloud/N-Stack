"""Paired sensitivity test on seven actual camera frames before application registration.
Requires the dependencies of background_recovery.py, including Adobe DNG Converter.
Usage: python3 tests/real_burst_pair.py CLI REAL_DNG_FOLDER NEW_OUTPUT_FOLDER
"""

import argparse
import json
from pathlib import Path

import numpy as np
import rawpy

from background_recovery import pack, run, unpack, write_dng


def displacement(frame, reference):
    h, w = frame.shape
    window = np.outer(np.hanning(h), np.hanning(w))
    spectrum = (
        np.fft.rfft2((frame - frame.mean()) * window)
        * np.fft.rfft2((reference - reference.mean()) * window).conj()
    )
    corr = np.fft.irfft2(spectrum / np.maximum(1e-8, abs(spectrum)), s=(h, w))
    shifts = np.arange(-22, 23)
    iy, ix = np.unravel_index(corr[np.ix_(shifts % h, shifts % w)].argmax(), (len(shifts), len(shifts)))
    return int(shifts[iy]), int(shifts[ix])


def paired(cli, source, dest):
    frames = []
    h, w = 192, 256
    for path in sorted(source.glob("*.dng"))[:7]:
        with rawpy.imread(str(path)) as f:
            raw = f.raw_image_visible
            y = (raw.shape[0] // 2 - h) & ~1
            x = (raw.shape[1] // 2 - w) & ~1
            blacks = np.array(f.black_level_per_channel)[f.raw_colors_visible[:2, :2].ravel()]
            frames.append(unpack(raw[y : y + 2 * h, x : x + 2 * w].copy()).astype(float) - blacks)
    if len(frames) != 7:
        raise ValueError("Expected seven camera frames")
    scale = 1500 / max(1, np.percentile(frames[3], 98))
    values = np.maximum(0, np.stack(frames) * scale) + 220
    values = np.rint(np.clip(values, 64, 3800)).astype(np.uint16)
    positions = [displacement(f.mean(-1), values[3].mean(-1)) for f in values]
    if any(max(abs(y), abs(x)) >= 22 for y, x in positions):
        raise ValueError("Displacement exceeds scoring window")
    clean = dest / "original"
    dirty = dest / "injected"
    for directory in (clean, dirty):
        (directory / "input").mkdir(exist_ok=True, parents=True)
    for i, frame in enumerate(values):
        write_dng(clean / "input" / f"Frame {i:02}.dng", pack(frame), False)
    original = {mode: run(cli, mode, clean / "input", clean) for mode in ("hq", "clean")}
    chosen = original["clean"][1]
    first = max(0, min(4, min(chosen, 3)))
    covered = range(first, first + 3)
    assert chosen in covered and 3 in covered
    y, x = np.indices((h, w))
    alpha = np.zeros((h, w))
    for cy in (38, 84, 136):
        for cx in (45, 99, 154, 212):
            radius = ((x - cx) / 3.5) ** 2 + ((y - cy) / 2.6) ** 2
            alpha = np.maximum(alpha, np.clip(2 - radius, 0, 1))
    amplitude = np.minimum(180, 0.58 * np.maximum(0, values[3].astype(float) - 64))
    for i, frame in enumerate(values):
        patch = np.roll(alpha[..., None] * amplitude, positions[i], axis=(0, 1)) if i in covered else 0
        modified = np.rint(frame.astype(float) - patch).clip(0, 4095).astype(np.uint16)
        write_dng(dirty / "input" / f"Frame {i:02}.dng", pack(modified), False)
    metrics = {"covered": list(covered), "camera_shifts": positions}
    for mode, (before, index) in original.items():
        after, actual = run(cli, mode, dirty / "input", dirty)
        # Express each result in the same coordinates even if selection moved.
        before = np.roll(before, tuple(-x for x in positions[index]), axis=(0, 1))
        after = np.roll(after, tuple(-x for x in positions[actual]), axis=(0, 1))
        core = alpha == 1
        metrics[mode] = {
            "anchor_before": index,
            "anchor_after": actual,
            "paired_core_change_pct": round(
                float(100 * abs(after - before)[core].sum() / amplitude[core].sum()), 2
            ),
        }
    (dest / "paired.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(source.name, metrics, flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("burst", type=Path)
    p.add_argument("output", type=Path)
    a = p.parse_args()
    paired(a.cli, a.burst, a.output)
