.include "zeropage.inc"
.include "mmc5.inc"
.include "globals.inc"

.ifdef E1M1

.import sec_floor, sec_ceil, sec_light, sec_special
.import door_sector, door_closed, door_open
.import door_use_x_lo, door_use_x_hi, door_use_y_lo, door_use_y_hi, door_use_id
.import MAP_SECTOR_COUNT : absolute
.import DOOR_COUNT : absolute
.import DOOR_USE_COUNT : absolute
.import LIFT_COUNT, FLOOR_TRIG_COUNT, EXIT_USE_COUNT : absolute
.import lift_sector, lift_high, lift_low
.import lift_x1_lo, lift_x1_hi, lift_y1_lo, lift_y1_hi
.import lift_x2_hi, lift_y2_hi
.import ftrig_sector, ftrig_high, ftrig_low
.import ftrig_x1_hi, ftrig_x2_hi, ftrig_y_lo, ftrig_y_hi
.import exit_use_x_lo, exit_use_x_hi, exit_use_y_lo, exit_use_y_hi
.import ss_first_lo, ss_first_hi, ss_count, ss_sector
.import find_subsector, load_seg, fetch_vertex, sub_cam, zdot, xdot
.import move_blocked_leaf, move_leaf, move_radius
.import rzh_lookup, shift3_cx, mul16s16u
.import spr_scan_count, spr_current_ss, ceil_clip, floor_clip, fireball_tiles

.export init_doors, update_doors, try_use, check_walk_special
.export spawn_fireball, draw_subsector_fireballs

DOOR_HOLD = 240
DOOR_USE_RANGE = 416        ; 26 converted world units (64 Doom units)
DOOR_USE_WIDTH = 512        ; accommodates aiming near a long door's endpoint

.segment "FIXED"

.macro DOOR_CALL target
    lda prg8000_sh
    pha
    lda #DOOR_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr target
    pla
    sta prg8000_sh
    sta MMC5_PRG_8000
    rts
.endmacro

init_doors:
    DOOR_CALL init_doors_impl

update_doors:
    DOOR_CALL update_doors_impl

try_use:
    DOOR_CALL try_use_impl

check_walk_special:
    DOOR_CALL check_walk_special_impl

spawn_fireball:
    DOOR_CALL spawn_fireball_impl

draw_subsector_fireballs:
    DOOR_CALL draw_subsector_fireballs_impl

; Helper in FIXED so DOORCODE can read recipf in LUT00 ($8000) during fireball
; projection without losing its own code bank.
door_proj_fb:
    lda #$80
    sta prg8000_sh
    sta MMC5_PRG_8000
    jsr rzh_lookup
    sta mul_b
    stx mul_b+1
    lda ttx
    sta mul_a
    lda ttx+1
    sta mul_a+1
    jsr mul16s16u
    jsr shift3_cx
    pha
    lda #DOOR_CODE_BANK
    sta prg8000_sh
    sta MMC5_PRG_8000
    pla
    rts

.segment "DOORCODE"

init_doors_impl:
    ldx #<MAP_SECTOR_COUNT
    beq @clear
@copy_ceil:
    dex
    lda sec_floor,x
    sta SECTOR_FLOOR_RT,x
    lda sec_ceil,x
    sta SECTOR_CEIL_RT,x
    lda sec_light,x
    sta SECTOR_LIGHT_RT,x
    cpx #0
    bne @copy_ceil
@clear:
    ldx #7
    lda #0
@clear_door:
    sta DOOR_POS,x
    sta DOOR_STATE,x
    sta DOOR_PHASE,x
    sta DOOR_WAIT,x
    sta DOOR_PASSABLE,x
    dex
    bpl @clear_door
    lda frame_cnt
    sta DOOR_LAST_FRAME
    sta LIFT_LAST_FRAME
    lda #0
    sta LIFT_STATE
    sta LIFT_POS
    sta LIFT_PHASE
    sta LIFT_WAIT
    sta FTRIG_STATE
    sta FTRIG_POS
    sta NUKAGE_TIMER
    sta LIGHT_PHASE
    sta SECRET_FOUND_MASK
    sta SECRET_COUNT
    lda frame_cnt
    sta FB_LAST_FRAME
    lda #0
    sta FB_ACTIVE
    sta FB_ACTIVE+1
    sta FB_ACTIVE+2
    sta FB_ACTIVE+3
    rts

update_doors_impl:
    lda frame_cnt
    sec
    sbc DOOR_LAST_FRAME
    bne :+
    rts
:
    sta DOOR_ELAPSED
    lda frame_cnt
    sta DOOR_LAST_FRAME
    ldx #0
@door:
    cpx #<DOOR_COUNT
    bcc :+
    jmp @done
:
    lda DOOR_STATE,x
    bne :+
    jmp @next
:
    cmp #1
    beq @opening
    cmp #2
    beq @waiting

    ; Closing: one converted height unit per two video frames.
    jsr door_delta
    bne :+
    jmp @materialize
:
    sta rt_acc
    lda DOOR_POS,x
    cmp rt_acc
    bcc @closed
    beq @closed
    sec
    sbc rt_acc
    sta DOOR_POS,x
    jmp @materialize
@closed:
    lda #0
    sta DOOR_POS,x
    sta DOOR_STATE,x
    sta DOOR_PHASE,x
    sta DOOR_PASSABLE,x
    jmp @materialize

@opening:
    jsr door_delta
    bne :+
    jmp @materialize
:
    clc
    adc DOOR_POS,x
    sta rt_acc
    lda door_open,x
    sec
    sbc door_closed,x
    cmp rt_acc
    bcs :+
    sta rt_acc
:   lda rt_acc
    sta DOOR_POS,x
    lda door_open,x
    sec
    sbc door_closed,x
    cmp DOOR_POS,x
    beq :+
    jmp @materialize
:
    lda #2
    sta DOOR_STATE,x
    lda #DOOR_HOLD
    sta DOOR_WAIT,x
    lda #0                  ; publish passability on the following compose pass
    sta DOOR_PASSABLE,x
    jmp @materialize

@waiting:
    lda DOOR_PASSABLE,x
    bne @count_wait
    lda #1
    sta DOOR_PASSABLE,x
    jmp @materialize
@count_wait:
    lda DOOR_WAIT,x
    cmp DOOR_ELAPSED
    bcc @wait_done
    beq @wait_done
    sec
    sbc DOOR_ELAPSED
    sta DOOR_WAIT,x
    beq @wait_done
    jmp @materialize
@wait_done:
    jsr door_player_near
    bcs @postpone_close
    ldy door_sector,x       ; never close on the player inside the door sector
    cpy cam_sec
    bne @start_close
@postpone_close:
    lda #30
    sta DOOR_WAIT,x
    jmp @materialize
@start_close:
    lda #3
    sta DOOR_STATE,x
    lda #1
    sta DOOR_SOUND_PENDING
    lda #0
    sta DOOR_PHASE,x
    sta DOOR_PASSABLE,x     ; closing becomes solid before its first frame

@materialize:
    ldy door_sector,x
    lda door_closed,x
    clc
    adc DOOR_POS,x
    sta SECTOR_CEIL_RT,y
@next:
    inx
    jmp @door
@done:
    jsr update_lift_impl
    jsr update_ftrig_impl
    jsr update_specials_impl
    jsr update_fireballs_impl
    rts

; Special 36: W1 Lower Floor Turbo (1 height unit/frame -> Blue Armor pedestal)
update_ftrig_impl:
    lda #<FLOOR_TRIG_COUNT
    bne :+
    rts
:   lda FTRIG_STATE
    cmp #1
    beq :+
    rts
:   lda ftrig_high
    sec
    sbc ftrig_low
    sta rt_dx
    lda FTRIG_POS
    clc
    adc DOOR_ELAPSED
    bcs @ft_done_lo
    cmp rt_dx
    bcc @ft_store
@ft_done_lo:
    lda rt_dx
    sta FTRIG_POS
    lda #2
    sta FTRIG_STATE
    ldx #<(DOOR_COUNT + LIFT_COUNT)
    lda #1
    sta DOOR_PASSABLE,x
    bne @ft_mat
@ft_store:
    sta FTRIG_POS
@ft_mat:
    ldx ftrig_sector
    lda ftrig_high
    sec
    sbc FTRIG_POS
    sta SECTOR_FLOOR_RT,x
    rts

; Dynamic sector specials: blinking/glowing lights (1,8,12), nukage -5% (7),
; and secret discovery (9). Runs in DOORCODE once per render pass.
update_specials_impl:
    lda LIGHT_PHASE
    clc
    adc DOOR_ELAPSED
    sta LIGHT_PHASE
    ; Update blinking/glowing sectors (only 4 sectors in E1M1 have 1/8/12)
    ldx #<MAP_SECTOR_COUNT
    beq @chk_cam_spec
@ls_loop:
    dex
    lda sec_special,x
    beq @ls_next
    cmp #12
    beq @ls_blink_sync
    cmp #1
    beq @ls_blink_rand
    cmp #8
    beq @ls_glow
    bne @ls_next
@ls_blink_sync:
    lda LIGHT_PHASE
    and #$20
    beq @ls_base
    bne @ls_dim2
@ls_blink_rand:
    lda LIGHT_PHASE
    lsr
    lsr
    lsr
    eor LIGHT_PHASE
    and #$18
    beq @ls_dim2
    bne @ls_base
@ls_glow:
    lda LIGHT_PHASE
    and #$30
    beq @ls_base
    cmp #$30
    beq @ls_dim2
    ; mid glow: +1 darker
    lda sec_light,x
    clc
    adc #1
    cmp #4
    bcc @ls_set
    lda #3
    bne @ls_set
@ls_dim2:
    lda sec_light,x
    clc
    adc #2
    cmp #4
    bcc @ls_set
    lda #3
    bne @ls_set
@ls_base:
    lda sec_light,x
@ls_set:
    sta SECTOR_LIGHT_RT,x
@ls_next:
    cpx #0
    bne @ls_loop

@chk_cam_spec:
    ldx cam_sec
    cpx #<MAP_SECTOR_COUNT
    bcs @spec_done
    lda sec_special,x
    cmp #7
    beq @on_nukage
    cmp #9
    beq @on_secret
    lda #0
    sta NUKAGE_TIMER
@spec_done:
    rts

@on_secret:
    ; Map secret sector index to bit 0..7 via low 3 bits (sectors 68,69,70 -> bits 4,5,6!)
    txa
    and #7
    tay
    lda secret_bit_tbl,y
    sta rt_acc
    and SECRET_FOUND_MASK
    bne @spec_done
    lda SECRET_FOUND_MASK
    ora rt_acc
    sta SECRET_FOUND_MASK
    inc SECRET_COUNT
    lda #1
    sta PICKUP_SOUND_PENDING
    rts

@on_nukage:
    lda PL_HEALTH
    beq @spec_done
    lda NUKAGE_TIMER
    clc
    adc DOOR_ELAPSED
    cmp #55                 ; authentic Doom 32-tic (0.91s) nukage cadence at 60 Hz
    bcs @nukage_hit
    sta NUKAGE_TIMER
    rts
@nukage_hit:
    sec
    sbc #55
    sta NUKAGE_TIMER
    ; Deal 5 damage (armor absorbs 2 on green/blue armor)
    lda #5
    sta rt_acc
    lda PL_ARMOR
    beq @nk_hp
    lda #2
    cmp PL_ARMOR
    bcc :+
    lda PL_ARMOR
:   sta rt_dx
    lda PL_ARMOR
    sec
    sbc rt_dx
    sta PL_ARMOR
    bne :+
    sta PL_ARMOR_TYPE
:   lda rt_acc
    sec
    sbc rt_dx
    sta rt_acc
@nk_hp:
    lda PL_HEALTH
    cmp rt_acc
    bcc @nk_die
    beq @nk_die
    sec
    sbc rt_acc
    sta PL_HEALTH
    bne @nk_fx
@nk_die:
    lda #0
    sta PL_HEALTH
@nk_fx:
    lda #1
    sta HUD_DIRTY
    sta PLAYER_PAIN_SOUND_PENDING
    inc ENEMY_HITS          ; trigger pain face reaction
    rts

secret_bit_tbl:
    .byte $01, $02, $04, $08, $10, $20, $40, $80

update_lift_impl:
    lda #<LIFT_COUNT
    bne :+
    rts
:
    lda LIFT_STATE
    bne :+
    rts
:
    cmp #2
    beq @lift_waiting
    lda LIFT_PHASE
    clc
    adc DOOR_ELAPSED
    sta rt_acc
    and #3
    sta LIFT_PHASE
    lda rt_acc
    lsr
    lsr
    bne :+
    jmp @lift_materialize
:
    sta rt_acc
    lda LIFT_STATE
    cmp #1
    bne @lift_raising
    lda lift_high
    sec
    sbc lift_low
    sta rt_dx
    lda LIFT_POS
    clc
    adc rt_acc
    cmp rt_dx
    bcc :+
    lda rt_dx
    sta LIFT_POS
    lda #2
    sta LIFT_STATE
    lda #180
    sta LIFT_WAIT
    ldx #<DOOR_COUNT
    lda #1
    sta DOOR_PASSABLE,x
    jmp @lift_materialize
:   sta LIFT_POS
    jmp @lift_materialize
@lift_raising:
    lda LIFT_POS
    cmp rt_acc
    bcc @lift_top
    beq @lift_top
    sec
    sbc rt_acc
    sta LIFT_POS
    jmp @lift_materialize
@lift_top:
    lda #0
    sta LIFT_POS
    sta LIFT_STATE
    sta LIFT_PHASE
    ldx #<DOOR_COUNT
    sta DOOR_PASSABLE,x
    jmp @lift_materialize
@lift_waiting:
    lda LIFT_WAIT
    cmp DOOR_ELAPSED
    bcc @lift_start_raise
    beq @lift_start_raise
    sec
    sbc DOOR_ELAPSED
    sta LIFT_WAIT
    jmp @lift_materialize
@lift_start_raise:
    lda #3
    sta LIFT_STATE
    lda #0
    sta LIFT_PHASE
    ldx #<DOOR_COUNT
    sta DOOR_PASSABLE,x
@lift_materialize:
    ldx lift_sector
    lda lift_high
    sec
    sbc LIFT_POS
    sta SECTOR_FLOOR_RT,x
    rts

check_walk_special_impl:
    lda #<LIFT_COUNT
    bne :+
    jmp @walk_done
:
    lda LIFT_STATE
    beq :+
    jmp @walk_done
:
    lda px
    cmp PLAYER_PREV_X
    bne @walk_bounds
    lda px+1
    cmp PLAYER_PREV_X+1
    bne @walk_bounds
    lda py
    cmp PLAYER_PREV_Y
    bne @walk_bounds
    lda py+1
    cmp PLAYER_PREV_Y+1
    beq @walk_done
@walk_bounds:
    lda px+1
    cmp lift_x1_hi
    bcc @walk_done
    cmp lift_x2_hi
    bcc @check_walk_y
    beq @check_walk_y
    bcs @walk_done
@check_walk_y:
    lda py+1
    cmp lift_y1_hi
    bcc @walk_done
    cmp lift_y2_hi
    bcc @walk_side
    beq @walk_side
    bcs @walk_done
@walk_side:
    jsr lift_line_side
    sta DOOR_BEST_LO
    lda px
    pha
    lda px+1
    pha
    lda py
    pha
    lda py+1
    pha
    lda PLAYER_PREV_X
    sta px
    lda PLAYER_PREV_X+1
    sta px+1
    lda PLAYER_PREV_Y
    sta py
    lda PLAYER_PREV_Y+1
    sta py+1
    jsr lift_line_side
    sta DOOR_BEST_HI
    pla
    sta py+1
    pla
    sta py
    pla
    sta px+1
    pla
    sta px
    lda DOOR_BEST_LO
    eor DOOR_BEST_HI
    bpl @walk_done
    lda #1
    sta LIFT_STATE
    lda #0
    sta LIFT_PHASE
@walk_done:
    ; Also check Special 36 (W1 Lower Floor Turbo, horizontal walkover line)
    lda #<FLOOR_TRIG_COUNT
    bne :+
    rts
:   lda FTRIG_STATE
    beq :+
    rts
:   lda px+1
    cmp ftrig_x1_hi
    bcc @ft_walk_out
    cmp ftrig_x2_hi
    bcc @ft_chk_y
    beq @ft_chk_y
    bcs @ft_walk_out
@ft_chk_y:
    ; Signed/unsigned compare cur_y vs ftrig_y and prev_y vs ftrig_y
    lda py
    sec
    sbc ftrig_y_lo
    lda py+1
    sbc ftrig_y_hi
    ror                     ; bit 7 = (py < ftrig_y)
    sta DOOR_BEST_LO
    lda PLAYER_PREV_Y
    sec
    sbc ftrig_y_lo
    lda PLAYER_PREV_Y+1
    sbc ftrig_y_hi
    ror
    eor DOOR_BEST_LO
    bpl @ft_walk_out        ; same side -> did not cross
    lda #1
    sta FTRIG_STATE
    sta DOOR_SOUND_PENDING
@ft_walk_out:
    rts

; Approximate the trigger diagonal with its 4:7 high-resolution slope.
; Return the signed high byte of (x-x1)*4 - (y-y1)*7.
lift_line_side:
    lda px
    sec
    sbc lift_x1_lo
    sta rt_dx
    lda px+1
    sbc lift_x1_hi
    sta rt_dx+1
    asl rt_dx
    rol rt_dx+1
    asl rt_dx
    rol rt_dx+1
    lda rt_dx
    sta rt_acc
    lda rt_dx+1
    sta rt_acc+1
    lda py
    sec
    sbc lift_y1_lo
    sta rt_dy
    sta mul_a
    lda py+1
    sbc lift_y1_hi
    sta rt_dy+1
    sta mul_a+1
    asl rt_dy
    rol rt_dy+1
    asl rt_dy
    rol rt_dy+1
    asl rt_dy
    rol rt_dy+1
    lda rt_dy
    sec
    sbc mul_a
    sta rt_dy
    lda rt_dy+1
    sbc mul_a+1
    sta rt_dy+1
    lda rt_acc
    sec
    sbc rt_dy
    lda rt_acc+1
    sbc rt_dy+1
    rts

; Return floor((phase + elapsed) / 2) in A and retain the half-unit phase.
door_delta:
    lda DOOR_PHASE,x
    clc
    adc DOOR_ELAPSED
    pha
    and #1
    sta DOOR_PHASE,x
    pla
    ror
    rts

; C set when the player remains within doorway clearance of door X.
door_player_near:
    stx DOOR_BEST_ID
    lda #0
    sta DOOR_USE_INDEX
@check:
    ldx DOOR_USE_INDEX
    cpx #<DOOR_USE_COUNT
    bcs @far
    lda door_use_id,x
    cmp DOOR_BEST_ID
    bne @next
    lda door_use_x_lo,x
    sec
    sbc px
    sta rt_dx
    lda door_use_x_hi,x
    sbc px+1
    sta rt_dx+1
    bpl :+
    sec
    lda #0
    sbc rt_dx
    sta rt_dx
    lda #0
    sbc rt_dx+1
    sta rt_dx+1
:   lda rt_dx+1
    cmp #>DOOR_USE_RANGE
    bcc @check_y
    bne @next
    lda rt_dx
    cmp #<(DOOR_USE_RANGE+1)
    bcs @next
@check_y:
    ldx DOOR_USE_INDEX
    lda door_use_y_lo,x
    sec
    sbc py
    sta rt_dy
    lda door_use_y_hi,x
    sbc py+1
    sta rt_dy+1
    bpl :+
    sec
    lda #0
    sbc rt_dy
    sta rt_dy
    lda #0
    sbc rt_dy+1
    sta rt_dy+1
:   lda rt_dy+1
    cmp #>DOOR_USE_RANGE
    bcc @near
    bne @next
    lda rt_dy
    cmp #<(DOOR_USE_RANGE+1)
    bcc @near
@next:
    inc DOOR_USE_INDEX
    bne @check
@far:
    ldx DOOR_BEST_ID
    clc
    rts
@near:
    ldx DOOR_BEST_ID
    sec
    rts

try_use_impl:
    lda joy_render
    and #$02
    bne :+
    rts
:   lda #$FF
    sta DOOR_BEST_ID
    sta DOOR_BEST_LO
    sta DOOR_BEST_HI
    jsr find_subsector
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    lda ss_first_lo,x
    sta ss_idx
    lda ss_first_hi,x
    sta ss_idx_hi
    lda ss_count,x
    sta ss_n
@candidate:
    lda ss_n
    bne :+
    jmp @activate
:
    jsr load_seg
    ldy #6
    lda (wall_ptr),y
    and #$70
    bne :+
    jmp @next_use
:
    .repeat 4
    lsr
    .endrepeat
    sec
    sbc #1
    sta seg_texoff

    ; Midpoint of the actual seg in the current leaf keeps Use occlusion-local.
    ldy #0
    jsr fetch_vertex
    lda wx
    sta dx1
    lda wx+1
    sta dx1+1
    lda wy
    sta dy1
    lda wy+1
    sta dy1+1
    ldy #2
    jsr fetch_vertex
    lda wx
    sec
    sbc dx1
    sta rt_dx
    lda wx+1
    sbc dx1+1
    sta rt_dx+1
    cmp #$80
    ror rt_dx+1
    ror rt_dx
    lda dx1
    clc
    adc rt_dx
    sta wx
    lda dx1+1
    adc rt_dx+1
    sta wx+1
    lda wy
    sec
    sbc dy1
    sta rt_dy
    lda wy+1
    sbc dy1+1
    sta rt_dy+1
    cmp #$80
    ror rt_dy+1
    ror rt_dy
    lda dy1
    clc
    adc rt_dy
    sta wy
    lda dy1+1
    adc rt_dy+1
    sta wy+1
    jsr sub_cam
    jsr zdot
    lda ttz+1
    bmi @next_use
    ora ttz
    beq @next_use
    lda ttz+1
    cmp #>DOOR_USE_RANGE
    bcc @facing
    bne @next_use
    lda ttz
    cmp #<(DOOR_USE_RANGE+1)
    bcs @next_use
@facing:
    jsr xdot
    lda ttx+1
    bpl @abs_ready
    sec
    lda #0
    sbc ttx
    sta ttx
    lda #0
    sbc ttx+1
    sta ttx+1
@abs_ready:
    lda ttx+1
    cmp #>DOOR_USE_WIDTH
    bcc @nearer
    bne @next_use
    lda ttx
    cmp #<(DOOR_USE_WIDTH+1)
    bcs @next_use
@nearer:
    lda ttz+1
    cmp DOOR_BEST_HI
    bcc @select
    bne @next_use
    lda ttz
    cmp DOOR_BEST_LO
    bcs @next_use
@select:
    lda ttz
    sta DOOR_BEST_LO
    lda ttz+1
    sta DOOR_BEST_HI
    lda seg_texoff
    sta DOOR_BEST_ID
@next_use:
    inc ss_idx
    bne :+
    inc ss_idx_hi
:   dec ss_n
    jmp @candidate

@activate:
    ldx DOOR_BEST_ID
    cpx #$FF
    bne :+
    jmp try_exit_impl
:   lda DOOR_STATE,x
    cmp #2
    bne :+
    lda #DOOR_HOLD
    sta DOOR_WAIT,x
    rts
:   cmp #1
    beq @used
    lda #1
    sta DOOR_STATE,x
    sta DOOR_SOUND_PENDING
    lda #0
    sta DOOR_PHASE,x
    sta DOOR_PASSABLE,x
@used:
    rts

try_exit_impl:
    lda #<EXIT_USE_COUNT
    bne :+
    rts
:
    lda exit_use_x_lo
    sta wx
    lda exit_use_x_hi
    sta wx+1
    lda exit_use_y_lo
    sta wy
    lda exit_use_y_hi
    sta wy+1
    jsr sub_cam
    jsr zdot
    lda ttz+1
    bmi @exit_done
    cmp #>DOOR_USE_RANGE
    bcc @exit_facing
    bne @exit_done
    lda ttz
    cmp #<(DOOR_USE_RANGE+1)
    bcs @exit_done
@exit_facing:
    jsr xdot
    lda ttx+1
    bpl :+
    sec
    lda #0
    sbc ttx
    sta ttx
    lda #0
    sbc ttx+1
    sta ttx+1
:
    lda ttx+1
    cmp #>DOOR_USE_WIDTH
    bcc @complete
    bne @exit_done
    lda ttx
    cmp #<(DOOR_USE_WIDTH+1)
    bcs @exit_done
@complete:
    lda #1
    sta LEVEL_COMPLETE
    sta EXIT_SOUND_PENDING
@exit_done:
    rts

; ---------------------------------------------------------------------------
; Imp Fireball Projectiles (4 slots, spawned by kind=13 Imps in enemy.s)
; ---------------------------------------------------------------------------
; Input: X = monster slot (0..7). Launches a glowing fireball toward player.
spawn_fireball_impl:
    stx DOOR_USE_INDEX      ; save monster slot
    ldy #0
@find_slot:
    lda FB_ACTIVE,y
    beq @got_slot
    iny
    cpy #MAX_FIREBALLS
    bcc @find_slot
    ldy #0                  ; recycle slot 0 if all 4 active
@got_slot:
    lda #1
    sta FB_ACTIVE,y
    lda #90                 ; ~3 sec lifetime (at 30 Hz step)
    sta FB_AGE,y
    lda MONSTER_X_LO,x
    sta FB_X_LO,y
    lda MONSTER_X_HI,x
    sta FB_X_HI,y
    lda MONSTER_Y_LO,x
    sta FB_Y_LO,y
    lda MONSTER_Y_HI,x
    sta FB_Y_HI,y
    lda MONSTER_SS,x
    sta FB_SS,y
    ; Compute signed 16-bit delta (px - mx, py - my) in (rt_dx, rt_dy)
    lda px
    sec
    sbc MONSTER_X_LO,x
    sta rt_dx
    lda px+1
    sbc MONSTER_X_HI,x
    sta rt_dx+1
    lda py
    sec
    sbc MONSTER_Y_LO,x
    sta rt_dy
    lda py+1
    sbc MONSTER_Y_HI,x
    sta rt_dy+1
    ; Shift right until both |dx|, |dy| fit in [-15..+15] (uses high bytes as
    ; coarse vector, then normalizes magnitude into ~8..15 world units/step).
    ; Start from (rt_dx+1, rt_dy+1) = signed high bytes (s7, 1 unit = 16 world)
    lda rt_dx+1
    sta DOOR_BEST_LO
    lda rt_dy+1
    sta DOOR_BEST_HI
    ; If both high bytes are 0 or -1 (very close), scale up from low nibble
    ora DOOR_BEST_LO
    bne @norm_chk
    lda rt_dx
    cmp #$80
    ror
    cmp #$80
    ror
    cmp #$80
    ror
    cmp #$80
    ror
    sta DOOR_BEST_LO
    lda rt_dy
    cmp #$80
    ror
    cmp #$80
    ror
    cmp #$80
    ror
    cmp #$80
    ror
    sta DOOR_BEST_HI
@norm_chk:
    ; Clamp down until both |vx|, |vy| <= 12
    ldx #8
@shr_loop:
    lda DOOR_BEST_LO
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #13
    bcs @do_shr
    lda DOOR_BEST_HI
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #13
    bcc @chk_shl
@do_shr:
    lda DOOR_BEST_LO
    cmp #$80
    ror DOOR_BEST_LO
    lda DOOR_BEST_HI
    cmp #$80
    ror DOOR_BEST_HI
    dex
    bne @shr_loop
@chk_shl:
    ; Scale up until max(|vx|, |vy|) >= 6 (avoid snail fireballs)
    ldx #4
@shl_loop:
    lda DOOR_BEST_LO
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #6
    bcs @vel_ok
    lda DOOR_BEST_HI
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #6
    bcs @vel_ok
    asl DOOR_BEST_LO
    asl DOOR_BEST_HI
    dex
    bne @shl_loop
@vel_ok:
    lda DOOR_BEST_LO
    sta FB_VX,y
    lda DOOR_BEST_HI
    sta FB_VY,y
    rts

; Advance active fireballs once per >=2 video frames; check player & wall hits.
update_fireballs_impl:
    lda FB_ACTIVE
    ora FB_ACTIVE+1
    ora FB_ACTIVE+2
    ora FB_ACTIVE+3
    bne :+
    rts
:   lda frame_cnt
    sec
    sbc FB_LAST_FRAME
    cmp #2
    bcs :+
    rts
:   lda frame_cnt
    sta FB_LAST_FRAME
    ; Save real player px/py while testing wall collisions for each fireball
    lda px
    pha
    lda px+1
    pha
    lda py
    pha
    lda py+1
    pha
    ; Keep player coords in rt_dx / rt_dy? No, move_blocked_leaf clobbers rt_dx!
    ; Use PLAYER_PREV_X/Y? No, check_walk_special uses PLAYER_PREV! Store on stack
    ; and use DOOR_BEST_LO/HI? We already have player px/py right at top of stack
    ; AND let's cache player px/py in wx/wy? No, move_blocked_leaf uses wx/wy!
    ; Use 4-byte stack frame: tsx -> $0101+x=py_hi, +2=py_lo, +3=px_hi, +4=px_lo!
    ldy #0
@fb_loop:
    lda FB_ACTIVE,y
    bne :+
    jmp @fb_next
:   sty FB_RENDER_SLOT
    lda FB_AGE,y
    bne :+
    jmp @fb_kill_y
:   sec
    sbc #1
    sta FB_AGE,y
    ; Advance FB_X += FB_VX << 4 (signed 16-bit), FB_Y += FB_VY << 4
    lda FB_VX,y
    sta rt_acc
    lda #0
    bit rt_acc
    bpl :+
    lda #$FF
:   sta rt_acc+1
    .repeat 4
    asl rt_acc
    rol rt_acc+1
    .endrepeat
    lda FB_X_LO,y
    clc
    adc rt_acc
    sta FB_X_LO,y
    sta px
    lda FB_X_HI,y
    adc rt_acc+1
    sta FB_X_HI,y
    sta px+1

    lda FB_VY,y
    sta rt_acc
    lda #0
    bit rt_acc
    bpl :+
    lda #$FF
:   sta rt_acc+1
    .repeat 4
    asl rt_acc
    rol rt_acc+1
    .endrepeat
    lda FB_Y_LO,y
    clc
    adc rt_acc
    sta FB_Y_LO,y
    sta py
    lda FB_Y_HI,y
    adc rt_acc+1
    sta FB_Y_HI,y
    sta py+1

    ; Check player hit: |fb_x_hi - pl_x_hi| <= 1 AND |fb_y_hi - pl_y_hi| <= 1
    tsx
    lda FB_X_HI,y
    sec
    sbc $0103,x             ; saved px+1
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #2
    bcs @fb_wall_chk
    lda FB_Y_HI,y
    sec
    sbc $0101,x             ; saved py+1
    bpl :+
    eor #$FF
    clc
    adc #1
:   cmp #2
    bcs @fb_wall_chk
    ; Player hit by Imp fireball! Deal 12 damage (with armor save).
    lda #0
    sta FB_ACTIVE,y
    lda PL_HEALTH
    bne :+
    jmp @fb_next_reload
:   lda #12
    sta rt_acc
    lda PL_ARMOR
    beq @fb_hp
    lda #4
    ldx PL_ARMOR_TYPE
    cpx #2
    bne :+
    lda #6
:   cmp PL_ARMOR
    bcc :+
    lda PL_ARMOR
:   sta rt_dx
    lda PL_ARMOR
    sec
    sbc rt_dx
    sta PL_ARMOR
    bne :+
    sta PL_ARMOR_TYPE
:   lda rt_acc
    sec
    sbc rt_dx
    sta rt_acc
@fb_hp:
    lda PL_HEALTH
    cmp rt_acc
    bcc @fb_die
    beq @fb_die
    sec
    sbc rt_acc
    sta PL_HEALTH
    bne @fb_fx
@fb_die:
    lda #0
    sta PL_HEALTH
@fb_fx:
    lda #1
    sta HUD_DIRTY
    sta PLAYER_PAIN_SOUND_PENDING
    inc ENEMY_HITS
    jmp @fb_next_reload

@fb_kill_y:
    lda #0
    sta FB_ACTIVE,y
    jmp @fb_next

@fb_wall_chk:
    ; Test wall collision at new (px, py) with radius 32 (2 world units)
    lda FB_SS,y
    sta move_leaf
    lda #32
    sta move_radius
    lda #0
    sta move_radius+1
    jsr move_blocked_leaf
    bcs @fb_wall_hit
    jsr find_subsector      ; X = new subsector
    stx move_leaf
    ldy FB_RENDER_SLOT
    txa
    sta FB_SS,y
    jsr move_blocked_leaf
    bcs @fb_wall_hit
    jmp @fb_next_reload
@fb_wall_hit:
    ldy FB_RENDER_SLOT
    lda #0
    sta FB_ACTIVE,y
@fb_next_reload:
    ldy FB_RENDER_SLOT
@fb_next:
    iny
    cpy #MAX_FIREBALLS
    bcs @fb_done
    jmp @fb_loop
@fb_done:
    pla
    sta py+1
    pla
    sta py
    pla
    sta px+1
    pla
    sta px
.ifdef FULL_E1M1
    lda #MAP_COMMON_BANK
    sta MMC5_PRG_A000
.endif
    rts

; Render any active Imp fireballs in spr_current_ss into all 4 back OAM pages.
draw_subsector_fireballs_impl:
    ldy #0
@df_loop:
    lda FB_ACTIVE,y
    bne :+
    jmp @df_next
:   lda FB_SS,y
    cmp spr_current_ss
    beq :+
    jmp @df_next
:   sty FB_RENDER_SLOT
    lda FB_X_LO,y
    sta wx
    lda FB_X_HI,y
    sta wx+1
    lda FB_Y_LO,y
    sta wy
    lda FB_Y_HI,y
    sta wy+1
    jsr sub_cam
    jsr zdot
    lda ttz+1
    bpl :+
    jmp @df_next_r
:   bne @df_z_ok
    lda ttz
    cmp #64
    bcs @df_z_ok
    jmp @df_next_r
@df_z_ok:
    jsr xdot
    ; Quick frustum check: |tx| <= tz
    lda ttx+1
    bpl @df_tx_pos
    ; tx < 0: reject if -tx > tz -> tx + tz < 0
    lda ttx
    clc
    adc ttz
    lda ttx+1
    adc ttz+1
    bpl @df_in_fov
    jmp @df_next_r
@df_tx_pos:
    lda ttz
    sec
    sbc ttx
    lda ttz+1
    sbc ttx+1
    bpl @df_in_fov
    jmp @df_next_r
@df_in_fov:
    jsr door_proj_fb        ; A = cx_off (-16..+15), X = hi; mul_b = rzh
    clc
    adc #16
    cmp #32
    bcc :+
    jmp @df_next_r
:   asl
    asl
    asl                     ; screen x = col * 8
    sta spr_x
    ; Compute chest-height screen Y (~12 world units above sector floor)
    ldx spr_current_ss
    lda ss_sector,x
    tax
    lda SECTOR_FLOOR_RT,x
    clc
    adc #10                 ; fireball flight height above floor
    sta rt_acc
    lda eye_h
    sec
    sbc rt_acc              ; h = eye_h - fb_h (signed)
    ; y_off = (h * rzh_hi) >> 4? Quick: center near horizon (80) + (h * rzh >> 11)
    ; Even cleaner: (h * rzh) >> 8 gives 16 units/row = 2 units/px!
    ; Since fireball flies near eye height, clamp to [32..128]
    sta MMC5_MULT_A
    lda mul_b+1             ; rzh_hi
    sta MMC5_MULT_B
    lda MMC5_MULT_A
    asl
    lda MMC5_MULT_B
    rol                     ; approx dy in pixels when h >= 0
    ldx rt_acc              ; check sign of (eye_h - fb_h)
    cpx eye_h
    beq @df_mid_y
    bcc @df_below_eye
    ; fb_h > eye_h: above horizon
    lda #72
    bne @df_y_ready
@df_below_eye:
    clc
    adc #76
    cmp #136
    bcc @df_y_ready
    lda #136
    bne @df_y_ready
@df_mid_y:
    lda #76
@df_y_ready:
    and #$F8                ; align to 8px row
    sta spr_y
    ; Emit 1 cell (far, tz_hi >= 5) or 2 side-by-side cells (near, 16x16)
    lda ttz+1
    cmp #5
    bcc @df_near
    lda spr_x
    ldx fireball_tiles+0
    jsr emit_fb_oam_cell
    jmp @df_next_r
@df_near:
    lda spr_x
    sec
    sbc #4
    bcs :+
    lda #0
:   sta DOOR_BEST_LO
    ldx fireball_tiles+1
    jsr emit_fb_oam_cell
    lda DOOR_BEST_LO
    clc
    adc #8
    bcs @df_next_r
    ldx fireball_tiles+2
    jsr emit_fb_oam_cell
@df_next_r:
    ldy FB_RENDER_SLOT
@df_next:
    iny
    cpy #MAX_FIREBALLS
    bcs @df_done
    jmp @df_loop
@df_done:
    rts

; Emit one 8x16 fireball cell at X_px = A, tile = X, Y_px = spr_y.
; Clips against ceil_clip/floor_clip and 8-sprites/scanline, mirrors 4 OAM pages.
emit_fb_oam_cell:
    stx DOOR_BEST_HI        ; tile byte
    sta DOOR_USE_INDEX      ; x_px
    lda spr_oam_off
    cmp #$FC
    bcs @efc_out
    lda DOOR_USE_INDEX
    lsr
    lsr
    lsr
    tax                     ; screen column 0..31
    lda spr_y
    lsr
    lsr
    lsr
    cmp ceil_clip,x
    bcc @efc_out
    clc
    adc #1
    cmp floor_clip,x
    bcs @efc_out
    ldx spr_y
    ldy #16
@efc_scan:
    lda spr_scan_count,x
    cmp #8
    bcs @efc_out
    inx
    dey
    bne @efc_scan
    ldx spr_y
    ldy #16
@efc_inc:
    inc spr_scan_count,x
    inx
    dey
    bne @efc_inc
    ; Flicker H-flip every 4 frames so fireball pulses in flight
    lda frame_cnt
    and #$04
    asl
    asl
    asl
    asl                     ; $00 or $40 (H-flip), palette 0 (orange/yellow!)
    sta rt_acc
    ldx #4
    lda spr_oam_ptr+1
    pha
@efc_page:
    ldy spr_oam_off
    lda spr_y
    sec
    sbc #1
    sta (spr_oam_ptr),y
    iny
    lda DOOR_BEST_HI
    sta (spr_oam_ptr),y
    iny
    lda rt_acc
    sta (spr_oam_ptr),y
    iny
    lda DOOR_USE_INDEX
    sta (spr_oam_ptr),y
    inc spr_oam_ptr+1
    dex
    bne @efc_page
    pla
    sta spr_oam_ptr+1
    lda spr_oam_off
    clc
    adc #4
    sta spr_oam_off
@efc_out:
    rts

.endif
