#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
"""Reference model of the 3x3 convolution accelerator (docs/CONV_ACCEL_SPEC.md).

Pure Python, no dependencies. It is the only definition of the arithmetic
that the RTL, the unit testbench and the firmware are checked against.

  conv_model.py selftest
  conv_model.py vectors  --seed N --random N --out FILE
  conv_model.py firmware --out-dir DIR
"""
import argparse
from pathlib import Path
import random
import sys

WIDTHS = (16, 32, 48, 64)


def s8(value):
    """Interpret the low 8 bits as a signed byte."""
    value &= 0xFF
    return value - 256 if value & 0x80 else value


def conv3x3(image, width, height, kernel, bias, shift, relu):
    """image: row-major list of signed bytes. Returns the same shape."""
    assert len(image) == width * height and len(kernel) == 9
    assert 0 <= shift <= 15 and -32768 <= bias <= 32767
    out = []
    for y in range(height):
        for x in range(width):
            acc = bias
            for i in range(3):
                for j in range(3):
                    yy, xx = y + i - 1, x + j - 1
                    if 0 <= yy < height and 0 <= xx < width:
                        acc += kernel[3 * i + j] * image[yy * width + xx]
            if shift:
                # Python's >> on a negative int is an arithmetic shift.
                acc = (acc + (1 << (shift - 1))) >> shift
            acc = max(-128, min(127, acc))
            if relu and acc < 0:
                acc = 0
            out.append(acc)
    return out


# ---------------------------------------------------------------- unit vectors

def job(name, width, height, kernel, bias, shift, relu, image):
    return {"name": name, "w": width, "h": height, "k": kernel, "bias": bias,
            "shift": shift, "relu": relu, "img": image,
            "exp": conv3x3(image, width, height, kernel, bias, shift, relu)}


def corner_jobs():
    jobs = []
    flat = lambda w, h, v: [v] * (w * h)
    ident = [0, 0, 0, 0, 1, 0, 0, 0, 0]
    # Identity kernel: output must equal input, for every legal width.
    for w in WIDTHS:
        rnd = random.Random(w)
        img = [rnd.randint(-128, 127) for _ in range(w * 3)]
        jobs.append(job(f"identity_w{w}", w, 3, ident, 0, 0, 0, img))
    # Largest magnitudes: 9 * (-128 * -128) + 32767 is the widest accumulator.
    jobs.append(job("max_pos_acc", 16, 3, [-128] * 9, 32767, 0, 0, flat(16, 3, -128)))
    jobs.append(job("max_neg_acc", 16, 3, [-128] * 9, -32768, 0, 0, flat(16, 3, 127)))
    jobs.append(job("max_pos_shift15", 16, 3, [-128] * 9, 32767, 15, 0, flat(16, 3, -128)))
    jobs.append(job("max_neg_shift15", 16, 3, [-128] * 9, -32768, 15, 0, flat(16, 3, 127)))
    # Clamp boundaries: exactly 127 / 128 and -128 / -129 before clamping.
    for bias in (127, 128, -128, -129):
        jobs.append(job(f"clamp_bias{bias}", 16, 1, [0] * 9, bias, 0, 0, flat(16, 1, 0)))
    # Round half up for both signs: +1.5 -> 2, -1.5 -> -1, +0.5 -> 1, -0.5 -> 0.
    for bias in (3, -3, 1, -1, 2, -2):
        jobs.append(job(f"round_bias{bias}", 16, 1, [0] * 9, bias, 1, 0, flat(16, 1, 0)))
    # ReLU clears negatives only.
    ramp = [s8(i * 9 - 100) for i in range(32)]
    jobs.append(job("relu_off", 32, 1, ident, 0, 0, 0, ramp))
    jobs.append(job("relu_on", 32, 1, ident, 0, 0, 1, ramp))
    # Padding: an all-ones kernel over an all-ones image counts the
    # neighbours inside the image (4 at corners, 6 on edges, 9 inside).
    for w, h in ((16, 1), (16, 2), (16, 3), (64, 4), (48, 5)):
        jobs.append(job(f"padding_{w}x{h}", w, h, [1] * 9, 0, 0, 0, flat(w, h, 1)))
    # One weight at a time: catches a swapped or mirrored kernel index.
    rnd = random.Random(99)
    img = [rnd.randint(-128, 127) for _ in range(32 * 4)]
    for tap in range(9):
        k = [0] * 9
        k[tap] = 1
        jobs.append(job(f"single_tap{tap}", 32, 4, k, 0, 0, 0, img))
    # Largest image.
    rnd = random.Random(64)
    img = [rnd.randint(-128, 127) for _ in range(64 * 64)]
    k = [rnd.randint(-128, 127) for _ in range(9)]
    jobs.append(job("largest_64x64", 64, 64, k, -77, 9, 0, img))
    return jobs


def random_jobs(seed, count):
    rnd = random.Random(seed)
    jobs = []
    for index in range(count):
        w = rnd.choice(WIDTHS)
        h = rnd.randint(1, 12)
        style = rnd.randrange(3)
        if style == 0:
            pick = lambda: rnd.randint(-128, 127)
        elif style == 1:
            pick = lambda: rnd.choice((-128, -127, -1, 0, 1, 126, 127))
        else:
            pick = lambda: rnd.randint(-8, 8)
        img = [pick() for _ in range(w * h)]
        k = [pick() for _ in range(9)]
        bias = rnd.choice((0, rnd.randint(-32768, 32767), rnd.randint(-200, 200)))
        jobs.append(job(f"random{index}", w, h, k, bias, rnd.randint(0, 15),
                        rnd.randint(0, 1), img))
    return jobs


def write_vectors(path, jobs):
    """Text format read by tb/soc_conv_tb.sv with $fscanf.

    count
    w h relu shift bias k0..k8        (decimal, signed where it applies)
    w*h input bytes  (hex)
    w*h output bytes (hex)
    """
    lines = [str(len(jobs))]
    for item in jobs:
        lines.append(" ".join(str(v) for v in
                     [item["w"], item["h"], item["relu"], item["shift"], item["bias"]] + item["k"]))
        lines.append(" ".join(f"{v & 0xFF:02x}" for v in item["img"]))
        lines.append(" ".join(f"{v & 0xFF:02x}" for v in item["exp"]))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n")


# ------------------------------------------------------------ firmware vectors

FW_W, FW_H = 64, 32
FW_KERNEL = [-3, 5, -7, 11, 23, -13, 6, -9, 4]
FW_JOBS = [  # (bias, shift, relu) - must match firmware/soc/conv_main.c
    (-300, 4, 0),
    (1000, 2, 1),
]


def firmware_image():
    """Same expression as conv_pattern() in firmware/soc/conv_main.c."""
    return [s8((i * 37 + (i >> 5) * 11 + 5) ^ (i >> 3)) for i in range(FW_W * FW_H)]


def write_mem128(path, data):
    """One 128-bit word per line, byte 0 in the least significant position."""
    assert len(data) % 16 == 0
    lines = []
    for base in range(0, len(data), 16):
        chunk = data[base:base + 16]
        lines.append("".join(f"{v & 0xFF:02x}" for v in reversed(chunk)))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n")


# -------------------------------------------------------------------- selftest

def selftest():
    # Hand-computed 3x3 corner: image of ones, kernel of ones.
    out = conv3x3([1] * 48, 16, 3, [1] * 9, 0, 0, 0)
    assert out[0] == 4 and out[1] == 6 and out[15] == 4
    assert out[16] == 6 and out[17] == 9 and out[31] == 6
    assert out[32] == 4 and out[47] == 4
    # Rounding and clamping.
    zero = [0] * 16
    r = lambda bias, shift: conv3x3(zero, 16, 1, [0] * 9, bias, shift, 0)[0]
    assert (r(3, 1), r(-3, 1), r(1, 1), r(-1, 1)) == (2, -1, 1, 0)
    assert (r(127, 0), r(128, 0), r(-128, 0), r(-129, 0)) == (127, 127, -128, -128)
    assert conv3x3(zero, 16, 1, [0] * 9, -5, 0, 1)[0] == 0
    # Cross-correlation, not flipped: tap 0 picks the upper-left neighbour.
    img = list(range(48))
    k = [1, 0, 0, 0, 0, 0, 0, 0, 0]
    assert conv3x3(img, 16, 3, k, 0, 0, 0)[17] == img[0]
    # Accumulator bound used for the RTL width (signed 20-bit before rounding).
    worst = 9 * 128 * 128 + 32767
    assert worst < (1 << 19) and worst + (1 << 14) < (1 << 20)
    print("CONV_MODEL_SELFTEST_PASS")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("selftest")
    vec = sub.add_parser("vectors")
    vec.add_argument("--seed", type=int, default=1)
    vec.add_argument("--random", type=int, default=24)
    vec.add_argument("--out", type=Path, required=True)
    fw = sub.add_parser("firmware")
    fw.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "selftest":
        selftest()
    elif args.command == "vectors":
        jobs = corner_jobs() + random_jobs(args.seed, args.random)
        write_vectors(args.out, jobs)
        print(f"CONV_VECTORS {args.out} jobs={len(jobs)} seed={args.seed}")
    else:
        image = firmware_image()
        for index, (bias, shift, relu) in enumerate(FW_JOBS):
            expected = conv3x3(image, FW_W, FW_H, FW_KERNEL, bias, shift, relu)
            write_mem128(args.out_dir / f"conv_expected{index}.mem", expected)
        write_mem128(args.out_dir / "conv_input.mem", image)
        print(f"CONV_FIRMWARE_VECTORS {args.out_dir} jobs={len(FW_JOBS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
