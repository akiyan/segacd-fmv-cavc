/*
 * Phase B5: CAVC delta-stream player, Sub CPU side.
 *
 * HEADER.DAT contains only static boot state through PREBUFFER. BODY.DAT begins
 * with an untimed arm prefix (audio + frame-0 control/patterns), followed by the
 * timed frame-1+ stream. The arm and playback clocks are intentionally distinct.
 *
 * During the timed read, each frame places control sectors first, then payload
 * sectors, then rate padding.  Control feeds the apply ring and payload feeds
 * the PRG-RAM pattern ring.  Each control
 * block is linearized in Word RAM, expanded to Main-CPU output, paired with
 * decoded ADPCM audio and handed over by a 1M Word-RAM bank swap.
 */

.equ CDBIOS,      0x00005F22
.equ CDB_STAT,    0x00005E80
.equ BIOS_DRV_INIT, 0x0010
.equ BIOS_CDB_STAT, 0x0081
.equ BIOS_CDC_STOP, 0x0089
.equ BIOS_CDC_STAT, 0x008A
.equ BIOS_CDC_READ, 0x008B
.equ BIOS_CDC_TRN,  0x008C
.equ BIOS_CDC_ACK,  0x008D
.equ BIOS_ROM_READN,0x0020

	.include "player_constants.inc"
	.include "sub_boot.inc"
.ifdef INGAME
/* In-game module build: a host Sub program loads this image at 0x40000 and
   calls it once per movie (see PLAYER.md, In-game player). It is always
   profile-specialized; the generated constants carry the stream's reduced
   resource budget. */
.ifndef PLAYER_SPECIALIZED
.error "the in-game Sub module requires PLAYER_SPECIALIZE=1"
.endif
.if PC_INGAME != 1
.error "the in-game Sub module requires in-game player constants"
.endif
.endif
.ifdef PLAYER_SPECIALIZED
.if PC_AUDIO_FD_MOD > 0
.equ INCLUDE_AUDIO_FD_DITHER, 1
.endif
.if (PC_FEATURES & 0x0008)
.equ INCLUDE_PATTERN_SUPPLY, 1
.endif
.if (PC_FEATURES & 0x0100)
.equ INCLUDE_WORDBUF_RING, 1
.endif
.if (PC_FEATURES & 0x0200)
.equ INCLUDE_SCROLL, 1
.endif
.endif
.ifndef INGAME
	.include "sp_extension.inc"
.endif
.ifdef MULTIPART
	.include "multipart_player.inc"
.endif

/* The packed cold-run parser is used by every unified pattern-supply stream
   and by the dense 24/30fps cadence.  A legacy lower-rate plain-Prg diagnostic
   build may still omit it to preserve the entry walker. */
.ifdef INCLUDE_PATTERN_SUPPLY
.equ INCLUDE_COLD_RUN_FASTPATH, 1
.else
.ifdef PLAYER_SPECIALIZED
.if PC_PUMP_MASK == 0x03FF
.equ INCLUDE_COLD_RUN_FASTPATH, 1
.endif
.else
.equ INCLUDE_COLD_RUN_FASTPATH, 1
.endif
.endif

.ifdef DEBUG
.ifdef PLAYER_SPECIALIZED
.equ DEBUG_PRGBUF_Q, 1
.if PC_PUMP_MASK == 0x03FF
.equ DEBUG_PRGMIN_DIRECT, 1
.endif
.equ DEBUG_SUB_POLL_GAP, 1
.endif
.endif

.macro PC_MOVE_W runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	move.w	#\constant, \dest
.else
	move.w	\runtime, \dest
.endif
.endm

.macro PC_MOVE_L runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	move.l	#\constant, \dest
.else
	move.l	\runtime, \dest
.endif
.endm

.macro PC_CMP_L runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	cmpi.l	#\constant, \dest
.else
	cmp.l	\runtime, \dest
.endif
.endm

.macro PC_CMP_W runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	cmpi.w	#\constant, \dest
.else
	cmp.w	\runtime, \dest
.endif
.endm

/* Brief indexed addressing sign-extends a .w index. Keep short specialized
   streams keep their word index; long/generic callers load all 32 counter bits. */
.macro ROUTING_LOAD dest
.ifdef PLAYER_SPECIALIZED
.if PC_FRAMES <= 32768
	move.b	(a0,d0.w), \dest
.else
	move.b	(a0,d0.l), \dest
.endif
.else
	move.b	(a0,d0.l), \dest
.endif
.endm

.macro PC_ADD_W runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	addi.w	#\constant, \dest
.else
	add.w	\runtime, \dest
.endif
.endm

.macro PC_SUB_W runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	subi.w	#\constant, \dest
.else
	sub.w	\runtime, \dest
.endif
.endm

.macro PC_AND_W runtime, constant, dest
.ifdef PLAYER_SPECIALIZED
	andi.w	#\constant, \dest
.else
	and.w	\runtime, \dest
.endif
.endm

.equ SUB_GA_BASE, 0x00FF8000
.equ MEMMODE,     SUB_GA_BASE+0x0002
.equ COMCMD0,     SUB_GA_BASE+0x0010
.equ COMCMD1,     SUB_GA_BASE+0x0012
.equ COMCMD2,     SUB_GA_BASE+0x0014	/* SKIP_START: Main's skip request */
.equ COMSTAT0,    SUB_GA_BASE+0x0020
.equ COMSTAT1,    SUB_GA_BASE+0x0022
.equ COMSTAT2,    SUB_GA_BASE+0x0024
.equ GA_STOPWATCH,SUB_GA_BASE+0x000C    /* 12-bit, 30.72us/tick */
/* The 68000 absolute-word form sign-extends 0x800C to the same 24-bit bus
   address and saves two bytes in the DEBUG diagnostic image. */
.equ GA_STOPWATCH_ABS_W,GA_STOPWATCH-0x01000000

.equ SUB_BANK_1M, 0x000C0000
.equ MAIN_WORD_DELTA, 0x00140000 /* Main 0x200000 view minus Sub 0x0C0000 */
.equ DIC_BUF, 0x00FFBA40
.equ DIC_BUF_END, 0x00FFFA40

/* --- CAVC BODY-arm/routing contract (checked by tools/check_player_ring.py) --- */
.equ ROUTING_BYTES,         PC_ROUTING_BYTES
.equ ROUTING_MAX_FRAMES,    83520
.equ ROUTING_SECTOR_BYTES,  2048
.equ ROUTING_SECTOR_SHIFT_A,8
.equ ROUTING_SECTOR_SHIFT_B,3
.equ ROUTING_CTRL_MASK,     0x0007
.equ ROUTING_CTRL_COUNT_MASK,0x0003
.equ ROUTING_WORD4_FLAG,    0x0004
.equ ROUTING_TOTAL_SHIFT,   3
.equ ROUTING_TOTAL_MASK,    0x0038
.equ ROUTING_WORD_SHIFT,    6
.equ ROUTING_WORD_MASK,     0x00C0
.equ ROUTING_MAX_ENTRY,     0x00ED
.equ FEATURE_COLD_RUNS_BIT, 0
.equ FEATURE_VBLANK_CADENCE_BIT, 1
.equ FEATURE_PATTERN_SUPPLY_BIT, 3
.equ FEATURE_SHADOW_UPDATE_LISTS_BIT, 4
.equ FEATURE_VRAM_RAW_PREFETCH_BIT, 5
.equ FEATURE_DICBUF_INDEXED_RUNS_BIT, 6
.equ FEATURE_BOOT_VRAM_SIDECAR_BIT, 7
.equ FEATURE_WORDBUF_RING_BIT, 8
.equ FEATURE_SCROLL_BIT, 9
.equ SHADOW_UPDATE_LIST_BIT, 15
.equ FRAME_TYPE_MASK, 0x6000
.equ FRAME_TYPE_FADE_IN, 0x2000
.equ SHADOW_UPDATE_COUNT_MASK, 0x1FFF
.equ INLINE_CRAM_BYTES, 128
.equ SCROLL_PLANE_CELLS, 2048
.equ ROUTING_COPY_LONGS,    PC_ROUTING_COPY_LONGS
.equ ROUTING_BANK_COPIES,   2
/* Small streams retain their complete PRG staging. Long streams load bank 0
   directly, then mirror it after HEADER EOF through one PRG scratch sector. */
.ifdef PLAYER_SPECIALIZED
.if PC_ROUTING_BYTES > 16384
.equ ROUTING_DIRECT_WORD, 1
.endif
.else
.equ ROUTING_DIRECT_WORD, 1
.endif

/* --- PRG-RAM layout --- */
.ifndef INGAME
/* The BIOS loads this 5 KiB resident image at 0x6000. ISO directory discovery
   uses the timed-ring tail only during boot, before any PrgBuf/frame-0 owner. */
.equ ISO_BUF,     0x00067000
.equ ISO_BUF_BYTES, 0x00010000
.equ SUB_PRG_SAFE_BASE, 0x00007400
.equ SUB_PRG_SAFE_END,  0x00009800
.equ PCM_DEC_BUF,       0x00008000  /* Sub専用decoded PCM scratch。Word-RAM DMAと競合させない */
.equ PCM_DEC_BUF_BYTES, 0x00000600
.equ PCM_DEC_BUF_END,   0x00008600
.ifndef ISO_VERIFY_SP_TAIL
.equ WORD_PENDING0,     0x00008600  /* bank待ちWord sectorをCDCから退避するSub専用scratch */
.equ WORD_PENDING1,     0x00008E00
.equ WORD_PENDING_SAFE_END,0x00009600
.else
/* During qualification these two timed-only destinations reuse the extension
   and APPLY head after frame-0 construction has overwritten both. */
.equ WORD_PENDING0,     0x00076800
.equ WORD_PENDING1,     0x00077000
.equ WORD_PENDING_SAFE_END,0x00077800
.endif
.equ WORD_PENDING3,     0x00076800  /* boot extension tail; timed playback may reuse it */
.equ ADPCM_INDEX_BYTES, 0x00000B20
.equ ADPCM_LUT_BYTES,   0x00000100
.equ ADPCM_DELTA_BYTES, 0x00001640
.ifndef ISO_VERIFY_SP_TAIL
.equ ADPCM_INDICES,     0x00007400  /* 89*16 u16 new-index*32 */
.equ ADPCM_INDICES_END, 0x00007F20
.equ ADPCM_LUT,         0x00009600  /* offset-high -> RF5C164 sign-magnitude */
.equ ADPCM_LUT_END,     0x00009700
.equ ADPCM_DELTAS,      0x0000C000  /* 89*16 s32 signed delta */
.equ ADPCM_DELTAS_END,  0x0000D640
.else
/* The qualification build leaves 0x7400..0x7FFF marker-owned. Its index table
   temporarily uses the normal first pending-sector region; the guarded stream
   therefore uses the two timed-only destinations at the ring/APPLY boundary. */
.equ ADPCM_INDICES,     0x00008600
.equ ADPCM_INDICES_END, 0x00009120
.equ ADPCM_LUT,         0x00009600
.equ ADPCM_LUT_END,     0x00009700
.equ ADPCM_DELTAS,      0x0000C000
.equ ADPCM_DELTAS_END,  0x0000D640
.endif
.equ ADPCM_BOOT_COPY,   0x00076800
.equ ADPCM_BOOT_COPY_BYTES, 0x0058
.equ ADPCM_BOOT_COPY_LONGS, ADPCM_BOOT_COPY_BYTES/4
.equ PCM_BOOT_INIT_OFF, 0x0300
.if PCM_DEC_BUF < SUB_PRG_SAFE_BASE
.error "PCM_DEC_BUF begins below the marker-verified Sub PRG range"
.endif
.if PCM_DEC_BUF_END > SUB_PRG_SAFE_END
.error "PCM_DEC_BUF exceeds the marker-verified Sub PRG range"
.endif
.ifndef ISO_VERIFY_SP_TAIL
.if WORD_PENDING0 != PCM_DEC_BUF_END
.error "Word pending scratch must follow PCM_DEC_BUF"
.endif
.if WORD_PENDING_SAFE_END > SUB_PRG_SAFE_END
.error "Word pending scratch exceeds the marker-verified Sub PRG range"
.endif
.endif
.ifndef ISO_VERIFY_SP_TAIL
.if ADPCM_INDICES_END > PCM_DEC_BUF
.error "ADPCM index table overlaps decoded PCM"
.endif
.if ADPCM_LUT_END > SUB_PRG_SAFE_END
.error "ADPCM output LUT exceeds marker-qualified scratch"
.endif
.if ADPCM_DELTAS_END > 0x0000D800
.error "ADPCM delta table overlaps PrgBuf"
.endif
.endif
.if ISO_BUF+ISO_BUF_BYTES > 0x00077000
.error "boot ISO directory scratch overlaps timed APPLY"
.endif
.if SP_EXTENSION_EXEC_BASE != ADPCM_BOOT_COPY
.error "loaded Sub extension address differs from ADPCM_BOOT_COPY"
.endif
.if SP_EXTENSION_EXEC_BASE+SP_EXTENSION_BYTES > 0x00077000
.error "loaded Sub extension exceeds the boot-time PrgBuf tail"
.endif
.equ SP_STACK,    0x0007FF00        /* スタック最上位(apply端0x7F800の上, 1.8KB) */
/* 0x9800-0xC000 is BIOS-touched during continuous reads. Signed ADPCM deltas
   occupy 0xC000..0xD63F; the physical PrgBuf begins at the next sector. */
.equ RING_BASE,   0x0000D800
.equ RING_SIZE,   0x00069000        /* 420KB; end is the third pending sector */
.equ RING_END,    RING_BASE+RING_SIZE     /* 0x76800 = WORD_PENDING3 */
.equ RING_PATTERNS, RING_SIZE/32
.equ F0PAT_TMP,   0x00072000        /* boot限定: H40最大1120 patterns=36KBを固定scratchから
                                       未使用APPLY先頭まで連続配置し、BODY前に展開する。 */
.ifndef ISO_VERIFY_SP_TAIL
.equ APPLY_BASE,  0x00077000
.equ APPLY_SIZE,  0x00008800        /* 34KB */
.else
.equ APPLY_BASE,  0x00077800
.equ APPLY_SIZE,  0x00008000        /* marker-only pending-sector relocation */
.endif
.equ APPLY_END,   APPLY_BASE+APPLY_SIZE   /* 0x7F800 */
.equ ROUTING_TMP, 0x0007B000        /* boot限定。最大frame0 staging直後の未使用APPLY 16KB */
.equ ROUTING_TMP_BYTES, 16384
.if RING_END != WORD_PENDING3
.error "fourth pending Word sector must begin at the physical PrgBuf end"
.endif
.ifndef ISO_VERIFY_SP_TAIL
.if WORD_PENDING3+0x800 != APPLY_BASE
.error "fourth pending Word sector must end at APPLY_BASE"
.endif
.endif

.else
/* In-game PRG-RAM map: the host lends 0x40000..0x7FFFF. The module image
   (code and state) starts at the base and the ADPCM tables and decoded PCM
   buffer follow it; PrgBuf, the three pending WordBuf sectors and the APPLY
   queue fill the rest up to 0x80000. Frame-0 patterns and the routing stage
   are boot-only overlays on the PrgBuf tail and the APPLY queue, as in the
   standalone map. */
.equ INGAME_PRG_BASE, 0x00040000
.equ INGAME_PRG_END,  0x00080000
.equ APPLY_SIZE,  PC_APPLY_KB*1024
.equ APPLY_END,   INGAME_PRG_END
.equ APPLY_BASE,  APPLY_END-APPLY_SIZE
.equ WORD_PENDING3, APPLY_BASE-0x0800
.equ WORD_PENDING1, APPLY_BASE-0x1000
.equ WORD_PENDING0, APPLY_BASE-0x1800
.equ RING_SIZE,   PC_RING_KB*1024
.equ RING_END,    WORD_PENDING0
.equ RING_BASE,   RING_END-RING_SIZE
.equ RING_PATTERNS, RING_SIZE/32
.equ F0PAT_TMP,   RING_END-0x9000     /* boot only: 36 KiB frame-0 stage */
.equ ROUTING_TMP, APPLY_BASE          /* boot only: routing stage */
.equ ROUTING_TMP_BYTES, APPLY_SIZE
.equ PCM_DEC_BUF_BYTES, (PC_AUDIO_BYTES+0xFF)&0xFF00  /* one frame's decoded PCM */
.equ ADPCM_INDEX_BYTES, 0x00000B20
.equ ADPCM_LUT_BYTES,   0x00000100
.equ ADPCM_DELTA_BYTES, 0x00001640
.equ PCM_DEC_BUF,   RING_BASE-PCM_DEC_BUF_BYTES
.equ ADPCM_LUT,     PCM_DEC_BUF-ADPCM_LUT_BYTES
.equ ADPCM_DELTAS,  ADPCM_LUT-ADPCM_DELTA_BYTES
.equ ADPCM_INDICES, ADPCM_DELTAS-ADPCM_INDEX_BYTES
/* The linker checks that the module image ends at or below this address. */
	.global	ingame_image_limit
	.set	ingame_image_limit, ADPCM_INDICES
.if RING_BASE & 0x07FF
.error "in-game PrgBuf must start on a sector boundary"
.endif
.if PC_PREBUF_PAT*32 > RING_SIZE-0x9000
.error "in-game prebuffer overlaps the frame-0 stage"
.endif
.if PC_ROUTING_BYTES > ROUTING_TMP_BYTES
.error "in-game routing table exceeds its APPLY-area stage"
.endif
.endif

/* --- Word-RAM compact tail (same offsets in both physical banks) --- */
.equ CTRL_SCR,    SUB_BANK_1M+PC_CTRL_SCR_OFFSET
.equ PAD_SCR,     SUB_BANK_1M+PC_PAD_SCR_OFFSET
.equ WORD_BUF0,   SUB_BANK_1M+PC_WR0_OFFSET
.equ WORD_BUF1,   SUB_BANK_1M+PC_WR1_OFFSET
.equ WORD_BUF0_END,SUB_BANK_1M+PC_WR0_END
.equ WORD_BUF1_END,SUB_BANK_1M+PC_WR1_END
.equ WORD_BUF0_CAP,PC_WR0_CAPACITY
.equ WORD_BUF1_CAP,PC_WR1_CAPACITY
.equ ROUTING,     SUB_BANK_1M+PC_ROUTING_OFFSET
.equ O_STATUS,    SUB_BANK_1M+PC_STATUS_OFFSET
.equ ADPCM_TABLE_BYTES, 8800
.equ ADPCM_TABLE_SECTORS, 5
.ifndef INGAME
.if SP_EXTENSION_LOAD_BASE != ROUTING_TMP+ADPCM_TABLE_BYTES
.error "Sub extension preload must follow the ADPCM table image"
.endif
.if SP_EXTENSION_BYTES > ADPCM_TABLE_SECTORS*0x800-ADPCM_TABLE_BYTES
.error "Sub extension exceeds the existing ADPCM sector padding"
.endif
.if SP_EXTENSION_BYTES < ADPCM_BOOT_COPY_BYTES
.error "Sub extension does not contain the complete qualified ADPCM entry"
.endif
.ifdef PLAYER_SPECIALIZED
.if PC_ROUTING_SEC <= 4
/* Up to 8 KiB of routing ends at ROUTING_TMP+0x2000.  The extension begins at
   ROUTING_TMP+8,800, leaving its second entry intact until prebuffer completes. */
.equ ROUTING_EXTENSION_IN_STAGE, 1
.endif
.endif
.endif

/* --- Word-RAM output read by Main ---
   O_UPDS is absent: Main re-walks CTRL_SCR directly. The generated Wr0/Wr1
   starts reserve the complete parity-specific O_LOADS peak before WordBuf. */
.ifdef INGAME
/* The in-game budget is the top of each bank. */
.equ O_NRUN,    SUB_BANK_1M+PC_BANK_BASE+0x0000
.equ O_NLOAD,   SUB_BANK_1M+PC_BANK_BASE+0x0002
.equ O_LOADS,   SUB_BANK_1M+PC_BANK_BASE+0x0004
.else
.equ O_NRUN,    SUB_BANK_1M+0x0000
.equ O_NLOAD,   SUB_BANK_1M+0x0002
.equ O_LOADS,   SUB_BANK_1M+0x0004
.endif
.equ O_SLIP,   O_STATUS+0x00
.equ O_DSY,    O_STATUS+0x7E
.equ O_CTRLWAIT,O_STATUS+0x18
.equ O_BODYWAIT,O_STATUS+0x1A
.equ O_AUDIOLEFT,O_STATUS+0x1C
.equ O_RESYNC, O_STATUS+0x20
.equ O_LEAD,   O_STATUS+0x22
.ifdef DEBUG_PRGBUF_Q
.equ O_PRGMIN, O_STATUS+0x24
.endif
.ifdef DEBUG_SUB_POLL_GAP
.equ O_PUMPGAP,O_STATUS+0x26
.equ O_PRGPEAK,O_STATUS+0x28
.equ O_READAHEAD,O_STATUS+0x2A
.endif
.equ O_HDR,    O_STATUS+0x80
/* Boot stage: BVRM sidecar records only (palette tables ride the Main-IP
   image, not the disc). The header keeps the paltab_sec field name. */
.equ PALTAB_STAGE_OFF, 0x0000
.equ PALTAB_STAGE_BYTES, 0x6000
.ifdef INGAME
.equ O_PALTAB_STAGE, SUB_BANK_1M+PC_BANK_BASE+PALTAB_STAGE_OFF
.else
.equ O_PALTAB_STAGE, SUB_BANK_1M+PALTAB_STAGE_OFF
.endif
.equ DIC_STAGE_OFF, 0x6000
.ifdef INGAME
.equ DIC_STAGE, SUB_BANK_1M+PC_BANK_BASE+DIC_STAGE_OFF
.else
.equ DIC_STAGE, SUB_BANK_1M+DIC_STAGE_OFF
.endif
.equ DIC_STAGE_PATTERNS, 512
.ifdef INGAME
.if PC_BANK_BASE+PALTAB_STAGE_BYTES > PC_STATUS_OFFSET
.error "in-game boot stage overlaps the Word-RAM tail"
.endif
.if PC_DIC_SECTORS != 0
.error "the in-game Word-RAM budget has no DicBuf stage"
.endif
.endif

/* --- RF5C164 output reconstructed from ADPCM --- */
.equ PCM_ENV,   0x00FF0001
.equ PCM_PAN,   0x00FF0003
.equ PCM_FDL,   0x00FF0005
.equ PCM_FDH,   0x00FF0007
.equ PCM_LSL,   0x00FF0009
.equ PCM_LSH,   0x00FF000B
.equ PCM_ST,    0x00FF000D
.equ PCM_CTRL,  0x00FF000F
.equ PCM_ONOFF, 0x00FF0011
.equ PCM_WAVE,  0x00FF2001
.equ PCM_PLAY_H, 0x00FF0023
/* RF5C164 spec (MEGA-CD HARDWARE MANUAL "PCM SOUND SOURCE" 4-5): an internal
   register write while the IC is sounding needs 384 or more source clock
   cycles before the next access to the IC.  Wave memory is external and only
   needs 16, but the bank select in the control register is internal, so the
   first wave byte of a bank must not follow it immediately or it can still
   land in the previous bank.  A taken dbra is 10 cycles, so 38 iterations
   give 390.  The writer changes bank once per 4096 wave bytes plus twice per
   call, well under 0.2% of a frame at 30 fps. */
.macro PCM_REG_WAIT reg
	moveq	#38, \reg
9:	dbra	\reg, 9b
.endm
.equ WAVE_RING_END, 0x8000
.equ RING_MASK, WAVE_RING_END-1
/* Playback level. One channel at full envelope and pan is the chip's loudest
   voice, and the console mixes it well below a full-scale source. PCM_GAIN/255
   channels therefore play the one wave ring in step: every one but the last at
   envelope 255, the last at the remainder. The chip clips the sum above about
   2.16 full-scale channels. 255 is channel 0 alone. */
.ifndef PCM_GAIN
.equ PCM_GAIN, 255
.endif
.if PCM_GAIN < 255
.error "PCM_GAIN is below one full channel (255)"
.endif
.if PCM_GAIN > 8*255
.error "PCM_GAIN exceeds the eight RF5C164 channels (2040)"
.endif
.equ PCM_LAYERS, (PCM_GAIN+254)/255
.equ PCM_LAST_ENV, PCM_GAIN-255*(PCM_LAYERS-1)
.equ PCM_ON_MASK, (0xFF<<PCM_LAYERS)&0xFF	/* ON/OFF register: 0 = on */
/* 音声リード: 起動時から先行書き込み位置(SYNC_LEAD)で再生を開始する。
   以前は再生位置を0x0000に固定していたため、リング先頭の無音約1.38秒を
	   先に再生して映像が音声より先行していた。BODY-arm audioを同じ位置へ
   先行配置し、PCM_STもSYNC_LEADへ合わせることでframe0と音声の先頭を揃える。
   SYNC_MIN(リード下限)を割ると書込を play+SYNC_LEAD へジャンプ=re-sync(古い音をまたぐ乱れ)。
   重いシーン転換クラスタで映像が数コマ遅れリードが一瞬凹むが、O_LEAD計測で底≈0x5BB(machi_op
   F1056)と実測。起動用先行チャンクを消費する間も不要なre-syncを起こさないよう、
   下限は0(追いついた位置での人工的な再アンカーを禁止)に置く。 */
.equ SYNC_LEAD, 0x3000
.equ SYNC_MIN,  0x0000
.equ SYNC_MAX,  0x6800

.equ HEADER_SECTORS,  1
/* frames/tcols/trows/cells/pool/base/prebuf/routing/mode は HEADER.DAT の
   CAVC headerから起動時に読む(h_* 変数)。焼き込み定数の手動更新は廃止。 */

.equ CMD_STREAM, 0x50
.equ CMD_SWAP,   0x51
.equ STAT_F0_CHUNK, 0x8005		/* in-game: one frame-0 O_LOADS chunk is ready */
.equ STAT_FAIL,  0x80FF			/* in-game: the stream cannot be played */
.equ STAT_BOOT_STAGE, 0x8001		/* sidecar/Dic stage ready for one-time Main copy */
.equ STAT_READY, 0x8003
.equ STAT_END,   0x8004			/* 全フレーム再生完了(MDは15秒待って CMD_STREAM 再送) */

.macro BIOSCALL code
	move.w	#\code, d0
	jsr	CDBIOS
.endm

.text

.ifdef INGAME
/* Host interface. The host Sub program loads this image at its link base
   (0x40000) and calls the entry with a0 pointing at four longs: HEADER.DAT
   LBA, HEADER.DAT sectors, BODY.DAT LBA, BODY.DAT sectors. The call returns
   after the final frame with Word RAM back in 2M mode and owned by Main,
   d0.w = 0 (or 0xBAD1 for a header signature mismatch), d1.w = slips and
   d2.w = control desynchronizations. The interrupt mask and gate-array
   interrupt enables are restored; d3-d7/a0-a6 are preserved.
   Built with INGAME_HOST_PCM, the header says so in bit 0 of its word at +6
   and a word follows the four longs: the RF5C164 ON/OFF register (0 = on)
   the host's own channels need during the call and after it, in its low
   byte. */
ingame_header:
	.ascii	"CAVS"
	.word	1				/* interface version */
.ifdef INGAME_HOST_PCM
	.word	1				/* bit 0: the host's PCM channels play on */
.else
	.word	0
.endif
	.long	ingame_header			/* link base = required load address */
	.long	sp_end-ingame_header		/* image bytes */
	.long	ingame_entry
ingame_entry:
	movem.l	d3-d7/a0-a6, -(sp)
	move.l	sp, ingame_host_sp
	move.w	sr, ingame_host_sr
	move.b	(SUB_GA_BASE+0x33).l, ingame_host_ien
	move.l	(a0)+, header_lba
	move.l	(a0)+, header_total
	move.l	(a0)+, body_lba
	move.l	(a0)+, body_total
.ifdef INGAME_HOST_PCM
	move.w	(a0)+, d0
	ori.b	#(~PCM_ON_MASK)&0xFF, d0	/* the movie's own are off */
	move.b	d0, host_pcm_off
	andi.b	#PCM_ON_MASK, d0
	move.b	d0, host_pcm_on
.endif
	/* BIOS sector service is interrupt driven, exactly as in do_stream. */
	ori.b	#0x3C, (SUB_GA_BASE+0x33).l
	move.w	#0x2000, sr
1:
	BIOSCALL BIOS_CDB_STAT
	andi.b	#0xF0, (CDB_STAT).w
	bne	1b
	/* 1M mode. The movie uses only the top of each bank, which leaves the
	   host's low 2M Word-RAM data intact. */
	andi.b	#0xFA, (MEMMODE+1).l
	bset	#2, (MEMMODE+1).l
1:
	cmpi.w	#CMD_STREAM, (COMCMD0).l
	bne.s	1b
	move.w	#CMD_STREAM, (COMSTAT0).l
	bra	stream_start
.else
sp_header:
	.ascii	"MAIN       "
	.byte	0
	.word	0x0100
	.word	0
	.long	0
	/* BIOS module ownership covers only this resident base image. */
	.long	sp_end-sp_header
	.long	sp_jmptbl-sp_header
	.long	0
sp_jmptbl:
	.word	sp_init-sp_jmptbl
	.word	sp_main-sp_jmptbl
	.word	sp_int2-sp_jmptbl
	.word	sp_user-sp_jmptbl
	.word	0

.global sp_init
sp_init:
	move.w	#0x2700, sr
	andi.w	#0xFFFA, (MEMMODE).l
.ifndef MULTIPART
	move.w	#0, (COMSTAT0).l
.endif
	move.w	#0, (COMSTAT1).l
	rts

.ifdef MULTIPART
.global multipart_player_entry
multipart_player_entry:
	bsr.s	sp_init
	bra.w	sp_main
.endif

.global sp_main
sp_main:
.ifndef MULTIPART
	/* The BIOS can still need INT2 after sp_init returns. Acknowledge only
	   once the BIOS has entered the resident player's command loop. */
	move.w	#STAT_SUB_BOOTED, (COMSTAT0).l
.endif
command_loop:
	tst.w	(COMCMD0).l
	bne	1f
	bra	command_loop
1:
	cmp.w	#CMD_STREAM, (COMCMD0).l
	beq	do_stream
	move.w	(COMCMD0).l, (COMSTAT0).l
2:
	tst.w	(COMCMD0).l
	bne	2b
	move.w	#0, (COMSTAT0).l
	bra	command_loop

do_stream:
	movea.l	#SP_STACK, sp
	move.w	#CMD_STREAM, (COMSTAT0).l
	/* BIOSのCDCセクタ管理は割り込み駆動。IENを立てsrを下げないと、連続読みで
	   ポーリングの隙間にセクタが化け/欠ける(実証: XOR不一致)。元プレイヤと同じ設定。 */
	ori.b	#0x04, (SUB_GA_BASE+0x37).l	/* HOCK: enable CDD communication */
	ori.b	#0x3C, (SUB_GA_BASE+0x33).l	/* IEN: enable INT2-5 (timer/CDD/CDC) */
	move.w	#0x2000, sr			/* enable ints BEFORE the BIOS calls */
.ifndef MULTIPART
	andi.b	#0xFA, (MEMMODE+1).l
.endif
	lea	drv_init_tracklist, a0
	BIOSCALL BIOS_DRV_INIT
1:
	BIOSCALL BIOS_CDB_STAT
	andi.b	#0xF0, (CDB_STAT).w
	bne	1b
.ifdef MULTIPART
	/* Qualified SP-GAP: saved HEADER/BODY extents, after BIOS init. */
	lea	0x00007F30.w, a0
	move.l	(a0)+, (header_lba).w
	move.l	(a0)+, (header_total).w
	move.l	(a0)+, (body_lba).w
	move.l	(a0)+, (body_total).w
.else
	bsr	init_iso9660
	lea	file_header, a0
	bsr	find_file		/* d0=LBA, d1=sector count */
	move.l	d0, (header_lba).w
	move.l	d1, (header_total).w
	lea	file_body, a0
	bsr	find_file
	move.l	d0, (body_lba).w
	move.l	d1, (body_total).w
.endif
	bset	#2, (MEMMODE+1).l
.endif
stream_start:
	/* Every replay reloads the immutable startup file, builds frame 0 while the
	   timed reader is idle, then starts BODY.DAT from its own ISO extent. */
	clr.w	(slip_count).w
	clr.l	(desync_count).w			/* desync_count + adjacent resync_count */
	clr.w	(COMSTAT1).l
	clr.w	(COMSTAT2).l
	clr.l	(drain_frame).w
.ifdef INCLUDE_WORDBUF_RING
	clr.w	(word_pending_count).w
.endif
.ifdef DEBUG_SUB_POLL_GAP
	clr.w	(O_PRGPEAK).l
	clr.w	(O_READAHEAD).l
.endif
.ifdef INGAME_HOST_PCM
	move.b	host_pcm_off, (PCM_ONOFF).l
.else
	move.b	#0xFF, (PCM_ONOFF).l		/* extension initializes the channel after HEADER load */
.endif
	clr.w	(pcm_running).w
.ifdef INCLUDE_AUDIO_FD_DITHER
	clr.w	(audio_fd_phase).w
.endif
	move.l	header_lba, d0
	move.l	header_total, d1
	bsr	issue_file_readn		/* complete startup file */
	/* ヘッダ1secをSTAGEへ取り込む。magicは識別データでありruntime判定には使わない。 */
	moveq	#HEADER_SECTORS, d0
	lea	PAD_SCR, a0
	bsr	drain_lin
	/* ヘッダ解析(>4sHHHHHHHH + >LLLL + mode@36)。焼き込み定数を廃し実行時に読む */
.ifdef PLAYER_SPECIALIZED
	/* The generated constants came from contract bytes 4..61; magic bytes 0..3
	   are identifying data only. A different
	   profile has a different signature at offset 192 and must stop before any
	   immediate geometry/timing value can reach the hot path. */
	cmpi.l	#PC_SIGNATURE, (PAD_SCR+192).l
	beq.s	1f
	move.w	#0xBAD1, (COMSTAT1).l
	bra	bad_header
1:
	clr.w	sec_acc
.if PC_CADENCE_PERIOD == 2
	clr.w	sec_phase
.endif
	clr.w	lead
.else
	lea	PAD_SCR, a0
	moveq	#0, d1
	move.b	37(a0), d1
	swap	d1
	move.w	4(a0), d1
	tst.l	d1
	beq	bad_header
	cmpi.l	#ROUTING_MAX_FRAMES, d1		/* count includes the header high byte */
	bhi	bad_header
	move.l	d1, h_frames
	addi.l	#ROUTING_SECTOR_BYTES-1, d1
	lsr.l	#ROUTING_SECTOR_SHIFT_A, d1
	lsr.l	#ROUTING_SECTOR_SHIFT_B, d1	/* exact ceil(frames/2048), including the high count bit */
	cmp.l	24(a0), d1			/* long compare also rejects a nonzero high half */
	bne	bad_header
	move.w	d1, h_routing_sec
	move.w	12(a0), h_pool			/* tile pool slots; validates run-descriptor bounds */
	move.w	10(a0), d0			/* cells */
	move.w	d0, h_cells
	addq.w	#7, d0
	lsr.w	#3, d0
	move.w	d0, h_bmbytes			/* ceil(cells/8) */
	move.l	28(a0), d0
	move.w	d0, h_prebuf_sec
	move.l	20(a0), h_prebuf_pat
	move.l	38(a0), d0			/* BODY-arm frame0 control sectors */
	tst.w	d0
	beq	bad_header
	move.w	d0, h_f0_ctrl_sec
	move.l	42(a0), d0			/* BODY-arm frame0 pattern sectors */
	tst.w	d0
	beq	bad_header
	move.w	d0, h_f0_pat_sec
	move.l	46(a0), d0			/* boot-stage sectors */
	cmpi.w	#12, d0				/* v13 boot-stage upper bound: 24KB=12 sectors */
	bls	1f
	moveq	#12, d0
1:
	move.w	d0, h_paltab_sec
	/* Adapt both mid-expand and wave-writer polls to nominal fps.  Pattern
	   supply independently selects the cold-run parser at every cadence. */
	move.w	#0x03FF, d1
	move.w	#0x01FF, d2
	move.w	54(a0), d0			/* nominal fps; zero safely selects dense polling */
	cmp.w	#24, d0
	bhs	pm_set
	moveq	#63, d1
	move.w	#0x00FF, d2
pm_set:
	move.w	d1, pump_mask
	move.w	d2, wave_pump_mask
	tst.w	d0
	beq	bad_header			/* v9 rate modulus must be nonzero */
	move.w	52(a0), d0
	move.w	d0, h_audio_bytes
	move.w	56(a0), d1			/* RF5C164 frequency delta for fixed chunks */
	tst.w	d1
	beq	bad_header
	move.w	d1, h_audio_fd
	move.w	60(a0), h_features		/* optional stream features */
	btst	#2, h_features+1
	bne	bad_header			/* removed audio-codec flag is reserved */
.ifndef PLAYER_SPECIALIZED
	btst	#FEATURE_SCROLL_BIT-8, h_features
	bne	bad_header			/* generic player rejects rolling-plane scroll streams */
.endif
	move.w	h_features, d1
	andi.w	#0x0010, d1
	beq.s	1f
	btst	#FEATURE_PATTERN_SUPPLY_BIT, h_features+1
	beq	bad_header			/* list controls require authoritative run suffixes */
1:
	btst	#FEATURE_PATTERN_SUPPLY_BIT, 61(a0)
	bne	bad_header			/* supply needs generated preload counts/addresses */
	move.w	d0, d1
	btst	#0, d1				/* two decoded samples per packed byte */
	bne	bad_header
	lsr.w	#1, d1
	addq.w	#4, d1				/* predictor.w + index.b + reserved.b */
	move.w	d1, h_audio_control_bytes
	/* Feature bit 1 selects an exact NTSC VBlank cadence. Fixed-N streams use
	   1001*N/800 sectors per frame. Nominal 24fps uses two steps, 2002/800
	   then 3003/800, in the same phase as Main's 2/3-VBlank display cadence. */
	clr.w	sec_cadence_period
	move.w	54(a0), d0			/* nominal fps */
	move.w	d0, d2				/* legacy modulus = nominal fps */
	move.w	#75, d1				/* precompute 75/fps quotient+remainder once */
	btst	#FEATURE_VBLANK_CADENCE_BIT, 61(a0)
	beq	2f
	move.w	#1, sec_cadence_period
	move.w	50(a0), d3			/* first authoritative VBlank interval */
	tst.w	d3
	beq	bad_header
	cmpi.w	#4, d3				/* current routing/stopwatch contract supports N1..N4 */
	bhi	bad_header
	cmpi.w	#24, d0
	beq.s	1f
	move.w	d0, d4				/* fixed cadence must be a named divisor of 60 */
	mulu.w	d3, d4
	cmpi.l	#60, d4
	bne	bad_header
	move.w	d3, d1
	mulu.w	#1001, d1
	move.w	#800, d2
	bra.s	2f
1:
	cmpi.w	#2, d3				/* 24fps cadence is specifically 2,3 */
	bne	bad_header
	move.w	#2, sec_cadence_period
	move.w	#2002, d1
	move.w	#800, d2
	move.w	#3, sec_alt_base
	move.w	#603, sec_alt_rem
2:
	move.w	d2, sec_mod
	divu.w	d2, d1
	move.w	d1, sec_base
	swap	d1
	move.w	d1, sec_rem
	cmpi.w	#2, sec_cadence_period
	beq.s	1f
	move.w	sec_base, sec_alt_base
	move.w	sec_rem, sec_alt_rem
1:
	/* Controls carry future chunks, so no live audio write is skipped. */
	move.w	58(a0), h_audio_pre_sec
	beq	bad_header
	move.w	h_audio_pre_sec, d0
	add.w	h_f0_ctrl_sec, d0
	add.w	h_f0_pat_sec, d0
	move.w	d0, h_body_arm_sec
	clr.w	sec_acc
	clr.w	sec_phase
	clr.w	lead
.endif
	bra.s	header_accepted
bad_header:
.ifdef INGAME
	/* Tell the in-game Main to give up, then return the failure to the
	   host instead of halting its Sub program. */
	move.w	#STAT_FAIL, (COMSTAT0).l
1:
	tst.w	(COMCMD0).l
	bne.s	1b
	clr.w	(COMSTAT0).l
	move.w	#0xBAD1, d0
	bra	ingame_return
.endif
	bra	bad_header
header_accepted:
	/* MDへヘッダ写しを渡す(frame0と同じバンクに書く=swap後にMDが読める) */
	lea	(O_HDR).l, a1
	moveq	#32-1, d1			/* 64B */
1:
	move.w	(a0)+, (a1)+
	dbra	d1, 1b
	/* The boot stage and DicBuf are handed to Main before frame 0 exists. Main
	   copies them to their persistent Main-RAM/VRAM homes and returns this bank,
	   allowing the same front-of-bank bytes to become O_LOADS and WordBuf. */
	.ifdef PLAYER_SPECIALIZED
	moveq	#PC_PALTAB_SEC, d0
	.else
	move.w	h_paltab_sec, d0
	beq	1f
	.endif
	lea	(O_PALTAB_STAGE).l, a0
	bsr	drain_lin_staged		/* CDC_TRN直行を避けSTAGE経由(スリップ防止) */
1:
.ifdef INCLUDE_PATTERN_SUPPLY
.if PC_DIC_SECTORS > 0
	moveq	#PC_DIC_SECTORS, d0
	lea	DIC_STAGE, a0
	bsr	drain_lin_staged
.endif
.endif
	/* This handoff is an intentional HEADER read boundary. Stop the finite
	   boot read before Main owns the bank; no arriving sector is allowed to
	   turn the copy interval into an unexpected slip. */
	BIOSCALL BIOS_CDC_STOP
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	move.w	#STAT_BOOT_STAGE, (COMSTAT0).l
1:
	tst.w	(COMCMD1).l
	beq.s	1b
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	clr.w	(COMSTAT0).l
	/* Restart at the first unread HEADER sector. reseek_readn deliberately
	   preserves the original file anchor used by exact MSF recovery. */
	.ifdef PLAYER_SPECIALIZED
	moveq	#HEADER_SECTORS+PC_PALTAB_SEC+PC_DIC_SECTORS, d0
	.else
	moveq	#HEADER_SECTORS, d0
	add.w	h_paltab_sec, d0
	.endif
	add.l	header_lba, d0
	move.l	stream_remaining, d1
	bsr	reseek_readn

	/* The five-sector image holds the unchanged 8,800-byte ADPCM tables,
	   followed by the checked boot extension in existing sector padding.
	   Keep the qualified 88-byte ADPCM copy byte-for-byte identical.  A route
	   longer than 8 KiB can overwrite the staged second entry, so only that
	   uncommon build copies the complete extension before routing is loaded. */
	moveq	#ADPCM_TABLE_SECTORS, d0
	lea	ROUTING_TMP, a0
	bsr	drain_lin_staged
.ifdef INGAME
	bsr	ingame_adpcm_install
.else
	lea	SP_EXTENSION_LOAD_BASE, a0
	lea	SP_EXTENSION_EXEC_BASE, a1
.ifdef ROUTING_EXTENSION_IN_STAGE
	move.w	#ADPCM_BOOT_COPY_LONGS-1, d0
.else
	move.w	#SP_EXTENSION_LONGS-1, d0
.endif
1:
	move.l	(a0)+, (a1)+
	dbra	d0, 1b
	jsr	ADPCM_BOOT_COPY
.endif
	/* Wr0 is the physical frame-0 bank and Wr1 is the other bank. Their
	   generated starts and sector-rounded capacities differ. Two toggles
	   restore the frame-0 bank phase. */
.ifdef INCLUDE_PATTERN_SUPPLY
.if PC_WR0_SECTORS > 0
	moveq	#PC_WR0_SECTORS, d0
	lea	WORD_BUF0, a0
	bsr	drain_lin_staged
.endif
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
.if PC_WR1_SECTORS > 0
	moveq	#PC_WR1_SECTORS, d0
	lea	WORD_BUF1, a0
	bsr	drain_lin_staged
.endif
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
.endif
	/* WordBuf boot contents are the first ring turn. The timed writer starts
	   immediately after them and normalizes an exactly-full preload to base.
	   Both addresses are assembly constants; fold the wrap before linking to
	   keep long-route builds inside the fixed resident Sub allocation. */
.ifdef INCLUDE_WORDBUF_RING
.if WORD_BUF0+(PC_WR0_PATTERNS*32) < WORD_BUF0_END
	move.l	#WORD_BUF0+(PC_WR0_PATTERNS*32), d0
.else
	move.l	#WORD_BUF0, d0
.endif
	move.l	d0, word_write_ptr0
.if WORD_BUF1+(PC_WR1_PATTERNS*32) < WORD_BUF1_END
	move.l	#WORD_BUF1+(PC_WR1_PATTERNS*32), d0
.else
	move.l	#WORD_BUF1, d0
.endif
	move.l	d0, word_write_ptr1
	move.w	#PC_WR0_PATTERNS, word_level0
	move.w	#PC_WR1_PATTERNS, word_level1
.endif
.ifdef INCLUDE_COLD_RUN_FASTPATH
	move.l	#WORD_BUF0, word_read_ptr0
	move.l	#WORD_BUF1, word_read_ptr1
.endif
	/* HEADER ends with the static routing table and frame-1 Prg prebuffer. */
	moveq	#0, d0
	PC_MOVE_W h_routing_sec, PC_ROUTING_SEC, d0
.ifdef ROUTING_DIRECT_WORD
	lea	ROUTING, a0			/* bank 0 owns the whole route before HEADER EOF */
.else
	lea	ROUTING_TMP, a0
.endif
	bsr	drain_lin_staged
	/* prebuffer(PREBUF1=frame1満タン) → STAGE経由でリング下部(RING_BASE)へ */
	move.l	#RING_BASE, ring_tail
	PC_MOVE_W h_prebuf_sec, PC_PREBUF_SEC, d7
	tst.w	d7
	beq	pb_done
pb_lp:
	movem.l	d7, -(sp)
	lea	PAD_SCR, a0
	bsr	drain1
	movea.l	ring_tail, a1
	bsr	stage_copy
	movem.l	(sp)+, d7
	movea.l	ring_tail, a0
	lea	0x800(a0), a0
	move.l	a0, ring_tail
	subq.w	#1, d7
	move.w	d7, (COMSTAT1).l		/* boot UI: remaining PrgBuf preload sectors */
	bne	pb_lp
pb_done:
	/* Clearing all 64 KiB of wave RAM is intentionally outside the finite
	   HEADER read. Running this extension while sectors are still arriving
	   leaves a long unpumped interval and can lose the next sector. The staged
	   copy survives a short route; longer routes preserve the complete copy at
	   its execution address. */
.ifdef PLAYER_SPECIALIZED
	move.w	#PC_AUDIO_FD, d0
.else
	move.w	h_audio_fd, d0
.endif
.ifdef INGAME
	bsr	ingame_pcm_init
.else
.ifdef ROUTING_EXTENSION_IN_STAGE
	jsr	(SP_EXTENSION_LOAD_BASE+PCM_BOOT_INIT_OFF).l
.else
	jsr	(SP_EXTENSION_EXEC_BASE+PCM_BOOT_INIT_OFF).l
.endif
.endif
	move.w	#SYNC_LEAD, write_ptr
	/* HEADER.DAT is exhausted before validation/copying and bank toggles.
	   Long routes use one PRG scratch sector, never a 64 KiB live allocation. */
.ifdef ROUTING_DIRECT_WORD
	lea	ROUTING, a0
.else
	lea	ROUTING_TMP, a0
.endif
	lea	ROUTING, a1
	PC_MOVE_L h_frames, PC_FRAMES, d7
.ifdef PLAYER_SPECIALIZED
	move.w	#ROUTING_COPY_LONGS, d5
.else
	move.w	h_routing_sec, d5
	lsl.w	#8, d5
	lsl.w	#1, d5			/* actual route sectors * 512 longs */
.endif
	PC_MOVE_L h_prebuf_pat, PC_PREBUF_PAT, d6
	lea	ring_head, a4
	lea	drain_k, a5
.ifdef INGAME
	bsr	ingame_routing_prepare
.else
.ifdef ROUTING_EXTENSION_IN_STAGE
	jsr	(SP_EXTENSION_LOAD_BASE+ADPCM_BOOT_COPY_BYTES).l
.else
	jsr	(SP_EXTENSION_EXEC_BASE+ADPCM_BOOT_COPY_BYTES).l
.endif
.endif
	tst.w	d0
	bne	bad_header

	/* BODY begins with an explicit untimed arm. Read only that finite prefix so
	   no timed sector can arrive while frame-0 patterns still overlap the ring
	   tail/APPLY scratch. HEADER and BODY ISO extents are independent. */
	moveq	#0, d1
	PC_MOVE_W h_body_arm_sec, PC_BODY_ARM_SEC, d1
	move.l	body_total, d0
	cmp.l	d1, d0
	blo	bad_header
	move.l	body_lba, d0
	bsr	issue_file_readn

	/* The first arm region contains one decoded PCM chunk per sector. Live
	   controls keep carrying future chunks, preserving source sample order. */
.ifdef INGAME
.if PC_AUDIO_BYTES > 2048
	/* Below about 11 fps a chunk takes two whole sectors. They are staged in
	   the frame-0 pattern area, which the arm fills only afterwards. */
.if PC_AUDIO_BYTES > 4096
.error "an arm audio chunk exceeds two sectors"
.endif
	moveq	#PC_AUDIO_PRELOAD_SEC/2, d7
arm_audio_lp:
	movem.l	d7, -(sp)
	lea	F0PAT_TMP, a0
	bsr	drain1
	lea	F0PAT_TMP+0x800, a0
	bsr	drain1
	lea	F0PAT_TMP, a0
	bsr	write_wave_chunk
	movem.l	(sp)+, d7
	subq.w	#1, d7
	bne	arm_audio_lp
.else
	PC_MOVE_W h_audio_pre_sec, PC_AUDIO_PRELOAD_SEC, d7
arm_audio_lp:
	movem.l	d7, -(sp)
	lea	PAD_SCR, a0
	bsr	drain1
	lea	PAD_SCR, a0
	bsr	write_wave_chunk
	movem.l	(sp)+, d7
	subq.w	#1, d7
	bne	arm_audio_lp
.endif
.else
	PC_MOVE_W h_audio_pre_sec, PC_AUDIO_PRELOAD_SEC, d7
arm_audio_lp:
	movem.l	d7, -(sp)
	lea	PAD_SCR, a0
	bsr	drain1
	lea	PAD_SCR, a0
	bsr	write_wave_chunk
	movem.l	(sp)+, d7
	subq.w	#1, d7
	bne	arm_audio_lp
.endif

	/* Frame 0 follows in the same BODY arm. It remains an untimed exact
	   construction and never consumes the timed Prg ring. */
	moveq	#0, d0
	PC_MOVE_W h_f0_ctrl_sec, PC_F0_CTRL_SEC, d0
	lea	CTRL_SCR, a0
	bsr	drain_lin_staged
	move.l	#F0PAT_TMP, (f0_pat_addr).w
	moveq	#0, d0
	PC_MOVE_W h_f0_pat_sec, PC_F0_PAT_SEC, d0
	movea.l	f0_pat_addr, a0
	bsr	drain_lin_staged
	BIOSCALL BIOS_CDC_STOP

	/* The extension prepared the steady-state queues and exact ring tail.
	   BODY-arm storage is complete, so expand frame 0 with no active CD read. */
.ifdef INGAME
	bsr	expand_frame0_ingame
.else
	bsr	expand_frame
.endif
	clr.w	(f0_expand).w

	/* Initialize the logical timed state while the CD remains stopped.  The
	   frame-0 bank must reach Main before any timed BODY sector can arrive. */
.ifdef DEBUG_PRGBUF_Q
	PC_MOVE_W h_prebuf_pat+2, PC_PREBUF_PAT, d0
	move.w	d0, (ring_level).w
.endif
	move.l	#1, (drain_frame).w
	move.l	#RING_BASE, (ring_head).w

frame0_handoff:
	/* One CMD_STREAM command spans startup. Hand frame 0 to Main with the
	   suffix still stopped; Main shows frame=FFFF, builds and flips frame=0000, then
	   clears CMD_STREAM to launch the first timed BODY read. */
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
.ifdef INCLUDE_WORDBUF_RING
	move.w	#1, (word_owned_bank).w		/* Main owns frame-0 bank; Sub owns Wr1 */
.endif
	move.w	#STAT_READY, (COMSTAT0).l
frame0_ready_wait:
	tst.w	(COMCMD0).l
	bne.s	frame0_ready_wait

timed_suffix_start:
	/* The frame-0 flip has happened. Start the one continuous timed read now.
	   ROM_READN has a startup interval before its first 75 Hz sector. Keep PCM
	   stopped through that interval, then start it immediately after the first
	   frame-1 control sector has arrived. The rest of frame 1's physical slot
	   supplies the normal frame-0 audio/display interval before Main proceeds. */
.ifdef PLAYER_SPECIALIZED
.if PC_FRAMES < 2
	bra	timed_suffix_armed
.endif
.else
	cmpi.l	#2, h_frames
	blo	timed_suffix_armed
.endif
.ifndef PLAYER_SPECIALIZED
	tst.l	body_total
	beq	timed_suffix_armed
.endif
	moveq	#0, d2
	PC_MOVE_W h_body_arm_sec, PC_BODY_ARM_SEC, d2
	move.l	body_lba, d0
	add.l	d2, d0
	move.l	body_total, d1
	sub.l	d2, d1
	beq	timed_suffix_armed
	bsr	issue_file_readn
arm_frame1:
	bsr	pump1_core
	tst.w	pcm_running
	bne.s	1f
	/* The first routed sector is frame 1 control. drain_k is nonzero while
	   its physical slot remains open; a one-sector slot instead advances
	   drain_frame directly. Both cases prove that ROM_READN is flowing. */
	tst.w	drain_k
	bne.s	2f
	cmpi.l	#2, drain_frame
	blo.s	1f
2:
	bsr	pcm_on
1:
	cmpi.l	#2, drain_frame
	blo	arm_frame1
	bra.s	startup_ready
timed_suffix_armed:
	/* A one-frame/empty suffix has no first timed sector to anchor PCM. */
	bsr	pcm_on
startup_ready:
	/* Release Main only after the complete frame-1 physical slot is armed.
	   PCM has already run through the slot remainder, so frame 1 reaches the
	   next VBlank at the ordinary source-audio position instead of inheriting
	   ROM_READN's startup delay. */
	move.w	#0, (COMSTAT0).l
.equ ISO_HOLD_F0, 0			/* ISO診断: frame0 表示直後に静止(frame0単体の健全性確認) */
.if ISO_HOLD_F0
f0h1:
	bsr	dump_pats			/* 毎周 PREBUF1[0..] を O_LOADS へ(pumpしない=0xD000 pristine維持) */
f0hw:
	cmp.w	#CMD_SWAP, (COMCMD0).l
	bne	f0hw
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
.ifdef INCLUDE_WORDBUF_RING
	eori.w	#1, word_owned_bank
.endif
	move.w	#STAT_READY, (COMSTAT0).l
f0h2:
	tst.w	(COMCMD0).l
	bne	f0h2
	move.w	#0, (COMSTAT0).l
	bra	f0h1
.endif
.ifndef ISO_HOLD_N
.equ ISO_HOLD_N, 0			/* ISO診断: frame N を表示した状態で静止(0=無効) */
.endif
.equ ISO_HOLD_DUMP, 0			/* 0=クリーン静止(全画面=実フレームN) 1=内部状態ダンプ */
stream_loop:
	move.l	(frame_idx).w, d0			/* 全フレーム処理済み=映画終端 */
	PC_CMP_L h_frames, PC_FRAMES, d0
	bhs	movie_end
	bsr	process_frame
3:
	cmp.w	#CMD_SWAP, (COMCMD0).l
	beq.s	5f				/* deadline first: do not pump once Main is waiting */
	bsr	pump_poll_core			/* MD待ち中だけCDを吸い上げ(溢れ防止) */
	bra	3b
5:
.ifdef SKIP_START
	cmpi.w	#0x534B, (COMCMD2).l		/* Start: this exchange ends the movie */
	beq	movie_end
.endif
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
.ifdef INCLUDE_WORDBUF_RING
	eori.w	#1, word_owned_bank
.endif
	move.w	#STAT_READY, (COMSTAT0).l
.ifdef INCLUDE_WORDBUF_RING
	/* Let Main begin on the handed-off bank while Sub commits any Word sectors
	   accepted before the swap into the newly owned parity bank. */
	bsr	flush_word_pending
.endif
4:
	tst.w	(COMCMD0).l
	beq.s	5f				/* let Main and the next frame proceed immediately */
	bsr	pump_poll_core
	bra	4b
5:
	move.w	#0, (COMSTAT0).l
.if ISO_HOLD_N
	cmp.l	#ISO_HOLD_N+1, (frame_idx).w	/* frame N 処理済み=表示中 */
	bne	stream_loop
.if ISO_HOLD_DUMP
	/* ISO診断: ring_head(現pop位置)から576パターンをダンプした擬似フレームを1回出して静止 */
	bsr	dump_ring_head
1:
	cmp.w	#CMD_SWAP, (COMCMD0).l
	bne	1b
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	move.w	#STAT_READY, (COMSTAT0).l
2:
	tst.w	(COMCMD0).l
	bne	2b
	move.w	#0, (COMSTAT0).l
hold_n:
	bra	hold_n
.else
	/* クリーン静止: frame N is already displayed after the completed handshake
	   above. Stop the Sub immediately; no synthetic zero-update swap is needed. */
hold_n:
	bra	hold_n
.endif

.if ISO_HOLD_DUMP
dump_ring_head:
	/* ISO診断: 内部状態5ロング値を各32bit=32タイル(白=1,黒=0)で表示。
	   loadsはラン形式: slot 0..159 連番 = 先頭に1ランのヘッダを置く。 */
	movem.l	d0-d7/a0-a6, -(sp)
	lea	dsv_vals, a3
	moveq	#0, d0
	move.l	(frame_idx).w, d0
	move.l	d0, (a3)			/* [0]=frame_idx(=desyncしたコマ) */
	moveq	#0, d0
	move.w	(CTRL_SCR+2).l, d0
	move.l	d0, 4(a3)			/* [1]=読んだ frame_seq(実測) */
	move.l	(apply_cur).w, 8(a3)		/* [2]=apply_cur */
	moveq	#0, d0
	move.w	slip_count, d0
	move.l	d0, 12(a3)			/* [3]=slip_count(CDCスリップ=グリッチ検出数) */
	moveq	#0, d0
	move.l	drain_frame, d0
	swap	d0
	move.w	desync_count, d0
	move.l	d0, 16(a3)			/* [4]=drain_frame|desync_count */
	move.w	#1, (O_NRUN).l
	/* One O_LOADS v2 Prg record: slot0..1, followed by black/white patterns. */
	lea	(O_LOADS).l, a1
	move.w	#0x0020, (a1)+			/* len=2 patterns * 16 words */
	move.w	#0x9320, (a1)+
	move.w	#0x9400, (a1)+
	move.l	#0x40200000, (a1)+		/* VRAM tile 1 */
	move.w	#0x0020, (a1)+
	move.w	#0x950E, (a1)+
	move.w	#0x9600, (a1)+
	move.w	#0x9710, (a1)+
	move.l	#0x0020001A, (a1)+
	move.w	#16-1, d0
1:
	clr.w	(a1)+
	dbra	d0, 1b
	move.w	#16-1, d0
1:
	move.w	#0xFFFF, (a1)+
	dbra	d0, 1b
	/* The diagnostic uses the live list-form control reader. CTRL_SCR is
	   disposable while this build is frozen, unlike the removed O_UPDS area. */
	move.w	#0x8000+1120, (CTRL_SCR+4).l
	clr.w	(CTRL_SCR+6).l
	lea	(CTRL_SCR+8).l, a2
	moveq	#0, d6				/* cell c */
uh_lp:
	moveq	#0, d0
	move.w	d6, d0
	divu	#40, d0				/* lo=v, hi=b */
	move.w	d0, d1				/* v */
	swap	d0
	move.w	d0, d2				/* b */
	moveq	#1, d3				/* 既定 ent=1 (slot0=黒) */
	cmp.w	#5, d1
	bhs	uh_put
	cmp.w	#32, d2
	bhs	uh_put
	lsl.w	#2, d1				/* v*4 */
	move.l	(a3,d1.w), d4
	moveq	#31, d5
	sub.w	d2, d5				/* bit = 31-b */
	btst	d5, d4
	beq	uh_put
	moveq	#2, d3				/* 白 slot1, ent=2 */
uh_put:
	move.w	d6, (a2)+
	move.w	d3, (a2)+
	addq.w	#1, d6
	cmp.w	#1120, d6
	blo	uh_lp
	move.w	#2, (O_NLOAD).l
	movem.l	(sp)+, d0-d7/a0-a6
	rts
/* ISO診断: ring_head から 1120 パターンを VRAM slot 0.. へ生ロードし、cell c→slot c で
   そのまま並べて表示。PREBUF1 が正しくロードされていれば(scrambleでも)実タイル片が見える。
   全面ノイズなら 0xC000 のリング内容が壊れている。 */
dump_pats:
	movem.l	d0-d7/a0-a6, -(sp)
	move.w	#1, (O_NRUN).l
	lea	(O_LOADS).l, a1
	move.w	#0x4600, (a1)+			/* len=1120 patterns * 16 words */
	move.w	#0x9300, (a1)+
	move.w	#0x9446, (a1)+
	move.l	#0x40200000, (a1)+
	move.w	#0x0020, (a1)+
	move.w	#0x950E, (a1)+
	move.w	#0x9600, (a1)+
	move.w	#0x9710, (a1)+
	move.l	#0x0020001A, (a1)+
	movea.l	#RING_BASE, a4			/* PREBUF1先頭(frame1 cold)を固定で見る */
	move.w	#1120*8-1, d0			/* 1120*32B = 8960 long */
1:
	move.l	(a4)+, (a1)+
	cmpa.l	#RING_END, a4
	blo	2f
	movea.l	#RING_BASE, a4
2:
	dbra	d0, 1b
	move.w	#0x8000+1120, (CTRL_SCR+4).l
	clr.w	(CTRL_SCR+6).l
	lea	(CTRL_SCR+8).l, a2
	moveq	#0, d6
3:
	move.w	d6, (a2)+			/* cell */
	move.w	d6, d0
	addq.w	#1, d0				/* ent = slot+base(=1), pal0 */
	move.w	d0, (a2)+
	addq.w	#1, d6
	cmp.w	#1120, d6
	blo	3b
	move.w	#1, (O_NLOAD).l
	movem.l	(sp)+, d0-d7/a0-a6
	rts
dsv_vals:
	.long	0,0,0,0,0
sec_count:
	.long	0
xor_acc:
	.long	0
.endif
.endif
	bra	stream_loop

/* Finish the final frame exchange, acknowledge END, stop PCM, then wait for
   Main's next CMD_STREAM to reload the next loop. */
movie_end:
1:
	cmp.w	#CMD_SWAP, (COMCMD0).l
	bne	1b
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	move.w	#STAT_END, (COMSTAT0).l
2:
	tst.w	(COMCMD0).l
	bne	2b
	move.w	#0, (COMSTAT0).l
.ifdef INGAME_HOST_PCM
	move.b	host_pcm_off, (PCM_ONOFF).l
.else
	move.b	#0xFF, (PCM_ONOFF).l		/* 全chオフ(静音) */
.endif
.ifdef MULTIPART
	/* The PRG return stub survives replacement of both player images. */
	jmp	0x0000D680.l
.endif
.ifdef INGAME
	moveq	#0, d0
ingame_return:
	/* d0 = status. Stop the drive's read, return Word RAM to Main in 2M
	   mode, restore the host's interrupt state and return to the caller. */
	move.w	d0, -(sp)
	BIOSCALL BIOS_CDC_STOP
	move.w	(sp)+, d0
	clr.w	(COMSTAT1).l
	clr.w	(COMSTAT2).l
	move.b	#0x01, (MEMMODE+1).l		/* MODE=2M, RET=1: Word RAM to Main */
1:
	btst	#0, (MEMMODE+1).l
	beq.s	1b
	move.w	slip_count, d1
	move.w	desync_count, d2
	movea.l	ingame_host_sp, sp
	move.b	ingame_host_ien, (SUB_GA_BASE+0x33).l
	move.w	ingame_host_sr, sr
	movem.l	(sp)+, d3-d7/a0-a6
	rts
.else
3:
	cmp.w	#CMD_STREAM, (COMCMD0).l	/* MDの再開指示を待つ */
	bne	3b
	bra	stream_start
.endif

/* Start one finite ISO file read. d0=absolute LBA, d1=sector count.
   Initialize the absolute MSF anchor here, including the first sector.
   Callers need no registers preserved. */
issue_file_readn:
	lea	bios_packet, a5
	move.l	d0, read_lba
	move.l	d1, read_total
	/* Anchor the first sector to its requested LBA. A replay or preceding
	   part can leave buffered CDC data after STOP; it is not a file header. */
	move.l	d0, d2
	addi.l	#150, d2
	move.l	d2, base_msf
	subq.l	#1, d2
	move.l	d2, prev_msf
	move.l	d0, (a5)
	move.l	d1, 4(a5)
	move.l	#SUB_BANK_1M, 8(a5)
	movea.l	a5, a0
	BIOSCALL BIOS_CDC_STOP
.ifdef MULTIPART
	/* Let STOP retire the preceding CDC request before READN re-arms it.
	   This finite-file boundary is outside timed delivery, with PCM stopped. */
	move.w	(GA_STOPWATCH_ABS_W).w, d2
1:
	move.w	(GA_STOPWATCH_ABS_W).w, d3
	sub.w	d2, d3
	andi.w	#0x0FFF, d3
	cmpi.w	#3256, d3
	blo.s	1b
.endif
	movea.l	a5, a0
	BIOSCALL BIOS_ROM_READN
	move.l	read_total, stream_remaining
	rts

/* 滑り回復用の再シーク: d0=絶対LBA, d1=残セクタ数 で CDC_STOP+ROM_READN 再発行。
   連続読みの原則は破るが、滑り(MSFギャップ)は稀なので、失われたセクタを読み直して
   ストリームを厳密に継続する(=品質無劣化の回復)。 */
reseek_readn:
	movem.l	d0-d7/a0-a6, -(sp)
	lea	bios_packet, a5
	move.l	d0, (a5)
	move.l	d1, 4(a5)
	move.l	#SUB_BANK_1M, 8(a5)
	movea.l	a5, a0
	BIOSCALL BIOS_CDC_STOP
	BIOSCALL BIOS_ROM_READN
	move.l	d1, stream_remaining
	movem.l	(sp)+, d0-d7/a0-a6
	rts

/* 1セクタを (a0) へ CDC_TRN。連続読みをドレイン。宛先a0はBIOS呼びで壊れるので保存・再ロード。 */
drain1:
	move.l	a0, dr_dest
	lea	bios_packet, a5
1:
	/* CDC_STAT, CDC_READ and CDC_TRN all return carry clear for success and
	   carry set for "nothing there" or "failed". Each successful CDC_READ takes
	   one sector off the BIOS queue, so never repeat it: with two sectors
	   queued the first would be dropped and read again from the disc. */
	BIOSCALL BIOS_CDC_STAT
	bcs	1b
	BIOSCALL BIOS_CDC_READ
	bcs	1b
	move.w	#3, d6				/* attempts; each failure waits out the BIOS timeout (about 3.6 ms) */
3:
	movea.l	dr_dest, a0			/* CDC_TRN直前に宛先を再ロード */
	lea	12(a5), a1
	BIOSCALL BIOS_CDC_TRN
	bcc	4f
	subq.w	#1, d6
	bne	3b
.ifdef DEBUG_SUB_POLL_GAP
	addq.b	#1, (slip_count+1).w		/* total S only; do not carry into K */
.else
	addq.w	#1, slip_count			/* 回復: このセクタは失われた */
.endif
	BIOSCALL BIOS_CDC_ACK
	movea.l	dr_dest, a0
	bra	drain1
4:
	BIOSCALL BIOS_CDC_ACK
	subq.l	#1, stream_remaining
	/* 滑り検出: セクタヘッダ(BCD分秒フレーム)の連番検査。飛び=slip_count++ */
	lea	bios_packet+12, a0
	moveq	#0, d1
	move.b	(a0)+, d0
	bsr	bcd2bin
	move.w	d0, d1
	mulu	#60, d1
	move.b	(a0)+, d0
	bsr	bcd2bin
	add.w	d0, d1
	mulu	#75, d1
	move.b	(a0)+, d0
	bsr	bcd2bin
	add.l	d0, d1
	move.l	prev_msf, d2
	bne	d1_check
	move.l	d1, base_msf			/* 初回セクタ: ファイル先頭MSFを基準に記録 */
	bra	d1_ok
d1_check:
	addq.l	#1, d2				/* 期待 = prev_msf+1 */
	cmp.l	d1, d2
	beq	d1_ok				/* 連番=OK */
	/* Before the requested first sector, CDC can still return an older read's
	   buffered sector. It consumes no sector of this file: discard it without
	   reseeking or charging a timed delivery loss. An ahead-of-start sector or
	   a gap after the first accepted sector still takes normal slip recovery. */
	cmp.l	base_msf, d2
	bne.s	d1_gap
	cmp.l	d2, d1
	bhs.s	d1_gap
	addq.l	#1, stream_remaining
	movea.l	dr_dest, a0
	bra	drain1
d1_gap:
	/* MSFギャップ=滑り: 失われたセクタ(prev_msf+1=d2)へ再シークして読み直す(厳密回復)。
	   apply は total_len 前置きの可変長ストリームで、payloadだけ「穴」を空けても control が
	   落ちると parse がズレて永久desync(F273フリーズ実測)。かつ再シークの CDC_STOP は CDC を
	   リセットして後続の連鎖滑りを抑える(全payload-skipにすると滑り数が 38→59 に増える実測)。
	   Absolute LBA = read_lba + (d2 - base_msf), remaining = read_total - offset. */
.ifdef DEBUG_SUB_POLL_GAP
	/* Diagnostic packing: low byte remains the total S count; high byte K
	   counts only MSF sequence gaps.  A TRN retry exhaustion increments only
	   the low byte at the earlier recovery site. */
	/* Increment the two packed byte counters independently so an S wrap
	   cannot carry into K. */
	addq.b	#1, (slip_count).w
	addq.b	#1, (slip_count+1).w
.else
	addq.w	#1, slip_count
.endif
.ifdef INGAME
.ifdef INGAME_GAP_DIAG
	/* Diagnostic: where the last sequence gap happened, for Main's
	   INGAME_PROFILE log. */
	move.w	d2, (O_STATUS+0x2C).l		/* expected absolute frame (low) */
	move.w	d1, (O_STATUS+0x2E).l		/* received */
	move.w	(drain_frame+2).l, (O_STATUS+0x30).l
	move.w	(drain_k).l, (O_STATUS+0x32).l
.endif
.endif
	move.l	d2, d0
	sub.l	base_msf, d0			/* ファイル相対セクタ */
	move.l	read_total, d1
	sub.l	d0, d1				/* 残セクタ数 */
	add.l	read_lba, d0			/* absolute LBA */
	bsr	reseek_readn
	movea.l	dr_dest, a0			/* drain1再入用に宛先を復元 */
	bra	drain1				/* 再読み: CDCは今度 d2 を返す→連番に戻る */
d1_ok:
	move.l	d1, prev_msf
	rts

bcd2bin:
	move.w	d0, d2
	andi.w	#0x0F, d2
	lsr.w	#4, d0
	mulu	#10, d0
	add.w	d2, d0
	rts

/* d0=セクタ数, a0=先頭(線形)。d0 セクタを a0.. へドレイン。 */
drain_lin:
	movem.l	d0-d7/a0-a6, -(sp)
	move.w	d0, d7
	subq.w	#1, d7
dl_loop:
	movem.l	d7/a0, -(sp)
	bsr	drain1				/* (a0)へ1セクタ */
	movem.l	(sp)+, d7/a0
	lea	0x800(a0), a0
	dbra	d7, dl_loop
	movem.l	(sp)+, d0-d7/a0-a6
	rts

/* d0=セクタ数, a0=先頭(線形)。CDC_TRNをPRG直行させず STAGE(PAD_SCR=Word-RAM)経由で
   CPUコピー。AGENTS.md: CDC_TRN→PRG直行はリトライ中にセクタが滑る(frame0ヘッダの
   直読みで frame0 全面ノイズ化の実証)。boot のヘッダブロック読みはこの安全経路を使う。 */
drain_lin_staged:
	movem.l	d0-d7/a0-a6, -(sp)
	move.w	d0, d7
	subq.w	#1, d7
dls_loop:
	movem.l	d7/a0, -(sp)
	lea	PAD_SCR, a0
	bsr	drain1				/* CD→PAD_SCR(Word-RAM STAGE) */
	movem.l	(sp)+, d7/a0
	movem.l	d7/a0, -(sp)
	movea.l	a0, a1				/* stage_copy: PAD_SCR→a1(dest) */
	bsr	stage_copy
	movem.l	(sp)+, d7/a0
	lea	0x800(a0), a0
	dbra	d7, dls_loop
	movem.l	(sp)+, d0-d7/a0-a6
	rts

/* ---- ポンプ方式ドレイン ----
   CDは止まらず75セクタ/秒を吐き続けるので、取り込みをフレーム処理のテンポに縛ると
   MD側が重いフレームでCDC内部バッファが溢れセクタが失われる(以降ずっとズレる)。
   → セクタ単位カーソル(drain_frame, drain_k)で「届いたら即取り込む」。
   MD待ちループ中も pump_poll で吸い上げ、受け側(リング/apply)の余裕だけ確認する。 */

/* 1セクタを取り込む(ブロッキング)。CD→常にWord-RAM STAGE(実績ある経路)→
   BODYの control→payload→pad 順に apply/PRG ring/捨て場へ振り分け。
   (CDC_TRN→PRG直行はリトライ中にセクタが滑る事故が起きる: 実測+1/2フレーム) */
/* v4+ レートマッチpadding。各フレーム = fsec = max(n_pay+n_ctrl, ratedelta-lead) セクタ。
   ratedelta はfeature bit 1のVBlank cadence由来、それ以外は75/fpsの整数割当。
   固定N4は200コマに5×199+6×1、24fpsは2/3 VBlankごとの別step、固定N2は
   400コマに2×199+3×201。n_pay+n_ctrl を超える
   ぶん(pad)は読んで捨てる。fsec はコマ先頭(drain_k==0)で1回計算し cur_fsec に保持。
	   routingはコマ先頭でcacheし、drain1(BIOS呼びでd1等破壊)後はcacheから復元。 */
/* Non-preserving sector pump. Every caller either reloads its live state from
   memory or explicitly preserves the small subset it needs. */
pump1_core:
p1_top:
	moveq	#0, d0
	move.l	drain_frame, d0
	PC_CMP_L h_frames, PC_FRAMES, d0
	bhs	p1_ret				/* ストリーム終端: 読まずに戻る */
	tst.w	(drain_k).w
	bne	p1_read				/* コマ途中: cur_fsec は計算済み */
	/* --- コマ先頭: v7+ routingを展開し cur_fsec を計算 --- */
	lea	ROUTING, a0
	moveq	#0, d2
	ROUTING_LOAD d2			/* word prefix, total, n_ctrl */
	moveq	#ROUTING_CTRL_MASK, d1
	and.w	d2, d1
	move.w	d2, d3
	andi.w	#ROUTING_WORD_MASK, d3
	lsr.w	#ROUTING_WORD_SHIFT, d3
	btst	#2, d1				/* ctrl bit 2 extends Word prefix 3 -> 4 */
	beq.s	9f
	andi.w	#ROUTING_CTRL_COUNT_MASK, d1
	addq.w	#1, d3
9:
	move.w	d1, cur_n_ctrl
	move.w	d3, cur_n_word
	andi.w	#ROUTING_TOTAL_MASK, d2
	lsr.w	#ROUTING_TOTAL_SHIFT, d2
	move.w	d2, cur_total
	/* ratedelta = selected base + carry(acc+selected remainder, modulus).
	   The 24fps build alternates the two steps; fixed 15/30fps builds retain
	   their original straight-line accumulator instructions. */
.ifdef PLAYER_SPECIALIZED
.if PC_CADENCE_PERIOD == 2
	tst.w	sec_phase
	bne.s	8f
	move.w	#PC_SEC_BASE, d5
	move.w	#PC_SEC_REM, d4
	move.w	#1, sec_phase
	bra.s	7f
8:
	move.w	#PC_SEC_ALT_BASE, d5
	move.w	#PC_SEC_ALT_REM, d4
	clr.w	sec_phase
7:
	move.w	sec_acc, d0
	add.w	d4, d0
	cmpi.w	#PC_SEC_MOD, d0
	blo.s	1f
	subi.w	#PC_SEC_MOD, d0
	addq.w	#1, d5
.else
	move.w	#PC_SEC_BASE, d5		/* unchanged fixed-N hot path */
	move.w	sec_acc, d0
	addi.w	#PC_SEC_REM, d0
	cmpi.w	#PC_SEC_MOD, d0
	blo.s	1f
	subi.w	#PC_SEC_MOD, d0
	addq.w	#1, d5
.endif
.else
	move.w	sec_base, d5
	move.w	sec_rem, d4
	cmpi.w	#2, sec_cadence_period
	bne.s	7f
	tst.w	sec_phase
	bne.s	8f
	move.w	#1, sec_phase
	bra.s	7f
8:
	move.w	sec_alt_base, d5
	move.w	sec_alt_rem, d4
	clr.w	sec_phase
7:
	move.w	sec_acc, d0
	add.w	d4, d0
	cmp.w	sec_mod, d0
	blo.s	1f
	sub.w	sec_mod, d0
	addq.w	#1, d5
.endif
1:
	move.w	d0, sec_acc			/* accumulator remainder */
	move.w	d5, d6				/* delta = ratedelta - lead(先行ぶん, 負可) */
	sub.w	lead, d6
	cmp.w	d6, d2				/* cur_fsec = max(total, delta) 符号付き */
	bge.s	1f				/* total >= delta → cur_fsec = total */
	move.w	d6, d2				/* else cur_fsec = delta */
1:
	move.w	d2, cur_fsec
	move.w	lead, d6			/* lead += cur_fsec - ratedelta (常に≥0) */
	add.w	d2, d6
	sub.w	d5, d6
	move.w	d6, lead
	tst.w	cur_fsec			/* fsec==0(total=0かつ先行中)= ディスク上0セクタ */
	bne.s	p1_read
	addq.l	#1, drain_frame			/* 前進のみ、read無し(データは先行配送済み) */
	clr.w	(drain_k).w
	bra	p1_top
p1_read:
.ifdef INCLUDE_WORDBUF_RING
	/* A future frame's control and Word prefix may be drained before the bank
	   swap. word_accept_guard either proves a direct write or reserves one of
	   three Sub-PRG pending sectors, keeping the continuous CDC read moving. */
	move.w	(drain_k).w, d3
	move.w	cur_n_ctrl, d1
	cmp.w	d1, d3
	blo.s	p1_drain
	add.w	cur_n_word, d1
	cmp.w	d1, d3
	bhs.s	p1_drain
	bsr	word_accept_guard
	tst.w	d0
	beq	p1_ret
p1_drain:
.endif
	lea	PAD_SCR, a0			/* STAGE = Word-RAM */
	bsr	drain1				/* 1セクタ取り込み(d1/d2破壊) */
	move.w	cur_n_ctrl, d1
	move.w	cur_total, d4			/* stage_copy preserves cached routing in memory */
	move.w	(drain_k).w, d3
	cmp.w	d1, d3
	blo	p1_apply			/* k < n_ctrl: BODY control comes first */
.ifdef INCLUDE_WORDBUF_RING
	add.w	cur_n_word, d1
	cmp.w	d1, d3
	blo	p1_word				/* leading payload prefix -> parity WordBuf */
.endif
	cmp.w	d4, d3
	blo	p1_ring				/* n_ctrl <= k < total: payload */
	bra	p1_adv				/* k >= total: pad セクタ(捨て) */
.ifdef INCLUDE_WORDBUF_RING
p1_word:
	move.l	drain_frame, d0
	andi.w	#1, d0
	cmp.w	word_owned_bank, d0
	bne.s	p1_word_pending
	tst.w	d0
	bne.s	p1_word_direct1
	movea.l	word_write_ptr0, a1
	bsr	stage_copy
	movea.l	word_write_ptr0, a0
	lea	0x800(a0), a0
	cmpa.l	#WORD_BUF0_END, a0
	blo.s	2f
	movea.l	#WORD_BUF0, a0
2:
	move.l	a0, word_write_ptr0
	addi.w	#64, word_level0
	bra	p1_adv
p1_word_direct1:
	movea.l	word_write_ptr1, a1
	bsr	stage_copy
	movea.l	word_write_ptr1, a0
	lea	0x800(a0), a0
	cmpa.l	#WORD_BUF1_END, a0
	blo.s	2f
	movea.l	#WORD_BUF1, a0
2:
	move.l	a0, word_write_ptr1
	addi.w	#64, word_level1
	bra	p1_adv
p1_word_pending:
	move.w	word_pending_count, d0
	bne.s	1f
	movea.l	#WORD_PENDING0, a1
	move.w	drain_frame+2, word_pending_frame
	bra.s	4f
1:
	cmpi.w	#1, d0
	bne.s	2f
	movea.l	#WORD_PENDING1, a1
	bra.s	4f
2:
	movea.l	#WORD_PENDING3, a1
4:
	bsr	stage_copy
	addq.w	#1, word_pending_count
	bra	p1_adv
.endif
p1_ring:
	movea.l	ring_tail, a1
	bsr	stage_copy			/* STAGE→PRG 2048B CPUコピー */
	movea.l	ring_tail, a0
	lea	0x800(a0), a0
	cmpa.l	#RING_END, a0
	blo.s	1f
	movea.l	#RING_BASE, a0
1:
	move.l	a0, ring_tail
.ifdef DEBUG_PRGBUF_Q
	addi.w	#64, ring_level		/* one 2 KiB payload sector = 64 patterns */
.endif
.ifdef DEBUG
	/* Only a payload append can raise occupancy. Keep the exact sticky
	   high-water in 32-byte patterns in dedicated COMSTAT2; Main converts
	   it to J's ceil-KiB excess. Frame-0 boot staging never reaches this path. */
	move.l	a0, d0
	sub.l	ring_head, d0
	bpl.s	2f
	add.l	#RING_SIZE, d0
2:
	lsr.l	#5, d0				/* exact occupied pattern count */
	cmp.w	(COMSTAT2).l, d0
	bls.s	3f
	move.w	d0, (COMSTAT2).l
3:
.ifdef DEBUG_SUB_POLL_GAP
	/* H is the exact per-frame physical peak, unlike sticky whole-run J.
	   Keep updating the handed-off status bank while Main has not yet asked
	   for its swap, so payload received during the wait remains visible. */
	cmp.w	(O_PRGPEAK).l, d0
	bls.s	4f
	move.w	d0, (O_PRGPEAK).l
4:
.endif
.endif
	bra.s	p1_adv
p1_apply:
	movea.l	(apply_tail).w, a1
	bsr	stage_copy
	movea.l	(apply_tail).w, a0
	lea	0x800(a0), a0
	cmpa.l	#APPLY_END, a0
	blo.s	1f
	movea.l	#APPLY_BASE, a0
1:
	move.l	a0, (apply_tail).w
p1_adv:
	addq.w	#1, (drain_k).w
	move.w	(drain_k).w, d3
	cmp.w	cur_fsec, d3			/* v4: fsec(=max(total,rate) レートマッチ)セクタで1コマ完了 */
	blo.s	p1_ret
	clr.w	(drain_k).w
	addq.l	#1, drain_frame
p1_ret:
.ifdef DEBUG_SUB_POLL_GAP
	/* X packs the reader position relative to the next frame to expand:
	   high byte = complete frame slots ahead, low byte = sector index in the
	   current slot. Retain the largest lexicographic position this frame. */
	moveq	#0, d0
	move.l	drain_frame, d0
	sub.l	(frame_idx).w, d0
	bpl.s	1f
	moveq	#0, d0
1:
	cmpi.w	#0x00FF, d0
	bls.s	2f
	move.w	#0x00FF, d0
2:
	lsl.w	#8, d0
	move.b	(drain_k+1).w, d0
	cmp.w	(O_READAHEAD).l, d0
	bls.s	3f
	move.w	d0, (O_READAHEAD).l
3:
.endif
.ifdef DEBUG_SUB_POLL_GAP
	/* Exclude all time spent in CDC_STAT/READ/TRN, stage copy, and slip
	   recovery from the next outside-pump interval. */
	move.w	(GA_STOPWATCH_ABS_W).w, d0
	move.w	d0, (poll_last_tick).w
.endif
	rts

/* Copy the 2 KB CDC stage to PRG RAM. Six 48-byte MOVEM transfers per loop
   preserve the proven bus operation while minimizing loop/address overhead on
   this fixed 75 Hz path; one final 32-byte MOVEM completes the sector. */
stage_copy:
	lea	PAD_SCR, a0
copy_sector:
	move.w	#7-1, d0			/* 7 * 6 * 48 = 2016 bytes */
1:
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, (a1)
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, 48(a1)
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, 96(a1)
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, 144(a1)
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, 192(a1)
	movem.l	(a0)+, d1-d7/a2-a6
	movem.l	d1-d7/a2-a6, 240(a1)
	lea	288(a1), a1
	dbra	d0, 1b
	movem.l	(a0)+, d1-d7/a2		/* final 32 bytes */
	movem.l	d1-d7/a2, (a1)
	rts

/* ノンブロッキング: CDCにセクタが用意できていて、受け側に余裕があれば1セクタ取り込む。
   MD待ちループから毎回呼ぶ。 */
pump_poll:
	movem.l	d0-d7/a0-a6, -(sp)
	bsr	pump_poll_core
	movem.l	(sp)+, d0-d7/a0-a6
	rts

/* a4 is the local PrgBuf pop cursor during expansion. Publish completed pops
   before a refill poll; otherwise pump_poll sees the previous frame's full
   ring until ef_store and suppresses the only post-cold refill opportunity. */
pump_poll_after_pop:
	tst.w	f0_expand
	bne.s	1f
.ifdef DEBUG_PRGBUF_Q
	/* Pop accounting is updated by each Prg run, but compare only at the
	   existing refill boundary. This preserves the pre-refill minimum without
	   adding a compare to every descriptor in the Sub hot loop. */
.ifdef DEBUG_PRGMIN_DIRECT
	move.w	ring_level, (O_PRGMIN).l
.else
	move.w	ring_level, d0
	cmp.w	ring_frame_min, d0
	bge.s	2f
	move.w	d0, ring_frame_min
2:
.endif
.endif
	move.l	a4, ring_head
1:
	bra.s	pump_poll

pump_poll_core:
.ifdef DEBUG_SUB_POLL_GAP
	/* Time spent outside the CDC pump: from the end of the previous
	   pump/service call to this poll entry.  pump1_core refreshes the origin
	   again after a blocking transfer or recovery, so G does not mistake the
	   recovery itself for the delay that caused it. */
	move.w	(GA_STOPWATCH_ABS_W).w, d0
	sub.w	poll_last_tick, d0
	andi.w	#0x0FFF, d0
	cmp.w	poll_max_gap, d0
	bls.s	9f
	move.w	d0, (poll_max_gap).w
9:
.endif
	move.l	drain_frame, d0
	beq	pp_done				/* v2: frame0展開中は drain_frame=0。ここで pump すると
						   routing[0]=0 によりframe1の実セクタをpad扱いで捨て、
						   CD位置とdrain_k/frameが N セクタ desync → frame1が化ける。
						   streaming state(drain_frame>=1)確立まで pump しない。 */
	PC_CMP_L h_frames, PC_FRAMES, d0
	bcc	pp_done				/* ストリーム終端 */
	/* Guard only the destination of the next physical sector.  The old pair
	   of unconditional guards stopped control and padding whenever PrgBuf was
	   full (and stopped payload whenever APPLY was full), so the continuously
	   arriving CD sectors slipped even though their actual destination had
	   room.  ROUTING is valid in both physical Word-RAM banks. */
	lea	ROUTING, a0
	moveq	#0, d2
	ROUTING_LOAD d2
	moveq	#ROUTING_CTRL_MASK, d1
	and.w	d2, d1				/* packed n_ctrl + Word-4 escape */
.ifdef INCLUDE_WORDBUF_RING
	move.w	d2, d4
	andi.w	#ROUTING_WORD_MASK, d4
	lsr.w	#ROUTING_WORD_SHIFT, d4
	btst	#2, d1
	beq.s	9f
	andi.w	#ROUTING_CTRL_COUNT_MASK, d1
	addq.w	#1, d4
9:
.endif
	move.w	(drain_k).w, d3
	cmp.w	d3, d1
	bhi.s	pp_apply_space			/* k < n_ctrl: control -> APPLY only */
.ifdef INCLUDE_WORDBUF_RING
	/* A Word payload can enter its owned bank directly or a reserved Sub-PRG
	   pending sector while waiting for the next physical bank swap. */
	add.w	d1, d4
	cmp.w	d4, d3
	bhs.s	pp_not_word
	bsr	word_accept_guard
	tst.w	d0
	beq	pp_done
	bra	pp_cdc
pp_not_word:
.endif
	andi.w	#ROUTING_TOTAL_MASK, d2
	lsr.w	#ROUTING_TOTAL_SHIFT, d2	/* total useful sectors */
	cmp.w	d3, d2
	bls.s	pp_cdc				/* k >= total: padding -> no buffer guard */
	/* Payload -> PrgBuf only. occupied=(tail-head) mod SIZE. */
	move.l	ring_tail, d0
	sub.l	ring_head, d0
	bpl.s	1f
	add.l	#RING_SIZE, d0
1:
	cmp.l	#RING_SIZE-0x1000, d0
	bcc.s	pp_done
	bra.s	pp_cdc
pp_apply_space:
	bsr.s	apply_available
	cmpi.w	#APPLY_SIZE-0x1000, d0
.ifdef DEBUG_SUB_POLL_GAP
	bcc.s	pp_apply_blocked
.else
	bcc.s	pp_done
.endif
pp_cdc:
	/* CDCにセクタ準備できてる? (CDC_STAT: キャリー=未準備) */
	BIOSCALL BIOS_CDC_STAT
	bcs.s	pp_done
	bsr	pump1_core
.ifdef DEBUG_SUB_POLL_GAP
	bra.s	pp_done
pp_apply_blocked:
	/* pf_ctrl_wait's low byte is C. Its otherwise-unused high-byte sign bit
	   carries the sticky per-frame B marker without disturbing G updates. */
	tas	(pf_ctrl_wait).w
.endif
pp_done:
.ifdef DEBUG_SUB_POLL_GAP
	/* Start the next outside-pump interval only after all guard and CDC
	   polling work in this call has finished. */
	move.w	(GA_STOPWATCH_ABS_W).w, d0
	move.w	d0, (poll_last_tick).w
.endif
	rts

/* Both APPLY pointers share one 64 KiB page. Unsigned borrow detects a
   wrap even when the number of available bytes exceeds signed word range. */
apply_available:
	move.w	(apply_tail+2).w, d0
	sub.w	(apply_cur+2).w, d0
	bcc.s	1f
	addi.w	#APPLY_SIZE, d0
1:
	rts

.ifdef INCLUDE_WORDBUF_RING
/* Return d0=1 iff the next Word sector has a bounded destination. Direct
   writes require the current parity bank. A not-yet-owned bank reserves up to
   three sectors without making those queued patterns logically resident.
   Accept the sector's frame at or ahead of the expanding frame: the packer's
   replay commits every refill sector at its arrival slot, and the CD keeps
   delivering while frame_idx catches up, so demanding equality stalls the
   only CDC service path at a mid-stream refill turn until sectors slip.
   Reject only a sector whose frame already began expanding. */
word_accept_guard:
	moveq	#0, d0
	move.l	drain_frame, d0
	cmp.l	frame_idx, d0
	blo.s	wag_no			/* too late: that frame already began expanding */
	move.w	d0, d1
	andi.w	#1, d1
	tst.w	d1
	bne.s	1f
	move.w	word_level0, d2
	move.w	#WORD_BUF0_CAP, d3
	bra.s	2f
1:
	move.w	word_level1, d2
	move.w	#WORD_BUF1_CAP, d3
2:
	cmp.w	word_owned_bank, d1
	bne.s	wag_pending
	tst.w	word_pending_count
	bne.s	wag_no
	addi.w	#64, d2
	cmp.w	d3, d2
	bhi.s	wag_no
	moveq	#1, d0
	rts
wag_pending:
	move.w	word_pending_count, d4
.ifdef ISO_VERIFY_SP_TAIL
	cmpi.w	#2, d4
.else
	cmpi.w	#3, d4
.endif
	bhs.s	wag_no
	tst.w	d4
	beq.s	1f
	cmp.w	word_pending_frame, d0
	bne.s	wag_no
1:
	addq.w	#1, d4
	lsl.w	#6, d4
	add.w	d4, d2
	cmp.w	d3, d2
	bhi.s	wag_no
	moveq	#1, d0
	rts
wag_no:
	moveq	#0, d0
	rts

/* Commit pending sectors after the physical swap. COMSTAT0 is already READY,
   so Main can build the handed-off frame in parallel on the other bank. */
flush_word_pending:
	tst.w	word_pending_count
	beq.s	fwp_done
	movea.l	#WORD_PENDING0, a0
	bsr	flush_word_one
	cmpi.w	#2, word_pending_count
	blo.s	fwp_clear
	movea.l	#WORD_PENDING1, a0
	bsr	flush_word_one
	cmpi.w	#3, word_pending_count
	blo.s	fwp_clear
	movea.l	#WORD_PENDING3, a0
	bsr	flush_word_one
fwp_clear:
	clr.w	word_pending_count
fwp_done:
	rts

flush_word_one:
	move.w	word_pending_frame, d0
	andi.w	#1, d0
	bne.s	1f
	movea.l	word_write_ptr0, a1
	bsr	copy_sector
	movea.l	word_write_ptr0, a1
	lea	0x800(a1), a1
	cmpa.l	#WORD_BUF0_END, a1
	blo.s	2f
	movea.l	#WORD_BUF0, a1
2:
	move.l	a1, word_write_ptr0
	addi.w	#64, word_level0
	rts
1:
	movea.l	word_write_ptr1, a1
	bsr	copy_sector
	movea.l	word_write_ptr1, a1
	lea	0x800(a1), a1
	cmpa.l	#WORD_BUF1_END, a1
	blo.s	2f
	movea.l	#WORD_BUF1, a1
2:
	move.l	a1, word_write_ptr1
	addi.w	#64, word_level1
	rts
.endif

/* 1フレーム: BODY先頭側の control sector が揃うまでポンプ → control取り出し
   → expand → 音声。payload/pad はPrgBufを先行充填しながら後続処理と並走する。 */
process_frame:
.ifdef ISO_VERIFY_SP_TAIL
	/* The extension-installed checker covers one 64-byte slice per content
	   frame. Reuse the gated desync counter as the diagnostic failure latch. */
	jsr	0x00009700
	add.w	d0, desync_count
.endif
.ifdef DEBUG
	clr.w	pf_ctrl_wait
	clr.w	pf_body_wait
.ifdef DEBUG_SUB_POLL_GAP
	/* Start H/X from the exact state left by pumps that ran after the prior
	   bank swap. Subsequent payload appends update these same output words. */
	move.l	ring_tail, d0
	sub.l	ring_head, d0
	bpl.s	8f
	add.l	#RING_SIZE, d0
8:
	lsr.l	#5, d0
	move.w	d0, (O_PRGPEAK).l
	moveq	#0, d0
	move.l	drain_frame, d0
	sub.l	(frame_idx).w, d0
	bpl.s	8f
	moveq	#0, d0
8:
	cmpi.w	#0x00FF, d0
	bls.s	8f
	move.w	#0x00FF, d0
8:
	lsl.w	#8, d0
	move.b	(drain_k+1).w, d0
	move.w	d0, (O_READAHEAD).l
	move.w	(GA_STOPWATCH_ABS_W).w, d0
	move.w	d0, (poll_last_tick).w
	clr.w	(poll_max_gap).w
.endif
.ifdef DEBUG_PRGBUF_Q
.ifdef DEBUG_PRGMIN_DIRECT
	move.w	ring_level, (O_PRGMIN).l
.else
	move.w	ring_level, ring_frame_min
.endif
.endif
.endif
pf_pump:
	moveq	#0, d3				/* zero once this slot's required prefix has arrived */
	move.l	(frame_idx).w, d0
	cmp.l	(drain_frame).w, d0
	blo.s	pf_control_available
	bhi.s	pf_body_blocked			/* BODY is still draining an older frame */
		/* Same frame: control must be complete. A ring stream also drains the
		   following Word prefix before expansion, so its capacity proof cannot
		   reuse patterns before Main has consumed the current bank. */
	lea	ROUTING, a0
	moveq	#0, d2
	ROUTING_LOAD d2
	moveq	#ROUTING_CTRL_MASK, d1
	and.w	d2, d1				/* packed n_ctrl + Word-4 escape */
.ifdef INCLUDE_WORDBUF_RING
	andi.w	#ROUTING_WORD_MASK, d2
	lsr.w	#ROUTING_WORD_SHIFT, d2
	btst	#2, d1
	beq.s	9f
	andi.w	#ROUTING_CTRL_COUNT_MASK, d1
	addq.w	#1, d2
9:
	add.w	d2, d1				/* wait through the complete Word payload prefix */
.endif
	cmp.w	(drain_k).w, d1
	bls.s	pf_control_available
.ifdef INCLUDE_WORDBUF_RING
	tst.w	d2
	bne.s	pf_ctrl_blocked			/* the current Word prefix is still required */
.endif
	moveq	#1, d3				/* more control sectors can still arrive */
pf_control_available:
	bsr	apply_available
	movea.l	(apply_cur).w, a0
	move.w	(a0), d7
	cmp.w	d7, d0
	blo.s	pf_incomplete_control
	PC_MOVE_W h_audio_control_bytes, PC_AUDIO_CONTROL_BYTES, d1
	addq.w	#8, d1
	cmp.w	d1, d7
	blo.s	pf_incomplete_control
	cmpi.w	#PAD_SCR-CTRL_SCR, d7
	bhi.s	pf_incomplete_control
	btst	#0, d7
	beq.s	pf_ready
pf_incomplete_control:
	tst.w	d3
	bne.s	pf_ctrl_blocked
	/* The required prefix is already on hand. Drop the damaged queued
	   control so a bad length cannot overrun scratch or stall the reader. */
	move.l	(apply_tail).w, (apply_cur).w
	addq.l	#1, (frame_idx).w
	bra.s	pf_desync
pf_ctrl_blocked:
.ifdef DEBUG
	addq.w	#1, (pf_ctrl_wait).w
	bra.s	pf_need_pump
.endif
pf_body_blocked:
.ifdef DEBUG
	addq.w	#1, (pf_body_wait).w
.endif
pf_need_pump:
	bsr	pump1_core			/* non-preserving blocking sector pump */
	bra	pf_pump
pf_ready:
	addq.l	#1, (frame_idx).w
	bsr	fetch_control			/* apply循環 → CTRL_SCR 線形化 */
	/* 同期チェック: control先頭の frame_seq(CTRL_SCR+2) が 期待値(frame_idx-1) と一致するか。
	   ズレ=desync(CDCセクタ落ち等)。破棄して前コマ維持(0更新)し、診断カウントを出す。
	   持続desyncは前コマ静止に化ける(=青赤崩壊より軽い)。 */
	move.w	(CTRL_SCR+2).l, d0		/* 実 frame_seq */
	move.w	(frame_idx+2).w, d1
	subq.w	#1, d1				/* 期待 seq */
	cmp.w	d1, d0
	bne.s	pf_desync
	bsr	pump_poll_core
	bsr	expand_frame			/* CTRL_SCR → Word-RAM 出力 + 音声 */
	rts
pf_desync:
	addq.w	#1, (desync_count).w
.ifndef ISO_VERIFY_SP_TAIL
	move.w	desync_count, (COMSTAT1).l	/* 診断: desync回数 */
.endif
.equ DESYNC_DUMP, 0				/* 1: 初回desyncで[frame_idx,seq,apply_cur,apply_tail,drainF|cnt]を表示して静止 */
.if DESYNC_DUMP
	cmp.w	#1, desync_count
	bne	1f
	bsr	dump_ring_head
dsd_lp:
	cmp.w	#CMD_SWAP, (COMCMD0).l
	bne	dsd_lp
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	move.w	#STAT_READY, (COMSTAT0).l
dsd_w:
	tst.w	(COMCMD0).l
	bne	dsd_w
	move.w	#0, (COMSTAT0).l
	bra	dsd_lp
1:
.endif
	clr.w	(O_NRUN).l
	clr.w	(CTRL_SCR+4).l			/* Main keeps the current name table */
	move.w	#0, (O_NLOAD).l			/* このコマは更新破棄=前コマ維持 */
	bsr	pump_poll_core
	rts

/* apply-buffer(PRG循環, apply_cur) から control block を CTRL_SCR(Word-RAM) へコピー(折返し線形化)。
   block先頭 >H total_len。apply_cur を total_len 進める。 */
fetch_control:
	/* a0 and d7 are the validated head and length from process_frame. */
	/* コピー: total_len バイトを a0(循環) → CTRL_SCR */
	lea	CTRL_SCR, a1
	move.w	d7, d6				/* 残バイト */
	/* first_part = min(total_len, APPLY_END - a0) */
	move.l	#APPLY_END, d0
	sub.l	a0, d0				/* d0 = APPLY_END - a0 (bytes) */
	cmp.w	d6, d0
	bcc.s	fc_nowrap			/* d0 >= 残 なら折返し無し */
	/* 折返し: first=d0 バイト, 残り d6-d0 */
	move.w	d0, d5				/* first bytes */
	sub.w	d5, d6				/* 残り */
	bsr	fc_copy_even
	movea.l	#APPLY_BASE, a0
fc_nowrap:
	/* 残 d6 バイトをコピー。d6=0でもfc_copy_evenはno-op。 */
	move.w	d6, d5
	bsr	fc_copy_even
fc_done:
	/* The copy has already advanced a0 through any split at APPLY_END. */
	cmpa.l	#APPLY_END, a0
	blo.s	3f
	movea.l	#APPLY_BASE, a0
3:
	move.l	a0, (apply_cur).w
	rts					/* issue#15: 冗長movem削除(process_frameが退避済み) */

/* Copy d5 even bytes from a0 to a1. Control blocks and APPLY_SIZE are even, so
   both sides of a ring wrap remain aligned. Eight long moves per loop replace
   the old word-at-a-time copy; d3/d5 are scratch and the caller saves them. */
fc_copy_even:
	move.w	d5, d3
	lsr.w	#5, d3
	beq.s	2f
	subq.w	#1, d3
1:
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	move.l	(a0)+, (a1)+
	dbra	d3, 1b
2:
	andi.w	#0x001F, d5
	move.w	d5, d3
	lsr.w	#2, d3
	beq.s	4f
	subq.w	#1, d3
3:
	move.l	(a0)+, (a1)+
	dbra	d3, 3b
4:
	btst	#1, d5
	beq.s	5f
	move.w	(a0)+, (a1)+
5:
	rts

/* Expand one linear control block into the Main-facing Word-RAM bank.
   block = >H total_len >H frame_seq >H type|n_upd
           normal: bitmap n_upd*(entry); fade: 128-byte CRAM + optional list
           h_audio_bytes audio [even pad]   (MOVIE.md 準拠)
   O_LOADS v2 interleaves one 22-byte VDP-ready record per run with only that
   run's inline Prg payload. Wr/Dic records point at persistent storage. Main
   consumes this single cursor in place; no Main-RAM staging table exists. */
expand_frame:
	lea	CTRL_SCR, a0
	addq.l	#4, a0				/* skip total_len(2) + frame_seq(2) */
	move.w	(a0)+, d5			/* bit15=list, bits14..13=type, low13=n_upd */
	move.w	d5, d7			/* preserve format tag */
	andi.w	#SHADOW_UPDATE_COUNT_MASK, d5

.ifdef PLAYER_SPECIALIZED
.ifdef INCLUDE_SCROLL
	cmpi.w	#SCROLL_PLANE_CELLS, d5		/* scroll lists count the position item too */
	bls.s	1f
	move.w	#SCROLL_PLANE_CELLS, d5
.else
	cmpi.w	#PC_CELLS, d5			/* corrupt-count guard: never walk past cells */
	bls.s	1f
	move.w	#PC_CELLS, d5
.endif
.else
	PC_MOVE_W h_bmbytes, PC_BMBYTES, d1	/* corrupt-count guard: never walk past this mode's cells */
	lsl.w	#3, d1
	cmp.w	d1, d5
	bls.s	1f
	move.w	d1, d5
.endif
1:
ef_bm:
.equ ISO_DUMP_OFF, 0
	move.w	d7, d0
	andi.w	#FRAME_TYPE_MASK, d0
	beq.s	1f
	cmpi.w	#FRAME_TYPE_MASK, d0		/* scroll has its own position/list */
	beq.s	1f
	adda.w	#INLINE_CRAM_BYTES, a0
	/* Fade entries follow CRAM; empty fades need no bitmap. */
	bra.s	ef_list_audio
1:
	btst	#SHADOW_UPDATE_LIST_BIT, d7
	bne.s	ef_list_audio
	/* CAVC retains the word-aligned 16-bit entry array after an odd-sized bitmap. The
	   specialized player folds that alignment into the immediate and adds no
	   runtime branch or code-size cost to the resident Sub image. */
.ifdef PLAYER_SPECIALIZED
	adda.w	#((PC_BMBYTES+1)&0xFFFE), a0	/* entries */
.else
	move.w	h_bmbytes, d0
	adda.w	d0, a0
	btst	#0, d0
	beq.s	1f
	addq.l	#1, a0
1:
.endif
	/* Feed this frame's PCM before the variable-cost bitmap/cold expansion.
	   The control block is already linear and complete, so the audio position is
	   known now.  This only advances the time of the same writes; write_ptr and
	   the A/V sample position are unchanged.  In particular, a dense frame can
	   no longer postpone its own audio until after hundreds of tile updates. */
	movea.l	a0, a5				/* entries start */
	move.w	d5, d0				/* n_upd */
	add.w	d0, d0				/* two bytes per entry */
	adda.w	d0, a5				/* audio start */
	bra.s	ef_audio_positioned
ef_list_audio:
	move.w	d5, d0
ef_list_offset:
	movea.l	a0, a5				/* completed pairs (after CRAM for a fade) */
	lsl.w	#2, d0				/* four bytes per list item */
	adda.w	d0, a5				/* audio start */
ef_audio_positioned:
	movea.l	a0, a6				/* preserve entries cursor across audio */
.ifdef DEBUG
	move.w	(GA_STOPWATCH).l, -(sp)
.endif
	movea.l	a5, a0
	bsr	decode_adpcm_chunk
.ifdef DEBUG
	move.w	(GA_STOPWATCH).l, d0
	sub.w	(sp)+, d0
	andi.w	#0x0FFF, d0
	move.w	d0, (O_AUDIOLEFT).l
.endif
	lea	PCM_DEC_BUF, a0
	bsr	write_wave_chunk
	movea.l	a6, a0
	lea	(O_LOADS).l, a1
	clr.w	(O_NRUN).l
	movea.l	ring_head, a4			/* pop ptr(PRG読み) */
	tst.w	f0_expand
	beq.s	ef_ring_count
	movea.l	f0_pat_addr, a4			/* frame0: popはboot専用PRG一時領域から(ring_headは0xD000維持) */
	moveq	#-1, d6				/* frame0 patterns are contiguous and never wrap */
	bra.s	ef_count_ready
ef_ring_count:
	move.l	#RING_END, d6
	sub.l	a4, d6
	lsr.l	#5, d6				/* patterns remaining before ring wrap */
ef_count_ready:
	moveq	#0, d4				/* n_load */
	/* v6+ streams append the packer's already-known cold slot runs after the
	   padded audio chunk.  At 24fps or above and n_upd<=1024 the entry walker has
	   exactly one CDC poll at the end, so the descriptor path preserves that
	   cadence while removing the duplicate entry scan and run reconstruction. */
.ifdef INCLUDE_PATTERN_SUPPLY
	/* v10 supply streams require the run suffix.  H40 frames above 1024
	   updates receive the legacy path's extra CDC service before copying runs;
	   the normal end poll below remains unchanged. */
	cmpi.w	#1024, d5
	bls.s	ef_runs_setup
	bsr	pump_poll
.else
.ifdef INCLUDE_COLD_RUN_FASTPATH
.ifndef PLAYER_SPECIALIZED
	PC_MOVE_W h_features, PC_FEATURES, d0
	btst	#FEATURE_COLD_RUNS_BIT, d0
	beq	ef_entries
	cmpi.w	#0x03FF, pump_mask
	bne	ef_entries			/* lower rates retain their proven 64-entry cadence */
.endif
	cmpi.w	#1024, d5
	bhi	ef_entries			/* H40 >1024 needs the legacy intermediate poll */
.else
	bra	ef_entries
.endif
.endif
.ifdef INCLUDE_COLD_RUN_FASTPATH
ef_runs_setup:
.ifdef PLAYER_SPECIALIZED
	lea	PC_AUDIO_CONTROL_BYTES(a5), a0	/* first byte after audio */
.else
	movea.l	a5, a0				/* audio start */
	PC_MOVE_W h_audio_control_bytes, PC_AUDIO_CONTROL_BYTES, d0
	adda.w	d0, a0				/* first byte after audio */
.endif
	move.l	a0, d0
	btst	#0, d0				/* align the absolute block address, not AUDIO alone */
	beq.s	1f				/* an odd H40 bitmap can start audio on an odd byte */
	addq.l	#1, a0
1:
	move.w	(a0)+, d7			/* n_runs */
.ifdef PLAYER_SPECIALIZED
.if (PC_FEATURES & 0x0020)
	move.w	#PC_CELLS, d1			/* prefetch runs have no corresponding name update */
.else
	move.w	d5, d1				/* ordinary runs cannot exceed updates */
.endif
.else
	move.w	d5, d1
	PC_MOVE_W h_features, PC_FEATURES, d0
	btst	#FEATURE_VRAM_RAW_PREFETCH_BIT, d0
	beq.s	2f
	PC_MOVE_W h_cells, PC_CELLS, d1		/* prefetch runs have no corresponding name update */
2:
.endif
	cmp.w	d1, d7
	bls.s	1f
	move.w	d1, d7				/* corrupt-count clamp */
1:
	tst.w	d7
	beq	ef_runs_polled
	subq.w	#1, d7
ef_run:
	move.w	(a0)+, d2			/* Dic index high5 + zero-based slot low11 */
	move.w	(a0)+, d3			/* source2 + Dic index low3 + count low11 */
.ifdef PLAYER_SPECIALIZED
.if (PC_FEATURES & 0x0020)
	move.w	#PC_CELLS, d1
.else
	move.w	d5, d1
.endif
.else
	move.w	d5, d1
	PC_MOVE_W h_features, PC_FEATURES, d0
	btst	#FEATURE_VRAM_RAW_PREFETCH_BIT, d0
	beq.s	2f
	PC_MOVE_W h_cells, PC_CELLS, d1
2:
.endif
	move.w	d3, d0
	andi.w	#0xC000, d0			/* preserve source for O_LOADS and the copy decision */
	andi.w	#0x07FF, d3
	sub.w	d4, d1				/* remaining cold count cannot exceed stream limit */
	cmp.w	d1, d3
	bls.s	1f
	move.w	d1, d3
1:
	andi.w	#0x07FF, d2			/* discard Dic index high bits for bounds proof */
	PC_MOVE_W h_pool, PC_POOL, d1
	sub.w	d2, d1				/* slots available from slot_start */
	bls	ef_run_next			/* corrupt slot outside the pool */
	cmp.w	d1, d3
	bls.s	1f
	move.w	d1, d3
1:
	tst.w	d3
	beq	ef_run_next
	/* Record prefix:
	     +0 len.w  +2 reg93.w  +4 reg94.w  +6 cmd.l  +10 dst.w
	     +12 reg95.w  +14 reg96.w  +16 reg97.w  +18 raw source.l */
	move.w	d3, d1
	lsl.w	#4, d1				/* VDP DMA length in words */
	move.w	d1, (a1)+
	move.b	#0x93, (a1)+
	move.b	d1, (a1)+
	lsr.w	#8, d1
	move.b	#0x94, (a1)+
	move.b	d1, (a1)+
	move.w	-4(a0), d2
	andi.w	#0x07FF, d2
	addq.w	#1, d2
	lsl.w	#5, d2
	movea.w	d2, a5
	moveq	#0, d1
	move.w	d2, d1
	move.l	d1, d2
	andi.l	#0x00003FFF, d2
	swap	d2
	ori.l	#0x40000000, d2
	lsr.w	#7, d1
	lsr.w	#7, d1
	andi.w	#0x0003, d1
	or.w	d1, d2
	move.l	d2, (a1)+
	move.w	a5, (a1)+			/* byte destination, retained for split DMA */

	/* Resolve the raw source in Main's address space. */
	tst.w	d0
	bne.s	ef_source_preload
	lea	10(a1), a3			/* Prg bytes follow the remaining source fields */
	adda.l	#MAIN_WORD_DELTA, a3
	bra	ef_source_word_ready
ef_source_preload:
	cmpi.w	#0x4000, d0
	bne.s	ef_source_dic
	/* frame_idx points one past the descriptor being expanded. Each parity has
	   its own Sub-owned read cursor; a complete run never crosses its end. */
	move.w	frame_idx+2, d1
	subq.w	#1, d1
	andi.w	#1, d1
	lsl.w	#2, d1
	lea	word_read_ptr0, a6
	adda.w	d1, a6
	movea.l	(a6), a3
.ifdef PLAYER_SPECIALIZED
.if (PC_FEATURES & 0x0100)
	tst.w	d1
	bne.s	1f
	cmpa.l	#WORD_BUF0_END, a3
	bne.s	2f
	movea.l	#WORD_BUF0, a3
	bra.s	2f
1:
	cmpa.l	#WORD_BUF1_END, a3
	bne.s	2f
	movea.l	#WORD_BUF1, a3
2:
.endif
.endif
	move.l	a3, d2
	moveq	#0, d1
	move.w	d3, d1
	lsl.l	#5, d1
	add.l	d1, d2
	cmpa.l	#word_read_ptr0, a6
	bne.s	1f
	cmpi.l	#WORD_BUF0_END, d2
	bra.s	2f
1:
	cmpi.l	#WORD_BUF1_END, d2
2:
	bhi	ef_run_next
	move.l	d2, (a6)
.ifdef INCLUDE_WORDBUF_RING
	cmpa.l	#word_read_ptr0, a6
	bne.s	1f
	sub.w	d3, word_level0
	bra.s	2f
1:
	sub.w	d3, word_level1
2:
.endif
	adda.l	#MAIN_WORD_DELTA, a3
	bra.s	ef_source_word_ready
ef_source_dic:
	/* Source 2 addresses Dic 0..255; source 3 carries dictionary index bit 8. */
	move.w	-4(a0), d1
	andi.w	#0xF800, d1
	lsr.w	#8, d1
	move.w	-2(a0), d2
	lsr.w	#8, d2
	lsr.w	#3, d2
	andi.w	#7, d2
	or.w	d2, d1
	cmpi.w	#0x8000, d0
	beq.s	1f
	ori.w	#0x0100, d1
1:
	lsl.w	#5, d1
	lea	DIC_BUF, a3
	adda.w	d1, a3
	move.l	a3, d2
	moveq	#0, d1
	move.w	d3, d1
	lsl.l	#5, d1
	add.l	d1, d2
	cmpi.l	#DIC_BUF_END, d2
	bhi.s	ef_run_next
	bra.s	ef_source_ready

ef_source_word_ready:
	move.l	a3, d2
	addq.l	#2, d2				/* measured Word-RAM DMA first-word correction */
	bra.s	ef_source_regs
ef_source_ready:
	move.l	a3, d2				/* Main-RAM Dic DMA needs no source correction */
ef_source_regs:
	lsr.l	#1, d2
	move.b	#0x95, (a1)+
	move.b	d2, (a1)+
	lsr.l	#8, d2
	move.b	#0x96, (a1)+
	move.b	d2, (a1)+
	lsr.l	#8, d2
	move.b	#0x97, (a1)+
	move.b	d2, (a1)+
	move.l	a3, (a1)+
	addq.w	#1, (O_NRUN).l
	add.w	d3, d4
	tst.w	d0
	bne.s	ef_run_next			/* Wr/Dic records carry no inline bytes */
.ifdef DEBUG_PRGBUF_Q
	/* Charge the complete Prg run before its bytes are copied.  Unlike the
	   modulo head/tail distance, this signed balance preserves an underflow
	   as negative debt until later payload sectors repay it. */
	sub.w	d3, ring_level
.endif
	subq.w	#1, d3
ef_run_pattern:
	/* Do not include postincrement base a4 in the MOVEM register list.  On
	   68000 its updated pointer value replaces one loaded long, turning the
	   same row of every 8x8 pattern into a horizontal dash. */
	movem.l	(a4)+, d0-d2/a2-a3/a5-a6	/* first 28 bytes */
	movem.l	d0-d2/a2-a3/a5-a6, (a1)
	move.l	(a4)+, 28(a1)			/* final 4 bytes without clobbering a4 */
	lea	32(a1), a1
	subq.w	#1, d6
	bne.s	1f
	movea.l	#RING_BASE, a4
	move.w	#RING_PATTERNS, d6
1:
	dbra	d3, ef_run_pattern
ef_run_next:
	/* The low-rate legacy walker polls every 64 entries. Pattern-supply
	   descriptors replaced that walk, but a single end-only poll leaves long
	   15fps frames with no CDC service after PrgBuf space starts opening.
	   Poll every four descriptors at low rate; d7 is already the persistent
	   descriptor countdown, so this adds no state or format field. */
.ifdef PLAYER_SPECIALIZED
.if PC_PUMP_MASK != 0x03FF
	move.w	d7, d0
	andi.w	#3, d0
	bne.s	1f
	bsr	pump_poll_after_pop
1:
.endif
.else
	cmpi.w	#0x03FF, pump_mask
	beq.s	1f
	move.w	d7, d0
	andi.w	#3, d0
	bne.s	1f
	bsr	pump_poll_after_pop
1:
.endif
	dbra	d7, ef_run
ef_runs_polled:
	tst.w	d5				/* legacy path polls once iff at least one entry exists */
.ifdef INCLUDE_PATTERN_SUPPLY
	beq.s	ef_store
.else
	beq	ef_store
.endif
	bsr	pump_poll_after_pop
.ifndef INCLUDE_PATTERN_SUPPLY
	bra	ef_store
.endif
.endif
.ifndef INCLUDE_PATTERN_SUPPLY
ef_entries:
	moveq	#0, d3				/* open run count (register-resident hot state) */
	movea.w	#-2, a6				/* a6=直前slot。先頭の+1が-1になる無効値で開始 */
	/* Main re-walks bitmap+entries from CTRL_SCR to update its cell shadow. The
	   Sub only needs cold entries in their existing stream order, so walking all
	   896 bitmap bits here was duplicate work. Iterate the n_upd entries directly. */
	move.w	d5, d7
	beq	ef_finalize
	subq.w	#1, d7
	move.w	d7, d1
	PC_AND_W pump_mask, PC_PUMP_MASK, d1	/* entries until the first poll minus one */
ef_entry:
	move.w	(a0)+, d2			/* entry */
	bpl	ef_entry_done			/* bit15 clear = reuse; Main consumes it directly */
ef_cold:
	andi.w	#0x07FF, d2			/* remove cold bit and keep slot+1 */
	subq.w	#1, d2				/* d2 = slot; d3 remains the run count */
	/* process_frame blocks until every sector assigned to this frame has been
	   drained, and pack_stream proves schedule under=0 for the complete stream.
	   Therefore this cold entry is resident; a per-cold ring occupancy check was
	   redundant hot-path work. Sector loss is recovered in drain1 before here. */
	addq.l	#1, a6				/* 直前slot+1 = 連結時に期待するslot */
	cmpa.w	d2, a6				/* 直前ランの続きか? (d2=slot) */
	beq	ef_cont
	tst.w	d3					/* 前のランを閉じる(countを書き戻す) */
	beq	1f
	move.w	d3, (a5)
1:
	move.w	d2, (a1)+			/* slot_start */
	movea.l	a1, a5				/* countワードの位置を覚える */
	addq.l	#2, a1				/* count is filled when the run closes */
	clr.w	d3
	movea.w	d2, a6				/* new run: remember its current last slot */
ef_cont:
	addq.w	#1, d3
	/* ring pop 32B: RING/O_LOADSとも4バイト整列・パターンはリング末端を跨がない
	   (RING_SIZEはセクタ倍数, パターンは32B整列)ので move.l×8 で一括コピー */
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	subq.w	#1, d6
	bne	1f
	movea.l	#RING_BASE, a4
	move.w	#RING_PATTERNS, d6
1:
	addq.w	#1, d4
ef_entry_done:
	/* Keep the prior CDC cadence in units of useful entries: one end poll for
	   30fps, every 64 entries for <=20fps. Sparse frames finish sooner and need
	   no bitmap-time polls for cells the Sub no longer processes. */
	dbra	d1, 1f
	bsr	pump_poll_after_pop
	PC_MOVE_W pump_mask, PC_PUMP_MASK, d1
1:
	dbra	d7, ef_entry
ef_finalize:
	tst.w	d3					/* 最後のランを閉じる */
	beq	1f
	move.w	d3, (a5)
1:
.endif
ef_store:
.ifdef DEBUG_PRGBUF_Q
.ifndef INCLUDE_PATTERN_SUPPLY
	/* Canonical CAVC streams use run descriptors above. Retain a final-balance
	   diagnostic for legacy builds without that suffix. */
	tst.w	f0_expand
	bne.s	8f
	sub.w	d4, ring_level
	move.w	ring_level, d0
	cmp.w	ring_frame_min, d0
	bge.s	8f
	move.w	d0, ring_frame_min
8:
.endif
.endif
	move.w	d4, (O_NLOAD).l
	move.w	slip_count, (O_SLIP).l	/* 滑り(=再シーク回復)回数をMDへ=グリッチマーカー */
	move.w	desync_count, (O_DSY).l	/* desync検知回数をMDへ(再シーク回復が効けば0のまま) */
	move.w	resync_count, (O_RESYNC).l	/* 計測: 音声re-sync回数をMDへ */
	move.w	cur_lead, (O_LEAD).l		/* 計測: 現コマの音声リードをMDへ */
.ifdef DEBUG
	move.w	pf_ctrl_wait, (O_CTRLWAIT).l
	move.w	pf_body_wait, (O_BODYWAIT).l
.ifdef DEBUG_SUB_POLL_GAP
	move.w	poll_max_gap, (O_PUMPGAP).l
.endif
.ifdef DEBUG_PRGBUF_Q
.ifndef DEBUG_PRGMIN_DIRECT
	move.w	ring_frame_min, (O_PRGMIN).l
.endif
.endif
.endif
	tst.w	f0_expand
	bne.s	1f
	move.l	a4, ring_head			/* frame0はring_head書き戻さない(0xD000維持=frame1がPREBUF1から) */
1:
	rts

.ifdef INGAME
/* In-game boot helper replacing the standalone extension's routing entry.
   Validate the d7-entry route at a0, copy d5 longs to a1 in both physical
   banks, then initialize the ring/APPLY/frame state at a4 and drain_k/
   f0_expand at a5 (same contract as routing_prepare in movieplay_sp_ext.s).
   d6 = prebuffer patterns. Return d0=0 on success, 1 on an invalid route. */
ingame_routing_prepare:
	movea.l	a0, a2
	movea.l	a1, a3
	tst.b	(a0)
	bne	irp_invalid
	subq.l	#1, d7
1:
	moveq	#0, d0
	move.b	(a0)+, d0
	cmpi.b	#ROUTING_MAX_ENTRY, d0
	bhi	irp_invalid
	move.w	d0, d2
	move.w	d0, d3
	andi.w	#ROUTING_CTRL_MASK, d0
	andi.w	#ROUTING_TOTAL_MASK, d2
	lsr.w	#ROUTING_TOTAL_SHIFT, d2
	cmpi.w	#5, d2
	bhi	irp_invalid
	cmp.w	d2, d0
	bhi	irp_invalid
	andi.w	#ROUTING_WORD_MASK, d3
	lsr.w	#ROUTING_WORD_SHIFT, d3
	btst	#2, d0
	beq.s	2f
	cmpi.w	#3, d3
	bne	irp_invalid
	andi.w	#ROUTING_CTRL_COUNT_MASK, d0
	addq.w	#1, d3
2:
	sub.w	d0, d2
	cmp.w	d2, d3
	bhi	irp_invalid
	subq.l	#1, d7
	bpl	1b
	moveq	#ROUTING_BANK_COPIES-1, d1
2:
	movea.l	a2, a0
	movea.l	a3, a1
	move.w	d5, d0
	subq.w	#1, d0
1:
	move.l	(a0)+, (a1)+
	dbra	d0, 1b
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	dbra	d1, 2b
	move.l	#RING_BASE, (a4)+		/* ring_head */
	lsl.l	#5, d6
	add.l	#RING_BASE, d6
	move.l	d6, (a4)+			/* ring_tail after the prebuffer */
	move.l	#APPLY_BASE, (a4)+		/* apply_tail */
	move.l	#APPLY_BASE, (a4)+		/* apply_cur */
	move.l	#1, (a4)			/* frame_idx */
	clr.w	(a5)				/* drain_k */
	move.w	#1, 4(a5)			/* f0_expand */
	moveq	#0, d0
	rts
irp_invalid:
	moveq	#1, d0
	rts

/* Install the three ADPCM lookup tables from the HEADER stage once. */
ingame_adpcm_install:
	lea	ROUTING_TMP, a0
	lea	ADPCM_INDICES, a1
	move.w	#ADPCM_INDEX_BYTES/4-1, d0
1:
	move.l	(a0)+, (a1)+
	dbra	d0, 1b
	lea	ADPCM_DELTAS, a1
	move.w	#ADPCM_DELTA_BYTES/4-1, d0
1:
	move.l	(a0)+, (a1)+
	dbra	d0, 1b
	lea	ADPCM_LUT, a1
	move.w	#ADPCM_LUT_BYTES/4-1, d0
1:
	move.l	(a0)+, (a1)+
	dbra	d0, 1b
	rts

/* Prepare PCM channel 0 and its 32 KiB wave ring (d0 = frequency delta).
   The in-game movie touches only channel 0 (pcm_layers adds the others of a
   PCM_GAIN above 255), wave RAM 0x0000..0x8000 and the ON/OFF register; the
   standalone extension clears all 64 KiB and parks every channel. With
   INGAME_HOST_PCM the host's channels keep playing: 0x8000 takes the end
   marker of the movie's ring, so a host's loop there starts above it. */
ingame_pcm_init:
	movem.l	d1-d3/a0, -(sp)
	move.w	d0, d3
.ifdef INGAME_HOST_PCM
	move.b	host_pcm_off, (PCM_ONOFF).l
	PCM_REG_WAIT d1
.else
	move.b	#0xFF, (PCM_ONOFF).l
	PCM_REG_WAIT d1
.endif
	moveq	#0, d2
1:
	move.w	d2, d0
	ori.b	#0x80, d0
	move.b	d0, (PCM_CTRL).l
	PCM_REG_WAIT d1
	lea	(PCM_WAVE).l, a0
	move.w	#0x1000-1, d1
2:
	move.b	#0x00, (a0)
	addq.l	#2, a0
	dbra	d1, 2b
	addq.w	#1, d2
	cmpi.w	#WAVE_RING_END/0x1000, d2
	blo.s	1b
	PCM_REG_WAIT d1
	move.b	#0x80|(WAVE_RING_END/0x1000), (PCM_CTRL).l
	PCM_REG_WAIT d1
	move.b	#0xFF, (PCM_WAVE).l		/* loop-end marker after the ring */
	PCM_REG_WAIT d1
	move.b	#0xC0, (PCM_CTRL).l		/* channel 0 registers */
	PCM_REG_WAIT d1
	move.b	#0xFF, (PCM_ENV).l
	PCM_REG_WAIT d1
	move.b	#0xFF, (PCM_PAN).l
	PCM_REG_WAIT d1
	move.b	d3, (PCM_FDL).l
	PCM_REG_WAIT d1
	lsr.w	#8, d3
	move.b	d3, (PCM_FDH).l
	PCM_REG_WAIT d1
	move.b	#0x00, (PCM_LSL).l
	PCM_REG_WAIT d1
	move.b	#0x00, (PCM_LSH).l
	PCM_REG_WAIT d1
	move.b	#SYNC_LEAD>>8, (PCM_ST).l
	PCM_REG_WAIT d1
	movem.l	(sp)+, d1-d3/a0
	rts

/* Frame 0 is untimed boot work. The in-game Word-RAM budget cannot hold its
   complete O_LOADS output beside the fixed tail, so expand it in chunks that
   each fit the frame-0 bank's reservation [O_LOADS, WORD_BUF0). Every full
   chunk is handed to Main with STAT_F0_CHUNK and taken back after Main's
   COMCMD1 acknowledgement; the last chunk travels with the ordinary frame-0
   STAT_READY handoff together with the control in CTRL_SCR. Frame-0 runs are
   all Prg and their patterns are contiguous in the boot stage. */
expand_frame0_ingame:
	/* Walk frame 0's control as expand_frame does: a fade carries inline
	   CRAM and list items, a list has four-byte items, a bitmap two-byte
	   entries after its word-aligned bitmap. The audio chunk follows. */
	lea	(CTRL_SCR+4).l, a0
	move.w	(a0)+, d5
	move.w	d5, d7				/* format tag */
	andi.w	#SHADOW_UPDATE_COUNT_MASK, d5
	cmpi.w	#PC_CELLS, d5
	bls.s	1f
	move.w	#PC_CELLS, d5
1:
	move.w	d5, d0
	move.w	d7, d1
	andi.w	#FRAME_TYPE_MASK, d1
	beq.s	1f
	adda.w	#INLINE_CRAM_BYTES, a0		/* fade */
	bra.s	2f
1:
	btst	#SHADOW_UPDATE_LIST_BIT, d7
	bne.s	2f
	adda.w	#((PC_BMBYTES+1)&0xFFFE), a0	/* bitmap */
	add.w	d0, d0				/* two bytes per entry */
	bra.s	3f
2:
	lsl.w	#2, d0				/* four bytes per list item */
3:
	adda.w	d0, a0				/* audio chunk */
	movea.l	a0, a5
	bsr	decode_adpcm_chunk
	lea	PCM_DEC_BUF, a0
	bsr	write_wave_chunk
	lea	PC_AUDIO_CONTROL_BYTES(a5), a0	/* first byte after audio */
	move.l	a0, d0
	btst	#0, d0
	beq.s	1f
	addq.l	#1, a0
1:
	move.w	(a0)+, d7			/* n_runs */
	cmpi.w	#PC_POOL, d7
	bls.s	1f
	move.w	#PC_POOL, d7
1:
	movea.l	f0_pat_addr, a4
	bsr	f0_chunk_start
	tst.w	d7
	beq	f0_finish
	subq.w	#1, d7
f0_run:
	move.w	(a0)+, d2
	move.w	(a0)+, d3
	andi.w	#0x07FF, d2			/* zero-based slot */
	move.w	d3, d0
	andi.w	#0xC000, d0
	andi.w	#0x07FF, d3			/* count */
	tst.w	d0
	bne	f0_next				/* frame 0 consumes no preload */
	move.w	#PC_POOL, d1
	sub.w	d2, d1
	bls	f0_next				/* corrupt slot outside the pool */
	cmp.w	d1, d3
	bls.s	f0_piece
	move.w	d1, d3
f0_piece:
	tst.w	d3
	beq	f0_next
	/* Patterns that still fit this chunk after one 22-byte record. */
	move.l	#WORD_BUF0-22, d1
	sub.l	a1, d1
	bmi.s	2f
	lsr.l	#5, d1
	bne.s	1f
2:
	bsr	f0_chunk_handoff
	bra.s	f0_piece
1:
	cmp.w	d3, d1
	bls.s	1f
	move.w	d3, d1				/* d1 = patterns in this record */
1:
	bsr	f0_record
	add.w	d1, d2
	sub.w	d1, d3
	bne.s	f0_piece			/* the rest continues in a new chunk */
f0_next:
	dbra	d7, f0_run
f0_finish:
	move.w	d4, (O_NLOAD).l
	move.w	slip_count, (O_SLIP).l
	move.w	desync_count, (O_DSY).l
	rts

/* Emit one O_LOADS v2 Prg record for d1 patterns at zero-based slot d2,
   followed by its inline payload from a4. Advances a1/a4; d4 += d1. */
f0_record:
	movem.l	d0-d3/d5-d7/a0/a2-a3, -(sp)
	move.w	d1, d6				/* pattern count */
	move.w	d1, d0
	lsl.w	#4, d0				/* DMA length in words */
	move.w	d0, (a1)+
	move.b	#0x93, (a1)+
	move.b	d0, (a1)+
	lsr.w	#8, d0
	move.b	#0x94, (a1)+
	move.b	d0, (a1)+
	moveq	#0, d0
	move.w	d2, d0
	addq.w	#1, d0				/* VRAM tile = base(1) + slot */
	lsl.l	#5, d0				/* destination byte address */
	move.l	d0, d3
	move.l	d0, d1
	andi.l	#0x00003FFF, d1
	swap	d1
	ori.l	#0x40000000, d1
	lsr.w	#7, d0
	lsr.w	#7, d0
	andi.w	#0x0003, d0
	or.w	d0, d1
	move.l	d1, (a1)+			/* VRAM-write command */
	move.w	d3, (a1)+			/* raw destination */
	lea	10(a1), a3			/* inline payload follows the record */
	adda.l	#MAIN_WORD_DELTA, a3		/* Main's view of that payload */
	move.l	a3, d0
	addq.l	#2, d0				/* Word-RAM DMA src+2 */
	lsr.l	#1, d0
	move.b	#0x95, (a1)+
	move.b	d0, (a1)+
	lsr.l	#8, d0
	move.b	#0x96, (a1)+
	move.b	d0, (a1)+
	lsr.l	#8, d0
	move.b	#0x97, (a1)+
	move.b	d0, (a1)+
	move.l	a3, (a1)+			/* raw source */
	addq.w	#1, (O_NRUN).l
	add.w	d6, d4
	subq.w	#1, d6
1:
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	move.l	(a4)+, (a1)+
	dbra	d6, 1b
	movem.l	(sp)+, d0-d3/d5-d7/a0/a2-a3
	rts

/* Hand the full frame-0 bank to Main for one chunk, take it back, and start
   the next chunk. The CD is stopped throughout. */
f0_chunk_handoff:
	move.w	d4, (O_NLOAD).l
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
	move.w	#STAT_F0_CHUNK, (COMSTAT0).l
1:
	tst.w	(COMCMD1).l
	beq.s	1b
	clr.w	(COMSTAT0).l
1:
	tst.w	(COMCMD1).l
	bne.s	1b
	bchg	#0, (MEMMODE+1).l
	bsr	swap_settle
f0_chunk_start:
	lea	(O_LOADS).l, a1
	clr.w	(O_NRUN).l
	moveq	#0, d4
	rts
.endif
swap_settle:
1:
	/* In 1M mode DMNA reads as 1 while the RET bank change is in progress and
	   clears when the new mapping is usable.  Wait for the hardware condition
	   instead of burning a fixed 0x400-iteration delay after every frame. */
	btst	#1, (MEMMODE+1).l
	bne.s	1b
	rts

.ifndef MULTIPART
.ifndef INGAME
read_cd:
	movem.l	d0-d7/a0-a6, -(sp)
	lea	bios_packet, a5
	move.l	d0, (a5)
	move.l	d1, 4(a5)
	move.l	a0, 8(a5)
start_read:
	movea.l	a5, a0
	BIOSCALL BIOS_CDC_STOP
	BIOSCALL BIOS_ROM_READN
wait_stat:
	/* Carry set = nothing there or failed; see drain1. */
	BIOSCALL BIOS_CDC_STAT
	bcs.s	wait_stat
	BIOSCALL BIOS_CDC_READ
	bcs.s	wait_stat
	movea.l	8(a5), a0
	lea	12(a5), a1
	BIOSCALL BIOS_CDC_TRN
	bcs.s	start_read			/* this sector is lost: read on from it (the packet follows the read) */
	BIOSCALL BIOS_CDC_ACK
	addq.l	#1, (a5)
	addi.l	#0x0800, 8(a5)
	subq.l	#1, 4(a5)
	bne.s	wait_stat
	movem.l	(sp)+, d0-d7/a0-a6
	rts

init_iso9660:
	movem.l	d0-d7/a0-a6, -(sp)
	move.l	#0x10, d0
	move.l	#2, d1
	lea	ISO_BUF, a0
	bsr	read_cd
	lea	ISO_BUF, a0
	lea	156(a0), a1
	moveq	#0, d0
	move.b	6(a1), d0
	lsl.l	#8, d0
	move.b	7(a1), d0
	lsl.l	#8, d0
	move.b	8(a1), d0
	lsl.l	#8, d0
	move.b	9(a1), d0
	move.l	#0x20, d1
	lea	ISO_BUF, a0
	bsr	read_cd
	movem.l	(sp)+, d0-d7/a0-a6
	rts

find_file:
	movem.l	a1-a2/a6, -(sp)
	lea	ISO_BUF, a1
read_filename_start:
	movea.l	a0, a6
	move.b	(a6)+, d0
find_first_char:
	movea.l	a1, a2
	cmp.b	(a1)+, d0
	bne.s	find_first_char
check_chars:
	move.b	(a6)+, d0
	beq.s	get_info
	cmp.b	(a1)+, d0
	bne	read_filename_start
	bra	check_chars
get_info:
	sub.l	#33, a2
	moveq	#0, d0
	move.b	6(a2), d0
	lsl.l	#8, d0
	move.b	7(a2), d0
	lsl.l	#8, d0
	move.b	8(a2), d0
	lsl.l	#8, d0
	move.b	9(a2), d0
	/* Return file size as a rounded-up sector count in d1. */
	moveq	#0, d1
	move.b	14(a2), d1
	lsl.l	#8, d1
	move.b	15(a2), d1
	lsl.l	#8, d1
	move.b	16(a2), d1
	lsl.l	#8, d1
	move.b	17(a2), d1
	add.l	#2047, d1
	moveq	#11, d2
	lsr.l	d2, d1
	movem.l	(sp)+, a1-a2/a6
	rts

.endif
.endif

/* ---- RF5C164 PCM ---- */
pcm_on:
	move.w	#1, pcm_running
	/* Refresh the channel start address with OFF so PCM_ST=SYNC_LEAD
	   is latched even when the channel was left selected during
	   the boot-prefix writes, then enable it.  These are internal-register
	   accesses and the IC is sounding, so the PCM manual's 384-cycle minimum
	   access period applies between them (dbra taken is 10 cycles). */
	movem.l	d0, -(sp)
.ifdef INGAME_HOST_PCM
	move.b	host_pcm_off, (PCM_ONOFF).l
	PCM_REG_WAIT d0
.else
	move.b	#0xFF, (PCM_ONOFF).l
	PCM_REG_WAIT d0
.endif
.if PCM_LAYERS > 1
	bsr	pcm_layers
.endif
.ifdef INGAME_HOST_PCM
	move.b	host_pcm_on, (PCM_ONOFF).l	/* in one write too */
	PCM_REG_WAIT d0
.else
	move.b	#PCM_ON_MASK, (PCM_ONOFF).l	/* every layer in one write: in step */
	PCM_REG_WAIT d0
.endif
	movem.l	(sp)+, d0
	rts

.if PCM_LAYERS > 1
/* Give channels 1..PCM_LAYERS-1 channel 0's wave ring, start and frequency.
   Channel 0 is set up at boot and stays selected on return. */
pcm_layers:
	movem.l	d0-d2, -(sp)
	moveq	#1, d2
pcm_layer:
	move.b	d2, d0
	ori.b	#0xC0, d0
	move.b	d0, (PCM_CTRL).l
	PCM_REG_WAIT d0
	moveq	#-1, d1
	cmpi.w	#PCM_LAYERS-1, d2
	bne.s	pcm_layer_env
	move.b	#PCM_LAST_ENV, d1
pcm_layer_env:
	move.b	d1, (PCM_ENV).l
	PCM_REG_WAIT d0
	move.b	#0xFF, (PCM_PAN).l
	PCM_REG_WAIT d0
	PC_MOVE_W h_audio_fd, PC_AUDIO_FD, d1
	move.b	d1, (PCM_FDL).l
	PCM_REG_WAIT d0
	lsr.w	#8, d1
	move.b	d1, (PCM_FDH).l
	PCM_REG_WAIT d0
	move.b	#0x00, (PCM_LSL).l
	PCM_REG_WAIT d0
	move.b	#0x00, (PCM_LSH).l
	PCM_REG_WAIT d0
	move.b	#SYNC_LEAD>>8, (PCM_ST).l
	PCM_REG_WAIT d0
	addq.w	#1, d2
	cmpi.w	#PCM_LAYERS, d2
	blo	pcm_layer
	move.b	#0xC0, (PCM_CTRL).l
	PCM_REG_WAIT d0
	movem.l	(sp)+, d0-d2
	rts
.endif

/* Decode one checkpointed IMA chunk from a0 to PCM_DEC_BUF. All three hot
   lookup tables are Sub-owned PRG-RAM and independent of Word-RAM bank phase.
   Each checkpoint records the continuous movie state; no decoder state is
   carried between frames. */
decode_adpcm_chunk:
	movem.l	d0-d7/a0-a4, -(sp)
	move.w	(a0)+, d6			/* checkpoint predictor (signed) */
	ext.l	d6
	add.l	#0x8000, d6			/* offset representation 0..0xFFFF */
	moveq	#0, d2
	move.b	(a0)+, d2			/* checkpoint step index 0..88 */
	addq.l	#1, a0				/* reserved byte */
	cmpi.w	#88, d2				/* corrupted control cannot walk beyond table */
	bls.s	1f
	moveq	#88, d2
1:
	lsl.w	#5, d2				/* full-table row offset=index*32 */
	lea	PCM_DEC_BUF, a1
	lea	ADPCM_DELTAS, a2
	lea	ADPCM_INDICES, a3
	lea	ADPCM_LUT, a4
	moveq	#0, d4				/* clamp result keeps upper word zero */
	PC_MOVE_W h_audio_bytes, PC_AUDIO_BYTES, d7
	lsr.w	#1, d7				/* two samples per packed byte */
	beq	adpcm_decode_done
	subq.w	#1, d7
	/* At low frame rates one N4 ADPCM decode lasts about 16 ms, longer than
	   the 13.3 ms CD-sector interval.  Poll the CDC at most every 512 packed
	   bytes so it cannot sit unattended for a whole sector while decoding.
	   The specialized 24/30 fps player emits none of this counter work. */
.ifdef PLAYER_SPECIALIZED
.if PC_FPS_INT < 24
	move.w	d7, d5
	andi.w	#0x01FF, d5			/* first poll at the next 512-byte boundary */
.endif
.else
	moveq	#-1, d5				/* high-rate generic path: DBRA never expires */
	cmpi.w	#0x03FF, pump_mask		/* 24/30 fps use the sparse pump profile */
	beq.s	adpcm_pump_ready
	move.w	d7, d5
	andi.w	#0x01FF, d5
adpcm_pump_ready:
.endif
adpcm_decode_loop:
	moveq	#0, d0
	move.b	(a0)+, d0
	move.w	d0, d1				/* save high nibble */
	andi.w	#0x000F, d0
	/* low nibble: pre-signed delta and pre-scaled next index */
	move.w	d2, d3
	add.w	d0, d3
	add.w	d0, d3				/* indices byte offset */
	move.w	(a3,d3.w), d2
	add.w	d3, d3				/* deltas long byte offset */
	add.l	(a2,d3.w), d6
	btst	#16, d6
	beq.s	adpcm_low_clamped
	spl	d4
	ext.w	d4
	move.l	d4, d6				/* clamp to 0 or 0xFFFF */
adpcm_low_clamped:
	move.w	d6, -(sp)
	move.b	(sp)+, d0			/* high byte of offset predictor */
	move.b	(a4,d0.w), (a1)+
	/* high nibble */
	move.w	d1, d0
	lsr.w	#4, d0
	move.w	d2, d3
	add.w	d0, d3
	add.w	d0, d3
	move.w	(a3,d3.w), d2
	add.w	d3, d3
	add.l	(a2,d3.w), d6
	btst	#16, d6
	beq.s	adpcm_high_clamped
	spl	d4
	ext.w	d4
	move.l	d4, d6
adpcm_high_clamped:
	move.w	d6, -(sp)
	move.b	(sp)+, d0
	move.b	(a4,d0.w), (a1)+
.ifdef PLAYER_SPECIALIZED
.if PC_FPS_INT < 24
	dbra	d5, adpcm_decode_no_pump
	bsr	pump_poll			/* preserves decoder registers and table pointers */
	move.w	#0x01FF, d5
adpcm_decode_no_pump:
.endif
.else
	dbra	d5, adpcm_decode_no_pump
	bsr	pump_poll
	move.w	#0x01FF, d5
adpcm_decode_no_pump:
.endif
	dbra	d7, adpcm_decode_loop
adpcm_decode_done:
	movem.l	(sp)+, d0-d7/a0-a4
	rts

write_wave_chunk:
	movem.l	d0-d5/a0-a1, -(sp)
	/* While PCM is stopped, append startup chunks from write_ptr.  Do not trust
	   the stale current address (especially after a replay loop), and never count
	   boot-time filling as a re-sync. */
	tst.w	pcm_running
	bne	wwc_live_sync
	moveq	#0, d5
	move.w	write_ptr, d2
	move.w	d2, cur_lead
	bra	wwc_sync_ready
wwc_live_sync:
.ifdef INCLUDE_AUDIO_FD_DITHER
	/* Deterministic neighboring-FD alternation avoids cumulative rounding
	   drift. It never changes source order or jumps the wave write pointer. */
	move.w	#PC_AUDIO_FD_LOW, d1
	move.w	audio_fd_phase, d4
	addi.w	#PC_AUDIO_FD_STEP, d4
	cmpi.w	#PC_AUDIO_FD_MOD, d4
	blo.s	wwc_fd_ready
	subi.w	#PC_AUDIO_FD_MOD, d4
	addq.w	#1, d1
wwc_fd_ready:
	move.w	d4, audio_fd_phase
.if PCM_LAYERS > 1
	/* Every layer takes the same step, the last one first: channel 0 stays
	   selected. A layer leads or lags by the step for these few samples only. */
	moveq	#PCM_LAYERS-1, d4
wwc_fd_layer:
	move.b	d4, d0
	ori.b	#0xC0, d0
	move.b	d0, (PCM_CTRL).l
	PCM_REG_WAIT d0
	move.b	d1, (PCM_FDL).l
	PCM_REG_WAIT d0
	rol.w	#8, d1
	move.b	d1, (PCM_FDH).l
	PCM_REG_WAIT d0
	rol.w	#8, d1
	dbra	d4, wwc_fd_layer
.else
	move.b	d1, (PCM_FDL).l
	PCM_REG_WAIT d0
	lsr.w	#8, d1
	move.b	d1, (PCM_FDH).l
	PCM_REG_WAIT d0
.endif
.endif
	moveq	#0, d5
	move.b	(PCM_PLAY_H).l, d5
	lsl.w	#8, d5
	move.w	write_ptr, d2
	move.w	d2, d0
	sub.w	d5, d0
	andi.w	#RING_MASK, d0			/* d0 = lead(書込-再生) */
	move.w	d0, cur_lead			/* 計測: 現リードを記録(HUD表示) */
	cmp.w	#SYNC_MIN, d0
	blo	1f
	cmp.w	#SYNC_MAX, d0
	bls	wwc_sync_ready
1:
	addq.w	#1, resync_count		/* 計測: re-sync発生(リード逸脱で書込ジャンプ=乱れ) */
	move.w	d5, d2
	add.w	#SYNC_LEAD, d2
	andi.w	#RING_MASK, d2
wwc_sync_ready:
	PC_MOVE_W h_audio_bytes, PC_AUDIO_BYTES, d3	/* fixed audio bytes/frame */
	beq	wwc_done			/* avoid a 65536-byte loop on a corrupt zero value */
	/* issue #15 opt5: RF5C164 samples occupy every other byte, so MOVE.L plus
	   MOVEP.L writes four samples at once.  Outer 0x100-byte chunks preserve the
	   old pump positions and never cross a 0x1000 bank or 0x8000 ring boundary. */
	move.w	d2, d0
	lsr.w	#8, d0
	lsr.w	#4, d0
	ori.b	#0x80, d0
	move.b	d0, (PCM_CTRL).l		/* initial bank */
	PCM_REG_WAIT d0
	move.w	d2, d4
	andi.w	#0x0FFF, d4
	add.w	d4, d4
	lea	(PCM_WAVE).l, a1
	adda.w	d4, a1				/* a1 = initial wave write address */
wwc_chunk:
	tst.w	d3
	beq	wwc_done
	/* Poll at the fps-adaptive logical boundary (0x100 at <=20fps, 0x200 at 30fps). */
	move.w	d2, d0
	PC_AND_W wave_pump_mask, PC_WAVE_PUMP_MASK, d0
	bne	1f
	bsr	pump_poll			/* pump_poll preserves a1 */
1:
	/* d4 = min(remaining, bytes to next 0x100 boundary); d5 keeps its length. */
	move.w	d2, d4
	andi.w	#0x00FF, d4
	move.w	#0x0100, d0
	sub.w	d4, d0
	move.w	d3, d4
	cmp.w	d0, d4
	bls	2f
	move.w	d0, d4
2:
	move.w	d4, d5

	/* RF5C164 spec (MEGA-CD HARDWARE MANUAL "PCM SOUND SOURCE" 4-5): while the
	   IC is sounding, external wave memory writes must be spaced 16 or more
	   source clock cycles apart.  Sub CPU and PCM chip share the 12.5 MHz
	   clock, so 16 source clocks are 16 CPU cycles.  "Sounding" is control
	   register bit 7, which this writer sets itself on every bank select, so
	   the restriction applies to every call including the untimed boot
	   prefill: there is no state in which a MOVEP.L burst is legal here.
	   The real chip answers over-fast writes with dropped or corrupted bytes
	   (issue #81).  Emulators and the Mega EverDrive Pro FPGA do not model
	   the minimum access period, so only real hardware exposes it.
	   20 CPU cycles per strobe (move.b 12 + addq 8). */
	move.w	d4, d1
	lsr.w	#3, d1
	beq	wwc_paced_tail
	subq.w	#1, d1
wwc_paced_loop8:
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	dbra	d1, wwc_paced_loop8
	andi.w	#0x0007, d4
wwc_paced_tail:
	tst.w	d4
	beq	wwc_chunk_done
	subq.w	#1, d4
wwc_paced_tail_loop:
	move.b	(a0)+, (a1)
	addq.w	#2, a1
	dbra	d4, wwc_paced_tail_loop

wwc_chunk_done:
	add.w	d5, d2				/* advance the logical pointer by one chunk */
	sub.w	d5, d3
	/* Change bank only at 0x1000 boundaries and wrap 0x8000 to bank zero.
	   Match the old loop by applying an exact-end bank change before returning. */
	move.w	d2, d0
	andi.w	#0x0FFF, d0
	bne	wwc_chunk
	cmp.w	#WAVE_RING_END, d2
	blo	wwc_set_bank
	moveq	#0, d2
	moveq	#0, d0
	bra	wwc_write_bank
wwc_set_bank:
	move.w	d2, d0
	lsr.w	#8, d0
	lsr.w	#4, d0
wwc_write_bank:
	ori.b	#0x80, d0
	move.b	d0, (PCM_CTRL).l
	PCM_REG_WAIT d0
	lea	(PCM_WAVE).l, a1
	bra	wwc_chunk

wwc_done:
	move.w	d2, write_ptr
	tst.w	pcm_running
	bne	1f
	sub.w	#SYNC_LEAD, d2
	andi.w	#RING_MASK, d2
	move.w	d2, cur_lead			/* boot HUD reports reserve, not absolute write address */
1:
	move.b	#0xC0, (PCM_CTRL).l
	PCM_REG_WAIT d0
	movem.l	(sp)+, d0-d5/a0-a1
	rts

.global sp_int2
sp_int2:
	rts
.global sp_user
sp_user:
	rts

drv_init_tracklist:
	.byte	1, 0xFF
.ifndef MULTIPART
file_header:
	.asciz	"HEADER.DAT"
file_body:
	.asciz	"BODY.DAT"
.endif
	.align	2

bios_packet:
	.long	0, 0, 0, 0, 0
header_lba:
	.long	0
header_total:
	.long	0
body_lba:
	.long	0
body_total:
	.long	0
stream_remaining:
	.long	0
read_lba:
	.long	0				/* base LBA of the active HEADER/BODY read */
read_total:
	.long	0				/* sector count of the active read */
dr_dest:
	.long	0
prev_msf:
	.long	0
base_msf:
	.long	0				/* first-sector MSF of the active read; slip-recovery base */
slip_count:
	.word	0
	.word	0
ring_head:
	.long	0
ring_tail:
	.long	0
apply_tail:
	.long	0
apply_cur:
	.long	0
frame_idx:
	.long	0
drain_frame:
	.long	0
.ifndef PLAYER_SPECIALIZED
h_frames:
	.space 4
h_pool:
	.space 2				/* header pool slots; descriptor destination bound */
h_cells:
	.space 2				/* header cell count; raw-prefetch run bound */
h_bmbytes:
	.space 2
h_routing_sec:
	.space 2
h_prebuf_sec:
	.space 2
h_prebuf_pat:
	.space 4
h_f0_ctrl_sec:
	.space 2
h_f0_pat_sec:
	.space 2
h_paltab_sec:
	.space 2
pump_mask:
	.space 2				/* entry展開中pump頻度: 15fps=63(64件毎), 30fps=1023(末尾1回) */
wave_pump_mask:
	.space 2				/* wave書込みpump頻度: 15fps=0xFF(256B毎), 30fps=0x1FF(512B毎) */
h_audio_bytes:
	.space 2				/* decoded RF5C164 bytes/samples per frame */
h_audio_control_bytes:
	.space 2				/* PCM=same; ADPCM=4-byte checkpoint + samples/2 */
h_audio_fd:
	.space 2				/* v9 header offset 58: RF5C164 frequency delta */
	.if 0	/* v8 no longer stores the already-consumed nominal fps */
h_fps_int:
	.space 2				/* v4: nominal fps from header offset 56 */
	.endif
h_audio_pre_sec:
	.space 2				/* CAVC: BODY-arm audio sectors (one chunk per sector) */
h_body_arm_sec:
	.space 2				/* audio + frame0 control + frame0 patterns */
h_features:
	.space 2				/* offset 62: bit1 authoritative VBlank cadence */
sec_cadence_period:
	.space 2				/* 0=delivery-paced, 1=fixed N, 2=24fps two/three */
sec_base:
	.space 2				/* floor(rate numerator/sec_mod), precomputed at header load */
sec_rem:
	.space 2				/* rate numerator mod sec_mod, precomputed at header load */
sec_alt_base:
	.space 2				/* periodic cadence's alternate quotient */
sec_alt_rem:
	.space 2				/* periodic cadence's alternate remainder */
sec_mod:
	.space 2				/* rate accumulator modulus: cadence uses 800, otherwise fps */
.endif
sec_acc:
	.space 2				/* v4: CD 1x レート累積器の余り(0..sec_mod-1) */
cur_fsec:
	.space 2				/* v4: 現コマのディスクセクタ数 fsec=max(total,ratedelta-lead) */
cur_n_ctrl:
	.space 2				/* 現コマrouting cache: leading control sectors */
cur_n_word:
	.space 2				/* leading payload sectors staged into parity WordBuf */
cur_total:
	.space 2				/* 現コマrouting cache: payload+control sectors */
lead:
	.space 2				/* v4: ディスクがCD 1x予定より先行しているセクタ数(≥0) */
f0_pat_addr:
	.space 4
drain_k:
	.word	0
write_ptr:
	.word	0
f0_expand:
	.word	0				/* !=0: frame0 cold pop is contiguous boot storage, not streaming ring */
.ifdef INCLUDE_AUDIO_FD_DITHER
audio_fd_phase:
	.word	0
.endif
.ifdef INCLUDE_COLD_RUN_FASTPATH
word_read_ptr0:
	.long	0				/* next Wr0 run source; owned by Sub expansion */
word_read_ptr1:
	.long	0				/* next Wr1 run source; owned by Sub expansion */
.endif
.ifdef INCLUDE_WORDBUF_RING
word_write_ptr0:
	.long	0				/* next timed Wr0 sector destination */
word_write_ptr1:
	.long	0				/* next timed Wr1 sector destination */
word_level0:
	.word	0				/* logical live patterns, excluding sector padding */
word_level1:
	.word	0
word_owned_bank:
	.word	0				/* physical parity currently mapped to Sub */
word_pending_frame:
	.word	0				/* one routed slot owns all queued sectors */
word_pending_count:
	.word	0				/* zero to three queued 2 KiB sectors */
.endif
.if ring_tail-ring_head != 4
.error "Sub extension ring state layout changed"
.endif
.if apply_tail-ring_head != 8
.error "Sub extension APPLY tail layout changed"
.endif
.if apply_cur-ring_head != 12
.error "Sub extension APPLY cursor layout changed"
.endif
.if frame_idx-ring_head != 16
.error "Sub extension frame index layout changed"
.endif
.if write_ptr-drain_k != 2
.error "Sub extension write pointer layout changed"
.endif
.if f0_expand-drain_k != 4
.error "Sub extension frame-0 flag layout changed"
.endif
pcm_running:
	.word	0				/* 0=play headを読まずboot-time append, 1=live sync */
.ifdef INGAME
ingame_host_sp:
	.long	0				/* host stack at entry */
ingame_host_sr:
	.word	0				/* host interrupt mask at entry */
ingame_host_ien:
	.byte	0				/* host gate-array interrupt enables */
	.byte	0
.ifdef INGAME_HOST_PCM
host_pcm_off:
	.byte	0xFF				/* ON/OFF register: the host's channels, the movie's off */
host_pcm_on:
	.byte	PCM_ON_MASK			/* and the movie's on */
.endif
.endif
desync_count:
	.word	0				/* control同期マーカー不一致の累積(診断) */
resync_count:
	.word	0				/* 計測: 音声re-sync累積(リード逸脱=書込ジャンプ=乱れ) */
cur_lead:
	.word	0				/* 計測: 現コマの音声リード(write-play) */
.ifdef DEBUG
pf_ctrl_wait:
	.word	0				/* current-frame control wait pumps */
pf_body_wait:
	.word	0				/* prior BODY frame wait pumps */
.ifdef DEBUG_SUB_POLL_GAP
poll_last_tick:
	.word	0				/* stopwatch tick at previous poll entry or pump return */
poll_max_gap:
	.word	0				/* maximum outside-pump gap in 30.72 us ticks */
.endif
.ifdef DEBUG_PRGBUF_Q
ring_level:
	.word	0				/* signed logical PrgBuf balance in 32-byte patterns */
.ifndef DEBUG_PRGMIN_DIRECT
ring_frame_min:
	.word	0				/* signed minimum balance observed during this frame */
.endif
.endif
.endif

.ifndef PLAYER_SPECIALIZED
sec_phase:
	.space 2				/* next periodic sector step: 0=first, 1=alternate */
.elseif PC_CADENCE_PERIOD == 2
sec_phase:
	.space 2				/* next periodic sector step: 0=first, 1=alternate */
.endif
sp_end:
