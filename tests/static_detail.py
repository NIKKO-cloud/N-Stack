"""End-to-end tests for --static-detail. Supply the CLI, SDK stage1_fixture and an output directory."""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent / "static_guide"))
from study import TRANSLATIONS, chart, decode, edge_width, generate
from camera import predict
from background_recovery import unpack, write_dng
from foliage_motion import make_burst


def pair(args, folder, dest, mode, strength):
    outputs = []
    refs = []
    times = []
    for enabled in (False, True):
        target = dest / ("on" if enabled else "off")
        target.mkdir(parents=True, exist_ok=True)
        cmd = [args.cli, mode, folder, target, str(strength), "Off"]
        if enabled:
            cmd.append("--static-detail")
        run = subprocess.run(cmd, capture_output=True, text=True)
        (target / "run.log").write_text(run.stdout + run.stderr)
        if run.returncode:
            raise RuntimeError(run.stderr[-1500:])
        path = Path(run.stdout.strip().splitlines()[-1])
        assert ("_static-detail" in path.stem) == enabled
        refs.append(path.name.split("_merged_")[0])
        outputs.append(decode(args.decoder, path)[0])
        times.append(float(re.search(r"Total processing time for \d+ images:\s*([\d.]+)", run.stdout)[1]))
    assert refs[0] == refs[1]
    return outputs, refs[0], times


def chart_test(args, condition, seed):
    folder = args.output / f"{condition}-{seed}"
    generate(folder / "input", condition, seed)
    rows = []
    for strength in args.strengths:
        planes, ref, times = pair(args, folder / "input", folder / str(strength), "anchor-hq", strength)
        anchor = int(ref.split()[-1])
        truth, masks = chart(condition, seed, anchor)
        rmse = {
            k: [float(np.sqrt(np.mean((v[m] - truth[m]) ** 2))) for v in planes] for k, m in masks.items()
        }
        widths = [edge_width(raw, condition, anchor) for raw in planes]
        if condition == "fractional" and seed in (17, 53, 101, 227) and strength in (13, 22):
            assert rmse["texture"][1] < rmse["texture"][0], (seed, strength, rmse["texture"])
            assert widths[1] <= widths[0] + 0.05, (seed, strength, widths)
        rows.append(
            dict(
                condition=condition,
                seed=seed,
                strength=strength,
                anchor=anchor,
                rmse_dn=rmse,
                edge_width_px=widths,
                seconds=times,
            )
        )
        print(condition, seed, strength, "texture", np.round(rmse["texture"], 4), flush=True)
    return rows


def ambiguity_test(args, pattern):
    dest = args.output / pattern
    folder = dest / "input"
    folder.mkdir(parents=True, exist_ok=True)
    y, x = np.indices((384, 512))
    gains = np.array([[0.78, 1], [0.97, 0.68]])[y % 2, x % 2]
    shifts = [(-1.1, 2.2), (0.6, -0.4), (0, 0), (-1.5, 0.7), (2.2, 1.4)]
    for f, (dx, dy) in enumerate(shifts):
        u, v = x - dx, y - dy
        if pattern.startswith("checker"):
            pitch = 12.6 if pattern == "checker-fractional" else 12
            texture = np.tanh(2 * np.cos(2 * np.pi * u / pitch) * np.cos(2 * np.pi * v / pitch))
        elif pattern == "diagonal":
            texture = np.tanh((u - v - 65) / 2)
        else:
            texture = 0
        signal = (350 + 130 * texture) * gains
        noise = np.random.default_rng(3407 + f).normal(size=x.shape) * np.sqrt(16 + 0.1 * signal)
        write_dng(folder / f"Frame {f:02}.dng", np.rint(64 + signal + noise).astype(np.uint16))
    planes, _, _ = pair(args, folder, dest, "hq", 22)
    changed = int(np.count_nonzero(planes[0] != planes[1]))
    assert changed == 0, (pattern, changed)
    return {"pattern": pattern, "changed_pixels": changed, "pixels": int(x.size)}


def foliage_test(args, amplitude):
    dest = args.output / f"foliage-{amplitude}"
    truth, trail, edge, shadow, _ = make_burst(dest / "input", 9127, amplitude, 1, True, True)
    planes, ref, _ = pair(args, dest / "input", dest, "motion-hq", 22)
    assert int(ref.split()[-1]) == 4
    error = [unpack(v).astype(float) - 64 - truth for v in planes]

    def rms(e, mask):
        return float(np.sqrt(np.mean(e[mask] ** 2)))

    metrics = {
        "amplitude": amplitude,
        "edge_dn": [rms(e, edge) for e in error],
        "shadow_dn": [rms(e, shadow) for e in error],
        "trail_pct": [float(100 * np.sum(e[edge] * trail[edge]) / np.sum(trail[edge] ** 2)) for e in error],
    }
    assert metrics["edge_dn"][1] <= metrics["edge_dn"][0] + 0.02
    assert abs(metrics["trail_pct"][1]) <= abs(metrics["trail_pct"][0]) + 0.1
    return metrics


def moving_texture_test(args):
    # A uniquely textured object can itself yield excellent corner tracks. Its
    # motion disagrees with the surrounding, independently trackable background.
    dest = args.output / "moving-texture"
    folder = dest / "input"
    folder.mkdir(parents=True, exist_ok=True)
    y, x = np.indices((384, 512))
    gains = np.array([[0.78, 1], [0.97, 0.68]])[y % 2, x % 2]
    shifts = [(-3.2, 1.4), (2.4, -1.7), (-0.7, 1.3), (0, 0), (1.4, 0.7), (2.7, -2.2), (-1.3, -1.7)]
    motion = [-12, -7, -3, 0, 3, 7, 12]
    rng = np.random.default_rng(893)
    waves = rng.uniform([0.07, -0.5, 0], [0.6, 0.5, 6.28], size=(15, 3))
    for f, (dx, dy) in enumerate(shifts):
        u, v = x - dx, y - dy
        slide = u - motion[f]
        mask = (abs(slide - 254) < 36) & (abs(v - 187) < 39)
        base = 430 + sum(19 * np.cos(a * u + b * v + c) for a, b, c in waves)
        object_signal = 270 + sum(17 * np.sin(a * v - b * slide + c) for a, b, c in waves)
        signal = gains * np.where(mask, object_signal, base)
        if f == 3:
            truth = signal + 64
        noisy = np.rint(64 + signal + rng.normal(size=x.shape) * np.sqrt(16 + 0.1 * signal))
        write_dng(folder / f"Frame {f:02}.dng", noisy.astype(np.uint16))
    outputs, ref, _ = pair(args, folder, dest, "motion-hq", 22)
    assert int(ref.split()[-1]) == 3
    inside = (abs(x - 254) < 31) & (abs(y - 187) < 34)
    boundary = (abs(x - 254) < 49) & (abs(y - 187) < 44) & ~inside
    wall = (x > 45) & (x < 165) & (y > 45) & (y < 335)
    metrics = {}
    for name, region in (("foreground", inside), ("boundary", boundary), ("static", wall)):
        metrics[name] = {
            "rmse_dn": [float(np.mean((v[region] - truth[region]) ** 2) ** 0.5) for v in outputs],
            "changed_samples": int(np.count_nonzero(outputs[0][region] != outputs[1][region])),
            "samples": int(region.sum()),
        }
    assert metrics["static"]["changed_samples"] > 0
    assert metrics["static"]["rmse_dn"][1] < metrics["static"]["rmse_dn"][0]
    assert metrics["foreground"]["changed_samples"] == 0
    assert metrics["boundary"]["changed_samples"] == 0
    return metrics


def sensor_test(args):
    # Non-tile-aligned size gives odd padding in both axes. One CFA phase clips
    # in the bright patch and the DNGs omit NoiseProfile to exercise estimation.
    dest = args.output / "three-frame-sensor"
    folder = dest / "input"
    folder.mkdir(parents=True, exist_ok=True)
    y, x = np.indices((386, 514))
    gain = np.array([[0.78, 1.0], [0.97, 0.68]])[y % 2, x % 2]
    moves = [(-1.4, 2.3), (0, 0), (2.7, -1.2)]
    for f, (dx, dy) in enumerate(moves):
        u, v = x - dx, y - dy
        signal = gain * (560 + 95 * np.sin(u / 4.2) + 130 * np.cos((u + v) / 8.3) + 120 * np.sin(v / 6.5))
        highlight = (u > 180) & (u < 335) & (v > 100) & (v < 250)
        signal += gain * highlight * 3700
        rng = np.random.default_rng(1049 + f)
        raw = np.rint(64 + signal + rng.normal(size=x.shape) * np.sqrt(16 + 0.1 * signal))
        write_dng(folder / f"Frame {f:02}.dng", raw.clip(0, 4095).astype(np.uint16), profile=False)
    planes, ref, _ = pair(args, folder, dest, "hq", 13)
    assert ref == "Frame 01" and all(v.shape == x.shape for v in planes)
    core = (x > 205) & (x < 309) & (y > 125) & (y < 225)
    changed = int(np.count_nonzero(planes[0][core] != planes[1][core]))
    assert changed == 0
    return {"frames": 3, "width": x.shape[1], "height": x.shape[0], "changed_highlight_samples": changed}


def stroke_figure(truth, planes, path):
    from PIL import Image, ImageDraw, ImageFont

    def green(raw):
        cells = unpack(raw.astype(float))
        return cells[66:114, 108:180, 1:3].mean(axis=2)

    ref = green(truth)
    crops = [ref, *(green(v) for v in planes)]
    canvas = Image.new("RGB", (948, 520), "white")
    draw = ImageDraw.Draw(canvas)
    title = ImageFont.load_default(size=21)
    label = ImageFont.load_default(size=15)
    for col, (crop, name) in enumerate(zip(crops, ("Known signal", "HQ 22", "HQ 22 + static detail"))):
        x = 24 + col * 306
        draw.text((x, 13), name, font=title, fill="black")
        fields = [(crop, 200, 600, 48)]
        if col:
            fields.append((np.abs(crop - ref), 0, 30, 288))
        for values, lo, hi, y in fields:
            gray = np.rint(255 * np.clip((values - lo) / (hi - lo), 0, 1)).astype(np.uint8)
            panel = Image.fromarray(gray).resize((288, 192), Image.Resampling.NEAREST)
            canvas.paste(panel, (x, y))
    draw.text((24, 260), "Absolute error", font=title, fill="black")
    draw.multiline_text(
        (24, 294),
        "Crop from the same RAW area\nMean of the two green samples\nin each Bayer cell",
        font=label,
        fill="black",
        spacing=5,
    )
    ramp = Image.fromarray(np.arange(256, dtype=np.uint8).reshape(1, 256)).resize((220, 18))
    canvas.paste(ramp, (24, 379))
    draw.text((24, 404), "0 DN", font=label, fill="black")
    draw.text((195, 404), "30+ DN", font=label, fill="black")
    draw.text(
        (24, 490),
        "The upper row uses a fixed linear display range of 200 to 600 DN. Brighter pixels below indicate larger error.",
        font=label,
        fill="black",
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(path)


def stroke_test(args):
    # Known geometry of 十, 中, 木 and an L corner. The algorithm only sees RAW.
    box = [(7, 9, 26, 9), (26, 9, 26, 24), (26, 24, 7, 24), (7, 24, 7, 9)]
    glyphs = [
        ([(4, 14, 29, 14), (16, 3, 16, 30)], [(16, 14)], []),
        (box + [(16, 3, 16, 30)], [(16, 9), (16, 24)], [(7, 9), (26, 9), (26, 24), (7, 24)]),
        ([(4, 12, 29, 12), (16, 3, 16, 30), (16, 12, 4, 27), (16, 12, 29, 27)], [(16, 12)], []),
        ([(7, 4, 7, 26), (7, 26, 29, 26)], [], [(7, 26)]),
    ]
    dest = args.output / "stroke-junctions"
    folder = dest / "input"
    folder.mkdir(parents=True, exist_ok=True)
    y, x = np.indices((384, 576))
    gains = np.array([[0.78, 1.0], [0.97, 0.68]])[y % 2, x % 2]
    rng = np.random.default_rng(7219)
    glyph_ids = rng.integers(0, len(glyphs), size=(12, 18))
    scales = rng.uniform(0.89, 1.06, size=glyph_ids.shape)

    def render(dx, dy):
        u, v = x - dx, y - dy
        col, row = np.floor(u / 36).astype(int), np.floor(v / 36).astype(int)
        scale = scales[row, col]
        a, b = (u % 36 - 16) / scale + 16, (v % 36 - 16) / scale + 16
        ink = np.zeros_like(u)
        masks = {k: np.zeros(u.shape, dtype=bool) for k in ("crossings", "corners")}
        for i, (lines, crosses, corners) in enumerate(glyphs):
            keep = (row >= 1) & (row < 9) & (col >= 1) & (col < 15) & (glyph_ids[row, col] == i)
            for x1, y1, x2, y2 in lines:
                vx, vy = x2 - x1, y2 - y1
                t = np.clip(((a - x1) * vx + (b - y1) * vy) / (vx * vx + vy * vy), 0, 1)
                distance = np.hypot(a - x1 - t * vx, b - y1 - t * vy) * scale
                opacity = (1 + np.tanh((2.1 - distance) / 1.2)) / 2
                ink = np.maximum(ink, np.where(keep, opacity, 0))
            for region, points in (("crossings", crosses), ("corners", corners)):
                for cx, cy in points:
                    masks[region] |= keep & (np.hypot(a - cx, b - cy) * scale <= 5)
        masks["blank"] = (v > 345) & (v < 373) & (u > 36) & (u < 540)
        return 64 + gains * (520 - 330 * ink), masks

    for f, (dx, dy) in enumerate(TRANSLATIONS):
        truth, _ = render(dx, dy)
        noise = rng.normal(size=x.shape) * np.sqrt(16 + 0.10 * (truth - 64))
        write_dng(folder / f"Frame {f:02}.dng", np.rint(truth + noise).astype(np.uint16))
    rows = []
    for strength in args.strengths:
        planes, ref, _ = pair(args, folder, dest / str(strength), "hq", strength)
        truth, masks = render(*TRANSLATIONS[int(ref.split()[-1])])
        regions = {
            k: {
                "samples": int(m.sum()),
                "changed_samples": int(np.count_nonzero(planes[0][m] != planes[1][m])),
                "rmse_dn": [float(np.mean((p[m] - truth[m]) ** 2) ** 0.5) for p in planes],
            }
            for k, m in masks.items()
        }
        if strength in (13, 22):
            assert regions["blank"]["changed_samples"] == 0
            for region in ("crossings", "corners"):
                before, after = regions[region]["rmse_dn"]
                assert after < before, (region, strength, before, after)
        if strength == 22 and args.stroke_figure:
            stroke_figure(truth, planes, args.stroke_figure)
        rows.append(dict(strength=strength, reference=ref, regions=regions))
    return rows


def native_test(args, burst):
    dest = args.output / burst.name
    inputs = dest / "input"
    inputs.mkdir(parents=True, exist_ok=True)
    files = sorted(burst.glob("payload_N*.dng"))[:7]
    assert len(files) == 7
    for path in files[1:6]:
        shutil.copyfile(path, inputs / path.name)
    assert sorted(p.name for p in inputs.glob("*.dng")) == [p.name for p in files[1:6]]
    rows = []
    for strength in args.strengths:
        planes, ref, times = pair(args, inputs, dest / str(strength), "anchor-hq", strength)
        anchor, white = decode(args.decoder, next(p for p in files if p.stem == ref))
        merged = {k: unpack(v) for k, v in zip(("anchor", "detail"), planes)}
        blocks = []
        for f in [0, 6]:
            hold, hold_white = decode(args.decoder, files[f])
            assert hold_white == white
            blocks.extend(predict(unpack(anchor), unpack(hold), merged, white))
        assert blocks
        scores = {k: float(np.sqrt(np.mean([b["mse_dn2"][k] for b in blocks]))) for k in merged}
        raw = {k: float(np.sqrt(np.mean([b["raw_mse_dn2"][k] for b in blocks]))) for k in merged}
        rows.append(
            dict(
                scene=burst.name,
                strength=strength,
                reference=ref,
                blocks=len(blocks),
                rmse_dn=scores,
                unsmoothed_rmse_dn=raw,
                seconds=times,
            )
        )
        print(burst.name, strength, scores, times, flush=True)
    return rows


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("cli", type=Path)
    p.add_argument("decoder", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--seeds", type=int, nargs="+", default=[17, 53, 101])
    p.add_argument("--strengths", type=int, nargs="+", default=[13, 22])
    p.add_argument(
        "--stroke-figure",
        type=Path,
        help="Write the strength-22 chart comparison as a PNG (requires Pillow).",
    )
    p.add_argument("--camera", type=Path, nargs="+")
    a = p.parse_args()
    a.output.mkdir(parents=True, exist_ok=True)
    if a.camera:
        result = {"camera": [r for path in a.camera for r in native_test(a, path)]}
    else:
        result = {
            "ambiguity": [
                ambiguity_test(a, p) for p in ("wall", "diagonal", "checker", "checker-fractional")
            ],
            "moving_texture": moving_texture_test(a),
            "sensor": sensor_test(a),
            "strokes": stroke_test(a),
            "foliage": [foliage_test(a, amp) for amp in (0.8, 8.0)],
            "charts": [
                r
                for c in ("even", "fractional", "rotation", "dim-rotation")
                for seed in a.seeds
                for r in chart_test(a, c, seed)
            ],
        }
    (a.output / "measurements.json").write_text(json.dumps(result, indent=2) + "\n")
