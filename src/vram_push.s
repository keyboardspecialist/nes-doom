; VRAM band pusher — the bandwidth heart of the design.
;
; Two banks of macro-generated, fully unrolled per-column routines (one bank
; per compose buffer). A column = 20 nametable bytes via $2007 in increment-32
; mode + 20 ExRAM bytes via absolute stores. ~332 cycles per column plus ~40
; of driver dispatch. Each bank: 96 bytes of jump tables + 32 x 251-byte
; routines = 8128 bytes.
;
; Caller contract (push_run): rendering blanked (or vblank), $5104 = %10,
; $2000 increment-32. Driver restores $5114 from prg8000_sh on exit.
.include "zeropage.inc"
.include "mmc5.inc"
.include "globals.inc"

.ifdef E1M1
.export push_ex_half, push_nt_half

; 30 FPS straight-line split pusher for E1M1:
;   - IRQ@160 (active HUD lines 163..185, ExAttr mode %01): push 16 ExRAM cols
;     in 2,566 cyc (~22.5 scanlines, finishes 14 lines before IRQ@199).
;   - IRQ@199 (blanked lines 200..224): push matching 16 NT cols in 2,758 cyc
;     (~24.2 scanlines, finishes 17 lines before NMI@241).
;   - NMI@241: zero column pushes (full vblank headroom for OAM/HUD/face/pal).
; Total: 32 columns in 2.0 video frames = 30.0 FPS display ceiling, 7,852 B/bank.

.macro PUSH_COL_EX bufex, c
    .repeat ::VIEW_ROWS, r
    lda bufex + c*::VIEW_ROWS + r
    sta ::EXRAM + r*32 + c
    .endrepeat
.endmacro

.macro PUSH_COL_NT bufnt, c
    lda #$20
    sta $2006
    lda #c
    sta $2006
    .repeat ::VIEW_ROWS, r
    lda bufnt + c*::VIEW_ROWS + r
    sta $2007
    .endrepeat
.endmacro

.macro GEN_PUSH_BANK_E1M1 bufnt, bufex
    jmp @ex_lo
    jmp @ex_hi
    jmp @nt_lo
    jmp @nt_hi
@ex_lo:
    PUSH_COL_EX bufex, 0
    PUSH_COL_EX bufex, 16
    PUSH_COL_EX bufex, 8
    PUSH_COL_EX bufex, 24
    PUSH_COL_EX bufex, 4
    PUSH_COL_EX bufex, 20
    PUSH_COL_EX bufex, 12
    PUSH_COL_EX bufex, 28
    PUSH_COL_EX bufex, 2
    PUSH_COL_EX bufex, 18
    PUSH_COL_EX bufex, 10
    PUSH_COL_EX bufex, 26
    PUSH_COL_EX bufex, 6
    PUSH_COL_EX bufex, 22
    PUSH_COL_EX bufex, 14
    PUSH_COL_EX bufex, 30
    rts
@ex_hi:
    PUSH_COL_EX bufex, 1
    PUSH_COL_EX bufex, 17
    PUSH_COL_EX bufex, 9
    PUSH_COL_EX bufex, 25
    PUSH_COL_EX bufex, 5
    PUSH_COL_EX bufex, 21
    PUSH_COL_EX bufex, 13
    PUSH_COL_EX bufex, 29
    PUSH_COL_EX bufex, 3
    PUSH_COL_EX bufex, 19
    PUSH_COL_EX bufex, 11
    PUSH_COL_EX bufex, 27
    PUSH_COL_EX bufex, 7
    PUSH_COL_EX bufex, 23
    PUSH_COL_EX bufex, 15
    PUSH_COL_EX bufex, 31
    rts
@nt_lo:
    PUSH_COL_NT bufnt, 0
    PUSH_COL_NT bufnt, 16
    PUSH_COL_NT bufnt, 8
    PUSH_COL_NT bufnt, 24
    PUSH_COL_NT bufnt, 4
    PUSH_COL_NT bufnt, 20
    PUSH_COL_NT bufnt, 12
    PUSH_COL_NT bufnt, 28
    PUSH_COL_NT bufnt, 2
    PUSH_COL_NT bufnt, 18
    PUSH_COL_NT bufnt, 10
    PUSH_COL_NT bufnt, 26
    PUSH_COL_NT bufnt, 6
    PUSH_COL_NT bufnt, 22
    PUSH_COL_NT bufnt, 14
    PUSH_COL_NT bufnt, 30
    rts
@nt_hi:
    PUSH_COL_NT bufnt, 1
    PUSH_COL_NT bufnt, 17
    PUSH_COL_NT bufnt, 9
    PUSH_COL_NT bufnt, 25
    PUSH_COL_NT bufnt, 5
    PUSH_COL_NT bufnt, 21
    PUSH_COL_NT bufnt, 13
    PUSH_COL_NT bufnt, 29
    PUSH_COL_NT bufnt, 3
    PUSH_COL_NT bufnt, 19
    PUSH_COL_NT bufnt, 11
    PUSH_COL_NT bufnt, 27
    PUSH_COL_NT bufnt, 7
    PUSH_COL_NT bufnt, 23
    PUSH_COL_NT bufnt, 15
    PUSH_COL_NT bufnt, 31
    rts
.endmacro

.segment "PUSHA"
.proc push_bank_a
    GEN_PUSH_BANK_E1M1 BUFA_NT, BUFA_EX
.endproc

.segment "PUSHB"
.proc push_bank_b
    GEN_PUSH_BANK_E1M1 BUFB_NT, BUFB_EX
.endproc

.segment "FIXED"

; Phase 0 (IRQ@160, active HUD rendering in ExAttr mode %01):
; If a half-frame is ready to push, write its 16 ExRAM columns and set
; push_quota = 1 so IRQ@199 writes the exact matching 16 NT columns.
; Preserves Y (only clobbers A and X).
push_ex_half:
    lda push_col
    cmp #VIEW_COLS
    bcc @have_half
    lda back_ready
    bne @swap_buf
    rts
@swap_buf:
    lda front_buf
    eor #1
    sta front_buf
    eor #1
    tax
    lda oam_free_set
    sta BUFA_OAM_SET,x
    lda #0
    sta push_col
    sta back_ready
@have_half:
    lda #1
    sta push_active
    sta push_quota          ; flag: ExRAM half written, NT half pending at line 199
    ldx front_buf
    lda push_bank_tbl,x
    sta MMC5_PRG_8000
    lda push_col
    bne @do_ex_hi
    jsr PUSH_EX_LO
    jmp @ex_done
@do_ex_hi:
    jsr PUSH_EX_HI
@ex_done:
    lda prg8000_sh
    sta MMC5_PRG_8000
    lda #0
    sta push_active
    rts

; Phase 1 (IRQ@199, blanked, $2000 inc-32):
; Push the 16 NT columns matching the ExRAM half written at line 160.
push_nt_half:
    lda push_quota
    bne @go_nt
    rts
@go_nt:
    lda #0
    sta push_quota
    lda #1
    sta push_active
    bit $2002
    ldx front_buf
    lda push_bank_tbl,x
    sta MMC5_PRG_8000
    lda push_col
    bne @do_nt_hi
    jsr PUSH_NT_LO
    lda #16
    sta push_col
    jmp @nt_done
@do_nt_hi:
    jsr PUSH_NT_HI
    lda #VIEW_COLS
    sta push_col
    ; All 32 columns (NT + ExRAM) are now atomically live on screen!
    ldx front_buf
    lda BUFA_PAL_SEC,x
    sta pal_sec
    lda oam_dma_set
    sta oam_free_set
    lda BUFA_OAM_SET,x
    sta oam_dma_set
    lda BUFA_EXPLOSION_SOUND,x
    beq :+
    sta EXPLOSION_SOUND_PENDING
:   inc flip_cnt
    bne @nt_done
    inc flip_cnt_hi
@nt_done:
    lda prg8000_sh
    sta MMC5_PRG_8000
    lda #0
    sta push_active
    rts

push_bank_tbl:
    .byte PUSH_BANK_A, PUSH_BANK_B

.else

.export push_run

.macro PUSH_SLOT c
    jmp .ident(.sprintf("cp%02d", c))
.endmacro

.macro GEN_PUSH_BANK bufnt, bufex
    ; push_col is logical progress through a bit-reversal schedule.  Spreading
    ; each source frame over the viewport avoids one wide old/new-frame seam.
    PUSH_SLOT 0
    PUSH_SLOT 16
    PUSH_SLOT 8
    PUSH_SLOT 24
    PUSH_SLOT 4
    PUSH_SLOT 20
    PUSH_SLOT 12
    PUSH_SLOT 28
    PUSH_SLOT 2
    PUSH_SLOT 18
    PUSH_SLOT 10
    PUSH_SLOT 26
    PUSH_SLOT 6
    PUSH_SLOT 22
    PUSH_SLOT 14
    PUSH_SLOT 30
    PUSH_SLOT 1
    PUSH_SLOT 17
    PUSH_SLOT 9
    PUSH_SLOT 25
    PUSH_SLOT 5
    PUSH_SLOT 21
    PUSH_SLOT 13
    PUSH_SLOT 29
    PUSH_SLOT 3
    PUSH_SLOT 19
    PUSH_SLOT 11
    PUSH_SLOT 27
    PUSH_SLOT 7
    PUSH_SLOT 23
    PUSH_SLOT 15
    PUSH_SLOT 31
    .repeat 32, c
    .ident(.sprintf("cp%02d", c)):
        lda #$20            ; VRAM $2000 + column, stepping +32 per write
        sta $2006
        lda #c
        sta $2006
        .repeat ::VIEW_ROWS, r
        lda bufnt + c*::VIEW_ROWS + r
        sta $2007
        .endrepeat
        .repeat ::VIEW_ROWS, r
        lda bufex + c*::VIEW_ROWS + r
        sta ::EXRAM + r*32 + c
        .endrepeat
        rts
    .endrepeat
.endmacro

.segment "PUSHA"
.proc push_bank_a
    GEN_PUSH_BANK BUFA_NT, BUFA_EX
.endproc

.segment "PUSHB"
.proc push_bank_b
    GEN_PUSH_BANK BUFB_NT, BUFB_EX
.endproc

.segment "FIXED"

; Push up to push_quota columns of the front buffer. When all 32 columns of a
; frame have been pushed, swaps to the back buffer if the composer has flagged
; it ready (back_ready) — so a window never idles while work exists.
push_run:
    lda #1                  ; NMI checks this before starting its own push
    sta push_active
    bit $2002               ; reset the $2006 write latch
    lda #>PUSH_JMP          ; constant $80 across all column dispatches
    sta push_vec+1
    ldx front_buf
    lda push_bank_tbl,x
    sta MMC5_PRG_8000
@loop:
    lda push_quota
    beq @out
    lda push_col
    cmp #VIEW_COLS
    bcc @dopush
    lda back_ready          ; frame fully pushed; new one ready?
    beq @out
    lda front_buf
    eor #1
    sta front_buf
    tax
    lda push_bank_tbl,x
    sta MMC5_PRG_8000
    lda #0
    sta push_col
    sta back_ready
    beq @loop               ; always taken
@dopush:
    lda push_col            ; vector = $8000 + schedule slot*3
    asl
    adc push_col
    sta push_vec
    jsr @indirect
    inc push_col
    lda push_col
    cmp #VIEW_COLS
    bne @next
    inc flip_cnt            ; full frame on screen
    bne @next
    inc flip_cnt_hi
@next:
    dec push_quota
    jmp @loop
@out:
    lda prg8000_sh          ; restore whatever bank the main thread had
    sta MMC5_PRG_8000
    lda #0
    sta push_active
    rts
@indirect:
    jmp (push_vec)

push_bank_tbl:
    .byte PUSH_BANK_A, PUSH_BANK_B

.endif
