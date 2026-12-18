; Forced-blank startup title. NMI and the MMC5 scanline IRQ remain disabled,
; so this can temporarily own ExRAM, CHR window 2, and the $8000 PRG window.
.include "zeropage.inc"
.include "mmc5.inc"
.include "globals.inc"

.ifdef E1M1
.import title_nt, title_ex, title_palettes, fireball_tiles
.export show_title

.segment "FIXED"

show_title:
    lda #0
    sta MMC5_IRQ_EN
    sta MMC5_IRQ_CMP
    lda MMC5_IRQ_EN     ; acknowledge an IRQ retained across a soft reset
    lda #TITLE_PRG_BANK
    sta MMC5_PRG_8000
    sta prg8000_sh

    ; Upload the four background palettes + sprite palette 0 for skill pips.
    bit $2002
    lda #$3F
    sta $2006
    lda #$00
    sta $2006
    ldx #0
@palette:
    lda title_palettes,x
    sta $2007
    inx
    cpx #16
    bne @palette
    ; Sprite palette 0 ($3F10-$3F13): glowing red/orange skill indicator pips
    lda #$0F
    sta $2007
    lda #$16
    sta $2007
    lda #$27
    sta $2007
    lda #$37
    sta $2007

    ; Upload 960 tile bytes, then clear the unused attribute table. MMC5
    ; extended attributes supply both palette and CHR bank per cell.
    lda #<title_nt
    sta m2_ptr
    lda #>title_nt
    sta m2_ptr+1
    bit $2002
    lda #$20
    sta $2006
    lda #$00
    sta $2006
    jsr @copy_960_ppu
    ldx #64
    lda #0
@clear_attributes:
    sta $2007
    dex
    bne @clear_attributes

    ldx #0
@copy_exattr:
    lda title_ex,x
    sta EXRAM,x
    lda title_ex+$100,x
    sta EXRAM+$100,x
    lda title_ex+$200,x
    sta EXRAM+$200,x
    cpx #192
    bcs @skip_tail
    lda title_ex+$300,x
    sta EXRAM+$300,x
@skip_tail:
    inx
    bne @copy_exattr

    lda #TITLE_CHR_WINDOW
    sta MMC5_CHR_HI
    mmc5_exram_attr_mode
    bit $2002
    lda #0
    sta $2005
    sta $2005
    ; Default to Hurt Me Plenty (idx=1, mask=2) so pressing Start immediately
    ; enters standard HMP; Select/D-pad cycles Easy (1) / HMP (2) / UV (4).
    lda #1
    sta GAME_SKILL_IDX
    lda #2
    sta GAME_SKILL
    lda #0
    sta joy1_prev
    ; Clear OAM shadow page ($0200-$02FF) once before title rendering begins
    lda #$FF
    ldx #0
@clear_title_oam:
    sta $0200,x
    inx
    bne @clear_title_oam
@first_vblank:
    bit $2002
    bpl @first_vblank
    jsr @upload_skill_oam
    lda #%00101000      ; NMI off, 8x16 sprites, increment 1
    sta $2000
    lda #%00011110      ; BG + sprites on (pips at y=200..215, inside title art)
    sta $2001

@wait_start:
@leave_vblank:
    bit $2002
    bmi @leave_vblank
@next_vblank:
    bit $2002
    bpl @next_vblank
    jsr @read_pad
    lda joy1_prev
    eor #$FF
    and joy1            ; freshly pressed buttons
    pha
    lda joy1
    sta joy1_prev
    pla
    and #$F4            ; Select ($04) or D-pad ($F0) cycles difficulty
    beq @check_start
    and #$50            ; Up ($10) or Left ($40) decrements? else increments
    bne @skill_dec
    ldx GAME_SKILL_IDX
    inx
    cpx #3
    bcc @skill_store
    ldx #0
    beq @skill_store
@skill_dec:
    ldx GAME_SKILL_IDX
    dex
    bpl @skill_store
    ldx #2
@skill_store:
    stx GAME_SKILL_IDX
    lda @skill_mask_tbl,x
    sta GAME_SKILL
    jsr @upload_skill_oam
@check_start:
    lda joy1
    and #$09            ; Start ($08) or A ($01) begins gameplay
    beq @wait_start

    ; Start was sampled in vblank. Restore the reset-time state expected by
    ; the existing gameplay initialization before returning to it.
    lda #0
    sta $2001
    sta $2000
    sta MMC5_IRQ_EN
    sta MMC5_IRQ_CMP
    lda MMC5_IRQ_EN     ; title rendering may have latched a pending IRQ
    lda #0
    sta MMC5_CHR_HI
    sta joy1
    sta joy1_prev
    sta joy_latched
    mmc5_exram_cpu_mode
    lda #0
    tax
@clear_exram:
    sta EXRAM,x
    sta EXRAM+$100,x
    sta EXRAM+$200,x
    sta EXRAM+$300,x
    inx
    bne @clear_exram
    lda #$80
    sta MMC5_PRG_8000
    sta prg8000_sh
    rts

@copy_960_ppu:
    ldx #3
@copy_page:
    ldy #0
@copy_byte:
    lda (m2_ptr),y
    sta $2007
    iny
    bne @copy_byte
    inc m2_ptr+1
    dex
    bne @copy_page
    ldy #0
@copy_tail:
    lda (m2_ptr),y
    sta $2007
    iny
    cpy #192
    bne @copy_tail
    rts

@read_pad:
    lda #0
    sta joy1
    lda #1
    sta $4016
    lda #0
    sta $4016
    ldx #8
@read_bit:
    lda $4016
    and #$03            ; support standard NES (bit 0) and Famicom ext (bit 1)
    cmp #$01
    ror joy1
    dex
    bne @read_bit
    rts

; Upload 1/2/3 glowing fireball pips at y=200 (scanlines 201-216, strictly above
; the y=220..239 bottom border) to show Easy / HMP / Ultra-Violence selection.
@upload_skill_oam:
    ldx #0
    ldy #0
@pip_loop:
    cpx GAME_SKILL_IDX
    bcc @pip_show
    beq @pip_show
    lda #$FF            ; hide unused pip
    bne @pip_y
@pip_show:
    lda #200            ; scanlines 201..216
@pip_y:
    sta $0200,y
    iny
    lda fireball_tiles  ; glowing BAL1A0 orb (already in static sprite CHR!)
    sta $0200,y
    iny
    lda #0              ; sprite palette 0
    sta $0200,y
    iny
    lda @pip_x_tbl,x
    sta $0200,y
    iny
    inx
    cpx #3
    bne @pip_loop
    lda #0
    sta $2003
    lda #$02
    sta $4014           ; clean OAM DMA keeps OAMADDR=0 on 2C02 hardware
    rts

@skill_mask_tbl:
    .byte $01, $02, $04
@pip_x_tbl:
    .byte 112, 124, 136
.endif
