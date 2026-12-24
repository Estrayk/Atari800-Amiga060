;----------------------------------------------------------------------------
; cpu6502_060.asm - 6502 family interpreter written for the 68060
;
; One source, three build switches (set them with -D on the vasm command line):
;
;   CPU_CMOS   0 = NMOS 6502/6502C/6510 with undocumented opcodes
;              1 = 65C02 with the Rockwell bit opcodes (Atari Lynx II)
;   MEM_MODE   0 = flat 64K RAM, no I/O (tests, measuring)
;              1 = Lynx: every data access at or above $FC00 calls C
;              2 = attribute map, one byte per address (Atari800):
;                  0 = RAM, 1 = ROM, 2 = I/O
;   PAGE_COST  1 = indexed reads that cross a page take one cycle more
;              (default: 1 for NMOS; 0 for the 65C02, as Gearlynx does)
;   UNSTABLE   constant of the unstable ANE and LXA opcodes ($ee is usual, 0 as Atari800)
;   ATARI800   1 = the core of the Atari800 emulator (with MEM_MODE 2): works on
;              its global variables and replaces CPU_GO_m68k()
;   IDLE_SKIP  1 = fast-forward busy-wait loops (ATARI800 only)
;   RMW_DOUBLE 1 = NMOS I/O read-modify-write also writes the old value
;
; void cpu6502_run(struct cpu6502 *ctx);      (C calling convention, on stack)
; void cpu6502_getp(struct cpu6502 *ctx);     internal flags -> ctx->p
; void cpu6502_setp(struct cpu6502 *ctx);     ctx->p -> internal flags
;
; Between calls the flags stay in their internal form, because cpu6502_run()
; is called once per scan line or more. Call setp after changing ctx->p
; (reset, snapshots) and getp before reading it.
;
; Runs until ctx->cycles <= 0. The overshoot stays in ctx->cycles.
; ctx->mem must be 256 byte aligned and have 3 spare bytes after the 64K.
;----------------------------------------------------------------------------

	ifnd CPU_CMOS
CPU_CMOS	equ	0
	endif
	ifnd ATARI800
ATARI800	equ	0
	endif
	ifne	ATARI800
MEM_MODE	equ	2
UNSTABLE	equ	0
	endif
	ifnd IDLE_SKIP
IDLE_SKIP	equ	ATARI800
	endif
	ifnd MEM_MODE
MEM_MODE	equ	0
	endif
	ifnd RMW_DOUBLE
RMW_DOUBLE	equ	1
	endif
	ifnd UNSTABLE
UNSTABLE	equ	$ee
	endif
	ifnd PAGE_COST
	ifne	CPU_CMOS
PAGE_COST	equ	0
	else
PAGE_COST	equ	1
	endif
	endif

; struct cpu6502
CYC	equ	0		; l  cycles left; I/O handlers may change it
MEM	equ	4		; l  64K image
ATTR	equ	8		; l  attribute map (MEM_MODE 2)
RDFN	equ	12		; l  int  read(int addr)
WRFN	equ	16		; l  void write(int addr, int value)
DEFER	equ	20		; l  internal: cycles set aside after CLI/PLP
RS	equ	24		; l  $00000100 + S
RPC	equ	28		; w
RP	equ	30		; b  P; only I and D are always valid, see getp
IRQ	equ	32		; b  IRQ line, level: the device clears it
NMI	equ	33		; b  NMI edge: cleared when taken
HALT	equ	34		; b  1 = JAM opcode
FV	equ	35		; b  internal: V flag
FNZ	equ	36		; l  internal: N/Z      these six longs are loaded and
RA	equ	43		; b  A, bits 8-31 zero   stored with one MOVEM
RX	equ	47		; b  X, the same
RY	equ	51		; b  Y, the same
FC	equ	55		; b  internal: C flag
OPT	equ	56		; l  internal: opcode table in use
; 60 bytes; with ATARI800 also
IDLE	equ	60		; l  start of the busy-wait loop we may be in, or 0
IDLEBR	equ	64		; l  end of its branch
IDLECD	equ	68		; l  cycles left when the branch was last taken
IDLEDL	equ	72		; l  cycles between the last two times
IDLED	equ	76		; l  cycles per round if we are waiting there, or 0

; Register use between opcodes
;	d0	opcode, bits 8-31 zero
;	d1	N/Z: Z = low byte is zero, N = bit 7 or bit 15; bits 16-31 zero
;	d2-d4	A, X, Y, bits 8-31 zero
;	d5.b	C, $ff or $00
;	d6	cycles left
;	d7	operand/address, bits 8-31 zero
;	a0/a1	scratch
;	a2	6502 PC as a host pointer
;	a3	opcode table (binary or decimal mode)
;	a4	attribute map
;	a5	64K image
;	a6	struct cpu6502

	ifeq	ATARI800
	xdef	_cpu6502_run
	xdef	_cpu6502_getp
	xdef	_cpu6502_setp
	else
	xdef	_CPU_GO_m68k
	xdef	_CPU_GetStatus
	xdef	_CPU_PutStatus
	xdef	_CPU_regPC
	xdef	_CPU_regA
	xdef	_CPU_regX
	xdef	_CPU_regY
	xdef	_CPU_regS
	xdef	_CPU_regP
	xdef	_CPU_IRQ
	xdef	_CPU_idle_cycles_skipped
	xref	_CPU_delayed_nmi
	xref	_CPU_cim_encountered
	xref	_CPU_rts_handler
	xref	_MEMORY_mem
	xref	_MEMORY_attrib
	xref	_MEMORY_HwGetByte
	xref	_MEMORY_HwPutByte
	xref	_GTIA_GetByte
	xref	_GTIA_PutByte
	xref	_POKEY_GetByte
	xref	_POKEY_PutByte
	xref	_PIA_GetByte
	xref	_PIA_PutByte
	xref	_ANTIC_GetByte
	xref	_ANTIC_PutByte
	xref	_CARTRIDGE_GetByte
	xref	_CARTRIDGE_PutByte
	xref	_ANTIC_xpos
	xref	_ANTIC_xpos_limit
	xref	_ANTIC_cur_screen_pos
	xref	_ANTIC_cpu2antic_ptr
	xref	_ANTIC_antic2cpu_ptr
	xref	_POKEY_irq_at_xpos
	xref	_POKEY_irq_pending_mask
	xref	_ESC_Run
	xref	_Atari800_Exit
	xref	_exit
	endif

	section	code,code

;----------------------------------------------------------------------------
; Dispatch. The next opcode is fetched early so that its load-to-use stalls
; are covered by the work of the current one. Stores fetch it after the
; store, so code that modifies the next instruction still works.
;----------------------------------------------------------------------------
FETCH	macro
	move.b	(a2)+,d0
	endm

TLOAD	macro
	move.l	(a3,d0.l*4),a0
	endm

DONE	macro				; cycles
	subq.l	#\1,d6
	ble.w	EVENT
	jmp	(a0)
	endm

NEXT	macro				; cycles
	move.b	(a2)+,d0
	move.l	(a3,d0.l*4),a0
	DONE	\1
	endm

;----------------------------------------------------------------------------
; Memory checks
;----------------------------------------------------------------------------
RDCHK	macro				; label of the I/O path
	ifeq	MEM_MODE-1
	cmp.w	#$fc00,d7
	bcc.w	\1
	endif
	ifeq	MEM_MODE-2
	cmp.b	#2,(a4,d7.l)
	beq.w	\1
	endif
	endm

WRCHK	macro				; label of the I/O or ROM path
	ifeq	MEM_MODE-1
	cmp.w	#$fc00,d7
	bcc.w	\1
	endif
	ifeq	MEM_MODE-2
	tst.b	(a4,d7.l)
	bne.w	\1
	endif
	endm

;----------------------------------------------------------------------------
; Address calculation into d7
;----------------------------------------------------------------------------
EA_ABS	macro
	move.w	(a2)+,d7
	ror.w	#8,d7
	endm

EA_ABINC macro
	move.w	(a2)+,d7
	ror.w	#8,d7
	add.w	\1,d7
	endm

; 16 bit pointer from zero page address d7 to d7 (still byte swapped)
ZPPTR	macro
	cmp.b	#$ff,d7
	beq.s	zw\@
	move.w	(a5,d7.l),d7
	bra.s	zb\@
zw\@:	move.b	(a5,d7.l),d7
	lsl.w	#8,d7
	move.b	(a5),d7
zb\@:
	endm

;----------------------------------------------------------------------------
; Operations with a memory operand. \1 is used exactly once. TLOAD reads the
; next handler's address right after the operand, so that it is ready at DONE
;----------------------------------------------------------------------------
OP_LDA	macro
	move.b	\1,d2
	TLOAD
	move.l	d2,d1
	endm
OP_LDX	macro
	move.b	\1,d3
	TLOAD
	move.l	d3,d1
	endm
OP_LDY	macro
	move.b	\1,d4
	TLOAD
	move.l	d4,d1
	endm
OP_LAX	macro
	move.b	\1,d2
	TLOAD
	move.l	d2,d3
	move.l	d2,d1
	endm
OP_ORA	macro
	or.b	\1,d2
	TLOAD
	move.l	d2,d1
	endm
OP_AND	macro
	and.b	\1,d2
	TLOAD
	move.l	d2,d1
	endm
OP_EOR	macro
	move.b	\1,d7
	TLOAD
	eor.b	d7,d2
	move.l	d2,d1
	endm
OP_CMP	macro
	move.l	d2,d1
	sub.b	\1,d1
	TLOAD
	scc	d5
	endm
OP_CPX	macro
	move.l	d3,d1
	sub.b	\1,d1
	TLOAD
	scc	d5
	endm
OP_CPY	macro
	move.l	d4,d1
	sub.b	\1,d1
	TLOAD
	scc	d5
	endm
OP_ADC	macro
	move.b	\1,d7
	TLOAD
	add.b	d5,d5			; C -> X
	addx.b	d7,d2
	svs	FV(a6)
	scs	d5
	move.l	d2,d1
	endm
OP_SBC	macro
	move.b	\1,d7
	TLOAD
	not.b	d7
	add.b	d5,d5
	addx.b	d7,d2
	svs	FV(a6)
	scs	d5
	move.l	d2,d1
	endm
OP_ADD	macro				; decimal ADC
	move.b	\1,d7
	TLOAD
	bsr.w	DO_ADD
	endm
OP_SBD	macro				; decimal SBC
	move.b	\1,d7
	TLOAD
	bsr.w	DO_SBD
	endm
OP_BIT	macro
	move.b	\1,d7
	TLOAD
	btst	#6,d7
	sne	FV(a6)
	move.b	d7,d1
	lsl.w	#8,d1
	and.w	#$8000,d1
	and.b	d2,d7
	move.b	d7,d1
	endm
OP_BIM	macro				; 65C02 BIT #: only Z changes
	move.b	\1,d7
	TLOAD
	KEEPN
	and.b	d2,d7
	beq.s	bi\@
	addq.b	#1,d1
bi\@:
	endm
OP_NOP	macro
	tst.b	\1
	TLOAD
	endm
OP_ANC	macro
	and.b	\1,d2
	TLOAD
	move.l	d2,d1
	add.b	d1,d1
	scs	d5
	move.l	d2,d1
	endm
OP_ALR	macro
	and.b	\1,d2
	TLOAD
	lsr.b	#1,d2
	scs	d5
	move.l	d2,d1
	endm
OP_ARR	macro
	and.b	\1,d2
	TLOAD
	bsr.w	DO_ARR
	endm
OP_ARD	macro
	and.b	\1,d2
	TLOAD
	bsr.w	DO_ARD
	endm
OP_ANE	macro				; unstable: see UNSTABLE
	move.b	\1,d7
	TLOAD
	or.b	#UNSTABLE,d2
	and.b	d3,d2
	and.b	d7,d2
	move.l	d2,d1
	endm
OP_LXA	macro				; unstable: see UNSTABLE
	move.b	\1,d7
	TLOAD
	or.b	#UNSTABLE,d2
	and.b	d7,d2
	move.l	d2,d3
	move.l	d2,d1
	endm
OP_SBX	macro
	and.b	d2,d3
	sub.b	\1,d3
	TLOAD
	scc	d5
	move.l	d3,d1
	endm
OP_LAS	macro
	move.b	\1,d7
	TLOAD
	and.b	RS+3(a6),d7
	move.b	d7,RS+3(a6)
	move.b	d7,d2
	move.l	d2,d3
	move.l	d2,d1
	endm

KEEPN	macro				; keep N in bit 15, clear the low byte
	and.w	#$8080,d1
	beq.s	kn\@
	move.w	#$8000,d1
kn\@:
	endm

;----------------------------------------------------------------------------
; Read-modify-write operations on d0 (bits 8-31 zero); d7 must survive
;----------------------------------------------------------------------------
M_ASL	macro
	add.b	d0,d0
	scs	d5
	move.l	d0,d1
	endm
M_LSR	macro
	lsr.b	#1,d0
	scs	d5
	move.l	d0,d1
	endm
M_ROL	macro
	add.b	d5,d5
	addx.b	d0,d0
	scs	d5
	move.l	d0,d1
	endm
M_ROR	macro
	add.b	d5,d5
	roxr.b	#1,d0
	scs	d5
	move.l	d0,d1
	endm
M_INC	macro
	addq.b	#1,d0
	move.l	d0,d1
	endm
M_DEC	macro
	subq.b	#1,d0
	move.l	d0,d1
	endm
M_SLO	macro
	add.b	d0,d0
	scs	d5
	or.b	d0,d2
	move.l	d2,d1
	endm
M_RLA	macro
	add.b	d5,d5
	addx.b	d0,d0
	scs	d5
	and.b	d0,d2
	move.l	d2,d1
	endm
M_SRE	macro
	lsr.b	#1,d0
	scs	d5
	eor.b	d0,d2
	move.l	d2,d1
	endm
M_RRA	macro
	add.b	d5,d5
	roxr.b	#1,d0
	scs	d5
	add.b	d5,d5
	addx.b	d0,d2
	svs	FV(a6)
	scs	d5
	move.l	d2,d1
	endm
M_DCP	macro
	subq.b	#1,d0
	move.l	d2,d1
	sub.b	d0,d1
	scc	d5
	endm
M_ISC	macro
	addq.b	#1,d0
	move.l	d0,a1
	not.b	d0
	add.b	d5,d5
	addx.b	d0,d2
	svs	FV(a6)
	scs	d5
	move.l	a1,d0
	move.l	d2,d1
	endm
M_RRD	macro				; decimal RRA
	add.b	d5,d5
	roxr.b	#1,d0
	scs	d5
	move.l	d7,-(sp)
	move.l	d0,d7
	bsr.w	DO_ADD
	move.l	(sp)+,d7
	endm
M_ISD	macro				; decimal ISC
	addq.b	#1,d0
	move.l	d7,-(sp)
	move.l	d0,d7
	bsr.w	DO_SBD
	move.l	(sp)+,d7
	endm
M_TSB	macro
	move.l	d0,a1
	KEEPN
	and.b	d2,d0
	beq.s	ts\@
	addq.b	#1,d1
ts\@:	move.l	a1,d0
	or.b	d2,d0
	endm
M_TRB	macro
	move.l	d0,a1
	KEEPN
	and.b	d2,d0
	beq.s	tr\@
	addq.b	#1,d1
tr\@:	move.l	a1,d0
	not.b	d2
	and.b	d2,d0
	not.b	d2
	endm

;----------------------------------------------------------------------------
; Opcode bodies: read
;----------------------------------------------------------------------------
R_IMM	macro				; op,cycles
	move.b	1(a2),d0
	OP_\1	(a2)
	addq.l	#2,a2
	moveq	#0,d7
	DONE	\2
	endm

R_ZP	macro
	move.b	(a2)+,d7
	move.b	(a2)+,d0
	OP_\1	(a5,d7.l)
	DONE	\2
	endm

R_ZPI	macro				; op,index,cycles
	move.b	(a2)+,d7
	move.b	(a2)+,d0
	add.b	\2,d7
	OP_\1	(a5,d7.l)
	DONE	\3
	endm

R_TAIL	macro				; op,cycles,I/O label
	RDCHK	\3
	move.b	(a2)+,d0
	OP_\1	(a5,d7.l)
	moveq	#0,d7
	DONE	\2
	ifne	MEM_MODE
\3:	moveq	#\2,d0
	bsr.w	HWREAD
	OP_\1	d7
	bra.w	SLOWNEXT
	endif
	endm

R_ABS	macro				; op,cycles
	EA_ABS
	R_TAIL	\1,\2,hw\@
	endm

R_ABI	macro				; op,index,cycles
	move.w	(a2)+,d7
	ror.w	#8,d7
	add.w	\2,d7
	ifne	PAGE_COST
	cmp.b	\2,d7
	bcs.w	xp\@
	endif
xb\@:	R_TAIL	\1,\3,hw\@
	ifne	PAGE_COST
xp\@:	subq.l	#1,d6
	bra.w	xb\@
	endif
	endm

R_INX	macro				; op,cycles
	move.b	(a2)+,d7
	add.b	d3,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	R_TAIL	\1,\2,hw\@
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

R_INY	macro				; op,cycles
	move.b	(a2)+,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	add.w	d4,d7
	ifne	PAGE_COST
	cmp.b	d4,d7
	bcs.w	xp\@
	endif
xb\@:	R_TAIL	\1,\2,hw\@
	ifne	PAGE_COST
xp\@:	subq.l	#1,d6
	bra.w	xb\@
	endif
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

R_INZ	macro				; 65C02 (zp): op,cycles
	move.b	(a2)+,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	R_TAIL	\1,\2,hw\@
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

;----------------------------------------------------------------------------
; Opcode bodies: write. \1 = source register
;----------------------------------------------------------------------------
W_ZP	macro				; src,cycles
	move.b	(a2)+,d7
	move.b	\1,(a5,d7.l)
	NEXT	\2
	endm

W_ZPI	macro				; src,index,cycles
	move.b	(a2)+,d7
	add.b	\2,d7
	move.b	\1,(a5,d7.l)
	NEXT	\3
	endm

W_TAIL	macro				; src,cycles,I/O label
	WRCHK	\3
	move.b	\1,(a5,d7.l)
	moveq	#0,d7
	moveq	#0,d0
	NEXT	\2
	ifne	MEM_MODE
\3:	move.l	\1,a1
	moveq	#\2,d0
	bra.w	HWSTORE
	endif
	endm

W_ABS	macro				; src,cycles
	EA_ABS
	W_TAIL	\1,\2,hw\@
	endm

W_ABI	macro				; src,index,cycles
	EA_ABINC \2
	W_TAIL	\1,\3,hw\@
	endm

W_INX	macro				; src,cycles
	move.b	(a2)+,d7
	add.b	d3,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	W_TAIL	\1,\2,hw\@
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

W_INY	macro				; src,cycles
	move.b	(a2)+,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	add.w	d4,d7
	W_TAIL	\1,\2,hw\@
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

W_INZ	macro				; 65C02 (zp): src,cycles
	move.b	(a2)+,d7
	cmp.b	#$ff,d7
	beq.w	zw\@
	move.w	(a5,d7.l),d7
zb\@:	ror.w	#8,d7
	W_TAIL	\1,\2,hw\@
zw\@:	bsr.w	ZWRAP
	bra.w	zb\@
	endm

;----------------------------------------------------------------------------
; Opcode bodies: read-modify-write
;----------------------------------------------------------------------------
M_ZP	macro				; op,cycles
	move.b	(a2)+,d7
	move.b	(a5,d7.l),d0
	M_\1
	move.b	d0,(a5,d7.l)
	NEXT	\2
	endm

M_ZPX	macro				; op,cycles
	move.b	(a2)+,d7
	add.b	d3,d7
	move.b	(a5,d7.l),d0
	M_\1
	move.b	d0,(a5,d7.l)
	NEXT	\2
	endm

M_TAIL	macro				; op,cycles,I/O label
	WRCHK	\3
	move.b	(a5,d7.l),d0
	M_\1
	move.b	d0,(a5,d7.l)
	moveq	#0,d7
	NEXT	\2
	ifne	MEM_MODE
\3:	move.l	d7,-(sp)
	moveq	#\2-2+ATARI800*2,d0
	bsr.w	HWRMW
	M_\1
	move.l	d0,a1
	move.l	(sp)+,d7
	moveq	#1-ATARI800,d0
	bsr.w	HWWRITE
	bra.w	SLOWNEXT
	endif
	endm

M_ABS	macro				; op,cycles
	EA_ABS
	M_TAIL	\1,\2,hw\@
	endm

M_ABI	macro				; op,index,cycles
	EA_ABINC \2
	M_TAIL	\1,\3,hw\@
	endm

M_ABXP	macro				; 65C02 shifts: one cycle more on crossing
	move.w	(a2)+,d7
	ror.w	#8,d7
	add.w	d3,d7
	ifne	PAGE_COST
	cmp.b	d3,d7
	bcs.w	xp\@
	endif
xb\@:	M_TAIL	\1,\2,hw\@
	ifne	PAGE_COST
xp\@:	subq.l	#1,d6
	bra.w	xb\@
	endif
	endm

M_INX	macro				; op,cycles
	move.b	(a2)+,d7
	add.b	d3,d7
	ZPPTR
	ror.w	#8,d7
	M_TAIL	\1,\2,hw\@
	endm

M_INY	macro				; op,cycles
	move.b	(a2)+,d7
	ZPPTR
	ror.w	#8,d7
	add.w	d4,d7
	M_TAIL	\1,\2,hw\@
	endm

;----------------------------------------------------------------------------
; Entry, exit and everything that is not on the fast path
;----------------------------------------------------------------------------
	cnop	0,4
	ifne	ATARI800
_CPU_GO_m68k:
	movem.l	d2-d7/a2-a6,-(sp)
	lea	ctx,a6
	move.l	_ANTIC_xpos_limit,d6
	move.l	_MEMORY_mem,a5
	sub.l	_ANTIC_xpos,d6
	lea	_MEMORY_attrib,a4
	else
_cpu6502_run:
	movem.l	d2-d7/a2-a6,-(sp)
	move.l	48(sp),a6
	move.l	CYC(a6),d6
	tst.b	HALT(a6)
	bne.w	HALTED
	move.l	MEM(a6),a5
	move.l	ATTR(a6),a4
	endif
	moveq	#0,d7
	move.w	RPC(a6),d7
	movem.l	FNZ(a6),d1-d5/a3
	lea	(a5,d7.l),a2
	moveq	#0,d0
	moveq	#0,d7
	tst.l	d6
	ble.w	EXIT
	ifne	ATARI800
	bra.s	RESUME
	else
	tst.w	IRQ(a6)
	bne.s	RESUME
	move.b	(a2)+,d0
	move.l	(a3,d0.l*4),a0
	jmp	(a0)
	endif

	ifne	ATARI800
; The last opcode was a taken branch to the same page: CPU_NMI() lets one
; more opcode run in that case.
EVENTBR:
	move.b	#1,_CPU_delayed_nmi
	subq.l	#1,a2
	bra.s	RESUME
	endif

; End of an opcode with no cycles left, or with the CLI/PLP delay over.
; One opcode byte has been fetched ahead.
EVENT:
	ifne	ATARI800
	clr.b	_CPU_delayed_nmi
	endif
	subq.l	#1,a2
RESUME:
	moveq	#0,d7
	moveq	#0,d0
	move.l	DEFER(a6),d0
	bne.s	ev2
ev1:
	ifne	ATARI800
	tst.b	_POKEY_irq_pending_mask
	bne.w	POKEYIRQ
ev3:
	endif
	tst.l	d6
	ble.w	EXIT
	ifeq	ATARI800
	tst.b	NMI(a6)
	bne.w	TAKENMI
	endif
	tst.b	IRQ(a6)
	beq.s	GO
	btst	#2,RP(a6)
	beq.w	TAKEIRQ
GO:
	ifne	IDLE_SKIP
	tst.l	IDLED(a6)
	bne.w	IDLEAGAIN
	moveq	#0,d0
	clr.l	IDLE(a6)
	move.b	(a2),d0
	lea	IDLELEN,a0
	tst.b	(a0,d0.l)
	bne.w	IDLESCAN
idx:
	endif
	moveq	#0,d0
	move.b	(a2)+,d0
	move.l	(a3,d0.l*4),a0
	jmp	(a0)

ev2:	add.l	d0,d6
	clr.l	DEFER(a6)
	bra.s	ev1

; End of an opcode that called an I/O handler: the handler may have raised
; an interrupt or changed the cycles left. Cycles are already counted.
SLOWNEXT:
	moveq	#0,d7
	moveq	#0,d0
	move.b	(a2)+,d0
	ifne	ATARI800
	tst.b	_POKEY_irq_pending_mask	; the handler may have changed it
	else
	tst.w	IRQ(a6)			; IRQ and NMI together
	endif
	bne.w	EVENT
	move.l	(a3,d0.l*4),a0
	tst.l	d6
	ble.w	EVENT
	jmp	(a0)

	ifeq	ATARI800
HALTED:
	tst.l	d6
	ble.s	hx1
	moveq	#0,d6
hx1:	move.l	d6,CYC(a6)
	movem.l	(sp)+,d2-d7/a2-a6
	rts
	endif

EXIT:
	ifne	ATARI800
	move.l	_ANTIC_xpos_limit,d0
	sub.l	d6,d0
	move.l	d0,_ANTIC_xpos
	else
	move.l	d6,CYC(a6)
	endif
	sub.l	a5,a2
	movem.l	d1-d5/a3,FNZ(a6)
	move.w	a2,RPC(a6)
	movem.l	(sp)+,d2-d7/a2-a6
	rts

	ifne	ATARI800
_CPU_GetStatus:
	pea	ctx
	bsr.s	_cpu6502_getp
	addq.l	#4,sp
	rts
_CPU_PutStatus:
	pea	ctx
	bsr.s	_cpu6502_setp
	addq.l	#4,sp
	rts
	endif

_cpu6502_getp:
	movem.l	d1/d5/d7/a6,-(sp)
	move.l	20(sp),a6
	move.l	FNZ(a6),d1
	move.b	FC(a6),d5
	bsr.s	GETP
	move.b	d0,RP(a6)
	movem.l	(sp)+,d1/d5/d7/a6
	rts

_cpu6502_setp:
	movem.l	d1/d5/a3/a6,-(sp)
	move.l	20(sp),a6
	moveq	#0,d0
	move.b	RP(a6),d0
	bsr.s	SETP
	move.l	d1,FNZ(a6)
	move.b	d5,FC(a6)
	move.l	a3,OPT(a6)
	clr.l	DEFER(a6)
	ifne	ATARI800
	clr.l	IDLED(a6)
	endif
	movem.l	(sp)+,d1/d5/a3/a6
	rts

; Complete P in d0 (bits 4 and 5 set); destroys d7
GETP:
	moveq	#$0c,d0
	and.b	RP(a6),d0
	or.b	#$30,d0
	moveq	#1,d7
	and.b	d5,d7
	or.b	d7,d0
	tst.b	d1
	bne.s	gp1
	addq.b	#2,d0
gp1:	move.w	d1,d7
	and.w	#$8080,d7
	beq.s	gp2
	or.b	#$80,d0
gp2:	tst.b	FV(a6)
	beq.s	gp3
	or.b	#$40,d0
gp3:	moveq	#0,d7
	rts

; Set all flags from d0
SETP:
	move.b	d0,RP(a6)
	btst	#0,d0
	sne	d5
	btst	#6,d0
	sne	FV(a6)
	moveq	#0,d1
	btst	#1,d0
	bne.s	sp1
	moveq	#1,d1
sp1:	tst.b	d0
	bpl.s	sp2
	or.w	#$8000,d1
sp2:	lea	OPTAB,a3
	btst	#3,d0
	beq.s	sp3
	lea	OPTABD,a3
sp3:	rts

; Push PC (16 bit value in d7), then the byte in d0
PUSHPCP:
	move.l	RS(a6),d1
	move.b	d7,d5
	lsr.w	#8,d7
	move.b	d7,(a5,d1.l)
	subq.b	#1,d1
	move.b	d5,(a5,d1.l)
	subq.b	#1,d1
	move.b	d0,(a5,d1.l)
	subq.b	#1,d1
	move.l	d1,RS(a6)
	rts

	ifeq	ATARI800
TAKENMI:
	clr.b	NMI(a6)
	move.l	#$fffa,a1
	moveq	#0,d0
	bra.s	INTR
	endif
TAKEIRQ:
	move.l	#$fffe,a1
	moveq	#0,d0
	bra.s	INTR

OPBRK:
	addq.l	#1,a2
	move.l	#$fffe,a1
	moveq	#$10,d0

; a1 = vector, d0 = B flag, a2 = return address
INTR:
	ifne	ATARI800
	clr.b	_CPU_delayed_nmi
	clr.l	IDLED(a6)
	endif
	move.l	d0,a0
	bsr.w	GETP
	and.b	#$ef,d0
	move.l	a0,d7
	or.b	d7,d0
	move.l	a2,d7
	sub.l	a5,d7
	movem.l	d1/d5,-(sp)
	bsr.s	PUSHPCP
	movem.l	(sp)+,d1/d5
	bset	#2,RP(a6)
	ifne	CPU_CMOS
	bclr	#3,RP(a6)
	lea	OPTAB,a3
	endif
	moveq	#0,d7
	move.w	(a5,a1.l),d7
	ror.w	#8,d7
	lea	(a5,d7.l),a2
	moveq	#0,d7
	subq.l	#7,d6
	bra.w	RESUME

; Zero page pointer at $ff: high byte comes from $00 (result byte swapped)
ZWRAP:
	move.b	(a5,d7.l),d7
	lsl.w	#8,d7
	move.b	(a5),d7
	rts

	ifne	MEM_MODE
; d7 = address, d0 = cycles -> d7 = value (bits 8-31 zero), d0 = 0
HWREAD:
	sub.l	d0,d6
	add.l	DEFER(a6),d6
	clr.l	DEFER(a6)
	ifeq	MEM_MODE-2
	cmp.b	#2,(a4,d7.l)
	bne.w	hr1
	endif
	ifne	ATARI800
	move.l	_ANTIC_xpos_limit,d0
	move.l	d1,-(sp)
	sub.l	d6,d0
	clr.l	-(sp)			; side effects allowed
	move.l	d0,_ANTIC_xpos
	move.l	d7,-(sp)
	lea	RDTAB,a0
	lsr.w	#8,d7
	move.l	(a0,d7.l*4),a0
	jsr	(a0)
	addq.l	#8,sp
	move.l	_ANTIC_xpos_limit,d6
	moveq	#0,d7
	sub.l	_ANTIC_xpos,d6
	move.b	d0,d7
	move.l	(sp)+,d1
	moveq	#0,d0
	rts
	else
	move.l	d6,CYC(a6)
	move.l	d1,-(sp)
	move.l	d7,-(sp)
	move.l	RDFN(a6),a0
	jsr	(a0)
	addq.l	#4,sp
	move.l	(sp)+,d1
	moveq	#0,d7
	move.b	d0,d7
	moveq	#0,d0
	move.l	CYC(a6),d6
	rts
	endif
	ifeq	MEM_MODE-2
hr1:	move.b	(a5,d7.l),d0
	moveq	#0,d7
	move.b	d0,d7
	moveq	#0,d0
	rts
	endif

HWSTORE:
	pea	SLOWNEXT(pc)
; d7 = address, d0 = cycles, a1 = value -> d7 = 0, d0 = 0
HWWRITE:
	sub.l	d0,d6
	add.l	DEFER(a6),d6
	clr.l	DEFER(a6)
	ifeq	MEM_MODE-2
	cmp.b	#2,(a4,d7.l)		; ROM: ignore the write
	bne.s	hw1
	endif
	ifne	ATARI800
	move.l	_ANTIC_xpos_limit,d0
	move.l	d1,-(sp)
	sub.l	d6,d0
	move.l	a1,-(sp)
	move.l	d0,_ANTIC_xpos
	move.l	d7,-(sp)
	lea	WRTAB,a0
	lsr.w	#8,d7
	move.l	(a0,d7.l*4),a0
	jsr	(a0)
	addq.l	#8,sp
	move.l	_ANTIC_xpos_limit,d6
	move.l	(sp)+,d1
	sub.l	_ANTIC_xpos,d6
	else
	move.l	d6,CYC(a6)
	move.l	d1,-(sp)
	move.l	a1,-(sp)
	move.l	d7,-(sp)
	move.l	WRFN(a6),a0
	jsr	(a0)
	addq.l	#8,sp
	move.l	(sp)+,d1
	move.l	CYC(a6),d6
	endif
hw1:	moveq	#0,d7
	moveq	#0,d0
	rts

; First half of an I/O read-modify-write: d7 = address, d0 = cycles - 2
; -> d0 = value read
HWRMW:
	move.l	d7,-(sp)
	bsr.w	HWREAD
	move.l	(sp)+,a1		; address
	ifne	ATARI800
	move.l	a1,d0			; only GTIA gets the old value too,
	and.w	#$ed00,d0		; one cycle before (as cpu.c does)
	cmp.w	#$c000,d0
	bne.s	rm1
	move.l	d7,-(sp)
	move.l	a1,d0
	move.l	d7,a1
	move.l	d0,d7
	moveq	#0,d0
	addq.l	#1,d6
	bsr.w	HWWRITE
	subq.l	#1,d6
	move.l	(sp)+,d0
	rts
rm1:	move.l	d7,d0
	rts
	else
	ifeq	CPU_CMOS
	ifne	RMW_DOUBLE
	move.l	d7,-(sp)
	move.l	a1,d0
	move.l	d7,a1
	move.l	d0,d7
	moveq	#1,d0
	bsr.w	HWWRITE
	move.l	(sp)+,d0
	rts
	endif
	endif
	subq.l	#1,d6
	move.l	d7,d0
	rts
	endif
	endif

;----------------------------------------------------------------------------
; Decimal mode
;----------------------------------------------------------------------------
; A = A + d7.b + C -> d7 = 0; keeps d0
DO_ADD:
	movem.l	d0/d3/d4,-(sp)
	and.l	#$ff,d7
	moveq	#1,d0
	and.b	d5,d0
	move.l	d2,d1
	add.l	d7,d1
	add.l	d0,d1			; binary result, for Z
	moveq	#15,d3
	and.l	d2,d3
	moveq	#15,d4
	and.l	d7,d4
	add.l	d4,d3
	add.l	d0,d3
	cmp.w	#9,d3
	bls.s	da1
	addq.l	#6,d3
	and.w	#15,d3
	add.w	#16,d3
da1:	move.l	d2,d4
	and.w	#$f0,d4
	add.l	d4,d3
	move.l	d7,d4
	and.w	#$f0,d4
	add.l	d4,d3
	move.l	d2,d4
	eor.l	d7,d4
	not.b	d4
	move.l	d2,d0
	eor.l	d3,d0
	and.b	d0,d4
	smi	FV(a6)
	ifeq	CPU_CMOS
	tst.b	d1
	sne	d1
	and.l	#1,d1
	tst.b	d3
	bpl.s	da2
	or.w	#$8000,d1
da2:
	endif
	cmp.w	#$9f,d3
	bls.s	da3
	add.w	#$60,d3
da3:	cmp.w	#$ff,d3
	shi	d5
	move.b	d3,d2
	ifne	CPU_CMOS
	move.l	d2,d1
	subq.l	#1,d6
	endif
	moveq	#0,d7
	movem.l	(sp)+,d0/d3/d4
	rts

; A = A - d7.b - (1 - C) -> d7 = 0; keeps d0
DO_SBD:
	movem.l	d0/d3/d4,-(sp)
	and.l	#$ff,d7
	moveq	#1,d0
	and.b	d5,d0
	subq.l	#1,d0			; 0 or -1
	move.l	d2,d1
	sub.l	d7,d1
	add.l	d0,d1			; binary result
	moveq	#15,d3
	and.l	d2,d3
	moveq	#15,d4
	and.l	d7,d4
	sub.l	d4,d3
	add.l	d0,d3			; low nibble
	move.l	d2,d4
	eor.l	d7,d4
	move.l	d2,d0
	eor.l	d1,d0
	and.b	d0,d4
	smi	FV(a6)
	tst.l	d1
	spl	d5
	ifne	CPU_CMOS
	move.l	d1,d0
	bpl.s	ds1
	sub.w	#$60,d0
ds1:	tst.l	d3
	bpl.s	ds2
	subq.w	#6,d0
ds2:	move.b	d0,d2
	move.l	d2,d1
	subq.l	#1,d6
	else
	tst.l	d3
	bpl.s	ds1
	subq.l	#6,d3
	and.l	#15,d3
	sub.l	#16,d3
ds1:	move.l	d2,d4
	and.w	#$f0,d4
	add.l	d4,d3
	move.l	d7,d4
	and.w	#$f0,d4
	sub.l	d4,d3
	bpl.s	ds2
	sub.w	#$60,d3
ds2:	move.b	d3,d2
	and.l	#$ff,d1
	endif
	moveq	#0,d7
	movem.l	(sp)+,d0/d3/d4
	rts

	ifeq	CPU_CMOS
; ARR: A already ANDed with the operand
DO_ARR:
	add.b	d5,d5
	roxr.b	#1,d2
	move.l	d2,d1
	move.b	d2,d7
	add.b	d7,d7			; bit 6 -> 7
	smi	d5
	add.b	d7,d7			; bit 5 -> 7
	smi	d7
	eor.b	d5,d7
	move.b	d7,FV(a6)
	moveq	#0,d7
	rts

DO_ARD:
	movem.l	d0/d3,-(sp)
	move.l	d2,d3			; before the rotation
	add.b	d5,d5
	roxr.b	#1,d2
	move.l	d2,d1
	move.b	d2,d0
	eor.b	d3,d0
	btst	#6,d0
	sne	FV(a6)
	moveq	#15,d0
	and.l	d3,d0
	moveq	#1,d7
	and.l	d3,d7
	add.l	d7,d0
	cmp.w	#5,d0
	bls.s	ar1
	move.b	d2,d0
	addq.b	#6,d0
	and.b	#$0f,d0
	and.b	#$f0,d2
	or.b	d0,d2
ar1:	move.l	d3,d0
	and.w	#$f0,d0
	moveq	#$10,d7
	and.l	d3,d7
	add.l	d7,d0
	cmp.w	#$50,d0
	shi	d5
	bls.s	ar2
	add.b	#$60,d2
ar2:	moveq	#0,d7
	movem.l	(sp)+,d0/d3
	rts
	endif

;----------------------------------------------------------------------------
; Branches. d7 is clean on entry; TAKEN is shared to save instruction cache
;----------------------------------------------------------------------------
	cnop	0,4
TAKEN:
	move.b	(a2)+,d7
	extb.l	d7
	move.l	a2,d0
	add.l	d7,a2
	ifne	IDLE_SKIP
	cmp.l	IDLE(a6),a2
	beq.w	IDLEHIT
idb:
	endif
	move.l	a2,d7
	eor.l	d0,d7
	moveq	#0,d0
	move.b	(a2)+,d0
	and.w	#$ff00,d7		; other page?
	bne.s	tk2
	move.l	(a3,d0.l*4),a0
	moveq	#0,d7
	ifne	ATARI800
	subq.l	#3,d6
	ble.w	EVENTBR
	jmp	(a0)
	else
	DONE	3
	endif
tk2:	move.l	(a3,d0.l*4),a0
	moveq	#0,d7
	DONE	4

NOTTAKEN macro
	move.b	1(a2),d0
	addq.l	#2,a2
	move.l	(a3,d0.l*4),a0
	DONE	2
	endm

	cnop	0,4
op_d0:	tst.b	d1			; BNE
	bne.w	TAKEN
	NOTTAKEN
	cnop	0,4
op_f0:	tst.b	d1			; BEQ
	beq.w	TAKEN
	NOTTAKEN
	cnop	0,4
op_90:	tst.b	d5			; BCC
	beq.w	TAKEN
	NOTTAKEN
	cnop	0,4
op_b0:	tst.b	d5			; BCS
	bne.w	TAKEN
	NOTTAKEN
	cnop	0,4
op_10:	move.w	#$8080,d7		; BPL
	and.w	d1,d7
	beq.w	tk0
	moveq	#0,d7
	NOTTAKEN
	cnop	0,4
op_30:	move.w	#$8080,d7		; BMI
	and.w	d1,d7
	bne.w	tk0
	NOTTAKEN
	cnop	0,4
op_50:	tst.b	FV(a6)			; BVC
	beq.w	TAKEN
	NOTTAKEN
	cnop	0,4
op_70:	tst.b	FV(a6)			; BVS
	bne.w	TAKEN
	NOTTAKEN
tk0:	moveq	#0,d7
	bra.w	TAKEN

;----------------------------------------------------------------------------
; Load, store, arithmetic
;----------------------------------------------------------------------------
	cnop	0,4
op_a9:	R_IMM	LDA,2
	cnop	0,4
op_a5:	R_ZP	LDA,3
	cnop	0,4
op_b5:	R_ZPI	LDA,d3,4
	cnop	0,4
op_ad:	R_ABS	LDA,4
	cnop	0,4
op_bd:	R_ABI	LDA,d3,4
	cnop	0,4
op_b9:	R_ABI	LDA,d4,4
	cnop	0,4
op_a1:	R_INX	LDA,6
	cnop	0,4
op_b1:	R_INY	LDA,5
	cnop	0,4
op_a2:	R_IMM	LDX,2
	cnop	0,4
op_a6:	R_ZP	LDX,3
	cnop	0,4
op_b6:	R_ZPI	LDX,d4,4
	cnop	0,4
op_ae:	R_ABS	LDX,4
	cnop	0,4
op_be:	R_ABI	LDX,d4,4
	cnop	0,4
op_a0:	R_IMM	LDY,2
	cnop	0,4
op_a4:	R_ZP	LDY,3
	cnop	0,4
op_b4:	R_ZPI	LDY,d3,4
	cnop	0,4
op_ac:	R_ABS	LDY,4
	cnop	0,4
op_bc:	R_ABI	LDY,d3,4

	cnop	0,4
op_85:	W_ZP	d2,3
	cnop	0,4
op_95:	W_ZPI	d2,d3,4
	cnop	0,4
op_8d:	W_ABS	d2,4
	cnop	0,4
op_9d:	W_ABI	d2,d3,5
	cnop	0,4
op_99:	W_ABI	d2,d4,5
	cnop	0,4
op_81:	W_INX	d2,6
	cnop	0,4
op_91:	W_INY	d2,6
	cnop	0,4
op_86:	W_ZP	d3,3
	cnop	0,4
op_96:	W_ZPI	d3,d4,4
	cnop	0,4
op_8e:	W_ABS	d3,4
	cnop	0,4
op_84:	W_ZP	d4,3
	cnop	0,4
op_94:	W_ZPI	d4,d3,4
	cnop	0,4
op_8c:	W_ABS	d4,4

ALU	macro				; op, then the 8 labels
	cnop	0,4
\2:	R_IMM	\1,2
	cnop	0,4
\3:	R_ZP	\1,3
	cnop	0,4
\4:	R_ZPI	\1,d3,4
	cnop	0,4
\5:	R_ABS	\1,4
	cnop	0,4
\6:	R_ABI	\1,d3,4
	cnop	0,4
\7:	R_ABI	\1,d4,4
	cnop	0,4
\8:	R_INX	\1,6
	cnop	0,4
\9:	R_INY	\1,5
	endm

	ALU	ORA,op_09,op_05,op_15,op_0d,op_1d,op_19,op_01,op_11
	ALU	AND,op_29,op_25,op_35,op_2d,op_3d,op_39,op_21,op_31
	ALU	EOR,op_49,op_45,op_55,op_4d,op_5d,op_59,op_41,op_51
	ALU	ADC,op_69,op_65,op_75,op_6d,op_7d,op_79,op_61,op_71
	ALU	CMP,op_c9,op_c5,op_d5,op_cd,op_dd,op_d9,op_c1,op_d1
	ALU	SBC,op_e9,op_e5,op_f5,op_ed,op_fd,op_f9,op_e1,op_f1
	ALU	ADD,opd_69,opd_65,opd_75,opd_6d,opd_7d,opd_79,opd_61,opd_71
	ALU	SBD,opd_e9,opd_e5,opd_f5,opd_ed,opd_fd,opd_f9,opd_e1,opd_f1

	cnop	0,4
op_e0:	R_IMM	CPX,2
	cnop	0,4
op_e4:	R_ZP	CPX,3
	cnop	0,4
op_ec:	R_ABS	CPX,4
	cnop	0,4
op_c0:	R_IMM	CPY,2
	cnop	0,4
op_c4:	R_ZP	CPY,3
	cnop	0,4
op_cc:	R_ABS	CPY,4
	cnop	0,4
op_24:	R_ZP	BIT,3
	cnop	0,4
op_2c:	R_ABS	BIT,4

;----------------------------------------------------------------------------
; Read-modify-write
;----------------------------------------------------------------------------
MODG	macro				; op, zp, zp,x, abs, abs,x
	cnop	0,4
\2:	M_ZP	\1,5
	cnop	0,4
\3:	M_ZPX	\1,6
	cnop	0,4
\4:	M_ABS	\1,6
	cnop	0,4
	ifne	CPU_CMOS
\5:	M_ABXP	\1,6
	else
\5:	M_ABI	\1,d3,7
	endif
	endm

	MODG	ASL,op_06,op_16,op_0e,op_1e
	MODG	ROL,op_26,op_36,op_2e,op_3e
	MODG	LSR,op_46,op_56,op_4e,op_5e
	MODG	ROR,op_66,op_76,op_6e,op_7e

INCG	macro
	cnop	0,4
\2:	M_ZP	\1,5
	cnop	0,4
\3:	M_ZPX	\1,6
	cnop	0,4
\4:	M_ABS	\1,6
	cnop	0,4
\5:	M_ABI	\1,d3,7
	endm

	INCG	DEC,op_c6,op_d6,op_ce,op_de
	INCG	INC,op_e6,op_f6,op_ee,op_fe

;----------------------------------------------------------------------------
; Registers and flags. No memory operand: the next opcode is fetched first
;----------------------------------------------------------------------------
TRANS	macro				; from,to
	move.b	(a2)+,d0
	move.l	\1,\2
	move.l	\1,d1
	move.l	(a3,d0.l*4),a0
	DONE	2
	endm
STEP	macro				; instruction,register
	move.b	(a2)+,d0
	\1.b	#1,\2
	move.l	\2,d1
	move.l	(a3,d0.l*4),a0
	DONE	2
	endm

	cnop	0,4
op_aa:	TRANS	d2,d3			; TAX
	cnop	0,4
op_8a:	TRANS	d3,d2			; TXA
	cnop	0,4
op_a8:	TRANS	d2,d4			; TAY
	cnop	0,4
op_98:	TRANS	d4,d2			; TYA
	cnop	0,4
op_e8:	STEP	addq,d3			; INX
	cnop	0,4
op_c8:	STEP	addq,d4			; INY
	cnop	0,4
op_ca:	STEP	subq,d3			; DEX
	cnop	0,4
op_88:	STEP	subq,d4			; DEY

	cnop	0,4
op_9a:	move.b	d3,RS+3(a6)		; TXS
	NEXT	2
	cnop	0,4
op_ba:	move.b	RS+3(a6),d3		; TSX
	move.l	d3,d1
	NEXT	2

	cnop	0,4
op_0a:	move.b	(a2)+,d0		; ASL A
	add.b	d2,d2
	scs	d5
	move.l	(a3,d0.l*4),a0
	move.l	d2,d1
	DONE	2
	cnop	0,4
op_4a:	move.b	(a2)+,d0		; LSR A
	lsr.b	#1,d2
	scs	d5
	move.l	(a3,d0.l*4),a0
	move.l	d2,d1
	DONE	2
	cnop	0,4
op_2a:	move.b	(a2)+,d0		; ROL A
	add.b	d5,d5
	addx.b	d2,d2
	scs	d5
	move.l	(a3,d0.l*4),a0
	move.l	d2,d1
	DONE	2
	cnop	0,4
op_6a:	move.b	(a2)+,d0		; ROR A
	add.b	d5,d5
	roxr.b	#1,d2
	scs	d5
	move.l	(a3,d0.l*4),a0
	move.l	d2,d1
	DONE	2

	cnop	0,4
op_18:	moveq	#0,d5			; CLC
	NEXT	2
	cnop	0,4
op_38:	moveq	#-1,d5			; SEC
	NEXT	2
	cnop	0,4
op_b8:	clr.b	FV(a6)			; CLV
	NEXT	2
	cnop	0,4
op_ea:	NEXT	2			; NOP
	cnop	0,4
op_d8:	and.b	#$f7,RP(a6)		; CLD
	lea	OPTAB,a3
	NEXT	2
	cnop	0,4
op_f8:	or.b	#$08,RP(a6)		; SED
	lea	OPTABD,a3
	NEXT	2
	cnop	0,4
op_78:	or.b	#$04,RP(a6)		; SEI
	NEXT	2
	cnop	0,4
op_58:	and.b	#$fb,RP(a6)		; CLI
	subq.l	#2,d6

; I may have been cleared with an IRQ waiting: it is taken after one more
; instruction. The cycles left are set aside so that the next one ends in
; EVENT. Cycles are already counted.
IDELAY:
	moveq	#0,d0
	moveq	#0,d7
	move.b	(a2)+,d0
	move.l	(a3,d0.l*4),a0
	tst.l	d6
	ble.w	EVENT
	tst.b	IRQ(a6)
	beq.s	id1
	btst	#2,RP(a6)
	bne.s	id1
	ifne	ATARI800
	bra.w	EVENT			; taken at once, as cpu.c does
	else
	move.l	d6,DEFER(a6)
	moveq	#0,d6
	endif
id1:	jmp	(a0)

;----------------------------------------------------------------------------
; Stack and jumps
;----------------------------------------------------------------------------
PUSHR	macro				; register
	move.l	RS(a6),d7
	move.b	\1,(a5,d7.l)
	subq.b	#1,d7
	move.b	d7,RS+3(a6)
	moveq	#0,d7
	NEXT	3
	endm
PULLR	macro				; register
	move.l	RS(a6),d7
	addq.b	#1,d7
	move.b	(a2)+,d0
	move.b	(a5,d7.l),\1
	move.b	d7,RS+3(a6)
	move.l	(a3,d0.l*4),a0
	move.l	\1,d1
	moveq	#0,d7
	DONE	4
	endm

	cnop	0,4
op_48:	PUSHR	d2			; PHA
	cnop	0,4
op_68:	PULLR	d2			; PLA

	cnop	0,4
op_08:	bsr.w	GETP			; PHP
	move.l	RS(a6),d7
	move.b	d0,(a5,d7.l)
	subq.b	#1,d7
	move.b	d7,RS+3(a6)
	moveq	#0,d7
	NEXT	3
	cnop	0,4
op_28:	move.l	RS(a6),d7		; PLP
	addq.b	#1,d7
	move.b	(a5,d7.l),d0
	move.b	d7,RS+3(a6)
	bsr.w	SETP
	subq.l	#4,d6
	bra.w	IDELAY

	cnop	0,4
op_20:	move.w	(a2),d7			; JSR
	move.l	a2,d0
	ror.w	#8,d7
	sub.l	a5,d0
	addq.l	#1,d0
	move.l	RS(a6),a1
	ror.w	#8,d0
	subq.b	#2,RS+3(a6)
	bcs.s	js2
	lea	(a5,d7.l),a2
	move.w	d0,-1(a5,a1.l)
js1:	moveq	#0,d7
	moveq	#0,d0
	NEXT	6
js2:	lea	(a5,d7.l),a2		; the stack pointer wraps
	move.l	a1,d7
	move.b	d0,(a5,d7.l)
	subq.b	#1,d7
	ror.w	#8,d0
	move.b	d0,(a5,d7.l)
	bra.s	js1

	cnop	0,4
op_60:	move.l	RS(a6),a1		; RTS
	addq.b	#2,RS+3(a6)
	bcs.s	rt2
	move.w	1(a5,a1.l),d7
rt1:	ror.w	#8,d7
	lea	1(a5,d7.l),a2
	moveq	#0,d7
	NEXT	6
rt2:	bsr.s	POPW
	bra.s	rt1

; a1 = $100 + S -> d7.w = two bytes above it, byte swapped, S wrapping
POPW:
	move.l	a1,d7
	addq.b	#1,d7
	move.b	(a5,d7.l),d0
	addq.b	#1,d7
	move.b	(a5,d7.l),d7
	lsl.w	#8,d0
	move.b	d7,d0
	moveq	#0,d7
	move.w	d0,d7
	moveq	#0,d0
	rts

	cnop	0,4
op_40:	move.l	RS(a6),d7		; RTI
	addq.b	#1,d7
	move.b	(a5,d7.l),d0
	move.l	d7,a1
	addq.b	#2,d7
	move.b	d7,RS+3(a6)
	bsr.w	SETP
	bsr.s	POPW
	ror.w	#8,d7
	lea	(a5,d7.l),a2
	subq.l	#6,d6
	moveq	#0,d7
	moveq	#0,d0
	move.b	(a2)+,d0
	move.l	(a3,d0.l*4),a0
	tst.l	d6
	ble.w	EVENT
	tst.b	IRQ(a6)
	bne.w	EVENT			; no delay after RTI
	jmp	(a0)

	cnop	0,4
op_4c:	move.w	(a2),d7			; JMP abs
	ror.w	#8,d7
	lea	(a5,d7.l),a2
	moveq	#0,d7
	NEXT	3

op_00	equ	OPBRK

	ifeq	CPU_CMOS
;----------------------------------------------------------------------------
; NMOS only
;----------------------------------------------------------------------------
	cnop	0,4
op_6c:	move.w	(a2),d7			; JMP (abs), with the page wrap bug
	ror.w	#8,d7
	move.b	(a5,d7.l),d0
	addq.b	#1,d7
	lsl.w	#8,d0
	move.b	(a5,d7.l),d0
	ror.w	#8,d0
	lea	(a5,d0.l),a2
	moveq	#0,d0
	moveq	#0,d7
	NEXT	5

UNDG	macro				; op, zp, zpx, abs, absx, absy, indx, indy
\2:	M_ZP	\1,5
\3:	M_ZPX	\1,6
\4:	M_ABS	\1,6
\5:	M_ABI	\1,d3,7
\6:	M_ABI	\1,d4,7
\7:	M_INX	\1,8
\8:	M_INY	\1,8
	endm

	UNDG	SLO,op_07,op_17,op_0f,op_1f,op_1b,op_03,op_13
	UNDG	RLA,op_27,op_37,op_2f,op_3f,op_3b,op_23,op_33
	UNDG	SRE,op_47,op_57,op_4f,op_5f,op_5b,op_43,op_53
	UNDG	RRA,op_67,op_77,op_6f,op_7f,op_7b,op_63,op_73
	UNDG	DCP,op_c7,op_d7,op_cf,op_df,op_db,op_c3,op_d3
	UNDG	ISC,op_e7,op_f7,op_ef,op_ff,op_fb,op_e3,op_f3
	UNDG	RRD,opd_67,opd_77,opd_6f,opd_7f,opd_7b,opd_63,opd_73
	UNDG	ISD,opd_e7,opd_f7,opd_ef,opd_ff,opd_fb,opd_e3,opd_f3

op_a7:	R_ZP	LAX,3
op_b7:	R_ZPI	LAX,d4,4
op_af:	R_ABS	LAX,4
op_bf:	R_ABI	LAX,d4,4
op_a3:	R_INX	LAX,6
op_b3:	R_INY	LAX,5
op_bb:	R_ABI	LAS,d4,4
op_0b:	R_IMM	ANC,2
op_2b	equ	op_0b
op_4b:	R_IMM	ALR,2
op_6b:	R_IMM	ARR,2
opd_6b:	R_IMM	ARD,2
	ifne	ATARI800
op_8b:	move.b	(a2)+,d7		; ANE, as in cpu.c
	and.b	d3,d2
	move.l	d2,d1
	and.b	d7,d1
	or.b	#$ef,d7
	and.b	d7,d2
	NEXT	2
	else
op_8b:	R_IMM	ANE,2
	endif
op_ab:	R_IMM	LXA,2
op_cb:	R_IMM	SBX,2
op_eb	equ	op_e9
opd_eb	equ	opd_e9

op_87:	bsr.w	AXA1			; SAX zp
	move.b	(a2)+,d7
	move.l	a1,d0
	move.b	d0,(a5,d7.l)
	NEXT	3
op_97:	bsr.w	AXA1			; SAX zp,Y
	move.b	(a2)+,d7
	add.b	d4,d7
	move.l	a1,d0
	move.b	d0,(a5,d7.l)
	NEXT	4
op_8f:	bsr.w	AXA1			; SAX abs
	EA_ABS
	moveq	#4,d0
	bra.w	PUTA1
op_83:	bsr.w	AXA1			; SAX (zp,X)
	move.b	(a2)+,d7
	add.b	d3,d7
	ZPPTR
	ror.w	#8,d7
	moveq	#6,d0
	bra.w	PUTA1

AXA1:	move.l	d2,d0			; a1 = A & X
	and.l	d3,d0
	move.l	d0,a1
	rts

; Store a1 at d7, d0 = cycles, and go on
PUTA1:
	ifne	MEM_MODE
	WRCHK	pa1
	endif
	sub.l	d0,d6
	move.l	a1,d0
	move.b	d0,(a5,d7.l)
	bra.w	SLOWNEXT
	ifne	MEM_MODE
pa1:	bsr.w	HWWRITE
	bra.w	SLOWNEXT
	endif

; SHA/SHX/SHY/TAS: value ANDed with the high byte + 1; when the index
; crosses a page the value also replaces the high address byte.
; d7 = base, d0 = value before the AND, a1 = index, a0 = cycles
SHXX:
	move.l	d1,-(sp)
	move.l	d7,d1
	lsr.w	#8,d1
	addq.b	#1,d1
	and.b	d1,d0
	move.l	a1,d1
	add.b	d1,d7
	bcc.s	sx1
	ror.w	#8,d7
	move.b	d0,d7
	ror.w	#8,d7
sx1:	move.l	(sp)+,d1
	move.l	d0,a1
	move.l	a0,d0
	bra.w	PUTA1

op_9f:	EA_ABS				; SHA abs,Y
	move.l	d2,d0
	and.l	d3,d0
sh5y:	move.l	d4,a1
	move.w	#5,a0
	bra.w	SHXX
op_9e:	EA_ABS				; SHX abs,Y
	move.l	d3,d0
	bra.s	sh5y
op_9b:	EA_ABS				; TAS abs,Y
	move.l	d2,d0
	and.l	d3,d0
	move.b	d0,RS+3(a6)
	bra.s	sh5y
op_9c:	EA_ABS				; SHY abs,X
	move.l	d4,d0
	move.l	d3,a1
	move.w	#5,a0
	bra.w	SHXX
op_93:	move.b	(a2)+,d7		; SHA (zp),Y
	ZPPTR
	ror.w	#8,d7
	move.l	d2,d0
	and.l	d3,d0
	move.l	d4,a1
	move.w	#6,a0
	bra.w	SHXX

op_1a:	NEXT	2			; NOP
op_3a	equ	op_1a
op_5a	equ	op_1a
op_7a	equ	op_1a
op_da	equ	op_1a
op_fa	equ	op_1a
op_80:	addq.l	#1,a2			; NOP #
	NEXT	2
op_82	equ	op_80
op_89	equ	op_80
op_c2	equ	op_80
op_e2	equ	op_80
op_04:	addq.l	#1,a2			; NOP zp
	NEXT	3
op_44	equ	op_04
op_64	equ	op_04
op_14:	addq.l	#1,a2			; NOP zp,X
	NEXT	4
op_34	equ	op_14
op_54	equ	op_14
op_74	equ	op_14
op_d4	equ	op_14
op_f4	equ	op_14
	ifne	ATARI800
op_0c:	addq.l	#2,a2			; NOP abs: no read, as in cpu.c
	NEXT	4
op_1c:	move.b	(a2),d7			; NOP abs,X
	addq.l	#2,a2
	add.b	d3,d7
	bcc.s	no1
	subq.l	#1,d6
no1:	NEXT	4
	else
op_0c:	R_ABS	NOP,4
op_1c:	R_ABI	NOP,d3,4
	endif
op_3c	equ	op_1c
op_5c	equ	op_1c
op_7c	equ	op_1c
op_dc	equ	op_1c
op_fc	equ	op_1c

	ifeq	ATARI800
op_02:	subq.l	#1,a2			; JAM
	move.b	#1,HALT(a6)
	moveq	#0,d6
	clr.l	DEFER(a6)
	bra.w	EXIT
	else
op_02:	subq.l	#1,a2			; CIM: stop the emulator
	subq.l	#2,d6
	bsr.w	SAVEREGS
	move.b	#1,_CPU_cim_encountered
	pea	1.w
	jsr	_Atari800_Exit
	addq.l	#4,sp
	tst.l	d0
	bne.s	jam1
	clr.l	-(sp)
	jsr	_exit
jam1:	bsr.w	LOADREGS
	bra.w	SLOWNEXT
	endif
op_12	equ	op_02
op_22	equ	op_02
op_32	equ	op_02
op_42	equ	op_02
op_52	equ	op_02
op_62	equ	op_02
op_72	equ	op_02
op_92	equ	op_02
op_b2	equ	op_02
	ifeq	ATARI800
op_d2	equ	op_02
op_f2	equ	op_02
	endif

	ifne	ATARI800
;----------------------------------------------------------------------------
; Atari800: patched OS routines, POKEY IRQ, busy-wait loops
;----------------------------------------------------------------------------
; Registers to and from the emulator's variables around a call to C
SAVEREGS:
	bsr.w	GETP
	move.b	d0,RP(a6)
	add.l	DEFER(a6),d6
	clr.l	DEFER(a6)
	move.l	_ANTIC_xpos_limit,d0
	sub.l	d6,d0
	move.l	d0,_ANTIC_xpos
	move.l	a2,d0
	sub.l	a5,d0
	move.w	d0,RPC(a6)
	move.b	d2,RA(a6)
	move.b	d3,RX(a6)
	move.b	d4,RY(a6)
	rts

LOADREGS:
	move.l	_MEMORY_mem,a5
	moveq	#0,d0
	move.w	RPC(a6),d0
	lea	(a5,d0.l),a2
	moveq	#0,d2
	moveq	#0,d3
	moveq	#0,d4
	move.b	RA(a6),d2
	move.b	RX(a6),d3
	move.b	RY(a6),d4
	moveq	#0,d0
	move.b	RP(a6),d0
	bsr.w	SETP
	move.l	_ANTIC_xpos_limit,d6
	sub.l	_ANTIC_xpos,d6
	moveq	#0,d7
	moveq	#0,d0
	rts

op_f2:	bsr.s	RUNESC			; ESC #
	bra.w	SLOWNEXT
op_d2:	bsr.s	RUNESC			; ESCRTS #
	bsr.s	PULLPC
	bra.w	SLOWNEXT

RUNESC:
	moveq	#0,d7
	move.b	(a2)+,d7
	move.l	d7,a0
	subq.l	#2,d6
	move.l	a0,-(sp)
	bsr.w	SAVEREGS
	jsr	_ESC_Run
	addq.l	#4,sp
	bsr.w	LOADREGS
; The patched routines may ask for a call at the next RTS. Only then does RTS
; look at it: its table entries are changed.
	lea	op_60,a0
	tst.l	_CPU_rts_handler
	beq.s	re1
	lea	RTSH,a0
re1:	move.l	a0,OPTAB+$60*4
	move.l	a0,OPTABD+$60*4
	rts

PULLPC:
	move.l	RS(a6),a1
	addq.b	#2,RS+3(a6)
	bsr.w	POPW
	ror.w	#8,d7
	lea	1(a5,d7.l),a2
	moveq	#0,d7
	rts

RTSH:	subq.l	#6,d6
	bsr.s	PULLPC
	bsr.w	SAVEREGS
	move.l	_CPU_rts_handler,a0
	jsr	(a0)
	clr.l	_CPU_rts_handler
	bsr.w	LOADREGS
	bsr.s	re2
	bra.w	SLOWNEXT
re2:	lea	op_60,a0
	bra.s	re1

; A POKEY timer IRQ is due in this scan line, at ANTIC cycle
; POKEY_irq_at_xpos. The 6502 polls the line on the penultimate cycle, so it
; is taken at the first opcode boundary two or more cycles later. Until then
; the rest of the cycles is set aside and the core runs up to that point.
; d6 = cycles left, DEFER = 0
POKEYIRQ:
	move.l	_POKEY_irq_at_xpos,d0
	move.l	d0,d7
	cmp.l	#-999,_ANTIC_cur_screen_pos	; ANTIC_NOT_DRAWING
	beq.s	pk2
	move.l	_ANTIC_antic2cpu_ptr,a0	; ANTIC cycle -> CPU cycle
	move.l	(a0,d0.l*4),d7
	move.l	_ANTIC_cpu2antic_ptr,a0
	lea	(a0,d7.l*4),a0
pk1:	cmp.l	(a0)+,d0
	ble.s	pk2
	addq.l	#1,d7
	bra.s	pk1
pk2:	addq.l	#2,d7
	move.l	_ANTIC_xpos_limit,d0
	sub.l	d6,d0
	sub.l	d0,d7			; cycles until then
	ble.s	pk3
	cmp.l	d6,d7
	bge.s	pk4
	move.l	d6,d0
	sub.l	d7,d0
	move.l	d0,DEFER(a6)
	move.l	d7,d6
	bra.s	pk4
pk3:	move.b	#1,IRQ(a6)
	clr.b	_POKEY_irq_pending_mask
pk4:	moveq	#0,d7
	moveq	#0,d0
	bra.w	ev3

	ifne	IDLE_SKIP
; Busy-wait loops such as  LDA #3 / CMP $335B / BEQ *-5  read only RAM or ROM
; and change nothing. Inside one CPU_GO() call only the 6502 changes memory,
; so once two rounds in a row take the same cycles all the following ones are
; equal. As many whole rounds as fit are skipped by taking off their cycles;
; the loop is left at exactly the same cycle as without this.
;
; IDLESCAN: is the 6502 inside such a loop? Looks from the PC to the branch,
; then from the branch target to the branch. a0 = IDLELEN
IDLESCAN:
	cmp.l	#24,d6
	blt.w	idx
	move.l	d1,-(sp)
	move.l	a2,a1
	moveq	#5,d1
is1:	moveq	#0,d0
	move.b	(a1),d0
	move.b	(a0,d0.l),d7
	beq.s	isno
	bmi.s	is2
	add.l	d7,a1
	dbf	d1,is1
	bra.s	isno
is2:	move.b	1(a1),d7		; the branch
	extb.l	d7
	bpl.s	isno
	addq.l	#2,a1			; a1 = end of the branch
	move.l	a1,d1
	add.l	d7,d1			; d1 = its target
	cmp.l	a2,d1
	bhi.s	isno
	move.l	a2,-(sp)
	move.l	d1,a2
	subq.l	#2,a1
is3:	cmp.l	a1,a2
	bhs.s	is5
	moveq	#0,d7
	moveq	#0,d0
	move.b	(a2),d0
	move.b	(a0,d0.l),d7
	ble.s	is6
	cmp.b	#3,d7
	bne.s	is4
	move.b	2(a2),d0		; absolute operand: not I/O
	lsl.w	#8,d0
	move.b	1(a2),d0
	cmp.b	#2,(a4,d0.l)
	beq.s	is6
is4:	add.l	d7,a2
	bra.s	is3
is5:	bne.s	is6			; must end exactly at the branch
	addq.l	#2,a1
	move.l	d1,IDLE(a6)
	move.l	a1,IDLEBR(a6)
	clr.l	IDLECD(a6)
	clr.l	IDLEDL(a6)
is6:	move.l	(sp)+,a2
isno:	move.l	(sp)+,d1
	moveq	#0,d7
	bra.w	idx

; The branch of the loop was taken. d0 = end of the branch, a2 = target
IDLEHIT:
	cmp.l	IDLEBR(a6),d0
	bne.w	idb
	move.l	IDLECD(a6),d7
	move.l	d6,IDLECD(a6)
	sub.l	d6,d7			; cycles of the last round
	ble.w	idb
	cmp.l	IDLEDL(a6),d7
	beq.s	ih1
	move.l	d7,IDLEDL(a6)
	bra.w	idb
ih1:	move.l	d0,a0
	move.l	d7,IDLED(a6)
	bsr.s	IDLESKIP
	move.l	d6,IDLECD(a6)
	move.l	a0,d0
	bra.w	idb

; Take whole rounds of d7 cycles off d6, leaving 1 to d7
IDLESKIP:
	move.l	d6,d0
	add.l	d6,_CPU_idle_cycles_skipped
	subq.l	#1,d0
	divu.w	d7,d0
	clr.w	d0
	swap	d0
	addq.l	#1,d0
	move.l	d0,d6
	sub.l	d0,_CPU_idle_cycles_skipped
	rts

; The cycles ran out while waiting in a loop, with less than a round to go
; after the last skip. If we are still in it (no NMI, no reset) nothing has
; changed: it is at the same point of the same round, so skip at once.
IDLEAGAIN:
	move.l	IDLED(a6),d7
	cmp.l	IDLE(a6),a2
	blo.s	ia1
	cmp.l	IDLEBR(a6),a2
	bhs.s	ia1
	bsr.s	IDLESKIP
	clr.l	IDLECD(a6)
	clr.l	IDLEDL(a6)
	moveq	#0,d7
	bra.w	idx
ia1:	clr.l	IDLED(a6)
	moveq	#0,d7
	bra.w	GO

; Lengths of the opcodes allowed in the loop, -1 = branch, 0 = any other
IDLELEN:
	dc.b	0,0,0,0,0,0,0,0,0,2,0,0,0,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	0,0,0,0,2,0,0,0,0,2,0,0,3,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	2,0,2,0,2,2,2,0,0,2,0,0,3,3,3,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	2,0,0,0,2,2,0,0,0,2,0,0,3,3,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	dc.b	2,0,0,0,2,0,0,0,0,0,0,0,3,0,0,0
	dc.b	-1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
	endif

	section	data,data
	cnop	0,4
ctx:	dc.l	0,0,0,0,0,0
	dc.b	0,0,1			; $00000100 + S
_CPU_regS:	dc.b	0
_CPU_regPC:	dc.w	0
_CPU_regP:	dc.b	0
	dc.b	0
_CPU_IRQ:	dc.b	0
	dc.b	0,0,0
	dc.l	0
	dc.b	0,0,0
_CPU_regA:	dc.b	0
	dc.b	0,0,0
_CPU_regX:	dc.b	0
	dc.b	0,0,0
_CPU_regY:	dc.b	0
	dc.l	0,OPTAB
	dc.l	0,0,0,0,0
_CPU_idle_cycles_skipped:
	dc.l	0

; I/O handlers by page (the same as in MEMORY_HwGetByte/PutByte)
RDTAB:
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte
	dc.l	_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte
	dc.l	_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte
	dc.l	_GTIA_GetByte,_GTIA_GetByte,_GTIA_GetByte,_MEMORY_HwGetByte
	dc.l	_GTIA_GetByte,_MEMORY_HwGetByte,_POKEY_GetByte,_PIA_GetByte
	dc.l	_ANTIC_GetByte,_CARTRIDGE_GetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_POKEY_GetByte,_POKEY_GetByte,_POKEY_GetByte,_POKEY_GetByte
	dc.l	_POKEY_GetByte,_POKEY_GetByte,_POKEY_GetByte,_POKEY_GetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
	dc.l	_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte,_MEMORY_HwGetByte
WRTAB:
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte
	dc.l	_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte
	dc.l	_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte
	dc.l	_GTIA_PutByte,_GTIA_PutByte,_GTIA_PutByte,_MEMORY_HwPutByte
	dc.l	_GTIA_PutByte,_MEMORY_HwPutByte,_POKEY_PutByte,_PIA_PutByte
	dc.l	_ANTIC_PutByte,_CARTRIDGE_PutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_POKEY_PutByte,_POKEY_PutByte,_POKEY_PutByte,_POKEY_PutByte
	dc.l	_POKEY_PutByte,_POKEY_PutByte,_POKEY_PutByte,_POKEY_PutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	dc.l	_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte,_MEMORY_HwPutByte
	section	code,code
	endif

	else
;----------------------------------------------------------------------------
; 65C02 only
;----------------------------------------------------------------------------
	cnop	0,4
op_80	equ	TAKEN			; BRA

op_6c:	move.w	(a2),d7			; JMP (abs)
	ror.w	#8,d7
jpi:	move.w	(a5,d7.l),d7
	ror.w	#8,d7
	lea	(a5,d7.l),a2
	moveq	#0,d7
	moveq	#0,d0
	NEXT	6
op_7c:	move.w	(a2),d7			; JMP (abs,X)
	ror.w	#8,d7
	add.w	d3,d7
	bra.s	jpi

	cnop	0,4
op_b2:	R_INZ	LDA,5
	cnop	0,4
op_12:	R_INZ	ORA,5
	cnop	0,4
op_32:	R_INZ	AND,5
	cnop	0,4
op_52:	R_INZ	EOR,5
	cnop	0,4
op_72:	R_INZ	ADC,5
	cnop	0,4
op_d2:	R_INZ	CMP,5
	cnop	0,4
op_f2:	R_INZ	SBC,5
opd_72:	R_INZ	ADD,5
opd_f2:	R_INZ	SBD,5
	cnop	0,4
op_92:	W_INZ	d2,5

	cnop	0,4
op_89:	R_IMM	BIM,2
	cnop	0,4
op_34:	R_ZPI	BIT,d3,4
	cnop	0,4
op_3c:	R_ABI	BIT,d3,4

; STZ
	cnop	0,4
op_64:	move.b	(a2)+,d7
	clr.b	(a5,d7.l)
	NEXT	3
	cnop	0,4
op_74:	move.b	(a2)+,d7
	add.b	d3,d7
	clr.b	(a5,d7.l)
	NEXT	4
	cnop	0,4
op_9c:	EA_ABS
	moveq	#0,d0
	W_TAIL	d0,4,stz1
	cnop	0,4
op_9e:	EA_ABINC d3
	moveq	#0,d0
	W_TAIL	d0,5,stz2

	cnop	0,4
op_1a:	STEP	addq,d2			; INC A
	cnop	0,4
op_3a:	STEP	subq,d2			; DEC A
	cnop	0,4
op_da:	PUSHR	d3			; PHX
	cnop	0,4
op_5a:	PUSHR	d4			; PHY
	cnop	0,4
op_fa:	PULLR	d3			; PLX
	cnop	0,4
op_7a:	PULLR	d4			; PLY
	cnop	0,4
op_04:	M_ZP	TSB,5
	cnop	0,4
op_0c:	M_ABS	TSB,6
	cnop	0,4
op_14:	M_ZP	TRB,5
	cnop	0,4
op_1c:	M_ABS	TRB,6

RMBX	macro				; bit
	move.b	(a2)+,d7
	bclr	#\1,(a5,d7.l)
	NEXT	5
	endm
SMBX	macro
	move.b	(a2)+,d7
	bset	#\1,(a5,d7.l)
	NEXT	5
	endm
BBRX	macro
	move.b	(a2)+,d7
	btst	#\1,(a5,d7.l)
	beq.w	BBTAKEN
	addq.l	#1,a2
	NEXT	5
	endm
BBSX	macro
	move.b	(a2)+,d7
	btst	#\1,(a5,d7.l)
	bne.w	BBTAKEN
	addq.l	#1,a2
	NEXT	5
	endm

BBTAKEN:
	moveq	#0,d7
	subq.l	#3,d6
	bra.w	TAKEN

op_07:	RMBX	0
op_17:	RMBX	1
op_27:	RMBX	2
op_37:	RMBX	3
op_47:	RMBX	4
op_57:	RMBX	5
op_67:	RMBX	6
op_77:	RMBX	7
op_87:	SMBX	0
op_97:	SMBX	1
op_a7:	SMBX	2
op_b7:	SMBX	3
op_c7:	SMBX	4
op_d7:	SMBX	5
op_e7:	SMBX	6
op_f7:	SMBX	7
op_0f:	BBRX	0
op_1f:	BBRX	1
op_2f:	BBRX	2
op_3f:	BBRX	3
op_4f:	BBRX	4
op_5f:	BBRX	5
op_6f:	BBRX	6
op_7f:	BBRX	7
op_8f:	BBSX	0
op_9f:	BBSX	1
op_af:	BBSX	2
op_bf:	BBSX	3
op_cf:	BBSX	4
op_df:	BBSX	5
op_ef:	BBSX	6
op_ff:	BBSX	7

op_n1:	NEXT	1			; one byte, one cycle
op_02:	addq.l	#1,a2			; two bytes
	NEXT	2
op_22	equ	op_02
op_42	equ	op_02
op_62	equ	op_02
op_82	equ	op_02
op_c2	equ	op_02
op_e2	equ	op_02
op_44:	addq.l	#1,a2
	NEXT	3
op_54:	addq.l	#1,a2
	NEXT	4
op_d4	equ	op_54
op_f4	equ	op_54
op_5c:	addq.l	#2,a2
	NEXT	8
op_dc:	addq.l	#2,a2
	NEXT	4
op_fc	equ	op_dc
	endif

;----------------------------------------------------------------------------
; Opcode tables: binary mode, decimal mode
;----------------------------------------------------------------------------
	section	data,data
	cnop	0,16

	ifeq	CPU_CMOS
OPTAB:
	dc.l	op_00,op_01,op_02,op_03
	dc.l	op_04,op_05,op_06,op_07
	dc.l	op_08,op_09,op_0a,op_0b
	dc.l	op_0c,op_0d,op_0e,op_0f
	dc.l	op_10,op_11,op_12,op_13
	dc.l	op_14,op_15,op_16,op_17
	dc.l	op_18,op_19,op_1a,op_1b
	dc.l	op_1c,op_1d,op_1e,op_1f
	dc.l	op_20,op_21,op_22,op_23
	dc.l	op_24,op_25,op_26,op_27
	dc.l	op_28,op_29,op_2a,op_2b
	dc.l	op_2c,op_2d,op_2e,op_2f
	dc.l	op_30,op_31,op_32,op_33
	dc.l	op_34,op_35,op_36,op_37
	dc.l	op_38,op_39,op_3a,op_3b
	dc.l	op_3c,op_3d,op_3e,op_3f
	dc.l	op_40,op_41,op_42,op_43
	dc.l	op_44,op_45,op_46,op_47
	dc.l	op_48,op_49,op_4a,op_4b
	dc.l	op_4c,op_4d,op_4e,op_4f
	dc.l	op_50,op_51,op_52,op_53
	dc.l	op_54,op_55,op_56,op_57
	dc.l	op_58,op_59,op_5a,op_5b
	dc.l	op_5c,op_5d,op_5e,op_5f
	dc.l	op_60,op_61,op_62,op_63
	dc.l	op_64,op_65,op_66,op_67
	dc.l	op_68,op_69,op_6a,op_6b
	dc.l	op_6c,op_6d,op_6e,op_6f
	dc.l	op_70,op_71,op_72,op_73
	dc.l	op_74,op_75,op_76,op_77
	dc.l	op_78,op_79,op_7a,op_7b
	dc.l	op_7c,op_7d,op_7e,op_7f
	dc.l	op_80,op_81,op_82,op_83
	dc.l	op_84,op_85,op_86,op_87
	dc.l	op_88,op_89,op_8a,op_8b
	dc.l	op_8c,op_8d,op_8e,op_8f
	dc.l	op_90,op_91,op_92,op_93
	dc.l	op_94,op_95,op_96,op_97
	dc.l	op_98,op_99,op_9a,op_9b
	dc.l	op_9c,op_9d,op_9e,op_9f
	dc.l	op_a0,op_a1,op_a2,op_a3
	dc.l	op_a4,op_a5,op_a6,op_a7
	dc.l	op_a8,op_a9,op_aa,op_ab
	dc.l	op_ac,op_ad,op_ae,op_af
	dc.l	op_b0,op_b1,op_b2,op_b3
	dc.l	op_b4,op_b5,op_b6,op_b7
	dc.l	op_b8,op_b9,op_ba,op_bb
	dc.l	op_bc,op_bd,op_be,op_bf
	dc.l	op_c0,op_c1,op_c2,op_c3
	dc.l	op_c4,op_c5,op_c6,op_c7
	dc.l	op_c8,op_c9,op_ca,op_cb
	dc.l	op_cc,op_cd,op_ce,op_cf
	dc.l	op_d0,op_d1,op_d2,op_d3
	dc.l	op_d4,op_d5,op_d6,op_d7
	dc.l	op_d8,op_d9,op_da,op_db
	dc.l	op_dc,op_dd,op_de,op_df
	dc.l	op_e0,op_e1,op_e2,op_e3
	dc.l	op_e4,op_e5,op_e6,op_e7
	dc.l	op_e8,op_e9,op_ea,op_eb
	dc.l	op_ec,op_ed,op_ee,op_ef
	dc.l	op_f0,op_f1,op_f2,op_f3
	dc.l	op_f4,op_f5,op_f6,op_f7
	dc.l	op_f8,op_f9,op_fa,op_fb
	dc.l	op_fc,op_fd,op_fe,op_ff
OPTABD:
	dc.l	op_00,op_01,op_02,op_03
	dc.l	op_04,op_05,op_06,op_07
	dc.l	op_08,op_09,op_0a,op_0b
	dc.l	op_0c,op_0d,op_0e,op_0f
	dc.l	op_10,op_11,op_12,op_13
	dc.l	op_14,op_15,op_16,op_17
	dc.l	op_18,op_19,op_1a,op_1b
	dc.l	op_1c,op_1d,op_1e,op_1f
	dc.l	op_20,op_21,op_22,op_23
	dc.l	op_24,op_25,op_26,op_27
	dc.l	op_28,op_29,op_2a,op_2b
	dc.l	op_2c,op_2d,op_2e,op_2f
	dc.l	op_30,op_31,op_32,op_33
	dc.l	op_34,op_35,op_36,op_37
	dc.l	op_38,op_39,op_3a,op_3b
	dc.l	op_3c,op_3d,op_3e,op_3f
	dc.l	op_40,op_41,op_42,op_43
	dc.l	op_44,op_45,op_46,op_47
	dc.l	op_48,op_49,op_4a,op_4b
	dc.l	op_4c,op_4d,op_4e,op_4f
	dc.l	op_50,op_51,op_52,op_53
	dc.l	op_54,op_55,op_56,op_57
	dc.l	op_58,op_59,op_5a,op_5b
	dc.l	op_5c,op_5d,op_5e,op_5f
	dc.l	op_60,opd_61,op_62,opd_63
	dc.l	op_64,opd_65,op_66,opd_67
	dc.l	op_68,opd_69,op_6a,opd_6b
	dc.l	op_6c,opd_6d,op_6e,opd_6f
	dc.l	op_70,opd_71,op_72,opd_73
	dc.l	op_74,opd_75,op_76,opd_77
	dc.l	op_78,opd_79,op_7a,opd_7b
	dc.l	op_7c,opd_7d,op_7e,opd_7f
	dc.l	op_80,op_81,op_82,op_83
	dc.l	op_84,op_85,op_86,op_87
	dc.l	op_88,op_89,op_8a,op_8b
	dc.l	op_8c,op_8d,op_8e,op_8f
	dc.l	op_90,op_91,op_92,op_93
	dc.l	op_94,op_95,op_96,op_97
	dc.l	op_98,op_99,op_9a,op_9b
	dc.l	op_9c,op_9d,op_9e,op_9f
	dc.l	op_a0,op_a1,op_a2,op_a3
	dc.l	op_a4,op_a5,op_a6,op_a7
	dc.l	op_a8,op_a9,op_aa,op_ab
	dc.l	op_ac,op_ad,op_ae,op_af
	dc.l	op_b0,op_b1,op_b2,op_b3
	dc.l	op_b4,op_b5,op_b6,op_b7
	dc.l	op_b8,op_b9,op_ba,op_bb
	dc.l	op_bc,op_bd,op_be,op_bf
	dc.l	op_c0,op_c1,op_c2,op_c3
	dc.l	op_c4,op_c5,op_c6,op_c7
	dc.l	op_c8,op_c9,op_ca,op_cb
	dc.l	op_cc,op_cd,op_ce,op_cf
	dc.l	op_d0,op_d1,op_d2,op_d3
	dc.l	op_d4,op_d5,op_d6,op_d7
	dc.l	op_d8,op_d9,op_da,op_db
	dc.l	op_dc,op_dd,op_de,op_df
	dc.l	op_e0,opd_e1,op_e2,opd_e3
	dc.l	op_e4,opd_e5,op_e6,opd_e7
	dc.l	op_e8,opd_e9,op_ea,opd_eb
	dc.l	op_ec,opd_ed,op_ee,opd_ef
	dc.l	op_f0,opd_f1,op_f2,opd_f3
	dc.l	op_f4,opd_f5,op_f6,opd_f7
	dc.l	op_f8,opd_f9,op_fa,opd_fb
	dc.l	op_fc,opd_fd,op_fe,opd_ff
	endif

	ifne	CPU_CMOS
OPTAB:
	dc.l	op_00,op_01,op_02,op_n1
	dc.l	op_04,op_05,op_06,op_07
	dc.l	op_08,op_09,op_0a,op_n1
	dc.l	op_0c,op_0d,op_0e,op_0f
	dc.l	op_10,op_11,op_12,op_n1
	dc.l	op_14,op_15,op_16,op_17
	dc.l	op_18,op_19,op_1a,op_n1
	dc.l	op_1c,op_1d,op_1e,op_1f
	dc.l	op_20,op_21,op_22,op_n1
	dc.l	op_24,op_25,op_26,op_27
	dc.l	op_28,op_29,op_2a,op_n1
	dc.l	op_2c,op_2d,op_2e,op_2f
	dc.l	op_30,op_31,op_32,op_n1
	dc.l	op_34,op_35,op_36,op_37
	dc.l	op_38,op_39,op_3a,op_n1
	dc.l	op_3c,op_3d,op_3e,op_3f
	dc.l	op_40,op_41,op_42,op_n1
	dc.l	op_44,op_45,op_46,op_47
	dc.l	op_48,op_49,op_4a,op_n1
	dc.l	op_4c,op_4d,op_4e,op_4f
	dc.l	op_50,op_51,op_52,op_n1
	dc.l	op_54,op_55,op_56,op_57
	dc.l	op_58,op_59,op_5a,op_n1
	dc.l	op_5c,op_5d,op_5e,op_5f
	dc.l	op_60,op_61,op_62,op_n1
	dc.l	op_64,op_65,op_66,op_67
	dc.l	op_68,op_69,op_6a,op_n1
	dc.l	op_6c,op_6d,op_6e,op_6f
	dc.l	op_70,op_71,op_72,op_n1
	dc.l	op_74,op_75,op_76,op_77
	dc.l	op_78,op_79,op_7a,op_n1
	dc.l	op_7c,op_7d,op_7e,op_7f
	dc.l	op_80,op_81,op_82,op_n1
	dc.l	op_84,op_85,op_86,op_87
	dc.l	op_88,op_89,op_8a,op_n1
	dc.l	op_8c,op_8d,op_8e,op_8f
	dc.l	op_90,op_91,op_92,op_n1
	dc.l	op_94,op_95,op_96,op_97
	dc.l	op_98,op_99,op_9a,op_n1
	dc.l	op_9c,op_9d,op_9e,op_9f
	dc.l	op_a0,op_a1,op_a2,op_n1
	dc.l	op_a4,op_a5,op_a6,op_a7
	dc.l	op_a8,op_a9,op_aa,op_n1
	dc.l	op_ac,op_ad,op_ae,op_af
	dc.l	op_b0,op_b1,op_b2,op_n1
	dc.l	op_b4,op_b5,op_b6,op_b7
	dc.l	op_b8,op_b9,op_ba,op_n1
	dc.l	op_bc,op_bd,op_be,op_bf
	dc.l	op_c0,op_c1,op_c2,op_n1
	dc.l	op_c4,op_c5,op_c6,op_c7
	dc.l	op_c8,op_c9,op_ca,op_n1
	dc.l	op_cc,op_cd,op_ce,op_cf
	dc.l	op_d0,op_d1,op_d2,op_n1
	dc.l	op_d4,op_d5,op_d6,op_d7
	dc.l	op_d8,op_d9,op_da,op_n1
	dc.l	op_dc,op_dd,op_de,op_df
	dc.l	op_e0,op_e1,op_e2,op_n1
	dc.l	op_e4,op_e5,op_e6,op_e7
	dc.l	op_e8,op_e9,op_ea,op_n1
	dc.l	op_ec,op_ed,op_ee,op_ef
	dc.l	op_f0,op_f1,op_f2,op_n1
	dc.l	op_f4,op_f5,op_f6,op_f7
	dc.l	op_f8,op_f9,op_fa,op_n1
	dc.l	op_fc,op_fd,op_fe,op_ff
OPTABD:
	dc.l	op_00,op_01,op_02,op_n1
	dc.l	op_04,op_05,op_06,op_07
	dc.l	op_08,op_09,op_0a,op_n1
	dc.l	op_0c,op_0d,op_0e,op_0f
	dc.l	op_10,op_11,op_12,op_n1
	dc.l	op_14,op_15,op_16,op_17
	dc.l	op_18,op_19,op_1a,op_n1
	dc.l	op_1c,op_1d,op_1e,op_1f
	dc.l	op_20,op_21,op_22,op_n1
	dc.l	op_24,op_25,op_26,op_27
	dc.l	op_28,op_29,op_2a,op_n1
	dc.l	op_2c,op_2d,op_2e,op_2f
	dc.l	op_30,op_31,op_32,op_n1
	dc.l	op_34,op_35,op_36,op_37
	dc.l	op_38,op_39,op_3a,op_n1
	dc.l	op_3c,op_3d,op_3e,op_3f
	dc.l	op_40,op_41,op_42,op_n1
	dc.l	op_44,op_45,op_46,op_47
	dc.l	op_48,op_49,op_4a,op_n1
	dc.l	op_4c,op_4d,op_4e,op_4f
	dc.l	op_50,op_51,op_52,op_n1
	dc.l	op_54,op_55,op_56,op_57
	dc.l	op_58,op_59,op_5a,op_n1
	dc.l	op_5c,op_5d,op_5e,op_5f
	dc.l	op_60,opd_61,op_62,op_n1
	dc.l	op_64,opd_65,op_66,op_67
	dc.l	op_68,opd_69,op_6a,op_n1
	dc.l	op_6c,opd_6d,op_6e,op_6f
	dc.l	op_70,opd_71,opd_72,op_n1
	dc.l	op_74,opd_75,op_76,op_77
	dc.l	op_78,opd_79,op_7a,op_n1
	dc.l	op_7c,opd_7d,op_7e,op_7f
	dc.l	op_80,op_81,op_82,op_n1
	dc.l	op_84,op_85,op_86,op_87
	dc.l	op_88,op_89,op_8a,op_n1
	dc.l	op_8c,op_8d,op_8e,op_8f
	dc.l	op_90,op_91,op_92,op_n1
	dc.l	op_94,op_95,op_96,op_97
	dc.l	op_98,op_99,op_9a,op_n1
	dc.l	op_9c,op_9d,op_9e,op_9f
	dc.l	op_a0,op_a1,op_a2,op_n1
	dc.l	op_a4,op_a5,op_a6,op_a7
	dc.l	op_a8,op_a9,op_aa,op_n1
	dc.l	op_ac,op_ad,op_ae,op_af
	dc.l	op_b0,op_b1,op_b2,op_n1
	dc.l	op_b4,op_b5,op_b6,op_b7
	dc.l	op_b8,op_b9,op_ba,op_n1
	dc.l	op_bc,op_bd,op_be,op_bf
	dc.l	op_c0,op_c1,op_c2,op_n1
	dc.l	op_c4,op_c5,op_c6,op_c7
	dc.l	op_c8,op_c9,op_ca,op_n1
	dc.l	op_cc,op_cd,op_ce,op_cf
	dc.l	op_d0,op_d1,op_d2,op_n1
	dc.l	op_d4,op_d5,op_d6,op_d7
	dc.l	op_d8,op_d9,op_da,op_n1
	dc.l	op_dc,op_dd,op_de,op_df
	dc.l	op_e0,opd_e1,op_e2,op_n1
	dc.l	op_e4,opd_e5,op_e6,op_e7
	dc.l	op_e8,opd_e9,op_ea,op_n1
	dc.l	op_ec,opd_ed,op_ee,op_ef
	dc.l	op_f0,opd_f1,opd_f2,op_n1
	dc.l	op_f4,opd_f5,op_f6,op_f7
	dc.l	op_f8,opd_f9,op_fa,op_n1
	dc.l	op_fc,opd_fd,op_fe,op_ff
	endif
