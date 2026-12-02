"""Instrument a disposable source copy before building its cli scheme."""

import argparse
from pathlib import Path


def replace(path, needle, repl):
    text = path.read_text()
    if text.count(needle) != 1:
        raise ValueError(f"Unexpected source revision or already instrumented: {path} ({needle!r})")
    path.write_text(text.replace(needle, repl))


def instrument(root):
    here = Path(__file__).resolve().parent
    if root.resolve() == here.parents[1]:
        raise ValueError("Pass a disposable source copy")
    merge = root / "burstphoto" / "merge"
    shader = merge / "BackgroundRecovery.metal"
    signature = "texture2d<int, access::write> result [[texture(2)]], constant int *ids"
    replace(shader, signature, "texture2d<uint, access::read> referenceRaw [[texture(3)]], " + signature)
    write = "    result.write(int4(picked, 0, 0), gid);"
    replace(shader, write, (here / "verify.metal").read_text() + "\n" + write)
    host = merge / "BackgroundRecovery.swift"
    setup = "    let guideCount = min(5, n)"
    replace(
        host,
        setup,
        '    info.rows = ProcessInfo.processInfo.environment["GUIDE_VERIFY"] == "1" ? 1 : 0\n' + setup,
    )
    bind = "        e.setBytes(&guideIDs"
    replace(host, bind, "        e.setTexture(images.textures[reference], index: 3)\n" + bind)
    freq = merge / "frequency.swift"
    call = "                cleaner.guidedPasses[i] = guided"
    replace(
        freq,
        call,
        "                guided = try studyFields(coarse, guided!, reference: ref_idx, pass: i, padX: pad_left, padY: pad_top)\n"
        + call,
    )
    with freq.open("a") as file:
        file.write("\n" + (here / "fields.swift").read_text())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_copy", type=Path)
    instrument(parser.parse_args().source_copy)
