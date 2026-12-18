#!/usr/bin/env python3
"""Math tables for the renderer, emitted as ca65 LUT00/LUT01 data.

Fixed-point contracts (shared with src/render.s):
  world coords      s11.4 (16-bit signed, value = units * 16)
  angles            16-bit BAM, tables indexed by high byte
  sin/cos           s8.8 signed (+-256)
  rzh               524288 / z_units, clamped to 32767 (z < 16 clamps)
  projection        col = 16 + (hi16(tx_s114 * rzh) >> 3)   [FOV 90deg, 32 cols]
  wall height       hpx = 10240 / z  (=> 20 tiles at z = 64)
"""
import argparse
import math

CLASSES = [1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20]


def byte_rows(vals):
    out = []
    for i in range(0, len(vals), 16):
        out.append("    .byte " + ", ".join(f"${v & 0xFF:02X}" for v in vals[i:i+16]))
    return "\n".join(out)


def log2_mantissa_table():
    """Q4 log2(m/128) for normalized unsigned mantissas 128..255."""
    return [math.floor(16 * math.log2(m / 128) + 0.5)
            for m in range(128, 256)]


def atan_log_table():
    """First-octant BAM-high atan for Q4 log-ratio differences 0..101."""
    return [math.floor(math.atan(2 ** (-d / 16)) * 256 / (2 * math.pi) + 0.5)
            for d in range(102)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--out", required=True)
    args = ap.parse_args()

    sin_v = [round(256 * math.sin(i * 2 * math.pi / 256)) for i in range(256)]
    # clamp +256 -> +255*... keep 256: fits s16; hi/lo split handles it
    recipf = [32767 if z < 16 else min(32767, round(524288 / z)) for z in range(1024)]
    recip_col = [0] + [min(65535, 65536 // n) for n in range(1, 256)]

    # atan_tbl retains the exact ratio-index contract used by atan2_pg.
    atan_v = [round(math.atan(i / 256) * 256 / (2 * math.pi)) for i in range(256)]
    log2_mant = log2_mantissa_table()
    atan_log = atan_log_table()

    # angcol_tbl[a_rel + 36] = screen column of view-relative angle a_rel
    # (BAM hi units, CCW positive): col = 16 - 16*tan(a), clamped [0, 32].
    # 36 = frustum half-angle (32) + clip slack, matching PF_CLIP in render.s.
    angcol = []
    for i in range(73):
        a = (i - 36) * 2 * math.pi / 256
        angcol.append(max(0, min(32, round(16 - 16 * math.tan(a)))))

    hclass = []
    light = []
    light2 = []
    for i in range(256):
        rzh = i * 128 + 64
        tiles = rzh / 409.6
        cls = min(range(len(CLASSES)), key=lambda k: abs(CLASSES[k] - tiles))
        if tiles < 1:
            cls = 0
        hclass.append(cls)
        z = 524288 / rzh
        light.append(0 if z < 96 else 1 if z < 160 else 2 if z < 288 else 3)
        # double-resolution distance light: odd values are the half-band
        # transition zones, dithered by column parity at emit time
        light2.append(0 if z < 78 else 1 if z < 96 else 2 if z < 125 else
                      3 if z < 160 else 4 if z < 214 else 5 if z < 288 else 6)

    wtop = [(20 - h) // 2 for h in CLASSES]
    wbot = [(20 - h) // 2 + h for h in CLASSES]

    # Fast lookup tables in LUT00 (always mapped at $8000 during main render)
    clamp60_tbl = [
        (max(-60, min(60, i - 256 if i >= 128 else i))) & 0xFF
        for i in range(256)
    ]
    clamp_row_tbl = [
        max(0, min(20, i - 256 if i >= 128 else i))
        for i in range(256)
    ]
    shl4_tbl = [(i << 4) & 0xFF for i in range(256)]
    shr4_tbl = [i >> 4 for i in range(256)]
    shr4_and7_tbl = [(i >> 4) & 7 for i in range(256)]
    shr5_tbl = [i >> 5 for i in range(256)]

    # 32-bit open_mask column & range bitmasks for O(1) occlusion checks
    col_byte_tbl = [c >> 3 for c in range(32)]
    col_nbit_tbl = [(~(1 << (c & 7))) & 0xFF for c in range(32)]
    ge_masks = [[0] * 32 for _ in range(4)]
    le_masks = [[0] * 32 for _ in range(4)]
    for c in range(32):
        ge_bits = (0xFFFFFFFF << c) & 0xFFFFFFFF
        le_bits = (0xFFFFFFFF >> (31 - c)) & 0xFFFFFFFF
        for b in range(4):
            ge_masks[b][c] = (ge_bits >> (8 * b)) & 0xFF
            le_masks[b][c] = (le_bits >> (8 * b)) & 0xFF

    # Option C floor & ceiling Bayer gradient LUTs: [seg_light*20 + row]
    # Unify light_i=0 and light_i=1 so diagonal open-portal sector light boundaries
    # on E1M1 floors/ceilings never stair-step in 8x8 tile blocks; walls still keep
    # full per-sector light + dir_bias + distance fog.
    # Matches FLOOR_GRAD_BASE=149 (10 levels: 149..158), CEIL_NT=4, CEIL_GRAD_BASE=159
    floor_grad_lut = []
    ceil_grad_base = [3, 2, 1] + [0] * 17
    ceil_tiles = [4, 160, 161, 162]
    ceil_grad_lut = []
    for light_i in range(4):
        eff_light = max(0, light_i - 1)
        for row in range(20):
            fl_lvl = max(0, min(9, max(0, row - 10) - eff_light))
            floor_grad_lut.append(149 + fl_lvl)
            ce_lvl = max(0, ceil_grad_base[row] - eff_light)
            ceil_grad_lut.append(ceil_tiles[ce_lvl])

    # Vertical texture step table: vstep_tbl[span] = min(255, round(256 / span))
    # Advances 8-bit v_acc from 0..255 across span rows -> 8 vertical texture rows.
    vstep_tbl = [255] + [min(255, round(256 / s)) for s in range(1, 64)]

    with open(args.out, "w") as f:
        f.write("; GENERATED by tools/tablegen.py — do not edit\n")
        f.write('.export sin_lo, sin_hi, recipf_lo, recipf_hi\n')
        f.write('.export recip_col_lo, recip_col_hi, hclass_tbl, light_tbl, light2_tbl\n')
        f.write('.export wtop_tbl, wbot_tbl, atan_tbl, angcol_tbl\n')
        f.write('.export log2_mant, atan_log_tbl\n')
        f.write('.export clamp60_tbl, clamp_row_tbl, shl4_tbl, shr4_tbl, shr4_and7_tbl, shr5_tbl\n')
        f.write('.export col_byte_tbl, col_nbit_tbl\n')
        f.write('.export ge_mask0, ge_mask1, ge_mask2, ge_mask3\n')
        f.write('.export le_mask0, le_mask1, le_mask2, le_mask3\n')
        f.write('.export floor_grad_lut, ceil_grad_lut, vstep_tbl\n')
        f.write('.segment "LUT00"\n')
        for name, vals in (
            ("sin_lo", [v & 0xFF for v in sin_v]),
            ("sin_hi", [(v >> 8) & 0xFF for v in sin_v]),
            ("recipf_lo", [v & 0xFF for v in recipf]),
            ("recipf_hi", [v >> 8 for v in recipf]),
            ("recip_col_lo", [v & 0xFF for v in recip_col]),
            ("recip_col_hi", [v >> 8 for v in recip_col]),
            ("hclass_tbl", hclass),
            ("light_tbl", light),
            ("light2_tbl", light2),
            ("wtop_tbl", wtop),
            ("wbot_tbl", wbot),
            ("atan_tbl", atan_v),
            ("angcol_tbl", angcol),
            ("clamp60_tbl", clamp60_tbl),
            ("clamp_row_tbl", clamp_row_tbl),
            ("shl4_tbl", shl4_tbl),
            ("shr4_tbl", shr4_tbl),
            ("shr4_and7_tbl", shr4_and7_tbl),
            ("shr5_tbl", shr5_tbl),
            ("col_byte_tbl", col_byte_tbl),
            ("col_nbit_tbl", col_nbit_tbl),
            ("ge_mask0", ge_masks[0]),
            ("ge_mask1", ge_masks[1]),
            ("ge_mask2", ge_masks[2]),
            ("ge_mask3", ge_masks[3]),
            ("le_mask0", le_masks[0]),
            ("le_mask1", le_masks[1]),
            ("le_mask2", le_masks[2]),
            ("le_mask3", le_masks[3]),
            ("floor_grad_lut", floor_grad_lut),
            ("ceil_grad_lut", ceil_grad_lut),
            ("vstep_tbl", vstep_tbl),
        ):
            f.write(f"{name}:\n{byte_rows(vals)}\n")
        # atan2_hi is only called after the full-map geometry window has been
        # restored to common LUT01. Keeping these compact tables here avoids
        # pressure on the nearly full projection-table bank.
        f.write('.segment "LUT01"\n')
        f.write(f"log2_mant:\n{byte_rows(log2_mant)}\n")
        f.write(f"atan_log_tbl:\n{byte_rows(atan_log)}\n")
    print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
