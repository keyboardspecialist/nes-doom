; M5 renderer: BSP-driven seg rasterizer with variable floor/ceiling heights,
; per-column occlusion clips, two-sided portals (upper/lower walls), per-sector
; light + distance diminishing.
;
; Per seg: transform endpoints (4 mul16s each), near-clip via reciprocal
; fraction, project (col = 16 + hi16(tx*rzh)>>3). Heights use Doom's trick:
; screen row offset = (h * rzh) >> 15 is linear in screen x, so multiply once
; per seg endpoint and add a step per column — no per-column multiplies.
;
; Screen rows: horizon at row 10; rowtop = 10 - (hceil*rzh>>15),
; rowbot = 10 + (hfloor*rzh>>15); heights precomputed relative to eye (48u).
;
; Known simplifications (for the feasibility doc):
;   - affine u interpolation (texture swim at oblique angles)
;   - spans > 255 columns use a clamped interpolation step
;   - walls taller than the view: slice class capped at 20, offset clamped
;     to the last texture row (stretch artifact when very close)
.include "zeropage.inc"
.include "mmc5.inc"
.include "globals.inc"

.import mul16u, mul16s, mul16s9, mul16s8u
.import mul8u16u, mul8s16u, mul8s16s, mul16s16u
.ifndef E1M1
.import atan2_hi
.endif
.import render_bsp, find_sector, find_subsector, load_seg
.import range_open
.ifdef E1M1
.import pvs_ensure_ss, prefill_back_buf
.endif
.ifdef FULL_E1M1
.import load_seg_rest
.endif
.import sin_lo, sin_hi, recipf_lo, recipf_hi
.import recip_col_lo, recip_col_hi, light2_tbl, angcol_tbl
.import clamp60_tbl, clamp_row_tbl, shl4_tbl, shr4_tbl, shr4_and7_tbl, shr5_tbl
.import col_byte_tbl, col_nbit_tbl, floor_grad_lut, ceil_grad_lut, vstep_tbl
.ifdef E1M1
.import tex_style, light8_tbl
.else
.import slice_tile, slice_bank, tex_base_lo, tex_base_hi
.import tex_max_class, tex_vperiod
.import vhalf_ptr_lo, vhalf_ptr_hi
.endif
.import map_verts, sec_floor, sec_ceil, sec_light
.import ss_first_lo, ss_first_hi, ss_count
.import ceil_clip, floor_clip
.import PLAYER_PX, PLAYER_PY, PLAYER_ANG, EYE_REL
.import PX_MIN_H, PX_MAX_H, PY_MIN_H, PY_MAX_H
.import REJECT_ROWB, reject_tbl
.ifdef E1M1
.import ss_sector, ss_thing_first, ss_thing_count, thing_x_lo, thing_x_hi
.import thing_y_lo, thing_y_hi, thing_kind
.import MAP_THING_COUNT
.import weapon_oam, weapon_frame_first, weapon_frame_count, weapon_scan_count
.import shotgun_oam, shotgun_frame_first, shotgun_frame_count, fireball_tiles
.import WEAPON_FRAME_COUNT, WEAPON_SLOT_CAP
.import world_kind_meta_base, world_kind_frame_mask, world_kind_world_h
.import world_meta_first, world_meta_count
.import world_sprite_dx, world_sprite_dy, world_sprite_tile, world_sprite_attr
.import barrel_exp_meta_first, barrel_exp_meta_count
.import barrel_exp_dx, barrel_exp_dy, barrel_exp_tile, barrel_exp_attr
.import monster_thing_idx, MONSTER_COUNT
.import update_enemies
.import init_doors, update_doors, try_use, check_walk_special
.import draw_subsector_fireballs
.endif
.export render_frame, init_camera, do_seg, fetch_vertex, sub_cam, zdot, xdot
.export move_blocked, move_blocked_leaf, move_leaf, move_radius
.ifdef E1M1
.export draw_subsector_things, init_oam_set
.export rzh_lookup, shift3_cx, spr_scan_count, spr_current_ss
.endif

.segment "BSS"
.ifndef E1M1
vang:    .res 256           ; per-vertex view angle (BAM hi-byte)
vstamp:  .res 256           ; generation when this vertex was computed
vflags:  .res 256           ; bit 7: too close for a reliable angle
.endif
move_dx:    .res 2
move_dy:    .res 2
move_dx_total: .res 2
move_dy_total: .res 2
move_old:   .res 2
move_x1:    .res 2
move_y1:    .res 2
move_cross: .res 4
move_leaf:  .res 1
move_pass:  .res 1
move_radius: .res 2
.ifdef E1M1
spr_scan_count:  .res 160    ; exact software enforcement of the PPU limit
spr_floor:       .res 1
spr_things_left: .res 1
spr_cells_left:  .res 1
spr_exploding:   .res 1
spr_exp_emitted: .res 1
spr_monster:      .res 1
spr_current_ss:   .res 1
spr_frame:        .res 1
pickup_last_x:    .res 2
pickup_last_y:    .res 2
pickup_valid:     .res 1
.endif

SPRITE_NEAR = 256           ; sprites retain the 16-unit projection cutoff
WALL_NEAR = 64              ; walls clip at 4 units; gameplay keeps us farther
.ifdef E1M1
PLAYER_RADIUS = 103         ; 6.4375 units (16 Doom units scaled by 0.4)
.else
PLAYER_RADIUS = 256         ; 16 world units in the synthetic map
.endif
TURN_SLOW = $0300           ; BAM per pass on tap (~4.2 deg for fine aiming)
TURN_FAST = $0700           ; BAM per pass when held (~9.8 deg, 3.5x faster)
CEIL_NT  = 4                ; blank tile -> the backdrop IS the ceiling color
CEIL_EX  = FLAT_BANK | $80  ; palette bits irrelevant for a blank tile
FLOOR_NT = 2
FLOOR_EX = FLAT_BANK | $80  ; cool/gray ramp; dark bit added below fl_thr
EDGE_TOP_BASE = 4           ; tiles 5-11: k wall rows below ceiling color
EDGE_BOT_BASE = 11          ; tiles 12-18: k wall rows above floor color
PORTAL_TOP_BASE = 19        ; 64 tiles: frontFrac*8 + backFrac
PORTAL_BOT_BASE = 83        ; 64 tiles: portal / wall strip / floor
PORTAL_TOP_WRAP = 147       ; subpixel strip in fraction bucket 7
PORTAL_BOT_WRAP = 148

.ifdef E1M1
; Option C zero-page aliases (reusing slice-LUT slots unused by Option C)
seg_style    = sl_tex       ; mid/upper (ramp<<7 | tex_slot) from tex_style[]
seg_style_l  = sl_tex_l     ; lower (ramp<<7 | tex_slot) from tex_style[]
cur_style    = cur_tex      ; active wall part (ramp<<7 | tex_slot)
seg_dir_bias = sl_mc        ; Doom fake-contrast bias (0=N/S bright, 1=diag, 2=E/W dark)
wall_d       = cur_mc       ; Bayer density 0..3
wall_d64     = slice_phase  ; pre-shifted wall_d << 6 ($00/$40/$80/$C0)
wall_ex_hi   = exbyte       ; ExAttr bits 6..7 (ramp | pal_light)
edge_top_d64 = phase_row    ; saved wall_d64 for top silhouette
cur_row      = tile_base    ; active screen row inside emit_wall_run
cb_nt_ptr    = sl_tp        ; 16-bit ptr to VQ nt[0..7] in $A000..$BFFF
cb_bk_ptr    = sl_bp        ; 16-bit ptr to VQ bank[0..7] (cb_nt_ptr + $200)
seg_sl_top   = sl_tp_l      ; per-seg top slope << 1 (0,2,4,6,8 for -2..+2)
seg_sl_bot   = sl_tp_l+1    ; per-seg bot slope << 1 (0,2,4,6,8 for -2..+2)
cb_bank_top  = sl_bp_l      ; PRG bank ($90..$99) for rows < 9
cb_bank_mid  = sl_bp_l+1    ; PRG bank ($94..$95) for horizon rows 9..10
cb_bank_bot  = cur_tp       ; PRG bank ($90..$99) for rows >= 11
v_acc        = cur_tp+1     ; 8-bit vertical texture accumulator (0..255 -> 8 rows)
v_step       = cur_bp       ; 8-bit vertical texture step per screen row
raw_top      = cur_bp+1     ; unclipped top screen row of active wall part
; Column-loop temporaries (valid inside @cols..@advance where tx1/tz1 are dead)
ytop_next    = tx1          ; 16-bit: ytop_acc + ytop_step
ybot_next    = tz1          ; 16-bit: ybot_acc + ybot_step
.endif

.segment "CODE"

init_camera:
    lda #<PLAYER_PX
    sta px
    lda #>PLAYER_PX
    sta px+1
    lda #<PLAYER_PY
    sta py
    lda #>PLAYER_PY
    sta py+1
    lda #<PLAYER_ANG
    sta pang
    lda #>PLAYER_ANG
    sta pang+1
    lda #0
    sta TURN_HOLD
    lda #$FF
    sta vang_gen            ; force full WRAM/BSS stamp clear on first frame
.ifdef E1M1
    jsr init_doors
    lda prg8000_sh
    pha
    lda #HUD_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr init_wall_subrun_ram
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
.endif
    rts

render_frame:
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    lda frame_cnt
    sta rf_t0
    lda #0
    sta cols_drawn
    sta segs_drawn
    sta nodes_visited
    jsr consume_input
.ifdef E1M1
    jsr update_doors
.endif
    lda px
    sta PLAYER_PREV_X
    lda px+1
    sta PLAYER_PREV_X+1
    lda py
    sta PLAYER_PREV_Y
    lda py+1
    sta PLAYER_PREV_Y+1
    jsr update_cam
.ifdef FULL_E1M1
    ; Point location leaves banked geometry at $A000 after successful movement.
    ; Restore thing and special metadata before post-movement simulation.
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
.ifdef E1M1
    jsr check_walk_special
    jsr try_use
.endif
.ifdef E1M1
    ; NMI counts shots independently of the slower renderer. One BSP pass
    ; finds the nearest visible barrel for the entire wrapped delta.
    lda SHOT_COUNT
    tax
    sec
    sbc SHOT_SEEN
    sta SHOT_PENDING
    stx SHOT_SEEN
    beq :+
    lda #$FF
    sta SHOT_TARGET
    sta SHOT_BEST_LO
    lda #$7F
    sta SHOT_BEST_HI
:
    jsr expire_explosions
    lda prg8000_sh
    pha
    lda #HUD_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr collect_pickups
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr update_enemies
.endif
    jsr find_sector     ; -> cam_sec, X = cam_ss; eye follows camera sector floor
.ifdef E1M1
    jsr pvs_ensure_ss   ; unpack/cache precomputed subsector PVS (12 cyc on hit)
.endif
    ldx cam_sec
.ifdef E1M1
    lda SECTOR_FLOOR_RT,x
.else
    lda sec_floor,x
.endif
    clc
    adc #<EYE_REL
    sta eye_h
.ifdef E1M1
    ; Attach the camera sector to this compose buffer.  The pusher publishes
    ; it only after the buffer's final column is visible.
    lda front_buf
    eor #1
    tax
    lda cam_sec
    sta BUFA_PAL_SEC,x
.else
    ; rj_ptr = reject_tbl + cam_sec * REJECT_ROWB. Keep both product bytes so
    ; maps whose REJECT rows cross a page retain the same behavior as E1M1.
    lda cam_sec
    sta MMC5_MULT_A
    lda #<REJECT_ROWB
    sta MMC5_MULT_B
    lda MMC5_MULT_A
    clc
    adc #<reject_tbl
    sta rj_ptr
    lda MMC5_MULT_B
    adc #>reject_tbl
    sta rj_ptr+1
.endif
    lda front_buf
    eor #1
    sta rf_back
    asl
    asl
    asl
    asl
    asl
    sta rf_backoff
.ifdef E1M1
    ldx rf_back
    lda #0
    sta BUFA_EXPLOSION_SOUND,x
    jsr prefill_back_buf    ; pre-fill static floor/ceil once per frame (~6.4k cyc)
    jsr sprite_frame_begin
.endif
    ; Precompute BBOX_REG_CULL[0..8]: 1 iff the entire camera-relative AABB
    ; region is strictly outside the expanded view frustum (half-FOV = 38 BAM).
    ldx #8
@reg_cull_loop:
    lda pang+1
    sec
    sbc reg_center_tbl,x
    bpl :+
    eor #$FF
    clc
    adc #1                  ; circular distance in 0..128
:   cmp reg_thresh_tbl,x
    lda #0
    rol                     ; A = 1 if dist >= thresh (strictly outside!), else 0
    sta BBOX_REG_CULL,x
    dex
    bpl @reg_cull_loop

    ; Invalidate vertex cache with one generation increment.
    ; On cold boot (vang_gen=$FF) and 255-frame wrap, clear stamp table.
    inc vang_gen
    bne @cache_ready
    lda #0
.ifdef E1M1
    ldx #127
@clear_xcstamp:
    sta XC_STAMP,x
    dex
    bpl @clear_xcstamp
.else
    ldx #0
@clear_vstamp:
    sta vstamp,x
    inx
    bne @clear_vstamp
.endif
    inc vang_gen
@cache_ready:
    jsr render_bsp
.ifdef E1M1
    jsr resolve_pending_shots
.endif
    lda frame_cnt
    sec
    sbc rf_t0
    sta pass_frames
    rts

; NMI owns joy_latched. Briefly disabling NMI around the exchange prevents a
; direction sampled at the boundary from being cleared before the next pass.
consume_input:
    lda ppu2000_sh
    and #$7F
    sta $2000
    lda joy_latched
    sta joy_render
    lda #0
    sta joy_latched
    lda ppu2000_sh
    sta $2000
    rts

update_cam:
    ; Doom-style 2-speed turning: tap Left/Right for crisp 4.2 deg aiming,
    ; hold for 2+ passes to accelerate to 9.8 deg/pass (3.5x faster spin).
    lda joy_render
    and #$C0            ; Left ($40) or Right ($80)
    beq @turn_reset
    lda TURN_HOLD
    cmp #2
    bcs @turn_fast
    inc TURN_HOLD
    lda #>TURN_SLOW
    bne @apply_turn
@turn_fast:
    lda #>TURN_FAST
    bne @apply_turn
@turn_reset:
    lda #0
    sta TURN_HOLD
    beq @turn_done
@apply_turn:
    bit joy_render      ; V = bit 6 (Left/CCW), N = bit 7 (Right/CW)
    bvc @turn_right
    clc
    adc pang+1
    sta pang+1
    jmp @turn_done
@turn_right:
    sta mtmp
    lda pang+1
    sec
    sbc mtmp
    sta pang+1
@turn_done:
    ldy pang+1
    lda sin_lo,y
    sta vsin
    lda sin_hi,y
    sta vsin+1
    tya
    clc
    adc #64
    tay
    lda sin_lo,y
    sta vcos
    lda sin_hi,y
    sta vcos+1
    lda joy_render
    and #$10            ; Up: forward (step = view dir / 2 = 8 units)
    beq :+
    jsr step_forward
:   lda joy_render
    and #$20            ; Down: back
    beq :+
    jsr step_back
:   ; loose world clamp, hi-byte compares against map-exported bounds
    ; (all map coordinates are positive by converter convention)
    lda px+1
    cmp #<PX_MIN_H
    bcs :+
    jsr set_px_min
:   lda px+1
    cmp #<PX_MAX_H
    bcc :+
    jsr set_px_max
:   lda py+1
    cmp #<PY_MIN_H
    bcs :+
    jsr set_py_min
:   lda py+1
    cmp #<PY_MAX_H
    bcc :+
    jsr set_py_max
:   rts

set_px_min:
    lda #<PX_MIN_H
    sta px+1
    lda #0
    sta px
    rts
set_px_max:
    lda #<PX_MAX_H
    sta px+1
    lda #0
    sta px
    rts
set_py_min:
    lda #<PY_MIN_H
    sta py+1
    lda #0
    sta py
    rts
set_py_max:
    lda #<PY_MAX_H
    sta py+1
    lda #0
    sta py
    rts

.segment "FIXED"

; Region angular centers (BAM hi) and disjointness thresholds (half_w + 39)
; for bbox_cull regions 0..8 (4 = inside, threshold 255 -> never culled).
reg_center_tbl:
    .byte 32, 64, 96, 0, 0, 128, 224, 192, 160
reg_thresh_tbl:
    .byte 71, 103, 71, 103, 255, 103, 71, 103, 71

.ifdef E1M1
.segment "LUT00"
; ---------------------------------------------------------------------------
; rot_cam: fused camera-space rotation (rt_dx, rt_dy) -> (ttz, ttx).
;   ttz = (rt_dx*vcos + rt_dy*vsin) >> 8
;   ttx = (rt_dx*vsin - rt_dy*vcos) >> 8
; Cardinal angles (vcos==0 or vsin==0) run in 16..32 cycles with zero muls!
; General angles fuse all 8 MMC5 partials with register retention (~215 cyc,
; bit-for-bit identical to zdot + xdot, preserves vtmp and vmask).
; ---------------------------------------------------------------------------
rot_cam:
    lda vcos
    ora vcos+1
    bne :+
    jmp @card_ns
:   lda vsin
    ora vsin+1
    bne :+
    jmp @card_ew
:   ; General angle: both vcos, vsin in [-255..+255] (hi byte is $00 or $FF)
    ; Part 1: p1 = (rt_dx * vcos)>>8 -> ttz, p2 = (rt_dx * vsin)>>8 -> ttx
    lda rt_dx
    sta MMC5_MULT_A
    lda vcos
    sta MMC5_MULT_B
    lda MMC5_MULT_B         ; hi(dx_lo * cos_lo)
    sta ttz
    lda vsin
    sta MMC5_MULT_B         ; dx_lo retained!
    lda MMC5_MULT_B         ; hi(dx_lo * sin_lo)
    sta ttx
    lda rt_dx+1
    sta MMC5_MULT_A         ; vsin retained!
    lda MMC5_MULT_A
    clc
    adc ttx
    sta ttx
    lda MMC5_MULT_B
    adc #0
    sta ttx+1
    lda vcos
    sta MMC5_MULT_B         ; dx_hi retained!
    lda MMC5_MULT_A
    clc
    adc ttz
    sta ttz
    lda MMC5_MULT_B
    adc #0
    sta ttz+1
    ; Signed corrections for rt_dx < 0
    lda rt_dx+1
    bpl @dx_pos
    lda ttz+1
    sec
    sbc vcos
    sta ttz+1
    lda ttx+1
    sec
    sbc vsin
    sta ttx+1
@dx_pos:
    ; Signed correction for vcos ($FFxx or $0100) and vsin ($FFxx or $0100)
    lda vcos+1
    beq @cos1_pos
    bmi @cos1_neg
    lda rt_dx               ; vcos == +256 ($0100): p1 = rt_dx
    sta ttz
    lda rt_dx+1
    sta ttz+1
    jmp @cos1_pos
@cos1_neg:
    lda ttz
    sec
    sbc rt_dx
    sta ttz
    lda ttz+1
    sbc rt_dx+1
    sta ttz+1
@cos1_pos:
    lda vsin+1
    beq @sin1_pos
    bmi @sin1_neg
    lda rt_dx               ; vsin == +256 ($0100): p2 = rt_dx
    sta ttx
    lda rt_dx+1
    sta ttx+1
    jmp @sin1_pos
@sin1_neg:
    lda ttx
    sec
    sbc rt_dx
    sta ttx
    lda ttx+1
    sbc rt_dx+1
    sta ttx+1
@sin1_pos:
    ; Part 2: q1 = (rt_dy * vsin)>>8 -> rt_acc, q2 = (rt_dy * vcos)>>8 -> mul_r+1..2
    lda rt_dy
    sta MMC5_MULT_A
    lda vsin
    sta MMC5_MULT_B
    lda MMC5_MULT_B         ; hi(dy_lo * sin_lo)
    sta rt_acc
    lda vcos
    sta MMC5_MULT_B         ; dy_lo retained!
    lda MMC5_MULT_B         ; hi(dy_lo * cos_lo)
    sta mul_r+1
    lda rt_dy+1
    sta MMC5_MULT_A         ; vcos retained!
    lda MMC5_MULT_A
    clc
    adc mul_r+1
    sta mul_r+1
    lda MMC5_MULT_B
    adc #0
    sta mul_r+2
    lda vsin
    sta MMC5_MULT_B         ; dy_hi retained!
    lda MMC5_MULT_A
    clc
    adc rt_acc
    sta rt_acc
    lda MMC5_MULT_B
    adc #0
    sta rt_acc+1
    ; Signed corrections for rt_dy < 0
    lda rt_dy+1
    bpl @dy_pos
    lda rt_acc+1
    sec
    sbc vsin
    sta rt_acc+1
    lda mul_r+2
    sec
    sbc vcos
    sta mul_r+2
@dy_pos:
    lda vsin+1
    beq @sin2_pos
    bmi @sin2_neg
    lda rt_dy               ; vsin == +256 ($0100): q1 = rt_dy
    sta rt_acc
    lda rt_dy+1
    sta rt_acc+1
    jmp @sin2_pos
@sin2_neg:
    lda rt_acc
    sec
    sbc rt_dy
    sta rt_acc
    lda rt_acc+1
    sbc rt_dy+1
    sta rt_acc+1
@sin2_pos:
    lda vcos+1
    beq @cos2_pos
    bmi @cos2_neg
    lda rt_dy               ; vcos == +256 ($0100): q2 = rt_dy
    sta mul_r+1
    lda rt_dy+1
    sta mul_r+2
    jmp @cos2_pos
@cos2_neg:
    lda mul_r+1
    sec
    sbc rt_dy
    sta mul_r+1
    lda mul_r+2
    sbc rt_dy+1
    sta mul_r+2
@cos2_pos:
    ; Combine: ttz = p1 + q1, ttx = p2 - q2
    lda ttz
    clc
    adc rt_acc
    sta ttz
    lda ttz+1
    adc rt_acc+1
    sta ttz+1
    lda ttx
    sec
    sbc mul_r+1
    sta ttx
    lda ttx+1
    sbc mul_r+2
    sta ttx+1
    rts

@card_ns:
    lda vsin+1
    bmi @card_s
    ; North (vcos=0, vsin=+256): ttz = rt_dy, ttx = rt_dx
    lda rt_dy
    sta ttz
    lda rt_dy+1
    sta ttz+1
    lda rt_dx
    sta ttx
    lda rt_dx+1
    sta ttx+1
    rts
@card_s:
    ; South (vcos=0, vsin=-256): ttz = -rt_dy, ttx = -rt_dx
    sec
    lda #0
    sbc rt_dy
    sta ttz
    lda #0
    sbc rt_dy+1
    sta ttz+1
    sec
    lda #0
    sbc rt_dx
    sta ttx
    lda #0
    sbc rt_dx+1
    sta ttx+1
    rts

@card_ew:
    lda vcos+1
    bmi @card_w
    ; East (vcos=+256, vsin=0): ttz = rt_dx, ttx = -rt_dy
    lda rt_dx
    sta ttz
    lda rt_dx+1
    sta ttz+1
    sec
    lda #0
    sbc rt_dy
    sta ttx
    lda #0
    sbc rt_dy+1
    sta ttx+1
    rts
@card_w:
    ; West (vcos=-256, vsin=0): ttz = -rt_dx, ttx = rt_dy
    sec
    lda #0
    sbc rt_dx
    sta ttz
    lda #0
    sbc rt_dx+1
    sta ttz+1
    lda rt_dy
    sta ttx
    lda rt_dy+1
    sta ttx+1
    rts

; ---------------------------------------------------------------------------
; do_seg_same_slot: rare collision handler when (v1 & $7F) == (v2 & $7F).
; Entered from do_seg with X = seg_a1 holding valid transformed v1.
; Saves v1 into ZP (projecting it if in_front) before transforming v2 into X.
; ---------------------------------------------------------------------------
do_seg_same_slot:
    lda XC_FLAGS,x
    sta pf_c
    and #$40
    beq @ss_v1_noproj
    jsr proj_vert
    lda XC_RZH_LO,x
    sta rzh1
    lda XC_RZH_HI,x
    sta rzh1+1
    lda XC_CX_LO,x
    sta cx1
    lda XC_CX_HI,x
    sta cx1+1
    lda XC_FRAC,x
    sta frac1
@ss_v1_noproj:
    lda XC_TZ_LO,x
    sta tz1
    lda XC_TZ_HI,x
    sta tz1+1
    lda XC_TX_LO,x
    sta tx1
    lda XC_TX_HI,x
    sta tx1+1
    ldy #2
    jsr xform_vert          ; X = seg_a2 (overwrites slot with v2)
    stx seg_a2
    lda pf_c
    ora XC_FLAGS,x
    sta mtmp
    and #$40
    bne :+
    rts                     ; BOTH behind WALL_NEAR
:   lda pf_c
    and XC_FLAGS,x
    and #$30
    beq :+
    rts                     ; BOTH off_left or BOTH off_right
:   lda mtmp
    and #$08
    bne :+
    jmp @ss_both_front
:   ; Exact camera-space backface: tx1*tz2 - tx2*tz1 < 0
    lda XC_TZ_LO,x
    sta tz2
    sta mul_b
    lda XC_TZ_HI,x
    sta tz2+1
    sta mul_b+1
    lda XC_TX_LO,x
    sta tx2
    lda XC_TX_HI,x
    sta tx2+1
    lda tx1
    sta mul_a
    lda tx1+1
    sta mul_a+1
    jsr mul16s
    lda mul_r
    sta rt_acc
    lda mul_r+1
    sta rt_acc+1
    lda mul_r+2
    pha
    lda mul_r+3
    pha
    lda tx2
    sta mul_a
    lda tx2+1
    sta mul_a+1
    lda tz1
    sta mul_b
    lda tz1+1
    sta mul_b+1
    jsr mul16s
    lda rt_acc
    sec
    sbc mul_r
    lda rt_acc+1
    sbc mul_r+1
    pla
    tax
    pla
    sbc mul_r+2
    txa
    sbc mul_r+3
    bmi :+
    rts
:   ldx seg_a2
    lda pf_c
    and XC_FLAGS,x
    and #$40
    beq :+
    jmp @ss_both_front
:   ; Exactly one endpoint behind WALL_NEAR
.ifdef FULL_E1M1
    jsr load_seg_rest
.endif
    ldy #4
    lda (wall_ptr),y
    sta ulen
    iny
    lda (wall_ptr),y
    and #$3F
    sta seg_texoff
    lda #0
    sta uacc
    sta uend
    lda seg_texoff
    sta uacc+1
    clc
    adc ulen
    sta uend+1
    lda pf_c
    and #$40
    bne @ss_clip2
    jmp do_seg_e1_clip1     ; v1 behind WALL_NEAR, v2 in slot seg_a2!
@ss_clip2:
    ; v2 behind WALL_NEAR; v1's rzh1/cx1/frac1 ALREADY in ZP!
    lda #<WALL_NEAR
    sec
    sbc tz2
    sta mul_a
    lda #>WALL_NEAR
    sbc tz2+1
    sta mul_a+1
    lda tz1
    sec
    sbc tz2
    sta rt_acc
    lda tz1+1
    sbc tz2+1
    sta rt_acc+1
    jsr clip_frac
    sta tclip
    lda tx1
    sec
    sbc tx2
    sta mul_a
    lda tx1+1
    sbc tx2+1
    sta mul_a+1
    lda tclip
    sta mul_b
    lda #0
    sta mul_b+1
    jsr mul16s8u
    lda tx2
    clc
    adc mul_r+1
    sta tx2
    lda tx2+1
    adc mul_r+2
    sta tx2+1
    lda ulen
    sta mul_a
    lda #0
    sta mul_a+1
    jsr mul16u
    lda uend
    sec
    sbc mul_r
    sta uend
    lda uend+1
    sbc mul_r+1
    sta uend+1
    lda #$FF
    sta rzh2
    sta mul_b
    lda #$7F
    sta rzh2+1
    sta mul_b+1
    lda tx2
    sta mul_a
    lda tx2+1
    sta mul_a+1
    jsr mul16s16u
    lda mul_r+2
    and #7
    sta frac2
    jsr shift3_cx
    clc
    adc #16
    sta cx2
    txa
    adc #0
    sta cx2+1
    lda #1
    sta vtmp
    jmp do_seg_check_proj
@ss_both_front:
    ; v1's rzh1/cx1/frac1 ALREADY in ZP; project v2 from slot X
    jsr proj_vert
    lda XC_RZH_LO,x
    sta rzh2
    lda XC_RZH_HI,x
    sta rzh2+1
    lda XC_CX_LO,x
    sta cx2
    lda XC_CX_HI,x
    sta cx2+1
    lda XC_FRAC,x
    sta frac2
.ifdef FULL_E1M1
    jsr load_seg_rest
.endif
    ldy #4
    lda (wall_ptr),y
    sta ulen
    iny
    lda (wall_ptr),y
    and #$3F
    sta seg_texoff
    lda #0
    sta uacc
    sta uend
    lda seg_texoff
    sta uacc+1
    clc
    adc ulen
    sta uend+1
    lda #1
    sta vtmp
    jmp do_seg_check_proj

.segment "FIXED"
.endif

step_forward:
    jsr half_view
    jmp move_two_steps

step_back:
    jsr half_view
    sec
    lda #0
    sbc rt_dx
    sta rt_dx
    lda #0
    sbc rt_dx+1
    sta rt_dx+1
    sec
    lda #0
    sbc rt_dy
    sta rt_dy
    lda #0
    sbc rt_dy+1
    sta rt_dy+1
move_two_steps:
    lda rt_dx
    sta move_dx_total
    lda rt_dx+1
    sta move_dx_total+1
    lda rt_dy
    sta move_dy_total
    lda rt_dy+1
    sta move_dy_total+1
    lda rt_dx+1
    cmp #$80
    ror rt_dx+1
    ror rt_dx
    lda rt_dy+1
    cmp #$80
    ror rt_dy+1
    ror rt_dy
    lda rt_dx
    sta move_dx
    lda rt_dx+1
    sta move_dx+1
    lda rt_dy
    sta move_dy
    lda rt_dy+1
    sta move_dy+1
    jsr try_move_axes
    lda move_dx_total
    sec
    sbc move_dx
    sta move_dx
    lda move_dx_total+1
    sbc move_dx+1
    sta move_dx+1
    lda move_dy_total
    sec
    sbc move_dy
    sta move_dy
    lda move_dy_total+1
    sbc move_dy+1
    sta move_dy+1
    jsr try_move_axes
    rts

try_move_axes:
    lda #<PLAYER_RADIUS
    sta move_radius
    lda #>PLAYER_RADIUS
    sta move_radius+1
    lda move_dx
    ora move_dx+1
    beq @try_y
    jsr find_subsector
    stx move_leaf
    lda px
    sta move_old
    lda px+1
    sta move_old+1
    lda px
    clc
    adc move_dx
    sta px
    lda px+1
    adc move_dx+1
    sta px+1
    jsr move_blocked
    bcc @try_y
    lda move_old
    sta px
    lda move_old+1
    sta px+1
@try_y:
    lda move_dy
    ora move_dy+1
    beq @done
    jsr find_subsector
    stx move_leaf
    lda py
    sta move_old
    lda py+1
    sta move_old+1
    lda py
    clc
    adc move_dy
    sta py
    lda py+1
    adc move_dy+1
    sta py+1
    jsr move_blocked
    bcc @done
    lda move_old
    sta py
    lda move_old+1
    sta py+1
@done:
    rts

; Candidate px/py is blocked when its circle overlaps a blocking boundary seg
; of the old convex subsector.  C set = blocked.
move_blocked:
    lda #0
    sta move_pass
    jmp move_blocked_scan_leaf
; One-unit actor movement cannot skip a convex leaf boundary. Callers refresh
; move_leaf after an accepted portal crossing instead of rescanning both leaves.
move_blocked_leaf:
    lda #1
    sta move_pass
move_blocked_scan_leaf:
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    ldx move_leaf
    lda ss_first_lo,x
    sta ss_idx
    lda ss_first_hi,x
    sta ss_idx_hi
    lda ss_count,x
    sta ss_n
@line:
    jsr load_seg
    ldy #6
    lda (wall_ptr),y
    bpl @next
.ifdef E1M1
    sta seg_texoff
    and #$70
    beq @static_blocker
    .repeat 4
    lsr
    .endrepeat
    tax
    dex
    lda DOOR_PASSABLE,x
    bne @next
@static_blocker:
.endif
    jsr collision_seg
    bcs @blocked
@next:
    inc ss_idx
    bne :+
    inc ss_idx_hi
:   dec ss_n
    bne @line
    lda move_pass
    bne @clear
    jsr find_subsector      ; candidate leaf can expose adjacent blockers
    cpx move_leaf
    beq @clear
    stx move_leaf
    inc move_pass
    jmp move_blocked_scan_leaf
@clear:
    clc
    rts
@blocked:
    sec
    rts

collision_seg:
    ldy #0
    jsr fetch_vertex
    lda wx
    sta move_x1
    lda wx+1
    sta move_x1+1
    lda wy
    sta move_y1
    lda wy+1
    sta move_y1+1
    ldy #2
    jsr fetch_vertex

    ; Reject lines whose radius-expanded segment box does not contain P.
    lda px
    sta mul_a
    lda px+1
    sta mul_a+1
    lda move_x1
    sta mul_b
    lda move_x1+1
    sta mul_b+1
    lda wx
    sta rt_acc
    lda wx+1
    sta rt_acc+1
    jsr axis_near
    bcs :+
    clc
    rts
:
    lda py
    sta mul_a
    lda py+1
    sta mul_a+1
    lda move_y1
    sta mul_b
    lda move_y1+1
    sta mul_b+1
    lda wy
    sta rt_acc
    lda wy+1
    sta rt_acc+1
    jsr axis_near
    bcs :+
    clc
    rts
:

    ; seg delta in dx1/dy1, then cross = segdy*pointdx - segdx*pointdy.
    lda wx
    sec
    sbc move_x1
    sta dx1
    lda wx+1
    sbc move_x1+1
    sta dx1+1
    lda wy
    sec
    sbc move_y1
    sta dy1
    lda wy+1
    sbc move_y1+1
    sta dy1+1

    lda dy1
    sta mul_a
    lda dy1+1
    sta mul_a+1
    lda px
    sec
    sbc move_x1
    sta mul_b
    lda px+1
    sbc move_x1+1
    sta mul_b+1
    jsr mul16s
    ldx #3
@save_cross:
    lda mul_r,x
    sta move_cross,x
    dex
    bpl @save_cross
    lda dx1
    sta mul_a
    lda dx1+1
    sta mul_a+1
    lda py
    sec
    sbc move_y1
    sta mul_b
    lda py+1
    sbc move_y1+1
    sta mul_b+1
    jsr mul16s
    lda move_cross
    sec
    sbc mul_r
    sta move_cross
    lda move_cross+1
    sbc mul_r+1
    sta move_cross+1
    lda move_cross+2
    sbc mul_r+2
    sta move_cross+2
    lda move_cross+3
    sbc mul_r+3
    sta move_cross+3
    bmi :+
    sec                  ; on/back of the directed boundary
    rts
:

    ; Magnitude of the negative cross product.
    sec
    lda #0
    sbc move_cross
    sta move_cross
    lda #0
    sbc move_cross+1
    sta move_cross+1
    lda #0
    sbc move_cross+2
    sta move_cross+2
    lda #0
    sbc move_cross+3
    sta move_cross+3

    ; max + min/2 approximates Euclidean length within about 12%, avoiding
    ; the sqrt(2) over-expansion of an L1 threshold on diagonal walls.
    lda dx1
    sta rt_acc
    lda dx1+1
    sta rt_acc+1
    bpl :+
    jsr neg_rt_acc
:   lda dy1
    sta tptr
    lda dy1+1
    sta tptr+1
    bpl :+
    jsr neg_tptr
:   lda rt_acc+1
    cmp tptr+1
    bcc @swap_lengths
    bne @length_ordered
    lda rt_acc
    cmp tptr
    bcs @length_ordered
@swap_lengths:
    lda rt_acc
    pha
    lda tptr
    sta rt_acc
    pla
    sta tptr
    lda rt_acc+1
    pha
    lda tptr+1
    sta rt_acc+1
    pla
    sta tptr+1
@length_ordered:
    lsr tptr+1
    ror tptr
    lda rt_acc
    clc
    adc tptr
    sta mul_a
    lda rt_acc+1
    adc tptr+1
    sta mul_a+1
    lda move_radius
    sta mul_b
    lda move_radius+1
    sta mul_b+1
    jsr mul16u
    ldx #3
@cmp_threshold:
    lda move_cross,x
    cmp mul_r,x
    bcc @hit
    bne @clear
    dex
    bpl @cmp_threshold
@clear:
    clc
    rts
@hit:
    sec
    rts

; Candidate mul_a, endpoints mul_b/rt_acc. C set when inside expanded range.
axis_near:
    lda mul_b+1
    cmp rt_acc+1
    bcc @ordered
    bne @swap
    lda mul_b
    cmp rt_acc
    bcc @ordered
@swap:
    lda mul_b
    pha
    lda rt_acc
    sta mul_b
    pla
    sta rt_acc
    lda mul_b+1
    pha
    lda rt_acc+1
    sta mul_b+1
    pla
    sta rt_acc+1
@ordered:
    lda mul_b
    sec
    sbc move_radius
    sta tptr
    lda mul_b+1
    sbc move_radius+1
    sta tptr+1
    bcs :+
    lda #0
    sta tptr
    sta tptr+1
:   lda mul_a+1
    cmp tptr+1
    bcc @outside
    bne :+
    lda mul_a
    cmp tptr
    bcc @outside
:   lda rt_acc
    clc
    adc move_radius
    sta tptr
    lda rt_acc+1
    adc move_radius+1
    sta tptr+1
    bcc :+
    lda #$FF
    sta tptr
    sta tptr+1
:   lda mul_a+1
    cmp tptr+1
    bcc @inside
    bne @outside
    lda mul_a
    cmp tptr
    bcc @inside
    beq @inside
@outside:
    clc
    rts
@inside:
    sec
    rts

neg_rt_acc:
    sec
    lda #0
    sbc rt_acc
    sta rt_acc
    lda #0
    sbc rt_acc+1
    sta rt_acc+1
    rts

neg_tptr:
    sec
    lda #0
    sbc tptr
    sta tptr
    lda #0
    sbc tptr+1
    sta tptr+1
    rts

.segment "CODE"

half_view:                  ; rt_dx/rt_dy = (vcos, vsin) >> 1 signed
    lda vcos
    sta rt_dx
    lda vcos+1
    sta rt_dx+1
    cmp #$80
    ror rt_dx+1
    ror rt_dx
    lda vsin
    sta rt_dy
    lda vsin+1
    sta rt_dy+1
    cmp #$80
    ror rt_dy+1
    ror rt_dy
    rts

; camera-relative deltas of (wx,wy) -> rt_dx/rt_dy
sub_cam:
    lda wx
    sec
    sbc px
    sta rt_dx
    lda wx+1
    sbc px+1
    sta rt_dx+1
    lda wy
    sec
    sbc py
    sta rt_dy
    lda wy+1
    sbc py+1
    sta rt_dy+1
    rts

; ttz = (rt_dx*vcos + rt_dy*vsin) >> 8   (depth only — cheap early rejects)
zdot:
    lda rt_dx
    sta mul_a
    lda rt_dx+1
    sta mul_a+1
    lda vcos
    sta mul_b
    lda vcos+1
    sta mul_b+1
    jsr mul16s9
    lda mul_r+1
    sta rt_acc
    lda mul_r+2
    sta rt_acc+1
    lda rt_dy
    sta mul_a
    lda rt_dy+1
    sta mul_a+1
    lda vsin
    sta mul_b
    lda vsin+1
    sta mul_b+1
    jsr mul16s9
    lda rt_acc
    clc
    adc mul_r+1
    sta ttz
    lda rt_acc+1
    adc mul_r+2
    sta ttz+1
    rts

; ttx = (rt_dx*vsin - rt_dy*vcos) >> 8
xdot:
    lda rt_dx
    sta mul_a
    lda rt_dx+1
    sta mul_a+1
    lda vsin
    sta mul_b
    lda vsin+1
    sta mul_b+1
    jsr mul16s9
    lda mul_r+1
    sta rt_acc
    lda mul_r+2
    sta rt_acc+1
    lda rt_dy
    sta mul_a
    lda rt_dy+1
    sta mul_a+1
    lda vcos
    sta mul_b
    lda vcos+1
    sta mul_b+1
    jsr mul16s9
    lda rt_acc
    sec
    sbc mul_r+1
    sta ttx
    lda rt_acc+1
    sbc mul_r+2
    sta ttx+1
    rts

; rzh = 524288/z.  The table covers 0..1023 world units; for 1024..2047,
; look up z/2 and halve the result instead of freezing distant perspective.
rzh_lookup:
    ldx ttz
    lda shr4_tbl,x
    ldx ttz+1
    ora shl4_tbl,x
    sta tptr
    lda shr4_tbl,x
    sta tptr+1
    lda #0
    sta vtmp
@rzh_norm:
    lda tptr+1
    cmp #4
    bcc :+
    lsr tptr+1
    ror tptr
    inc vtmp
    bne @rzh_norm
:   lda tptr
    clc
    adc #<recipf_lo
    sta tptr
    lda tptr+1
    adc #>recipf_lo
    sta tptr+1
    ldy #0
    lda (tptr),y
    pha
    lda tptr+1
    clc
    adc #4
    sta tptr+1
    lda (tptr),y
    tax
    pla
    ldy vtmp
    beq :+
@rzh_down:
    stx tptr+1
    lsr tptr+1
    ror
    ldx tptr+1
    dey
    bne @rzh_down
:
    rts

; Exact rare-path fraction: A = min(255, ((near-zBehind) << 8) / dz).
; The reciprocal projection table intentionally clamps z<16 and cannot be
; reused here now that wall geometry clips at four units.
clip_frac:
    lda #0
    sta tclip
    ldx #8
@bit:
    asl mul_a
    rol mul_a+1
    asl tclip
    lda mul_a+1
    cmp rt_acc+1
    bcc @next
    bne @subtract
    lda mul_a
    cmp rt_acc
    bcc @next
@subtract:
    lda mul_a
    sec
    sbc rt_acc
    sta mul_a
    lda mul_a+1
    sbc rt_acc+1
    sta mul_a+1
    inc tclip
@next:
    dex
    bne @bit
    lda tclip
    rts

shift3_cx:              ; hi16(mul_r) >> 3 signed -> A=lo X=hi
    .repeat 3
    lda mul_r+3
    cmp #$80
    ror mul_r+3
    ror mul_r+2
    .endrepeat
    lda mul_r+2
    ldx mul_r+3
    rts

mul_h_rzh:              ; A = h (SIGNED) -> A/X = (h * rzh1) >> 8, signed
    ora #0
    beq mh_zero
    sta MMC5_MULT_A
    sta mul_a
    lda rzh1
    sta MMC5_MULT_B
    ldx MMC5_MULT_B     ; hi(h_u * rzh1_lo)
    lda rzh1+1
    sta MMC5_MULT_B
    txa
    clc
    adc MMC5_MULT_A     ; lo = hi(h_u*lo) + lo(h_u*hi)
    ldx MMC5_MULT_B     ; hi = hi(h_u*hi)
    bcc :+
    inx
:   bit mul_a
    bpl @mhr_done
    sec
    sbc rzh1
    sta mul_r+1
    txa
    sbc rzh1+1
    tax
    lda mul_r+1
@mhr_done:
    rts

mul_h_step:             ; A = h (SIGNED) -> A/X = (h * rzstep) >> 8, signed
    ora #0
    beq mh_zero
    sta MMC5_MULT_A
    sta mul_a
    lda rzstep
    ora rzstep+1
    beq mh_zero
    lda rzstep
    sta MMC5_MULT_B
    ldx MMC5_MULT_B     ; hi(h_u * rzstep_lo)
    lda rzstep+1
    sta MMC5_MULT_B
    txa
    clc
    adc MMC5_MULT_A     ; lo = hi(h_u*lo) + lo(h_u*hi)
    ldx MMC5_MULT_B     ; hi = hi(h_u*hi)
    bcc :+
    inx
:   bit mul_a
    bpl @mhs_hpos
    sec
    sbc rzstep
    sta mul_r+1
    txa
    sbc rzstep+1
    tax
    lda mul_r+1
@mhs_hpos:
    bit rzstep+1
    bpl @mhs_done
    sta mul_r+1
    txa
    sec
    sbc mul_a
    tax
    lda mul_r+1
@mhs_done:
    rts
mh_zero:
    lda #0
    tax
    rts

.ifdef E1M1

; Sprite scratch aliases are only live while no wall is being processed.
spr_class  = cx1
spr_entry  = cx1+1
spr_cell_x = cx2
spr_cell_y = cx2+1
spr_tmp    = ulen
spr_toprow = tclip

shot_damage:
    .byte 5, 10, 15

; A = high byte of a four-page OAM set. Each page is initialized with one
; generated weapon frame; unused weapon-envelope and world slots stay hidden.
; Lives in HUDCODE (called only at boot from main.s) to keep CODE roomy.
.segment "HUDCODE"
init_oam_set:
    sta spr_oam_ptr+1
    lda #0
    sta spr_oam_ptr
    sta spr_class
@frame:
    lda #$FF
    ldy #0
@hide:
    sta (spr_oam_ptr),y
    iny
    bne @hide

    ldx spr_class
    lda weapon_frame_first,x
    sta tptr
    lda #0
    sta tptr+1
    asl tptr
    rol tptr+1
    asl tptr
    rol tptr+1
    lda tptr
    clc
    adc #<weapon_oam
    sta tptr
    lda tptr+1
    adc #>weapon_oam
    sta tptr+1
    lda weapon_frame_count,x
    asl
    asl
    sta spr_cells_left
    ldy #0
@copy:
    lda (tptr),y
    sta (spr_oam_ptr),y
    iny
    dec spr_cells_left
    bne @copy
    inc spr_oam_ptr+1
    inc spr_class
    lda spr_class
    cmp #<WEAPON_FRAME_COUNT
    bne @frame
    rts

; Collect pickups after movement so gameplay state and the following render
; pass observe the same camera position. Distances are s11.4: a 16-unit radius
; has squared radius 65536, represented by carry from the 16-bit square sum.
; Lives in HUDCODE ($8000-$9FFF); thing_* tables live in LUT01 ($A000-$BFFF).
collect_pickups:
    lda pickup_valid
    beq @scan_pickups
    lda px
    cmp pickup_last_x
    bne @scan_pickups
    lda px+1
    cmp pickup_last_x+1
    bne @scan_pickups
    lda py
    cmp pickup_last_y
    bne @scan_pickups
    lda py+1
    cmp pickup_last_y+1
    bne @scan_pickups
    rts
@scan_pickups:
    lda #1
    sta pickup_valid
    lda px
    sta pickup_last_x
    lda px+1
    sta pickup_last_x+1
    lda py
    sta pickup_last_y
    lda py+1
    sta pickup_last_y+1
    ldx #0
@thing:
    cpx #<MAP_THING_COUNT
    bcc :+
    rts
:
    stx spr_thing
    jsr thing_is_active
    bne :+
    jmp @next
:
    ldy spr_thing
    lda thing_kind,y
    cmp #3
    bcc :+
    cmp #5
    bcs :+
    jmp @next
:
    cmp #13
    bcc :+
    jmp @next
:

    lda thing_x_lo,y
    sec
    sbc px
    sta rt_dx
    lda thing_x_hi,y
    sbc px+1
    sta rt_dx+1
    bpl @xabs
    lda #0
    sec
    sbc rt_dx
    sta rt_dx
    lda #0
    sbc rt_dx+1
    sta rt_dx+1
@xabs:
    lda rt_dx+1
    beq :+
    jmp @next
:
    lda rt_dx
    sta spr_cell_x

    lda thing_y_lo,y
    sec
    sbc py
    sta rt_dy
    lda thing_y_hi,y
    sbc py+1
    sta rt_dy+1
    bpl @yabs
    lda #0
    sec
    sbc rt_dy
    sta rt_dy
    lda #0
    sbc rt_dy+1
    sta rt_dy+1
@yabs:
    lda rt_dy+1
    beq :+
    jmp @next
:
    lda rt_dy
    sta spr_cell_y

    lda spr_cell_x
    sta MMC5_MULT_A
    sta MMC5_MULT_B
    lda MMC5_MULT_A
    sta rt_acc
    lda MMC5_MULT_B
    sta rt_acc+1
    lda spr_cell_y
    sta MMC5_MULT_A
    sta MMC5_MULT_B
    lda MMC5_MULT_A
    clc
    adc rt_acc
    lda MMC5_MULT_B
    adc rt_acc+1
    bcc :+
    jmp @next
:

    ldy spr_thing
    lda thing_kind,y
    bne :+
    jmp @health
:
    cmp #1
    bne :+
    jmp @bonus_armor
:
    cmp #2
    beq @blue_armor_pickup
    cmp #5
    beq @stimpack
    cmp #6
    beq @medikit
    cmp #7
    beq @green_armor
    cmp #8
    beq @clip
    cmp #9
    beq @bullet_box
    cmp #10
    beq @shells
    cmp #11
    beq @shell_box
    jmp @shotgun
@blue_armor_pickup:
    ; ARM2 is left in the world when it cannot improve armor.
    lda PL_ARMOR
    cmp #200
    bcc :+
    jmp @next
:
    lda #200
    sta PL_ARMOR
    lda #2
    sta PL_ARMOR_TYPE
    jmp @consume
@stimpack:
    lda PL_HEALTH
    cmp #100
    bcc :+
    jmp @next
:
    lda #10
    bne @add_health
@medikit:
    lda PL_HEALTH
    cmp #100
    bcc :+
    jmp @next
:
    lda #25
@add_health:
    clc
    adc PL_HEALTH
    bcc :+
    lda #100
:   cmp #101
    bcc :+
    lda #100
:   sta PL_HEALTH
    jmp @consume
@green_armor:
    lda PL_ARMOR
    cmp #100
    bcc :+
    jmp @next
:
    lda #100
    sta PL_ARMOR
    lda #1
    sta PL_ARMOR_TYPE
    bne @consume
@clip:
    lda #10
    bne @add_ammo
@bullet_box:
    lda #50
    bne @add_ammo
@shells:
    lda #8
    bne @add_ammo
@shell_box:
    lda #20
@add_ammo:
    ldx PL_AMMO
    cpx #200
    bcc :+
    jmp @next
:
    clc
    adc PL_AMMO
    bcc :+
    lda #200
:   cmp #201
    bcc :+
    lda #200
:   sta PL_AMMO
    jmp @consume
@shotgun:
    ; Shotgun pickup: grant Shotgun, auto-equip, and add 20 shells/ammo.
    lda PL_WEAPONS_OWNED
    and #$02
    bne @shell_box          ; already owned: act as ammo pickup
    lda PL_WEAPONS_OWNED
    ora #$02
    sta PL_WEAPONS_OWNED
    lda #1
    sta PL_CUR_WEAPON
    lda PL_AMMO
    clc
    adc #20
    bcc :+
    lda #200
:   cmp #201
    bcc :+
    lda #200
:   sta PL_AMMO
    jmp @consume
@health:
    lda PL_HEALTH
    cmp #200
    bcc :+
    jmp @next
:
    inc PL_HEALTH
    bne @consume
@bonus_armor:
    lda PL_ARMOR
    cmp #200
    bcc :+
    jmp @next
:
    inc PL_ARMOR
    lda PL_ARMOR_TYPE
    bne @consume
    lda #1
    sta PL_ARMOR_TYPE
@consume:
    lda spr_thing
    and #7
    tax
    lda pickup_bits,x
    eor #$FF
    sta spr_tmp
    lda spr_thing
    lsr
    lsr
    lsr
    tay
    lda THING_ACTIVE,y
    and spr_tmp
    sta THING_ACTIVE,y
    lda #1
    sta HUD_DIRTY
    inc PICKUP_COUNT
    lda #1
    sta PICKUP_SOUND_PENDING
@next:
    ldx spr_thing
    inx
    beq @done
    jmp @thing
@done:
    rts

.segment "FIXED"
thing_is_active:
    lda spr_thing
    lsr
    lsr
    lsr
    tay
    lda THING_ACTIVE,y
    sta spr_tmp
    lda spr_thing
    and #7
    tay
    lda pickup_bits,y
    and spr_tmp
    rts

pickup_bits:
    .byte $01, $02, $04, $08, $10, $20, $40, $80

; Returns Z=1 (beq) if A is a monster kind (4=Zombieman, 13=Imp, 14=Shotgun Guy).
is_monster_kind:
    cmp #4
    beq @yes
    cmp #13
    beq @yes
    cmp #14
@yes:
    rts

; Authentic Doom Shotgun Guy drop: grant Shotgun (auto-equip if new) + 4 shells.
shotgun_guy_drop:
    lda PL_WEAPONS_OWNED
    and #$02
    bne @add4
    lda PL_WEAPONS_OWNED
    ora #$02
    sta PL_WEAPONS_OWNED
    lda #1
    sta PL_CUR_WEAPON
@add4:
    lda PL_AMMO
    clc
    adc #4
    bcc :+
    lda #200
:   cmp #201
    bcc :+
    lda #200
:   sta PL_AMMO
    lda #1
    sta HUD_DIRTY
    sta PICKUP_SOUND_PENDING
    rts

; Expiration is simulation state, not visibility state. Scan every render so
; offscreen death animations cannot wrap their byte-sized ages and replay.
.segment "CODE"
expire_explosions:
    ldx #<MAP_THING_COUNT
    beq @done
    dex
@thing:
    ; Fast-path: live barrels/monsters have THING_HEALTH != 0, and non-combat
    ; pickups have kind != 3/4/13. Checking health first skips live actors in 6 cyc.
    lda THING_HEALTH,x
    bne @next
    lda thing_kind,x
    cmp #3
    beq @dead_kind
    jsr is_monster_kind
    bne @next
@dead_kind:
    sta spr_frame
    stx spr_thing
    jsr thing_is_active
    beq @next_x
    ldy #60
    lda spr_frame
    jsr is_monster_kind
    bne :+
    ldy #96
:   sty spr_tmp
    ldx spr_thing
    lda rf_t0
    sec
    sbc THING_DEATH_AT,x
    cmp spr_tmp
    bcc @next
    txa
    and #7
    tay
    lda pickup_bits,y
    eor #$FF
    sta spr_tmp
    txa
    lsr
    lsr
    lsr
    tay
    lda THING_ACTIVE,y
    and spr_tmp
    sta THING_ACTIVE,y
@next_x:
    ldx spr_thing
@next:
    dex
    bpl @thing
@done:
    rts

; Prepare all four pages in the OAM set paired with the back compose buffer.
; The weapon owns 0..WEAPON_SLOT_CAP-1; world records mirror across pages.
; Only the Y byte (+0 of each 4-byte OAM slot) needs $FF to hide a sprite;
; all 4 pages stay identical because emit_world_cell writes all 4 together.
sprite_frame_begin:
    lda #0
    sta spr_oam_ptr
    ldx rf_back
    lda BUFA_OAM_SET,x
    sta spr_oam_ptr+1
    ; Re-stamp weapon slots 0..19 in this OAM set if PL_CUR_WEAPON changed!
    sec
    sbc #>OAMA              ; 0 (OAMA), 4 (OAMB), 8 (OAMC)
    lsr
    lsr                     ; 0, 1, 2
    tax
    lda OAM_WEAPON_LOADED,x
    cmp PL_CUR_WEAPON
    beq @wep_ok
    lda PL_CUR_WEAPON
    sta OAM_WEAPON_LOADED,x
    lda prg8000_sh
    pha
    lda #HUD_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr stamp_weapon_oam_impl
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
@wep_ok:
    ldx #<WEAPON_FRAME_COUNT
@frame:
    lda #$FF
    ldy #<(WEAPON_SLOT_CAP * 4)
@hide:
    sta (spr_oam_ptr),y
    iny
    iny
    iny
    iny
    bne @hide
    inc spr_oam_ptr+1
    dex
    bne @frame
    lda spr_oam_ptr+1
    sec
    sbc #<WEAPON_FRAME_COUNT
    sta spr_oam_ptr+1
    lda #<(WEAPON_SLOT_CAP * 4)
    sta spr_oam_off

    ; Unrolled 4x copy of weapon scanline envelope (160 bytes = 40 iters).
    ldx #0
@counts:
    lda weapon_scan_count,x
    sta spr_scan_count,x
    lda weapon_scan_count+40,x
    sta spr_scan_count+40,x
    lda weapon_scan_count+80,x
    sta spr_scan_count+80,x
    lda weapon_scan_count+120,x
    sta spr_scan_count+120,x
    inx
    cpx #40
    bne @counts
    rts

; Called by the near-to-far BSP walk after leaf culling, before the leaf's
; walls narrow ceil_clip/floor_clip. Existing clips therefore represent only
; geometry in front of these things.
draw_subsector_things:       ; X = subsector
    stx spr_current_ss
    lda FB_ACTIVE
    ora FB_ACTIVE+1
    ora FB_ACTIVE+2
    ora FB_ACTIVE+3
    beq @no_fb
    jsr draw_subsector_fireballs
    ldx spr_current_ss
@no_fb:
    lda ss_thing_count,x
    beq @monsters_only
    sta spr_things_left
    lda ss_thing_first,x
    sta spr_thing
    lda ss_sector,x
    tax
.ifdef E1M1
    lda SECTOR_FLOOR_RT,x
.else
    lda sec_floor,x
.endif
    sta spr_floor
    lda #$FF
    sta spr_monster
@thing:
    ldy spr_thing
    lda thing_kind,y
    jsr is_monster_kind
    beq @static_next
    jsr project_world_thing
@static_next:
    inc spr_thing
    dec spr_things_left
    bne @thing
    ; Floor already loaded for this subsector; scan active monsters fast
    ldx #<MONSTER_COUNT
    beq @done
    dex
@m_loaded:
    lda MONSTER_SS,x
    cmp spr_current_ss
    beq @m_hit_loaded
    dex
    bpl @m_loaded
@done:
    rts
@m_hit_loaded:
    stx spr_monster
    lda monster_thing_idx,x
    sta spr_thing
    jsr project_world_thing
    ldx spr_monster
    dex
    bpl @m_loaded
    rts

@monsters_only:
    ; Fast scan when subsector has 0 static things (avoids sector/floor lookup on miss)
    ldx #<MONSTER_COUNT
    beq @done
    dex
@m_scan:
    lda MONSTER_SS,x
    cmp spr_current_ss
    beq @m_hit
    dex
    bpl @m_scan
    rts
@m_hit:
    stx spr_monster
    ldy spr_current_ss
    lda ss_sector,y
    tay
.ifdef E1M1
    lda SECTOR_FLOOR_RT,y
.else
    lda sec_floor,y
.endif
    sta spr_floor
    lda monster_thing_idx,x
    sta spr_thing
    jsr project_world_thing
    ldx spr_monster
    dex
    bpl @m_loaded
    rts

project_world_thing:
    jsr thing_is_active
    bne :+
    rts
:
    ldy spr_thing
    lda thing_kind,y
    jsr is_monster_kind
    bne @static_position
@monster_position:
    ldx spr_monster
    lda MONSTER_X_LO,x
    sta wx
    lda MONSTER_X_HI,x
    sta wx+1
    lda MONSTER_Y_LO,x
    sta wy
    lda MONSTER_Y_HI,x
    sta wy+1
    jmp @position_ready
@static_position:
    lda thing_x_lo,y
    sta wx
    lda thing_x_hi,y
    sta wx+1
    lda thing_y_lo,y
    sta wy
    lda thing_y_hi,y
    sta wy+1
@position_ready:
    jsr sub_cam
    jsr zdot
    lda ttz+1
    bpl :+
    rts
:
    cmp #>SPRITE_NEAR
    bcs :+
    rts
:
    bne @depth_ok
    lda ttz
    cmp #<SPRITE_NEAR
    bcs @depth_ok
    rts
@depth_ok:
    jsr xdot
    jsr rzh_lookup
    sta rzh1
    stx rzh1+1

    ; Screen center X = 128 + hi16(lateral * reciprocal depth).
    lda ttx
    sta mul_a
    lda ttx+1
    sta mul_a+1
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul16s16u
    lda mul_r+2
    clc
    adc #128
    sta spr_x
    lda mul_r+3
    adc #0
    beq :+
    rts
:
    lda spr_x
    and #$F8
    sta spr_x

    ; Project native thing height and choose its 8/16/32-pixel bake.
    ldy spr_thing
    lda thing_kind,y
    tax
    lda world_kind_world_h,x
    sta mul_a
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul8u16u
    .repeat 4
    lsr mul_r+2
    ror mul_r+1
    ror mul_r
    .endrepeat
    lda mul_r+1
    cmp #4
    bcs :+
    rts
:
    ldx #0
    cmp #12
    bcc @class_ready
    inx
    cmp #24
    bcc @class_ready
    inx
@class_ready:
    stx spr_class

    ; Floor baseline Y = horizon + (eye-floor) * reciprocal depth / 4096.
    lda eye_h
    sec
    sbc spr_floor
    sta mul_a
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul8s16u
    .repeat 4
    lda mul_r+3
    cmp #$80
    ror mul_r+3
    ror mul_r+2
    ror mul_r+1
    ror mul_r
    .endrepeat
    lda mul_r+1
    clc
    adc #80
    sta spr_y
    lda mul_r+2
    adc #0
    beq :+
    rts
:
    lda spr_y
    and #$F8
    sta spr_y

    ; Hitscan admission uses the BSP clip at the center column, independent
    ; of metasprite cell/OAM capacity. Dead barrels remain for BEXP rendering
    ; but can no longer become candidates.
    jsr consider_shot_candidate

    ldy spr_thing
    lda thing_kind,y
    cmp #3
    beq @barrel
    jsr is_monster_kind
    beq @zombie
    jmp @normal_sprite
@barrel:
    lda THING_HEALTH,y
    beq :+
    jmp @normal_sprite
:
    lda rf_t0
    sec
    sbc THING_DEATH_AT,y
    cmp #60
    bcc @explosion_frame
    lda spr_thing
    and #7
    tax
    lda pickup_bits,x
    eor #$FF
    sta spr_tmp
    lda spr_thing
    lsr
    lsr
    lsr
    tay
    lda THING_ACTIVE,y
    and spr_tmp
    sta THING_ACTIVE,y
    rts

@explosion_frame:
    ldx #0
    cmp #9
    bcc @explosion_entry
    inx
    cmp #17
    bcc @explosion_entry
    inx
    cmp #26
    bcc @explosion_entry
    inx
    cmp #43
    bcc @explosion_entry
    inx
@explosion_entry:
    txa
    asl                     ; frame * 2 + min(scale class, 1)
    ldx spr_class
    beq :+
    clc
    adc #1
:   tay
    lda #1
    sta spr_exploding
    lda #0
    sta spr_exp_emitted
    inc EXPLOSION_RENDER_COUNT
    lda barrel_exp_meta_first,y
    sta spr_entry
    lda barrel_exp_meta_count,y
    sta spr_cells_left
    bne @cell

@zombie:
    lda #0
    sta spr_exploding
    lda THING_HEALTH,y
    beq @zombie_dead
    ldx spr_monster
    lda rf_t0
    sec
    sbc MONSTER_LAST_ATTACK,x
    cmp #16
    bcs @zombie_walk
    ldx #2
    cmp #8
    bcc @zombie_frame_ready
    inx
    bne @zombie_frame_ready
@zombie_walk:
    lda rf_t0
    lsr
    lsr
    lsr
    and #1
    tax
    jmp @zombie_frame_ready
@zombie_dead:
    lda rf_t0
    sec
    sbc THING_DEATH_AT,y
    ldx #4
    cmp #16
    bcc @zombie_frame_ready
    inx
    cmp #40
    bcc @zombie_frame_ready
    inx
@zombie_frame_ready:
    stx spr_frame
    ldx #4
    jmp @world_metadata

    ; Metadata is ordered kind, animation frame, scale class.
@normal_sprite:
    lda #0
    sta spr_exploding
    ldy spr_thing
    lda thing_kind,y
    tax
    lda world_kind_frame_mask,x
    sta spr_tmp
    lda rf_t0
    lsr
    lsr
    lsr
    and spr_tmp
    sta spr_frame
@world_metadata:
    lda spr_frame
    sta spr_entry
    asl
    clc
    adc spr_entry          ; frame * 3
    adc spr_class
    adc world_kind_meta_base,x
    tay
    lda world_meta_first,y
    sta spr_entry
    lda world_meta_count,y
    sta spr_cells_left
@cell:
    jsr emit_world_cell
    inc spr_entry
    dec spr_cells_left
    bne @cell
    lda spr_exploding
    beq @out
    lda spr_exp_emitted
    beq @out
    jsr queue_explosion_sound
@out:
    rts

; Queue the report with the first composed BEXP frame, exactly once for this
; thing. The pusher publishes the flag with the matching OAM set.
queue_explosion_sound:
    lda spr_thing
    and #7
    tay
    lda pickup_bits,y
    sta spr_tmp
    lda spr_thing
    lsr
    lsr
    lsr
    tay
    lda THING_EXP_SOUND_SENT,y
    and spr_tmp
    bne @done
    lda THING_EXP_SOUND_SENT,y
    ora spr_tmp
    sta THING_EXP_SOUND_SENT,y
    ldx rf_back
    lda #1
    sta BUFA_EXPLOSION_SOUND,x
@done:
    rts

; Admit a live barrel or zombieman under the pistol's center ray when its class
; overlaps the center-column opening left by nearer BSP geometry.
consider_shot_candidate:
    lda SHOT_PENDING
    bne :+
    rts
:
    ldy spr_thing
    lda thing_kind,y
    cmp #3
    beq @shootable
    jsr is_monster_kind
    beq @shootable
    rts
@shootable:
    sta spr_frame
    lda THING_HEALTH,y
    bne :+
    jmp @out
:
    lda ttz+1
    cmp #$33
    bcc @range_ok
    bne @out
    lda ttz
    cmp #$34
    bcs @out
@range_ok:
    lda spr_frame
    jsr is_monster_kind
    beq @zombie_lateral
    lda ttx+1
    beq @lateral_positive
    cmp #$FF
    bne @out
    lda ttx
    cmp #$C0
    bcc @out
    bcs @clip_test
@lateral_positive:
    lda ttx
    cmp #$41
    bcs @out
    bcc @clip_test
@zombie_lateral:
    lda ttx+1
    beq @zombie_positive
    cmp #$FF
    bne @out
    lda ttx
    cmp #$80
    bcc @out
    bcs @clip_test
@zombie_positive:
    lda ttx
    cmp #$81
    bcs @out
@clip_test:
    lda spr_y
    lsr
    lsr
    lsr
    sta spr_tmp             ; projected floor baseline in tile rows
    cmp ceil_clip+16
    beq @out
    bcc @out
    ldx spr_class
    sec
    sbc shot_class_rows,x
    bcc @nearest
    cmp floor_clip+16
    bcs @out
@nearest:
    lda ttz+1
    cmp SHOT_BEST_HI
    bcc @select
    bne @out
    lda ttz
    cmp SHOT_BEST_LO
    bcs @out
@select:
    lda ttz
    sta SHOT_BEST_LO
    lda ttz+1
    sta SHOT_BEST_HI
    lda spr_thing
    sta SHOT_TARGET
@out:
    rts

shot_class_rows:
    .byte 1, 2, 4

; Apply one canonical pistol roll per latched shot to the selected actor.
; Once it dies, remaining shots in this renderer batch have no live target.
resolve_pending_shots:
    lda SHOT_PENDING
    beq shot_done
    lda SHOT_TARGET
    cmp #$FF
    beq @miss
    tay
@hit:
    inc HIT_COUNT
    jsr roll_shot_damage
    ldx SHOT_WEAPON_USED
    beq @dmg_ready
    asl                     ; Shotgun blast: 4x damage (20, 40, or 60)
    asl
@dmg_ready:
    cmp THING_HEALTH,y
    bcs shot_kill
    sta spr_tmp
    lda THING_HEALTH,y
    sec
    sbc spr_tmp
    sta THING_HEALTH,y
    dec SHOT_PENDING
    bne @hit
    beq shot_done
@miss:
    ; Doom rolls damage before tracing, so misses advance the sequence too.
    jsr roll_shot_damage
    dec SHOT_PENDING
    bne @miss
    beq shot_done
shot_kill:
    lda #0
    sta THING_HEALTH,y
    lda rf_t0
    sta THING_DEATH_AT,y
    lda thing_kind,y
    cmp #3
    bne :+
    inc BARREL_KILLS
    jmp shot_clear
:   inc ZOMBIE_KILLS
    cmp #14
    bne shot_clear
    jsr shotgun_guy_drop
shot_clear:
    lda #0
    sta SHOT_PENDING
shot_done:
    rts

roll_shot_damage:
@reroll:
    lda rng
    lsr
    bcc :+
    eor #$B8
:   sta rng
    and #3
    cmp #3
    beq @reroll
    tax
    lda shot_damage,x
    rts

emit_world_cell:
    lda spr_oam_off
    cmp #$FC               ; reserve the final record instead of wrapping
    bcc :+
    rts
:
    ldy spr_entry

    ; Signed grid offset plus projected origin, rejecting 8-bit overflow.
    lda spr_exploding
    beq :+
    lda barrel_exp_dx,y
    jmp @have_dx
:   lda world_sprite_dx,y
@have_dx:
    bmi @xneg
    clc
    adc spr_x
    bcc @xready
    rts
@xneg:
    clc
    adc spr_x
    bcs @xready
    rts
@xready:
    cmp #249
    bcc :+
    rts
:
    sta spr_cell_x

    lda spr_exploding
    beq :+
    lda barrel_exp_dy,y
    jmp @have_dy
:   lda world_sprite_dy,y
@have_dy:
    bmi @yneg
    clc
    adc spr_y
    bcc @yready
    rts
@yneg:
    clc
    adc spr_y
    bcs @yready
    rts
@yready:
    cmp #0                ; OAM Y=$FF is the hidden-sprite sentinel
    bne :+
    rts
:
    cmp #145              ; complete 16-pixel sprite must end in the view
    bcc :+
    rts
:
    sta spr_cell_y

    ; Both 8-pixel halves must fit the clip window at this screen column.
    lda spr_cell_x
    lsr
    lsr
    lsr
    tax
    lda spr_cell_y
    lsr
    lsr
    lsr
    sta spr_toprow
    cmp ceil_clip,x
    bcs :+
    rts
:
    clc
    adc #1
    cmp floor_clip,x
    bcc :+
    rts
:
    ; Enforce the hardware's eight-sprites-per-scanline limit in software.
    ldx spr_cell_y
    ldy #16
@test_line:
    lda spr_scan_count,x
    cmp #8
    bcs @out
    inx
    dey
    bne @test_line

    ldy spr_entry
    lda spr_exploding
    beq :+
    lda barrel_exp_tile,y
    jmp @have_tile
:   lda world_sprite_tile,y
@have_tile:
    sta spr_tmp
    lda spr_exploding
    beq :+
    lda barrel_exp_attr,y
    jmp @have_attr
:   lda world_sprite_attr,y
    ldx spr_thing
    ldy thing_kind,x
    cpy #14                 ; Shotgun Guy -> cool dark steel armor (palette 3)
    bne @have_attr
    ora #3
@have_attr:
    sta spr_toprow
    ldy spr_oam_off
    lda spr_cell_y
    sec
    sbc #1
    jsr write_oam_all
    iny
    lda spr_tmp
    jsr write_oam_all
    iny
    lda spr_toprow
    jsr write_oam_all
    iny
    lda spr_cell_x
    jsr write_oam_all
    iny
    sty spr_oam_off
    lda spr_exploding
    beq :+
    lda #1
    sta spr_exp_emitted
    inc EXPLOSION_OAM_COUNT
:

    ldx spr_cell_y
    ldy #16
@claim_line:
    inc spr_scan_count,x
    inx
    dey
    bne @claim_line
@out:
    rts

; Store one world-record byte at the same offset in every weapon-frame page.
write_oam_all:
    sta (spr_oam_ptr),y
    inc spr_oam_ptr+1
    sta (spr_oam_ptr),y
    inc spr_oam_ptr+1
    sta (spr_oam_ptr),y
    inc spr_oam_ptr+1
    sta (spr_oam_ptr),y
    pha
    lda spr_oam_ptr+1
    sec
    sbc #3
    sta spr_oam_ptr+1
    pla
    rts

.endif

; ---------------------------------------------------------------------------
; div_u: mtmp+2/3 = (uoz_acc << 16) / rzh1 — the exact perspective u at the
; interpolants' current position. Restoring division, 16 bits: the quotient
; fits because u < 256 texels guarantees uoz < rzh, and both interpolate
; linearly so the invariant holds at every column. ~420 cycles.
; Clobbers mtmp, A, X, Y.
; ---------------------------------------------------------------------------
div_u:
    lda uoz_acc
    sta mtmp            ; remainder = dividend high word (low word is 0)
    lda uoz_acc+1
    sta mtmp+1
.ifdef E1M1
    lda #$80            ; Option A only uses integer uacc+1; round to +0.5
    sta mtmp+2
    ldx #8
.else
    ldx #16
.endif
@dl:
    asl mtmp
    rol mtmp+1
    bcs @sub            ; 17-bit remainder: subtract unconditionally
    lda mtmp
    sec
    sbc rzh1
    tay
    lda mtmp+1
    sbc rzh1+1
    bcs @take
    bcc @q              ; carry already clear: quotient bit 0
@sub:
    lda mtmp
    sec
    sbc rzh1
    tay
    lda mtmp+1
    sbc rzh1+1
@take:
    sta mtmp+1
    sty mtmp
    sec                 ; quotient bit 1
@q:
.ifdef E1M1
    rol mtmp+3
.else
    rol mtmp+2
    rol mtmp+3
.endif
    dex
    bne @dl
    rts

; ---------------------------------------------------------------------------
; chunk_u: perspective-u anchor. Snaps uacc exact at the current column,
; then looks ahead 8 cols (or 4 cols on 5..8 tails under E1M1) so u is
; continuous piecewise-linear through exact points.
; ---------------------------------------------------------------------------
chunk_u:
    jsr div_u
    lda mtmp+2
    sta uacc
    lda mtmp+3
    sta uacc+1
    lda col_r
    sec
    sbc cur_col
    cmp #9
    bcs @chunk8
.ifdef E1M1
    cmp #5
    bcs @chunk4
    lda #4              ; 1..4 col tail: already snapped exact, finish affine
    sta persp_cnt
    rts
@chunk4:
    lda #0
    beq @chunk_go
@chunk8:
    lda #1
@chunk_go:
    sta vtmp            ; 0 = 4-col chunk (>>2), 1 = 8-col chunk (>>3)
.else
    rts                 ; tail: per-column exact until the seg ends
@chunk8:
.endif
    ; save interpolants, advance both copies by 4 or 8 columns
    lda rzh1
    pha
    lda rzh1+1
    pha
    lda uoz_acc
    pha
    lda uoz_acc+1
    pha
    lda rzstep
    sta ttx             ; ttx/ttz free here: 4x/8x step scratch
    lda rzstep+1
    sta ttx+1
    lda uoz_step
    sta ttz
    lda uoz_step+1
    sta ttz+1
    .repeat 2
    asl ttx
    rol ttx+1
    asl ttz
    rol ttz+1
    .endrepeat
.ifdef E1M1
    lda vtmp
    beq @no_shift3
.endif
    asl ttx
    rol ttx+1
    asl ttz
    rol ttz+1
@no_shift3:
    lda rzh1
    clc
    adc ttx
    sta rzh1
    lda rzh1+1
    adc ttx+1
    sta rzh1+1
    lda uoz_acc
    clc
    adc ttz
    sta uoz_acc
    lda uoz_acc+1
    adc ttz+1
    sta uoz_acc+1
    jsr div_u           ; mtmp+2/3 = u at the next anchor
    pla
    sta uoz_acc+1
    pla
    sta uoz_acc
    pla
    sta rzh1+1
    pla
    sta rzh1
    ; ustep = (u_next - uacc) >> (2 or 3), signed
    lda mtmp+2
    sec
    sbc uacc
    sta ustep
    lda mtmp+3
    sbc uacc+1
    sta ustep+1
    .repeat 2
    lda ustep+1
    cmp #$80
    ror ustep+1
    ror ustep
    .endrepeat
.ifdef E1M1
    lda vtmp
    beq @set_cnt4
.endif
    lda ustep+1
    cmp #$80
    ror ustep+1
    ror ustep
    lda #8
    sta persp_cnt
    rts
.ifdef E1M1
@set_cnt4:
    lda #4
    sta persp_cnt
    rts
.endif

; fetch_vertex: Y = record offset of a vertex index -> wx/wy. Full-map segs
; keep endpoint high bytes at offsets 10 and 11 to preserve all old fields.
fetch_vertex:
    lda (wall_ptr),y
    sta tptr
.ifdef FULL_E1M1
    cpy #0
    bne :+
    ldy #10
    bne @have_high_offset
:   ldy #11
@have_high_offset:
    lda (wall_ptr),y
    sta tptr+1
.else
    lda #0
    sta tptr+1
.endif
    asl tptr
    rol tptr+1
    asl tptr
    rol tptr+1          ; *4
    lda tptr
    clc
    adc #<map_verts
    sta tptr
    lda tptr+1
    adc #>map_verts
    sta tptr+1
.ifdef FULL_E1M1
    lda #MAP_GEOM_BANK
    sta MMC5_PRG_A000
.endif
    ldy #0
    lda (tptr),y
    sta wx
    iny
    lda (tptr),y
    sta wx+1
    iny
    lda (tptr),y
    sta wy
    iny
    lda (tptr),y
    sta wy+1
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    rts

.ifndef E1M1
; set slice-LUT base pointers for a texture slot in A; X selects which pair
; (0 = mid/upper -> sl_tp/sl_bp, 4 = lower -> sl_tp_l/sl_bp_l).
; (The palette ramp bit rides bit 7 of each slice_bank LUT byte.)
set_texptrs:
    and #$0F            ; high bit marks collision-blocking segs
    cpx #0
    bne @lower_slot
    sta sl_tex
    jmp @slot_done
@lower_slot:
    sta sl_tex_l
@slot_done:
    tay
    lda tex_max_class,y
    sta sl_mc,x
    lda tex_vperiod,y
    sta sl_vp,x
    lda tex_base_lo,y
    clc
    adc #<slice_tile
    sta sl_tp,x
    lda tex_base_hi,y
    adc #>slice_tile
    sta sl_tp+1,x
    lda tex_base_lo,y
    clc
    adc #<slice_bank
    sta sl_bp,x
    lda tex_base_hi,y
    adc #>slice_bank
    sta sl_bp+1,x
    rts
.endif

.ifndef E1M1
; ---------------------------------------------------------------------------
; vert_angle: A/X = vertex index high/low. Returns
; A = view angle of the vertex (BAM hi-byte) with C clear, or C set when the
; vertex is too close for a reliable atan. (Micro-map build only.)
; ---------------------------------------------------------------------------
vert_angle:
    sta vmask
    stx vtmp
    lda vstamp,x
    cmp vang_gen
    bne @compute
    lda vflags,x
    bmi @near
    lda vang,x
    clc
    rts
@near:
    sec
    rts
@compute:
    lda vang_gen
    sta vstamp,x
    ; rt_dx/rt_dy = vertex - camera (map_verts is 4-byte records)
    lda vmask
    sta tptr+1
    lda vtmp
    asl
    rol tptr+1
    asl
    rol tptr+1
    clc
    adc #<map_verts
    sta tptr
    lda tptr+1
    adc #>map_verts
    sta tptr+1
    ldy #0
    lda (tptr),y
    sec
    sbc px
    sta rt_dx
    iny
    lda (tptr),y
    sbc px+1
    sta rt_dx+1
    iny
    lda (tptr),y
    sec
    sbc py
    sta rt_dy
    iny
    lda (tptr),y
    sbc py+1
    sta rt_dy+1
    jsr atan2_hi
    bcs @toonear
    ldx vtmp
    sta vang,x
    lda #0
    sta vflags,x
    lda vang,x
    clc
    rts
@toonear:
    ldx vtmp
    lda #$80
    sta vflags,x
    sec
    rts

; seg_deltas: camera-relative deltas of both endpoints -> dx1/dy1 (v1),
; rt_dx/rt_dy (v2)
seg_deltas:
    ldy #0
    jsr fetch_vertex
    jsr sub_cam
    lda rt_dx
    sta dx1
    lda rt_dx+1
    sta dx1+1
    lda rt_dy
    sta dy1
    lda rt_dy+1
    sta dy1+1
    ldy #2
    jsr fetch_vertex
    jmp sub_cam
.else
; ---------------------------------------------------------------------------
; xform_vert: 128-entry WRAM direct-mapped cache for camera-space (tz, tx)
; plus frustum classification flags (XC_FLAGS). Replaces vert_angle/atan2_hi
; and seg_deltas in E1M1 builds.
; Input: Y = 0 (v1) or 2 (v2) offset into (wall_ptr).
; Output: X = cache slot (0..127).
; ---------------------------------------------------------------------------
xform_vert:
    lda (wall_ptr),y        ; v_lo
    tax
    and #$7F
    sta vtmp                ; slot = v_lo & 127
    txa
    and #$80
    sta vmask               ; top bit of v_lo
.ifdef FULL_E1M1
    cpy #0
    bne :+
    ldy #10
    bne @xv_hi
:   ldy #11
@xv_hi:
    lda (wall_ptr),y        ; v_hi (0..2)
    beq @xv_tag
    ldy #1
    sty FULL_HIGH_VERTEX_SEEN
    ora vmask
    sta vmask               ; unique 1-byte tag = (v_lo & $80) | v_hi
@xv_tag:
.endif
    ldx vtmp
    lda XC_STAMP,x
    cmp vang_gen
    bne @xc_miss
    lda XC_TAG,x
    cmp vmask
    bne @xc_miss
    rts                     ; CACHE HIT! (~24 cycles)
@xc_miss:
    ; Reconstruct v_hi = vmask & $7F, v_lo = (vmask & $80) | vtmp
    lda vmask
    and #$7F
    sta tptr+1
    lda vmask
    and #$80
    ora vtmp
    asl
    rol tptr+1
    asl
    rol tptr+1
    clc
    adc #<map_verts
    sta tptr
    lda tptr+1
    adc #>map_verts
    sta tptr+1
.ifdef FULL_E1M1
    lda #MAP_GEOM_BANK
    sta MMC5_PRG_A000
.endif
    ldy #0
    lda (tptr),y
    sec
    sbc px
    sta rt_dx
    iny
    lda (tptr),y
    sbc px+1
    sta rt_dx+1
    iny
    lda (tptr),y
    sec
    sbc py
    sta rt_dy
    iny
    lda (tptr),y
    sbc py+1
    sta rt_dy+1
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    jsr rot_cam             ; -> ttz, ttx (cardinal fast-path + fused MMC5 rot)
    ; Classify XC_FLAGS: bit 6 = in_front (tz >= WALL_NEAR),
    ; bit 5 = off_left, bit 4 = off_right (when tz >= 256),
    ; bit 3 = near256 (tz < 256, needs exact backface / possible near clip).
    lda #$08
    sta mtmp
    lda ttz
    sec
    sbc #<WALL_NEAR
    lda ttz+1
    sbc #>WALL_NEAR
    bmi @flags_done         ; tz < 64: flags = $08 (near256, not in_front)
    lda #$48
    sta mtmp                ; tz in 64..255: in_front | near256
    lda ttz+1               ; tz_hi in 0..127 here; >= 1 means tz >= 256
    beq @flags_done
    lda #$40
    sta mtmp                ; tz >= 256: in_front, NOT near256
    lda ttx+1
    bmi @chk_left
    ; ttx+1 >= 0, ttz+1 in 1..127: off_right if ttx+1 > ttz+1 + 1
    lda ttz+1
    clc
    adc #1
    cmp ttx+1
    bcs @flags_done
    lda #$50                ; in_front | off_right
    sta mtmp
    bne @flags_done
@chk_left:
    ; ttx+1 < 0, ttz+1 in 1..127: off_left if ttx+1 + ttz+1 + 1 < 0 (no overflow)
    sec
    lda ttx+1
    adc ttz+1
    bpl @flags_done
    lda #$60                ; in_front | off_left
    sta mtmp
@flags_done:
    ldx vtmp
    lda ttz
    sta XC_TZ_LO,x
    lda ttz+1
    sta XC_TZ_HI,x
    lda ttx
    sta XC_TX_LO,x
    lda ttx+1
    sta XC_TX_HI,x
    lda mtmp
    sta XC_FLAGS,x
    lda vmask
    sta XC_TAG,x
    lda vang_gen
    sta XC_STAMP,x
    rts

; ---------------------------------------------------------------------------
; proj_vert: lazily compute & cache (rzh, cx, frac) for an in-front vertex
; in slot X (0..127). Preserves X; clobbers A, Y, ttz, mul_*, vtmp, vmask.
; ---------------------------------------------------------------------------
proj_vert:
    lda XC_FLAGS,x
    bmi @pv_hit
    stx vmask
    lda XC_TZ_LO,x
    sta ttz
    lda XC_TZ_HI,x
    sta ttz+1
    jsr rzh_lookup          ; A=rzh_lo, X=rzh_hi (clobbers vtmp, not vmask)
    ldy vmask
    sta XC_RZH_LO,y
    sta mul_b
    txa
    sta XC_RZH_HI,y
    sta mul_b+1
    lda XC_TX_LO,y
    sta mul_a
    lda XC_TX_HI,y
    sta mul_a+1
    jsr mul16s16u
    ldx vmask
    lda mul_r+2
    and #7
    sta XC_FRAC,x
    jsr shift3_cx           ; A=lo, X=hi
    ldy vmask
    clc
    adc #16
    sta XC_CX_LO,y
    txa
    adc #0
    sta XC_CX_HI,y
    lda XC_FLAGS,y
    ora #$80
    sta XC_FLAGS,y
    ldx vmask
@pv_hit:
    rts
.endif

; ---------------------------------------------------------------------------
; do_seg: rasterize one seg from (wall_ptr). Record layout (10 bytes):
; v1/v2 + V phases, ulen, u0, tex|blocking, tex_low, front, back
;
; Angle gate (Doom's R_AddLine): cached per-vertex angles decide backface /
; off-frustum / fully-occluded before any transform math. Only segs that
; survive (or whose angles are unreliable) touch the multiplier.
; ---------------------------------------------------------------------------
do_seg:
.ifdef E1M1
    ; Unified camera-space vertex transform + lazy projection pipeline:
    ; replaces vert_angle/atan2_hi, seg_deltas, and duplicate per-seg projection.
    ldy #0
    jsr xform_vert
    stx seg_a1              ; v1 cache slot (0..127)
    ldy #2
    lda (wall_ptr),y
    and #$7F
    cmp seg_a1
    bne :+
    jmp do_seg_same_slot    ; rare (1/816 segs): v1 and v2 share a cache slot
:   jsr xform_vert
    stx seg_a2              ; v2 cache slot (0..127)
    ldy seg_a1
    lda XC_FLAGS,y
    ora XC_FLAGS,x
    sta mtmp                ; combined flags (bit 6: any in_front, bit 3: any near256)
    and #$40
    bne :+
    rts                     ; BOTH behind WALL_NEAR -> reject
:   lda XC_FLAGS,y
    and XC_FLAGS,x
    and #$30
    beq :+
    rts                     ; BOTH off_left OR BOTH off_right -> reject
:   lda mtmp
    and #$08
    beq @unclipped_fast
    jmp @near256_path
@unclipped_fast:
    ; Instant opposite-sign camera-space backface reject (14 cyc vs 900 cyc proj):
    ; If tx1 >= 0 (right of center) and tx2 < 0 (left of center), tx1*tz2 - tx2*tz1 > 0.
    lda XC_TX_HI,y          ; Y = seg_a1 (v1)
    bmi @uf_proj
    lda XC_TX_HI,x          ; X = seg_a2 (v2)
    bpl @uf_proj
    rts
@uf_proj:
    ; Fast path (>95% of surviving segs): both tz >= 256 (outside recipf clamp,
    ; no near clip needed). Lazily project via 128-entry WRAM cache.
    lda XC_FLAGS,x          ; X = seg_a2 (v2)
    bmi :+
    jsr proj_vert
:   ldx seg_a1
    lda XC_FLAGS,x
    bmi :+
    jsr proj_vert           ; X = seg_a1 (v1)
:   lda XC_CX_LO,x
    sta cx1
    lda XC_CX_HI,x
    sta cx1+1
    lda XC_FRAC,x
    sta frac1
    ldy seg_a2
    lda XC_CX_LO,y
    sta cx2
    lda XC_CX_HI,y
    sta cx2+1
    lda XC_FRAC,y
    sta frac2
    lda #0
    sta vtmp                ; 0 = unclipped (load_seg_rest + uacc/rzh deferred)
    jmp do_seg_check_proj

@near256_path:
    ; Rare path (either tz < 256): exact camera-space backface test
    ; tx1*tz2 - tx2*tz1 < 0 before any clipping or load_seg_rest.
    ldy seg_a1
    lda XC_TX_LO,y
    sta tx1
    sta mul_a
    lda XC_TX_HI,y
    sta tx1+1
    sta mul_a+1
    lda XC_TZ_LO,y
    sta tz1
    lda XC_TZ_HI,y
    sta tz1+1
    ldx seg_a2
    lda XC_TZ_LO,x
    sta tz2
    sta mul_b
    lda XC_TZ_HI,x
    sta tz2+1
    sta mul_b+1
    lda XC_TX_LO,x
    sta tx2
    lda XC_TX_HI,x
    sta tx2+1
    jsr mul16s
    lda mul_r
    sta rt_acc
    lda mul_r+1
    sta rt_acc+1
    lda mul_r+2
    pha
    lda mul_r+3
    pha
    lda tx2
    sta mul_a
    lda tx2+1
    sta mul_a+1
    lda tz1
    sta mul_b
    lda tz1+1
    sta mul_b+1
    jsr mul16s
    lda rt_acc
    sec
    sbc mul_r
    lda rt_acc+1
    sbc mul_r+1
    pla                     ; P1 byte 3 (PLA preserves carry)
    tax
    pla                     ; P1 byte 2
    sbc mul_r+2
    txa
    sbc mul_r+3
    bmi @near256_front
    rts                     ; back-facing -> reject!
@near256_front:
    ; Check if both endpoints are actually in front of WALL_NEAR (64..255)
    ldy seg_a1
    ldx seg_a2
    lda XC_FLAGS,y
    and XC_FLAGS,x
    and #$40
    beq :+
    jmp @unclipped_fast     ; both >= WALL_NEAR -> use cached projection!
:   ; Exactly one endpoint is behind WALL_NEAR: load seg metadata & clip
.ifdef FULL_E1M1
    jsr load_seg_rest
.endif
    ldy #4
    lda (wall_ptr),y
    sta ulen
    iny
    lda (wall_ptr),y
    and #$3F
    sta seg_texoff
    lda #0
    sta uacc
    sta uend
    lda seg_texoff
    sta uacc+1
    clc
    adc ulen
    sta uend+1
    ldy seg_a1
    lda XC_FLAGS,y
    and #$40
    bne :+
    jmp do_seg_e1_clip1
:   ; v2 behind WALL_NEAR: clip v2, reuse cached projection for v1!
    lda #<WALL_NEAR
    sec
    sbc tz2
    sta mul_a
    lda #>WALL_NEAR
    sbc tz2+1
    sta mul_a+1
    lda tz1
    sec
    sbc tz2
    sta rt_acc
    lda tz1+1
    sbc tz2+1
    sta rt_acc+1
    jsr clip_frac
    sta tclip
    lda tx1
    sec
    sbc tx2
    sta mul_a
    lda tx1+1
    sbc tx2+1
    sta mul_a+1
    lda tclip
    sta mul_b
    lda #0
    sta mul_b+1
    jsr mul16s8u
    lda tx2
    clc
    adc mul_r+1
    sta tx2
    lda tx2+1
    adc mul_r+2
    sta tx2+1
    lda ulen
    sta mul_a
    lda #0
    sta mul_a+1
    jsr mul16u
    lda uend
    sec
    sbc mul_r
    sta uend
    lda uend+1
    sbc mul_r+1
    sta uend+1
    ; Project v1 from cache, clipped v2 with rzh2 = $7FFF (recipf[WALL_NEAR>>4])
    ldx seg_a1
    jsr proj_vert
    lda XC_RZH_LO,x
    sta rzh1
    lda XC_RZH_HI,x
    sta rzh1+1
    lda XC_CX_LO,x
    sta cx1
    lda XC_CX_HI,x
    sta cx1+1
    lda XC_FRAC,x
    sta frac1
    lda #$FF
    sta rzh2
    sta mul_b
    lda #$7F
    sta rzh2+1
    sta mul_b+1
    lda tx2
    sta mul_a
    lda tx2+1
    sta mul_a+1
    jsr mul16s16u
    lda mul_r+2
    and #7
    sta frac2
    jsr shift3_cx
    clc
    adc #16
    sta cx2
    txa
    adc #0
    sta cx2+1
    lda #1
    sta vtmp                ; 1 = already clipped & loaded
    jmp do_seg_check_proj

do_seg_e1_clip1:
    ; v1 behind WALL_NEAR: clip v1, reuse cached projection for v2!
    lda #<WALL_NEAR
    sec
    sbc tz1
    sta mul_a
    lda #>WALL_NEAR
    sbc tz1+1
    sta mul_a+1
    lda tz2
    sec
    sbc tz1
    sta rt_acc
    lda tz2+1
    sbc tz1+1
    sta rt_acc+1
    jsr clip_frac
    sta tclip
    lda tx2
    sec
    sbc tx1
    sta mul_a
    lda tx2+1
    sbc tx1+1
    sta mul_a+1
    lda tclip
    sta mul_b
    lda #0
    sta mul_b+1
    jsr mul16s8u
    lda tx1
    clc
    adc mul_r+1
    sta tx1
    lda tx1+1
    adc mul_r+2
    sta tx1+1
    lda ulen
    sta mul_a
    lda #0
    sta mul_a+1
    jsr mul16u
    lda uacc
    clc
    adc mul_r
    sta uacc
    lda uacc+1
    adc mul_r+1
    sta uacc+1
    ; Project v2 from cache, clipped v1 with rzh1 = $7FFF
    ldx seg_a2
    jsr proj_vert
    lda XC_RZH_LO,x
    sta rzh2
    lda XC_RZH_HI,x
    sta rzh2+1
    lda XC_CX_LO,x
    sta cx2
    lda XC_CX_HI,x
    sta cx2+1
    lda XC_FRAC,x
    sta frac2
    lda #$FF
    sta rzh1
    sta mul_b
    lda #$7F
    sta rzh1+1
    sta mul_b+1
    lda tx1
    sta mul_a
    lda tx1+1
    sta mul_a+1
    jsr mul16s16u
    lda mul_r+2
    and #7
    sta frac1
    jsr shift3_cx
    clc
    adc #16
    sta cx1
    txa
    adc #0
    sta cx1+1
    lda #1
    sta vtmp                ; 1 = already clipped & loaded
    jmp do_seg_check_proj

.else
    ldy #0
    lda (wall_ptr),y
    tax
    lda #0
    jsr vert_angle
    bcs @gf
    sta seg_a1
    ldy #2
    lda (wall_ptr),y
    tax
    lda #0
    jsr vert_angle
    bcs @gf
    sta seg_a2
    lda seg_a1
    sec
    sbc seg_a2
    sta pf_span         ; angular span (mod 256); true front-facing < 128
    cmp #124
    bcc @pf_ord
    cmp #133
    bcc @gf
    cmp #252
    bcs @pf_swap
    rts                 ; certain backface
@gf:
    jmp @gate_full      ; angles unreliable -> exact path
@pf_swap:
    lda #0
    sec
    sbc pf_span
    sta pf_span
    ldx seg_a1
    lda seg_a2
    sta seg_a1
    stx seg_a2
@pf_ord:
    lda seg_a1
    sec
    sbc pang+1
    clc
    adc #PF_CLIP
    cmp #2*PF_CLIP+1
    bcc @pf_a1ok
    sec
    sbc #2*PF_CLIP
    sec
    sbc #4
    bcc @pf_a1cl
    cmp pf_span
    bcc @pf_a1cl
    rts                 ; entirely off the left / behind
@pf_a1cl:
    lda #2*PF_CLIP      ; clamp to the left frustum edge
@pf_a1ok:
    sta pf_c
    lda seg_a2
    sec
    sbc pang+1
    clc
    adc #PF_CLIP
    cmp #2*PF_CLIP+1
    bcc @pf_a2ok
    eor #$FF
    sec
    sbc #3              ; (255 - idx2) - 3 = (256 - idx2) - 4
    bcc @pf_a2cl
    cmp pf_span
    bcc @pf_a2cl
    rts                 ; entirely off the right
@pf_a2cl:
    lda #0              ; clamp to the right frustum edge
@pf_a2ok:
    tay
    lda angcol_tbl,y    ; right column + slack
    clc
    adc #2
    cmp #32
    bcc :+
    lda #31
:   sta pf_r
    ldy pf_c
    lda angcol_tbl,y    ; left column - slack
    sec
    sbc #2
    bcs :+
    lda #0
:   tax
    ldy pf_r
    jsr range_open
    bcc @pf_open        ; open column -> seg may be visible
    rts                 ; every reachable column already solid -> skip seg
@pf_open:
    lda pf_span
    cmp #5
    bcc @gate_full
    cmp #124
    bcs @gate_full
    jsr seg_deltas
    jmp @facing
@gate_full:
    jsr seg_deltas      ; rt_dx/rt_dy = v2 deltas from here on
    lda rt_dy
    sec
    sbc dy1
    sta mtmp            ; segdy
    lda rt_dy+1
    sbc dy1+1
    sta mtmp+1
    lda rt_dx
    sec
    sbc dx1
    sta mtmp+2          ; segdx
    lda rt_dx+1
    sbc dx1+1
    sta mtmp+3
    ora mtmp+2
    beq @gf_vert
    lda mtmp
    ora mtmp+1
    beq @gf_horiz
    lda mtmp
    sta mul_a
    lda mtmp+1
    sta mul_a+1
    lda dx1
    sta mul_b
    lda dx1+1
    sta mul_b+1
    jsr mul16s
    lda mul_r
    sta rt_acc
    lda mul_r+1
    sta rt_acc+1
    lda mul_r+2
    pha
    lda mul_r+3
    pha
    lda mtmp+2
    sta mul_a
    lda mtmp+3
    sta mul_a+1
    lda dy1
    sta mul_b
    lda dy1+1
    sta mul_b+1
    jsr mul16s
    lda rt_acc
    sec
    sbc mul_r
    lda rt_acc+1
    sbc mul_r+1
    pla
    tax
    pla
    sbc mul_r+2
    txa
    sbc mul_r+3
    bmi @facing
    rts
@gf_vert:
    lda mtmp
    ora mtmp+1
    beq @gf_rej
    lda dx1
    ora dx1+1
    beq @gf_rej
    lda mtmp+1
    eor dx1+1
    bmi @facing
@gf_rej:
    rts
@gf_horiz:
    lda dy1
    ora dy1+1
    beq @gf_rej
    lda mtmp+3
    eor dy1+1
    bpl @facing
    rts
@facing:
    lda rt_dx
    sta dx2
    lda rt_dx+1
    sta dx2+1
    lda rt_dy
    sta dy2
    lda rt_dy+1
    sta dy2+1
    jsr zdot
    lda ttz
    sta tz2
    lda ttz+1
    sta tz2+1
    lda dx1
    sta rt_dx
    lda dx1+1
    sta rt_dx+1
    lda dy1
    sta rt_dy
    lda dy1+1
    sta rt_dy+1
    jsr zdot
    lda ttz
    sta tz1
    lda ttz+1
    sta tz1+1
    lda tz1
    sec
    sbc #<WALL_NEAR
    lda tz1+1
    sbc #>WALL_NEAR
    bpl @infront
    lda tz2
    sec
    sbc #<WALL_NEAR
    lda tz2+1
    sbc #>WALL_NEAR
    bpl @infront
    rts
@infront:
    jsr xdot            ; v1 deltas still loaded
    lda ttx
    sta tx1
    lda ttx+1
    sta tx1+1
    lda dx2
    sta rt_dx
    lda dx2+1
    sta rt_dx+1
    lda dy2
    sta rt_dy
    lda dy2+1
    sta rt_dy+1
    jsr xdot
    lda ttx
    sta tx2
    lda ttx+1
    sta tx2+1
    ldy #4
    lda (wall_ptr),y
    sta ulen
    iny
    lda (wall_ptr),y
    sta seg_texoff
    lda #0
    sta uacc
    sta uend
    lda seg_texoff
    sta uacc+1
    clc
    adc ulen
    sta uend+1
    lda tz1
    sec
    sbc #<WALL_NEAR
    sta rt_acc
    lda tz1+1
    sbc #>WALL_NEAR
    sta rt_acc+1
    bmi @behind1
    lda tz2
    sec
    sbc #<WALL_NEAR
    lda tz2+1
    sbc #>WALL_NEAR
    bmi @clip2
    jmp @project
@behind1:
    lda tz2
    sec
    sbc #<WALL_NEAR
    lda tz2+1
    sbc #>WALL_NEAR
    bpl @clip1
    rts
@clip1:
    lda #<WALL_NEAR
    sec
    sbc tz1
    sta mul_a
    lda #>WALL_NEAR
    sbc tz1+1
    sta mul_a+1
    lda tz2
    sec
    sbc tz1
    sta rt_acc
    lda tz2+1
    sbc tz1+1
    sta rt_acc+1
    jsr clip_frac
    sta tclip
    lda tx2
    sec
    sbc tx1
    sta mul_a
    lda tx2+1
    sbc tx1+1
    sta mul_a+1
    lda tclip
    sta mul_b
    lda #0
    sta mul_b+1
    jsr mul16s8u
    lda tx1
    clc
    adc mul_r+1
    sta tx1
    lda tx1+1
    adc mul_r+2
    sta tx1+1
    lda #<WALL_NEAR
    sta tz1
    lda #>WALL_NEAR
    sta tz1+1
    lda ulen
    sta mul_a
    lda #0
    sta mul_a+1
    jsr mul16u
    lda uacc
    clc
    adc mul_r
    sta uacc
    lda uacc+1
    adc mul_r+1
    sta uacc+1
    jmp @project
@clip2:
    lda #<WALL_NEAR
    sec
    sbc tz2
    sta mul_a
    lda #>WALL_NEAR
    sbc tz2+1
    sta mul_a+1
    lda tz1
    sec
    sbc tz2
    sta rt_acc
    lda tz1+1
    sbc tz2+1
    sta rt_acc+1
    jsr clip_frac
    sta tclip
    lda tx1
    sec
    sbc tx2
    sta mul_a
    lda tx1+1
    sbc tx2+1
    sta mul_a+1
    lda tclip
    sta mul_b
    lda #0
    sta mul_b+1
    jsr mul16s8u
    lda tx2
    clc
    adc mul_r+1
    sta tx2
    lda tx2+1
    adc mul_r+2
    sta tx2+1
    lda #<WALL_NEAR
    sta tz2
    lda #>WALL_NEAR
    sta tz2+1
    lda ulen
    sta mul_a
    lda #0
    sta mul_a+1
    jsr mul16u
    lda uend
    sec
    sbc mul_r
    sta uend
    lda uend+1
    sbc mul_r+1
    sta uend+1
@project:
    lda tz1
    sta ttz
    lda tz1+1
    sta ttz+1
    jsr rzh_lookup
    sta rzh1
    stx rzh1+1
    lda tz2
    sta ttz
    lda tz2+1
    sta ttz+1
    jsr rzh_lookup
    sta rzh2
    stx rzh2+1
    lda tx1
    sta mul_a
    lda tx1+1
    sta mul_a+1
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul16s16u
    lda mul_r+2
    and #7
    sta frac1
    jsr shift3_cx
    clc
    adc #16
    sta cx1
    txa
    adc #0
    sta cx1+1
    lda tx2
    sta mul_a
    lda tx2+1
    sta mul_a+1
    lda rzh2
    sta mul_b
    lda rzh2+1
    sta mul_b+1
    jsr mul16s16u
    lda mul_r+2
    and #7
    sta frac2
    jsr shift3_cx
    clc
    adc #16
    sta cx2
    txa
    adc #0
    sta cx2+1
.endif
do_seg_check_proj:
    ; reject: cx2 < cx1 (serves as the backface cull), off-screen.
    ; cx2 == cx1 with fractional width claims its single column — thin
    ; pillars and edge-on walls used to blink out of existence.
    lda cx2
    sec
    sbc cx1
    sta rt_acc
    lda cx2+1
    sbc cx1+1
    sta rt_acc+1
    bmi @rej
    ora rt_acc
    bne @nzs
    lda frac2
    cmp frac1
    beq @rej            ; no projected width at all
    bcc @rej            ; inverted: degenerate
    inc cx2
    bne :+
    inc cx2+1
:   lda #1
    sta rt_acc
    lda #0
    sta rt_acc+1
@nzs:
    lda cx2+1
    bmi @rej
    ora cx2
    beq @rej
    lda cx1+1
    bmi @spans
    bne @rej
    lda cx1
    cmp #32
    bcc @spans
@rej:
    rts

@spans:
    inc segs_drawn
    ; Exact projected occlusion before interpolation setup.
    lda cx1+1
    bpl @occ_left_visible
    lda #0
    sta col_l
    beq @occ_set_right
@occ_left_visible:
    lda cx1
    sta col_l
@occ_set_right:
    lda cx2+1
    bne @occ_right_edge
    lda cx2
    cmp #33
    bcc :+
@occ_right_edge:
    lda #32
:   sta col_r
    lda solid_cnt
    beq @exact_open
    ldx col_l
    ldy col_r
    dey
    jsr range_open
    bcc @exact_open
    rts
@exact_open:
.ifdef E1M1
    ; Unclipped fast path deferred load_seg_rest, rzh1/2, and uacc/uend until
    ; the seg actually passed exact screen-column occlusion!
    lda vtmp
    bne @e1_loaded
.ifdef FULL_E1M1
    jsr load_seg_rest
.endif
    ldx seg_a1
    lda XC_RZH_LO,x
    sta rzh1
    lda XC_RZH_HI,x
    sta rzh1+1
    ldx seg_a2
    lda XC_RZH_LO,x
    sta rzh2
    lda XC_RZH_HI,x
    sta rzh2+1
    ldy #4
    lda (wall_ptr),y
    sta ulen
    iny
    lda (wall_ptr),y
    and #$3F
    sta seg_texoff
    lda #0
    sta uacc
    sta uend
    lda seg_texoff
    sta uacc+1
    clc
    adc ulen
    sta uend+1
@e1_loaded:
.endif
    ldy #1
    lda (wall_ptr),y
    sta seg_vphase
    ldy #3
    lda (wall_ptr),y
    sta seg_vphase_l
    lda rt_acc+1
    beq :+
    lda #255
    bne :++
:   lda rt_acc
:   sta n0c
    ; rzstep = (rzh2 - rzh1) / n0c (skip mul16u when rzh2 == rzh1!)
    lda rzh2
    sec
    sbc rzh1
    sta mul_a
    lda rzh2+1
    sbc rzh1+1
    sta mul_a+1
    sta tclip
    ora mul_a
    bne @rzstep_nz
    sta rzstep
    sta rzstep+1
    beq @rzstep_done
@rzstep_nz:
    ldy n0c
    cpy #1
    bne @rzs_chk2
    lda mul_a
    sta rzstep
    lda mul_a+1
    sta rzstep+1
    jmp @rzstep_done
@rzs_chk2:
    cpy #2
    bne @rzs_mul
    lda mul_a+1
    cmp #$80
    ror
    sta rzstep+1
    lda mul_a
    ror
    sta rzstep
    jmp @rzstep_done
@rzs_mul:
    lda tclip
    bpl :+
    lda #0
    sec
    sbc mul_a
    sta mul_a
    lda #0
    sbc mul_a+1
    sta mul_a+1
:   lda recip_col_lo,y
    sta mul_b
    lda recip_col_hi,y
    sta mul_b+1
    jsr mul16u
    lda tclip
    bpl :+
    sec
    lda #0
    sbc mul_r+2
    sta rzstep
    lda #0
    sbc mul_r+3
    sta rzstep+1
    jmp @rzstep_done
:   lda mul_r+2
    sta rzstep
    lda mul_r+3
    sta rzstep+1
@rzstep_done:
.ifdef E1M1
    ; Load front & back sector heights BEFORE ustep/uoz so open portals
    ; (two-sided with no upper or lower wall) skip all texture/u/light/edge math!
    ldy #8
    lda (wall_ptr),y
    tax
    lda SECTOR_CEIL_RT,x
    sec
    sbc eye_h
    bvc :+
    lda #$78
    bpl :+
:   sta seg_hc
    lda eye_h
    sec
    sbc SECTOR_FLOOR_RT,x
    bvc :+
    lda #$78
:   sta seg_hf
    lda SECTOR_LIGHT_RT,x
    sta seg_light
    tay
    lda light_row_off,y
    sta fl_thr
    ldy #9
    lda (wall_ptr),y
    sta seg_back
    ldx #0
    cmp #$FF
    beq @e1_solid_sec
    tay
    lda SECTOR_CEIL_RT,y
    sec
    sbc eye_h
    bvc @e1_bhc_ok
    lda #$78
@e1_bhc_ok:
    sta seg_bhc
    lda eye_h
    sec
    sbc SECTOR_FLOOR_RT,y
    bvc @e1_bhf_ok
    lda #$78
@e1_bhf_ok:
    sta seg_bhf
    ldx #1
@e1_solid_sec:
    stx two_sided
    beq @e1_needs_wall
    ; Open portal test: back_ceil >= front_ceil (seg_bhc >= seg_hc) AND
    ; back_floor <= front_floor (seg_bhf >= seg_hf) -> zero walls drawn!
    lda seg_bhc
    sec
    sbc seg_hc
    bvc :+
    eor #$80
:   bmi @e1_needs_wall
    lda seg_bhf
    sec
    sbc seg_hf
    bvc :+
    eor #$80
:   bmi @e1_needs_wall
    jmp open_portal_seg
@e1_needs_wall:
.endif
@ustep:
    lda uend
    sec
    sbc uacc
    sta mul_a
    lda uend+1
    sbc uacc+1
    sta mul_a+1
    ldy n0c
    cpy #1
    bne @us_chk2
    lda mul_a
    sta ustep
    lda mul_a+1
    sta ustep+1
    jmp @ustep_done
@us_chk2:
    cpy #2
    bne @us_mul
    lsr mul_a+1
    lda mul_a
    ror
    sta ustep
    lda mul_a+1
    sta ustep+1
    jmp @ustep_done
@us_mul:
    lda recip_col_lo,y
    sta mul_b
    lda recip_col_hi,y
    sta mul_b+1
    jsr mul16u
    lda mul_r+2
    sta ustep
    lda mul_r+3
    sta ustep+1
@ustep_done:
    ; --- perspective u (kills affine swim): uoz = u*rzh/256 is linear in
    ; screen x, so an exact u = (uoz << 16) / rzh can re-anchor the affine
    ; interpolation every 8 drawn columns (resync_u). Only worth it on wide
    ; spans; skipped when the seg's u range wraps 256 texels (uoz would be
    ; a sawtooth, not a line).
    lda #0
    sta persp_on
    sta persp_cnt
    lda rzstep
    ora rzstep+1
    bne :+
    jmp @npu            ; head-on wall (rzstep == 0): affine u is exact
:   lda n0c
    cmp #9
    bcs :+
    jmp @npu            ; narrow span: affine drift is invisible
:   lda seg_texoff
    clc
    adc ulen
    bcc :+
    jmp @npu            ; u wraps mod 256 texels mid-seg
:   lda uacc
    sta mul_a
    lda uacc+1
    sta mul_a+1
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul16u
    lda mul_r+2         ; U1 = hi16(uacc * rzh1)
    sta uoz_acc
    lda mul_r+3
    sta uoz_acc+1
    lda uend
    sta mul_a
    lda uend+1
    sta mul_a+1
    lda rzh2
    sta mul_b
    lda rzh2+1
    sta mul_b+1
    jsr mul16u
    ; uoz_step = (U2 - U1) / n0c, sign-magnitude (recip_col is unsigned)
    lda mul_r+2
    sec
    sbc uoz_acc
    sta mul_a
    lda mul_r+3
    sbc uoz_acc+1
    sta mul_a+1
    sta tclip
    bpl :+
    sec
    lda #0
    sbc mul_a
    sta mul_a
    lda #0
    sbc mul_a+1
    sta mul_a+1
:   ldy n0c
    lda recip_col_lo,y
    sta mul_b
    lda recip_col_hi,y
    sta mul_b+1
    jsr mul16u
    lda tclip
    bpl :+
    sec
    lda #0
    sbc mul_r+2
    sta uoz_step
    lda #0
    sbc mul_r+3
    sta uoz_step+1
    jmp :++
:   lda mul_r+2
    sta uoz_step
    lda mul_r+3
    sta uoz_step+1
:   lda #1
    sta persp_on        ; persp_cnt = 0: first anchor at the first drawn col
@npu:
    ; left clip
    lda cx1+1
    bpl @clip_done
    lda #0
    sec
    sbc cx1
    sta rt_dx
    lda #0
    sbc cx1+1
    sta rt_dx+1
    lda rzstep
    sta mul_a
    lda rzstep+1
    sta mul_a+1
    lda rt_dx
    sta mul_b
    lda rt_dx+1
    sta mul_b+1
    jsr mul16s16u
    lda rzh1
    clc
    adc mul_r
    sta rzh1
    lda rzh1+1
    adc mul_r+1
    sta rzh1+1
    lda rt_dx
    sta mul_a
    lda rt_dx+1
    sta mul_a+1
    lda ustep
    sta mul_b
    lda ustep+1
    sta mul_b+1
    jsr mul16u
    lda uacc
    clc
    adc mul_r
    sta uacc
    lda uacc+1
    adc mul_r+1
    sta uacc+1
    lda persp_on
    beq @nclu
    lda uoz_step
    sta mul_a
    lda uoz_step+1
    sta mul_a+1
    lda rt_dx
    sta mul_b
    lda rt_dx+1
    sta mul_b+1
    jsr mul16s16u
    lda uoz_acc
    clc
    adc mul_r
    sta uoz_acc
    lda uoz_acc+1
    adc mul_r+1
    sta uoz_acc+1
@nclu:
@clip_done:
    ; Only surviving projected segments need texture pointers, sector heights,
    ; directional fake-contrast bias, and lighting.
.ifdef E1M1
    ; Read precomputed Doom fake-contrast direction bias from bits 4..5 of tex_low
    ; (0 = N/S bright, 1 = diag, 2 = E/W dark) and 5-bit texture slots (0..31):
    ; bit 6 of tex_low = mid/upper tex bit 4, bit 7 of tex_low = lower tex bit 4.
    ldy #7
    lda (wall_ptr),y    ; (texl[4]<<7) | (tex[4]<<6) | (dir_bias<<4) | texl[3:0]
    sta mtmp
    and #$30
    tax
    lda shr4_tbl,x
    sta seg_dir_bias
    lda mtmp
    and #$0F
    bit mtmp            ; N = bit 7 = lower tex bit 4
    bpl :+
    ora #$10
:   tax
    lda tex_style,x
    sta seg_style_l
    ldy #6
    lda (wall_ptr),y    ; tex (mid/upper)
    and #$0F
    bit mtmp            ; V = bit 6 = mid/upper tex bit 4
    bvc :+
    ora #$10
:   tax
    lda tex_style,x
    sta seg_style
    ; (sectors already loaded above for E1M1 open-portal detection!)
.else
    ldy #6
    lda (wall_ptr),y    ; tex (mid/upper)
    ldx #0
    jsr set_texptrs
    ldy #7
    lda (wall_ptr),y    ; tex_low
    ldx #4
    jsr set_texptrs
    ldy #8
    lda (wall_ptr),y    ; front sector: heights relative to eye (signed)
    tax
    lda sec_ceil,x
    sec
    sbc eye_h
    sta seg_hc
    lda eye_h
    sec
    sbc sec_floor,x
    sta seg_hf
    lda sec_light,x
    sta seg_light
    tay
    lda fl_thr_tbl,y    ; floor rows below this are dark (row-distance fade)
    sta fl_thr
    ldy #9
    lda (wall_ptr),y
    sta seg_back
    ldx #0
    cmp #$FF
    beq :+
    tay
    lda sec_ceil,y
    sec
    sbc eye_h
    sta seg_bhc
    lda eye_h
    sec
    sbc sec_floor,y
    sta seg_bhf
    ldx #1
:   stx two_sided
.endif

    ; --- height interpolators (from the already-advanced rzh1) ---
    lda seg_hc
    jsr mul_h_rzh
    sta ytop_acc
    stx ytop_acc+1
    lda seg_hc
    jsr mul_h_step
    sta ytop_step
    stx ytop_step+1
    lda seg_hf
    jsr mul_h_rzh
    sta ybot_acc
    stx ybot_acc+1
    lda seg_hf
    jsr mul_h_step
    sta ybot_step
    stx ybot_step+1
    lda two_sided
    beq @cols
    lda seg_bhc
    cmp seg_hc
    bne @calc_bhc
    lda ytop_acc
    sta btop_acc
    lda ytop_acc+1
    sta btop_acc+1
    lda ytop_step
    sta btop_step
    lda ytop_step+1
    sta btop_step+1
    jmp @do_bhf
@calc_bhc:
    jsr mul_h_rzh
    sta btop_acc
    stx btop_acc+1
    lda seg_bhc
    jsr mul_h_step
    sta btop_step
    stx btop_step+1
@do_bhf:
    lda seg_bhf
    cmp seg_hf
    bne @calc_bhf
    lda ybot_acc
    sta bbot_acc
    lda ybot_acc+1
    sta bbot_acc+1
    lda ybot_step
    sta bbot_step
    lda ybot_step+1
    sta bbot_step+1
    jmp @cols
@calc_bhf:
    jsr mul_h_rzh
    sta bbot_acc
    stx bbot_acc+1
    lda seg_bhf
    jsr mul_h_step
    sta bbot_step
    stx bbot_step+1

@cols:
.ifdef E1M1
    ; Head-on wall fast path (rzstep == 0): depth, light, heights, and slopes
    ; are constant across all columns of this seg!
    lda rzstep
    ora rzstep+1
    beq :+
    jmp @cols_sloped
:   lda #6                  ; flat slope (0 px/col in 7-slope codebook)
    sta seg_sl_top
    sta seg_sl_bot
    ; Precompute constant 8-level Bayer light ONCE
    lda rzh1
    asl
    lda rzh1+1
    rol
    tay
    lda light8_tbl,y
    clc
    adc seg_light
    adc seg_dir_bias
    sec
    sbc #1
    bpl :+
    lda #0
:   cmp #8
    bcc :+
    lda #7
:   tax
    lda shade_body_tbl,x
    sta wall_d
    lda shade_d64_tbl,x
    sta wall_d64
    lda shade_lt_tbl,x
    sta emit_lt
    ; Precompute constant boundary pixel remainders, row offsets, and next heights
    ldx ytop_acc
    lda shr4_and7_tbl,x
    sta ek_top
    ldx ybot_acc
    lda shr4_and7_tbl,x
    sta ek_bot
    lda ytop_acc
    sta ytop_next
    asl
    lda ytop_acc+1
    sta ytop_next+1
    rol
    tax
    lda clamp60_tbl,x
    sta vtop
    lda ybot_acc
    sta ybot_next
    asl
    lda ybot_acc+1
    sta ybot_next+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbot
    lda two_sided
    beq @cl_flat_init
    lda btop_acc
    asl
    lda btop_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbtop
    lda bbot_acc
    asl
    lda bbot_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbbot
@cl_flat_init:
    lda col_l
    sta cur_col
@cl_flat:
    lda cur_col
    cmp col_r
    bcc :+
    rts
:   ldy cur_col
    lda ceil_clip,y
    cmp floor_clip,y
    bcs @cl_flat_adv
    jsr emit_column_m5
@cl_flat_adv:
    lda uacc
    clc
    adc ustep
    sta uacc
    lda uacc+1
    adc ustep+1
    sta uacc+1
    inc cur_col
    bne @cl_flat
    rts

@cols_sloped:
    ; Precompute perspective shear slope indices (0,2,4,6,8,10,12 -> -4..+4 px/col)
    ; ONCE per seg from ytop_step (negated above horizon) and ybot_step (below).
    lda ytop_step
    ldx ytop_step+1
    jsr step_to_slope2
    eor #$FF
    clc
    adc #13             ; 12 - k -> negate slope above horizon
    sta seg_sl_top
    lda ybot_step
    ldx ybot_step+1
    jsr step_to_slope2
    sta seg_sl_bot
.endif
    lda col_l
    sta cur_col
@cl:
    lda cur_col
    cmp col_r
    bcc @colbody
    rts
@colbody:
    ldy cur_col
    lda ceil_clip,y
    cmp floor_clip,y
    bcc :+
    jmp @advance        ; column already solid
:
    ; perspective-u: anchor due? (chunk_u keeps u continuous through
    ; exact anchors — no snapping)
    lda persp_on
    beq :+
    lda persp_cnt
    bne :+
    jsr chunk_u
:   ; light calculation
.ifdef E1M1
    ; Option A: smooth 8-level Bayer 4x4 shading combining distance fog (0..5),
    ; sector darkness (0..3), and Doom fake-contrast wall orientation (-1..+1).
    lda rzh1
    asl
    lda rzh1+1
    rol
    tay
    lda light8_tbl,y
    clc
    adc seg_light
    adc seg_dir_bias
    sec
    sbc #1
    bpl :+
    lda #0
:   cmp #8
    bcc :+
    lda #7
:   tax
    lda shade_body_tbl,x
    sta wall_d
    lda shade_d64_tbl,x
    sta wall_d64
    lda shade_lt_tbl,x
    sta emit_lt
.else
    ; light (palette bit 6): dark when 2*sector + light2 >= 6; the
    ; half-band below the threshold (== 5) dissolves by column parity —
    ; a hard 2-level step read as a vertical band across long walls
    lda rzh1
    asl
    lda rzh1+1
    rol
    tay
    lda light2_tbl,y
    clc
    adc seg_light
    adc seg_light
    cmp #6
    bcs @ldark
    cmp #5
    bne @lbright
    lda uacc+1
    and #8              ; 8-texel parity: anchored to the wall surface, so
    bne @lbright        ; the dissolve does not shimmer when the camera moves
@ldark:
    lda #$40
    bne @lset
@lbright:
    lda #0
@lset:
    sta emit_lt
.endif
    ; sub-tile pixel remainders of the front boundaries (acc bits 4-6)
    ldx ytop_acc
    lda shr4_and7_tbl,x
    sta ek_top
    ldx ybot_acc
    lda shr4_and7_tbl,x
    sta ek_bot
    ; v offsets (signed acc>>7, clamped via LUT so row math stays in 8-bit range)
    lda ytop_acc
    asl
    lda ytop_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vtop
    lda ybot_acc
    asl
    lda ybot_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbot
    lda two_sided
    beq :+
    lda btop_acc
    asl
    lda btop_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbtop
    lda bbot_acc
    asl
    lda bbot_acc+1
    rol
    tax
    lda clamp60_tbl,x
    sta vbbot
:
.ifdef E1M1
    ; Precompute next-column front heights ONCE: reused by draw_solid_seams,
    ; draw_upper_seam, draw_lower_seam, emit_edges, and @advance_drawn.
    lda ytop_acc
    clc
    adc ytop_step
    sta ytop_next
    lda ytop_acc+1
    adc ytop_step+1
    sta ytop_next+1
    lda ybot_acc
    clc
    adc ybot_step
    sta ybot_next
    lda ybot_acc+1
    adc ybot_step+1
    sta ybot_next+1
    jsr emit_column_m5
    lda ytop_next
    sta ytop_acc
    lda ytop_next+1
    sta ytop_acc+1
    lda ybot_next
    sta ybot_acc
    lda ybot_next+1
    sta ybot_acc+1
    jmp @advance_rest
.else
    jsr emit_column_m5
.endif
@advance:
    lda ytop_acc
    clc
    adc ytop_step
    sta ytop_acc
    lda ytop_acc+1
    adc ytop_step+1
    sta ytop_acc+1
    lda ybot_acc
    clc
    adc ybot_step
    sta ybot_acc
    lda ybot_acc+1
    adc ybot_step+1
    sta ybot_acc+1
@advance_rest:
    lda rzh1
    clc
    adc rzstep
    sta rzh1
    lda rzh1+1
    adc rzstep+1
    sta rzh1+1
    lda uacc
    clc
    adc ustep
    sta uacc
    lda uacc+1
    adc ustep+1
    sta uacc+1
    lda persp_on
    beq :+
    lda uoz_acc
    clc
    adc uoz_step
    sta uoz_acc
    lda uoz_acc+1
    adc uoz_step+1
    sta uoz_acc+1
    lda persp_cnt
    beq :+
    dec persp_cnt
:   lda two_sided
    beq :+
    lda btop_acc
    clc
    adc btop_step
    sta btop_acc
    lda btop_acc+1
    adc btop_step+1
    sta btop_acc+1
    lda bbot_acc
    clc
    adc bbot_step
    sta bbot_acc
    lda bbot_acc+1
    adc bbot_step+1
    sta bbot_acc+1
:   inc cur_col
    jmp @cl

; ---------------------------------------------------------------------------
; emit_column_m5: draw one screen column of this seg into the compose buffer.
; ---------------------------------------------------------------------------
emit_column_m5:
    inc cols_drawn
    ldy cur_col
    lda ceil_clip,y
    sta ceil0
    lda floor_clip,y
    sta floor0
    lda cur_col
    ora rf_backoff
    tay
    lda colbase_lo,y
    sta dst_nt
.ifdef E1M1
    sta sm_wsr_dnt+1
.endif
    lda colbase_hi,y
    sta dst_nt+1
.ifdef E1M1
    sta sm_wsr_dnt+2
.endif
    lda dst_nt
    clc
    adc #$80
    sta dst_ex
.ifdef E1M1
    sta sm_wsr_dex+1
.endif
    lda dst_nt+1
    adc #$02
    sta dst_ex+1
.ifdef E1M1
    sta sm_wsr_dex+2
.endif
.ifdef E1M1
    lda seg_style
    sta cur_style
    lda #0
    sta ew_top
    sta ew_bot
    lda emit_lt
    sta edge_top_ex
    lda wall_d64
    sta edge_top_d64
.else
    ; slice pointers + ramp default to the mid/upper texture
    lda sl_tp
    sta cur_tp
    lda sl_tp+1
    sta cur_tp+1
    lda sl_bp
    sta cur_bp
    lda sl_bp+1
    sta cur_bp+1
    lda sl_mc
    sta cur_mc
    lda sl_vp
    sta cur_vp
    lda seg_vphase
    sta cur_phase
    lda sl_tex
    sta cur_tex
    lda #0
    sta ew_top
    sta ew_bot
    lda emit_lt
    sta edge_top_ex
.endif
    ; t = clamp(10 - vtop, [0,20], then [ceil0, floor0])   (vtop signed)
    lda #10
    sec
    sbc vtop
    tax
    lda clamp_row_tbl,x
    cmp ceil0
    bcs :+
    lda ceil0
:   cmp floor0
    bcc :+
    lda floor0
:   sta t_row
    ; b = clamp(10 + vbot, ...)
    lda vbot
    clc
    adc #10
    tax
    lda clamp_row_tbl,x
    cmp ceil0
    bcs :+
    lda ceil0
:   cmp floor0
    bcc :+
    lda floor0
:   sta b_row
    ; ceiling [ceil0, t): already pre-filled once/frame on E1M1!
.ifndef E1M1
    ldy ceil0
@ce:
    cpy t_row
    bcs @cedone
    lda #CEIL_NT
    sta (dst_nt),y
    lda #CEIL_EX
    sta (dst_ex),y
    iny
    bne @ce
@cedone:
.endif
    lda two_sided
    beq @solid
    jmp @portal
@solid:
    ; wall [t, b): span = vtop + vbot (signed)
    lda vtop
    clc
    adc vbot
    beq @sliver
    bmi @swdone
.ifdef E1M1
    pha                 ; save part_span (1..120)
    jsr setup_wall_part
    lda wall_ex_hi
    sta edge_top_ex
    lda wall_d64
    sta edge_top_d64
    lda #10
    sec
    sbc vtop
    sta raw_top
    lda t_row
    sta ers
    lda b_row
    sta ere
    pla                 ; A = part_span
    jsr emit_wall_run
.else
    jsr set_period_slice
    lda exbyte
    sta edge_top_ex
    lda vtop
    sec
    sbc #10
    sta eob
    lda t_row
    sta ers
    lda b_row
    sta ere
    jsr emit_wall_run
.endif
    lda #1
    sta ew_top
    sta ew_bot
    bne @swdone
@sliver:
    ; zero-row wall: retain sub-tile edges instead of vanishing
.ifdef E1M1
    jsr setup_wall_part
    lda wall_ex_hi
    sta edge_top_ex
    lda wall_d64
    sta edge_top_d64
.else
    lda #0
    jsr set_slice
    lda exbyte
    sta edge_top_ex
.endif
    lda #1
    sta ew_top
    sta ew_bot
@swdone:
    ; floor [b, floor0): already pre-filled once/frame on E1M1!
.ifndef E1M1
    ldy b_row
@fl:
    cpy floor0
    bcs @fldone
    lda #FLOOR_NT
    sta (dst_nt),y
    ldx #0              ; bright
    cpy fl_thr
    bcs :+
    ldx #$40            ; rows near the horizon are far -> dark
    iny
    cpy fl_thr
    dey
    bne :+
    lda cur_col         ; boundary row: dither by column parity
    lsr
    bcc :+
    ldx #0
:   txa
    ora #FLOOR_EX
    sta (dst_ex),y
    iny
    bne @fl
@fldone:
.endif
    jsr emit_edges
    ldy cur_col
    lda #VIEW_ROWS
    sta ceil_clip,y
    lda #0
    sta floor_clip,y
    ldx col_byte_tbl,y
    lda open_mask,x
    and col_nbit_tbl,y
    sta open_mask,x
    inc solid_cnt
    rts
@portal:
    ; bt = clamp(10 - vbtop, [0,20], then [t, b])   (vbtop signed)
    lda #10
    sec
    sbc vbtop
    tax
    lda clamp_row_tbl,x
    cmp t_row
    bcs :+
    lda t_row
:   cmp b_row
    bcc :+
    lda b_row
:   sta bt_row
    ; bb = clamp(10 + vbbot, [0,20], then [bt, b])
    lda vbbot
    clc
    adc #10
    tax
    lda clamp_row_tbl,x
    cmp bt_row
    bcs :+
    lda bt_row
:   cmp b_row
    bcc :+
    lda b_row
:   sta bb_row
    ; upper wall [t, bt): span_u = vtop - vbtop (signed)
    lda vtop
    sec
    sbc vbtop
    bpl :+
    jmp @noupper
:
    beq @upsliver
.ifdef E1M1
    pha                 ; save part_span
    jsr setup_wall_part
    lda wall_ex_hi
    sta edge_top_ex
    lda wall_d64
    sta edge_top_d64
    lda #10
    sec
    sbc vtop
    sta raw_top
    lda t_row
    sta ers
    lda bt_row
    sta ere
    pla                 ; A = part_span
    jsr emit_wall_run
.else
    jsr set_period_slice
    lda exbyte
    sta edge_top_ex
    lda vtop
    sec
    sbc #10
    sta eob
    lda t_row
    sta ers
    lda bt_row
    sta ere
    jsr emit_wall_run
.endif
    lda #1
    sta ew_top
    bne @noupper
@upsliver:
    ; Front/back ceilings share a tile row.
    lda ytop_acc
    sec
    sbc btop_acc
    sta mtmp
    lda ytop_acc+1
    sbc btop_acc+1
    bmi @noupper
    bne @upencode
    lda mtmp
    beq @noupper
@upencode:
    lda btop_acc
    and #$70
    .repeat 4
    lsr
    .endrepeat
    sta mtmp+1          ; back fraction
    lda ek_top
    sta mtmp+2          ; front fraction
    cmp mtmp+1
    bne @upkey
    cmp #7              ; nonzero sub-pixel difference: retain one pixel
    bcs @upwrap
    inc mtmp+2
    bne @upkey
@upwrap:
    lda #PORTAL_TOP_WRAP
    sta edge_top_tile
    bne @upselected
@upkey:
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+1
    clc
    adc #PORTAL_TOP_BASE
    sta edge_top_tile
@upselected:
.ifdef E1M1
    jsr setup_wall_part
    lda wall_ex_hi
    sta edge_top_ex
    lda wall_d64
    sta edge_top_d64
.else
    lda #0              ; zero-row upper wall: preserve its texture ramp
    jsr set_slice
    lda exbyte
    sta edge_top_ex
.endif
    lda #2              ; flat a/b edge shape from the portal-part thickness
    sta ew_top
@noupper:
    ; lower wall [bb, b): span_l = vbot - vbbot (signed)
    lda vbot
    sec
    sbc vbbot
    bpl :+
    jmp @nolower
:
    beq @losliver
.ifdef E1M1
    pha                 ; save part_span
    lda seg_style_l
    sta cur_style
    jsr setup_wall_part
    lda vbbot
    clc
    adc #10
    sta raw_top
    lda bb_row
    sta ers
    lda b_row
    sta ere
    pla                 ; A = part_span
    jsr emit_wall_run
.else
    lda sl_tp_l         ; lower wall uses its own texture + ramp
    sta cur_tp
    lda sl_tp_l+1
    sta cur_tp+1
    lda sl_bp_l
    sta cur_bp
    lda sl_bp_l+1
    sta cur_bp+1
    lda sl_mc+4
    sta cur_mc
    lda sl_vp_l
    sta cur_vp
    lda seg_vphase_l
    sta cur_phase
    lda sl_tex_l
    sta cur_tex
    jsr set_period_slice
    lda vbbot
    clc
    adc #10
    eor #$FF
    clc
    adc #1
    sta eob
    lda bb_row
    sta ers
    lda b_row
    sta ere
    jsr emit_wall_run
.endif
    lda #1
    sta ew_bot
    bne @nolower
@losliver:
    ; Front/back floors share a tile row.
    lda ybot_acc
    sec
    sbc bbot_acc
    sta mtmp
    lda ybot_acc+1
    sbc bbot_acc+1
    bmi @nolower
    bne @loencode
    lda mtmp
    beq @nolower
@loencode:
.ifdef E1M1
    ; Use Bayer sloped bottom edge instead of black-backed PORTAL_BOT_BASE
    ; so sub-tile steps never paint black bands across the portal opening.
    lda seg_style_l
    sta cur_style
    jsr setup_wall_part
    lda #1
    sta ew_bot
.else
    lda bbot_acc
    and #$70
    .repeat 4
    lsr
    .endrepeat
    sta mtmp+1
    lda ek_bot
    sta mtmp+2
    cmp mtmp+1
    bne @lokey
    cmp #7
    bcs @lowrap
    inc mtmp+2
    bne @lokey
@lowrap:
    lda #PORTAL_BOT_WRAP
    sta edge_bot_tile
    bne @loselected
@lokey:
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+1
    clc
    adc #PORTAL_BOT_BASE
    sta edge_bot_tile
@loselected:
    lda sl_tp_l         ; select the lower texture's ramp for the step pixels
    sta cur_tp
    lda sl_tp_l+1
    sta cur_tp+1
    lda sl_bp_l
    sta cur_bp
    lda sl_bp_l+1
    sta cur_bp+1
    lda sl_mc+4
    sta cur_mc
    lda sl_vp_l
    sta cur_vp
    lda seg_vphase_l
    sta cur_phase
    lda #0
    jsr set_slice
    lda #2
    sta ew_bot
.endif
@nolower:
    ; floor [b, floor0): already pre-filled once/frame on E1M1!
.ifndef E1M1
    ldy b_row
@pfl:
    cpy floor0
    bcs @pfldone
    lda #FLOOR_NT
    sta (dst_nt),y
    ldx #0              ; bright
    cpy fl_thr
    bcs :+
    ldx #$40            ; rows near the horizon are far -> dark
    iny
    cpy fl_thr
    dey
    bne :+
    lda cur_col         ; boundary row: dither by column parity
    lsr
    bcc :+
    ldx #0
:   txa
    ora #FLOOR_EX
    sta (dst_ex),y
    iny
    bne @pfl
@pfldone:
.endif
    jsr emit_edges
    ; narrow the clip window to the portal opening
    ldy cur_col
    lda bt_row
    sta ceil_clip,y
    lda bb_row
    sta floor_clip,y
    cmp bt_row
    bne :+
    ldx col_byte_tbl,y
    lda open_mask,x
    and col_nbit_tbl,y
    sta open_mask,x
    inc solid_cnt       ; portal closed on this column
:   rts

.ifdef E1M1

.segment "FIXED"

; Map signed 16-bit ystep (16 units = 1 px/col) -> (slope_idx << 1) in
; {0,2,4,6,8,10,12} representing perspective shear dy in {-4,-2,-1,0,+1,+2,+4} px/col.
step_to_slope2:
    cpx #0
    bmi @neg
    bne @pos4
    cmp #48
    bcs @pos4
    cmp #24
    bcs @pos2
    cmp #8
    bcs @pos1
    lda #6
    rts
@pos1:
    lda #8
    rts
@pos2:
    lda #10
    rts
@pos4:
    lda #12
    rts
@neg:
    cpx #$FF
    bne @neg4
    cmp #$D0                ; -48
    bcc @neg4
    cmp #$E8                ; -24
    bcc @neg2
    cmp #$F8                ; -8
    bcc @neg1
    lda #6
    rts
@neg1:
    lda #4
    rts
@neg2:
    lda #2
    rts
@neg4:
    lda #0
    rts

; Half-slope table for rows closer to horizon (6..8 and 11..13):
; -4->-2, -2->-1, -1->-1, 0->0, +1->+1, +2->+1, +4->+2.
half_sl_tbl:
    .byte 2, 0, 4, 0, 4, 0, 6, 0, 8, 0, 8, 0, 10

; Option C: compute wall_ex_hi (ramp | pal_light), PRG codebook banks for top /
; horizon / bottom slopes, and patch RAM-resident wall_subrun_ram directly.
setup_wall_part:
    lda cur_style
    and #$80
    bmi @swp_cool
    ora emit_lt
    sta wall_ex_hi
    sta sm_wsr_exhi+1
    ldx wall_d
    jmp @swp_go
@swp_cool:
    ; Cool walls always use Palette 2 ($80); Palette 3 ($C0) is warm+floor bridge
    sta wall_ex_hi
    sta sm_wsr_exhi+1
    ldx wall_d
    lda emit_lt
    beq @swp_go
    cpx #3
    bcs @swp_go
    inx
@swp_go:
    lda cur_style
    and #$1F
    tay
    lda style_cb_base,y     ; $90/$91 (slots 0..15) or $A1/$A2 (slots 16..31)
    sta mtmp
    clc
    adc seg_sl_top
    sta cb_bank_top
    lda mtmp
    clc
    adc #6                  ; flat horizon slope (3 << 1)
    sta cb_bank_mid
    lda mtmp
    clc
    adc seg_sl_bot
    sta cb_bank_bot
    lda uacc+1
    asl
    and #$78                ; u_phase << 3
    ora d_lo_bit,x
    sta sm_wsr_nt+1
    sta sm_wsr_bk+1
    lda style_nt_hi,y       ; $A0 + ((cur_style & 7) << 2)
    clc
    adc d_hi_bit,x
    sta sm_wsr_nt+2
    clc
    adc #2
    sta sm_wsr_bk+2
    rts

style_cb_base:
    .byte CB_BANK_BASE, CB_BANK_BASE, CB_BANK_BASE, CB_BANK_BASE
    .byte CB_BANK_BASE, CB_BANK_BASE, CB_BANK_BASE, CB_BANK_BASE
    .byte CB_BANK_BASE+1, CB_BANK_BASE+1, CB_BANK_BASE+1, CB_BANK_BASE+1
    .byte CB_BANK_BASE+1, CB_BANK_BASE+1, CB_BANK_BASE+1, CB_BANK_BASE+1
    .byte CB_BANK_BASE2, CB_BANK_BASE2, CB_BANK_BASE2, CB_BANK_BASE2
    .byte CB_BANK_BASE2, CB_BANK_BASE2, CB_BANK_BASE2, CB_BANK_BASE2
    .byte CB_BANK_BASE2+1, CB_BANK_BASE2+1, CB_BANK_BASE2+1, CB_BANK_BASE2+1
    .byte CB_BANK_BASE2+1, CB_BANK_BASE2+1, CB_BANK_BASE2+1, CB_BANK_BASE2+1
style_nt_hi:
    .byte $A0, $A4, $A8, $AC, $B0, $B4, $B8, $BC
    .byte $A0, $A4, $A8, $AC, $B0, $B4, $B8, $BC
    .byte $A0, $A4, $A8, $AC, $B0, $B4, $B8, $BC
    .byte $A0, $A4, $A8, $AC, $B0, $B4, $B8, $BC

; Option C: fill interior wall run [ers, ere) from the 112KB 7-slope BX3D VQ
; codebook mapped at $A000. Hoists PRG bank switches out of the per-row loop
; with 5 distance-scaled horizon bands (0..5, 6..8, 9..10, 11..13, 14..19),
; or 1 single bank switch when unsloped. Y holds cur_row across all bands.
; Input: A = part_span (1..120), ers, ere, raw_top.
emit_wall_run:
    cmp #64
    bcc :+
    lda #63
:   tax
    lda vstep_tbl,x
    sta v_step
    sta sm_wsr_vstep+1
    ldy ers
    cpy ere
    bcc :+
    rts
:   ; Centered initial v_acc = (ers - raw_top) * v_step + (v_step >> 1)
    tya
    sec
    sbc raw_top
    beq @v0
    bpl @vmul
@v0:
    lda #0
    beq @vcenter
@vmul:
    sta MMC5_MULT_A
    lda v_step
    sta MMC5_MULT_B
    lda MMC5_MULT_B
    bne @vsat
    lda MMC5_MULT_A
@vcenter:
    sta v_acc
    lda v_step
    lsr
    clc
    adc v_acc
    bcc @vready
@vsat:
    lda #$FF
@vready:
    sta v_acc
    ; Unsloped fast path: cb_bank_top == cb_bank_bot -> 1 bank switch total!
    lda cb_bank_top
    cmp cb_bank_bot
    bne @sloped_split
    sta MMC5_PRG_A000
    lda ere
    jsr wall_subrun_ram
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    rts
@sloped_split:
    ; Band 1: rows [Y, min(ere, 6)) -> full top slope
    cpy #6
    bcs @band_htop
    lda cb_bank_top
    sta MMC5_PRG_A000
    lda ere
    cmp #6
    bcc :+
    lda #6
:   jsr wall_subrun_ram
    cpy ere
    bcs @wall_done
@band_htop:
    ; Band 2: rows [Y, min(ere, 9)) -> half top slope
    cpy #9
    bcs @band_mid
    ldx seg_sl_top
    lda cb_bank_mid
    sec
    sbc #6
    clc
    adc half_sl_tbl,x
    sta MMC5_PRG_A000
    lda ere
    cmp #9
    bcc :+
    lda #9
:   jsr wall_subrun_ram
    cpy ere
    bcs @wall_done
@band_mid:
    ; Band 3: rows [Y, min(ere, 11)) -> flat horizon
    cpy #11
    bcs @band_hbot
    lda cb_bank_mid
    sta MMC5_PRG_A000
    lda ere
    cmp #11
    bcc :+
    lda #11
:   jsr wall_subrun_ram
    cpy ere
    bcs @wall_done
@band_hbot:
    ; Band 4: rows [Y, min(ere, 14)) -> half bottom slope
    cpy #14
    bcs @band_bot
    ldx seg_sl_bot
    lda cb_bank_mid
    sec
    sbc #6
    clc
    adc half_sl_tbl,x
    sta MMC5_PRG_A000
    lda ere
    cmp #14
    bcc :+
    lda #14
:   jsr wall_subrun_ram
    cpy ere
    bcs @wall_done
@band_bot:
    ; Band 5: rows [Y, ere) -> full bottom slope
    lda cb_bank_bot
    sta MMC5_PRG_A000
    lda ere
    jsr wall_subrun_ram
@wall_done:
    lda #MAP_COMMON_BANK    ; restore $A000 LUT01 / common map bank
    sta MMC5_PRG_A000
    rts

; RAM-resident self-modifying wall_subrun (43 cyc/row vs 62 cyc/row in ROM).
; Template lives in HUDCODE and is copied into BSS once in init_camera.
.segment "HUDCODE"
wall_subrun_tmpl:
    sta sm_wsr_end+1        ; A = end_row
    ldx v_acc
    clc                     ; C=0 guaranteed into first adc (and after bcc!)
wall_subrun_loop:
    lda shr5_tbl,x          ; v_row = v_acc >> 5 (0..7)
    tax
wsr_o_nt = * - wall_subrun_tmpl
    lda $FFFF,x             ; VQ tile ID
wsr_o_dnt = * - wall_subrun_tmpl
    sta $FFFF,y             ; compose buffer NT[row]
wsr_o_bk = * - wall_subrun_tmpl
    lda $FFFF,x             ; VQ CHR bank (11..59)
wsr_o_exhi = * - wall_subrun_tmpl
    ora #$FF                ; | ramp | emit_lt
wsr_o_dex = * - wall_subrun_tmpl
    sta $FFFF,y             ; compose buffer ExRAM[row]
    lda v_acc
wsr_o_vstep = * - wall_subrun_tmpl
    adc #$FF                ; + v_step (C=0 guaranteed!)
    sta v_acc
    tax
    iny
wsr_o_end = * - wall_subrun_tmpl
    cpy #$FF
    bcc wall_subrun_loop
    rts
WSR_SIZE = * - wall_subrun_tmpl

init_wall_subrun_ram:
    ldx #WSR_SIZE - 1
@cpy:
    lda wall_subrun_tmpl,x
    sta wall_subrun_ram,x
    dex
    bpl @cpy
    rts

; Re-stamp slots 0..WEAPON_SLOT_CAP-1 across all 4 pages of the OAM set at
; spr_oam_ptr+1 with Pistol (PL_CUR_WEAPON=0) or Shotgun (PL_CUR_WEAPON=1).
; Preserves spr_oam_ptr+1! Runs in HUDCODE only on weapon switch frames.
stamp_weapon_oam_impl:
    lda #0
    sta spr_class
@sw_frame:
    lda #$FF
    ldy #0
@sw_hide:
    sta (spr_oam_ptr),y
    iny
    cpy #<(WEAPON_SLOT_CAP * 4)
    bne @sw_hide
    ldx spr_class
    lda PL_CUR_WEAPON
    bne @sw_sg
    lda weapon_frame_first,x
    sta tptr
    lda #0
    sta tptr+1
    asl tptr
    rol tptr+1
    asl tptr
    rol tptr+1
    lda tptr
    clc
    adc #<weapon_oam
    sta tptr
    lda tptr+1
    adc #>weapon_oam
    sta tptr+1
    lda weapon_frame_count,x
    jmp @sw_copy_go
@sw_sg:
    lda shotgun_frame_first,x
    sta tptr
    lda #0
    sta tptr+1
    asl tptr
    rol tptr+1
    asl tptr
    rol tptr+1
    lda tptr
    clc
    adc #<shotgun_oam
    sta tptr
    lda tptr+1
    adc #>shotgun_oam
    sta tptr+1
    lda shotgun_frame_count,x
@sw_copy_go:
    asl
    asl
    sta spr_cells_left
    ldy #0
@sw_copy:
    lda (tptr),y
    sta (spr_oam_ptr),y
    iny
    dec spr_cells_left
    bne @sw_copy
    inc spr_oam_ptr+1
    inc spr_class
    lda spr_class
    cmp #<WEAPON_FRAME_COUNT
    bne @sw_frame
    lda spr_oam_ptr+1
    sec
    sbc #<WEAPON_FRAME_COUNT
    sta spr_oam_ptr+1
    rts

.segment "BSS"
wall_subrun_ram:
    .res WSR_SIZE

sm_wsr_nt    = wall_subrun_ram + wsr_o_nt
sm_wsr_dnt   = wall_subrun_ram + wsr_o_dnt
sm_wsr_bk    = wall_subrun_ram + wsr_o_bk
sm_wsr_exhi  = wall_subrun_ram + wsr_o_exhi
sm_wsr_dex   = wall_subrun_ram + wsr_o_dex
sm_wsr_vstep = wall_subrun_ram + wsr_o_vstep
sm_wsr_end   = wall_subrun_ram + wsr_o_end

.segment "FIXED"

.segment "CODE"
; ---------------------------------------------------------------------------
; open_portal_seg: ultra-fast rasterizer for two-sided portals with NO upper
; and NO lower wall (seg_bhc >= seg_hc and seg_bhf >= seg_hf). Skips ustep,
; uoz, chunk_u, lighting, back-sector interpolators, wall runs, and emit_edges!
; ---------------------------------------------------------------------------
open_portal_seg:
    ; Left-clip ONLY rzh1 if cx1 < 0
    lda cx1+1
    bpl @op_clipped
    lda rzstep
    ora rzstep+1
    beq @op_clipped
    lda #0
    sec
    sbc cx1
    sta mul_b
    lda #0
    sbc cx1+1
    sta mul_b+1
    lda rzstep
    sta mul_a
    lda rzstep+1
    sta mul_a+1
    jsr mul16s16u
    lda rzh1
    clc
    adc mul_r
    sta rzh1
    lda rzh1+1
    adc mul_r+1
    sta rzh1+1
@op_clipped:
    ; Only front ceiling/floor height interpolators needed (bt==t, bb==b)
    lda seg_hc
    jsr mul_h_rzh
    sta ytop_acc
    stx ytop_acc+1
    lda seg_hc
    jsr mul_h_step
    sta ytop_step
    stx ytop_step+1
    lda seg_hf
    jsr mul_h_rzh
    sta ybot_acc
    stx ybot_acc+1
    lda seg_hf
    jsr mul_h_step
    sta ybot_step
    stx ybot_step+1
    lda col_l
    sta cur_col
@op_cl:
    lda cur_col
    cmp col_r
    bcc :+
    rts
:   ldy cur_col
    lda ceil_clip,y
    cmp floor_clip,y
    bcc :+
    jmp @op_adv
:   sta ceil0
    lda floor_clip,y
    sta floor0
    inc cols_drawn
    ; t_row = clamp(10 - clamp60(ytop_acc >> 7), [ceil0, floor0])
    lda ytop_acc
    asl
    lda ytop_acc+1
    rol
    tax
    lda #10
    sec
    sbc clamp60_tbl,x
    tax
    lda clamp_row_tbl,x
    cmp ceil0
    bcs :+
    lda ceil0
:   cmp floor0
    bcc :+
    lda floor0
:   sta t_row
    ; b_row = clamp(10 + clamp60(ybot_acc >> 7), [ceil0, floor0])
    lda ybot_acc
    asl
    lda ybot_acc+1
    rol
    tax
    lda clamp60_tbl,x
    clc
    adc #10
    tax
    lda clamp_row_tbl,x
    cmp ceil0
    bcs :+
    lda ceil0
:   cmp floor0
    bcc :+
    lda floor0
:   sta b_row
    ; Floor & ceiling are pre-filled once/frame: just narrow the clip window!
    ldy cur_col
    lda b_row
    cmp t_row
    bcs @op_clip_ok
    sta ceil_clip,y
    sta floor_clip,y
    jmp @op_close_col
@op_clip_ok:
    lda t_row
    sta ceil_clip,y
    lda b_row
    sta floor_clip,y
    cmp t_row
    bne @op_adv
@op_close_col:
    ldx col_byte_tbl,y
    lda open_mask,x
    and col_nbit_tbl,y
    sta open_mask,x
    inc solid_cnt
@op_adv:
    lda ytop_acc
    clc
    adc ytop_step
    sta ytop_acc
    lda ytop_acc+1
    adc ytop_step+1
    sta ytop_acc+1
    lda ybot_acc
    clc
    adc ybot_step
    sta ybot_acc
    lda ybot_acc+1
    adc ybot_step+1
    sta ybot_acc+1
    inc cur_col
    jmp @op_cl

d_lo_bit:
    .byte $00, $80, $00, $80
d_hi_bit:
    .byte 0, 0, 1, 1

.segment "CODE"

.else

set_period_slice:
    ; Select scale from one projected native texture period, not geometric
    ; wall-part height.  This keeps texel scale stable and allows repetition.
    lda cur_vp
    sta mul_a
    lda rzh1
    sta mul_b
    lda rzh1+1
    sta mul_b+1
    jsr mul8u16u
    lda mul_r+1
    asl
    lda mul_r+2
    rol                 ; projected texture period in screen tile rows
    bne :+
    lda #1
:   ldx #0
@period_reduce:
    cmp #21
    bcc @period_class
    clc
    adc #1
    lsr
    inx
    bne @period_reduce
@period_class:
    stx vshift
    tax
    lda span_class,x
    jsr set_slice
    lda cur_phase       ; normalized 0..255 -> selected baked row
    sta MMC5_MULT_A
    lda eclh
    sta MMC5_MULT_B
    lda MMC5_MULT_A
    sta mtmp
    lda MMC5_MULT_B
    sta mtmp+1
    sta phase_row
    jsr select_vhalf
    rts

select_vhalf:
    ; Sparse 4-pixel shifted variants exist for selected 12/14-row slices.
    lda eclh
    cmp #12
    beq @class12
    cmp #14
    beq :+
    rts
:
    lda cur_tex
    clc
    adc #16
    bne @pointer
@class12:
    lda cur_tex
@pointer:
    tay
    lda vhalf_ptr_lo,y
    sta tptr
    lda vhalf_ptr_hi,y
    beq @no
    sta tptr+1

    ; Static map phase selects the whole/half row.  Projected boundary
    ; fractions are silhouette geometry and must not make texture origins
    ; creep while approaching a wall.
    lda mtmp
    clc
    adc #64
    sta mtmp
    lda mtmp+1
    adc #0
    sta mtmp+1
    cmp eclh
    bcc @normalized
    sbc eclh
    sta mtmp+1
@normalized:
    lda mtmp
    asl
    lda mtmp+1
    rol
    sta mtmp+2
    lsr
    sta phase_row
    lda mtmp+2
    and #1
    beq @no
    lda slice_phase
    asl
    tay
    lda (tptr),y
    sta tile_base
    iny
    lda (tptr),y
    ora emit_lt
    sta exbyte
@no:
    rts

set_slice:              ; A = class index -> tile_base, eclh, exbyte
    cmp cur_mc
    bcc :+
    beq :+
    lda cur_mc
:
    tax                 ; reads through cur_tp/cur_bp for the selected texture
    lda class_h_tbl,x
    sta eclh
    ; phase = (u >> class_pshift) & class_pmask — per-class isotropic
    ; texel widths (CLASS_TW in tilegen): 4..64 texels per column
    lda uacc+1
    ldy class_pshift,x
@sh:
    lsr
    dey
    bne @sh
    and class_pmask,x
    sta slice_phase
    clc
    adc class_base_tbl,x
    tay
    lda (cur_tp),y
    sta tile_base
    lda (cur_bp),y      ; bank bits 0-5 + per-slice ramp in bit 7
    ora emit_lt
    sta exbyte
    rts

emit_wall_run:          ; rows [ers, ere), wrapping one native texture period
    ldy ers
@wrap_row:
    cpy ere
    bcs @wrap_done
    tya
    clc
    adc eob
    bpl :+
    lda #0
:   ldx vshift
    beq :++
:   lsr
    dex
    bne :-
:   clc
    adc phase_row
@wrap_period:
    cmp eclh
    bcc :+
    sbc eclh            ; carry is set by cmp
    jmp @wrap_period
:   clc
    adc tile_base
    sta (dst_nt),y
    lda exbyte
    sta (dst_ex),y
    iny
    jmp @wrap_row
@wrap_done:
    rts

.endif

; ---------------------------------------------------------------------------
; emit_edges: pixel-precision silhouettes.
; ---------------------------------------------------------------------------
emit_edges:
.ifdef E1M1
    lda #EDGE_CODE_BANK
    sta MMC5_PRG_A000
    jsr emit_edges_e1m1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    rts
.else
    lda ew_top
    beq @net
    lda #10
    sec
    sbc vtop
    cmp t_row
    bne @net            ; boundary was clip-adjusted -> no edge
    lda t_row
    cmp ceil0
    beq @net            ; no room above inside the clip window
    bcc @net
    lda ew_top
    cmp #2
    bne :+
    ldy t_row
    dey
    lda edge_top_tile
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #FLAT_BANK
    sta (dst_ex),y
    jmp @net
:   lda ek_top
    beq @net
    lda t_row
    sec
    sbc #1
    tay
    lda #EDGE_TOP_BASE
    clc
    adc ek_top
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #FLAT_BANK
    sta (dst_ex),y
@net:
    lda ew_bot
    beq @neb
    lda vbot
    clc
    adc #10
    cmp b_row
    bne @neb
    lda b_row
    cmp floor0
    bcs @neb
    lda ew_bot
    cmp #2
    bne :+
    ldy b_row
    lda edge_bot_tile
    sta (dst_nt),y
    lda exbyte
    and #$C0
    ora #FLAT_BANK
    sta (dst_ex),y
    jmp @neb
:   lda ek_bot
    beq @neb
    lda b_row
    tay
    lda #EDGE_BOT_BASE
    clc
    adc ek_bot
    sta (dst_nt),y
    lda exbyte
    and #$C0
    ora #FLAT_BANK
    sta (dst_ex),y
@neb:
.endif
    rts

.ifdef E1M1
.segment "FIXED"
; Option C lookup tables: strictly monotonic 8-level Bayer 4x4 luminance curve
; (mean RGB luminance: 162 -> 120 -> 105 -> 82 -> 68 -> 48 -> 38 -> 22)
shade_body_tbl:
    .byte 0, 1, 0, 2, 1, 3, 2, 3
shade_d64_tbl:
    .byte $00, $40, $00, $80, $40, $C0, $80, $C0
shade_lt_tbl:
    .byte $00, $00, $40, $00, $40, $00, $40, $40
; Sector light (0..3) -> base offset into floor_grad_lut / ceil_grad_lut
light_row_off:
    .byte 0, 20, 40, 60

.segment "EDGECODE"
; 256-byte LUT: signed delta A (-128..+127) -> clamp(A, -14, +14) * 8 (6 cyc!)
clamp14_shl3_lut:
    .repeat 15, i
    .byte (i * 8)
    .endrepeat
    .repeat 113
    .byte (14 * 8)
    .endrepeat
    .repeat 114
    .byte <(-14 * 8)
    .endrepeat
    .repeat 14, i
    .byte <((i - 14) * 8)
    .endrepeat

; Map shr4_and7 (0..7) -> min(8 - x, 7) for same-row portal edge fast path
inv8_clamp7_tbl:
    .byte 7, 7, 6, 5, 4, 3, 2, 1

; Shift-adjusted linear fit of clipped diagonal ramp clamp(dl + (dr-dl)*t, 0, 8)
; into baked slope tile endpoints (a, b) in [0..7] (where 7 encodes k=8).
; Input: mtmp+0 = dl (s8), mtmp+1 = dr (s8). Output: mtmp+2 = a, mtmp+3 = b.
edge_ab_from_d:
    lda mtmp+0
    sta mtmp+2
    lda mtmp+1
    sta mtmp+3
    lda mtmp+0
    bpl @dl_ge0
    ; dl < 0: if dr <= 0 too, instant (0,0)!
    lda mtmp+1
    bmi @ret_00
    beq @ret_00
    lda mtmp+0
    eor #$FF
    clc
    adc #1
    lsr
    sta vtmp
    lda mtmp+1
    sec
    sbc vtmp
    sta mtmp+3
    lda #0
    sta mtmp+2
    beq @chk_dr
@ret_00:
    lda #0
    sta mtmp+2
    sta mtmp+3
    rts
@dl_ge0:
    cmp #9
    bcc @chk_dr
    ; dl >= 9: if dr >= 8 too, instant (7,7)!
    lda mtmp+1
    bmi @dl_gt8_go
    cmp #8
    bcs @ret_77
@dl_gt8_go:
    lda mtmp+0
    sec
    sbc #8
    lsr
    clc
    adc mtmp+1
    sta mtmp+3
    lda #7
    sta mtmp+2
    bne @chk_dr
@ret_77:
    lda #7
    sta mtmp+2
    sta mtmp+3
    rts
@chk_dr:
    lda mtmp+1
    bpl @dr_ge0
    eor #$FF
    clc
    adc #1
    lsr
    sta vtmp
    lda mtmp+0
    sec
    sbc vtmp
    sta mtmp+2
    lda #0
    sta mtmp+3
    beq @clamp
@dr_ge0:
    cmp #9
    bcc @clamp
    sec
    sbc #8
    lsr
    clc
    adc mtmp+0
    sta mtmp+2
    lda #7
    sta mtmp+3
@clamp:
    lda mtmp+2
    bpl :+
    lda #0
    beq @a_ok
:   cmp #8
    bcc @a_ok
    lda #7
@a_ok:
    sta mtmp+2
    lda mtmp+3
    bpl :+
    lda #0
    beq @b_ok
:   cmp #8
    bcc @b_ok
    lda #7
@b_ok:
    sta mtmp+3
    rts

; Compute clamped row loop bounds [cur_row .. ere] (inclusive) from signed
; endpoints (rt_dx = R_L, rt_dx+1 = R_R) clipped to unsigned [A = min_lim .. X = max_lim].
; Returns C clear if non-empty, C set if empty (skip loop).
ee_clamp_range:
    sta ers                 ; min_lim (unsigned 0..19)
    stx ere                 ; max_lim (unsigned 0..19)
    ; Signed compare rt_dx vs rt_dx+1 -> min in A, max in X
    lda rt_dx
    sec
    sbc rt_dx+1
    bvc :+
    eor #$80
:   bmi @rl_le_rr
    lda rt_dx+1             ; R_min = R_R
    ldx rt_dx               ; R_max = R_L
    jmp @got_mm
@rl_le_rr:
    lda rt_dx               ; R_min = R_L
    ldx rt_dx+1             ; R_max = R_R
@got_mm:
    ; Clamp R_min up to ers (>= 0)
    ora #0
    bmi @use_min_lim
    cmp ers
    bcs @rmin_ok
@use_min_lim:
    lda ers
@rmin_ok:
    sta cur_row
    ; Clamp R_max down to ere
    txa
    bmi @empty              ; R_max < 0 -> entirely above screen
    cmp ere
    bcc @rmax_ok
    lda ere
@rmax_ok:
    sta ere
    cmp cur_row
    bcc @empty              ; R_max < R_min -> empty
    clc
    rts
@empty:
    sec
    rts

; ---------------------------------------------------------------------------
; emit_edges_e1m1: multi-row shift-adjusted diagonal silhouette edge tracing
; for outer top/bottom edges + sloped portal upper lintel & lower step edges.
; Uses zero extra CHR tiles; fast-paths flat/same-row columns with zero overhead.
; ---------------------------------------------------------------------------
slope_top_near_tbl:
    .byte SLOPE_TOP_NEAR_3, SLOPE_TOP_NEAR_2, SLOPE_TOP_NEAR_1

ee_write_top_tile:          ; Y = row, mtmp+2 = a (0..7), mtmp+3 = b (0..7)
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    sta vtmp                ; (a<<3)|b in 0..63
    cpy #3
    bcs @top_dark
    ; Rows 0..2: exact pixel-matched ceiling banks (63, 62, 10) for cool & warm!
    lda edge_top_ex
    bmi @top_near_cool
    and #$40
    bne @top_nw_dark
    lda edge_top_d64
    bmi @top_nw_dark
    lda #$80
    bne @top_nw_put
@top_nw_dark:
    lda #$C0
@top_nw_put:
    ora vtmp
    sta (dst_nt),y
    lda slope_top_near_tbl,y
    ora #$C0                ; Palette 3: warm wall + exact dithered ceiling
    sta (dst_ex),y
    rts
@top_near_cool:
    lda edge_top_d64
    bmi @top_nc_dark
    lda #$00
    beq @top_nc_put
@top_nc_dark:
    lda #$40
@top_nc_put:
    ora vtmp
    sta (dst_nt),y
    lda slope_top_near_tbl,y
    ora #$80                ; Palette 2: cool wall + exact dithered ceiling
    sta (dst_ex),y
    rts
@top_dark:
    lda vtmp
    ora edge_top_d64
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #SLOPE_TOP_BANK
    sta (dst_ex),y
    rts

ee_write_bot_tile:          ; Y = row, mtmp+2 = a (0..7), mtmp+3 = b (0..7)
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    sta vtmp                ; (a<<3)|b in 0..63
    tya
    clc
    adc fl_thr
    tax
    lda floor_grad_lut,x
    sec
    sbc #FLOOR_GRAD_BASE    ; fl_lvl in 0..9
    cmp #2
    bcc @bot_dark           ; fl_lvl 0..1 (rows 10..11, near-black) -> Bank 9
    sec
    sbc #2                  ; 0..7 -> Banks 1..8 (exact match for rows 12..19!)
    clc
    adc #SLOPE_BOT_COOL_0
    pha
    lda wall_ex_hi
    bmi @bot_cool
    and #$40
    bne @bot_w_dark
    lda wall_d64
    bmi @bot_w_dark
    lda #$80
    bne @bot_w_put
@bot_w_dark:
    lda #$C0
@bot_w_put:
    ora vtmp
    sta (dst_nt),y
    pla
    ora #$C0                ; Palette 3: warm wall + exact gray/nukage floor!
    sta (dst_ex),y
    rts
@bot_cool:
    lda wall_d64
    bmi @bot_c_dark
    lda #$00
    beq @bot_c_put
@bot_c_dark:
    lda #$40
@bot_c_put:
    ora vtmp
    sta (dst_nt),y
    pla
    ora #$80                ; Palette 2: cool wall + exact gray/nukage floor!
    sta (dst_ex),y
    rts
@bot_dark:
    lda vtmp
    ora wall_d64
    sta (dst_nt),y
    lda wall_ex_hi
    and #$C0
    ora #SLOPE_BOT_WARM     ; Bank 9: dark AO silhouette (rows 10..11)
    sta (dst_ex),y
    rts

emit_edges_e1m1:
    ; ================= 1. OUTER TOP EDGE =================
    lda ew_top
    bne :+
    jmp @do_bot
:   cmp #2
    bne @top_sloped
    ; Zero-row portal upper sliver (flat strip)
    lda #10
    sec
    sbc vtop
    cmp t_row
    beq :+
    jmp @do_bot
:   lda t_row
    cmp ceil0
    beq @do_bot_j
    bcc @do_bot_j
    ldy t_row
    dey
    lda edge_top_tile
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #FLAT_BANK
    sta (dst_ex),y
@do_bot_j:
    jmp @do_bot

@top_sloped:
    ; Compute vtop_next = clamp60_tbl[ytop_next >> 7]
    lda ytop_next
    asl
    lda ytop_next+1
    rol
    tax
    lda clamp60_tbl,x
    sta vmask               ; vtop_next
    cmp vtop
    bne @top_multirow
    ; --- Same-row fast path (~75% of columns) ---
    lda #10
    sec
    sbc vtop
    cmp t_row
    bne @do_bot_j
    lda t_row
    cmp ceil0
    beq @do_bot_j
    bcc @do_bot_j
    ldx ytop_next
    lda shr4_and7_tbl,x
    sta mtmp+3
    ora ek_top
    beq @do_bot_j
    lda ek_top
    sta mtmp+2
    ldy t_row
    dey
    jsr ee_write_top_tile
    jmp @do_bot

@top_multirow:
    ; Fast off-screen reject: both vtop and vtop_next >= 10 -> R_L,R_R < 0
    cmp #10
    bcc @top_mr_go
    lda vtop
    cmp #10
    bcs @do_bot_j
@top_mr_go:
    ; --- Multi-row diagonal top edge tracing ---
    lda #9
    sec
    sbc vtop
    sta rt_dx               ; R_L = 9 - vtop
    lda #9
    sec
    sbc vmask
    sta rt_dx+1             ; R_R = 9 - vtop_next
    lda ek_top
    sta rt_dy               ; ek_L
    ldx ytop_next
    lda shr4_and7_tbl,x
    sta rt_dy+1             ; ek_R
    ; Max inclusive row = (two_sided ? bt_row : b_row) - 1
    lda two_sided
    beq :+
    lda bt_row
    jmp @top_lim
:   lda b_row
@top_lim:
    beq @do_bot_j
    sec
    sbc #1
    tax
    lda ceil0
    jsr ee_clamp_range
    bcc :+
    jmp @do_bot
:
@top_loop:
    lda cur_row
    sec
    sbc rt_dx
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy
    sta mtmp+0              ; dl = (R - R_L)*8 + ek_L
    lda cur_row
    sec
    sbc rt_dx+1
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy+1
    sta mtmp+1              ; dr = (R - R_R)*8 + ek_R
    jsr edge_ab_from_d
    ldy cur_row
    lda mtmp+2
    ora mtmp+3
    bne @top_nz
    ; (0,0): erase protruding square wall tile back to ceiling if R >= t_row
    cpy t_row
    bcc @top_next
    tya
    clc
    adc fl_thr
    tax
    lda ceil_grad_lut,x
    sta (dst_nt),y
    lda #CEIL_EX
    sta (dst_ex),y
    jmp @top_next
@top_nz:
    lda mtmp+2
    and mtmp+3
    cmp #7
    bne @top_slope_wr
    ; (7,7): fill full wall if R < t_row, else keep textured VQ tile!
    cpy t_row
    bcs @top_next
@top_slope_wr:
    jsr ee_write_top_tile
@top_next:
    inc cur_row
    lda cur_row
    cmp ere
    bcc @top_loop
    beq @top_loop

    ; ================= 2. OUTER BOTTOM EDGE =================
@do_bot:
    lda ew_bot
    bne :+
    jmp @do_portal_edges
:   lda ybot_next
    asl
    lda ybot_next+1
    rol
    tax
    lda clamp60_tbl,x
    sta vmask               ; vbot_next
    cmp vbot
    bne @bot_multirow
    ; --- Same-row fast path (~75% of columns) ---
    lda vbot
    clc
    adc #10
    cmp b_row
    bne @dp_j
    lda b_row
    cmp floor0
    bcs @dp_j
    ldx ybot_next
    lda shr4_and7_tbl,x
    sta mtmp+3
    ora ek_bot
    beq @dp_j
    lda ek_bot
    sta mtmp+2
    ldy b_row
    jsr ee_write_bot_tile
@dp_j:
    jmp @do_portal_edges

@bot_multirow:
    ; Fast off-screen reject: both vbot and vbot_next >= 10 -> R_L,R_R >= 20
    cmp #10
    bcc @bot_mr_go
    lda vbot
    cmp #10
    bcs @dp_j
@bot_mr_go:
    ; --- Multi-row diagonal bottom edge tracing ---
    lda vbot
    clc
    adc #10
    sta rt_dx               ; R_L = 10 + vbot
    lda vmask
    clc
    adc #10
    sta rt_dx+1             ; R_R = 10 + vbot_next
    lda ek_bot
    sta rt_dy               ; ek_L
    ldx ybot_next
    lda shr4_and7_tbl,x
    sta rt_dy+1             ; ek_R
    lda floor0
    beq @dp_j
    sec
    sbc #1
    tax                     ; max_lim = floor0 - 1
    lda two_sided
    beq :+
    lda bb_row              ; min_lim = bb_row (portal lower wall)
    jmp @bot_lim
:   lda t_row               ; min_lim = t_row (solid wall)
@bot_lim:
    jsr ee_clamp_range
    bcs @dp_j
@bot_loop:
    lda rt_dx
    sec
    sbc cur_row
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy
    sta mtmp+0              ; dl = (R_L - R)*8 + ek_L
    lda rt_dx+1
    sec
    sbc cur_row
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy+1
    sta mtmp+1              ; dr = (R_R - R)*8 + ek_R
    jsr edge_ab_from_d
    ldy cur_row
    lda mtmp+2
    ora mtmp+3
    bne @bot_nz
    ; (0,0): erase protruding square wall tile back to floor if R < b_row
    cpy b_row
    bcs @bot_next
    tya
    clc
    adc fl_thr
    tax
    lda floor_grad_lut,x
    sta (dst_nt),y
    lda #FLOOR_EX
    sta (dst_ex),y
    jmp @bot_next
@bot_nz:
    lda mtmp+2
    and mtmp+3
    cmp #7
    bne @bot_slope_wr
    ; (7,7): fill full wall if R >= b_row, else keep textured VQ tile!
    cpy b_row
    bcc @bot_next
@bot_slope_wr:
    jsr ee_write_bot_tile
@bot_next:
    inc cur_row
    lda cur_row
    cmp ere
    bcc @bot_loop
    beq @bot_loop

    ; ================= 3. PORTAL INTERIOR SLOPED EDGES =================
@do_portal_edges:
    lda two_sided
    bne :+
    rts
:   ; 3A. Upper lintel bottom edge (strictly inside [t_row .. bt_row - 1])
    lda ew_top
    cmp #1
    bne @do_pbot_j
    lda t_row
    cmp bt_row
    bcs @do_pbot_j
    lda btop_step
    ora btop_step+1
    bne :+
@do_pbot_j:
    jmp @do_pbot
:   lda btop_acc
    clc
    adc btop_step
    sta mul_a
    lda btop_acc+1
    adc btop_step+1
    sta mul_a+1
    lda mul_a
    asl
    lda mul_a+1
    rol
    tax
    lda clamp60_tbl,x
    sta vmask               ; vbtop_next
    cmp vbtop
    bne @ptop_multirow
    ; --- Same-row fast path for portal upper lintel ---
    lda #9
    sec
    sbc vbtop
    bmi @do_pbot_j
    cmp t_row
    bcc @do_pbot_j
    cmp bt_row
    bcs @do_pbot_j
    tay
    ldx btop_acc
    lda shr4_and7_tbl,x
    tax
    lda inv8_clamp7_tbl,x
    sta mtmp+2
    ldx mul_a
    lda shr4_and7_tbl,x
    tax
    lda inv8_clamp7_tbl,x
    sta mtmp+3
    and mtmp+2
    cmp #7
    beq @do_pbot_j
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    ora edge_top_d64
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #SLOPE_BOT_WARM
    sta (dst_ex),y
    jmp @do_pbot
@ptop_multirow:
    lda #9
    sec
    sbc vbtop
    sta rt_dx               ; R_L = 9 - vbtop
    lda #9
    sec
    sbc vmask
    sta rt_dx+1             ; R_R = 9 - vbtop_next
    ldx btop_acc
    lda #8
    sec
    sbc shr4_and7_tbl,x
    sta rt_dy               ; ek_L = 8 - ek_btop
    ldx mul_a
    lda #8
    sec
    sbc shr4_and7_tbl,x
    sta rt_dy+1             ; ek_R = 8 - ek_btop_next
    ldx bt_row
    dex
    lda t_row
    jsr ee_clamp_range
    bcs @do_pbot
@ptop_loop:
    lda rt_dx
    sec
    sbc cur_row
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy
    sta mtmp+0
    lda rt_dx+1
    sec
    sbc cur_row
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy+1
    sta mtmp+1
    jsr edge_ab_from_d
    lda mtmp+2
    and mtmp+3
    cmp #7
    beq @ptop_next          ; full wall -> keep textured VQ tile
    ldy cur_row
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    ora edge_top_d64
    sta (dst_nt),y
    lda edge_top_ex
    and #$C0
    ora #SLOPE_BOT_WARM     ; wall above, dark doorway shadow below
    sta (dst_ex),y
@ptop_next:
    inc cur_row
    lda cur_row
    cmp ere
    bcc @ptop_loop
    beq @ptop_loop

@do_pbot:
    ; 3B. Lower step top edge (strictly inside [bb_row .. b_row - 1])
    lda ew_bot
    cmp #1
    bne @pdone_j
    lda bb_row
    cmp b_row
    bcs @pdone_j
    lda bbot_step
    ora bbot_step+1
    bne :+
@pdone_j:
    rts
:   lda bbot_acc
    clc
    adc bbot_step
    sta mul_a
    lda bbot_acc+1
    adc bbot_step+1
    sta mul_a+1
    lda mul_a
    asl
    lda mul_a+1
    rol
    tax
    lda clamp60_tbl,x
    sta vmask               ; vbbot_next
    cmp vbbot
    bne @pbot_multirow
    ; --- Same-row fast path for portal lower step ---
    lda vbbot
    clc
    adc #10
    cmp bb_row
    bcc @pdone_j
    cmp b_row
    bcs @pdone_j
    tay
    ldx bbot_acc
    lda shr4_and7_tbl,x
    tax
    lda inv8_clamp7_tbl,x
    sta mtmp+2
    ldx mul_a
    lda shr4_and7_tbl,x
    tax
    lda inv8_clamp7_tbl,x
    sta mtmp+3
    and mtmp+2
    cmp #7
    beq @pdone_j
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    ora wall_d64
    sta (dst_nt),y
    lda wall_ex_hi
    and #$C0
    ora #SLOPE_TOP_BANK
    sta (dst_ex),y
    rts
@pbot_multirow:
    lda vbbot
    clc
    adc #10
    sta rt_dx               ; R_L = 10 + vbbot
    lda vmask
    clc
    adc #10
    sta rt_dx+1             ; R_R = 10 + vbbot_next
    ldx bbot_acc
    lda #8
    sec
    sbc shr4_and7_tbl,x
    sta rt_dy               ; ek_L = 8 - ek_bbot
    ldx mul_a
    lda #8
    sec
    sbc shr4_and7_tbl,x
    sta rt_dy+1             ; ek_R = 8 - ek_bbot_next
    ldx b_row
    dex
    lda bb_row
    jsr ee_clamp_range
    bcs @pdone
@pbot_loop:
    lda cur_row
    sec
    sbc rt_dx
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy
    sta mtmp+0
    lda cur_row
    sec
    sbc rt_dx+1
    tax
    lda clamp14_shl3_lut,x
    clc
    adc rt_dy+1
    sta mtmp+1
    jsr edge_ab_from_d
    lda mtmp+2
    and mtmp+3
    cmp #7
    beq @pbot_next          ; full wall -> keep textured VQ tile
    ldy cur_row
    lda mtmp+2
    asl
    asl
    asl
    ora mtmp+3
    ora wall_d64
    sta (dst_nt),y
    lda wall_ex_hi
    and #$C0
    ora #SLOPE_TOP_BANK     ; wall below, dark step shadow above
    sta (dst_ex),y
@pbot_next:
    inc cur_row
    lda cur_row
    cmp ere
    bcc @pbot_loop
    beq @pbot_loop
@pdone:
    rts
.segment "CODE"
.else
light_sh:
    .byte $00, $40, $80, $C0

class_h_tbl:
    .byte 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 16, 20

; per-class phase extraction (texel width tw: phases = 64/tw,
; shift = log2(tw) - 2 + 3? no: phase = (uacc16 >> (8 + log2(tw))) via
; uacc+1 >> (log2(tw))... values below are lsr counts on uacc+1 hi byte)
class_pshift:           ; uacc+1 >> n (tw=4:2, 8:3, 16:4, 32:5, 64:5)
    .byte 5, 5, 5, 4, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2
class_pmask:            ; phases-1
    .byte 0, 1, 1, 3, 3, 3, 3, 7, 7, 7, 15, 15, 15, 15
class_base_tbl:         ; cumulative phase counts per class
    .byte 0, 1, 3, 5, 9, 13, 17, 21, 29
    .byte 37, 45, 61, 77, 93

span_class:             ; screen-row span -> smallest class >= span
    .byte 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10, 11, 11, 12, 12, 13, 13, 13, 13
.endif

; sector light -> first floor row at light-0 distance (z = 656/(row-10)
; through the 96/160/288 light bands; light-3 sectors are dark throughout)
fl_thr_tbl:
    .byte 13, 15, 17, 32

; compose-buffer column base addresses: [buf*32 + col] -> NT shadow + col*20
colbase_lo:
    .repeat 32, c
    .byte <(BUFA_NT + c*VIEW_ROWS)
    .endrepeat
    .repeat 32, c
    .byte <(BUFB_NT + c*VIEW_ROWS)
    .endrepeat
colbase_hi:
    .repeat 32, c
    .byte >(BUFA_NT + c*VIEW_ROWS)
    .endrepeat
    .repeat 32, c
    .byte >(BUFB_NT + c*VIEW_ROWS)
    .endrepeat
