"""Measure high-strength HQ trails and static shadow noise against an analytic RAW burst."""

import argparse
import json
from pathlib import Path

import numpy as np

from background_recovery import pack, run, write_dng


def scene(x, y, sway, contrast):
    sky = 620 + 0.35 * y + 14 * np.sin(x / 23) + 8 * np.cos(y / 13)
    shadow = 90 + 0.1 * y + 5 * np.sin(x / 15)
    base = np.where(x < 66, shadow, sky)
    bark = (x > 77 + 0.07 * y) & (x < 85 + 0.07 * y)
    base = np.where(bark, 280 + 25 * np.sin(1.1 * x + 0.17 * y), base)
    # A static fence behind the moving leaves tests disocclusion over fine detail.
    wires = np.maximum(0, 1 - abs((x + 0.42 * y) % 19 - 9))
    base = base - np.where(x > 100, 48 * wires, 0)
    result = base[..., None] * np.array([0.85, 1.0, 0.96, 0.78])
    leaves = np.zeros(x.shape)
    for j in range(4):
        for k in range(5):
            cx, cy = 88 + 25 * k + (j % 2) * 6, 26 + 33 * j + (k % 2) * 4
            angle = (-0.48 if (j + k) % 2 else 0.32) + 0.025 * sway
            u = (x - cx) * np.cos(angle) + (y - cy) * np.sin(angle)
            v = -(x - cx) * np.sin(angle) + (y - cy) * np.cos(angle)
            # Anchored base, mobile tip. Continuous coordinates give fractional-pixel edges.
            v = v - sway * (0.30 + 0.65 * np.clip((u + 10) / 20, 0, 1)) * (-1 if k % 2 else 1)
            edge = (1 - (u / 11) ** 2) * 2.7 - abs(v)
            a = np.clip(edge + 0.5, 0, 1)
            leaf = (510 + 11 * np.sin(0.7 * u))[..., None] * np.array([0.66, 0.98, 0.96, 0.57])
            result += a[..., None] * contrast * (leaf - result)
            leaves = np.maximum(leaves, a)
    return result, leaves


def sample_bayer(x, y, sway, contrast, separate_sites):
    if not separate_sites:
        return scene(x, y, sway, contrast)
    samples, masks = [], []
    for phase, (dx, dy) in enumerate([(-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25)]):
        radiance, mask = scene(x + dx, y + dy, sway, contrast)
        samples.append(radiance[..., phase])
        masks.append(mask)
    return np.stack(samples, axis=-1), np.mean(masks, axis=0)


def make_burst(folder, seed, amplitude, contrast, jitter, separate_sites):
    folder.mkdir(parents=True, exist_ok=True)
    y, x = np.indices((160, 224), dtype=float)
    trajectory = (
        [0.82, 0.28, -0.45, -0.77, -1.0, -0.63, 0.14, 0.55, 0.78]
        if separate_sites
        else [-0.95, -0.60, -0.20, 0.65, 1.0, 0.74, 0.15, -0.55, -0.83]
    )
    motion = np.array(trajectory) * amplitude
    camera = [(1, 0), (-1, 1), (0, 1), (1, -1), (0, 0), (-1, 0), (1, 1), (0, -1), (-1, -1)]
    true = []
    masks = []
    for f, (dx, dy) in enumerate(camera):
        gt, mask = sample_bayer(x, y, motion[f], contrast, separate_sites)
        true.append(gt)
        masks.append(mask)
        if jitter:
            dx += 0.31 * np.sin(f - 4)
            dy += 0.23 * np.sin(2 * (f - 4))
        raw, _ = sample_bayer(x - dx, y - dy, motion[f], contrast, separate_sites)
        rng = np.random.default_rng(seed + f)
        noisy = 64 + raw + rng.normal(size=raw.shape) * np.sqrt(16 + 0.10 * raw)
        write_dng(folder / f"Frame {f:02}.dng", pack(np.rint(noisy).clip(0, 4095).astype(np.uint16)))
    true = np.stack(true)
    trail = true.mean(axis=0) - true[4]
    edge = (np.ptp(np.stack(masks), axis=0) > 0.16) & (np.mean(abs(trail), axis=-1) > 4)
    shadow = (x > 15) & (x < 55) & (y > 15) & (y < 145)
    trunk = (x > 68) & (x < 88) & (y > 12) & (y < 145) & (np.max(masks, axis=0) < 0.01)
    return true[4], trail, edge, shadow, trunk


def benchmark(cli, root, modes, seed, amplitude, contrast, jitter, separate_sites):
    root.mkdir(parents=True, exist_ok=True)
    truth, trail, edge, shadow, trunk = make_burst(
        root / "input", seed, amplitude, contrast, jitter, separate_sites
    )
    metrics = {}
    baseline = None
    for mode, level in modes:
        dest = root / f"{mode}-{level}"
        dest.mkdir(exist_ok=True)
        cells, anchor = run(cli, mode, root / "input", dest, level)
        assert anchor == 4, "Comparisons must use the same physical reference"
        error = cells - 64 - truth

        def rms(region):
            return round(float(np.sqrt(np.mean(np.square(error[region])))), 3)

        # Projection onto the displaced contour. A plain temporal average gives 100%.
        ghost = 100 * np.sum(error[edge] * trail[edge]) / np.sum(trail[edge] ** 2) if edge.any() else None
        stats = {
            "trail_pct": round(float(ghost), 2) if ghost is not None else None,
            "edge_rmse_dn": rms(edge) if edge.any() else None,
            "shadow_rmse_dn": rms(shadow),
            "static_detail_rmse_dn": rms(trunk),
            "edge_cells": int(edge.sum()),
        }
        if (mode, level) == ("hq", 22):
            baseline = cells
        if baseline is not None:
            change = np.max(abs(cells - baseline), axis=-1)
            stats["shadow_changed_pct"] = round(100 * float(np.mean(change[shadow] > 1)), 3)
            stats["static_detail_changed_pct"] = round(100 * float(np.mean(change[trunk] > 1)), 3)
        metrics[f"{mode}-{level}"] = stats
    (root / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(root.name, metrics, flush=True)
    return metrics


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("directory", type=Path)
    p.add_argument("--baseline-only", action="store_true")
    p.add_argument(
        "--held-out",
        action="store_true",
        help="Use a different sway trajectory and spatially separate CFA samples",
    )
    p.add_argument("--seed", type=int, default=3541)
    p.add_argument("--check", action="store_true")
    a = p.parse_args()
    if a.check and a.baseline_only:
        p.error("--check requires a motion-hq result")
    modes = [("hq", 3), ("hq", 22)]
    if not a.baseline_only:
        modes.append(("motion-hq", 22))
    cases = (
        [("sensor-sites", 0.72, 0.70, True), ("faint", 0.30, 0.18, True), ("static", 0, 0.70, False)]
        if a.held_out
        else [
            ("small", 0.53, 0.70, False),
            ("sway", 1.45, 0.85, False),
            ("handheld", 1.0, 0.65, True),
            ("static-jitter", 0, 0.85, True),
        ]
    )
    for name, amplitude, contrast, jitter in cases:
        data = benchmark(a.cli, a.directory / name, modes, a.seed, amplitude, contrast, jitter, a.held_out)
        if a.check:
            high, protected = data["hq-22"], data["motion-hq-22"]
            assert protected["shadow_rmse_dn"] <= 1.05 * high["shadow_rmse_dn"]
            assert protected["static_detail_rmse_dn"] <= 1.05 * high["static_detail_rmse_dn"]
            if amplitude:
                limit = 0.80 if name == "faint" else 0.65
                assert abs(protected["trail_pct"]) < limit * abs(high["trail_pct"]), name
                assert protected["edge_rmse_dn"] < 0.8 * high["edge_rmse_dn"], name
