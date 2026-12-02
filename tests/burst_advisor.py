"""Exercise diagnosis, the Electron wire client and real RAW exports on known scenes."""

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

from background_recovery import unpack, write_dng
from foliage_motion import make_burst

sys.path.insert(0, str(Path(__file__).resolve().parent / "static_guide"))
from study import chart, decode, generate

ROOT = Path(__file__).resolve().parents[1]


def analyze(worker, folder, *options):
    proc = subprocess.run(
        [
            "node",
            ROOT / "electron/scripts/analyze-burst.cjs",
            "--worker",
            worker,
            "--json",
            *options,
            folder,
        ],
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(proc.stdout)


def input_series(folder, kind):
    folder.mkdir()
    truth, _ = chart("fractional", 67, 3)
    for f in range(7):
        signal = truth
        if kind == "flat":
            signal = np.full(truth.shape, 190.0)
        if kind == "blur" and f == 3:
            # Even offsets preserve the physical CFA phase during the blur.
            signal = sum(np.roll(truth, 2 * i, axis=1) for i in range(-4, 5)) / 9
        if kind == "flicker" and f % 2:
            signal = 64 + 1.22 * (truth - 64)
        random = np.random.default_rng(1759 + f)
        raw = np.rint(
            signal + random.normal(size=truth.shape) * np.sqrt(16 + 0.1 * (signal - 64))
        )
        write_dng(folder / f"Frame {f:02}.dng", raw.clip(0, 4095).astype("uint16"))


def verify_full_frame_motion(worker, decoder, root):
    # A 16x16 target moves between two positions 22 pixels apart, in the gap
    # between the original 12x9 diagnostic patches. All shots use identical
    # noise seeds across the paired controls but independent noise across time.
    base, _ = chart("fractional", 813, 3)
    truth = np.tile(base, (3, 3))[:1025, :1537]
    for kind in ("between", "red-corner", "hot-pixel", "weak-once", "weak-repeat", "weak-opposite"):
        folder = root / kind
        folder.mkdir()
        for f in range(7):
            signal = truth.copy()
            if kind == "between":
                cx = 768 + (11 if f % 2 else -11)
                signal[504:520, cx - 8:cx + 8] += 420
            elif kind == "red-corner" and f == 0:
                # The last 7x7 sensor pixels, only red, in a single non-anchor
                # frame. This exercises partial windows and the outermost RAW row.
                signal[-7::2, -7::2] += 420
            noise = np.random.default_rng(91271 + f).standard_normal(signal.shape)
            raw = np.rint(signal + noise * np.sqrt(16 + 0.10 * (signal - 64)))
            if kind == "hot-pixel":
                raw[512, 768] = 4095 if f % 2 else 0
            if kind.startswith("weak-"):
                # Isolate the recurrence threshold at a known noise level. A
                # coherent 18 DN change here scores between 6 and 8.
                corner = 464
                if f == 0 or (f == 1 and kind == "weak-repeat"):
                    corner += 18
                if f == 1 and kind == "weak-opposite":
                    corner -= 18
                raw[-7::2, -7::2] = corner
            write_dng(folder / f"Frame {f:02}.dng", raw.clip(0, 4095).astype("uint16"))

        quick = analyze(worker, folder, "--quick")
        scan = quick["fullFrameCheck"]
        assert scan["comparedFrames"] == 6 and scan["checkedWindows"] == 384 * 256, scan
        if kind in ("hot-pixel", "weak-once", "weak-opposite"):
            assert quick["recommendedStrength"] == 23 and scan["changedWindows"] == 0, quick
            continue
        assert quick["route"] == "motionProtectedHQ" and scan["changedWindows"] > 0, quick
        assert quick["settings"]["motionProtection"] and "recommendedStrength" not in quick
        if kind == "weak-repeat":
            assert 6 <= scan["witnesses"][0]["score"] < 8, scan
            continue
        export = ["--export", root / "recommended-motion"] if kind == "between" else []
        report = analyze(worker, folder, *export)
        assert report["fullFrameCheck"] == scan and report["route"] == quick["route"], report
        assert all("trailFraction" in p for p in [report["originalHQ22"], *report["probes"]]), report
        if kind == "red-corner":
            hit = scan["witnesses"][0]
            assert hit["frameIndex"] == 0 and hit["cfaPhase"] == 0, hit
            assert hit["area"]["x"] + 7 == 1537 and hit["area"]["y"] + 7 == 1025, hit
        else:
            assert report["referenceIndex"] == 3 and report["recommendedStrength"] in range(1, 23)
            average = analyze(worker, folder, "--quick", "--method", "average", "--export", root / "manual-average")

            def target_contrasts(result):
                raw, _ = decode(decoder, Path(result["exported"][0]))
                delta = (raw - truth) / 420
                return [delta[504:520, x - 8:x + 8].mean() for x in (757, 779)]

            left, right = target_contrasts(report)
            assert abs(left) < 0.10 and abs(1 - right) < 0.10, (left, right)
            left, right = target_contrasts(average)
            assert 0.45 < left < 0.68 and 0.32 < right < 0.55, (left, right)
    print("Full-frame motion, red border transient, weak recurring changes, hot pixel and manual average passed.", flush=True)


def verify(worker, decoder, root):
    root.mkdir(parents=True, exist_ok=True)
    for kind in ("tripod", "blur", "flat", "flicker"):
        folder = root / kind
        input_series(folder, kind)
        report = analyze(worker, folder, *([] if kind == "tripod" else ["--quick"]))
        if kind == "tripod":
            assert (
                report["route"] == "tripodAverage"
                and report["recommendedStrength"] == 23
            ), report
            assert report["fullFrameCheck"]["changedWindows"] == 0, report
            (probe,) = report["probes"]
            assert (
                0.25 < probe["noiseRatio"] < 0.60
                and 0.92 < probe["textureRatio"] < 1.08
            ), probe
        elif kind == "blur":
            assert report["referenceChanged"] and report["referenceIndex"] != 3, report
        else:
            assert (
                report["route"] == "review" and "recommendedStrength" not in report
            ), report
        print(kind, report["route"], report["referenceName"], flush=True)

    verify_full_frame_motion(worker, decoder, root)
    for motion in ("fractional", "rotation"):
        folder = root / motion
        generate(folder, motion, 67)
        report = analyze(worker, folder)
        assert report["route"] == "alignedHQ" and report["settings"]["staticDetail"], (
            report
        )
        assert "fullFrameCheck" not in report, report
        assert report["averageRetention"]["5"] < 0.8, report
        assert {1, 7, 13, 19, 22} <= {p["level"] for p in report["probes"]}, report
        print(motion, report["route"], report.get("comparisonRange"), flush=True)

    for amplitude in (0.8, 8.0):
        folder = root / f"sway-{amplitude}"
        truth, _, edge, shadow, _ = make_burst(
            folder, 7141, amplitude, 0.85, True, True
        )
        report = analyze(
            worker,
            folder,
            "--levels",
            "22",
            "--export",
            root / f"protected-{amplitude}",
        )
        assert report["route"] == "motionProtectedHQ", report
        assert (
            report["referenceIndex"] == 4 and report["originalHQ22"]["level"] == 22
        ), report
        original = analyze(
            worker,
            folder,
            "--quick",
            "--method",
            "hq",
            "--levels",
            "22",
            "--export",
            root / f"original-{amplitude}",
        )

        def rmse(data, area):
            plane, white = decode(decoder, Path(data["exported"][0]))
            assert white == 4095
            raw = unpack(plane).astype(float)
            return float(np.sqrt(np.mean((raw[area] - 64 - truth[area]) ** 2)))

        before, after = rmse(original, edge), rmse(report, edge)
        assert after < 0.8 * before and rmse(report, shadow) < 1.07 * rmse(
            original, shadow
        ), (before, after)
        print(
            folder.name,
            report["route"],
            f"edge RMSE {before:.2f} -> {after:.2f} DN",
            flush=True,
        )

    subprocess.run(
        ["node", ROOT / "tests/burst_advisor_wire.cjs", worker, root], check=True
    )
    legacy, white = decode(decoder, root / "legacy.dng")
    disabled, white_off = decode(decoder, root / "disabled.dng")
    assert white == white_off and np.array_equal(legacy, disabled)
    print("Worker comparison, preview, export and legacy RAW parity passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument(
        "decoder",
        type=Path,
        help="Adobe SDK fixture built by tests/build_stage1_fixture.py",
    )
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        verify(args.worker.resolve(), args.decoder.resolve(), Path(tmp))
