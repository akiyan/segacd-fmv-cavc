.equ STAT_SUB_BOOTED, 0x8008

/* Main BIOS VBlank supplies the Sub BIOS with INT2. Keep it running while
   the Sub BIOS may still be loading the program from the disc. */
.macro wait_sub_boot ready
	cmpi.w	#\ready, (GA_COMSTAT0).l
	beq.s	2f
	move.w	#0x2500, sr
1:
	cmpi.w	#\ready, (GA_COMSTAT0).l
	bne.s	1b
2:
.endm

/* Sub: the BIOS services the drive and queues CDC sectors by interrupt,
   including while the player is waiting for Main to finish startup. */
.macro enable_cd_interrupts
	ori.b	#0x04, (SUB_GA_BASE+0x37).l	/* HOCK: CDD communication */
	ori.b	#0x3C, (SUB_GA_BASE+0x33).l	/* IEN: INT2-5 */
	move.w	#0x2000, sr
.endm
