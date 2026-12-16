/* Statistical PC profiler for the Amiga port (-pcprof).

   A CIA-B timer interrupt fires about 2000 times per second. The handler finds
   the 68060 exception frame of the level 6 interrupt on the supervisor stack
   and, when it interrupted the emulator task in user mode, counts the PC in a
   16-byte bucket of the hunk that contains it. At exit the non-empty buckets
   are written to T:Atari800.pcprof as "hunk offset count" lines, to be mapped
   to functions with m68k-amigaos-nm -n on the same, unstripped executable. */
#include <exec/execbase.h>
#include <exec/interrupts.h>
#include <exec/memory.h>
#include <dos/dosextens.h>
#include <proto/exec.h>
#include <proto/dos.h>
#include <stdio.h>
#include <string.h>

#include "pcprof.h"
#include "memory.h"

enum { MAX_HUNKS = 16, BUCKET_SHIFT = 4 };
enum { CIAICRB_TA = 0, CIAICRB_TB = 1, CIAICRF_SETCLR = 0x80,
       CIACR_START = 0x01, CIACR_LOAD = 0x10 };

/* cia.resource: AddICRVector -6, RemICRVector -12, AbleICR -18. The
   resource is passed in a6, so call it directly rather than depend on how
   the toolchain's proto/cia.h passes the base. */
static struct Interrupt *cia_add(struct Library *resource, long bit, struct Interrupt *irq)
{
    register struct Library *a6 __asm("a6") = resource;
    register long d0 __asm("d0") = bit;
    register struct Interrupt *a1 __asm("a1") = irq;
    __asm volatile("jsr -6(a6)" : "+r"(d0), "+r"(a1) : "r"(a6) : "d1", "a0", "cc", "memory");
    return (struct Interrupt *)d0;
}

static void cia_remove(struct Library *resource, long bit, struct Interrupt *irq)
{
    register struct Library *a6 __asm("a6") = resource;
    register long d0 __asm("d0") = bit;
    register struct Interrupt *a1 __asm("a1") = irq;
    __asm volatile("jsr -12(a6)" : "+r"(d0), "+r"(a1) : "r"(a6) : "d1", "a0", "cc", "memory");
}

static void cia_able(struct Library *resource, long mask)
{
    register struct Library *a6 __asm("a6") = resource;
    register long d0 __asm("d0") = mask;
    __asm volatile("jsr -18(a6)" : "+r"(d0) : "r"(a6) : "d1", "a0", "a1", "cc", "memory");
}
/* E clock is 709379 Hz on PAL and 715909 Hz on NTSC; 353 ticks is about
   2 kHz and is not a divisor of the 50 Hz frame period. */
#define SAMPLE_TICKS 353

#define CIAB_TALO (*(volatile unsigned char *)0xbfd400)
#define CIAB_TAHI (*(volatile unsigned char *)0xbfd500)
#define CIAB_TBLO (*(volatile unsigned char *)0xbfd600)
#define CIAB_TBHI (*(volatile unsigned char *)0xbfd700)
#define CIAB_CRA  (*(volatile unsigned char *)0xbfde00)
#define CIAB_CRB  (*(volatile unsigned char *)0xbfdf00)

static struct {
    unsigned long start, size;
    unsigned long *buckets;
} hunks[MAX_HUNKS];
static unsigned int hunk_count;
static struct Task *emulator_task;
static struct Library *ciab;
static struct Interrupt sampler;
static int timer_bit = -1;
static volatile unsigned long samples, other_task, supervisor, outside, no_frame, scanned;

/* Set by the 6502 core when assembled with PC6502_SAMPLE=1. */
unsigned long pcprof_6502_pc;
unsigned char pcprof_in_cpu;
static unsigned long *histogram_6502;
static volatile unsigned long samples_6502;

/* User-mode PCs outside the executable (OS or library code), by 16 bytes. */
enum { OUTSIDE_SLOTS = 4096 };
static unsigned long outside_pc[OUTSIDE_SLOTS], outside_count[OUTSIDE_SLOTS];
static volatile unsigned long outside_lost;

static void count_outside(unsigned long pc)
{
    const unsigned long key = pc >> BUCKET_SHIFT;
    unsigned int slot = (key * 2654435761UL) >> 20;
    for (unsigned int probe = 0; probe < 32; ++probe, slot = (slot + 1) & (OUTSIDE_SLOTS - 1)) {
        if (outside_count[slot] == 0) {
            outside_pc[slot] = key;
            outside_count[slot] = 1;
            return;
        }
        if (outside_pc[slot] == key) {
            ++outside_count[slot];
            return;
        }
    }
    ++outside_lost;
}

static void sample(void)
{
    ++samples;
    if (SysBase->ThisTask != emulator_task) {
        ++other_task;
        return;
    }
    /* An interrupt taken in user mode leaves the supervisor stack empty, so
       its frame (SR, PC, format/vector $0078 for the level 6 autovector) is
       the top 8 bytes below SysStkUpper. Any other vector there means the
       CIA interrupt arrived inside another exception. */
    const unsigned short *frame = (const unsigned short *)((unsigned long)SysBase->SysStkUpper - 8);
    if (frame[3] != 0x0078) {
        /* Fallback: the nearest level 6 frame above our own stack. */
        const unsigned short *sp;
        __asm volatile("move.l %%sp,%0" : "=r"(sp));
        frame = NULL;
        for (unsigned int i = 0; i < 256; ++i)
            if (sp[i + 3] == 0x0078) {
                frame = sp + i;
                break;
            }
        if (!frame) {
            ++no_frame;
            return;
        }
        ++scanned;
    }
    if (frame[0] & 0x2000) {
        ++supervisor;
        return;
    }
    const unsigned long pc = ((unsigned long)frame[1] << 16) | frame[2];
    if (pcprof_in_cpu && histogram_6502) {
        ++histogram_6502[(pcprof_6502_pc - (unsigned long)MEMORY_mem) & 0xffff];
        ++samples_6502;
    }
    for (unsigned int h = 0; h < hunk_count; ++h) {
        const unsigned long offset = pc - hunks[h].start;
        if (offset < hunks[h].size) {
            ++hunks[h].buckets[offset >> BUCKET_SHIFT];
            return;
        }
    }
    ++outside;
    count_outside(pc);
}

static void start_timer(void)
{
    const unsigned char lo = SAMPLE_TICKS & 0xff, hi = SAMPLE_TICKS >> 8;
    if (timer_bit == CIAICRB_TA) {
        CIAB_CRA &= 0xc0;
        CIAB_TALO = lo;
        CIAB_TAHI = hi;
        CIAB_CRA |= CIACR_LOAD | CIACR_START;
    } else {
        CIAB_CRB &= 0x80;
        CIAB_TBLO = lo;
        CIAB_TBHI = hi;
        CIAB_CRB |= CIACR_LOAD | CIACR_START;
    }
    cia_able(ciab, CIAICRF_SETCLR | (1 << timer_bit));
}

int PCPROF_Start(void)
{
    struct Process *process = (struct Process *)FindTask(NULL);
    struct CommandLineInterface *cli = BADDR(process->pr_CLI);
    BPTR segment = cli ? cli->cli_Module : 0;

    if (!segment) {
        puts("-pcprof needs to be started from the Shell.");
        return FALSE;
    }
    /* Each segment: longword size before it, BPTR to the next, then data. */
    for (; segment && hunk_count < MAX_HUNKS; segment = *(BPTR *)BADDR(segment)) {
        unsigned long *base = BADDR(segment);
        const unsigned long size = base[-1] - 8;
        hunks[hunk_count].start = (unsigned long)(base + 1);
        hunks[hunk_count].size = size;
        hunks[hunk_count].buckets = AllocVec(((size >> BUCKET_SHIFT) + 1) * sizeof(unsigned long),
                                             MEMF_ANY | MEMF_CLEAR);
        if (!hunks[hunk_count].buckets)
            break;
        ++hunk_count;
    }
    emulator_task = &process->pr_Task;
    histogram_6502 = AllocVec(65536 * sizeof(unsigned long), MEMF_ANY | MEMF_CLEAR);

    ciab = OpenResource("ciab.resource");
    if (!ciab)
        return FALSE;
    sampler.is_Node.ln_Type = NT_INTERRUPT;
    sampler.is_Node.ln_Name = "Atari800 PC profiler";
    sampler.is_Code = (void (*)(void))sample;
    if (!cia_add(ciab, CIAICRB_TA, &sampler))
        timer_bit = CIAICRB_TA;
    else if (!cia_add(ciab, CIAICRB_TB, &sampler))
        timer_bit = CIAICRB_TB;
    else {
        puts("-pcprof: both CIA-B timers are in use.");
        return FALSE;
    }
    printf("PC profiler on CIA-B timer %c, %u hunks\n", timer_bit == CIAICRB_TA ? 'A' : 'B', hunk_count);
    start_timer();
    return TRUE;
}

void PCPROF_Reset(void)
{
    if (timer_bit < 0)
        return;
    Disable();
    for (unsigned int h = 0; h < hunk_count; ++h)
        memset(hunks[h].buckets, 0, ((hunks[h].size >> BUCKET_SHIFT) + 1) * sizeof(unsigned long));
    samples = other_task = supervisor = outside = no_frame = scanned = 0;
    if (histogram_6502)
        memset(histogram_6502, 0, 65536 * sizeof(unsigned long));
    samples_6502 = outside_lost = 0;
    memset(outside_count, 0, sizeof(outside_count));
    Enable();
    puts("PC profile restarted");
}

void PCPROF_Stop(void)
{
    if (timer_bit < 0)
        return;
    cia_able(ciab, 1 << timer_bit);
    if (timer_bit == CIAICRB_TA)
        CIAB_CRA &= ~CIACR_START;
    else
        CIAB_CRB &= ~CIACR_START;
    cia_remove(ciab, timer_bit, &sampler);
    timer_bit = -1;

    FILE *out = fopen("T:Atari800.pcprof", "w");
    if (out) {
        fprintf(out, "# samples %lu other_task %lu supervisor %lu outside %lu no_frame %lu scanned %lu\n",
                samples, other_task, supervisor, outside, no_frame, scanned);
        for (unsigned int h = 0; h < hunk_count; ++h)
            fprintf(out, "# hunk %u size %lu\n", h, hunks[h].size);
        for (unsigned int h = 0; h < hunk_count; ++h)
            fprintf(out, "# hunk %u start $%08lx\n", h, hunks[h].start);
        for (unsigned int h = 0; h < hunk_count; ++h)
            for (unsigned long b = 0; b <= hunks[h].size >> BUCKET_SHIFT; ++b)
                if (hunks[h].buckets[b])
                    fprintf(out, "%u %lx %lu\n", h, b << BUCKET_SHIFT, hunks[h].buckets[b]);
        fprintf(out, "# outside_lost %lu\n", outside_lost);
        for (unsigned int i = 0; i < OUTSIDE_SLOTS; ++i)
            if (outside_count[i])
                fprintf(out, "outside %08lx %lu\n", outside_pc[i] << BUCKET_SHIFT, outside_count[i]);
        if (histogram_6502) {
            fprintf(out, "# samples_6502 %lu\n", samples_6502);
            for (unsigned long a = 0; a < 65536; ++a)
                if (histogram_6502[a])
                    fprintf(out, "pc6502 %04lx %lu\n", a, histogram_6502[a]);
        }
        fclose(out);
        /* Atari memory as the CPU sees it now, to disassemble hot 6502 code. */
        BPTR file = Open("T:Atari800.mem", MODE_NEWFILE);
        /* Write a copy: MEMORY_mem's window may be mapped by MMU indirect
           descriptors, which must not be the buffer of Os I/O. */
        UBYTE *copy = AllocVec(65536, MEMF_ANY);
        if (file && copy) {
            memcpy(copy, MEMORY_mem, 65536);
            Write(file, copy, 65536);
        }
        if (file)
            Close(file);
        FreeVec(copy);
        printf("PC profile: %lu samples written to T:Atari800.pcprof\n", samples);
    }
    for (unsigned int h = 0; h < hunk_count; ++h)
        FreeVec(hunks[h].buckets);
    hunk_count = 0;
    FreeVec(histogram_6502);
    histogram_6502 = NULL;
}
