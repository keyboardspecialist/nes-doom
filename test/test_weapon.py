import os
import tempfile
import unittest
from itertools import accumulate
from pathlib import Path

from tools.tilegen import (
    BARREL_EXPLOSION_FRAMES,
    BARREL_EXP_CLASS_HEIGHTS,
    HUD_FACE_BANK,
    HUD_FACE_COL,
    HUD_FACE_NAMES,
    HUD_FACE_ROW,
    WEAPON_FRAMES,
    WEAPON_PATTERN_BASE,
    WORLD_PATTERN_CAP,
    build_hud,
    build_sprites,
    build_title,
    sprite_tile_byte,
    write_luts,
)
from tools.wadlib import Wad, decode_picture


@unittest.skipUnless(os.path.exists("Doom1.WAD"), "Doom1.WAD not available")
class SpriteTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.patterns, cls.meta = build_sprites("Doom1.WAD")
        cls.hud = build_hud("Doom1.WAD", [], 61)
        cls.title = build_title("Doom1.WAD")

    @staticmethod
    def pattern_from_tile(tile):
        return (tile >> 1) | ((tile & 1) << 7)

    def weapon_pattern(self, frame, logical_pattern):
        local = logical_pattern - WEAPON_PATTERN_BASE
        self.assertGreaterEqual(local, 0)
        self.assertLess(local, self.meta["weapon_frame_pattern_count"][frame])
        offset = 7 * 1024 + frame * 1024 + local * 32
        return self.patterns[offset:offset + 32]

    def test_picture_decode_and_four_weapon_frames(self):
        wad = Wad("Doom1.WAD")
        expected_pictures = {
            "PISGA0": (57, 62, -126, -106),
            "PISGB0": (79, 82, -104, -86),
            "PISGC0": (66, 81, -119, -87),
            "PISFA0": (41, 38, -140, -66),
        }
        for name, expected in expected_pictures.items():
            self.assertEqual(decode_picture(wad, name)[:4], expected)
        pixels = decode_picture(wad, "PISGA0")[4]
        self.assertEqual(sum(pixel is not None for row in pixels for pixel in row),
                         2084)
        self.assertEqual(WEAPON_FRAMES, (
            ("PISGA0",),
            ("PISGB0", "PISFA0"),
            ("PISGC0",),
            ("PISGB0",),
        ))

        meta = self.meta
        oam = meta["weapon_oam"]
        self.assertEqual(len(self.patterns), 16384)
        self.assertEqual(meta["world_pattern_count"], 219)
        self.assertLessEqual(meta["world_pattern_count"], WORLD_PATTERN_CAP)
        self.assertEqual(meta["weapon_frame_pattern_count"], [17, 20, 17, 17])
        self.assertEqual(meta["weapon_chr_page_lo"], [7, 8, 9, 10])
        self.assertEqual(meta["weapon_chr_page_hi"], [1, 1, 1, 1])
        self.assertEqual(meta["weapon_frame_first"], [0, 17, 37, 54])
        self.assertEqual(meta["weapon_frame_count"], [17, 20, 17, 17])
        self.assertEqual(meta["weapon_frame_first"], list(accumulate(
            [0] + meta["weapon_frame_count"][:-1])))
        self.assertEqual(max(meta["weapon_frame_count"]), 20)
        self.assertEqual(len(oam), sum(meta["weapon_frame_count"]) * 4)
        self.assertEqual(meta["sprite_palettes"][:4], [0x0F, 0x00, 0x08, 0x27])

        expected_bounds = [
            (96, 144, 112, 159),
            (88, 136, 96, 159),
            (96, 136, 96, 159),
            (88, 136, 96, 159),
        ]
        envelope = [0] * 160
        for frame, (first, count) in enumerate(zip(
                meta["weapon_frame_first"], meta["weapon_frame_count"])):
            records = oam[first * 4:(first + count) * 4]
            scanlines = [0] * 160
            xs, tops, bottoms = [], [], []
            for y, tile, attr, x in zip(records[0::4], records[1::4],
                                        records[2::4], records[3::4]):
                pattern = self.pattern_from_tile(tile)
                self.assertEqual(tile, sprite_tile_byte(pattern))
                self.assertGreaterEqual(pattern, WEAPON_PATTERN_BASE)
                self.assertTrue(any(self.weapon_pattern(frame, pattern)))
                self.assertEqual(attr, 0)
                self.assertGreaterEqual(x, 0)
                self.assertLessEqual(x + 7, 255)
                self.assertGreaterEqual(y + 1, 0)
                self.assertLessEqual(y + 16, 159)
                xs.append(x)
                tops.append(y + 1)
                bottoms.append(y + 16)
                for line in range(y + 1, y + 17):
                    scanlines[line] += 1
            self.assertEqual(
                (min(xs), max(xs), min(tops), max(bottoms)),
                expected_bounds[frame])
            self.assertLessEqual(max(scanlines), 8)
            envelope = [max(a, b) for a, b in zip(envelope, scanlines)]

        self.assertEqual(len(meta["weapon_scan_count"]), 160)
        self.assertEqual(meta["weapon_scan_count"], envelope)
        self.assertEqual(max(envelope), 7)
        self.assertEqual(envelope[:96], [0] * 96)
        self.assertEqual(envelope[96:128], [4] * 32)
        self.assertEqual(envelope[128:144], [6] * 16)
        self.assertEqual(envelope[144:], [7] * 16)

    def test_pattern_mapping_and_world_metasprites(self):
        self.assertEqual([sprite_tile_byte(p) for p in (0, 1, 127, 128, 255)],
                         [0, 2, 254, 1, 255])
        patterns, meta = self.patterns, self.meta
        self.assertEqual(meta["world_kind_meta_base"],
                         [0, 6, 18, 21, 27, 0, 0, 18, 6, 6, 6, 6, 6, 27, 27,
                          51, 54, 57, 60, 63])
        self.assertEqual(meta["world_kind_frame_mask"],
                         [1, 3, 0, 1, 7, 1, 1, 0, 3, 3, 3, 3, 3, 7, 7,
                          0, 0, 0, 0, 0])
        self.assertEqual(meta["world_kind_world_h"],
                         [7, 6, 7, 13, 22, 7, 7, 7, 6, 6, 6, 6, 6, 22, 22,
                          19, 32, 24, 6, 4])
        self.assertEqual(len(meta["world_meta_first"]), 66)
        self.assertEqual(len(meta["world_meta_count"]), 66)

        total = len(meta["world_sprite_tile"])
        self.assertEqual(total, 255)
        self.assertEqual(meta["world_meta_first"][:51],
                         list(accumulate([0] + meta["world_meta_count"][:50])))
        for name in ("world_sprite_dx", "world_sprite_dy", "world_sprite_attr"):
            self.assertEqual(len(meta[name]), total)
        self.assertTrue(all((v if v < 128 else v - 256) % 8 == 0
                            for v in meta["world_sprite_dx"]))
        self.assertTrue(all((v if v < 128 else v - 256) % 16 == 0
                            for v in meta["world_sprite_dy"]))
        self.assertTrue(all(meta["world_meta_count"]))

        expected_attrs = [1, 2, 3, 0, 0]
        for kind, base in enumerate(meta["world_kind_meta_base"][:5]):
            end = (meta["world_kind_meta_base"][:5] + [51])[kind + 1]
            colors = set()
            for index in range(base, end):
                first = meta["world_meta_first"][index]
                count = meta["world_meta_count"][index]
                self.assertEqual(set(meta["world_sprite_attr"][first:first + count]),
                                 {expected_attrs[kind]})
                for tile in meta["world_sprite_tile"][first:first + count]:
                    pattern = self.pattern_from_tile(tile)
                    data = patterns[pattern * 32:(pattern + 1) * 32]
                    for half in (0, 16):
                        for y in range(8):
                            for x in range(8):
                                color = ((data[half + y] >> (7 - x)) & 1)
                                color |= ((data[half + 8 + y] >> (7 - x)) & 1) << 1
                                if color:
                                    colors.add(color)
            self.assertEqual(colors, {1, 2, 3})

        # Living/initial-death close frames use a real 32px bake. Fallen and
        # corpse frames keep the 16px geometry to stay within scanline limits.
        zombie_base = meta["world_kind_meta_base"][4]
        close_counts = [7, 7, 4, 4, 7, 4, 6, 6]
        for frame in range(8):
            entries = [zombie_base + frame * 3 + scale for scale in (1, 2)]
            slices = []
            for entry in entries:
                first = meta["world_meta_first"][entry]
                count = meta["world_meta_count"][entry]
                slices.append(tuple(tuple(meta[name][first:first + count])
                                    for name in ("world_sprite_dx", "world_sprite_dy",
                                                 "world_sprite_tile", "world_sprite_attr")))
            self.assertEqual(meta["world_meta_count"][entries[1]], close_counts[frame])
            if frame < 5:
                self.assertNotEqual(slices[0], slices[1])
                first = meta["world_meta_first"][entries[1]]
                count = meta["world_meta_count"][entries[1]]
                dys = {value if value < 128 else value - 256
                       for value in meta["world_sprite_dy"][first:first + count]}
                self.assertEqual(dys, {-32, -16})
            else:
                self.assertEqual(slices[0], slices[1])
        for tile in meta["world_sprite_tile"]:
            pattern = self.pattern_from_tile(tile)
            self.assertLess(pattern, meta["pattern_count"])
            self.assertTrue(any(patterns[pattern * 32:(pattern + 1) * 32]))

    def test_barrel_explosion_metasprites(self):
        wad = Wad("Doom1.WAD")
        expected_pictures = {
            "BEXPA0": (23, 32, 10, 28),
            "BEXPB0": (23, 31, 10, 27),
            "BEXPC0": (40, 36, 19, 32),
            "BEXPD0": (56, 50, 27, 46),
            "BEXPE0": (60, 53, 29, 49),
        }
        self.assertEqual(BARREL_EXPLOSION_FRAMES, tuple(expected_pictures))
        self.assertEqual(BARREL_EXP_CLASS_HEIGHTS, (8, 16))
        for name, expected in expected_pictures.items():
            self.assertEqual(decode_picture(wad, name)[:4], expected)

        meta = self.meta
        counts = [(2, 2), (2, 2), (2, 4), (2, 4), (2, 4)]
        flat_counts = [count for frame in counts for count in frame]
        self.assertEqual(meta["barrel_exp_meta_count"], flat_counts)
        self.assertEqual(meta["barrel_exp_meta_first"], list(accumulate(
            [0] + flat_counts[:-1])))
        self.assertEqual(len(meta["barrel_exp_meta_first"]), 10)

        total = sum(flat_counts)
        self.assertEqual(total, 26)
        for name in ("barrel_exp_dx", "barrel_exp_dy", "barrel_exp_tile",
                     "barrel_exp_attr"):
            self.assertEqual(len(meta[name]), total)
        self.assertEqual(set(meta["barrel_exp_attr"]), {0})
        self.assertTrue(all((v if v < 128 else v - 256) % 8 == 0
                            for v in meta["barrel_exp_dx"]))
        self.assertTrue(all((v if v < 128 else v - 256) % 16 == 0
                            for v in meta["barrel_exp_dy"]))

        colors = set()
        referenced_patterns = set()
        for frame in range(len(BARREL_EXPLOSION_FRAMES)):
            for scale in range(len(BARREL_EXP_CLASS_HEIGHTS)):
                index = frame * 2 + scale
                first = meta["barrel_exp_meta_first"][index]
                count = meta["barrel_exp_meta_count"][index]
                self.assertEqual(count, counts[frame][scale])
                for tile in meta["barrel_exp_tile"][first:first + count]:
                    pattern = self.pattern_from_tile(tile)
                    referenced_patterns.add(pattern)
                    self.assertEqual(tile, sprite_tile_byte(pattern))
                    self.assertLess(pattern, meta["pattern_count"])
                    data = self.patterns[pattern * 32:(pattern + 1) * 32]
                    self.assertTrue(any(data))
                    for half in (0, 16):
                        for y in range(8):
                            for x in range(8):
                                color = ((data[half + y] >> (7 - x)) & 1)
                                color |= ((data[half + 8 + y]
                                          >> (7 - x)) & 1) << 1
                                if color:
                                    colors.add(color)
        self.assertEqual(len(referenced_patterns), 26)
        self.assertEqual(colors, {1, 2, 3})

    def test_dynamic_hud_glyphs_and_initial_layout(self):
        tiles, hud_nt, hud_ex, glyph_top, glyph_bottom, face_tiles = self.hud
        self.assertEqual(len(tiles), 125)
        self.assertLessEqual(len(tiles), 256)
        self.assertEqual((len(hud_nt), len(hud_ex)), (160, 160))
        self.assertEqual((len(glyph_top), len(glyph_bottom)), (12, 12))
        self.assertTrue(all(0 <= tile < len(tiles)
                            for tile in glyph_top + glyph_bottom))

        blank = 10
        self.assertFalse(any(tiles[glyph_top[blank]]))
        self.assertFalse(any(tiles[glyph_bottom[blank]]))
        for glyph in list(range(10)) + [11]:
            self.assertTrue(any(tiles[glyph_top[glyph]]))
            self.assertTrue(any(tiles[glyph_bottom[glyph]]))

        fields = (
            (1, (10, 5, 0)),
            (6, (1, 0, 0, 11)),
            (19, (10, 10, 0, 11)),
        )
        field_cells = set()
        for col, glyphs in fields:
            for offset, glyph in enumerate(glyphs):
                for row, table in ((1, glyph_top), (2, glyph_bottom)):
                    cell = row * 32 + col + offset
                    field_cells.add(cell)
                    self.assertEqual(hud_nt[cell], table[glyph])
                    self.assertEqual(hud_ex[cell], 61 | (1 << 6))

        nonblank_tiles = set(glyph_top[:10] + glyph_bottom[:10]
                             + [glyph_top[11], glyph_bottom[11]])
        self.assertTrue(all(index in field_cells
                            for index, tile in enumerate(hud_nt)
                            if tile in nonblank_tiles))

        self.assertEqual(len(face_tiles), len(HUD_FACE_NAMES) * 16)
        self.assertTrue(all(len(tile) == 16 for tile in face_tiles))
        self.assertEqual(HUD_FACE_NAMES[0], "STFST01")
        self.assertEqual(HUD_FACE_NAMES[5], "STFKILL0")
        self.assertEqual(HUD_FACE_NAMES[-1], "STFDEAD0")
        for row in range(4):
            for col in range(4):
                cell = (HUD_FACE_ROW + row) * 32 + HUD_FACE_COL + col
                self.assertEqual(hud_nt[cell], row * 4 + col)
                self.assertEqual(hud_ex[cell], HUD_FACE_BANK | (2 << 6))

    def test_titlepic_chr_and_extended_attributes(self):
        chr_data, nametable, exattr, palettes, tile_count, source_size = self.title
        self.assertEqual(source_size, (320, 200))
        self.assertEqual(tile_count, 758)
        self.assertEqual(len(chr_data), 3 * 4096)
        self.assertEqual((len(nametable), len(exattr)), (960, 960))
        self.assertTrue(all(0 <= tile <= 255 for tile in nametable))
        self.assertEqual({value & 0x3F for value in exattr}, {0, 1, 2})
        self.assertTrue(all((value >> 6) < 4 for value in exattr))
        patterns = {(attribute & 0x3F) * 256 + tile
                    for tile, attribute in zip(nametable, exattr)}
        self.assertEqual(patterns, set(range(tile_count)))
        self.assertEqual(len(palettes), 16)
        self.assertEqual(palettes[0::4], [0x0F] * 4)

    def test_generated_lut_contract_and_segments(self):
        hud = self.hud[1:5]
        title = self.title[1:4]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "luts.s"
            write_luts(path, [], [], 0, [], [], [0] * 16,
                       hud=hud, sprite_meta=self.meta, title=title)
            source = path.read_text()

        exports = "\n".join(line for line in source.splitlines()
                            if line.startswith(".export "))
        for symbol in ("hud_glyph_top", "hud_glyph_bottom",
                       "WEAPON_FRAME_COUNT", "WEAPON_SLOT_CAP",
                       "WEAPON_SPRITE_COUNT",
                       "weapon_frame_first", "weapon_frame_count",
                       "weapon_frame_pattern_count", "weapon_chr_page_lo",
                       "weapon_chr_page_hi",
                       "weapon_scan_count", "weapon_oam",
                       "barrel_exp_meta_first", "barrel_exp_meta_count",
                       "barrel_exp_dx", "barrel_exp_dy",
                       "barrel_exp_tile", "barrel_exp_attr",
                       "title_nt", "title_ex", "title_palettes"):
            self.assertIn(symbol, exports)
        for symbol in ("WEAPON_FRAME_COUNT", "WEAPON_SLOT_CAP",
                       "WEAPON_SPRITE_COUNT"):
            self.assertIn(f".export {symbol} : absolute", source)
        self.assertIn("WEAPON_FRAME_COUNT = 4", source)
        self.assertIn("WEAPON_SLOT_CAP = 20", source)
        self.assertIn("WEAPON_SPRITE_COUNT = 17", source)
        self.assertIn("WEAPON_PATTERN_BASE = 224", source)
        self.assertIn("WORLD_PATTERN_COUNT = 219", source)

        lut00 = source.index('.segment "LUT00"')
        lut01 = source.index('.segment "LUT01"')
        fixed = source.index('.segment "FIXED"')
        title_segment = source.index('.segment "TITLE"')
        self.assertLess(fixed, source.index("hud_palettes:"))
        self.assertLess(fixed, source.index("hud_glyph_top:"))
        self.assertLess(source.index("hud_glyph_bottom:"), title_segment)
        self.assertLess(lut01, source.index("sprite_palettes:"))
        self.assertLess(source.index("world_sprite_attr:"), fixed)
        for symbol in ("barrel_exp_meta_first", "barrel_exp_meta_count",
                       "barrel_exp_dx", "barrel_exp_dy",
                       "barrel_exp_tile", "barrel_exp_attr"):
            self.assertLess(lut01, source.index(f"{symbol}:"))
            self.assertLess(source.index(f"{symbol}:"), fixed)
        self.assertLess(fixed, source.index("weapon_frame_first:"))
        self.assertLess(fixed, source.index("weapon_scan_count:"))
        self.assertLess(fixed, source.index("weapon_oam:"))
        self.assertLess(source.index("weapon_oam:"), title_segment)
        self.assertLess(title_segment, source.index("title_nt:"))
        self.assertLess(source.index("title_ex:"), source.index("title_palettes:"))


if __name__ == "__main__":
    unittest.main()
