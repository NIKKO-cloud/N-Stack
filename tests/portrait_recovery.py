"""Regression for contradictory eye states and a non-face transient in the same burst."""

import argparse
import json
from pathlib import Path
import re

import numpy as np
from PIL import Image

from background_recovery import pack, run, write_dng


def portrait(cli, root, rotated, photo):
    with Image.open(photo) as img:
        w, h = img.size
        crop = (
            img.crop((int(0.30 * w), int(0.16 * h), int(0.76 * w), int(0.46 * h)))
            .convert("RGB")
            .resize((320, 320))
        )
    rgb = np.asarray(crop).astype(float) / 255
    scene = 350 + 1400 * rgb[..., [0, 1, 1, 2]] ** 2
    y, x = np.indices((320, 320))
    # Eye centre independently annotated on the gallery portrait.
    eye = np.clip(2 - ((x - 181) / 3.5) ** 2 - ((y - 162) / 2.6) ** 2, 0, 1)
    spot = np.clip(2 - ((x - 265) / 3.5) ** 2 - ((y - 286) / 2.6) ** 2, 0, 1)
    scene[(x - 265) ** 2 + (y - 286) ** 2 < 14**2] = [700, 760, 760, 680]
    source = root / "input"
    source.mkdir(parents=True, exist_ok=True)
    for i in range(7):
        rng = np.random.default_rng(933 + i)
        noise = rng.normal(size=scene.shape) * np.sqrt(16 + 0.1 * scene)
        transient = 145 * (eye + spot)[..., None] if i in [2, 3, 4] else 0
        frame = np.rint(64 + scene + noise - transient).clip(0, 4095).astype(np.uint16)
        if rotated:
            frame = np.rot90(frame)
        write_dng(source / f"Frame {i:02}.dng", pack(frame), orientation=6 if rotated else 1)
    out, anchor = run(cli, "clean", source, root)
    if rotated:
        out = np.rot90(out, -1)
    log = (root / "clean.log").read_text()
    metrics = {
        "anchor": anchor,
        "eye_regions": int(re.search(r"(\d+) detected eye regions", log)[1]),
        "eye_anchor_error_pct": round(
            float(100 * np.mean(abs(out[eye == 1] - 64 - scene[eye == 1] + 145)) / 145), 2
        ),
        "background_spot_error_pct": round(
            float(100 * np.mean(abs(out[spot == 1] - 64 - scene[spot == 1])) / 145), 2
        ),
    }
    print(root.name, metrics, flush=True)
    (root / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    assert anchor in [2, 3, 4] and metrics["eye_regions"] >= 2
    assert metrics["eye_anchor_error_pct"] < 15 and metrics["background_spot_error_pct"] < 10


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--source", type=Path, help="Path to the annotated jozef.jpg from Burst Photo v1.7.")
    args = parser.parse_args()
    project = Path(__file__).resolve().parents[1]
    asset = Path("docs/assets/images/gallery/jozef.jpg")
    photo = args.source or next((p for p in (project / "vendor/burst-photo" / asset, project / asset) if p.is_file()), None)
    if photo is None or not photo.is_file():
        parser.error("Initialize the upstream submodule or pass --source pointing to its gallery/jozef.jpg.")
    for rotated in (False, True):
        portrait(args.cli, args.directory / ("right" if rotated else "upright"), rotated, photo)
