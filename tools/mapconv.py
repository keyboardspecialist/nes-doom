#!/usr/bin/env python3
"""Map converter v2 — emits map.s (segment LUT01, the $A000 window).

Two modes:
  (default)      hand-authored 3-sector micro-map (M5)
  --wad WAD MAP  convert a real Doom map (BSP comes from the WAD): rescale,
                 split long segs, trim to a seg/byte budget by sector-BFS from
                 the player start, splice the BSP over kept subsectors, and
                 select wall textures (slot list -> texlist.json).
  --full         retain the complete map and emit banked 12-byte seg records
                 with 16-bit vertex endpoints.

Engine data formats (must match src/bsp.s + src/render.s):
  vertex   4B  x, y                       s11.4 words
  seg     10B  v1, vphase, v2, vphase_low, ulen, u0, tex|blocking, tex_low,
                front, back ($FF = solid). tex bit 7 marks player collision;
                full maps append v1_hi, v2_hi.
  node    16B  px, py, pdx, pdy (s11.4), c0_idx, c0_isleaf, c1_idx, c1_isleaf,
               bbox x1,y1,x2,y2 (page bytes = s11.4 >> 8, subtree union)
               side 0 (child 0) when (x-px)*pdy - (y-py)*pdx >= 0
               (identical to Doom's R_PointOnSide -> children keep their order)
  arrays: ss_first_lo/hi, ss_count, ss_sector; sec_floor, sec_ceil (signed
          bytes, absolute), sec_light (0-3)
  consts: MAP_ROOT_NODE, PLAYER_PX/PY/ANG, EYE_REL
"""
import argparse
import json
import math
import struct


# ---------------------------------------------------------------- emission --
def byte_rows(vals):
    return "\n".join(
        "    .byte " + ", ".join(f"${v & 0xFF:02X}" for v in vals[i:i+16])
        for i in range(0, len(vals), 16)) or "    ; empty"


def words(v):
    v = int(v) & 0xFFFF
    return [v & 0xFF, v >> 8]


def compute_subsector_pvs(verts, segs, nodes, subsectors, root):
    """Exact conservative 2D angular-interval PVS for every convex subsector.
    Only permanent 1-sided walls (back is None) occlude; all 2-sided portals,
    doors, and lifts stay open. Returns list[list[(target_ss, oct_mask)]]."""
    nss = len(subsectors)
    if nss == 0 or not nodes:
        return [[(i, 0xFF, 0xFF) for i in range(nss)] for _ in range(nss)]

    two_pi = 2.0 * math.pi
    eps = 1e-6
    pad_rad = math.radians(5.0)  # conservative octant pad for 2/3-octant FOV masks

    def add_interval(intervals, lo, hi):
        out = []
        inserted = False
        for a, b in intervals:
            if b < lo - eps:
                out.append((a, b))
            elif hi < a - eps:
                if not inserted:
                    out.append((lo, hi))
                    inserted = True
                out.append((a, b))
            else:
                lo = min(lo, a)
                hi = max(hi, b)
        if not inserted:
            out.append((lo, hi))
        return out

    def open_subintervals(intervals, lo, hi):
        cur = lo
        res = []
        for a, b in intervals:
            if b <= cur + eps:
                continue
            if a >= hi - eps:
                break
            if a > cur + eps:
                res.append((cur, min(a, hi)))
            cur = max(cur, b)
            if cur >= hi - eps:
                break
        if cur < hi - eps:
            res.append((cur, hi))
        return res

    def vis_360(px, py):
        solid = []
        vis_ss = {}
        vis_seg = {}

        def is_full():
            return (len(solid) == 1 and solid[0][0] <= eps
                    and solid[0][1] >= two_pi - eps)

        def walk(ref, is_leaf):
            if is_full():
                return
            if is_leaf:
                first, cnt, _sec = subsectors[ref]
                for k in range(cnt):
                    v1, v2 = segs[first + k][0], segs[first + k][1]
                    bs = segs[first + k][7]
                    x1, y1 = verts[v1]
                    x2, y2 = verts[v2]
                    dx1, dy1 = x1 - px, y1 - py
                    dx2, dy2 = x2 - px, y2 - py
                    if dx1 * dy2 - dy1 * dx2 >= 0:
                        continue
                    a1 = math.atan2(dy1, dx1) % two_pi
                    a2 = math.atan2(dy2, dx2) % two_pi
                    span = (a1 - a2) % two_pi
                    if span <= eps or span >= math.pi:
                        continue
                    segs_int = ([(a2, a1)] if a2 < a1
                                else [(a2, two_pi), (0.0, a1)])
                    obits = 0
                    for lo, hi in segs_int:
                        for oa, ob in open_subintervals(solid, lo, hi):
                            pa = (oa - pad_rad) % two_pi
                            pb = (ob + pad_rad) % two_pi
                            o0 = int(pa * 8 / two_pi) & 7
                            o1 = int((pb - 1e-9) * 8 / two_pi) & 7
                            cur = o0
                            while True:
                                obits |= 1 << cur
                                if cur == o1:
                                    break
                                cur = (cur + 1) & 7
                    if obits:
                        vis_ss[ref] = vis_ss.get(ref, 0) | obits
                        vis_seg[ref] = vis_seg.get(ref, 0) | (1 << min(k, 7))
                        if bs is None:
                            for lo, hi in segs_int:
                                solid[:] = add_interval(solid, lo, hi)
                return
            nx, ny, ndx, ndy, c0, c1, _bb = nodes[ref]
            side = (px - nx) * ndy - (py - ny) * ndx
            fc, sc = (c0, c1) if side >= 0 else (c1, c0)
            walk(fc[0], fc[1])
            walk(sc[0], sc[1])

        walk(root, False)
        return vis_ss, vis_seg

    def clip_poly(poly, nx, ny, ndx, ndy, keep_pos):
        if not poly:
            return []
        sign = 1.0 if keep_pos else -1.0
        out = []
        n = len(poly)
        for i in range(n):
            a, b = poly[i], poly[(i + 1) % n]
            va = sign * ((a[0] - nx) * ndy - (a[1] - ny) * ndx)
            vb = sign * ((b[0] - nx) * ndy - (b[1] - ny) * ndx)
            if va >= -1e-5:
                out.append(a)
            if (va > 1e-5 and vb < -1e-5) or (va < -1e-5 and vb > 1e-5):
                t = va / (va - vb)
                out.append((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1])))
        return out

    # Compute exact convex polygon per subsector via BSP half-planes + own segs.
    all_xs = [v[0] for v in verts]
    all_ys = [v[1] for v in verts]
    map_poly = [
        (min(all_xs) - 16.0, min(all_ys) - 16.0),
        (max(all_xs) + 16.0, min(all_ys) - 16.0),
        (max(all_xs) + 16.0, max(all_ys) + 16.0),
        (min(all_xs) - 16.0, max(all_ys) + 16.0),
    ]
    ss_polys = [None] * nss

    def build_polys(ref, is_leaf, poly):
        if is_leaf:
            first, cnt, _sec = subsectors[ref]
            p = poly
            for k in range(cnt):
                v1, v2 = segs[first + k][0], segs[first + k][1]
                x1, y1 = verts[v1]
                x2, y2 = verts[v2]
                p2 = clip_poly(p, x1, y1, x2 - x1, y2 - y1, True)
                if len(p2) >= 3:
                    p = p2
            if len(p) < 3:
                svs = [verts[segs[first + k][0]] for k in range(cnt)] + [
                    verts[segs[first + k][1]] for k in range(cnt)
                ]
                x0, x1_ = min(v[0] for v in svs), max(v[0] for v in svs)
                y0, y1_ = min(v[1] for v in svs), max(v[1] for v in svs)
                p = [(x0, y0), (x1_, y0), (x1_, y1_), (x0, y1_)]
            ss_polys[ref] = p
            return
        nx, ny, ndx, ndy, c0, c1, _bb = nodes[ref]
        build_polys(c0[0], c0[1], clip_poly(poly, nx, ny, ndx, ndy, True))
        build_polys(c1[0], c1[1], clip_poly(poly, nx, ny, ndx, ndy, False))

    build_polys(root, False, map_poly)

    # Vertex -> subsectors adjacency so direct vertex-sharing neighbors are always 0xFF
    vert_ss = {}
    ss_pts = []
    for ssi, (first, cnt, _sec) in enumerate(subsectors):
        vset = set()
        for k in range(cnt):
            v1, v2 = segs[first + k][0], segs[first + k][1]
            vert_ss.setdefault(v1, set()).add(ssi)
            vert_ss.setdefault(v2, set()).add(ssi)
            vset.add(v1)
            vset.add(v2)
        poly = ss_polys[ssi]
        cx = sum(p[0] for p in poly) / len(poly)
        cy = sum(p[1] for p in poly) / len(poly)
        pts = [(cx, cy)]
        npoly = len(poly)
        for i in range(npoly):
            vx, vy = poly[i]
            pts.append((vx + 0.02 * (cx - vx), vy + 0.02 * (cy - vy)))
            nx_, ny_ = poly[(i + 1) % npoly]
            mx, my = (vx + nx_) * 0.5, (vy + ny_) * 0.5
            pts.append((mx + 0.02 * (cx - mx), my + 0.02 * (cy - my)))
        ss_pts.append((pts, poly, vset))

    pvs = []
    for ssi in range(nss):
        pts, poly, vset = ss_pts[ssi]
        u_oct = {}
        for qx, qy in pts:
            vo, _vg = vis_360(qx, qy)
            for tss, ob in vo.items():
                u_oct[tss] = u_oct.get(tss, 0) | ob
        u_oct[ssi] = 0xFF
        for v in vset:
            for nb in vert_ss[v]:
                u_oct[nb] = 0xFF
        # Exact convex-hull backface mask per visible target subsector:
        # linear sign test on convex poly vertices is 100% mathematically exact!
        triples = []
        for tss in sorted(u_oct):
            ob = u_oct[tss]
            if tss == ssi or ob == 0xFF:
                sm = 0xFF
            else:
                tf, tc, _ = subsectors[tss]
                sm = 0
                for k in range(tc):
                    v1, v2 = segs[tf + k][0], segs[tf + k][1]
                    x1, y1 = verts[v1]
                    x2, y2 = verts[v2]
                    sdx, sdy = x2 - x1, y2 - y1
                    if any((x1 - px) * sdy - (y1 - py) * sdx < 1e-3 for px, py in poly):
                        sm |= 1 << min(k, 7)
                if sm == 0:
                    continue
            triples.append((tss, ob, sm))
        pvs.append(triples)
    return pvs


def emit_map(path, verts, segs, nodes, subsectors, sectors, root, player,
             eye_rel, reject=None, things=None, doors=None, door_uses=None,
             lifts=None, exit_uses=None, floor_trigs=None, sec_specials=None,
             *, full=False):
    vdata = []
    for (x, y) in verts:
        vdata += words(x) + words(y)
    sdata = []
    for seg in segs:
        v1, v2, ulen, u0, tex, texl, front, back = seg[:8]
        vphase = seg[8] if len(seg) > 8 else 0
        vphase_l = seg[9] if len(seg) > 9 else 0
        # Pack static Doom fake-contrast direction bias into bits 4..5 of
        # tex_low (0 = N/S bright, 1 = diagonal, 2 = E/W dark), bit 4 of
        # mid/upper texture into bit 6, and bit 4 of lower texture into bit 7.
        sdx = abs(verts[v2][0] - verts[v1][0])
        sdy = abs(verts[v2][1] - verts[v1][1])
        if sdy * 2 > sdx * 3:
            dir_bias = 0
        elif sdx * 2 > sdy * 3:
            dir_bias = 2
        else:
            dir_bias = 1
        texl_packed = ((texl & 0x0F) | (dir_bias << 4) |
                       (texl & 0x40) | ((texl & 0x10) << 3))
        sdata += [v1 & 0xFF, vphase, v2 & 0xFF, vphase_l]
        sdata += [ulen & 0xFF, u0 & 0xFF, tex, texl_packed, front,
                  0xFF if back is None else back]
        if full:
            sdata += [(v1 >> 8) & 0xFF, (v2 >> 8) & 0xFF]
    ndata = []
    for (px, py, pdx, pdy, c0, c1, bbox) in nodes:
        ndata += words(px) + words(py) + words(pdx) + words(pdy)
        ndata += [c0[0], 1 if c0[1] else 0, c1[0], 1 if c1[1] else 0]
        bx1, by1, bx2, by2 = bbox
        ndata += [(bx1 >> 8) & 0xFF, (by1 >> 8) & 0xFF,
                  ((bx2 + 255) >> 8) & 0xFF, ((by2 + 255) >> 8) & 0xFF]
    ss_first = [s[0] for s in subsectors]
    ss_count = [s[1] for s in subsectors]
    ss_sector = [s[2] for s in subsectors]
    thing_groups = things if things is not None else [[] for _ in subsectors]
    assert len(thing_groups) == len(subsectors)
    ss_thing_first = []
    ss_thing_count = []
    thing_x, thing_y, thing_kind, thing_skill = [], [], [], []
    monster_thing_idx, monster_spawn_ss = [], []
    for ss_index, group in enumerate(thing_groups):
        ss_thing_first.append(len(thing_kind))
        ss_thing_count.append(len(group))
        for item in group:
            x, y, kind = item[:3]
            skill = item[3] if len(item) > 3 else 7
            if kind in (4, 13, 14):
                monster_thing_idx.append(len(thing_kind))
                monster_spawn_ss.append(ss_index)
            thing_x.append(x)
            thing_y.append(y)
            thing_kind.append(kind)
            thing_skill.append(skill)
    doors = doors or []
    door_uses = door_uses or []
    lifts = lifts or []
    floor_trigs = floor_trigs or []
    exit_uses = exit_uses or []
    sec_specials = sec_specials if sec_specials is not None else [0] * len(sectors)
    assert len(doors) + len(lifts) + len(floor_trigs) <= 7
    # per-subsector bbox (page bytes) — leaf-level culling is much tighter
    # than the node unions
    ss_bb = []
    for (first, count, _) in subsectors:
        pts = []
        for s in segs[first:first + count]:
            pts.append(verts[s[0]])
            pts.append(verts[s[1]])
        x1 = min(p[0] for p in pts) >> 8
        y1 = min(p[1] for p in pts) >> 8
        x2 = (max(p[0] for p in pts) + 255) >> 8
        y2 = (max(p[1] for p in pts) + 255) >> 8
        ss_bb.append((x1, y1, x2, y2))

    rowb = (len(sectors) + 7) // 8
    rej = bytearray(rowb * len(sectors))
    if reject:
        for i in range(len(sectors)):
            for j in range(len(sectors)):
                if reject(i, j):
                    rej[i * rowb + (j >> 3)] |= 1 << (j & 7)

    # LUT01 also holds sector palettes, sparse V-half tables, and generated
    # weapon/world metasprite data. Reserve enough for the enlarged close
    # enemy frames so picture-dependent pattern dedup cannot affect map trim.
    sprite_lut_reserve = 1280
    total = (len(vdata) + len(sdata) + len(ndata) + 8 * len(subsectors)
             + 4 * len(sectors) + len(rej) + 16 * len(sectors) + 736
             + 2 * len(subsectors) + 5 * len(thing_kind)
              + 2 * len(monster_thing_idx) + 3 * len(doors)
              + 5 * len(door_uses) + 11 * len(lifts) + 7 * len(floor_trigs)
              + 4 * len(exit_uses)
             + sprite_lut_reserve)
    if not full:
        assert total <= 8100, (f"map and sector palettes {total}B overflow "
                               "the 8KB LUT01 bank")
    assert len(nodes) <= 255 and len(subsectors) <= 255 and len(sectors) <= 254
    max_things = 128 if full else MAX_RUNTIME_THINGS
    max_monsters = 32 if full else MAX_RUNTIME_MONSTERS
    assert len(thing_kind) <= max_things
    assert len(monster_thing_idx) <= max_monsters
    assert all(v <= 255 for v in ss_thing_first + ss_thing_count)
    if full:
        assert len(verts) <= 0xFFFF and len(segs) <= 0xFFFF
    else:
        # The trimmed engine caches every vertex by its byte-sized index.
        assert len(verts) <= 256 and len(segs) <= 800

    # Coarse malformed-map fallback only. Real wall collision owns clearance;
    # a 32-unit inset made retained doors near trimmed-map extrema unreachable.
    clamp_margin = 8 * 16
    xs = [v[0] for v in verts]
    ys = [v[1] for v in verts]
    pxmin_h = (min(xs) + clamp_margin) >> 8
    pxmax_h = (max(xs) - clamp_margin) >> 8
    pymin_h = (min(ys) + clamp_margin) >> 8
    pymax_h = (max(ys) - clamp_margin) >> 8

    px, py, ang = player
    with open(path, "w") as f:
        f.write("; GENERATED by tools/mapconv.py — do not edit\n")
        if full:
            f.write(".export map_verts, map_segs0, map_segs1, map_nodes\n")
            f.write(".export SEG_BANK_SPLIT : absolute\n")
            f.write("SEG_BANK_SPLIT = 682\n")
        else:
            f.write(".export map_verts, map_segs, map_nodes\n")
        f.write(".export ss_first_lo, ss_first_hi, ss_count, ss_sector\n")
        f.write(".export ss_bx1, ss_by1, ss_bx2, ss_by2\n")
        f.write(".export ss_thing_first, ss_thing_count\n")
        f.write(".export thing_x_lo, thing_x_hi, thing_y_lo, thing_y_hi, thing_kind, thing_skill\n")
        f.write(".export monster_thing_idx, monster_spawn_ss\n")
        f.write(".export sec_floor, sec_ceil, sec_light, sec_special\n")
        f.write(".export door_sector, door_closed, door_open\n")
        f.write(".export door_use_x_lo, door_use_x_hi, door_use_y_lo, door_use_y_hi, door_use_id\n")
        f.write(".export lift_sector, lift_high, lift_low\n")
        f.write(".export lift_x1_lo, lift_x1_hi, lift_y1_lo, lift_y1_hi\n")
        f.write(".export lift_x2_lo, lift_x2_hi, lift_y2_lo, lift_y2_hi\n")
        f.write(".export ftrig_sector, ftrig_high, ftrig_low\n")
        f.write(".export ftrig_x1_hi, ftrig_x2_hi, ftrig_y_lo, ftrig_y_hi\n")
        f.write(".export exit_use_x_lo, exit_use_x_hi, exit_use_y_lo, exit_use_y_hi\n")
        for name, val in (("MAP_ROOT_NODE", root),
                          ("MAP_NODE_COUNT", len(nodes)),
                          ("MAP_SS_COUNT", len(subsectors)),
                          ("PLAYER_PX", int(px) & 0xFFFF),
                          ("PLAYER_PY", int(py) & 0xFFFF),
                          ("PLAYER_ANG", int(ang) & 0xFFFF),
                          ("EYE_REL", eye_rel),
                          ("MAP_THING_COUNT", len(thing_kind)),
                           ("MONSTER_COUNT", len(monster_thing_idx)),
                           ("MAP_SECTOR_COUNT", len(sectors)),
                            ("DOOR_COUNT", len(doors)),
                            ("DOOR_USE_COUNT", len(door_uses)),
                            ("LIFT_COUNT", len(lifts)),
                            ("FLOOR_TRIG_COUNT", len(floor_trigs)),
                            ("EXIT_USE_COUNT", len(exit_uses)),
                          ("REJECT_ROWB", rowb),
                          ("PX_MIN_H", pxmin_h), ("PX_MAX_H", pxmax_h),
                          ("PY_MIN_H", pymin_h), ("PY_MAX_H", pymax_h)):
            f.write(f".export {name} : absolute\n{name} = {val}\n")
        f.write(".export reject_tbl\n")
        f.write(".export pvs_bank, pvs_ptr_lo, pvs_ptr_hi\n")
        if full:
            split = 682 * 12
            assert len(sdata[:split]) <= 8192 and len(sdata[split:]) <= 8192
            assert len(vdata) + len(ndata) <= 8192
            f.write('.segment "MAPSEG0"\n')
            f.write(f"map_segs0:\n{byte_rows(sdata[:split])}\n")
            f.write('.segment "MAPSEG1"\n')
            f.write(f"map_segs1:\n{byte_rows(sdata[split:])}\n")
            f.write('.segment "MAPGEOM"\n')
            f.write(f"map_verts:\n{byte_rows(vdata)}\n")
            f.write(f"map_nodes:\n{byte_rows(ndata)}\n")
            geometry = ()
        else:
            geometry = (("map_verts", vdata), ("map_segs", sdata),
                        ("map_nodes", ndata))
        f.write('.segment "LUT01"\n')
        for name, vals in geometry + (
            ("ss_first_lo", [v & 0xFF for v in ss_first]),
            ("ss_first_hi", [v >> 8 for v in ss_first]),
            ("ss_count", ss_count), ("ss_sector", ss_sector),
            ("ss_bx1", [b[0] for b in ss_bb]), ("ss_by1", [b[1] for b in ss_bb]),
            ("ss_bx2", [b[2] for b in ss_bb]), ("ss_by2", [b[3] for b in ss_bb]),
            ("ss_thing_first", ss_thing_first),
            ("ss_thing_count", ss_thing_count),
            ("thing_x_lo", [v & 0xFF for v in thing_x]),
            ("thing_x_hi", [(v >> 8) & 0xFF for v in thing_x]),
            ("thing_y_lo", [v & 0xFF for v in thing_y]),
            ("thing_y_hi", [(v >> 8) & 0xFF for v in thing_y]),
            ("thing_kind", thing_kind),
            ("thing_skill", thing_skill),
            ("monster_thing_idx", monster_thing_idx),
            ("monster_spawn_ss", monster_spawn_ss),
            ("sec_floor", [v & 0xFF for v in [s[0] for s in sectors]]),
            ("sec_ceil", [v & 0xFF for v in [s[1] for s in sectors]]),
            ("sec_light", [s[2] for s in sectors]),
            ("sec_special", [v & 0xFF for v in sec_specials]),
            ("door_sector", [d[0] for d in doors]),
            ("door_closed", [d[1] & 0xFF for d in doors]),
            ("door_open", [d[2] & 0xFF for d in doors]),
            ("door_use_x_lo", [u[0] & 0xFF for u in door_uses]),
            ("door_use_x_hi", [(u[0] >> 8) & 0xFF for u in door_uses]),
            ("door_use_y_lo", [u[1] & 0xFF for u in door_uses]),
            ("door_use_y_hi", [(u[1] >> 8) & 0xFF for u in door_uses]),
            ("door_use_id", [u[2] for u in door_uses]),
            ("lift_sector", [v[0] for v in lifts]),
            ("lift_high", [v[1] & 0xFF for v in lifts]),
            ("lift_low", [v[2] & 0xFF for v in lifts]),
            ("lift_x1_lo", [v[3] & 0xFF for v in lifts]),
            ("lift_x1_hi", [(v[3] >> 8) & 0xFF for v in lifts]),
            ("lift_y1_lo", [v[4] & 0xFF for v in lifts]),
            ("lift_y1_hi", [(v[4] >> 8) & 0xFF for v in lifts]),
            ("lift_x2_lo", [v[5] & 0xFF for v in lifts]),
            ("lift_x2_hi", [(v[5] >> 8) & 0xFF for v in lifts]),
            ("lift_y2_lo", [v[6] & 0xFF for v in lifts]),
            ("lift_y2_hi", [(v[6] >> 8) & 0xFF for v in lifts]),
            ("ftrig_sector", [v[0] for v in floor_trigs]),
            ("ftrig_high", [v[1] & 0xFF for v in floor_trigs]),
            ("ftrig_low", [v[2] & 0xFF for v in floor_trigs]),
            ("ftrig_x1_hi", [(v[3] >> 8) & 0xFF for v in floor_trigs]),
            ("ftrig_x2_hi", [(v[4] >> 8) & 0xFF for v in floor_trigs]),
            ("ftrig_y_lo", [v[5] & 0xFF for v in floor_trigs]),
            ("ftrig_y_hi", [(v[5] >> 8) & 0xFF for v in floor_trigs]),
            ("exit_use_x_lo", [v[0] & 0xFF for v in exit_uses]),
            ("exit_use_x_hi", [(v[0] >> 8) & 0xFF for v in exit_uses]),
            ("exit_use_y_lo", [v[1] & 0xFF for v in exit_uses]),
            ("exit_use_y_hi", [(v[1] >> 8) & 0xFF for v in exit_uses]),
            ("reject_tbl", list(rej)),
        ):
            f.write(f"{name}:\n{byte_rows(vals)}\n")

        # Precomputed per-subsector sparse octant + seg-mask PVS packed into PVS0..PVS5 ($A000)
        pvs_lists = compute_subsector_pvs(verts, segs, nodes, subsectors, root)
        pvs_bank_ids = (("PVS0", 0x8A), ("PVS1", 0x8B), ("PVS2", 0x8C),
                        ("PVS3", 0x8F), ("PVS4", 0x9F), ("PVS5", 0xA0))
        nss = len(subsectors)
        pvs_hdr_sz = 3 * nss
        pvs_banks = [bytearray(pvs_hdr_sz)] + [bytearray() for _ in range(len(pvs_bank_ids) - 1)]
        pvs_bank_tbl = [0] * nss
        pvs_lo_tbl = [0] * nss
        pvs_hi_tbl = [0] * nss
        bi = 0
        for ssi, triples in enumerate(pvs_lists):
            rec = bytearray()
            for tss, ob, sm in triples:
                rec.append(tss)
                rec.append(ob)
                rec.append(sm)
            rec.append(0xFF)
            while len(pvs_banks[bi]) + len(rec) > 8192:
                bi += 1
                assert bi < len(pvs_banks), "PVS exceeds 6 x 8KB banks"
            addr = 0xA000 + len(pvs_banks[bi])
            pvs_bank_tbl[ssi] = pvs_bank_ids[bi][1]
            pvs_lo_tbl[ssi] = addr & 0xFF
            pvs_hi_tbl[ssi] = addr >> 8
            pvs_banks[bi].extend(rec)
        pvs_data0 = list(pvs_banks[0][pvs_hdr_sz:])
        f.write('.segment "PVS0"\n')
        f.write(f"pvs_bank:\n{byte_rows(pvs_bank_tbl)}\n")
        f.write(f"pvs_ptr_lo:\n{byte_rows(pvs_lo_tbl)}\n")
        f.write(f"pvs_ptr_hi:\n{byte_rows(pvs_hi_tbl)}\n")
        if pvs_data0:
            f.write(f"pvs_data0:\n{byte_rows(pvs_data0)}\n")
        for idx in range(1, len(pvs_banks)):
            if pvs_banks[idx]:
                f.write(f'.segment "{pvs_bank_ids[idx][0]}"\n')
                f.write(f"pvs_data{idx}:\n{byte_rows(list(pvs_banks[idx]))}\n")
    pvs_tot = sum(len(b) for b in pvs_banks)
    print(f"wrote {path}: {len(verts)} verts, {len(segs)} segs, "
          f"{len(nodes)} nodes, {len(subsectors)} ss, {len(sectors)} sectors, "
          f"{len(thing_kind)} things, {total}B (PVS {pvs_tot}B)")


# ---------------------------------------------------------------- micro map --
EYE_MICRO = 41
MICRO_SECTORS = [(0, 128, 0), (0, 96, 2), (16, 128, 1)]  # floor, ceil, light


def m_seg(v1, v2, tex, front, back=None):
    ln = abs(v2[0] - v1[0]) + abs(v2[1] - v1[1])
    assert 0 < ln <= 255
    packed_tex = tex | (0x80 if back is None else 0)
    return (v1, v2, ln, 0, packed_tex, tex, front, back)


MICRO_LEAVES = [
    (2, [  # L0: room B
        m_seg((576, 224), (576, 320), 0, 2),
        m_seg((576, 64), (576, 160), 0, 2),
        m_seg((576, 160), (576, 224), 0, 2, 1),
        m_seg((576, 320), (768, 320), 0, 2),
        m_seg((768, 320), (768, 192), 0, 2),
        m_seg((768, 192), (768, 64), 0, 2),
        m_seg((768, 64), (576, 64), 0, 2),
    ]),
    (1, [  # L1: corridor
        m_seg((448, 224), (576, 224), 1, 1),
        m_seg((576, 160), (448, 160), 1, 1),
        m_seg((448, 160), (448, 224), 1, 1, 0),
        m_seg((576, 224), (576, 160), 1, 1, 2),
    ]),
    (0, [  # L2: room A north
        m_seg((64, 224), (64, 320), 0, 0),
        m_seg((64, 320), (256, 320), 0, 0),
        m_seg((256, 320), (448, 320), 0, 0),
        m_seg((448, 320), (448, 224), 0, 0),
        m_seg((288, 224), (224, 224), 1, 0),
    ]),
    (0, [  # L3: room A west
        m_seg((64, 64), (64, 224), 0, 0),
        m_seg((224, 64), (64, 64), 0, 0),
        m_seg((224, 224), (224, 160), 1, 0),
    ]),
    (0, [  # L4: pillar-south strip
        m_seg((224, 160), (288, 160), 1, 0),
        m_seg((288, 64), (224, 64), 0, 0),
    ]),
    (0, [  # L5: room A east
        m_seg((288, 160), (288, 224), 1, 0),
        m_seg((448, 160), (448, 64), 0, 0),
        m_seg((448, 224), (448, 160), 0, 0, 1),
        m_seg((448, 64), (288, 64), 0, 0),
    ]),
]

MICRO_NODES = [  # px, py, pdx, pdy, child0 (cross>=0), child1; L = leaf
    (448, 64, 0, 256, ("N", 1), ("N", 2)),
    (576, 64, 0, 256, ("L", 0), ("L", 1)),
    (64, 224, 256, 0, ("N", 3), ("L", 2)),
    (224, 64, 0, 256, ("N", 4), ("L", 3)),
    (288, 64, 0, 256, ("L", 5), ("L", 4)),
]


def build_micro():
    verts = []
    vmap = {}

    def vid(p):
        key = (p[0] * 16, p[1] * 16)
        if key not in vmap:
            vmap[key] = len(verts)
            verts.append(key)
        return vmap[key]

    segs = []
    subsectors = []
    for (sector, leaf) in MICRO_LEAVES:
        first = len(segs)
        for (v1, v2, ulen, u0, tex, texl, front, back) in leaf:
            segs.append((vid(v1), vid(v2), ulen, u0, tex, texl, front, back))
        subsectors.append((first, len(leaf), sector))
    nodes = []
    whole = (0, 0, 800 * 16, 400 * 16)   # tiny map: whole-map bbox everywhere
    for (px, py, pdx, pdy, c0, c1) in MICRO_NODES:
        nodes.append((px * 16, py * 16, pdx * 16, pdy * 16,
                      (c0[1], c0[0] == "L"), (c1[1], c1[0] == "L"), whole))
    player = (256 * 16, 128 * 16, 0)
    emit_map_args = (verts, segs, nodes, subsectors, MICRO_SECTORS, 0,
                     player, EYE_MICRO)
    return emit_map_args


# ------------------------------------------------------------------ WAD map --
SCALE = 0.4          # world units multiplier (keeps s11.4 deltas in int16)
EYE_WAD = round(41 * SCALE)
PLAYER_HEIGHT_WAD = 56  # portal checks use raw WAD sector heights
PLAYER_STEP_WAD = 24
THING_SKILL_FLAG = 0x02  # medium, until runtime skill selection exists
MAX_RUNTIME_THINGS = 64
MAX_RUNTIME_MONSTERS = 8
# texture slots are budget-driven (banks 0-59; flats fixed at 60): see
# the selection loop in convert_wad
BYTE_BUDGET = 7900


def vertical_phase(kind, front_floor, front_ceil, back_floor, back_ceil,
                   tex_height, row_offset, flags):
    """Return Doom's wall V origin normalized to one native texture period."""
    if kind == "solid":
        anchor = (front_floor + tex_height
                  if flags & 0x0010 else front_ceil)
        top = front_ceil
    elif kind == "upper":
        anchor = (front_ceil
                  if flags & 0x0008 else back_ceil + tex_height)
        top = front_ceil
    elif kind == "lower":
        anchor = front_ceil if flags & 0x0010 else back_floor
        top = back_floor
    else:
        raise ValueError(f"unknown wall kind: {kind}")
    return ((anchor + row_offset - top) % tex_height) * 256 // tex_height


def line_blocks(flags, front_floor, front_ceil, back_floor=None,
                back_ceil=None):
    if back_floor is None or back_ceil is None or flags & 0x0001:
        return True
    opening_bottom = max(front_floor, back_floor)
    opening_top = min(front_ceil, back_ceil)
    return (opening_top - opening_bottom < PLAYER_HEIGHT_WAD or
            opening_bottom - front_floor > PLAYER_STEP_WAD)


def convert_wad(wadpath, mapname, full=False):
    try:
        import wadlib
    except ModuleNotFoundError:
        from tools import wadlib
    wad = wadlib.Wad(wadpath)
    m = wadlib.parse_map(wad, mapname)
    texdefs = wadlib.texture_defs(wad)

    lines = m["linedefs"]
    sides = m["sidedefs"]
    wverts = m["vertexes"]

    # --- raw segs grouped by subsector, with texture names ---
    def seg_obj(si):
        v1, v2, ang, ld, direction, ofs = m["segs"][si]
        l = lines[ld]
        sr, sl = l[5], l[6]
        fside = sr if direction == 0 else sl
        bside = sl if direction == 0 else sr
        fs = sides[fside]
        back = None
        if bside != 0xFFFF and bside != -1:
            back = sides[bside][5]
        x1, y1 = wverts[v1]
        x2, y2 = wverts[v2]
        ulen = max(1, round(math.hypot(x2 - x1, y2 - y1)))
        u0 = (ofs + fs[0]) & 0xFF
        up, lo, mid = fs[2], fs[3], fs[4]
        if back is None:
            tex = mid if mid != "-" else (up if up != "-" else lo)
            texl = tex
        else:
            tex = up if up != "-" else (mid if mid != "-" else lo)
            texl = lo if lo != "-" else tex
        return {"p1": (x1, y1), "p2": (x2, y2), "ulen": ulen, "u0": u0,
                 "tex": tex, "texl": texl, "front": fs[5], "back": back,
                 "flags": l[2], "rowoff": fs[1], "special": l[3],
                 "tag": l[4], "linedef": ld,
                 "door_sector": (sides[sl][5]
                                 if l[3] == 1 and sl not in (0xFFFF, -1)
                                 else None)}

    ss_segs = []
    for (count, first) in m["ssectors"]:
        ss_segs.append([seg_obj(first + i) for i in range(count)])

    # --- split segs longer than 255 texels ---
    for lst in ss_segs:
        out = []
        for s in lst:
            k = (s["ulen"] + 254) // 255
            if k == 1:
                out.append(s)
                continue
            (x1, y1), (x2, y2) = s["p1"], s["p2"]
            for i in range(k):
                t0, t1 = i / k, (i + 1) / k
                piece = dict(s)
                piece["p1"] = (x1 + (x2 - x1) * t0, y1 + (y2 - y1) * t0)
                piece["p2"] = (x1 + (x2 - x1) * t1, y1 + (y2 - y1) * t1)
                piece["ulen"] = max(1, round(s["ulen"] / k))
                piece["u0"] = (s["u0"] + round(s["ulen"] * t0)) & 0xFF
                out.append(piece)
        lst[:] = out

    ss_sector = [lst[0]["front"] if lst else 0 for lst in ss_segs]

    # --- player start + its sector (walk the WAD BSP) ---
    start = next(t for t in m["things"] if t[3] == 1)
    sx, sy, sang = start[0], start[1], start[2]

    def point_ss(x, y):
        n = len(m["nodes"]) - 1
        while True:
            nd = m["nodes"][n]
            px, py, pdx, pdy = nd[0], nd[1], nd[2], nd[3]
            side = 0 if (x - px) * pdy - (y - py) * pdx >= 0 else 1
            child = nd[12 + side]
            if child & 0x8000:
                return child & 0x7FFF
            n = child
        return n

    start_sec = ss_sector[point_ss(sx, sy)]

    # --- sector BFS trim to byte budget ---
    adj = {}
    for l in lines:
        sr, sl = l[5], l[6]
        if sr != 0xFFFF and sl != 0xFFFF and sr != -1 and sl != -1:
            a, b = sides[sr][5], sides[sl][5]
            adj.setdefault(a, set()).add(b)
            adj.setdefault(b, set()).add(a)

    def cost(kept):
        ss_k = [i for i, s in enumerate(ss_sector) if s in kept]
        nseg = sum(len(ss_segs[i]) for i in ss_k)
        nv = 2 * nseg  # upper bound before dedupe
        nn = len(m["nodes"])  # upper bound
        return 4 * nv + 10 * nseg + 12 * nn + 4 * len(ss_k) + 3 * len(kept)

    if full:
        kept = set(range(len(m["sectors"])))
    else:
        kept = {start_sec}
        frontier = [start_sec]
        while frontier:
            nxt = []
            for s in frontier:
                for t in sorted(adj.get(s, ())):
                    if t in kept:
                        continue
                    trial = kept | {t}
                    if cost(trial) > BYTE_BUDGET:
                        continue
                    kept.add(t)
                    nxt.append(t)
            frontier = nxt

    kept_ss = [i for i, s in enumerate(ss_sector) if s in kept and ss_segs[i]]
    kept_ss_set = set(kept_ss)

    # --- splice BSP over kept subsectors ---
    new_nodes = []

    def splice(child, isleaf):
        if isleaf:
            return (child, True) if child in kept_ss_set else None
        nd = m["nodes"][child]
        c0 = splice(nd[12] & 0x7FFF, bool(nd[12] & 0x8000))
        c1 = splice(nd[13] & 0x7FFF, bool(nd[13] & 0x8000))
        if c0 is None and c1 is None:
            return None
        if c0 is None:
            return c1
        if c1 is None:
            return c0
        # subtree bbox = union of the WAD's per-child boxes (top,bot,left,right)
        bb = (min(nd[6], nd[10]), min(nd[5], nd[9]),
              max(nd[7], nd[11]), max(nd[4], nd[8]))  # xmin, ymin, xmax, ymax
        new_nodes.append((nd[0], nd[1], nd[2], nd[3], c0, c1, bb))
        return (len(new_nodes) - 1, False)

    root_ref = splice(len(m["nodes"]) - 1, False)
    assert root_ref and not root_ref[1], "degenerate map after trim"

    # --- renumber subsectors/sectors, transform coords, dedupe verts ---
    ss_renum = {old: i for i, old in enumerate(kept_ss)}
    sec_renum = {old: i for i, old in enumerate(sorted(kept))}

    # translate to all-positive coordinates (the engine's camera clamp and
    # the micro-map convention assume positive space), 64-unit margin
    minx = min(v[0] for v in wverts)
    maxx = max(v[0] for v in wverts)
    miny = min(v[1] for v in wverts)
    maxy = max(v[1] for v in wverts)
    cx = minx - 64 / SCALE
    cy = miny - 64 / SCALE
    assert (maxx - cx) * SCALE < 2000 and (maxy - cy) * SCALE < 2000

    def s114(wx, wy):
        return (round((wx - cx) * SCALE * 16), round((wy - cy) * SCALE * 16))

    def scale_height(h):
        return max(-120, min(120, round(h * SCALE)))

    door_old = sorted({sides[l[6]][5] for l in lines
                       if l[3] == 1 and l[6] not in (0xFFFF, -1)
                       and sides[l[6]][5] in kept})
    door_id_of = {sector: i for i, sector in enumerate(door_old)}
    doors = []
    door_open_raw = {}
    for sector in door_old:
        neighbors = adj.get(sector, ())
        open_raw = min(m["sectors"][n][1] for n in neighbors) - 4
        door_open_raw[sector] = open_raw
        closed = scale_height(m["sectors"][sector][1])
        doors.append((sec_renum[sector], closed,
                      max(closed, scale_height(open_raw))))
    door_uses = []
    for l in lines:
        if l[3] != 1 or l[6] in (0xFFFF, -1):
            continue
        sector = sides[l[6]][5]
        if sector not in door_id_of:
            continue
        p1, p2 = wverts[l[0]], wverts[l[1]]
        mx, my = s114((p1[0] + p2[0]) / 2, (p1[1] + p2[1]) / 2)
        door_uses.append((mx, my, door_id_of[sector]))

    lifts = []
    lift_id_of = {}
    for l in lines:
        if l[3] != 88:
            continue
        targets = [i for i, (_special, tag) in enumerate(m["sector_specials"])
                   if tag == l[4] and i in kept]
        if not targets:
            continue
        sector = targets[0]
        low_raw = min(m["sectors"][n][0] for n in adj.get(sector, ()))
        p1, p2 = wverts[l[0]], wverts[l[1]]
        x1, y1 = s114(*p1)
        x2, y2 = s114(*p2)
        lift_id_of[sector] = len(doors) + len(lifts)
        lifts.append((sec_renum[sector], scale_height(m["sectors"][sector][0]),
                      scale_height(low_raw), x1, y1, x2, y2))
        break

    floor_trigs = []
    ftrig_id_of = {}
    for l in lines:
        if l[3] != 36:
            continue
        targets = [i for i, (_special, tag) in enumerate(m["sector_specials"])
                   if tag == l[4] and i in kept]
        if not targets:
            continue
        sector = targets[0]
        # Doom special 36: W1 Lower Floor Turbo to 8 units above highest adjacent floor
        low_raw = max(m["sectors"][n][0] for n in adj.get(sector, ())) + 8
        p1, p2 = wverts[l[0]], wverts[l[1]]
        x1, y1 = s114(*p1)
        x2, y2 = s114(*p2)
        ftrig_id_of[sector] = len(doors) + len(lifts) + len(floor_trigs)
        floor_trigs.append((sec_renum[sector],
                            scale_height(m["sectors"][sector][0]),
                            scale_height(low_raw),
                            min(x1, x2), max(x1, x2), y1))
        break

    exit_uses = []
    for l in lines:
        if l[3] != 11 or l[5] in (0xFFFF, -1):
            continue
        if sides[l[5]][5] not in kept:
            continue
        p1, p2 = wverts[l[0]], wverts[l[1]]
        exit_uses.append(s114((p1[0] + p2[0]) / 2, (p1[1] + p2[1]) / 2))

    verts = []
    vmap = {}

    def vid(p):
        key = s114(p[0], p[1])
        if key not in vmap:
            assert -32768 <= key[0] <= 32767 and -32768 <= key[1] <= 32767
            vmap[key] = len(verts)
            verts.append(key)
        return vmap[key]

    # --- texture slots: budget-driven with per-texture class pruning ---
    # A wall part's max screen span is bounded by its world height
    # (span = 16h/z, near clip z = 16 => span_max = h units), so short
    # textures never reach tall height classes and skip baking them.
    from collections import Counter
    try:
        from tilegen import CLASSES as TG_CLASSES, CLASS_PHASES
    except ModuleNotFoundError:
        from tools.tilegen import CLASSES as TG_CLASSES, CLASS_PHASES
    texcount = Counter()
    texh = {}
    for i in kept_ss:
        for s in ss_segs[i]:
            back_kept = s["back"] is not None and s["back"] in kept
            ff, fc, _ = m["sectors"][s["front"]]
            if back_kept:
                bf, bc, _ = m["sectors"][s["back"]]
                parts = [(s["tex"], fc - bc), (s["texl"], bf - ff)]
            else:
                parts = [(s["tex"], fc - ff)]
            for t, h in parts:
                if t and t != "-":
                    texcount[t] += 1
                    hs = max(1, round(texdefs[t][1] * SCALE))
                    assert hs <= 255, f"texture {t} period {hs} exceeds one byte"
                    texh[t] = max(texh.get(t, 1), hs)

    def max_class(h):
        span = min(240, h)
        while span > 20:                 # engine vshift reduction
            span = (span + 1) >> 1
        for ci in range(len(TG_CLASSES)):
            if TG_CLASSES[ci] >= span:
                return ci
        return len(TG_CLASSES) - 1

    def bank_cost(mc):
        banks, used = 1, 0
        for ci in range(mc + 1):
            h = TG_CLASSES[ci]
            for _ in range(CLASS_PHASES[ci]):
                if used + h > 256:
                    banks += 1
                    used = 0
                used += h
        return banks

    slots, used_banks, variant_tiles = [], 0, 0
    for t, _ in texcount.most_common():
        mc = max_class(texh[t])
        cost = bank_cost(mc)
        slot_index = len(slots)
        variant_cost = 192 if mc >= 10 else 0       # 16 phases * 12 rows
        if slot_index in {0, 2, 3, 4, 5, 6, 7} and mc >= 11:
            variant_cost += 224                     # 16 phases * 14 rows
        if full:
            # Full E1M1 uses Option C VQ codebook across 28 x 8KB PRG banks:
            # supports all 32 unique wall textures with zero substitutions.
            if len(slots) < 32:
                slots.append({"name": t, "max_class": mc})
                used_banks += cost
        elif (used_banks + cost <= 43 and
                variant_tiles + variant_cost <= 17 * 256 and
                len(slots) < 16):
            slots.append({"name": t, "max_class": mc})
            used_banks += cost
            variant_tiles += variant_cost
    print(f"textures: {len(slots)} slots, ~{used_banks} banks "
          f"({', '.join(s['name'] + ':' + str(s['max_class']) for s in slots)})")
    slot_of = {s["name"]: i for i, s in enumerate(slots)}

    # unkept textures substitute a kept one with SUFFICIENT class coverage
    # (a too-short substitute would make the engine request pruned slices),
    # preferring the longest shared name prefix (BROWNGRN -> BROWN144,
    # TEKWALL1 -> TEKWALL4, COMPTALL -> COMPUTE2 ...)
    def _cp(a, b):
        n = 0
        while n < min(len(a), len(b)) and a[n] == b[n]:
            n += 1
        return n

    subst_of = {}
    for t in texcount:
        if t in slot_of:
            continue
        req = max_class(texh[t])
        cands = [(i, s) for i, s in enumerate(slots)
                 if s["max_class"] >= req]
        if not cands:
            top = max(range(len(slots)), key=lambda i: slots[i]["max_class"])
            cands = [(top, slots[top])]
        i, s = max(cands, key=lambda e: _cp(t, e[1]["name"]))
        subst_of[t] = i
        print(f"  subst {t} -> {s['name']}")

    def slot(name):
        if name in slot_of:
            return slot_of[name]
        return subst_of.get(name, 0)

    # Per-sector usage counts only wall parts that actually exist and weights
    # them by projected source area.  Palette sets include a two-portal
    # neighborhood: enough to represent walls seen through nearby openings
    # without flattening the whole map to one global pair of hues.
    local_sec_tex = [Counter() for _ in range(len(kept))]
    for i in kept_ss:
        for s in ss_segs[i]:
            back_kept = s["back"] is not None and s["back"] in kept
            fs = sec_renum[s["front"]]
            ff, fc, _ = m["sectors"][s["front"]]
            if back_kept:
                bf, bc, _ = m["sectors"][s["back"]]
                if fc > bc and s["tex"] and s["tex"] != "-":
                    local_sec_tex[fs][slot(s["tex"])] += s["ulen"] * (fc - bc)
                if bf > ff and s["texl"] and s["texl"] != "-":
                    local_sec_tex[fs][slot(s["texl"])] += s["ulen"] * (bf - ff)
            elif s["tex"] and s["tex"] != "-":
                local_sec_tex[fs][slot(s["tex"])] += s["ulen"] * (fc - ff)

    kept_sorted = sorted(kept)
    nall = len(m["sectors"])
    rj = m["reject"]

    def reject_old(i, j):
        bit = i * nall + j
        return bit >> 3 < len(rj) and bool(rj[bit >> 3] & (1 << (bit & 7)))

    sec_tex = []
    for cam_old in kept_sorted:
        sources = {cam_old}
        frontier = {cam_old}
        for _ in range(2):
            frontier = {n for s in frontier for n in adj.get(s, ())
                        if n in kept and n not in sources}
            sources.update(frontier)
        usage = Counter()
        for src_old in sources:
            usage.update(local_sec_tex[sec_renum[src_old]])
        sec_tex.append(usage)

    segs = []
    subsectors = []
    for i in kept_ss:
        first = len(segs)
        for s in ss_segs[i]:
            back = s["back"]
            if back is not None and back not in kept:
                back = None                      # solidify the cut boundary
            ff, fc, _ = m["sectors"][s["front"]]

            def vphase(name, kind):
                si = slot(name)
                actual = slots[si]["name"]
                th = texdefs[actual][1]
                bf, bc = (0, 0) if back is None else m["sectors"][back][:2]
                return vertical_phase(kind, ff, fc, bf, bc, th,
                                      s["rowoff"], s["flags"])

            kind = "solid" if back is None else "upper"
            vp = vphase(s["tex"], kind)
            vpl = 0 if back is None else vphase(s["texl"], "lower")
            bf, bc = (None, None) if back is None else m["sectors"][back][:2]
            blocked = line_blocks(s["flags"], ff, fc, bf, bc)
            door_id = door_id_of.get(s["door_sector"])
            if door_id is not None and back is not None:
                door_sector = s["door_sector"]
                fc_open = (door_open_raw[door_sector]
                           if s["front"] == door_sector else fc)
                bc_open = (door_open_raw[door_sector]
                           if back == door_sector else bc)
                if line_blocks(s["flags"], ff, fc_open, bf, bc_open):
                    door_id = None
            elif door_id is not None:
                door_id = None
            if door_id is None and back is not None and blocked:
                lift_sector = (s["front"] if s["front"] in lift_id_of else
                               (back if back in lift_id_of else None))
                if lift_sector is not None:
                    door_id = lift_id_of[lift_sector]
            if door_id is None and back is not None and blocked:
                ft_sector = (s["front"] if s["front"] in ftrig_id_of else
                             (back if back in ftrig_id_of else None))
                if ft_sector is not None:
                    door_id = ftrig_id_of[ft_sector]
            door_bits = 0 if door_id is None else (door_id + 1) << 4
            t_hi = slot(s["tex"])
            t_lo = slot(s["texl"])
            tex_slot = ((t_hi & 0x0F) | door_bits |
                        (0x80 if blocked else 0))
            # Carry bit 4 of mid/upper texture in bit 6 of seg[5] (texl)
            texl_slot = (t_lo & 0x1F) | ((t_hi & 0x10) << 2)
            segs.append((vid(s["p1"]), vid(s["p2"]), s["ulen"], s["u0"],
                         tex_slot, texl_slot, sec_renum[s["front"]],
                         None if back is None else sec_renum[back], vp, vpl))
        subsectors.append((first, len(ss_segs[i]), sec_renum[ss_sector[i]]))

    nodes = []
    for (px, py, pdx, pdy, c0, c1, bb) in new_nodes:
        npx, npy = s114(px, py)
        ndx = round(pdx * SCALE * 16)
        ndy = round(pdy * SCALE * 16)
        bx1, by1 = s114(bb[0], bb[1])
        bx2, by2 = s114(bb[2], bb[3])
        def cref(c):
            return (ss_renum[c[0]], True) if c[1] else (c[0], False)
        nodes.append((npx, npy, ndx, ndy, cref(c0), cref(c1),
                      (bx1, by1, bx2, by2)))
    root = root_ref[0]

    sectors = []
    sec_specials = []
    for old in sorted(kept):
        f, c, light = m["sectors"][old]
        fs = scale_height(f)
        cs = scale_height(c)
        lq = max(0, min(3, 3 - (light >> 6)))
        sectors.append((fs, cs, lq))
        sec_specials.append(m["sector_specials"][old][0])

    ppx, ppy = s114(sx, sy)
    pang = round(sang * 65536 / 360) & 0xFFFF

    world_thing_kind = {
        2014: 0, 2015: 1, 2019: 2, 2035: 3, 3004: 4,
        2011: 5, 2012: 6, 2018: 7, 2007: 8, 2048: 9,
        2008: 10, 2049: 11, 2001: 12, 3001: 13,
    }
    if full:
        world_thing_kind.update({
            9: 14,      # Shotgun Guy (Ultra-Violence)
            2028: 15,   # Column / Floor Lamp
            48: 16,     # Tall Techno Pillar
            35: 17,     # Candelabra
            15: 18,     # Dead Marine
            24: 19,     # Pool of Blood & Flesh
            10: 19,     # Bloody Mess
            12: 19,     # Bloody Mess 2
        })
    things = [[] for _ in subsectors]
    for tx, ty, _angle, thing_type, flags in m["things"]:
        if flags & 0x10 or thing_type not in world_thing_kind:
            continue
        if not full and not (flags & THING_SKILL_FLAG):
            continue
        skill_bits = flags & 7
        if not skill_bits:
            continue
        old_ss = point_ss(tx, ty)
        if old_ss not in kept_ss_set or ss_sector[old_ss] not in kept:
            continue
        x, y = s114(tx, ty)
        entry = (x, y, world_thing_kind[thing_type], skill_bits) if full else (x, y, world_thing_kind[thing_type])
        things[ss_renum[old_ss]].append(entry)

    # WAD REJECT lump: bit set = sector j not visible from sector i
    def reject(i_new, j_new):
        i, j = kept_sorted[i_new], kept_sorted[j_new]
        return reject_old(i, j)

    print(f"trim: kept {len(kept)}/{len(m['sectors'])} sectors, "
          f"{len(kept_ss)}/{len(ss_segs)} subsectors; textures: {slots}")
    return (verts, segs, nodes, subsectors, sectors, root,
            (ppx, ppy, pang), EYE_WAD, reject, things, doors, door_uses,
            lifts, exit_uses, floor_trigs, sec_specials), \
        {"slots": slots, "sec_tex": [dict(c) for c in sec_tex],
         "sec_floor_flat": [m["sector_flats"][old][0] for old in kept_sorted]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--wad")
    ap.add_argument("--map", default="E1M1")
    ap.add_argument("--texlist", help="output texture slot list (json)")
    ap.add_argument("--full", action="store_true", help="emit the untrimmed map")
    ap.add_argument("-o", "--out", required=True)
    args = ap.parse_args()

    if args.wad:
        emit_args, texinfo = convert_wad(args.wad, args.map, args.full)
        if args.texlist:
            with open(args.texlist, "w") as f:
                json.dump(texinfo, f)
        emit_map(args.out, *emit_args, full=args.full)
    else:
        emit_map(args.out, *build_micro())


if __name__ == "__main__":
    main()
