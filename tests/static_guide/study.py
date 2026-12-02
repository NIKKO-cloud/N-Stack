"""Compare the integer guide, a spatial cross-check and known integer geometry on calibrated RAW."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from background_recovery import write_dng


WIDTH, HEIGHT = 768, 512
CENTER = np.array([(WIDTH - 1) / 2, (HEIGHT - 1) / 2])
TRANSLATIONS = np.array(
    [[-4.4, 1.8], [2.3, -2.6], [0.7, 3.1], [0, 0], [-2.5, -1.3], [3.8, 1.2], [-0.8, 2.6]]
)
ANGLES = np.deg2rad([-0.52, 0.31, -0.24, 0, 0.45, -0.33, 0.18])
SEEDS = (17, 53, 101)
CONDITIONS = ("even", "fractional", "rotation", "dim-rotation")


def pose(condition, frame):
    t = TRANSLATIONS[frame]
    if condition == "even":
        t = 2 * np.rint(t / 2)
    a = ANGLES[frame] if "rotation" in condition else 0
    return t, np.array([[np.cos(a), -np.sin(a)], [np.sin(a), np.cos(a)]])


def world(p, condition, frame):
    t, r = pose(condition, frame)
    return (p - CENTER - t) @ r + CENTER


def displacement(p, condition, frame, anchor):
    t, r = pose(condition, frame)
    return (world(p, condition, anchor) - CENTER) @ r.T + CENTER + t - p


def render(p, condition, seed):
    # A single continuous scene sampled at every displaced physical photosite.
    x, y = p[..., 0], p[..., 1]
    rng = np.random.default_rng(seed)
    texture = np.zeros_like(x)
    for _ in range(22):
        angle, period, phase = rng.uniform(0, 2 * np.pi), rng.uniform(5, 52), rng.uniform(0, 2 * np.pi)
        texture += np.cos((x * np.cos(angle) + y * np.sin(angle)) * 2 * np.pi / period + phase)
    edge_distance = x - WIDTH * 0.23 - 0.31 * (y - HEIGHT * 0.75)
    edge = 0.5 + 0.5 * np.tanh(edge_distance / 1.2)
    grating = 100 * np.cos(x * 2 * np.pi / 7.4 + y * 0.052) + 16 * np.sin(y / 11)
    radiance = np.where(
        y < HEIGHT / 2,
        np.where(x < WIDTH / 2, 440 + 24 * texture, 450 + grating),
        np.where(x < WIDTH / 2, 280 + 370 * edge + 2 * texture, 65 + 2 * texture),
    )
    if condition == "dim-rotation":
        radiance *= 0.14
    return radiance, edge_distance


def chart(condition, seed, frame):
    y, x = np.indices((HEIGHT, WIDTH))
    p = world(np.stack((x, y), axis=-1), condition, frame)
    radiance, distance = render(p, condition, seed)
    gain = np.array([[0.78, 1.0], [0.97, 0.68]])[y % 2, x % 2]
    border = (x >= 32) & (x < WIDTH - 32) & (y >= 32) & (y < HEIGHT - 32)
    interior = border & (abs(p[..., 0] - WIDTH / 2) > 8) & (abs(p[..., 1] - HEIGHT / 2) > 8)
    top, left = p[..., 1] < HEIGHT / 2, p[..., 0] < WIDTH / 2
    masks = {
        "all": interior,
        "texture": interior & top & left,
        "periodic": interior & top & ~left,
        "edge": interior & ~top & left & (abs(distance) <= 4),
        "shadow": interior & ~top & ~left,
    }
    return 64 + gain * radiance, masks


def generate(folder, condition, seed):
    folder.mkdir(parents=True, exist_ok=True)
    for f in range(len(TRANSLATIONS)):
        truth, _ = chart(condition, seed, f)
        rng = np.random.default_rng(seed * 100 + f)
        noise = rng.normal(size=truth.shape) * np.sqrt(16 + 0.10 * (truth - 64))
        write_dng(folder / f"Frame {f:02}.dng", np.rint(truth + noise).clip(0, 4095).astype("uint16"))


def edge_width(raw, condition, anchor):
    # Slanted-edge 10--90% width in native pixels, along its normal in world coordinates.
    y, x = np.indices(raw.shape)
    p = world(np.stack((x, y), axis=-1), condition, anchor)
    d = (p[..., 0] - WIDTH * 0.23 - 0.31 * (p[..., 1] - HEIGHT * 0.75)) / np.hypot(1, 0.31)
    use = (p[..., 1] > HEIGHT / 2 + 24) & (p[..., 1] < HEIGHT - 32) & (abs(d) < 7)
    scale = 0.14 if condition == "dim-rotation" else 1.0
    gain = np.array([[0.78, 1.0], [0.97, 0.68]])[y[use] % 2, x[use] % 2]
    light = ((raw[use].astype(float) - 64) / (scale * gain) - 280) / 370
    bins = np.linspace(-7, 7, 57)
    sums = np.histogram(d[use], bins, weights=light)[0]
    counts = np.histogram(d[use], bins)[0]
    ok = counts > 0
    profile = np.maximum.accumulate(sums[ok] / counts[ok])
    low, high = np.interp([0.1, 0.9], profile, ((bins[:-1] + bins[1:]) / 2)[ok])
    return float(high - low)


def decode(decoder, path):
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "plane.u16"
        out = subprocess.run([decoder, "read", path, binary], capture_output=True, text=True, check=True)
        w, h, white = map(int, out.stdout.splitlines()[-1].split()[:3])
        return np.fromfile(binary, "<u2").reshape(h, w), white


def export(cli, folder, dest, name, strength=13, dump=False, replay=None):
    dest.mkdir(parents=True, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if k not in ("GUIDE_VERIFY", "GUIDE_FIELDS", "GUIDE_REPLAY")}
    if dump:
        (dest / "fields").mkdir(exist_ok=True)
        env["GUIDE_FIELDS"] = str(dest / "fields")
    if name == "verified":
        env["GUIDE_VERIFY"] = "1"
    if replay:
        env["GUIDE_REPLAY"] = str(replay)
    mode = "anchor-hq" if name == "anchor" else "guided-hq"
    run = subprocess.run(
        [cli, mode, folder, dest, str(strength), "Off"], env=env, capture_output=True, text=True
    )
    (dest / "run.log").write_text(run.stdout + run.stderr)
    if run.returncode:
        raise RuntimeError(f"{name}: {run.stderr[-1500:]}")
    path = Path(run.stdout.strip().splitlines()[-1])
    if not path.is_file():
        raise ValueError(f"Missing output {path}")
    return path


def read_field(path):
    data = path.read_bytes()
    w, h, px, py, step, ref = np.frombuffer(data, "<i4", 6).tolist()
    pair = np.frombuffer(data[24:], "<i2").reshape(2, h, w, 2)
    y, x = np.indices((h, w))
    xy = (np.stack((x, y), axis=-1) + 1) * (2 * step) - np.array([px, py])
    return ref, xy, step, pair


def geometry(folder, condition, anchor, oracle=None):
    if oracle:
        oracle.mkdir(exist_ok=True)
    errors, updates, eligibility = [], [], []
    zones = {
        k: {"nodes": 0, "changed": 0, "better": 0, "worse": 0}
        for k in ("texture", "periodic", "edge_quadrant", "shadow")
    }
    paths = sorted(folder.glob("*.bin"))
    assert len(paths) == 4 * (len(TRANSLATIONS) - 1)
    for path in paths:
        f = int(re.fullmatch(r"p[1-4]-f(\d+)", path.stem)[1])
        ref, xy, step, fields = read_field(path)
        assert ref == anchor
        truth = displacement(xy, condition, f, ref)
        ideal = np.rint(truth / 2).astype("<i2")
        if oracle:
            ideal.tofile(oracle / (path.stem + ".i16"))
        mask = ((xy >= 2 * step + 5) & (xy < [WIDTH - 2 * step - 5, HEIGHT - 2 * step - 5])).all(-1)
        values = np.stack([fields[0], fields[1], ideal])
        distance = np.linalg.norm(2 * values - truth, axis=-1)
        altered = (fields[0] != fields[1]).any(-1)
        errors.append(distance[:, mask])
        updates.append(altered[mask])
        p = world(xy, condition, anchor)
        left, right = p[..., 0] < WIDTH / 2 - 18, p[..., 0] > WIDTH / 2 + 18
        top, bottom = p[..., 1] < HEIGHT / 2 - 18, p[..., 1] > HEIGHT / 2 + 18
        for key, region in zip(zones, (left & top, right & top, left & bottom, right & bottom)):
            area = region & mask
            delta = (distance[1] - distance[0])[area & altered]
            zones[key]["nodes"] += int(area.sum())
            zones[key]["changed"] += len(delta)
            zones[key]["better"] += int((delta < -1e-5).sum())
            zones[key]["worse"] += int((delta > 1e-5).sum())
        same = np.zeros(mask.shape, dtype=int)
        # Evaluated only inside full tiles where no clamping is required.
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                same += (np.roll(fields[0], (dy, dx), (0, 1)) == fields[0]).all(-1)
        eligibility.append((same < 7)[mask])
    a, b, ideal = np.concatenate(errors, axis=1)
    changed = np.concatenate(updates)
    diff = (b - a)[changed]
    return {
        "nodes": len(a),
        "eligible": int(np.concatenate(eligibility).sum()),
        "changed": int(changed.sum()),
        "better": int((diff < -1e-5).sum()),
        "worse": int((diff > 1e-5).sum()),
        "tied": int((abs(diff) <= 1e-5).sum()),
        "mean_epe": [float(v.mean()) for v in (a, b, ideal)],
        "p90_epe": [float(np.percentile(v, 90)) for v in (a, b, ideal)],
        "regions": zones,
    }


def measure(args, condition, seed):
    dest = args.output / f"{condition}-{seed}"
    folder = dest / "input"
    generate(folder, condition, seed)
    anchors, stats = [], {}
    for name in ("anchor", "guide", "verified", "oracle"):
        out = dest / name
        path = export(
            args.cli,
            folder,
            out,
            name,
            args.strength,
            dump=name in ("guide", "verified"),
            replay=dest / "known" if name == "oracle" else None,
        )
        anchors.append(int(re.search(r"Frame (\d+)", path.name)[1]))
        anchor = anchors[-1]
        if len(set(anchors)) != 1:
            raise ValueError("Anchor changed within paired measurements")
        raw, white = decode(args.decoder, path)
        assert white == 4095 and raw.shape == (HEIGHT, WIDTH)
        truth, masks = chart(condition, seed, anchor)
        residual = raw.astype(float) - truth
        stats[name] = {
            "rmse_dn": {k: float(np.sqrt((residual[m] ** 2).mean())) for k, m in masks.items()},
            "edge_10_90_px": edge_width(raw, condition, anchor),
        }
        if name in ("guide", "verified"):
            stats[name]["field"] = geometry(
                out / "fields", condition, anchor, dest / "known" if name == "guide" else None
            )
    row = {
        "condition": condition,
        "seed": seed,
        "anchor": anchor,
        "truth_edge_10_90_px": edge_width(truth, condition, anchor),
        "variants": stats,
    }
    (dest / "result.json").write_text(json.dumps(row, indent=2) + "\n")
    print(
        condition,
        seed,
        "anchor",
        anchor,
        "RMSE",
        [round(v["rmse_dn"]["all"], 3) for v in stats.values()],
        flush=True,
    )
    return row


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("decoder", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--strength", type=int, default=13)
    p.add_argument("--seeds", nargs="+", type=int, default=SEEDS)
    p.add_argument("--conditions", nargs="+", choices=CONDITIONS, default=CONDITIONS)
    a = p.parse_args()
    rows = [measure(a, c, s) for c in a.conditions for s in a.seeds]
    (a.output / "synthetic.json").write_text(
        json.dumps({"strength": a.strength, "runs": rows}, indent=2) + "\n"
    )


if __name__ == "__main__":
    main()
