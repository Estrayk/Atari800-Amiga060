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

enum { MAX_HUNKS = 16, BUCKET_SHIFT = 4, FRAME_SEARCH_WORDS = 256 };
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
static volatile unsigned long samples, other_task, supervisor, outside, no_frame;

static void sample(void)
{
    unsigned short *sp;
    __asm volatile("move.l %%sp,%0" : "=r"(sp));

    ++samples;
    if (SysBase->ThisTask != emulator_task) {
        ++other_task;
        return;
    }
    /* Frame format 0 of the level 6 autovector: SR, PC, then $0078. */
    for (unsigned int i = 0; i < FRAME_SEARCH_WORDS; ++i) {
        if (sp[i + 3] != 0x0078)
            continue;
        const unsigned short sr = sp[i];
        const unsigned long pc = ((unsigned long)sp[i + 1] << 16) | sp[i + 2];
        if (sr & 0x2000) {
            ++supervisor;
            return;
        }
        if (sr & 0xc700 || pc & 1)
            continue;
        for (unsigned int h = 0; h < hunk_count; ++h) {
            const unsigned long offset = pc - hunks[h].start;
            if (offset < hunks[h].size) {
                ++hunks[h].buckets[offset >> BUCKET_SHIFT];
                return;
            }
        }
        ++outside;
        return;
    }
    ++no_frame;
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
    samples = other_task = supervisor = outside = no_frame = 0;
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
        fprintf(out, "# samples %lu other_task %lu supervisor %lu outside %lu no_frame %lu\n",
                samples, other_task, supervisor, outside, no_frame);
        for (unsigned int h = 0; h < hunk_count; ++h)
            fprintf(out, "# hunk %u size %lu\n", h, hunks[h].size);
        for (unsigned int h = 0; h < hunk_count; ++h)
            for (unsigned long b = 0; b <= hunks[h].size >> BUCKET_SHIFT; ++b)
                if (hunks[h].buckets[b])
                    fprintf(out, "%u %lx %lu\n", h, b << BUCKET_SHIFT, hunks[h].buckets[b]);
        fclose(out);
        printf("PC profile: %lu samples written to T:Atari800.pcprof\n", samples);
    }
    for (unsigned int h = 0; h < hunk_count; ++h)
        FreeVec(hunks[h].buckets);
    hunk_count = 0;
}
