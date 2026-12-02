"""Collect the paired runs and render the two high-strength comparisons."""

import argparse
import json
from pathlib import Path

import numpy as np

from study import CONDITIONS, SEEDS, geometry


def load(path):
    return json.loads(path.read_text())


def collect(root, source_revision):
    runs = []
    flow = {(r["condition"], r["seed"]): r["variants"] for r in load(root / "synth13/subpixel.json")}
    for condition in CONDITIONS:
        for seed in SEEDS:
            burst = f"{condition}-{seed}"
            low = load(root / "synth13" / burst / "result.json")
            high = load(root / "synth22" / burst / "result.json")
            assert low["anchor"] == high["anchor"]
            fields = {}
            for name in ("guide", "verified"):
                a = root / "synth13" / burst / name / "fields"
                b = root / "synth22" / burst / name / "fields"
                assert all(p.read_bytes() == (b / p.name).read_bytes() for p in a.glob("*.bin"))
                fields[name] = geometry(a, condition, low["anchor"])
            row = {
                "condition": condition,
                "seed": seed,
                "anchor": low["anchor"],
                "truth_edge_10_90_px": low["truth_edge_10_90_px"],
                "integer_fields": fields,
                "subpixel_pass3": flow[condition, seed],
            }
            for strength, item in ((13, low), (22, high)):
                row[f"q{strength}"] = {
                    k: {m: s for m, s in v.items() if m != "field"} for k, v in item["variants"].items()
                }
            runs.append(row)
    native = {}
    for strength in (13, 22):
        for source in ("camera", "new"):
            for row in load(root / f"{source}{strength}/camera.json"):
                scene = row["scene"]
                record = native.setdefault(scene, {"scene": scene, "new_scene": source == "new"})
                record[f"q{strength}"] = row
    return {
        "source_revision": source_revision,
        "synthetic": runs,
        "camera": list(native.values()),
        "release_parity": load(root / "parity/sensors.json")
        if (root / "parity/sensors.json").exists()
        else None,
    }


def plot(data, dest, font):
    import pypdfium2 as pdfium
    from reportlab.graphics import renderPDF
    from reportlab.graphics.charts.barcharts import VerticalBarChart
    from reportlab.graphics.shapes import Drawing, Rect, String
    from reportlab.lib.colors import HexColor
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont

    pdfmetrics.registerFont(TTFont("StudyCJK", str(font), subfontIndex=0))
    drawn = Drawing(835, 295)
    ink, muted = "#24394a", "#526575"
    colors = ["#2168a2", "#d88832"]

    def label(x, y, text, size=12, color=ink):
        drawn.add(String(x, y, text, fontName="StudyCJK", fontSize=size, fillColor=HexColor(color)))

    def bars(x, width, scale, categories, values):
        chart = VerticalBarChart()
        chart.x, chart.y, chart.width, chart.height = x, 45, width, 138
        chart.data = values
        chart.categoryAxis.categoryNames = categories
        chart.categoryAxis.joinAxisMode = "bottom"
        chart.valueAxis.valueMin, chart.valueAxis.valueMax, chart.valueAxis.valueStep = scale
        chart.valueAxis.visibleGrid = True
        chart.valueAxis.gridStrokeColor = HexColor("#dde4e8")
        chart.valueAxis.gridStrokeWidth = 0.6
        chart.categoryAxis.labels.fontName = chart.valueAxis.labels.fontName = "StudyCJK"
        chart.categoryAxis.labels.fontSize = chart.valueAxis.labels.fontSize = 9
        chart.categoryAxis.labels.fillColor = chart.valueAxis.labels.fillColor = HexColor(muted)
        chart.categoryAxis.strokeColor = chart.valueAxis.strokeColor = HexColor("#a5b4bf")
        for i, color in enumerate(colors):
            chart.bars[i].fillColor = HexColor(color)
            chart.bars[i].strokeColor = None
        drawn.add(chart)

    drawn.add(Rect(0, 0, 835, 295, fillColor=HexColor("#ffffff"), strokeColor=None))
    label(23, 265, "静止区域多帧细调的收益与代价", 19)
    label(23, 243, "降噪强度 22，同一主帧、相同的 HQ 融合设置。两图均以仅选主帧的 HQ 为零点。", 10, muted)
    for x, text, color in zip((552, 682), ("现有多帧细调", "增加独立采样点复核"), colors):
        drawn.add(Rect(x, 265, 11, 8, fillColor=HexColor(color), strokeColor=None))
        label(x + 16, 264, text, 9)
    label(25, 213, "实拍留帧预测误差", 14)
    label(25, 195, "RMSE 相对变化（%），越低越好", 10, muted)
    label(440, 213, "受控斜边的宽度变化", 14)
    label(440, 195, "10% 到 90% 的过渡宽度差（RAW 像素），正值表示边缘变宽", 10, muted)
    native = data["camera"]
    values = [
        [100 * (r["q22"]["rmse_dn"][k] / r["q22"]["rmse_dn"]["anchor"] - 1) for r in native]
        for k in ("guide", "verified")
    ]
    bars(52, 335, (-1, 1.5, 0.5), [r["scene"].split("_")[0] for r in native], values)
    values = [
        [
            np.mean(
                [
                    r["q22"][k]["edge_10_90_px"] - r["q22"]["anchor"]["edge_10_90_px"]
                    for r in data["synthetic"]
                    if r["condition"] == c
                ]
            )
            for c in CONDITIONS
        ]
        for k in ("guide", "verified")
    ]
    bars(465, 338, (-0.1, 0.4, 0.1), ["整格平移", "亚像素平移", "平移加旋转", "暗光加旋转"], values)
    label(25, 11, "五组原生连拍，每组两帧独立留出。", 9, muted)
    label(440, 11, "每种相机运动使用三组纹理与噪声种子。", 9, muted)
    pdf = pdfium.PdfDocument(renderPDF.drawToString(drawn))
    pdf[0].render(scale=2).to_pil().save(dest)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("root", type=Path)
    p.add_argument("json", type=Path)
    p.add_argument("--source-revision", help="Commit used to build the instrumented CLI.")
    p.add_argument("--figure", type=Path)
    p.add_argument("--font", type=Path, default=Path("/System/Library/Fonts/STHeiti Medium.ttc"))
    a = p.parse_args()
    data = collect(a.root, a.source_revision)
    a.json.write_text(json.dumps(data, indent=2) + "\n")
    if a.figure:
        plot(data, a.figure, a.font)
