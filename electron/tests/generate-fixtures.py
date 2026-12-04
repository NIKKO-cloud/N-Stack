"""Create uncompressed Bayer DNGs for tests without accessing a photo library."""
from array import array
from pathlib import Path
import argparse
import random
import struct
import sys


def tiff_value(kind, values):
    if kind == 2:
        payload = values.encode("ascii") + b"\0"
        return kind, len(payload), payload
    if kind in (5, 10):
        fmt = "<II" if kind == 5 else "<ii"
        return kind, len(values), b"".join(struct.pack(fmt, *value) for value in values)
    if not isinstance(values, (tuple, list)):
        values = [values]
    return kind, len(values), struct.pack("<" + {1: "B", 3: "H", 4: "I"}[kind] * len(values), *values)


def ifd_size(tags):
    return 6 + 12 * len(tags) + sum((len(v[2]) + 1) // 2 * 2 for v in tags.values() if len(v[2]) > 4)


def ifd(tags, offset):
    table = bytearray(struct.pack("<H", len(tags)))
    data = bytearray()
    data_offset = offset + 6 + 12 * len(tags)
    for tag, (kind, length, value) in sorted(tags.items()):
        if len(value) > 4:
            field = struct.pack("<I", data_offset + len(data))
            data += value + b"\0" * (len(value) % 2)
        else:
            field = value.ljust(4, b"\0")
        table += struct.pack("<HHI", tag, kind, length) + field
    return table + b"\0" * 4 + data


def write_dng(path, width, height, seed, *, pattern=(0, 1, 1, 2), masked=False):
    tags = {k: tiff_value(t, v) for k, t, v in [
        (254, 4, 0), (256, 4, width), (257, 4, height), (258, 3, 16), (259, 3, 1), (262, 3, 32803),
        (271, 2, "NIKON CORPORATION"), (272, 2, "NIKON D750"), (273, 4, 0), (274, 3, 1), (277, 3, 1),
        (278, 4, height), (279, 4, width * height * 2), (284, 3, 1), (33421, 3, (2, 2)),
        (33422, 1, pattern), (34665, 4, 0), (50706, 1, (1, 4, 0, 0)), (50707, 1, (1, 1, 0, 0)),
        (50708, 2, "Nikon D750"), (50710, 1, (0, 1, 2)), (50711, 3, 1), (50713, 3, (2, 2)),
        (50714, 3, (64, 64, 64, 64)), (50717, 4, 4095), (50718, 5, [(1, 1), (1, 1)]),
        (50719, 4, (0, 0)), (50720, 4, (width, height)),
        (50721, 10, [(x, 10000) for x in (9020, -2890, -715, -4535, 12436, 2348, -935, 1819, 6638)]),
        (50728, 5, [(1, 2), (1, 1), (2, 3)]), (50730, 10, [(0, 1)]), (50778, 3, 21),
        (50829, 4, (0, 0, height, width))
    ]}
    if masked:
        tags[50714] = tiff_value(3, (0, 0, 0, 0))
        tags[50720] = tiff_value(4, (width - 12, height - 8))
        tags[50829] = tiff_value(4, (8, 12, height, width))
        tags[50830] = tiff_value(4, (0, 0, height, 12, 0, 12, 8, width))
    exif = {k: tiff_value(t, v) for k, t, v in [
        (33434, 5, [(1, 60)]), (33437, 5, [(28, 10)]), (34855, 3, 800),
        (37380, 10, [(0, 1)]), (37386, 5, [(35, 1)])
    ]}
    exif_offset = 8 + ifd_size(tags)
    tags[34665] = tiff_value(4, exif_offset)
    tags[273] = tiff_value(4, exif_offset + ifd_size(exif))

    # Bayer noise, aligned straight lines and a subject that shifts between exposures.
    with path.open("wb") as out:
        out.write(b"II*\0" + struct.pack("<I", 8) + ifd(tags, 8) + ifd(exif, exif_offset))
        rng = random.Random(seed + 29)
        noise = [rng.randrange(-32, 33) for _ in range(2048)]

        def row_for(y, moving):
            left = width * 2 // 5 + moving
            right = width * 5 // 8 + moving
            gain = (1.0, 0.65) if y % 2 else (0.55, 1.0)
            samples = array("H")
            for x in range(width):
                if masked and (x < 12 or y < 8):
                    samples.append(64 + (x & 1) + 2 * (y & 1))
                    continue
                value = 270 + (x // (width // 8) % 3) * 30 + y // 8 * 26
                if moving >= 0 and left < x < right:
                    value += 950
                if x > width * 3 // 4:
                    value += (x // 6 % 2) * 450
                samples.append(int(64 + gain[x & 1] * value + noise[(x + y * 127) % len(noise)]))
            if sys.byteorder != "little":
                samples.byteswap()
            return samples.tobytes()

        # The pattern repeats every two rows. A masked DNG has a separate
        # optically black top edge as well as the left-hand margin.
        first_rows = [row_for(y, -1) for y in range(8)] if masked else []
        offset = 8 if masked else 0
        plain = [row_for(y + offset, -1) for y in range(32)]
        subject = [row_for(y + offset, seed * max(2, width // 512)) for y in range(32)]
        for y in range(height):
            rows = subject if height // 4 <= y < height * 2 // 3 else plain
            out.write(first_rows[y] if y < len(first_rows)
                      else rows[(y // max(1, height // 5) * 8 + y % 8) % 32])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--large", action="store_true")
    parser.add_argument("--edge-cases", action="store_true")
    args = parser.parse_args()
    root = args.directory
    root.mkdir(parents=True, exist_ok=True)
    small = root / "burst"
    small.mkdir(exist_ok=True)
    for index in range(3):
        write_dng(small / f"Frame {index + 1:02d}.dng", 1024, 768, index)
    (small / "Frame 02.xmp").write_text("Ignored sidecar.\n")
    write_dng(root / "tall.dng", 768, 1024, 21)
    (root / "broken.dng").write_bytes(b"invalid DNG")
    if args.large:
        large = root / "large"
        large.mkdir(exist_ok=True)
        for index in range(2):
            write_dng(large / f"Frame {index + 1:02d}.dng", 6000, 4000, index + 3)
    if args.edge_cases:
        same_names = root / "same-names"
        masked = root / "masked"
        same_names.mkdir(exist_ok=True)
        masked.mkdir(exist_ok=True)
        for index in range(3):
            name = f"Frame {index + 1:02d}.dng"
            write_dng(same_names / name, 1024, 768, index + 20)
            write_dng(masked / name, 1024, 768, index + 30, masked=True)
        write_dng(root / "different-cfa.dng", 1024, 768, 0, pattern=(1, 0, 2, 1))


if __name__ == "__main__":
    main()
