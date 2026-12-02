"""Verify highlight-safe reference choice and RAW voting with a 2 EV exposure bracket."""

import argparse
import json
from pathlib import Path

import numpy as np

from background_recovery import pack, run, write_dng


def bracket(cli, root, manual):
    source = root / "input"
    source.mkdir(exist_ok=True, parents=True)
    y, x = np.indices((192, 256))
    scene = 440 + 140 * np.sin(x * 1.10) + 80 * np.cos(y * 0.93) + 55 * np.sin((x + y) / 7)
    highlight = (x > 40) & (x < 95) & (y > 45) & (y < 145)
    scene[highlight] += 1250
    smooth = (x - 105) ** 2 + (y - 153) ** 2 < 20**2
    scene[smooth] = 520 + 0.1 * (x[smooth] - 105)
    scene = scene[..., None] * np.array([0.85, 1.0, 0.95, 0.80])
    texture_mark = np.clip(2 - ((x - 164) / 3.5) ** 2 - ((y - 102) / 2.6) ** 2, 0, 1)
    smooth_mark = np.clip(2 - ((x - 105) / 3.5) ** 2 - ((y - 153) / 2.6) ** 2, 0, 1)
    alpha = np.maximum(smooth_mark, texture_mark)
    short = [0, 2, 4, 6]
    for index in range(7):
        scale = 1 if index in short else 4
        signal = scene
        if index in [0, 2, 6]:
            signal = (
                sum(np.roll(scene, (dy, dx), axis=(0, 1)) for dx in range(-2, 3) for dy in range(-2, 3))
                / 25
            )
        if index in [2, 3, 4]:
            signal = signal - 200 * alpha[..., None]
        rng = np.random.default_rng(116 + index)
        raw = 64 + scale * signal + rng.normal(size=signal.shape) * np.sqrt(16 + 0.1 * scale * signal)
        write_dng(
            source / f"Frame {index:02}.dng",
            pack(np.rint(raw).clip(0, 4095).astype(np.uint16)),
            exposure=(scale, 0 if manual or scale == 1 else 2),
        )

    metrics = {}
    # Unblurred sky and fine edges in the short frame remain available even
    # where the long frames are clipped. Test all three registration paths.
    for mode in ("hq", "anchor-hq", "guided-hq", "clean"):
        output, anchor = run(cli, mode, source, root)
        metrics[mode] = {
            "anchor": anchor,
            "highlight_error_pct": round(
                float(
                    100 * np.mean(abs(output[highlight] - 64 - scene[highlight])) / scene[highlight].mean()
                ),
                2,
            ),
            "smooth_core_error_pct": round(
                float(100 * np.mean(abs(output[smooth_mark == 1] - 64 - scene[smooth_mark == 1])) / 200), 2
            ),
            "texture_core_error_pct": round(
                float(100 * np.mean(abs(output[texture_mark == 1] - 64 - scene[texture_mark == 1])) / 200),
                2,
            ),
        }
    (root / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(root.name, metrics, flush=True)
    assert metrics["hq"]["anchor"] == 0, "Original exposure-based baseline"
    assert all(metrics[m]["anchor"] == 4 for m in ("anchor-hq", "guided-hq", "clean")), (
        "Sharpest highlight-safe capture"
    )
    assert metrics["clean"]["highlight_error_pct"] < 8, "Retain short-frame highlight texture"
    assert metrics["clean"]["smooth_core_error_pct"] < 10, (
        "Use differently exposed raw samples to recover a smooth background"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    for manual in (False, True):
        bracket(args.cli, args.directory / ("shutter" if manual else "exposure-bias"), manual)
