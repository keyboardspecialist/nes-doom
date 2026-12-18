; BSP traversal v2: iterative front-to-back walk with an explicit stack.
;
; Node record (12B): px,py,pdx,pdy (s11.4), c0_idx, c0_isleaf, c1_idx,
; c1_isleaf. point_on_side: cross = (camx-px)*pdy - (camy-py)*pdx; side 0
; when >= 0 (identical to Doom's R_PointOnSide, so WAD child order is kept).
; Seg indices are 16-bit (E1M1-sized maps); node/subsector indices are bytes.
; find_sector locates the camera's subsector for eye-height computation.
.include "zeropage.inc"
.include "mmc5.inc"
.include "globals.inc"

.ifdef E1M1
.import draw_subsector_things
.endif

.import mul16s, do_seg, atan2_pg, angcol_tbl
.import ge_mask0, ge_mask1, ge_mask2, ge_mask3
.import le_mask0, le_mask1, le_mask2, le_mask3
.ifdef FULL_E1M1
.import map_segs0, map_segs1, map_nodes, SEG_BANK_SPLIT
.export load_seg_rest
.else
.import map_segs, map_nodes
.endif
.import ss_first_lo, ss_first_hi, ss_count, ss_sector
.import ss_bx1, ss_by1, ss_bx2, ss_by2
.import MAP_ROOT_NODE, REJECT_ROWB, reject_tbl
.ifdef E1M1
.import MAP_NODE_COUNT, pvs_bank, pvs_ptr_lo, pvs_ptr_hi
.export pvs_ensure_ss, prefill_back_buf
cam_oct_mask = rj_ptr
pvs_tmp      = rj_ptr+1
.endif
.export render_bsp, find_sector, find_subsector, load_seg, ceil_clip, floor_clip
.export range_open

.segment "BSS"
ceil_clip:  .res 32
floor_clip: .res 32
bsp_stack:  .res 64         ; 32 entries x (idx, isleaf)
.ifdef FULL_E1M1
wall_record: .res 12
.endif
.ifdef E1M1
pvs_ss_oct:       .res 256  ; 8-bit octant visibility mask per subsector (0..236)
pvs_node_oct:     .res 256  ; bottom-up propagated octant mask per BSP node
pvs_ss_seg_mask:  .res 256  ; per-subsector visible front-facing seg bitmask
pvs_cached_ss_p1: .res 1    ; cached (cam_ss + 1); 0 on cold boot forces build
.endif

.segment "CODE"

; ---------------------------------------------------------------------------
; bsp_node_ptr: tptr = &map_nodes[bsp_node]  (16-byte records)
; Must not touch $8000 (LUT00) because door.s calls find_subsector from DOORCODE.
; ---------------------------------------------------------------------------
bsp_node_ptr:
.ifdef FULL_E1M1
    lda #MAP_GEOM_BANK
    sta MMC5_PRG_A000
.endif
    lda bsp_node
    lsr
    lsr
    lsr
    lsr
    sta tptr+1
    lda bsp_node
    asl
    asl
    asl
    asl
    clc
    adc #<map_nodes
    sta tptr
    lda tptr+1
    adc #>map_nodes
    sta tptr+1
    rts

; ---------------------------------------------------------------------------
; range_open: X = left col (0..31), Y = right col (0..31, inclusive).
; Returns C clear if ANY column in [X..Y] is still open, C set if all solid.
; ---------------------------------------------------------------------------
range_open:
    lda ge_mask0,x
    and le_mask0,y
    and open_mask+0
    bne @is_open
    lda ge_mask1,x
    and le_mask1,y
    and open_mask+1
    bne @is_open
    lda ge_mask2,x
    and le_mask2,y
    and open_mask+2
    bne @is_open
    lda ge_mask3,x
    and le_mask3,y
    and open_mask+3
    bne @is_open
    sec
    rts
@is_open:
    clc
    rts

; ---------------------------------------------------------------------------
; bbox_cull (Doom's R_CheckBBox): C set = cull the subtree — its two
; silhouette corners subtend an angle range that is either entirely outside
; the view frustum or covered by already-solid screen columns. Runs on
; page-byte bbox coords (bb_x1..bb_y2) via atan2_pg: two 8x8 hardware
; products total, no mul16s. Corners are expanded 1 page outward (bbox max
; edges are floor-truncated by the converter) so every error is outward.
; Keeps (C clear) when the camera is inside or within 4 pages of the box.
; Precomputed BBOX_REG_CULL[region] rejects entire behind-camera regions in 6 cyc.
; ---------------------------------------------------------------------------
bbox_cull:
    ; camera region: cx/cy in 0..2 per axis -> region = cy*3 + cx
    ldx #0
    lda px+1
    cmp bb_x1
    bcc @gotx           ; west
    inx
    cmp bb_x2
    bcc @gotx           ; inside span
    beq @gotx
    inx                 ; east
@gotx:
    ldy #0
    lda py+1
    cmp bb_y1
    bcc @goty           ; south
    iny
    cmp bb_y2
    bcc @goty
    beq @goty
    iny                 ; north
@goty:
    tya
    asl
    sta rt_acc
    tya
    clc
    adc rt_acc
    sta rt_acc
    txa
    clc
    adc rt_acc
    cmp #4
    bne :+
    clc                 ; camera inside the box: never cull
    rts
:   tax                 ; X = region 0..8 (4 excluded)
    lda BBOX_REG_CULL,x
    beq :+
    sec                 ; entire region strictly outside FOV -> instant cull!
    rts
:   ; left silhouette corner -> angle (inline expand: 0->min-1, 1->max+1)
    lda bbc_xl,x
    beq @xl0
    lda bb_x2
    clc
    adc #1
    sec
    sbc px+1
    jmp @xl_done
@xl0:
    lda bb_x1
    clc                 ; C=0 -> bb_x1 - px+1 - 1
    sbc px+1
@xl_done:
    sta mtmp+2
    lda bbc_yl,x
    beq @yl0
    lda bb_y2
    clc
    adc #1
    sec
    sbc py+1
    jmp @yl_done
@yl0:
    lda bb_y1
    clc
    sbc py+1
@yl_done:
    sta mtmp+3
    stx rt_acc          ; atan2_pg clobbers X
    jsr atan2_pg
    bcc :+
    jmp @keep           ; too close for page precision: keep
:   sta seg_a1
    ldx rt_acc
    ; right silhouette corner -> angle
    lda bbc_xr,x
    beq @xr0
    lda bb_x2
    clc
    adc #1
    sec
    sbc px+1
    jmp @xr_done
@xr0:
    lda bb_x1
    clc
    sbc px+1
@xr_done:
    sta mtmp+2
    lda bbc_yr,x
    beq @yr0
    lda bb_y2
    clc
    adc #1
    sec
    sbc py+1
    jmp @yr_done
@yr0:
    lda bb_y1
    clc
    sbc py+1
@yr_done:
    sta mtmp+3
    jsr atan2_pg
    bcs @keep
    sta seg_a2
    ; same frustum-clip + occlusion scan shape as the do_seg angle gate
    lda seg_a1
    sec
    sbc seg_a2
    sta pf_span
    ; a box subtending ~180deg (camera hugging a long box) breaks the clip
    ; arithmetic below (page-corner error inflates span past 128) -> keep
    cmp #124
    bcc :+
    jmp @keep
:   lda seg_a1
    sec
    sbc pang+1
    clc
    adc #PF_CLIP
    cmp #2*PF_CLIP+1
    bcc @b1ok
    sec
    sbc #2*PF_CLIP
    sec
    sbc #4
    bcc @b1cl
    cmp pf_span
    bcc @b1cl
    sec                 ; entirely off the left / behind
    rts
@b1cl:
    lda #2*PF_CLIP
@b1ok:
    sta pf_c
    lda seg_a2
    sec
    sbc pang+1
    clc
    adc #PF_CLIP
    cmp #2*PF_CLIP+1
    bcc @b2ok
    eor #$FF
    sec
    sbc #3              ; (256 - idx2) - 4
    bcc @b2cl
    cmp pf_span
    bcc @b2cl
    sec                 ; entirely off the right
    rts
@b2cl:
    lda #0
@b2ok:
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
    jmp range_open      ; C clear = open (keep), C set = all solid (cull)
@keep:
    clc
    rts

; silhouette corner selectors per camera region (region 4 = inside, unused)
bbc_xl: .byte 0, 0, 0, 0, 0, 1, 1, 1, 1
bbc_yl: .byte 1, 0, 0, 1, 0, 0, 1, 1, 0
bbc_xr: .byte 1, 1, 1, 0, 0, 1, 0, 0, 0
bbc_yr: .byte 0, 0, 1, 0, 0, 1, 0, 1, 1

; ---------------------------------------------------------------------------
; node_side: computes the camera's side of node at tptr.
; Returns Y = 8 (side 0) or 10 (side 1) = offset of the NEAR child pair.
; ---------------------------------------------------------------------------
node_side:
    inc nodes_visited
    ; Most Doom BSP partitions are axis-aligned. Check pdx/pdy == 0 BEFORE
    ; subtracting unused coordinates so axis-aligned nodes do only one 16-bit sub.
    ldy #4
    lda (tptr),y
    iny
    ora (tptr),y
    beq @vertical
    ldy #6
    lda (tptr),y
    iny
    ora (tptr),y
    beq @horizontal
    bne @diagonal
@vertical:
    ldy #6              ; malformed zero-length partition still has cross=0
    lda (tptr),y
    iny
    ora (tptr),y
    beq @side0
    ldy #0
    lda px
    sec
    sbc (tptr),y
    sta rt_dx
    iny
    lda px+1
    sbc (tptr),y
    sta rt_dx+1
    ora rt_dx
    beq @side0
    ldy #7
    lda rt_dx+1
    eor (tptr),y
    bmi @side1
    bpl @side0
@horizontal:
    ldy #2
    lda py
    sec
    sbc (tptr),y
    sta rt_dy
    iny
    lda py+1
    sbc (tptr),y
    sta rt_dy+1
    ora rt_dy
    beq @side0
    ldy #5
    lda rt_dy+1
    eor (tptr),y
    bmi @side0           ; negative product -> positive negated cross
    bpl @side1
@side0:
    ldy #8
    rts
@side1:
    ldy #10
    rts
@diagonal:
    ; Diagonal partition: compute both dx and dy
    ldy #0
    lda px
    sec
    sbc (tptr),y
    sta rt_dx
    iny
    lda px+1
    sbc (tptr),y
    sta rt_dx+1
    iny
    lda py
    sec
    sbc (tptr),y
    sta rt_dy
    iny
    lda py+1
    sbc (tptr),y
    sta rt_dy+1
    ; dx * pdy
    ldy #6
    lda (tptr),y
    sta mul_b
    iny
    lda (tptr),y
    sta mul_b+1
    lda rt_dx
    sta mul_a
    lda rt_dx+1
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
    ; dy * pdx
    ldy #4
    lda (tptr),y
    sta mul_b
    iny
    lda (tptr),y
    sta mul_b+1
    lda rt_dy
    sta mul_a
    lda rt_dy+1
    sta mul_a+1
    jsr mul16s
    ; sign of cross = P1 - P2 (P1 lo16 in rt_acc; bytes 2,3 pushed, 2 first;
    ; PLA preserves carry)
    lda rt_acc
    sec
    sbc mul_r
    lda rt_acc+1
    sbc mul_r+1
    pla                 ; P1 byte 3
    tax
    pla                 ; P1 byte 2
    sbc mul_r+2
    txa
    sbc mul_r+3
    bpl @side0
    bmi @side1

; ---------------------------------------------------------------------------
render_bsp:
    ldy #31
    lda #0
@ic:
    sta ceil_clip,y
    dey
    bpl @ic
    ldy #31
    lda #VIEW_ROWS
@if:
    sta floor_clip,y
    dey
    bpl @if
    lda #0
    sta solid_cnt
    sta bsp_sp
    sta bsp_leaf
    lda #$FF
    sta open_mask+0
    sta open_mask+1
    sta open_mask+2
    sta open_mask+3
    lda #<MAP_ROOT_NODE
    sta bsp_node
.ifdef E1M1
    ; 64-bin conservative 2/3-octant camera FOV mask indexed by ((pang_hi+2)>>2)
    lda pang+1
    clc
    adc #2
    lsr
    lsr
    tax
    lda cam_oct_mask_tbl,x
    sta cam_oct_mask
.endif
@walk:
    lda bsp_leaf
    beq @node
    jmp @leaf
@node:
.ifdef E1M1
    ; Precomputed subsector-octant PVS: instant 9-cycle subtree reject!
    ldx bsp_node
    lda pvs_node_oct,x
    and cam_oct_mask
    bne :+
    jmp @pop
:   jsr bsp_node_ptr
    ; Check both children against PVS before node_side (200 cyc).
    ; If only one child is PVS-visible in this octant, descend directly!
    ldy #8
    lda (tptr),y            ; c0_idx
    tax
    iny
    lda (tptr),y            ; c0_isleaf
    beq @pvs_c0_n
    lda pvs_ss_oct,x
    jmp @pvs_c0_m
@pvs_c0_n:
    lda pvs_node_oct,x
@pvs_c0_m:
    and cam_oct_mask
    sta pvs_tmp             ; nonzero iff c0 visible
    ldy #10
    lda (tptr),y            ; c1_idx
    tax
    iny
    lda (tptr),y            ; c1_isleaf
    beq @pvs_c1_n
    lda pvs_ss_oct,x
    jmp @pvs_c1_m
@pvs_c1_n:
    lda pvs_node_oct,x
@pvs_c1_m:
    and cam_oct_mask
    beq @pvs_only_c0        ; c1 invisible -> c0 must be visible (node was!)
    lda pvs_tmp
    beq @pvs_only_c1        ; c0 invisible -> descend straight to c1!
    ; Both children visible in PVS: once >=4 columns are solid, cull occluded
    ; subtrees with one bbox_cull instead of descending into hidden leaves.
    lda solid_cnt
    cmp #4
    bcc @pvs_do_ns
    ldy #12
    lda (tptr),y
    sta bb_x1
    iny
    lda (tptr),y
    sta bb_y1
    iny
    lda (tptr),y
    sta bb_x2
    iny
    lda (tptr),y
    sta bb_y2
    jsr bbox_cull
    bcc @pvs_do_ns
    jmp @pop
@pvs_do_ns:
    ; Run node_side for exact front-to-back order
    jsr node_side
    jmp @push_split
@pvs_only_c0:
    ldy #8
    lda (tptr),y
    sta bsp_node
    iny
    lda (tptr),y
    sta bsp_leaf
    jmp @walk
@pvs_only_c1:
    ldy #10
    lda (tptr),y
    sta bsp_node
    iny
    lda (tptr),y
    sta bsp_leaf
    jmp @walk
@push_split:
.else
    jsr bsp_node_ptr
    ldy #12             ; subtree bbox -> zp for the shared cull
    lda (tptr),y
    sta bb_x1
    iny
    lda (tptr),y
    sta bb_y1
    iny
    lda (tptr),y
    sta bb_x2
    iny
    lda (tptr),y
    sta bb_y2
    jsr bbox_cull
    bcc :+
    jmp @pop            ; whole subtree outside the view
:   jsr node_side
.endif
    ; push far child (the pair at Y^2), descend into near
    lda (tptr),y
    pha                 ; near idx
    iny
    lda (tptr),y
    pha                 ; near isleaf
    tya
    eor #%00000010      ; 9^2=11, 11^2=9 -> other pair's isleaf slot
    tay
    ldx bsp_sp
    lda (tptr),y
    sta bsp_stack+1,x   ; far isleaf
    dey
    lda (tptr),y
    sta bsp_stack,x     ; far idx
    inx
    inx
    stx bsp_sp
    pla
    sta bsp_leaf
    pla
    sta bsp_node
    jmp @walk
@leaf:
    ldx bsp_node
    jsr draw_subsector
    lda solid_cnt
    cmp #VIEW_COLS
    bcs @done
@pop:
    lda bsp_sp
    beq @done
    sec
    sbc #2
    sta bsp_sp
    tax
    lda bsp_stack,x
    sta bsp_node
    lda bsp_stack+1,x
    sta bsp_leaf
    jmp @walk
@done:
    rts

; ---------------------------------------------------------------------------
draw_subsector:         ; X = subsector index
.ifdef E1M1
    ; Precomputed subsector-octant PVS check (9 cycles; replaces WAD REJECT)
    lda pvs_ss_oct,x
    and cam_oct_mask
    bne :+
    rts
:
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
.else
    ; WAD REJECT: skip the whole subsector if its sector is precomputed as
    ; invisible from the camera's sector (rj_ptr set in render_frame)
    lda ss_sector,x
    pha
    lsr
    lsr
    lsr
    tay
    lda (rj_ptr),y
    sta rt_acc
    pla
    and #7
    tay
    lda bit_tbl,y
    and rt_acc
    beq :+
    rts
:
.endif
    ; leaf-level bbox cull: on E1M1, tight 2/3-octant PVS already culled
    ; out-of-FOV leaves, so only run leaf bbox_cull once >=4 cols are solid!
.ifdef E1M1
    lda solid_cnt
    cmp #4
    bcc @skip_leaf_bbox
.endif
    lda ss_bx1,x
    sta bb_x1
    lda ss_by1,x
    sta bb_y1
    lda ss_bx2,x
    sta bb_x2
    lda ss_by2,x
    sta bb_y2
    txa
    pha
    jsr bbox_cull
    pla
    tax
    bcc :+
    rts
:
@skip_leaf_bbox:
.ifdef E1M1
    txa
    pha
    jsr draw_subsector_things
    pla
    tax
    lda pvs_ss_seg_mask,x
    sta pvs_tmp             ; sticky-bit7 visible seg bitmask for this subsector
.endif
    lda ss_first_lo,x
    sta ss_idx
    lda ss_first_hi,x
    sta ss_idx_hi
    lda ss_count,x
    sta ss_n
.ifdef FULL_E1M1
    ; Compute seg ROM pointer & bank ONCE for the subsector, then stream +12
    ; per seg and copy only the 4 vertex bytes before do_seg's angle gate.
    jsr init_seg_stream
@sl:
    ; Precomputed seg-mask PVS: skip always-backfacing / 1-sided-occluded segs
    ; in 13 cycles before bank-switching, copying wall_record, or xform_vert!
    lda pvs_tmp
    bne :+
    jmp @ss_done
:   cmp #$80                ; bit 7 sticky for rare subsectors with >8 segs
    ror pvs_tmp
    bcc @skip_seg
    lda seg_rom_bank
    sta MMC5_PRG_A000
    ; Skip pure-open same-height portals (floor & ceiling are pre-filled once/frame!)
    ldy #9
    lda (seg_rom_ptr),y     ; back_sector
    cmp #$FF
    beq @copy_verts
    tax
    dey
    lda (seg_rom_ptr),y     ; front_sector
    tay
    lda SECTOR_CEIL_RT,y
    cmp SECTOR_CEIL_RT,x
    bne @copy_verts
    lda SECTOR_FLOOR_RT,y
    cmp SECTOR_FLOOR_RT,x
    beq @skip_seg
@copy_verts:
    ldy #0
    lda (seg_rom_ptr),y
    sta wall_record+0
    ldy #2
    lda (seg_rom_ptr),y
    sta wall_record+2
    ldy #10
    lda (seg_rom_ptr),y
    sta wall_record+10
    iny
    lda (seg_rom_ptr),y
    sta wall_record+11
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    jsr do_seg
@skip_seg:
    dec ss_n
    beq @ss_done
    inc ss_idx
    bne :+
    inc ss_idx_hi
:   lda ss_idx_hi
    cmp #>SEG_BANK_SPLIT
    bne @adv_seg
    lda ss_idx
    cmp #<SEG_BANK_SPLIT
    bne @adv_seg
    lda #MAP_SEG1_BANK
    sta seg_rom_bank
    lda #1
    sta FULL_SEG1_SEEN
    lda #0
    sta seg_rom_ptr
    lda #$A0
    sta seg_rom_ptr+1
    jmp @sl
@adv_seg:
    lda seg_rom_ptr
    clc
    adc #12
    sta seg_rom_ptr
    bcc :+
    inc seg_rom_ptr+1
:   jmp @sl
@ss_done:
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    rts

init_seg_stream:
    lda ss_idx
    sta seg_rom_ptr
    lda ss_idx_hi
    sta seg_rom_ptr+1
    cmp #>SEG_BANK_SPLIT
    bcc @sb0
    bne @sb1
    lda ss_idx
    cmp #<SEG_BANK_SPLIT
    bcc @sb0
@sb1:
    lda #1
    sta FULL_SEG1_SEEN
    lda seg_rom_ptr
    sec
    sbc #<SEG_BANK_SPLIT
    sta seg_rom_ptr
    lda seg_rom_ptr+1
    sbc #>SEG_BANK_SPLIT
    sta seg_rom_ptr+1
    lda #MAP_SEG1_BANK
    bne @sb_ok
@sb0:
    lda #MAP_SEG0_BANK
@sb_ok:
    sta seg_rom_bank
    asl seg_rom_ptr
    rol seg_rom_ptr+1
    asl seg_rom_ptr
    rol seg_rom_ptr+1
    lda seg_rom_ptr
    sta rt_acc
    lda seg_rom_ptr+1
    sta rt_acc+1
    asl seg_rom_ptr
    rol seg_rom_ptr+1
    lda seg_rom_ptr
    clc
    adc rt_acc
    sta seg_rom_ptr
    lda seg_rom_ptr+1
    adc rt_acc+1
    clc
    adc #$A0
    sta seg_rom_ptr+1
    lda #<wall_record
    sta wall_ptr
    lda #>wall_record
    sta wall_ptr+1
    rts

; Copy remaining 8 bytes (1, 3, 4..9) of the current seg record into wall_record
; once a seg survives the angle gate, backface cull, and near-plane check.
load_seg_rest:
    lda seg_rom_bank
    sta MMC5_PRG_A000
    ldy #1
    lda (seg_rom_ptr),y
    sta wall_record+1
    ldy #3
    lda (seg_rom_ptr),y
    sta wall_record+3
    iny
    lda (seg_rom_ptr),y
    sta wall_record+4
    iny
    lda (seg_rom_ptr),y
    sta wall_record+5
    iny
    lda (seg_rom_ptr),y
    sta wall_record+6
    iny
    lda (seg_rom_ptr),y
    sta wall_record+7
    iny
    lda (seg_rom_ptr),y
    sta wall_record+8
    iny
    lda (seg_rom_ptr),y
    sta wall_record+9
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    rts
.else
    jsr load_seg
@sl:
.ifdef E1M1
    lda pvs_tmp
    beq @ss_done
    cmp #$80
    ror pvs_tmp
    bcc @skip_seg_trim
.endif
    jsr do_seg
@skip_seg_trim:
    dec ss_n
    beq @ss_done
    lda wall_ptr
    clc
    adc #10
    sta wall_ptr
    bcc @sl
    inc wall_ptr+1
    jmp @sl
@ss_done:
    rts
.endif

load_seg:
.ifdef FULL_E1M1
; Copy one 12-byte seg record from its ROM bank so do_seg can freely switch
; the $A000 window while fetching 16-bit vertices and common map metadata.
    lda ss_idx
    sta wall_ptr
    lda ss_idx_hi
    sta wall_ptr+1
    cmp #>SEG_BANK_SPLIT
    bcc @bank0
    bne @bank1
    lda ss_idx
    cmp #<SEG_BANK_SPLIT
    bcc @bank0
@bank1:
    lda #1
    sta FULL_SEG1_SEEN
    lda wall_ptr
    sec
    sbc #<SEG_BANK_SPLIT
    sta wall_ptr
    lda wall_ptr+1
    sbc #>SEG_BANK_SPLIT
    sta wall_ptr+1
    lda #MAP_SEG1_BANK
    bne @bank_ready
@bank0:
    lda #MAP_SEG0_BANK
@bank_ready:
    sta MMC5_PRG_A000
    ; record offset = local index * 12 = index * 4 + index * 8
    asl wall_ptr
    rol wall_ptr+1
    asl wall_ptr
    rol wall_ptr+1
    lda wall_ptr
    sta rt_acc
    lda wall_ptr+1
    sta rt_acc+1
    asl wall_ptr
    rol wall_ptr+1
    lda wall_ptr
    clc
    adc rt_acc
    sta wall_ptr
    lda wall_ptr+1
    adc rt_acc+1
    clc
    adc #$A0
    sta wall_ptr+1
    ldy #11
@copy:
    lda (wall_ptr),y
    sta wall_record,y
    dey
    bpl @copy
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    lda #<wall_record
    sta wall_ptr
    lda #>wall_record
    sta wall_ptr+1
    rts
.else
    ; wall_ptr = map_segs + seg_idx*10  (idx*2 + idx*8)
    lda ss_idx
    sta wall_ptr
    lda ss_idx_hi
    sta wall_ptr+1
    asl wall_ptr
    rol wall_ptr+1      ; *2
    lda wall_ptr
    sta rt_acc
    lda wall_ptr+1
    sta rt_acc+1
    asl wall_ptr
    rol wall_ptr+1
    asl wall_ptr
    rol wall_ptr+1      ; *8
    lda wall_ptr
    clc
    adc rt_acc
    sta wall_ptr
    lda wall_ptr+1
    adc rt_acc+1
    sta wall_ptr+1
    lda wall_ptr
    clc
    adc #<map_segs
    sta wall_ptr
    lda wall_ptr+1
    adc #>map_segs
    sta wall_ptr+1
    rts
.endif

bit_tbl:
    .byte $01, $02, $04, $08, $10, $20, $40, $80

.ifdef E1M1
; 64-bin conservative 2/3-octant camera FOV masks indexed by ((pang_hi + 2) >> 2).
; Verified across all 1024 angles with 5-deg PVS octant pad (zero 4-octant bins).
.segment "FIXED"
cam_oct_mask_tbl:
    .byte $81, $83, $83, $83, $83, $83, $83, $83
    .byte $03, $07, $07, $07, $07, $07, $07, $07
    .byte $06, $0E, $0E, $0E, $0E, $0E, $0E, $0E
    .byte $0C, $1C, $1C, $1C, $1C, $1C, $1C, $1C
    .byte $18, $38, $38, $38, $38, $38, $38, $38
    .byte $30, $70, $70, $70, $70, $70, $70, $70
    .byte $60, $E0, $E0, $E0, $E0, $E0, $E0, $E0
    .byte $C0, $C1, $C1, $C1, $C1, $C1, $C1, $C1
.segment "CODE"

; Ensure pvs_ss_oct / pvs_node_oct are populated for X = cam_ss.
; Cache hit (95%+ of frames) returns in 12 cycles; miss unpacks from PVS0..PVS3
; in HUDCODE ($8000) and propagates bottom-up over map_nodes.
pvs_ensure_ss:
    txa
    clc
    adc #1
    cmp pvs_cached_ss_p1
    bne @pvs_miss
    rts
@pvs_miss:
    sta pvs_cached_ss_p1
    lda prg8000_sh
    pha
    lda #HUD_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr pvs_load_ss_impl
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
    rts

; Pre-fill back compose buffer (rf_back = 0 -> BUFA, 1 -> BUFB) with static
; unified floor/ceiling Bayer gradient once per frame (~6,440 cyc in HUDCODE).
prefill_back_buf:
    lda prg8000_sh
    pha
    lda #HUD_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    lda rf_back
    bne @pf_b
    jsr prefill_bufa_impl
    jmp @pf_done
@pf_b:
    jsr prefill_bufb_impl
@pf_done:
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
    rts

.segment "HUDCODE"
.macro GEN_PREFILL_BUF bufnt, bufex
    ; Fill 640 ExAttr bytes with FLAT_BANK | $80 ($BC): 128 x 5 = 3,840 cyc
    lda #(FLAT_BANK | $80)
    ldx #127
:   sta bufex + $000,x
    sta bufex + $080,x
    sta bufex + $100,x
    sta bufex + $180,x
    sta bufex + $200,x
    dex
    bpl :-
    ; Fill 640 NT bytes (32 cols x 20 rows): 20 x (2 + 128) = 2,600 cyc
    ; Rows 0..2: continuous Bayer ceiling (162, 161, 160)
    lda #162
    .repeat 32, c
    sta bufnt + c*VIEW_ROWS + 0
    .endrepeat
    lda #161
    .repeat 32, c
    sta bufnt + c*VIEW_ROWS + 1
    .endrepeat
    lda #160
    .repeat 32, c
    sta bufnt + c*VIEW_ROWS + 2
    .endrepeat
    ; Rows 3..9: black ceiling (tile 4)
    lda #4
    .repeat 7, dr
        .repeat 32, c
        sta bufnt + c*VIEW_ROWS + (3 + dr)
        .endrepeat
    .endrepeat
    ; Rows 10..19: continuous Bayer floor (149..158)
    .repeat 10, dr
        lda #(FLOOR_GRAD_BASE + dr)
        .repeat 32, c
        sta bufnt + c*VIEW_ROWS + (10 + dr)
        .endrepeat
    .endrepeat
    rts
.endmacro

prefill_bufa_impl:
    GEN_PREFILL_BUF BUFA_NT, BUFA_EX

prefill_bufb_impl:
    GEN_PREFILL_BUF BUFB_NT, BUFB_EX

pvs_load_ss_impl:           ; X = cam_ss (0..MAP_SS_COUNT-1)
    stx pvs_tmp
    lda #0
    tax
@clr_ss:
    sta pvs_ss_oct,x
    inx
    bne @clr_ss
    lda #PVS_INDEX_BANK
    sta MMC5_PRG_A000
    ldx pvs_tmp
    lda pvs_ptr_lo,x
    sta tptr
    lda pvs_ptr_hi,x
    sta tptr+1
    lda pvs_bank,x
    sta MMC5_PRG_A000
    ldy #0
@unpack:
    lda (tptr),y
    cmp #$FF
    beq @unpack_done
    tax
    iny
    bne :+
    inc tptr+1
:   lda (tptr),y
    sta pvs_ss_oct,x
    iny
    bne :+
    inc tptr+1
:   lda (tptr),y
    sta pvs_ss_seg_mask,x
    iny
    bne @unpack
    inc tptr+1
    bne @unpack
@unpack_done:
    ; Bottom-up topological propagation: children always have index < parent
.ifdef FULL_E1M1
    lda #MAP_GEOM_BANK
.else
    lda #MAP_COMMON_BANK
.endif
    sta MMC5_PRG_A000
    lda #<map_nodes
    sta tptr
    lda #>map_nodes
    sta tptr+1
    lda #0
    sta rt_acc              ; cur_node = 0
@prop:
    ldy #8
    lda (tptr),y            ; c0_idx
    tax
    iny
    lda (tptr),y            ; c0_isleaf
    beq @pc0_n
    lda pvs_ss_oct,x
    jmp @pc0_ok
@pc0_n:
    lda pvs_node_oct,x
@pc0_ok:
    sta pvs_tmp
    ldy #10
    lda (tptr),y            ; c1_idx
    tax
    iny
    lda (tptr),y            ; c1_isleaf
    beq @pc1_n
    lda pvs_ss_oct,x
    jmp @pc1_ok
@pc1_n:
    lda pvs_node_oct,x
@pc1_ok:
    ora pvs_tmp
    ldx rt_acc
    sta pvs_node_oct,x
    inx
    cpx #<MAP_NODE_COUNT
    beq @prop_done
    stx rt_acc
    lda tptr
    clc
    adc #16
    sta tptr
    bcc @prop
    inc tptr+1
    bne @prop
@prop_done:
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
    rts
.segment "CODE"
.endif

; ---------------------------------------------------------------------------
; find_subsector: point-locate px/py -> X (subsector index)
; ---------------------------------------------------------------------------
find_subsector:
    lda #0
    sta bsp_leaf
    lda #<MAP_ROOT_NODE
    sta bsp_node
@walk:
    lda bsp_leaf
    bne @leaf
    jsr bsp_node_ptr        ; no bbox cull: must find the true containing leaf
    jsr node_side
    lda (tptr),y        ; near child = the one containing the camera
    pha
    iny
    lda (tptr),y
    sta bsp_leaf
    pla
    sta bsp_node
    jmp @walk
@leaf:
    ldx bsp_node
    rts

; Point-locate the camera and load its sector.
find_sector:
    jsr find_subsector
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    lda ss_sector,x
    sta cam_sec
    rts
