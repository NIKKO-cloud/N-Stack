"""Five native burst frames for fusion, two untouched end frames for paired prediction."""

import argparse
import json
from pathlib import Path
import re
import shutil

import numpy as np

from study import decode, export, read_field
from background_recovery import unpack


def interpolate(image, x, y):
    ix, iy = np.floor(x).astype(int), np.floor(y).astype(int)
    fx, fy = x - ix, y - iy
    if image.ndim == 3:
        fx, fy = fx[..., None], fy[..., None]
    return (
        (1 - fx) * (1 - fy) * image[iy, ix]
        + fx * (1 - fy) * image[iy, ix + 1]
        + (1 - fx) * fy * image[iy + 1, ix]
        + fx * fy * image[iy + 1, ix + 1]
    )


def initial(target, source, cx, cy):
    # Register the outer patch only. The central 21 x 21 cells are reserved for scoring.
    r = 48
    sl = np.s_[cy - r : cy + r + 1, cx - r : cx + r + 1]
    y, x = np.mgrid[-r : r + 1, -r : r + 1]
    window = np.outer(np.hanning(2 * r + 1), np.hanning(2 * r + 1))
    window *= np.clip((np.maximum(abs(x), abs(y)) - 20) / 6, 0, 1)

    def spectrum(plane):
        v = plane[sl]
        return np.fft.rfft2((v - (v * window).sum() / window.sum()) * window)

    cross = spectrum(source) * spectrum(target).conj()
    corr = np.fft.irfft2(cross / np.maximum(abs(cross), 1e-8), s=window.shape, axes=(0, 1))
    shifts = np.arange(-24, 25)
    dy, dx = np.unravel_index(corr[np.ix_(shifts % len(corr), shifts % len(corr))].argmax(), (49, 49))
    return np.array([shifts[dx], shifts[dy]], float)


def fit(target, source, cx, cy, seed):
    # Translation in Bayer cells, from holdout coordinates into anchor coordinates.
    # Fit the surrounding patch at stride two. Removing the mean absorbs local DC bias.
    y, x = np.mgrid[-36:37:2, -36:37:2]
    outer = np.maximum(abs(x), abs(y)) >= 23
    x, y = x[outer] + cx, y[outer] + cy
    t = target[y, x].astype(float)
    offset = seed.copy()
    for _ in range(5):
        px, py = x + offset[0], y + offset[1]
        v = interpolate(source, px, py)
        gx = (interpolate(source, px + 1, py) - interpolate(source, px - 1, py)) / 2
        gy = (interpolate(source, px, py + 1) - interpolate(source, px, py - 1)) / 2
        g = np.column_stack((gx - gx.mean(), gy - gy.mean()))
        residual = (v - t) - np.median(v - t)
        scale = max(1, np.median(abs(residual)) * 1.4826)
        weight = np.minimum(1, 1.5 * scale / np.maximum(abs(residual), 1e-6))
        normal = (g.T * weight) @ g
        ev = np.linalg.eigvalsh(normal)
        if ev[0] < 1e-6:
            return None
        update = np.linalg.solve(normal, (g.T * weight) @ residual).clip(-1, 1)
        offset -= update
        if np.max(abs(update)) < 0.01:
            break
    # Reject ambiguous single edges and patches with poor photometric agreement.
    v = interpolate(source, x + offset[0], y + offset[1])
    corr = np.corrcoef(v, t)[0, 1] if min(v.std(), t.std()) > 0 else 0
    if not np.isfinite(corr) or corr < 0.8 or ev[0] < 0.035 * ev[1] or max(abs(offset)) >= 24:
        return None
    return offset


def smooth(raw, x, y):
    # Same weak blur on both sides, independently per CFA phase, before projection.
    v = interpolate(raw, x, y) * 4
    for dx, dy in ((-1, 0), (1, 0), (0, -1), (0, 1)):
        v += interpolate(raw, x + dx, y + dy)
    return v / 8


def predict(anchor, hold, merged, white):
    target, source = hold.mean(-1, dtype=np.float32), anchor.mean(-1, dtype=np.float32)
    h, w = target.shape
    y0, x0 = np.mgrid[-10:11, -10:11]
    blocks = []
    for cy in np.linspace(84, h - 85, 9).astype(int):
        for cx in np.linspace(84, w - 85, 12).astype(int):
            d = fit(target, source, cx, cy, initial(target, source, cx, cy))
            if d is None:
                continue
            rx, ry = (np.array([cx, cy]) + d).round().astype(int)
            reverse = fit(source, target, rx, ry, initial(source, target, rx, ry))
            if reverse is None or np.linalg.norm(d + reverse) > 0.35:
                continue
            x, y = x0 + cx, y0 + cy
            px, py = x + d[0], y + d[1]
            # Select using sensor frames only, independently of all merged outputs.
            target_patch = smooth(hold, x, y)
            if max(target_patch.max(), smooth(anchor, px, py).max()) >= 0.97 * white:
                continue
            errors = {
                k: float(((smooth(raw, px, py) - target_patch) ** 2).mean()) for k, raw in merged.items()
            }
            raw_errors = {
                k: float(((interpolate(raw, px, py) - hold[y, x]) ** 2).mean()) for k, raw in merged.items()
            }
            shifted = float(((smooth(merged["anchor"], px + 1, py) - target_patch) ** 2).mean())
            blocks.append(
                {
                    "x": int(cx),
                    "y": int(cy),
                    "mse_dn2": errors,
                    "raw_mse_dn2": raw_errors,
                    "shifted_anchor_mse_dn2": shifted,
                }
            )
    return blocks


def camera(args, source):
    files = sorted(source.glob("payload_N*.dng"))[:7]
    if len(files) != 7:
        raise ValueError(f"Seven camera frames required for {source}")
    dest = args.output / source.name
    folder = dest / "fusion"
    folder.mkdir(parents=True, exist_ok=True)
    for path in files[1:6]:
        capture = folder / path.name
        if capture.is_symlink():
            raise ValueError(f"Expected a regular camera input: {capture}")
        if not args.score_only:
            shutil.copyfile(path, capture)
    if sorted(p.name for p in folder.glob("*.dng")) != [p.name for p in files[1:6]]:
        raise ValueError("Unexpected fusion inputs")
    merged, refs, fields = {}, [], {}
    for name in ("anchor", "guide", "verified"):
        if args.score_only:
            paths = list((dest / name).glob(f"*_merged_q{args.strength}_*.dng"))
            if len(paths) != 1:
                raise ValueError(f"Expected one export in {dest / name}")
            path = paths[0]
        else:
            path = export(args.cli, folder, dest / name, name, args.strength, dump=name != "anchor")
        refs.append(int(re.search(r"payload_N(\d+)", path.name)[1]))
        plane, white = decode(args.decoder, path)
        merged[name] = unpack(plane)
        if name != "anchor":
            count = change = 0
            for field in (dest / name / "fields").glob("*.bin"):
                ref, xy, step, pair = read_field(field)
                assert ref == refs[-1] - 1
                inside = (
                    (xy >= 2 * step) & (xy < [plane.shape[1] - 2 * step, plane.shape[0] - 2 * step])
                ).all(-1)
                count += int(inside.sum())
                change += int(((pair[0] != pair[1]).any(-1) & inside).sum())
            fields[name] = {"nodes": count, "changed": change}
    if len(set(refs)) != 1:
        raise ValueError("Anchor changed within paired measurements")
    anchor, anchor_white = decode(args.decoder, files[refs[0]])
    assert anchor_white == white
    samples, endpoints = [], []
    for f in (0, 6):
        hold, hold_white = decode(args.decoder, files[f])
        assert hold_white == white and hold.shape == anchor.shape
        blocks = predict(unpack(anchor), unpack(hold), merged, white)
        endpoints.append(len(blocks))
        samples.extend(dict(frame=f, **b) for b in blocks)
    if not samples:
        raise ValueError(f"No scoreable patches for {source.name}")
    per_mode = {k: np.array([b["mse_dn2"][k] for b in samples]) for k in merged}
    score = {k: float(np.sqrt(v.mean())) for k, v in per_mode.items()}
    raw_score = {k: float(np.sqrt(np.mean([b["raw_mse_dn2"][k] for b in samples]))) for k in merged}
    endpoint_score = [
        {k: float(np.sqrt(np.mean([b["mse_dn2"][k] for b in samples if b["frame"] == f]))) for k in merged}
        if any(b["frame"] == f for b in samples)
        else None
        for f in (0, 6)
    ]
    delta = {
        k: float((abs(merged[k].astype("int32") - merged["anchor"]) > 1).mean())
        for k in ("guide", "verified")
    }
    better = {k: int((v < per_mode["anchor"] - 1e-9).sum()) for k, v in per_mode.items() if k != "anchor"}
    row = {
        "scene": source.name,
        "anchor": refs[0],
        "white": white,
        "strength": args.strength,
        "eligible_by_endpoint": endpoints,
        "blocks_per_endpoint": 108,
        "rmse_dn": score,
        "unsmoothed_rmse_dn": raw_score,
        "endpoint_rmse_dn": endpoint_score,
        "shifted_anchor_rmse_dn": float(np.sqrt(np.mean([b["shifted_anchor_mse_dn2"] for b in samples]))),
        "blocks_improved": better,
        "full_frame_change_over_1_dn": delta,
        "fields": fields,
    }
    (dest / "scores.json").write_text(json.dumps(samples, indent=2) + "\n")
    (dest / "result.json").write_text(json.dumps(row, indent=2) + "\n")
    print(source.name, endpoints, score, flush=True)
    return row


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("decoder", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("bursts", type=Path, nargs="+")
    p.add_argument("--strength", type=int, default=13)
    p.add_argument("--score-only", action="store_true", help="Re-evaluate existing exports")
    a = p.parse_args()
    rows = [camera(a, folder) for folder in a.bursts]
    (a.output / "camera.json").write_text(json.dumps(rows, indent=2) + "\n")
