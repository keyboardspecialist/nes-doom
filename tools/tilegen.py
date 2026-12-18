#!/usr/bin/env python3
"""CHR-ROM generator for the NES Doom PoC.

--test mode (M1/M2): hand-built diagnostic banks (see test_chr below).

--game mode (M4/M5): 2 synthetic textures (brick, stone) -> banks 0-11,
  flats/status at bank 12.

--wad WAD --texlist texlist.json (E1M1): compose each named texture from the
  WAD, palette-aware quantization per 8px strip (luminance bins, per-strip
  ramp choice, ordered dither; the ramp bit rides slice_bank bit 7), same
  variable-bank slice pipeline (per-class isotropic texel widths, CLASS_TW),
  flats fixed at bank 60.

Slices: per (texture, height class, u-phase), an 8-px-wide column of the
64x64 source rescaled to H tiles, contiguous within one 4KB bank. LUT output
(luts.s): slice_tile[], slice_bank[] (ntex*SLICES_PER_TEX entries) +
tex_base_lo/hi[] (16-bit offsets) for pointer-based lookup in src/render.s.
"""
import argparse
import json
import math
import os
from collections import Counter

# Canonical 2C02 NES palette (RGB), indexed $00-$3F: row = luminance (0=dark),
# column = hue (0 = gray).
NES_PAL = [
    (84, 84, 84), (0, 30, 116), (8, 16, 144), (48, 0, 136),
    (68, 0, 100), (92, 0, 48), (84, 4, 0), (60, 24, 0),
    (32, 42, 0), (8, 58, 0), (0, 64, 0), (0, 60, 0),
    (0, 50, 60), (0, 0, 0), (0, 0, 0), (0, 0, 0),
    (152, 150, 152), (8, 76, 196), (48, 50, 236), (92, 30, 228),
    (136, 20, 176), (160, 20, 100), (152, 34, 32), (120, 60, 0),
    (84, 90, 0), (40, 114, 0), (8, 124, 0), (0, 118, 40),
    (0, 102, 120), (0, 0, 0), (0, 0, 0), (0, 0, 0),
    (236, 238, 236), (76, 154, 236), (120, 124, 236), (176, 98, 236),
    (228, 84, 236), (236, 88, 180), (236, 106, 100), (212, 136, 32),
    (160, 170, 0), (116, 196, 0), (76, 208, 32), (56, 204, 108),
    (56, 180, 204), (60, 60, 60), (0, 0, 0), (0, 0, 0),
    (236, 238, 236), (168, 204, 236), (188, 188, 236), (212, 178, 236),
    (236, 174, 236), (236, 174, 212), (236, 180, 176), (228, 196, 144),
    (204, 210, 120), (180, 222, 120), (168, 226, 144), (152, 226, 180),
    (160, 214, 228), (160, 162, 160), (0, 0, 0), (0, 0, 0),
]

TILE_BYTES = 16
BANK_TILES = 256          # 4KB bank
BANK_BYTES = BANK_TILES * TILE_BYTES
CLASSES = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 16, 20]
# Per-class texel width per 8px column (power of 2 nearest 64/h): matches
# the class's vertical scale, so textures stay isotropic at every distance.
# Wide (minified) slices for far classes are box-filtered at bake time —
# proper mips, so distant walls no longer phase-crawl; narrow (magnified)
# slices for near classes stop the column-frequency repetition.
CLASS_TW = [64, 32, 32, 16, 16, 16, 16, 8, 8, 8, 4, 4, 4, 4]
CLASS_PHASES = [64 // tw for tw in CLASS_TW]
BANKS_PER_TEX = 6
SLICES_PER_TEX = sum(CLASS_PHASES)


def solid(color):
    p0 = 0xFF if color & 1 else 0x00
    p1 = 0xFF if color & 2 else 0x00
    return bytes([p0] * 8 + [p1] * 8)


def checker(c1, c2, cell=4):
    rows0, rows1 = [], []
    for y in range(8):
        b0 = b1 = 0
        for x in range(8):
            c = c1 if ((x // cell + y // cell) % 2 == 0) else c2
            if c & 1:
                b0 |= 0x80 >> x
            if c & 2:
                b1 |= 0x80 >> x
        rows0.append(b0)
        rows1.append(b1)
    return bytes(rows0 + rows1)


def encode_tile(pix):
    """pix = 8x8 list of color indices 0-3 -> 16 bytes planar."""
    p0, p1 = [], []
    for y in range(8):
        b0 = b1 = 0
        for x in range(8):
            c = pix[y][x]
            if c & 1:
                b0 |= 0x80 >> x
            if c & 2:
                b1 |= 0x80 >> x
        p0.append(b0)
        p1.append(b1)
    return bytes(p0 + p1)


def brick_texture():
    """64x64, colors 1-3 only (0 would show the backdrop through walls)."""
    tex = [[2] * 64 for _ in range(64)]  # tex[y][x]
    for y in range(64):
        course = y // 16
        for x in range(64):
            if y % 16 == 0:
                tex[y][x] = 1
            elif (x + (16 if course % 2 else 0)) % 32 == 0:
                tex[y][x] = 1
            elif y % 16 == 1 or (x + (16 if course % 2 else 0)) % 32 == 1:
                tex[y][x] = 3
    return tex


def stone_texture():
    tex = [[3] * 64 for _ in range(64)]
    for y in range(64):
        for x in range(64):
            bx, by = x % 32, y % 32
            if by < 2 or bx < 2:
                tex[y][x] = 1
            elif (x * 7 + y * 13) % 23 == 0:
                tex[y][x] = 2
    return tex


def _box_axis(n_src, n_dst):
    """Fractional box-filter weights: for each dest cell, the list of
    (src_index, weight) covering [i*n_src/n_dst, (i+1)*n_src/n_dst)."""
    spans = []
    for i in range(n_dst):
        a = i * n_src / n_dst
        b = (i + 1) * n_src / n_dst
        cells = []
        j = int(a)
        while j < b and j < n_src:
            w = min(b, j + 1) - max(a, j)
            if w > 1e-9:
                cells.append((j, w))
            j += 1
        spans.append(cells)
    return spans


def box_resample(rgb, w_dst, h_dst):
    """Area-average an RGB map rgb[y][x] to w_dst x h_dst (handles up- and
    downscale; upscale degenerates to replication)."""
    h_src, w_src = len(rgb), len(rgb[0])
    xs = _box_axis(w_src, w_dst)
    ys = _box_axis(h_src, h_dst)
    out = []
    for yc in ys:
        row = []
        for xc in xs:
            r = g = b = wt = 0.0
            for j, wy in yc:
                src = rgb[j]
                for i, wx in xc:
                    w = wy * wx
                    p = src[i]
                    r += p[0] * w
                    g += p[1] * w
                    b += p[2] * w
                    wt += w
            row.append((r / wt, g / wt, b / wt))
        out.append(row)
    return out


def wad_textures(wadpath, texlist):
    """Compose each named texture, repeat narrow sources at their native
    horizontal period, then box-filter to a 64x64 RGB map (area average —
    point sampling aliased thin details away), plus the
    luminance-binned chroma-weighted bin RGB per texture (drives ramp
    derivation, so colorful pixels outvote gray mortar/shadows)."""
    import wadlib
    wad = wadlib.Wad(wadpath)
    defs = wadlib.texture_defs(wad)
    pnames = wadlib._patch_names(wad)
    pal = wadlib.playpal(wad)
    out = []
    tex_bins = []
    thresholds = []
    native_heights = []
    for name in texlist:
        w, h, img = wadlib.compose_texture(wad, defs, pnames, name)
        src = [[pal[img[x][y]] for x in range(w)] for y in range(h)]
        if w < 64:
            # The runtime wraps u every 64 units.  Repeating an 8/32-wide Doom
            # trim inside that period preserves its native scale; stretching
            # it to 64 made door tracks and light strips several times wider.
            src = [[row[x % w] for x in range(64)] for row in src]
        rgbmap = box_resample(src, 64, h)
        lums = sorted(_lum(p) for row in rgbmap for p in row)
        n = len(lums)
        thr = (lums[n // 4], lums[n // 2], lums[(3 * n) // 4])
        # 4 levels: brightest -> color 1, then 2, 3; the darkest quartile
        # becomes color 0 = the black backdrop entry (BG color 0 is not
        # transparency, it renders the backdrop COLOR -- a free 4th level).
        # Hue bins for ramp derivation still come from colors 1-3.
        sums = {1: [0, 0, 0, 0], 2: [0, 0, 0, 0], 3: [0, 0, 0, 0]}
        for row in rgbmap:
            for p in row:
                lm = _lum(p)
                if lm < thr[0]:
                    continue
                c = 1 if lm >= thr[2] else (2 if lm >= thr[1] else 3)
                s = sums[c]
                wt = max(p) - min(p) + 1
                s[0] += p[0] * wt
                s[1] += p[1] * wt
                s[2] += p[2] * wt
                s[3] += wt
        out.append(rgbmap)
        tex_bins.append({c: (s[0] / max(s[3], 1), s[1] / max(s[3], 1),
                             s[2] / max(s[3], 1)) for c, s in sums.items()})
        thresholds.append(thr)
        native_heights.append(h)
    return out, tex_bins, thresholds, native_heights


def _wdist(a, b):
    return (0.3 * (a[0] - b[0]) ** 2 + 0.59 * (a[1] - b[1]) ** 2
            + 0.11 * (a[2] - b[2]) ** 2)


def _lum(p):
    return 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]


def quantize_rows(rgb_rows, thr, dither=True):
    """Quantize RGB rows to FOUR levels by the texture's luminance
    thresholds (thr = 25/50/75 percentiles): colors 1-3 = the ramp
    bright/mid/dark, color 0 = the black backdrop entry as the darkest
    level. Ordered dither toward the neighboring bin near each threshold;
    runs at FINAL resolution so the pattern never moires through a
    rescale. (Luminance binning keeps relative contrast — raw nearest-RGB
    matching dies on dark Doom art.)"""
    t25, t50, t75 = thr
    band = max(4.0, (t75 - t25) * 0.15)
    # bin order dark->bright as palette colors: 0 (black), 3, 2, 1
    edges = ((t25, 0, 3), (t50, 3, 2), (t75, 2, 1))
    idx = []
    for y, row in enumerate(rgb_rows):
        irow = []
        for x, p in enumerate(row):
            lm = _lum(p)
            if lm >= t75:
                c = 1
            elif lm >= t50:
                c = 2
            elif lm >= t25:
                c = 3
            else:
                c = 0
            if dither and (x ^ y) & 1:
                for e, lo, hi in edges:
                    if lo == c and e - band <= lm < e:
                        c = hi
                        break
                    if hi == c and e <= lm < e + band:
                        c = lo
                        break
            irow.append(c)
        idx.append(irow)
    return idx


def projected_half_phase(phase, class_height):
    """Reference model for the renderer's selective half-row phase math."""
    q = ((phase * class_height + 64) % (class_height * 256)) // 128
    return q >> 1, q & 1


WEAPON_PALETTE = [0x0F, 0x00, 0x08, 0x27]
SPRITE_PALETTES = WEAPON_PALETTE + [
    0x0F, 0x30, 0x21, 0x11,     # health bonus: white/cyan/blue
    0x0F, 0x30, 0x2A, 0x1A,     # armor bonus: white/bright/dark green
    0x0F, 0x31, 0x21, 0x11,     # blue armor: pale/bright/dark blue
]
WORLD_SPRITES = [
    (["BON1A0", "BON1B0"], 1, (1, 2, 3), (8, 16, 32)),
    (["BON2A0", "BON2B0", "BON2C0", "BON2D0"], 2, (1, 2, 3), (8, 16, 32)),
    (["ARM2A0"], 3, (1, 2, 3), (8, 16, 32)),
    (["BAR1A0", "BAR1B0"], 0, (3, 1, 2), (8, 16, 32)),
    (["POSSA1", "POSSC1", "POSSE1", "POSSF1",
      "POSSH0", "POSSJ0", "POSSL0", "POSSL0"],
     0, (3, 1, 2), ((8, 16, 32), (8, 16, 32),
                     (8, 16, 32), (8, 16, 32),
                     (8, 16, 32), (8, 16, 16),
                     (8, 16, 16), (8, 16, 16))),
]
WORLD_CLASS_HEIGHTS = (8, 16, 32)
WORLD_PATTERN_CAP = 224
WEAPON_PATTERN_BASE = 224
WEAPON_PATTERN_CAP = 32
SPRITE_CHR_BASE_PAGE = 256
WEAPON_CHR_BASE_PAGE = SPRITE_CHR_BASE_PAGE + 7
SHOTGUN_CHR_BASE_PAGE = WEAPON_CHR_BASE_PAGE + 4
PROP_SPRITES = [
    (["COLUA0"], 3, (1, 2, 3), (8, 16, 32)),   # kind 15: Floor Lamp (bright tech glow)
    (["ELECA0"], 1, (1, 2, 3), (8, 16, 32)),   # kind 16: Tall Techno Pillar
    (["CBRAA0"], 0, (3, 1, 2), (8, 16, 16)),   # kind 17: Candelabra
    (["PLAYN0"], 2, (1, 2, 3), (5, 5, 5)),     # kind 18: Dead Marine
    (["POL5A0"], 0, (3, 1, 2), (4, 4, 4)),     # kind 19: Pool of Blood & Gibs
]
BARREL_EXPLOSION_FRAMES = (
    "BEXPA0", "BEXPB0", "BEXPC0", "BEXPD0", "BEXPE0",
)
BARREL_EXP_CLASS_HEIGHTS = (8, 16)
WEAPON_FRAMES = (
    ("PISGA0",),
    ("PISGB0", "PISFA0"),
    ("PISGC0",),
    ("PISGB0",),
)
SHOTGUN_FRAMES = (
    ("SHTGA0",),
    ("SHTGA0", "SHTFA0"),
    ("SHTGB0",),
    ("SHTGC0",),
)
WEAPON_PATCH_GEOMETRY = {
    "PISGA0": (44, 48, 102, 112),
    "PISGB0": (50, 52, 92, 108),
    "PISGC0": (42, 52, 102, 108),
    "PISFA0": (26, 24, 115, 96),
    "SHTGA0": (44, 48, 106, 112),
    "SHTFA0": (24, 20, 116, 94),
    "SHTGB0": (44, 48, 106, 112),
    "SHTGC0": (44, 48, 106, 112),
}
TITLE_CHR_WINDOW = 2
TITLE_CHR_BASE_BANK = TITLE_CHR_WINDOW * 64
TITLE_PALETTES = [
    0x0F, 0x06, 0x16, 0x26,     # reds
    0x0F, 0x07, 0x17, 0x27,     # browns/oranges
    0x0F, 0x01, 0x11, 0x21,     # blues
    0x0F, 0x00, 0x10, 0x20,     # grays
]


def sprite_tile_byte(pattern):
    """Map a logical 8x16 pattern number to the NES OAM tile byte."""
    assert 0 <= pattern < 256
    return ((pattern & 0x7F) << 1) | (pattern >> 7)


def _sprite_thresholds(wadlib, wad, palette, names):
    """Shared luminance tertiles keep contrast and animation frames stable."""
    lums = []
    for name in names:
        _w, _h, _left, _top, source = wadlib.decode_picture(wad, name)
        lums.extend(_lum(palette[index]) for row in source for index in row
                    if index is not None)
    lums.sort()
    return lums[len(lums) // 3], lums[(2 * len(lums)) // 3]


def _scaled_picture(wadlib, wad, palette, name, target_h, thresholds, levels):
    """Area-scale a transparent Doom picture into a three-level ramp."""
    src_w, src_h, _left, _top, source = wadlib.decode_picture(wad, name)
    target_w = max(1, round(src_w * target_h / src_h))
    out = [[0] * target_w for _ in range(target_h)]
    for dy in range(target_h):
        y0, y1 = dy * src_h / target_h, (dy + 1) * src_h / target_h
        for dx in range(target_w):
            x0, x1 = dx * src_w / target_w, (dx + 1) * src_w / target_w
            total = (x1 - x0) * (y1 - y0)
            opaque = 0.0
            rgb = [0.0, 0.0, 0.0]
            for sy in range(int(y0), min(src_h, int(y1 - 1e-9) + 1)):
                wy = min(y1, sy + 1) - max(y0, sy)
                for sx in range(int(x0), min(src_w, int(x1 - 1e-9) + 1)):
                    wx = min(x1, sx + 1) - max(x0, sx)
                    index = source[sy][sx]
                    if index is None:
                        continue
                    weight = wx * wy
                    opaque += weight
                    color = palette[index]
                    for k in range(3):
                        rgb[k] += color[k] * weight
            if opaque < total * 0.35:
                continue
            color = tuple(value / opaque for value in rgb)
            lum = _lum(color)
            out[dy][dx] = (levels[0] if lum >= thresholds[1] else
                           levels[1] if lum >= thresholds[0] else levels[2])
    return out


def _horizontal_picture_rgb(wadlib, wad, palette, name, target_w):
    """Area-resample a transparent picture horizontally, preserving height."""
    src_w, src_h, _left, _top, source = wadlib.decode_picture(wad, name)
    out = [[None] * target_w for _ in range(src_h)]
    for y in range(src_h):
        for dx in range(target_w):
            x0 = dx * src_w / target_w
            x1 = (dx + 1) * src_w / target_w
            opaque = 0.0
            rgb = [0.0, 0.0, 0.0]
            for sx in range(int(x0), min(src_w, int(x1 - 1e-9) + 1)):
                weight = min(x1, sx + 1) - max(x0, sx)
                index = source[y][sx]
                if index is None or weight <= 0:
                    continue
                opaque += weight
                color = palette[index]
                for k in range(3):
                    rgb[k] += color[k] * weight
            if opaque >= (x1 - x0) * 0.5:
                out[y][dx] = tuple(value / opaque for value in rgb)
    return out


def _scaled_picture_rgb(wadlib, wad, palette, name, target_w, target_h):
    """Area-resample a transparent picture in both axes, preserving RGB."""
    src_w, src_h, _left, _top, source = wadlib.decode_picture(wad, name)
    out = [[None] * target_w for _ in range(target_h)]
    for dy in range(target_h):
        y0, y1 = dy * src_h / target_h, (dy + 1) * src_h / target_h
        for dx in range(target_w):
            x0, x1 = dx * src_w / target_w, (dx + 1) * src_w / target_w
            total = (x1 - x0) * (y1 - y0)
            opaque = 0.0
            rgb = [0.0, 0.0, 0.0]
            for sy in range(int(y0), min(src_h, int(y1 - 1e-9) + 1)):
                wy = min(y1, sy + 1) - max(y0, sy)
                for sx in range(int(x0), min(src_w, int(x1 - 1e-9) + 1)):
                    wx = min(x1, sx + 1) - max(x0, sx)
                    index = source[sy][sx]
                    if index is None:
                        continue
                    weight = wx * wy
                    opaque += weight
                    color = palette[index]
                    for k in range(3):
                        rgb[k] += color[k] * weight
            if opaque >= total * 0.5:
                out[dy][dx] = tuple(value / opaque for value in rgb)
    return out


def build_sprites(wadpath):
    """Bake six static world pages and one two-page pair per weapon frame."""
    try:
        import wadlib
    except ModuleNotFoundError:
        from tools import wadlib
    wad = wadlib.Wad(wadpath)
    palette = wadlib.playpal(wad)
    weapon_oam = []
    weapon_frame_first, weapon_frame_count = [], []
    weapon_frame_patterns = []
    frame_scan_counts = []
    choices = [NES_PAL[index] for index in WEAPON_PALETTE[1:]]
    for layers in WEAPON_FRAMES:
        frame_patterns = []
        frame_pattern_ids = {}

        def weapon_pattern_id(pixels):
            encoded = encode_tile(pixels[:8]) + encode_tile(pixels[8:])
            if not any(encoded):
                return None
            if encoded not in frame_pattern_ids:
                frame_pattern_ids[encoded] = len(frame_patterns)
                frame_patterns.append(encoded)
            return frame_pattern_ids[encoded]

        canvas = [[None] * 256 for _ in range(160)]
        bounds = []
        for name in layers:
            target_w, target_h, screen_x, screen_y = WEAPON_PATCH_GEOMETRY[name]
            image = _scaled_picture_rgb(
                wadlib, wad, palette, name, target_w, target_h)
            assert 0 <= screen_x and screen_x + target_w <= 256
            assert 0 <= screen_y and screen_y + target_h <= 160
            bounds.append((screen_x, screen_y, target_w, target_h))
            for y, row in enumerate(image):
                for x, color in enumerate(row):
                    if color is not None:
                        canvas[screen_y + y][screen_x + x] = color

        quantized = [[0] * 256 for _ in range(160)]
        for y, row in enumerate(canvas):
            for x, color in enumerate(row):
                if color is not None:
                    quantized[y][x] = 1 + min(
                        range(3), key=lambda i: _wdist(color, choices[i]))

        x0 = min(x for x, _y, _w, _h in bounds) // 8 * 8
        x1 = max(x + w for x, _y, w, _h in bounds)
        x1 = (x1 + 7) // 8 * 8
        y0 = min(y for _x, y, _w, _h in bounds) // 16 * 16
        y1 = max(y + h for _x, y, _w, h in bounds)
        y1 = (y1 + 15) // 16 * 16
        assert 0 <= x0 < x1 <= 256 and 0 <= y0 < y1 <= 160

        weapon_frame_first.append(len(weapon_oam) // 4)
        scanline_counts = [0] * 160
        for screen_y in range(y0, y1, 16):
            for screen_x in range(x0, x1, 8):
                pixels = [row[screen_x:screen_x + 8]
                          for row in quantized[screen_y:screen_y + 16]]
                pattern = weapon_pattern_id(pixels)
                if pattern is None:
                    continue
                weapon_oam.extend([
                    screen_y - 1,
                    sprite_tile_byte(WEAPON_PATTERN_BASE + pattern),
                    0, screen_x])
                for y in range(screen_y, screen_y + 16):
                    scanline_counts[y] += 1
        count = len(weapon_oam) // 4 - weapon_frame_first[-1]
        assert count > 0 and max(scanline_counts) <= 8
        assert len(frame_patterns) <= WEAPON_PATTERN_CAP
        weapon_frame_count.append(count)
        weapon_frame_patterns.append(frame_patterns)
        frame_scan_counts.append(scanline_counts)

    weapon_scan_count = [max(counts[y] for counts in frame_scan_counts)
                         for y in range(160)]
    assert max(weapon_scan_count) <= 8
    assert all(v <= 255 for v in weapon_frame_first + weapon_frame_count)

    # Bake 4-frame Shotgun weapon sprites into pages 270..277 (<= 20 OAM slots/frame)
    shotgun_oam = []
    shotgun_frame_first, shotgun_frame_count = [], []
    shotgun_frame_patterns = []
    for layers in SHOTGUN_FRAMES:
        frame_patterns = []
        frame_pattern_ids = {}

        def sg_pattern_id(pixels):
            encoded = encode_tile(pixels[:8]) + encode_tile(pixels[8:])
            if not any(encoded):
                return None
            if encoded not in frame_pattern_ids:
                frame_pattern_ids[encoded] = len(frame_patterns)
                frame_patterns.append(encoded)
            return frame_pattern_ids[encoded]

        canvas = [[None] * 256 for _ in range(160)]
        bounds = []
        for name in layers:
            target_w, target_h, screen_x, screen_y = WEAPON_PATCH_GEOMETRY[name]
            image = _scaled_picture_rgb(
                wadlib, wad, palette, name, target_w, target_h)
            bounds.append((screen_x, screen_y, target_w, target_h))
            for y, row in enumerate(image):
                for x, color in enumerate(row):
                    if color is not None:
                        canvas[screen_y + y][screen_x + x] = color
        quantized = [[0] * 256 for _ in range(160)]
        for y, row in enumerate(canvas):
            for x, color in enumerate(row):
                if color is not None:
                    quantized[y][x] = 1 + min(
                        range(3), key=lambda i: _wdist(color, choices[i]))
        x0 = min(x for x, _y, _w, _h in bounds) // 8 * 8
        x1 = (max(x + w for x, _y, w, _h in bounds) + 7) // 8 * 8
        y0 = min(y for _x, y, _w, _h in bounds) // 16 * 16
        y1 = (max(y + h for _x, y, _w, h in bounds) + 15) // 16 * 16
        shotgun_frame_first.append(len(shotgun_oam) // 4)
        sc = [0] * 160
        for screen_y in range(y0, y1, 16):
            for screen_x in range(x0, x1, 8):
                pixels = [row[screen_x:screen_x + 8]
                          for row in quantized[screen_y:screen_y + 16]]
                pat = sg_pattern_id(pixels)
                if pat is None:
                    continue
                shotgun_oam.extend([
                    screen_y - 1,
                    sprite_tile_byte(WEAPON_PATTERN_BASE + pat),
                    0, screen_x])
                for y in range(screen_y, screen_y + 16):
                    sc[y] += 1
        cnt = len(shotgun_oam) // 4 - shotgun_frame_first[-1]
        assert 0 < cnt <= max(weapon_frame_count) and max(sc) <= 8
        assert len(frame_patterns) <= WEAPON_PATTERN_CAP
        shotgun_frame_count.append(cnt)
        shotgun_frame_patterns.append(frame_patterns)

    patterns = []
    pattern_ids = {}

    def pattern_id(pixels):
        encoded = encode_tile(pixels[:8]) + encode_tile(pixels[8:])
        if not any(encoded):
            return None
        if encoded not in pattern_ids:
            pattern_ids[encoded] = len(patterns)
            patterns.append(encoded)
        return pattern_ids[encoded]

    meta_first, meta_count = [], []
    sprite_dx, sprite_dy, sprite_tile, sprite_attr = [], [], [], []
    kind_base, kind_world_h = [], []
    frame_masks = []
    for names, attr, levels, class_heights in WORLD_SPRITES:
        kind_base.append(len(meta_first))
        frame_masks.append(len(names) - 1)
        assert len(names) & (len(names) - 1) == 0
        thresholds = _sprite_thresholds(wadlib, wad, palette, names)
        native_h = None
        for frame_index, name in enumerate(names):
            _width, height, _left, _top, _source = wadlib.decode_picture(wad, name)
            native_h = height if native_h is None else native_h
            heights = (class_heights if isinstance(class_heights[0], int)
                       else class_heights[frame_index])
            for target_h in heights:
                image = _scaled_picture(
                    wadlib, wad, palette, name, target_h, thresholds, levels)
                image_h, image_w = len(image), len(image[0])
                image_x = -(image_w // 2)
                image_y = -image_h
                cell_x0 = (image_x // 8) * 8
                cell_x1 = ((image_x + image_w + 7) // 8) * 8
                cell_y0 = (image_y // 16) * 16
                first = len(sprite_tile)
                for dy in range(cell_y0, 0, 16):
                    for dx in range(cell_x0, cell_x1, 8):
                        pixels = []
                        for py in range(16):
                            sy = dy + py - image_y
                            pixels.append([
                                image[sy][dx + px - image_x]
                                if (0 <= sy < image_h and
                                    0 <= dx + px - image_x < image_w) else 0
                                for px in range(8)
                            ])
                        pattern = pattern_id(pixels)
                        if pattern is None:
                            continue
                        sprite_dx.append(dx & 0xFF)
                        sprite_dy.append(dy & 0xFF)
                        sprite_tile.append(sprite_tile_byte(pattern))
                        sprite_attr.append(attr)
                meta_first.append(first)
                meta_count.append(len(sprite_tile) - first)
                assert meta_count[-1] > 0
        kind_world_h.append(max(1, round(native_h * 0.4)))

    # Stateful E1M1 things + Shotgun Guy (kind 14 aliases POSS, tinted Pal 3).
    for source_kind in (0, 0, 2, 1, 1, 1, 1, 1, 4, 4):
        kind_base.append(kind_base[source_kind])
        frame_masks.append(frame_masks[source_kind])
        kind_world_h.append(kind_world_h[source_kind])

    barrel_exp_meta_first, barrel_exp_meta_count = [], []
    barrel_exp_dx, barrel_exp_dy = [], []
    barrel_exp_tile, barrel_exp_attr = [], []
    thresholds = _sprite_thresholds(
        wadlib, wad, palette, BARREL_EXPLOSION_FRAMES)
    for name in BARREL_EXPLOSION_FRAMES:
        for target_h in BARREL_EXP_CLASS_HEIGHTS:
            image = _scaled_picture(
                wadlib, wad, palette, name, target_h, thresholds, (3, 1, 2))
            image_h, image_w = len(image), len(image[0])
            image_x = -(image_w // 2)
            image_y = -image_h
            cell_x0 = (image_x // 8) * 8
            cell_x1 = ((image_x + image_w + 7) // 8) * 8
            cell_y0 = (image_y // 16) * 16
            first = len(barrel_exp_tile)
            for dy in range(cell_y0, 0, 16):
                for dx in range(cell_x0, cell_x1, 8):
                    pixels = []
                    for py in range(16):
                        sy = dy + py - image_y
                        pixels.append([
                            image[sy][dx + px - image_x]
                            if (0 <= sy < image_h and
                                0 <= dx + px - image_x < image_w) else 0
                            for px in range(8)
                        ])
                    pattern = pattern_id(pixels)
                    if pattern is None:
                        continue
                    barrel_exp_dx.append(dx & 0xFF)
                    barrel_exp_dy.append(dy & 0xFF)
                    barrel_exp_tile.append(sprite_tile_byte(pattern))
                    barrel_exp_attr.append(0)
            barrel_exp_meta_first.append(first)
            barrel_exp_meta_count.append(len(barrel_exp_tile) - first)
            assert barrel_exp_meta_count[-1] > 0

    assert len(barrel_exp_meta_first) == len(BARREL_EXPLOSION_FRAMES) * 2
    assert len(barrel_exp_meta_count) == len(barrel_exp_meta_first)
    assert len(barrel_exp_dx) == len(barrel_exp_tile)
    assert len(barrel_exp_dy) == len(barrel_exp_tile)
    assert len(barrel_exp_attr) == len(barrel_exp_tile)
    world_pattern_count = len(patterns)
    # Bake Imp fireball (BAL1A0) into remaining 3 slots of the 6KB world atlas
    # (1 pattern for 8px far, 2 patterns for 16px near -> 188 + 3 = 191 <= 192).
    fb_pal = [NES_PAL[i] for i in WEAPON_PALETTE[1:]]
    fb_tiles = []
    for fbh in (8, 16):
        img = _scaled_picture_rgb(wadlib, wad, palette, "BAL1A0", fbh, fbh)
        qfb = [[0] * fbh for _ in range(16)]
        yoff = 4 if fbh == 8 else 0
        for y in range(fbh):
            for x in range(fbh):
                if img[y][x] is not None:
                    qfb[yoff + y][x] = 1 + min(
                        range(3), key=lambda i: _wdist(img[y][x], fb_pal[i]))
        for dx in range(0, fbh, 8):
            pix = [row[dx:dx + 8] for row in qfb]
            pat = pattern_id(pix)
            assert pat is not None
            fb_tiles.append(sprite_tile_byte(pat))
    assert len(fb_tiles) == 3
    # Bake decorative E1M1 props (kinds 15..19) into the 7th 1KB world sprite page
    # (patterns 191..223), deduplicating identical metasprite cell slices.
    prop_slice_cache = {}
    for names, attr, levels, class_heights in PROP_SPRITES:
        kind_base.append(len(meta_first))
        frame_masks.append(len(names) - 1)
        assert len(names) == 1
        thresholds = _sprite_thresholds(wadlib, wad, palette, names)
        name = names[0]
        _width, native_h, _left, _top, _source = wadlib.decode_picture(wad, name)
        for target_h in class_heights:
            image = _scaled_picture(
                wadlib, wad, palette, name, target_h, thresholds, levels)
            image_h, image_w = len(image), len(image[0])
            image_x = -(image_w // 2)
            image_y = -image_h
            cell_x0 = (image_x // 8) * 8
            cell_x1 = ((image_x + image_w + 7) // 8) * 8
            cell_y0 = (image_y // 16) * 16
            cells = []
            for dy in range(cell_y0, 0, 16):
                for dx in range(cell_x0, cell_x1, 8):
                    pixels = []
                    for py in range(16):
                        sy = dy + py - image_y
                        pixels.append([
                            image[sy][dx + px - image_x]
                            if (0 <= sy < image_h and
                                0 <= dx + px - image_x < image_w) else 0
                            for px in range(8)
                        ])
                    pattern = pattern_id(pixels)
                    if pattern is None:
                        continue
                    cells.append((dx & 0xFF, dy & 0xFF,
                                  sprite_tile_byte(pattern), attr))
            key = tuple(cells)
            if key in prop_slice_cache:
                first, count = prop_slice_cache[key]
            else:
                first = len(sprite_tile)
                for cdx, cdy, ctile, cattr in cells:
                    sprite_dx.append(cdx)
                    sprite_dy.append(cdy)
                    sprite_tile.append(ctile)
                    sprite_attr.append(cattr)
                count = len(sprite_tile) - first
                prop_slice_cache[key] = (first, count)
            meta_first.append(first)
            meta_count.append(count)
            assert count > 0
        kind_world_h.append(max(1, min(32, round(native_h * 0.4))))
    assert len(patterns) <= WORLD_PATTERN_CAP, f"world patterns {len(patterns)} > {WORLD_PATTERN_CAP}"
    assert len(sprite_tile) <= 255, f"world cells {len(sprite_tile)} > 255"
    assert len(barrel_exp_tile) <= 255
    assert all(v <= 255 for v in meta_first + meta_count)
    assert all(v <= 255 for v in
               barrel_exp_meta_first + barrel_exp_meta_count)
    world_pattern_data = b"".join(patterns).ljust(7 * 1024, b"\0")
    weapon_pattern_data = b"".join(
        b"".join(frame).ljust(1024, b"\0")
        for frame in weapon_frame_patterns)
    shotgun_pattern_data = b"".join(
        b"".join(frame).ljust(1024, b"\0")
        for frame in shotgun_frame_patterns)
    pattern_data = (world_pattern_data + weapon_pattern_data +
                    shotgun_pattern_data).ljust(4 * BANK_BYTES, b"\0")
    assert len(pattern_data) == 4 * BANK_BYTES
    weapon_chr_pages = [WEAPON_CHR_BASE_PAGE + frame
                        for frame in range(len(WEAPON_FRAMES))]
    shotgun_chr_pages = [SHOTGUN_CHR_BASE_PAGE + frame
                         for frame in range(len(SHOTGUN_FRAMES))]
    metadata = {
        "sprite_palettes": SPRITE_PALETTES,
        "weapon_oam": weapon_oam,
        "weapon_frame_first": weapon_frame_first,
        "weapon_frame_count": weapon_frame_count,
        "weapon_frame_pattern_count": [len(frame) for frame in weapon_frame_patterns],
        "weapon_chr_page_lo": [page & 0xFF for page in weapon_chr_pages],
        "weapon_chr_page_hi": [page >> 8 for page in weapon_chr_pages],
        "shotgun_oam": shotgun_oam,
        "shotgun_frame_first": shotgun_frame_first,
        "shotgun_frame_count": shotgun_frame_count,
        "shotgun_chr_page_lo": [page & 0xFF for page in shotgun_chr_pages],
        "shotgun_chr_page_hi": [page >> 8 for page in shotgun_chr_pages],
        "fireball_tiles": fb_tiles,
        "weapon_scan_count": weapon_scan_count,
        "world_kind_meta_base": kind_base,
        "world_kind_frame_mask": frame_masks,
        "world_kind_world_h": kind_world_h,
        "world_meta_first": meta_first,
        "world_meta_count": meta_count,
        "world_sprite_dx": sprite_dx,
        "world_sprite_dy": sprite_dy,
        "world_sprite_tile": sprite_tile,
        "world_sprite_attr": sprite_attr,
        "barrel_exp_meta_first": barrel_exp_meta_first,
        "barrel_exp_meta_count": barrel_exp_meta_count,
        "barrel_exp_dx": barrel_exp_dx,
        "barrel_exp_dy": barrel_exp_dy,
        "barrel_exp_tile": barrel_exp_tile,
        "barrel_exp_attr": barrel_exp_attr,
        "pattern_count": len(patterns),
        "world_pattern_count": len(patterns),
    }
    lut01_names = ("sprite_palettes", "world_kind_meta_base",
                   "world_kind_frame_mask", "world_kind_world_h",
                   "world_meta_first", "world_meta_count", "world_sprite_dx",
                   "world_sprite_dy", "world_sprite_tile", "world_sprite_attr",
                   "barrel_exp_meta_first", "barrel_exp_meta_count",
                   "barrel_exp_dx", "barrel_exp_dy", "barrel_exp_tile",
                   "barrel_exp_attr")
    fixed_names = ("weapon_frame_first", "weapon_frame_count",
                   "weapon_frame_pattern_count", "weapon_chr_page_lo",
                   "weapon_chr_page_hi", "weapon_scan_count", "weapon_oam")
    assert sum(len(metadata[name]) for name in lut01_names) <= 0x2000
    assert sum(len(metadata[name]) for name in fixed_names) <= 0x2000
    return pattern_data, metadata


def strip_ramp_err(rgb_rows, thr, ramp_rgbs):
    """Per-ramp fit error of one RGB strip: bin pixels by the texture
    thresholds, then compare each bin's chroma-weighted mean —
    luminance-scaled to the candidate color, the same trick ramp_base
    uses — against the ramp's NES colors."""
    t25, t50, t75 = thr
    sums = {1: [0.0, 0.0, 0.0, 0.0], 2: [0.0, 0.0, 0.0, 0.0],
            3: [0.0, 0.0, 0.0, 0.0]}
    for row in rgb_rows:
        for p in row:
            lm = _lum(p)
            if lm < t25:
                continue                # black bin has no hue vote
            c = 1 if lm >= t75 else (2 if lm >= t50 else 3)
            s = sums[c]
            wt = max(p) - min(p) + 1
            s[0] += p[0] * wt
            s[1] += p[1] * wt
            s[2] += p[2] * wt
            s[3] += wt
    errs = []
    for cols in ramp_rgbs:
        err = 0.0
        for c in (1, 2, 3):
            s = sums[c]
            if s[3] <= 0:
                continue
            rgb = (s[0] / s[3], s[1] / s[3], s[2] / s[3])
            nes = cols[c - 1]
            sc = _lum(nes) / max(_lum(rgb), 1.0)
            err += s[3] * _wdist((rgb[0] * sc, rgb[1] * sc, rgb[2] * sc), nes)
        errs.append(err)
    return errs


def texture_strips_wad(rgb_maps, thresholds, ramp_bases, ramp_of):
    """-> strips[ti] = ('rgb', rgbmap 64x64, ramps[8], p33, p66).
    Ramp coherence: the texture's majority ramp wins unless a strip prefers
    the other ramp by a wide margin (< 0.55x error), then a neighbor pass
    flips isolated deviants back — near-ties and lone strips follow the
    majority, so walls don't stripe; genuinely distinct features (silver
    panel runs in a tan wall) still switch. Zoomed 16-phase slices inherit
    the parent 8-texel strip's ramp."""
    ramp_rgbs = [[NES_PAL[v] for v in base] for base in ramp_bases]
    strips = []
    for ti, (rgbmap, thr) in enumerate(zip(rgb_maps, thresholds)):
        rows_of = [[rgbmap[y][p * 8:(p + 1) * 8]
                    for y in range(len(rgbmap))]
                   for p in range(8)]
        errs = [strip_ramp_err(rows_of[p], thr, ramp_rgbs)
                for p in range(8)]
        # Preserve the texture-level warm/cool clustering.  Let only strongly
        # distinct strips switch ramp; choosing the majority solely by total
        # strip error turned STARTAN's tan frame gray because its broad silver
        # center outweighed the material identity of the texture.
        major = ramp_of[ti]
        ramps = []
        for p in range(8):
            ramp = major
            other = 1 - major
            if errs[p][other] < 0.55 * errs[p][major]:
                ramp = other
            ramps.append(ramp)
        # isolated deviant strips (both neighbors = majority) revert
        for p in range(8):
            if ramps[p] != major:
                left = ramps[p - 1] if p > 0 else major
                right = ramps[p + 1] if p < 7 else major
                if left == major and right == major:
                    ramps[p] = major
        # 16-texel ramp blocks: every class with tw <= 16 sees identical
        # ramp boundaries, so palette regions stay put as classes change
        # with distance (they used to pop at class transitions)
        blocks = [ramps[2 * b] if ramps[2 * b] == ramps[2 * b + 1] else major
                  for b in range(4)]
        ramps = [blocks[p >> 1] for p in range(8)]
        # Preserve the bins that actually selected each baked ramp.  Sector
        # palettes must keep this assignment stable; independently splitting
        # a room's textures can otherwise reinterpret bit 7 and recolor walls.
        sums = [{c: [0.0, 0.0, 0.0, 0.0] for c in (1, 2, 3)}
                for _ in range(2)]
        t25, t50, t75 = thr
        for y, row in enumerate(rgbmap):
            for x, px in enumerate(row):
                lm = _lum(px)
                if lm < t25:
                    continue
                c = 1 if lm >= t75 else (2 if lm >= t50 else 3)
                s = sums[ramps[x >> 3]][c]
                wt = max(px) - min(px) + 1
                s[0] += px[0] * wt
                s[1] += px[1] * wt
                s[2] += px[2] * wt
                s[3] += wt
        ramp_bins = []
        for rs in sums:
            ramp_bins.append({c: tuple(v) for c, v in rs.items()})
        strips.append(("rgb", rgbmap, ramps, thr, ramp_bins))
    return strips


def texture_strips_indexed(index_maps, ramp_of):
    """--game path: textures are already 3-color index maps; every strip
    inherits the texture's ramp and keeps nearest-neighbor rescale."""
    return [("idx", tex, [ramp_of[ti]] * 8, None, None)
            for ti, tex in enumerate(index_maps)]


def split_ramps(tex_bins):
    """Assign each texture to ramp 0 (warm) or 1 (cool) by median warmth,
    then merge bins per ramp. Returns (ramp_of[], binsA, binsB)."""
    warmth = [b[2][0] - b[2][2] for b in tex_bins]   # mid bin r - b
    order = sorted(range(len(warmth)), key=lambda i: -warmth[i])
    ramp_of = [1] * len(tex_bins)
    for i in order[:max(1, len(order) // 2)]:
        ramp_of[i] = 0
    merged = [{c: [0.0, 0.0, 0.0, 0] for c in (1, 2, 3)} for _ in range(2)]
    for i, bins in enumerate(tex_bins):
        m = merged[ramp_of[i]]
        for c in (1, 2, 3):
            for k in range(3):
                m[c][k] += bins[c][k]
            m[c][3] += 1
    out = []
    for m in merged:
        out.append({c: (v[0] / max(v[3], 1), v[1] / max(v[3], 1),
                        v[2] / max(v[3], 1)) for c, v in m.items()})
    return ramp_of, out[0], out[1]


BACKDROP = 0x0F     # ceiling color (black): ceilings are BLANK tiles showing
                    # the backdrop, which lets shared edge tiles carry a
                    # "ceiling-colored" region under any wall palette. (Was
                    # $00 gray on paper, but the runtime always displayed
                    # black until the per-frame NMI palette load made the
                    # entry authoritative.)


def ramp_base(bins):
    """bins {1: rgb[w], 2: rgb[w], 3: rgb[w]} -> 3 NES colors at fixed
    rows 3/2/1.  An optional fourth component weights the hue fit.

    Doom textures are dark overall, so raw nearest-color matching lands in
    NES row 0 and the light ramp dies. Instead: pin the bins to fixed rows
    and match only the HUE, comparing against the bin color scaled to each
    candidate's luminance. One hue column is chosen for the WHOLE ramp
    (summed over the three bins) — per-row independent matching produced
    incoherent ramps like yellow/gray/black."""
    rows = {1: 3, 2: 2, 3: 1}
    best_col, bd = 0, 1e18
    for col in range(13):               # cols 13-15 are blacker-than-black
        d = 0.0
        for c in (1, 2, 3):
            rgb = bins[c]
            weight = rgb[3] if len(rgb) > 3 else 1.0
            lum = 0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]
            nes = NES_PAL[(rows[c] << 4) | col]
            nlum = 0.299 * nes[0] + 0.587 * nes[1] + 0.114 * nes[2]
            s = nlum / max(lum, 1.0)
            d += weight * (0.3 * (rgb[0] * s - nes[0]) ** 2
                           + 0.59 * (rgb[1] * s - nes[1]) ** 2
                           + 0.11 * (rgb[2] * s - nes[2]) ** 2)
        if d < bd:
            best_col, bd = col, d
    base = [(rows[c] << 4) | best_col for c in (1, 2, 3)]
    if best_col == 0:
        # NES $30 and $20 are both white: gray ramps use rows 2/1/0 so all
        # three stay distinct
        base = [v - 0x10 for v in base]
    return base


def derive_palettes(ramp_bases, bridge_pal3=False):
    """Two hue ramps x two light levels:
    palette 0/1 = ramp A light 0/1, palette 2/3 = ramp B light 0/1.
    When bridge_pal3=True (E1M1 Option C), palette 3 becomes a warm+floor/ceil
    bridge [0x0F, warm_mid, floor_lt, floor_dk] so sloped warm wall edges blend
    pixel-for-pixel into gray/nukage floors and dithered ceilings with zero
    black gaps."""
    pals = []
    for base in ramp_bases:
        for light in range(2):
            pals.append(BACKDROP)
            for v in base:
                row, hue = v >> 4, v & 0x0F
                r = row - light
                if r < 0:
                    # Gray dark ramp uses $2D (dark charcoal) instead of $0F
                    # black so dark floors and shaded cool walls keep tonal depth.
                    pals.append(0x2D if hue == 0 else 0x0F)
                else:
                    pals.append((r << 4) | hue)
    if bridge_pal3:
        pals[12:16] = [BACKDROP, ramp_bases[0][1], ramp_bases[1][1], ramp_bases[1][2]]
    return pals


BAYER4 = (
    ( 0,  8,  2, 10),
    (12,  4, 14,  6),
    ( 3, 11,  1,  9),
    (15,  7, 13,  5),
)

# Smooth centered 4x4 Bayer offset in [-0.41, +0.41] for fine tone blending
def _bayer_tone(tone, x, y, spread=0.82):
    """Map continuous tone in [0.0..3.0] (0=black, 1=c3, 2=c2, 3=c1) to NES
    color index {0, 3, 2, 1} using centered 4x4 Bayer ordered dithering."""
    off = ((BAYER4[y & 3][x & 3] + 0.5) / 16.0 - 0.5) * spread
    q = int(tone + 0.5 + off)
    if q <= 0:
        return 0
    if q == 1:
        return 3
    if q == 2:
        return 2
    return 1


# Mean wall tone for each baked density d=0..3 (matches L=0.5 of WAD textures)
# Keeps d=2/3 readable in far hangar fog without crushing wall detail to black.
WALL_TONE_BIAS = (0.90, 0.62, 0.38, 0.22)
WALL_TONE_GAIN = (2.05, 1.85, 1.62, 1.38)


def _bayer_wall(d, x, y):
    """Smooth Bayer 4x4 silhouette fill matching the mid-tone of WAD shade d."""
    t = WALL_TONE_BIAS[d] + 0.50 * WALL_TONE_GAIN[d]
    return _bayer_tone(t, x, y, spread=0.78)


# 10-level continuous per-pixel Bayer 4x4 floor gradient (0=horizon black .. 9=near hangar).
# Stays strictly within indices {0, 3, 2} ($0F, $00, $10) so Palette 2 (cool/floor) and
# Palette 3 (warm+floor bridge) render 100% bit-identical floor pixels on all rows 10..19.
FLOOR_KNOTS = (0.00, 0.14, 0.32, 0.54, 0.78, 1.04, 1.32, 1.58, 1.82, 1.98)
CEIL_KNOTS  = (0.00, 0.14, 0.30, 0.48)


def _bayer_floor(level, x, y):
    """Continuous per-pixel vertical Bayer 4x4 floor gradient in {0, 3, 2}."""
    lvl = max(0, min(9, level))
    if lvl == 0:
        return 0
    t0 = FLOOR_KNOTS[lvl - 1]
    t1 = FLOOR_KNOTS[lvl]
    t = t0 + (t1 - t0) * (y + 0.5) / 8.0
    c = _bayer_tone(t, x, y, spread=0.98)
    return 2 if c == 1 else c


def _bayer_ceil(level, x, y):
    """Continuous per-pixel vertical Bayer 4x4 ceiling gradient in {0, 3, 2}."""
    lvl = max(0, min(3, level))
    if lvl <= 0:
        return 0
    t_top = CEIL_KNOTS[lvl]
    t_bot = CEIL_KNOTS[lvl - 1]
    t = t_top + (t_bot - t_top) * (y + 0.5) / 8.0
    c = _bayer_tone(t, x, y, spread=0.98)
    return 2 if c == 1 else c


def _bayer_warm_bridge(dark, x, y):
    """Warm wall fill for Palette 3 bridge [0=$0F, 1=warm_mid, 2=floor_lt, 3=floor_dk].
    Uses ONLY indices {0, 1} so floor colors never leak into warm walls:
      dark=0 (bright warm): 15/16 warm_mid + 1/16 subtle grain
      dark=1 (shaded warm):  9/16 warm_mid + 7/16 black (matches dark brown $17)."""
    b = BAYER4[y & 3][x & 3]
    if dark == 0:
        return 1 if b >= 1 else 0
    return 1 if b >= 7 else 0


def build_slope_top_near_bank(ceil_lvl):
    """Build 256-tile sloped top silhouette bank blending pixel-for-pixel into
    continuous ceiling gradient level ceil_lvl (1..3):
      slots 0, 1 ($00/$40, Pal 2): cool wall bright/dark + exact ceiling
      slots 2, 3 ($80/$C0, Pal 3): warm wall bright/dark + exact ceiling."""
    bk = bytearray()
    for slot in range(4):
        for a in range(8):
            ka = SLOPE_K_MAP[a]
            for b in range(8):
                kb = SLOPE_K_MAP[b]
                pix = [[0] * 8 for _ in range(8)]
                for x in range(8):
                    k = int(round(ka + (kb - ka) * (x + 0.5) / 8.0))
                    edge_y = 8 - k
                    for y in range(8):
                        if y >= edge_y:
                            if slot < 2:
                                d = 0 if slot == 0 else 2
                                if y == edge_y and 2 <= k < 8:
                                    pix[y][x] = 0 if d >= 2 else 3
                                else:
                                    pix[y][x] = _bayer_wall(d, x, y)
                            else:
                                pix[y][x] = _bayer_warm_bridge(slot - 2, x, y)
                        else:
                            pix[y][x] = _bayer_ceil(ceil_lvl, x, y)
                bk.extend(encode_tile(pix))
    assert len(bk) // TILE_BYTES == 256
    return bytes(bk)


def texture_style_byte(slot_index, ramp):
    """Pack hue ramp (bit 7) and texture slot index (0..15) for Option C
    VQ codebook lookup."""
    return (ramp << 7) | (slot_index & 0x1F)


def _resample_wad_128x64(wadpath, names):
    """Compose each WAD texture at native aspect, repeating narrower trim
    textures (e.g. 32/64-wide) seamlessly to 128px wide, then box-resample to
    128x64 RGB (16 horizontal phases x 8 vertical tile rows)."""
    import wadlib
    wad = wadlib.Wad(wadpath)
    defs = wadlib.texture_defs(wad)
    pnames = wadlib._patch_names(wad)
    pal = wadlib.playpal(wad)
    out = []
    for name in names:
        w, h, img = wadlib.compose_texture(wad, defs, pnames, name)
        src = [[pal[img[x][y]] for x in range(w)] for y in range(h)]
        if w < 128:
            src = [[row[x % w] for x in range(128)] for row in src]
        out.append(box_resample(src, 128, 64))
    return out


def _bilateral_smooth(norm, passes=2, sigma_r=0.16):
    """Edge-preserving 3x3 bilateral smoothing (BX3D pre-smoothing): removes
    photographic grain so VQ clusters cleanly while keeping Doom's panel seams,
    rivets, and console bezels sharp."""
    h, w = len(norm), len(norm[0])
    cur = [row[:] for row in norm]
    inv2s2 = 1.0 / (2.0 * sigma_r * sigma_r)
    for _ in range(passes):
        nxt = [[0.0] * w for _ in range(h)]
        for y in range(h):
            ym, yp = (y - 1) % h, (y + 1) % h
            row_m, row_c, row_p = cur[ym], cur[y], cur[yp]
            dst = nxt[y]
            for x in range(w):
                xm, xp = (x - 1) % w, (x + 1) % w
                c = row_c[x]
                acc = c * 2.0
                wt = 2.0
                for v in (row_m[xm], row_m[x], row_m[xp],
                          row_c[xm],           row_c[xp],
                          row_p[xm], row_p[x], row_p[xp]):
                    diff = v - c
                    w0 = math.exp(-(diff * diff) * inv2s2)
                    acc += v * w0
                    wt += w0
                dst[x] = acc / wt
        cur = nxt
    return cur


def _tile_desc16(buf):
    """16-element 2x2 block sum descriptor (values 0..12) for fast VQ search."""
    desc = []
    for by in range(0, 64, 16):
        for bx in range(0, 8, 2):
            i = by + bx
            desc.append(buf[i] + buf[i + 1] + buf[i + 8] + buf[i + 9])
    return tuple(desc)


TONE_TO_COLOR = (0, 3, 2, 1)
# Endpoint index 0..7 -> wall pixel height 0..6, 8 so a=7 / b=7 touches the
# full tile boundary seamlessly with zero 1-pixel crack across crossed rows.
SLOPE_K_MAP = (0, 1, 2, 3, 4, 5, 6, 8)
VQ_SLOPES = (-4, -2, -1, 0, 1, 2, 4)
VQ_CHR_BASE = 11
VQ_MAX_TILES = (60 - VQ_CHR_BASE) * BANK_TILES  # 49 banks = 12,544 tiles


def option_a_banks(flat_bank=60, wad_maps_128x64=None):
    """Prebake Option C (BX3D VQ Codebook + 7 perspective slopes + pre-smoothed
    real WAD textures + seamless Bayer floor/ceiling edge blending):
      Bank 0:       SLOPE_TOP_BANK (wall-to-black ceiling, 4 shades x 64 slopes)
      Banks 1..8:   SLOPE_BOT_COOL_0..7 (exact floor-matched cool wall-to-floor)
      Bank 9:       SLOPE_BOT_WARM (dark AO contact-shadow warm wall-to-floor)
      Bank 10:      SLOPE_TOP_NEAR (cool wall-to-dithered-ceiling for near rows)
      Banks 11..59: Up to 12,544 BX3D VQ codebook tiles covering all 16 WAD
                    textures x 7 slopes (-4..+4) x 4 Bayer shades x 16 u x 8 v
      Bank 60:      FLAT_BANK (legacy 0..148 + 10 smooth floor + 4 ceil tiles).
    Returns (chr_bytes, used_tiles, flat_bank, cb_bytes_112k)."""
    banks = [bytearray() for _ in range(flat_bank + 1)]

    # --- Bank 0: sloped top silhouette (wall below, black ceiling above) ---
    b0 = banks[0]
    for d in range(4):
        for a in range(8):
            ka = SLOPE_K_MAP[a]
            for b in range(8):
                kb = SLOPE_K_MAP[b]
                pix = [[0] * 8 for _ in range(8)]
                for x in range(8):
                    k = int(round(ka + (kb - ka) * (x + 0.5) / 8.0))
                    edge_y = 8 - k
                    for y in range(8):
                        if y >= edge_y:
                            if y == edge_y and 2 <= k < 8:
                                pix[y][x] = 0 if d >= 2 else 3
                            else:
                                pix[y][x] = _bayer_wall(d, x, y)
                b0.extend(encode_tile(pix))
    assert len(b0) // TILE_BYTES == 256

    # --- Banks 1..8: 8 exact floor-matched sloped bottom banks (fl_lvl 2..9 = rows 12..19) ---
    # Slots 0,1 ($00/$40, Pal 2): cool wall bright/dark + exact floor
    # Slots 2,3 ($80/$C0, Pal 3): warm wall bright/dark + exact floor (ZERO black gap!)
    for bi in range(8):
        fl_lvl = bi + 2
        bk = banks[1 + bi]
        for slot in range(4):
            for a in range(8):
                ka = SLOPE_K_MAP[a]
                for b in range(8):
                    kb = SLOPE_K_MAP[b]
                    pix = [[0] * 8 for _ in range(8)]
                    for x in range(8):
                        k = int(round(ka + (kb - ka) * (x + 0.5) / 8.0))
                        for y in range(8):
                            if y < k:
                                if slot < 2:
                                    d = 0 if slot == 0 else 2
                                    if y == k - 1 and 2 <= k < 8:
                                        pix[y][x] = 0 if d >= 2 else 3
                                    else:
                                        pix[y][x] = _bayer_wall(d, x, y)
                                else:
                                    pix[y][x] = _bayer_warm_bridge(slot - 2, x, y)
                            else:
                                pix[y][x] = _bayer_floor(fl_lvl, x, y)
                    bk.extend(encode_tile(pix))
        assert len(bk) // TILE_BYTES == 256

    # --- Bank 9: warm-wall sloped bottom silhouette (dark AO contact shadow) ---
    b9 = banks[9]
    for d in range(4):
        for a in range(8):
            ka = SLOPE_K_MAP[a]
            for b in range(8):
                kb = SLOPE_K_MAP[b]
                pix = [[0] * 8 for _ in range(8)]
                for x in range(8):
                    k = int(round(ka + (kb - ka) * (x + 0.5) / 8.0))
                    for y in range(8):
                        if y < k:
                            if y == k - 1 and 2 <= k < 8:
                                pix[y][x] = 0 if d >= 2 else 3
                            else:
                                pix[y][x] = _bayer_wall(d, x, y)
                        else:
                            pix[y][x] = 0
                b9.extend(encode_tile(pix))
    assert len(b9) // TILE_BYTES == 256

    # --- Bank 10: near cool-wall sloped top silhouette (blends into ceil lvl 1, row 2) ---
    banks[10].extend(build_slope_top_near_bank(1))
    assert len(banks[10]) // TILE_BYTES == 256

    # --- Banks 11..59: Option C BX3D VQ Codebook (16 or 32 WAD textures x 7 slopes) ---
    maps = list(wad_maps_128x64 or [])
    ntex_cb = 32 if len(maps) > 16 else 16
    while len(maps) < ntex_cb:
        maps.append(maps[0] if maps else [[(128, 128, 128)] * 128 for _ in range(64)])

    # Pre-smooth + gently sharpen each 128x64 texture once
    smoothed = []
    for ti in range(ntex_cb):
        rgb = maps[ti]
        lums = sorted(_lum(p) for row in rgb for p in row)
        n = len(lums)
        lo = lums[max(0, n // 20)]
        hi = lums[min(n - 1, (n * 19) // 20)]
        span = max(24.0, hi - lo)
        norm = [
            [max(0.0, min(1.0, (_lum(p) - lo) / span)) for p in row]
            for row in rgb
        ]
        sm = _bilateral_smooth(norm, passes=2, sigma_r=0.16)
        sharp = [[0.0] * 128 for _ in range(64)]
        for y in range(64):
            ym, yp = (y - 1) & 63, (y + 1) & 63
            for x in range(128):
                xm, xp = (x - 1) & 127, (x + 1) & 127
                avg = 0.25 * (sm[ym][x] + sm[yp][x] + sm[y][xm] + sm[y][xp])
                v = sm[y][x] + 0.25 * (sm[y][x] - avg)
                sharp[y][x] = 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)
        smoothed.append(sharp)

    # Precompute shear row offsets for all 5 slopes x 8 pixels
    shear_y = [
        [int(round(dy_slope * (px - 3.5) / 8.0)) for px in range(8)]
        for dy_slope in VQ_SLOPES
    ]
    bayer_off = [
        [((BAYER4[py & 3][px & 3] + 0.5) / 16.0 - 0.5) * 0.80 for px in range(8)]
        for py in range(8)
    ]

    # Generate all logical tone tiles in bank order (7 slopes = 57,344 tiles):
    # cb_idx = s * 2 + (t >> 3), t_local = t & 7, entry = (d << 7) | (up << 3) | vr
    nslopes = len(VQ_SLOPES)
    logical = []  # flat list of bytes(64) tones (0..3)
    for s_idx in range(nslopes):
        sy_off = shear_y[s_idx]
        for ti in range(ntex_cb):
            tex = smoothed[ti]
            for d in range(4):
                bias = WALL_TONE_BIAS[d]
                gain = WALL_TONE_GAIN[d]
                for up in range(16):
                    x0 = up * 8
                    for vr in range(8):
                        y0 = vr * 8
                        buf = bytearray(64)
                        k = 0
                        for py in range(8):
                            bo = bayer_off[py]
                            ybase = y0 + py
                            for px in range(8):
                                sy = (ybase - sy_off[px]) & 63
                                t = bias + gain * tex[sy][x0 + px]
                                q = int(t + 0.5 + bo[px])
                                buf[k] = 0 if q <= 0 else (3 if q >= 3 else q)
                                k += 1
                        logical.append(bytes(buf))

    counts = Counter(logical)
    ranked = [tile for tile, _ in counts.most_common()]
    exact_unique = len(ranked)
    kept = ranked[:VQ_MAX_TILES]
    tile_to_cid = {t: i for i, t in enumerate(kept)}

    # Map rare tail tiles beyond VQ_MAX_TILES to nearest perceptual neighbor
    tail_merged = 0
    if exact_unique > VQ_MAX_TILES:
        buckets = {}
        kept_descs = []
        for cid, tbuf in enumerate(kept):
            desc = _tile_desc16(tbuf)
            kept_descs.append(desc)
            mb = sum(desc) // 4
            buckets.setdefault(mb, []).append(cid)
        for tbuf in ranked[VQ_MAX_TILES:]:
            desc = _tile_desc16(tbuf)
            mb = sum(desc) // 4
            cands = []
            for delta in (0, -1, 1, -2, 2, -3, 3):
                cands.extend(buckets.get(mb + delta, ()))
                if len(cands) >= 64 and abs(delta) >= 1:
                    break
            if not cands:
                cands = range(len(kept))
            best_cid = 0
            best_err = 1 << 30
            for cid in cands:
                kd = kept_descs[cid]
                err = 0
                for j in range(16):
                    diff = desc[j] - kd[j]
                    err += diff * diff
                    if err >= best_err:
                        break
                if err < best_err:
                    best_err = err
                    best_cid = cid
            tile_to_cid[tbuf] = best_cid
            tail_merged += 1

    print(f"Option C VQ: {len(logical)} logical -> {exact_unique} exact -> "
          f"{len(kept)}/{VQ_MAX_TILES} codebook tiles ({tail_merged} tail VQ-merged)")

    # Encode kept codebook tiles densely into CHR banks 11..59 (zero slack!)
    for cid, tbuf in enumerate(kept):
        b_idx = VQ_CHR_BASE + (cid // BANK_TILES)
        pix = [[TONE_TO_COLOR[tbuf[y * 8 + x]] for x in range(8)] for y in range(8)]
        banks[b_idx].extend(encode_tile(pix))

    # Build 14 or 28 x 8KB PRG codebook binary (112 KiB for 16 tex, 224 KiB for 32 tex):
    # Group A (textures 0..15):  CB00..CB13, cb_idx = s * 2 + (t >> 3)
    # Group B (textures 16..31): CB14..CB27, cb_idx = 14 + s * 2 + ((t - 16) >> 3)
    cb_banks = nslopes * (4 if ntex_cb > 16 else 2)
    cb_bin = bytearray(cb_banks * 8192)
    idx = 0
    for s_idx in range(nslopes):
        for ti in range(ntex_cb):
            if ti < 16:
                cb_idx = s_idx * 2 + (ti >> 3)
            else:
                cb_idx = nslopes * 2 + s_idx * 2 + ((ti - 16) >> 3)
            base_off = cb_idx * 8192 + (ti & 7) * 1024
            for entry in range(512):
                cid = tile_to_cid[logical[idx]]
                idx += 1
                cb_bin[base_off + entry] = cid & 0xFF
                cb_bin[base_off + 512 + entry] = VQ_CHR_BASE + (cid >> 8)

    # --- Bank 60 (FLAT_BANK): legacy tiles 0..148 + 10 smooth floor + 4 ceil ---
    fb = banks[flat_bank]
    fb.extend(solid(1))          # tile 0
    fb.extend(solid(2))          # tile 1
    fb.extend(solid(3))          # tile 2: solid floor
    fb.extend(checker(1, 2))     # tile 3: status bar
    fb.extend(bytes(16))         # tile 4: blank -> backdrop (= ceiling)
    for j in range(1, 8):        # tiles 5-11: top edges
        fb.extend(encode_tile([[0] * 8] * (8 - j) + [[2] * 8] * j))
    for j in range(1, 8):        # tiles 12-18: bottom edges
        fb.extend(encode_tile([[2] * 8] * j + [[3] * 8] * (8 - j)))
    for f in range(8):           # tiles 19-82: zero-row portal upper strips
        for b in range(8):
            fb.extend(encode_tile([
                [2 if 8 - f <= y < 8 - b else 0] * 8 for y in range(8)
            ]))
    for f in range(8):           # tiles 83-146: zero-row lower-step strips
        for b in range(8):
            fb.extend(encode_tile([
                [(0 if y < b else (2 if y < f else 3))] * 8
                for y in range(8)
            ]))
    fb.extend(encode_tile([[2] * 8] + [[0] * 8] * 7))  # tile 147
    fb.extend(encode_tile([[0] * 8] * 7 + [[2] * 8]))  # tile 148
    # Tiles 149..158: 10 smooth Bayer 4x4 floor gradient tiles
    for lvl in range(10):
        pix = [[_bayer_floor(lvl, x, y) for x in range(8)] for y in range(8)]
        fb.extend(encode_tile(pix))
    # Tiles 159..162: 4 subtle dark Bayer 4x4 ceiling gradient tiles
    for lvl in range(4):
        pix = [[_bayer_ceil(lvl, x, y) for x in range(8)] for y in range(8)]
        fb.extend(encode_tile(pix))
    assert len(fb) // TILE_BYTES == 163

    data = bytearray()
    for b in banks:
        data.extend(b.ljust(BANK_BYTES, b"\0"))
    used = sum(len(b) // TILE_BYTES for b in banks)
    return bytes(data), used, flat_bank, bytes(cb_bin)


def build_light8_table():
    """Smooth 6-band distance fog (0..5) indexed by rzh >> 7 (0..255).
    Combined with sector light (0..3) and wall-angle bias (-1..+1) -> 0..7."""
    tbl = []
    for i in range(256):
        rzh = i * 128 + 64
        z = 524288 / rzh
        if z < 55:
            v = 0
        elif z < 85:
            v = 1
        elif z < 125:
            v = 2
        elif z < 185:
            v = 3
        elif z < 280:
            v = 4
        else:
            v = 5
        tbl.append(v)
    return tbl


def slice_banks(strips, max_cls, fixed_flat=None):
    """Prescale every (texture, class, phase) column into contiguous tiles.
    strips[ti] = (kind, texmap, ramps[8], p33, p66); the per-strip ramp
    rides bit 7 of the slice_bank byte (banks stay < 64, bits 6-7 free) so
    palette choice is per-slice at zero runtime cost.

    Texels per column follow CLASS_TW (isotropic per class): wide box-
    filtered slices for far classes (stable, mip-like), narrow magnified
    slices for near ones (no column-frequency repetition).

    'rgb' textures (WAD path) are box-filtered to the class size in RGB and
    quantized+dithered at final resolution — nearest decimation turned
    distant classes into noise. 'idx' textures (synthetic --game) keep
    nearest-neighbor rescale."""
    # wad path: variable banks per texture packed sequentially into 0-59
    # (classes above the texture's max_class are pruned -- unreachable by
    # construction, since span <= world height and vshift bounds the rest);
    # game path: fixed BANKS_PER_TEX stride.
    flat_bank = fixed_flat if fixed_flat is not None \
        else len(strips) * BANKS_PER_TEX
    banks = [bytearray() for _ in range(flat_bank + 1)]
    slice_tile, slice_bank = [], []
    variants = []
    vhalf = {}
    bank = 0
    for ti, (kind, texmap, ramps, _thr, _unused) in enumerate(strips):
        if fixed_flat is None:
            bank = ti * BANKS_PER_TEX
        limit = flat_bank if fixed_flat is not None \
            else bank + BANKS_PER_TEX
        if fixed_flat is not None and ti > 0:
            bank += 1                    # each texture starts a fresh bank
        tex_bank0 = bank
        major = max(set(ramps), key=ramps.count)
        baked = {}                       # (class, phase) -> LUT entry pair
        for ci, h in enumerate(CLASSES):
            if ci > max_cls[ti]:
                # pruned: unreachable by construction; backstop points at
                # the texture's own top class (wrong scale beats garbage)
                mc = max_cls[ti]
                for p in range(CLASS_PHASES[ci]):
                    pm = p * CLASS_PHASES[mc] // CLASS_PHASES[ci]
                    t, b = baked[(mc, pm)]
                    slice_tile.append(t)
                    slice_bank.append(b)
                continue
            hpx = h * 8
            tw = CLASS_TW[ci]
            scaled = []
            if kind == "rgb":
                # box-filter every phase strip to the class size first, then
                # re-derive the luminance thresholds from the FILTERED pixels:
                # filtering compresses contrast toward the mean, and the
                # texture-global thresholds would classify everything into
                # the mid bin (distant walls went flat)
                for p in range(CLASS_PHASES[ci]):
                    rows = [texmap[y][p * tw:(p + 1) * tw]
                            for y in range(len(texmap))]
                    scaled.append(box_resample(rows, 8, hpx))
                lums = sorted(_lum(px) for s in scaled for row in s
                              for px in row)
                n = len(lums)
                cthr = (lums[n // 4], lums[n // 2], lums[(3 * n) // 4])
            for p in range(CLASS_PHASES[ci]):
                # tw <= 16 aligns to the 16-texel ramp blocks; wider (far)
                # slices span several blocks and take the texture majority
                ramp = ramps[min(7, p * tw // 8)] if tw <= 16 else major
                if kind == "rgb":
                    col = quantize_rows(scaled[p], cthr)
                else:
                    x0 = p * tw
                    col = [[texmap[y * len(texmap) // hpx][x0 + x * tw // 8]
                            for x in range(8)] for y in range(hpx)]
                if fixed_flat == 60 and (ci == 10 or
                                         (ci == 11 and ti in {0, 2, 3, 4, 5, 6, 7})):
                    # Circular half-row shift over the complete class column,
                    # not within each tile, so adjacent rows remain seamless.
                    variants.append((ti, ci, p, h, ramp, col[4:] + col[:4]))
                if len(banks[bank]) // TILE_BYTES + h > BANK_TILES:
                    bank += 1
                    assert bank < limit, "texture slices overflowed the banks"
                entry = (len(banks[bank]) // TILE_BYTES, bank | (ramp << 7))
                baked[(ci, p)] = entry
                slice_tile.append(entry[0])
                slice_bank.append(entry[1])
                for t in range(h):
                    banks[bank].extend(encode_tile(col[t * 8:(t + 1) * 8]))

    if variants:
        highest_regular = max(i for i, data in enumerate(banks[:flat_bank]) if data)
        assert highest_regular <= 42, "regular textures overlap V-half banks"
        bank = 43
        for ti, ci, phase, h, ramp, col in variants:
            if len(banks[bank]) // TILE_BYTES + h > BANK_TILES:
                bank += 1
            assert bank < flat_bank, "V-half variants overflow texture banks"
            entry = (len(banks[bank]) // TILE_BYTES, bank | (ramp << 7))
            vhalf.setdefault((ci, ti), []).append(entry)
            for t in range(h):
                banks[bank].extend(encode_tile(col[t * 8:(t + 1) * 8]))
        assert all(len(entries) == 16 for entries in vhalf.values())

    fb = banks[flat_bank]
    fb.extend(solid(1))          # tile 0
    fb.extend(solid(2))          # tile 1
    fb.extend(solid(3))          # tile 2: floor
    fb.extend(checker(1, 2))     # tile 3: status bar
    fb.extend(bytes(16))         # tile 4: blank -> backdrop (= ceiling)
    for j in range(1, 8):        # tiles 5-11: top edges, j wall rows below
        fb.extend(encode_tile([[0] * 8] * (8 - j) + [[2] * 8] * j))
    for j in range(1, 8):        # tiles 12-18: bottom edges, j wall rows above
        fb.extend(encode_tile([[2] * 8] * j + [[3] * 8] * (8 - j)))
    # Tiles 19-82: zero-row portal upper strips.  f/b are the front/back
    # ceiling fractions; wall occupies the exact interior band, with portal
    # space and ceiling both using backdrop color 0.
    for f in range(8):
        for b in range(8):
            fb.extend(encode_tile([
                [2 if 8 - f <= y < 8 - b else 0] * 8 for y in range(8)
            ]))
    # Tiles 83-146: zero-row lower-step strips.  Portal pixels are backdrop,
    # the interior band is wall, and pixels below the front floor use color 3.
    for f in range(8):
        for b in range(8):
            fb.extend(encode_tile([
                [(0 if y < b else (2 if y < f else 3))] * 8
                for y in range(8)
            ]))
    fb.extend(encode_tile([[2] * 8] + [[0] * 8] * 7))  # tile 147: upper row 0
    fb.extend(encode_tile([[0] * 8] * 7 + [[2] * 8]))  # tile 148: lower row 7
    assert len(fb) // TILE_BYTES == 149
    data = bytearray()
    for b in banks:
        data.extend(b.ljust(BANK_BYTES, b"\0"))
    used = sum(len(b) // TILE_BYTES for b in banks)
    return bytes(data), slice_tile, slice_bank, used, flat_bank, vhalf


def write_luts(path, slice_tile, slice_bank, ntex, max_cls, vperiod,
               bg_palettes, hud=None, sec_pal=None, vhalf=None,
               sprite_meta=None, title=None, tex_style=None, light8=None,
               cb_bin_name=None, cb_banks=None):
    option_a = tex_style is not None
    if option_a:
        tables = [("tex_style", (tex_style + [0] * 32)[:32]),
                  ("light8_tbl", light8),
                  ("bg_palettes", bg_palettes)]
    else:
        bases = [min(t, 15) * SLICES_PER_TEX for t in range(16)]
        tables = [("slice_tile", slice_tile), ("slice_bank", slice_bank),
                  ("tex_base_lo", [b & 0xFF for b in bases]),
                  ("tex_base_hi", [b >> 8 for b in bases]),
                  ("tex_max_class", (max_cls + [0] * 16)[:16]),
                  ("tex_vperiod", (vperiod + [1] * 16)[:16]),
                  ("bg_palettes", bg_palettes)]
    if hud:
        tables += [("hud_nt", hud[0]), ("hud_ex", hud[1])]
    with open(path, "w") as f:
        f.write("; GENERATED by tools/tilegen.py — do not edit\n")
        if option_a:
            f.write(".export tex_style, light8_tbl\n")
        else:
            f.write(".export slice_tile, slice_bank, tex_base_lo, tex_base_hi\n")
            f.write(".export tex_max_class, tex_vperiod\n")
            f.write(".export vhalf_ptr_lo, vhalf_ptr_hi\n")
        f.write(".export bg_palettes\n")
        if hud:
            f.write(".export hud_nt, hud_ex, hud_palettes\n")
            f.write(".export hud_glyph_top, hud_glyph_bottom\n")
        if sprite_meta:
            f.write(".export sprite_palettes, weapon_oam\n")
            f.write(".export WEAPON_SPRITE_COUNT : absolute\n")
            f.write(".export WEAPON_FRAME_COUNT : absolute\n")
            f.write(".export WEAPON_SLOT_CAP : absolute\n")
            f.write(".export WEAPON_PATTERN_BASE : absolute\n")
            f.write(".export WORLD_PATTERN_COUNT : absolute\n")
            f.write(".export weapon_frame_first, weapon_frame_count\n")
            f.write(".export weapon_frame_pattern_count\n")
            f.write(".export weapon_chr_page_lo, weapon_chr_page_hi\n")
            f.write(".export shotgun_oam, shotgun_frame_first, shotgun_frame_count\n")
            f.write(".export shotgun_chr_page_lo, shotgun_chr_page_hi, fireball_tiles\n")
            f.write(".export weapon_scan_count\n")
            f.write(".export world_kind_meta_base, world_kind_frame_mask\n")
            f.write(".export world_kind_world_h\n")
            f.write(".export world_meta_first, world_meta_count\n")
            f.write(".export world_sprite_dx, world_sprite_dy\n")
            f.write(".export world_sprite_tile, world_sprite_attr\n")
            f.write(".export barrel_exp_meta_first, barrel_exp_meta_count\n")
            f.write(".export barrel_exp_dx, barrel_exp_dy\n")
            f.write(".export barrel_exp_tile, barrel_exp_attr\n")
        if sec_pal:
            f.write(".export sec_pal\n")
        if title:
            f.write(".export title_nt, title_ex, title_palettes\n")
        f.write('.segment "LUT00"\n')
        for name, vals in tables:
            f.write(f"{name}:\n")
            for i in range(0, len(vals), 16):
                f.write("    .byte " + ", ".join(f"${v:02X}" for v in vals[i:i+16]) + "\n")
        # Sector palettes and sparse half-row slice tables live in the roomy
        # map bank; LUT00 has only a few hundred bytes of headroom.
        f.write('.segment "LUT01"\n')
        if not option_a:
            vhalf = vhalf or {}
            labels = []
            for idx in range(32):
                key = (10 + idx // 16, idx & 15)
                labels.append(f"vhalf_{key[0]}_{key[1]}" if key in vhalf else "0")
            f.write("vhalf_ptr_lo:\n")
            for i in range(0, 32, 16):
                f.write("    .byte " + ", ".join(
                    ("0" if s == "0" else f"<{s}") for s in labels[i:i+16]) + "\n")
            f.write("vhalf_ptr_hi:\n")
            for i in range(0, 32, 16):
                f.write("    .byte " + ", ".join(
                    ("0" if s == "0" else f">{s}") for s in labels[i:i+16]) + "\n")
            for (ci, ti), entries in sorted(vhalf.items()):
                f.write(f"vhalf_{ci}_{ti}:\n")
                vals = [value for tile, bank in entries for value in (tile, bank)]
                for i in range(0, len(vals), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in vals[i:i+16]) + "\n")
        if sprite_meta:
            for name in ("sprite_palettes", "world_kind_meta_base",
                         "world_kind_frame_mask", "world_kind_world_h",
                         "world_meta_first", "world_meta_count",
                         "world_sprite_dx", "world_sprite_dy",
                         "world_sprite_tile", "world_sprite_attr",
                         "barrel_exp_meta_first", "barrel_exp_meta_count",
                         "barrel_exp_dx", "barrel_exp_dy", "barrel_exp_tile",
                         "barrel_exp_attr"):
                vals = sprite_meta[name]
                f.write(f"{name}:\n")
                for i in range(0, len(vals), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in vals[i:i+16]) + "\n")
            f.write('.segment "FIXED"\n')
            if hud:
                # Read by NMI (upload_hud) and IRQ@160 (hud_palettes) while main
                # thread may have HUDCODE/DOORCODE banked at $8000 -> must live in FIXED!
                for name, vals in (("hud_palettes", HUD_PALETTES),
                                   ("hud_glyph_top", hud[2]),
                                   ("hud_glyph_bottom", hud[3])):
                    f.write(f"{name}:\n")
                    for i in range(0, len(vals), 16):
                        f.write("    .byte " + ", ".join(
                            f"${v:02X}" for v in vals[i:i+16]) + "\n")
            if sec_pal:
                f.write('sec_pal:\n')
                for i in range(0, len(sec_pal), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in sec_pal[i:i+16]) + "\n")
            f.write(f"WEAPON_FRAME_COUNT = {len(WEAPON_FRAMES)}\n")
            f.write("WEAPON_SLOT_CAP = "
                    f"{max(sprite_meta['weapon_frame_count'])}\n")
            f.write("WEAPON_SPRITE_COUNT = "
                    f"{sprite_meta['weapon_frame_count'][0]}\n")
            f.write(f"WEAPON_PATTERN_BASE = {WEAPON_PATTERN_BASE}\n")
            f.write("WORLD_PATTERN_COUNT = "
                    f"{sprite_meta['world_pattern_count']}\n")
            for name in ("weapon_frame_first", "weapon_frame_count",
                         "weapon_frame_pattern_count", "weapon_chr_page_lo",
                         "weapon_chr_page_hi", "shotgun_chr_page_lo",
                         "shotgun_chr_page_hi", "fireball_tiles",
                         "weapon_scan_count", "weapon_oam"):
                vals = sprite_meta[name]
                f.write(f"{name}:\n")
                for i in range(0, len(vals), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in vals[i:i+16]) + "\n")
            f.write('.segment "HUDCODE"\n')
            for name in ("shotgun_frame_first", "shotgun_frame_count", "shotgun_oam"):
                vals = sprite_meta[name]
                f.write(f"{name}:\n")
                for i in range(0, len(vals), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in vals[i:i+16]) + "\n")
        if title:
            f.write('.segment "TITLE"\n')
            for name, vals in (("title_nt", title[0]), ("title_ex", title[1]),
                               ("title_palettes", title[2])):
                f.write(f"{name}:\n")
                for i in range(0, len(vals), 16):
                    f.write("    .byte " + ", ".join(
                        f"${v:02X}" for v in vals[i:i+16]) + "\n")
        if cb_bin_name:
            n_cb = cb_banks if cb_banks is not None else len(VQ_SLOPES) * 2
            for bi in range(n_cb):
                f.write(f'.segment "CB{bi:02d}"\n')
                f.write(f'    .incbin "{cb_bin_name}", {bi * 8192}, 8192\n')


HUD_ROWS = 5              # status bar: tile rows 20-24 = 40 px, 32 cols
HUD_BANK_PAL = None       # set by build_hud
HUD_FACE_BANK = 63        # window 1 -> physical CHR bank 127
HUD_FACE_COL = 14
HUD_FACE_ROW = 1
HUD_FACE_NAMES = tuple(f"STFST{pain}1" for pain in range(5)) + \
    tuple(f"STFKILL{pain}" for pain in range(5)) + \
    ("STFST00", "STFST02", "STFDEAD0")


# Dedicated HUD palette set, loaded by the line-160 IRQ (the status bar has
# its own 4 BG palettes; walls keep theirs above the split): gray panel,
# STTNUM red digits, flesh face, gold accents. Backdrop black = seam color.
HUD_PALETTES = [
    0x0F, 0x20, 0x10, 0x00,     # panel grays
    0x0F, 0x26, 0x16, 0x06,     # digit reds
    0x0F, 0x27, 0x17, 0x07,     # face flesh/browns
    0x0F, 0x28, 0x18, 0x08,     # gold/olive accents
]


def build_hud(wadpath, bg_palettes, hud_bank):
    """Compose the status bar, numeric glyphs, and fixed 4x4 face frames."""
    try:
        import wadlib
    except ModuleNotFoundError:
        from tools import wadlib
    wad = wadlib.Wad(wadpath)
    pal = wadlib.playpal(wad)
    W, H = 320, 40
    img = [[-1] * H for _ in range(W)]      # img[x][y], -1 = empty
    wadlib._draw_picture(wad, "STBAR", img, W, H, 0, 8)
    wadlib._draw_picture(wad, "STARMS", img, W, H, 104, 8)

    # RGB canvas (empty -> near-black), box-filter 320x40 -> 256x40
    rgb = [[pal[img[x][y]] if img[x][y] >= 0 else (12, 12, 12)
            for x in range(W)] for y in range(H)]
    rgb = box_resample(rgb, 256, H)

    # the 4 HUD palettes as RGB (color 0 = backdrop included)
    pals = [[NES_PAL[HUD_PALETTES[p * 4 + c] & 0x3F] for c in range(4)]
            for p in range(4)]
    tiles, tmap = [], {}

    def tile_id(encoded):
        if encoded not in tmap:
            tmap[encoded] = len(tiles)
            tiles.append(encoded)
        return tmap[encoded]

    def quantize(cell, palette_index):
        cols = pals[palette_index]
        idx = []
        for y, row in enumerate(cell):
            irow = []
            for x, px in enumerate(row):
                d = sorted((_wdist(px, color), i)
                           for i, color in enumerate(cols))
                (d1, c1), (d2, c2) = d[0], d[1]
                if d1 + d2 > 0 and d1 / (d1 + d2) > 0.38 and (x ^ y) & 1:
                    c1 = c2
                irow.append(c1)
            idx.append(irow)
        return idx

    hud_nt, hud_ex = [], []
    for row in range(HUD_ROWS):
        for col in range(32):
            cell = [[rgb[row * 8 + y][col * 8 + x] for x in range(8)]
                    for y in range(8)]
            best = None
            cand = (0, 1, 2, 3)
            for pi in cand:
                idx = quantize(cell, pi)
                cols = pals[pi]
                err = sum(_wdist(cell[y][x], cols[idx[y][x]])
                          for y in range(8) for x in range(8))
                if best is None or err < best[0]:
                    best = (err, pi, idx)
            _, pi, idx = best
            hud_nt.append(tile_id(encode_tile(idx)))
            hud_ex.append(hud_bank | (pi << 6))

    glyph_names = [f"STTNUM{i}" for i in range(10)] + [None, "STTPRCNT"]
    glyph_top, glyph_bottom = [], []
    digit_colors = pals[1][1:]
    for name in glyph_names:
        if name is None:
            pixels = [[0] * 8 for _ in range(16)]
        else:
            _w, height, _left, _top, _source = wadlib.decode_picture(wad, name)
            assert height == 16
            image = _horizontal_picture_rgb(wadlib, wad, pal, name, 8)
            pixels = [[
                0 if color is None else 1 + min(
                    range(3), key=lambda i: _wdist(color, digit_colors[i]))
                for color in row
            ] for row in image]
        glyph_top.append(tile_id(encode_tile(pixels[:8])))
        glyph_bottom.append(tile_id(encode_tile(pixels[8:])))

    fields = (
        (1, (10, 5, 0)),
        (6, (1, 0, 0, 11)),
        (19, (10, 10, 0, 11)),
    )
    for col, glyphs in fields:
        for offset, glyph in enumerate(glyphs):
            for row, table in ((1, glyph_top), (2, glyph_bottom)):
                cell = row * 32 + col + offset
                hud_nt[cell] = table[glyph]
                hud_ex[cell] = hud_bank | (1 << 6)

    # Every face frame includes the underlying status-bar pixels and occupies
    # the same 4x4 tile rectangle. Applying Doom's picture offsets keeps the
    # head centered while a single fixed palette eliminates fringe recoloring.
    face_tiles = []
    for name in HUD_FACE_NAMES:
        face_img = [[-1] * H for _ in range(W)]
        wadlib._draw_picture(wad, "STBAR", face_img, W, H, 0, 8)
        wadlib._draw_picture(wad, "STARMS", face_img, W, H, 104, 8)
        _fw, _fh, left, top, _pixels = wadlib.decode_picture(wad, name)
        wadlib._draw_picture(wad, name, face_img, W, H, 143 - left, 8 - top)
        face_rgb = [[pal[face_img[x][y]] if face_img[x][y] >= 0 else (12, 12, 12)
                     for x in range(W)] for y in range(H)]
        face_rgb = box_resample(face_rgb, 256, H)
        for row in range(HUD_FACE_ROW, HUD_FACE_ROW + 4):
            for col in range(HUD_FACE_COL, HUD_FACE_COL + 4):
                cell = [[face_rgb[row * 8 + y][col * 8 + x] for x in range(8)]
                        for y in range(8)]
                face_tiles.append(encode_tile(quantize(cell, 2)))
    assert len(face_tiles) <= 256
    for row in range(4):
        for col in range(4):
            cell = (HUD_FACE_ROW + row) * 32 + HUD_FACE_COL + col
            hud_nt[cell] = row * 4 + col       # initial STFST01 frame
            hud_ex[cell] = HUD_FACE_BANK | (2 << 6)
    assert len(tiles) <= 256, f"HUD needs {len(tiles)} tiles"
    return tiles, hud_nt, hud_ex, glyph_top, glyph_bottom, face_tiles


def build_title(wadpath):
    """Scale TITLEPIC to a centered 256x200 image and quantize each tile to
    one of four fixed NES ramps. Return packed CHR, nametable, ExAttr, palette."""
    try:
        import wadlib
    except ModuleNotFoundError:
        from tools import wadlib

    wad = wadlib.Wad(wadpath)
    playpal = wadlib.playpal(wad)
    width, height, _left, _top, source = wadlib.decode_picture(wad, "TITLEPIC")
    rgb = [[playpal[p] if p is not None else NES_PAL[0x0F] for p in row]
           for row in source]
    scaled = box_resample(rgb, 256, 200)
    canvas = [[NES_PAL[0x0F]] * 256 for _ in range(240)]
    for y, row in enumerate(scaled):
        canvas[y + 20] = row

    palettes = [[NES_PAL[TITLE_PALETTES[p * 4 + c]] for c in range(4)]
                for p in range(4)]
    unique = {}
    tiles = []
    nametable = []
    exattr = []
    for ty in range(30):
        for tx in range(32):
            pixels = [canvas[ty * 8 + y][tx * 8 + x]
                      for y in range(8) for x in range(8)]
            best_palette = 0
            best_error = None
            for p, colors in enumerate(palettes):
                error = sum(min((rgbv[0] - color[0]) ** 2
                                + (rgbv[1] - color[1]) ** 2
                                + (rgbv[2] - color[2]) ** 2
                                for color in colors) for rgbv in pixels)
                if best_error is None or error < best_error:
                    best_palette, best_error = p, error
            colors = palettes[best_palette]
            indexed = []
            for y in range(8):
                row = []
                for x in range(8):
                    rgbv = pixels[y * 8 + x]
                    row.append(min(range(4), key=lambda c:
                        (rgbv[0] - colors[c][0]) ** 2
                        + (rgbv[1] - colors[c][1]) ** 2
                        + (rgbv[2] - colors[c][2]) ** 2))
                indexed.append(row)
            tile = encode_tile(indexed)
            if tile not in unique:
                unique[tile] = len(tiles)
                tiles.append(tile)
            pattern = unique[tile]
            if pattern >= 4 * BANK_TILES:
                raise ValueError("TITLEPIC needs more than four CHR banks")
            nametable.append(pattern & 0xFF)
            exattr.append((pattern // BANK_TILES) | (best_palette << 6))

    chr_data = b"".join(tiles)
    banks = max(1, (len(tiles) + BANK_TILES - 1) // BANK_TILES)
    chr_data = chr_data.ljust(banks * BANK_BYTES, b"\0")
    return chr_data, nametable, exattr, TITLE_PALETTES, len(tiles), (width, height)


def edge_bank():
    """128 sloped silhouette tiles (bank 62, wad build): boundary height
    ramps linearly a->b pixels across the tile. Tiles 0-63 = top boundary
    (wall color 2 rising from the tile bottom, backdrop 0 above -- the
    backdrop IS the ceiling color); 64-127 = bottom boundary (wall from the
    tile top, floor color 3 below). Flat a==b cases subsume the old 14
    per-column edge tiles; the ramp kills the 8px silhouette stairstep."""
    tiles = []
    for top in (True, False):
        for a in range(8):
            for b in range(8):
                pix = [[0] * 8 for _ in range(8)]
                for x in range(8):
                    k = int(round(a + (b - a) * (x + 0.5) / 8.0))
                    for y in range(8):
                        if top:
                            pix[y][x] = 2 if y >= 8 - k else 0
                        else:
                            pix[y][x] = 2 if y < k else 3
                tiles.append(encode_tile(pix))
    return tiles


def test_chr():
    banks = 72
    data = bytearray(banks * BANK_BYTES)

    def put(bank, tile, tile_bytes):
        off = bank * BANK_BYTES + tile * TILE_BYTES
        data[off:off + TILE_BYTES] = tile_bytes

    for k in range(8):
        put(k, 0, solid(1 + (k % 3)))
    put(0, 1, solid(2))
    put(0, 2, solid(3))
    put(0, 3, checker(1, 2))
    for k in range(8):
        put(64 + k, 0, solid(1 + ((k + 1) % 3)))
    put(64, 1, solid(3))
    put(64, 2, solid(1))
    put(64, 3, checker(2, 3))
    return bytes(data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--test", action="store_true")
    ap.add_argument("--game", action="store_true")
    ap.add_argument("--wad", help="WAD path (with --texlist)")
    ap.add_argument("--texlist", help="texture slot list json from mapconv")
    ap.add_argument("--luts", help="output path for generated LUT .s")
    ap.add_argument("-o", "--out", required=True)
    args = ap.parse_args()

    if args.test:
        data = test_chr()
        with open(args.out, "wb") as f:
            f.write(data)
        print(f"wrote {args.out}: {len(data)} bytes ({len(data) // BANK_BYTES} banks)")
        return

    if args.wad:
        texinfo = json.load(open(args.texlist))
        texlist = texinfo["slots"]
        sec_tex = texinfo["sec_tex"]
        sec_floor_flat = texinfo.get("sec_floor_flat", [""] * len(sec_tex))
        names = [t["name"] for t in texlist]
        max_cls = [t["max_class"] for t in texlist]
        rgb_maps, tex_bins, thresholds, native_heights = wad_textures(args.wad, names)
        vperiod = [max(1, round(h * 0.4)) for h in native_heights]
        if any(p > 255 for p in vperiod):
            raise ValueError("scaled native texture period exceeds one byte")
        expected_flat = 60      # texture banks 0-59; FLAT_BANK in globals.inc
    elif args.game:
        index_maps = [brick_texture(), stone_texture()]
        # synthetic textures: nominal warm brick / cool stone bins
        tex_bins = [
            {1: (210, 180, 140), 2: (150, 75, 40), 3: (80, 50, 35)},
            {1: (155, 155, 165), 2: (110, 115, 125), 3: (60, 65, 78)},
        ]
        vperiod = [64] * len(index_maps)
        expected_flat = 2 * BANKS_PER_TEX
    else:
        ap.error("pass --test, --game, or --wad")
    ramp_of, bins_a, bins_b = split_ramps(tex_bins)
    ramp_bases = [ramp_base(bins_a), ramp_base(bins_b)]
    bg_palettes = derive_palettes(ramp_bases, bridge_pal3=bool(args.wad))

    tex_style = None
    light8 = None
    cb_bin = None
    cb_bin_name = None
    if args.wad:
        strips = texture_strips_wad(rgb_maps, thresholds, ramp_bases, ramp_of)
        tex_style = [texture_style_byte(i, ramp_of[i])
                     for i in range(len(names))]
        light8 = build_light8_table()
        wad_128x64 = _resample_wad_128x64(args.wad, names)
        data, used, flat_bank, cb_bin = option_a_banks(
            60, wad_maps_128x64=wad_128x64)
        st, sb, vhalf = [], [], {}
    else:
        strips = texture_strips_indexed(index_maps, ramp_of)
        max_cls = [len(CLASSES) - 1] * len(strips)
        data, st, sb, used, flat_bank, vhalf = slice_banks(
            strips, max_cls, fixed_flat=None)
    # FLAT_BANK is a build-time constant in src/globals.inc — keep them locked
    assert flat_bank <= expected_flat, f"flat bank {flat_bank} > {expected_flat}"
    if flat_bank < expected_flat:   # pad so flats land exactly at expected_flat
        pad = (expected_flat - flat_bank) * BANK_BYTES
        data = data[:flat_bank * BANK_BYTES] + b"\0" * pad + data[flat_bank * BANK_BYTES:]
        flat_bank = expected_flat
    sec_pal = None
    if args.wad:
        # Keep the global baked ramp assignment stable in every sector and
        # weight hues by wall usage.  Re-clustering each room independently
        # made the same slice-bank bit mean different things and gave a tiny
        # trim texture the same palette vote as a room's dominant wall.
        sec_pal = []
        for sector_index, stex in enumerate(sec_tex):
            if not stex:
                palettes = list(bg_palettes)
                if sec_floor_flat[sector_index].startswith("NUKAGE"):
                    palettes[8:16] = [0x0F, 0x3A, 0x2A, 0x1A,
                                       0x0F, palettes[2], 0x2A, 0x1A]
                sec_pal.extend(palettes)
                continue
            merged = [{c: [0.0, 0.0, 0.0, 0.0] for c in (1, 2, 3)}
                      for _ in range(2)]
            for key, usage in stex.items():
                ti = int(key)
                for ramp in range(2):
                    for c in (1, 2, 3):
                        src = strips[ti][4][ramp][c]
                        if src[3] <= 0:
                            continue
                        dst = merged[ramp][c]
                        for k in range(3):
                            dst[k] += src[k] * usage
                        dst[3] += src[3] * usage
            bases = []
            for ramp in range(2):
                if any(merged[ramp][c][3] for c in (1, 2, 3)):
                    fallback = (bins_a, bins_b)[ramp]
                    bins = {
                        c: (tuple(merged[ramp][c][k] / merged[ramp][c][3]
                                  for k in range(3)) + (merged[ramp][c][3],)
                            if merged[ramp][c][3] else fallback[c])
                        for c in (1, 2, 3)
                    }
                    bases.append(ramp_base(bins))
                else:
                    bases.append(ramp_bases[ramp])
            if all(any(merged[r][c][3] for c in (1, 2, 3)) for r in range(2)) \
                    and (bases[0][0] & 0x0F) == (bases[1][0] & 0x0F):
                # Two used MMC5 ramps must not collapse to one hue.  Keep the
                # local dominant warm fit and restore the global cool/gray fit.
                bases[1] = ramp_bases[1]
            palettes = derive_palettes(bases, bridge_pal3=True)
            if sec_floor_flat[sector_index].startswith("NUKAGE"):
                palettes[8:16] = [0x0F, 0x3A, 0x2A, 0x1A,
                                   0x0F, palettes[2], 0x2A, 0x1A]
            sec_pal.extend(palettes)
    hud = None
    hud_bank_data = None
    sprite_meta = None
    title = None
    if args.wad:
        tiles, hud_nt, hud_ex, glyph_top, glyph_bottom, face_tiles = build_hud(
            args.wad, bg_palettes, flat_bank + 1)
        bank = bytearray()
        for t in tiles:
            bank.extend(t)
        hud_bank_data = bytes(bank.ljust(BANK_BYTES, b"\0"))
        data = data + hud_bank_data
        hud = (hud_nt, hud_ex, glyph_top, glyph_bottom)
        print(f"HUD: {len(tiles)} unique tiles in bank {flat_bank + 1}")
        # Banks 62-63 (window 0): exact ceiling-matched cool sloped top banks
        # for rows 1 (ceil lvl 2) and 0 (ceil lvl 3); Bank 10 holds row 2 (lvl 1).
        data = data + build_slope_top_near_bank(2) + build_slope_top_near_bank(3)
        print(f"edges: ceiling-matched cool sloped top banks at 10, 62, 63")
        assert len(data) == 64 * BANK_BYTES
        # Sprite pages are selected through retained $5130 bits and therefore
        # begin at 256KB (1KB pages 256-263), after the legacy 64-bank range.
        sprite_data, sprite_meta = build_sprites(args.wad)
        data += sprite_data
        print(f"sprites: {sprite_meta['world_pattern_count']} world patterns, "
              f"{sprite_meta['weapon_frame_pattern_count']} weapon patterns, "
              f"{sprite_meta['weapon_frame_count']} weapon cells, "
              f"{len(sprite_meta['world_sprite_tile'])} world cells")
        assert len(data) == 68 * BANK_BYTES
        # The line-160 HUD split selects ExAttr window 1, so low bank 61 maps
        # to physical 4KB bank 125. Keep the window-0 copy for diagnostics.
        data = data.ljust(125 * BANK_BYTES, b"\0") + hud_bank_data
        assert len(data) == 126 * BANK_BYTES
        face_bank = b"".join(face_tiles).ljust(BANK_BYTES, b"\0")
        data = data.ljust(127 * BANK_BYTES, b"\0") + face_bank
        assert len(data) == 128 * BANK_BYTES
        print(f"faces: {len(HUD_FACE_NAMES)} frames, {len(face_tiles)} tiles "
              "in physical bank 127")
        title_chr, title_nt, title_ex, title_palettes, title_tiles, source_size = \
            build_title(args.wad)
        data = data.ljust(TITLE_CHR_BASE_BANK * BANK_BYTES, b"\0") + title_chr
        title = (title_nt, title_ex, title_palettes)
        print(f"title: {source_size[0]}x{source_size[1]}, {title_tiles} unique tiles, "
              f"{len(title_chr) // BANK_BYTES} CHR banks at {TITLE_CHR_BASE_BANK}")
    luts_path = args.luts or "assets/build/luts.s"
    if cb_bin is not None:
        cb_bin_path = os.path.splitext(luts_path)[0] + "-cb.bin"
        with open(cb_bin_path, "wb") as f:
            f.write(cb_bin)
        cb_bin_name = os.path.basename(cb_bin_path)
    write_luts(luts_path, st, sb, len(strips),
               max_cls, vperiod, bg_palettes, hud, sec_pal, vhalf, sprite_meta,
               title, tex_style=tex_style, light8=light8, cb_bin_name=cb_bin_name,
               cb_banks=(len(cb_bin) // 8192 if cb_bin is not None else None))
    with open(args.out, "wb") as f:
        f.write(data)
    print(f"wrote {args.out}: {len(data)} bytes, {used} tiles, "
          f"{len(strips)} textures, flats at bank {flat_bank}")
    print("palettes: " + " | ".join(
        " ".join(f"{v:02X}" for v in bg_palettes[i*4:i*4+4]) for i in range(4)))


if __name__ == "__main__":
    main()
