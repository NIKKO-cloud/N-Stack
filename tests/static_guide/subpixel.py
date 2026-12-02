"""Geometry-only ablation: identical local fits to the anchor or to all frame pairs."""

import argparse
import json
from itertools import combinations
from pathlib import Path

import numpy as np

from study import CONDITIONS, SEEDS, WIDTH, HEIGHT, decode, displacement, read_field, world
from camera import interpolate
from background_recovery import unpack


def planes(raw):
    light = unpack(raw).mean(-1, dtype=np.float64)
    for axis in (0, 1):
        light = (np.roll(light, 1, axis) + 2 * light + np.roll(light, -1, axis)) / 4
    gy, gx = np.gradient(light)
    return light, gx, gy


def fit_pair(a, b, pa, pb):
    # Symmetric sampling avoids privileging whichever image is interpolated.
    # Both endpoints keep the coarse field when the patch does not constrain 2-D motion.
    y, x = np.mgrid[-6:7, -6:7]
    x, y = x.ravel(), y.ravel()
    ax, ay = pa[:, 0, None] + x, pa[:, 1, None] + y
    bx, by = pb[:, 0, None] + x, pb[:, 1, None] + y
    delta = np.zeros_like(pa, dtype=float)
    for _ in range(3):
        dx, dy = delta[:, 0, None] / 2, delta[:, 1, None] / 2
        va, gax, gay = (interpolate(plane, ax - dx, ay - dy) for plane in a)
        vb, gbx, gby = (interpolate(plane, bx + dx, by + dy) for plane in b)
        gx, gy = (gax + gbx) / 2, (gay + gby) / 2
        residual = vb - va
        residual -= np.median(residual, axis=1, keepdims=True)
        gx -= gx.mean(1, keepdims=True)
        gy -= gy.mean(1, keepdims=True)
        sigma2 = (16 + 0.10 * np.maximum((va + vb).mean(1) / 2 - 64, 0)) / 4
        w = np.minimum(1, 1.5 * np.sqrt(sigma2[:, None]) / np.maximum(abs(residual), 1e-6))
        xx, yy, xy = (np.mean(w * v, axis=1) for v in (gx * gx, gy * gy, gx * gy))
        rx, ry = (np.mean(w * v * residual, axis=1) for v in (gx, gy))
        det = np.maximum(xx * yy - xy * xy, 1e-8)
        step = np.column_stack(((yy * rx - xy * ry) / det, (xx * ry - xy * rx) / det))
        delta = np.clip(delta - np.clip(step, -0.55, 0.55), -1, 1)
    # Normalized smaller eigenvalue tests both directions. Temporal residual suppresses bad pairs.
    minimum = (xx + yy - np.hypot(xx - yy, 2 * xy)) / 2
    reliable = (minimum > 0.10 * sigma2) & (np.max(abs(delta), axis=1) < 0.99)
    weight = np.where(
        reliable, np.minimum(16, minimum / sigma2) / (1 + np.median(abs(residual), axis=1) ** 2 / sigma2), 0
    )
    return delta, weight


def graph(pairs, ds, weights, n, anchor):
    frames = [i for i in range(n) if i != anchor]
    incidence = np.zeros((len(pairs), n))
    for e, (a, b) in enumerate(pairs):
        incidence[e, a], incidence[e, b] = -1, 1
    incidence = incidence[:, frames]
    w = weights.copy()
    for _ in range(2):
        lhs = np.einsum("ke,en,ej->nkj", incidence.T, w, incidence)
        rhs = np.einsum("ek,en,end->nkd", incidence, w, ds)
        # Disconnected components have no measured path to the anchor. Keep them at coarse.
        reachable = np.zeros((n, w.shape[1]), bool)
        reachable[anchor] = True
        for _ in range(n - 1):
            for e, (a, b) in enumerate(pairs):
                any_connected = (reachable[a] | reachable[b]) & (w[e] > 0)
                reachable[a] |= any_connected
                reachable[b] |= any_connected
        offset = np.linalg.solve(lhs + 1e-6 * np.eye(n - 1), rhs)
        offset *= reachable[frames].T[..., None]
        residual = np.linalg.norm(np.einsum("ef,nfd->end", incidence, offset) - ds, axis=2)
        w = weights * np.minimum(1, 0.25 / np.maximum(residual, 1e-8))
    out = np.zeros((n, w.shape[1], 2))
    out[frames] = offset.transpose(1, 0, 2).clip(-1, 1)
    return out


def evaluate(folder, condition, seed, decoder):
    raw = [planes(decode(decoder, path)[0]) for path in sorted((folder / "input").glob("*.dng"))]
    n = len(raw)
    records = sorted((folder / "guide" / "fields").glob("p3-f*.bin"))
    assert len(records) == n - 1
    anchor, xy, _, field = read_field(records[0])
    coarse = np.zeros((n, *field.shape[1:]), dtype=float)
    for path in records:
        f = int(path.stem.split("-f")[1])
        coarse[f] = read_field(path)[3][0]
    # Pass 3 only, score tiles whose seven sampled patches all have a 10-cell margin.
    centers = xy[None] / 2 + coarse
    inside = ((centers >= 10) & (centers < [WIDTH / 2 - 10, HEIGHT / 2 - 10])).all(axis=(0, 3))
    inside &= ((xy >= 37) & (xy < [WIDTH - 37, HEIGHT - 37])).all(-1)
    centers, coarse, xy = centers[:, inside], coarse[:, inside], xy[inside]
    truth = np.stack([displacement(xy, condition, f, anchor) for f in range(n)])
    pairs = list(combinations(range(n), 2))
    fits = [fit_pair(raw[a], raw[b], centers[a], centers[b]) for a, b in pairs]
    ds, weights = (np.stack(arrays) for arrays in zip(*fits))
    direct = np.zeros_like(coarse)
    for i, (a, b) in enumerate(pairs):
        if anchor in (a, b):
            direct[b if anchor == a else a] = (1 if anchor == a else -1) * ds[i] * (weights[i] > 0)[:, None]
    joint = graph(pairs, ds, weights, n, anchor)
    xy_world = world(xy, condition, anchor)
    rich = (xy_world[:, 0] < WIDTH / 2 - 18) & (xy_world[:, 1] < HEIGHT / 2 - 18)
    zones = {
        "all": np.ones(len(xy), bool),
        "texture": rich,
        "shadow": (xy_world[:, 0] > WIDTH / 2 + 18) & (xy_world[:, 1] > HEIGHT / 2 + 18),
    }
    others = np.arange(n) != anchor
    result = {}
    for name, delta in (("coarse", np.zeros_like(coarse)), ("single", direct), ("joint", joint)):
        errors = np.linalg.norm(2 * (coarse + delta) - truth, axis=-1)[others]
        result[name] = {}
        for zone, mask in zones.items():
            e = errors[:, mask]
            result[name][zone] = {
                "mean_px": float(e.mean()),
                "p90_px": float(np.percentile(e, 90)),
                "nodes": e.size,
                "updated": int((np.linalg.norm(delta[others][:, mask], axis=-1) > 1e-5).sum()),
            }
    return {"condition": condition, "seed": seed, "variants": result}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("decoder", type=Path)
    p.add_argument("synthetic", type=Path)
    a = p.parse_args()
    rows = []
    for condition in CONDITIONS:
        for seed in SEEDS:
            row = evaluate(a.synthetic / f"{condition}-{seed}", condition, seed, a.decoder)
            rows.append(row)
            print(
                condition,
                seed,
                [round(v["texture"]["mean_px"], 3) for v in row["variants"].values()],
                flush=True,
            )
    (a.synthetic / "subpixel.json").write_text(json.dumps(rows, indent=2) + "\n")
