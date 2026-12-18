#include <devices/audio.h>
#include <devices/ahi.h>
#include <proto/ahi.h>
#include <utility/hooks.h>
#include <exec/execbase.h>
#include <exec/interrupts.h>
#include <exec/memory.h>
#include <proto/exec.h>
#include <stdio.h>
#include <string.h>

#include "platform.h"
#include "pokeysnd.h"
#include "paula.h"

enum { VOICES = 4, BANKS = 4, BLOCK = 256, ALL_VOICES = 15, AUD3_IRQ = 0x400 };
#define CIAA_PRA (*(volatile unsigned char *)0xbfe001)
#define FILTER_OFF 2
#define REG(offset) (*(volatile unsigned short *)(0xdff000UL + (offset)))
#define AUDIO_MEMORY ((BANKS + 1) * VOICES * BLOCK)

static struct MsgPort *port;
static struct IOAudio *control;
static struct Interrupt audio_interrupt, *saved_interrupt;
static unsigned char *chip_pcm;
static unsigned int staging[VOICES][BLOCK / sizeof(unsigned int)];
#define samples ((unsigned char (*)[BLOCK])staging)
static volatile unsigned char occupied[BANKS], ready[BANKS];
static volatile int playing, armed;
static unsigned int fill, producer, consumer, period, blocks;
static unsigned short saved_modulation, saved_audio_irqs;
static unsigned char old_filter;
static int opened, allocated, active, started;
#ifdef AMIGA_SMOKE_FRAMES
static unsigned int minimum[VOICES] = {128,128,128,128}, maximum[VOICES];
static volatile unsigned int interrupts;
#endif

/* AHI Direct uses the saved Unit 0 mode and mixing rate. The function
   interface itself is opened with AHI_NO_UNIT. */
static struct MsgPort *ahi_port;
static struct AHIRequest *ahi_request;
struct Library *AHIBase;
static struct AHIAudioCtrl *ahi_control;
static struct Hook ahi_hook;
enum { AHI_BLOCK = 512 };
static WORD ahi_pcm[BANKS + 1][AHI_BLOCK];
static WORD ahi_staging[AHI_BLOCK];
static unsigned int ahi_freq;
static int ahi_current, ahi_queued;
int Atari800_use_ahi;

extern ULONG Atari800_AHIHook(void);
__asm__(".text\n.even\n.globl _Atari800_AHIHook\n_Atari800_AHIHook:\n"
        "move.l a2,-(sp)\njsr _Atari800_AHIBoundary\naddq.l #4,sp\nrts\n");

ULONG Atari800_AHIBoundary(struct AHIAudioCtrl *audio)
{
    if (ahi_current < BANKS)
        occupied[ahi_current] = FALSE;
    ahi_current = ahi_queued;
    ahi_queued = BANKS;
    if (ready[consumer]) {
        ahi_queued = consumer;
        ready[consumer] = FALSE;
        consumer = (consumer + 1) % BANKS;
    }
    AHI_SetSound(0, ahi_queued, 0, 0, audio, 0);
    return 0;
}

static ULONG ahi_read_be32(const UBYTE *p)
{
    return ((ULONG)p[0] << 24) | ((ULONG)p[1] << 16) | ((ULONG)p[2] << 8) | p[3];
}

static int ahi_unit_zero(ULONG *mode, ULONG *rate)
{
    FILE *prefs = fopen("ENV:Sys/ahi.prefs", "rb");
    if (!prefs)
        prefs = fopen("ENVARC:Sys/ahi.prefs", "rb");
    if (!prefs)
        return FALSE;

    int found = FALSE;
    UBYTE form[12], chunk[8], unit[12];
    if (fread(form, 1, sizeof form, prefs) == sizeof form &&
        !memcmp(form, "FORM", 4) && !memcmp(form + 8, "PREF", 4)) {
        ULONG size = ahi_read_be32(form + 4);
        ULONG remaining = size >= 4 ? size - 4 : 0;
        while (remaining >= sizeof chunk && fread(chunk, 1, sizeof chunk, prefs) == sizeof chunk) {
            remaining -= sizeof chunk;
            ULONG length = ahi_read_be32(chunk + 4), consumed = 0;
            if (length > remaining || (length & 1) > remaining - length)
                break;
            if (!memcmp(chunk, "AHIU", 4) && length >= sizeof unit) {
                if (fread(unit, 1, sizeof unit, prefs) != sizeof unit)
                    break;
                if (unit[0] == 0) {
                    *mode = ahi_read_be32(unit + 4);
                    *rate = ahi_read_be32(unit + 8);
                    found = TRUE;
                    break;
                }
                consumed = sizeof unit;
            }
            ULONG padded = length + (length & 1);
            if (padded - consumed > 0x7fffffffUL ||
                fseek(prefs, padded - consumed, SEEK_CUR))
                break;
            remaining -= padded;
        }
    }
    fclose(prefs);
    return found;
}

static int ahi_setup(Sound_setup_t *setup)
{
    ULONG mode, mix_freq;
    if (!ahi_unit_zero(&mode, &mix_freq)) {
        puts("AHI Direct: save an audio mode for Unit 0 in AHI Preferences.");
        return FALSE;
    }
    ahi_port = CreateMsgPort();
    if (ahi_port)
        ahi_request = (struct AHIRequest *)CreateIORequest(ahi_port, sizeof(*ahi_request));
    if (!ahi_request)
        goto failed;
    ahi_request->ahir_Version = 4;
    if (OpenDevice(AHINAME, AHI_NO_UNIT, (struct IORequest *)ahi_request, 0))
        goto failed;
    AHIBase = (struct Library *)ahi_request->ahir_Std.io_Device;
    ahi_hook.h_Entry = (HOOKFUNC)Atari800_AHIHook;
    ahi_control = AHI_AllocAudio(AHIA_AudioID, mode, AHIA_MixFreq, mix_freq,
        AHIA_Channels, 1, AHIA_Sounds, BANKS + 1, AHIA_SoundFunc, (ULONG)&ahi_hook, TAG_DONE);
    if (!ahi_control)
        goto failed;
    for (unsigned int i = 0; i <= BANKS; ++i) {
        struct AHISampleInfo sample = {AHIST_M16S, ahi_pcm[i], AHI_BLOCK};
        if (AHI_LoadSound(i, AHIST_DYNAMICSAMPLE, &sample, ahi_control))
            goto failed;
    }
    setup->buffer_frames = AHI_BLOCK;
    ahi_freq = setup->freq;
    printf("POKEY 1/2/3/4 -> AHI Direct, Unit 0, centred mono, %u Hz\n", ahi_freq);
    return TRUE;

failed:
    PLATFORM_SoundExit();
    puts("AHI Direct: could not open the Unit 0 audio mode.");
    return FALSE;
}

static void ahi_resume(void)
{
    ahi_current = ahi_queued = BANKS;
    if (AHI_ControlAudio(ahi_control, AHIC_Play, TRUE, TAG_DONE)) {
        puts("AHI Direct: could not start playback.");
        return;
    }
    AHI_SetFreq(0, ahi_freq, ahi_control, AHISF_IMM);
    AHI_SetVol(0, 0x10000, 0x8000, ahi_control, AHISF_IMM);
    AHI_SetSound(0, BANKS, 0, 0, ahi_control, AHISF_IMM);
    active = TRUE;
}

static void ahi_sample(const unsigned char *output, const unsigned char *volume)
{
    int mixed = 0;
    for (unsigned int voice = 0; voice < VOICES; ++voice)
        mixed += output[voice] ? volume[voice] : -(int)volume[voice];
    /* Four voices at 15 volume steps and SOUND_GAIN=2 peak at 120. */
    ahi_staging[fill++] = mixed * 256;
    if (fill < AHI_BLOCK)
        return;
    fill = 0;

    /* A bank cannot become occupied while the producer fills it.
       Publish the ready flag only after its PCM is visible to the driver. */
    if (!occupied[producer]) {
        memcpy(ahi_pcm[producer], ahi_staging, sizeof ahi_staging);
        CacheClearE(ahi_pcm[producer], sizeof ahi_staging, CACRF_ClearD);
        occupied[producer] = TRUE;
        ready[producer] = TRUE;
        producer = (producer + 1) % BANKS;
    }
}

static void filter_state(unsigned char state)
{
    Disable();
    CIAA_PRA = (CIAA_PRA & ~FILTER_OFF) | state;
    Enable();
}

static int command(unsigned short code)
{
    control->ioa_Request.io_Command = code;
    control->ioa_Request.io_Flags = 0;
    control->ioa_Request.io_Unit = (struct Unit *)ALL_VOICES;
    return DoIO((struct IORequest *)control);
}

/* index BANKS is a permanent silent buffer for startup and underruns. */
static void point_dma(unsigned int index)
{
    for (unsigned int voice = 0; voice < VOICES; ++voice) {
        const unsigned long address = (unsigned long)(chip_pcm + (index * VOICES + voice) * BLOCK);
        const unsigned int reg = 0xa0 + voice * 16;
        REG(reg) = address >> 16;
        REG(reg + 2) = address;
        REG(reg + 4) = BLOCK / 2;
    }
}

static void audio_boundary(void)
{
    REG(0x9c) = AUD3_IRQ;
    REG(0x9c) = AUD3_IRQ;
#ifdef AMIGA_SMOKE_FRAMES
    ++interrupts;
#endif

    /* Paula has latched the previous DMA address. Program the next one. */
    if (playing >= 0)
        occupied[playing] = FALSE;
    playing = armed;
    if (ready[consumer]) {
        armed = consumer;
        ready[consumer] = FALSE;
        point_dma(consumer);
        consumer = (consumer + 1) % BANKS;
    } else {
        armed = -1;
        point_dma(BANKS);
    }
}

static void start_dma(void)
{
    Disable();
    REG(0x96) = ALL_VOICES;
    REG(0x9a) = 0x780;
    REG(0x9c) = 0x780;
    REG(0x9e) = 0xff; /* disable Paula period and volume modulation */
    playing = armed = -1;
    point_dma(BANKS);
    for (unsigned int voice = 0; voice < VOICES; ++voice) {
        REG(0xa6 + voice * 16) = period;
        REG(0xa8 + voice * 16) = 48;
    }
    started = TRUE;
    REG(0x9a) = 0x8000 | AUD3_IRQ;
    REG(0x96) = 0x8200 | ALL_VOICES;
    Enable();
}

void PLATFORM_SoundPause(void)
{
    if (!active)
        return;

    active = FALSE;
    if (ahi_control) {
        AHI_ControlAudio(ahi_control, AHIC_Play, FALSE, TAG_DONE);
        for (unsigned int index = 0; index < BANKS; ++index)
            occupied[index] = ready[index] = FALSE;
        fill = producer = consumer = 0;
        return;
    }
    Disable();
    REG(0x9a) = 0x780;
    REG(0x96) = ALL_VOICES;
    REG(0x9c) = 0x780;
    REG(0x9c) = 0x780;
    for (unsigned int voice = 0; voice < VOICES; ++voice)
        REG(0xa8 + voice * 16) = 0;
    for (unsigned int index = 0; index < BANKS; ++index)
        occupied[index] = ready[index] = FALSE;
    fill = producer = consumer = started = 0;
    Enable();
}

void PLATFORM_SoundExit(void)
{
    PLATFORM_SoundPause();
    if (ahi_control)
        AHI_FreeAudio(ahi_control);
    if (AHIBase)
        CloseDevice((struct IORequest *)ahi_request);
    if (ahi_request)
        DeleteIORequest((struct IORequest *)ahi_request);
    if (ahi_port)
        DeleteMsgPort(ahi_port);
    ahi_control = NULL;
    AHIBase = NULL;
    ahi_request = NULL;
    ahi_port = NULL;
    if (allocated) {
        SetIntVector(10, saved_interrupt);
        REG(0x9e) = 0x8000 | saved_modulation;
        REG(0x9a) = 0x8000 | saved_audio_irqs;
        filter_state(old_filter);
        command(ADCMD_FREE);
    }
    if (opened)
        CloseDevice((struct IORequest *)control);
    if (chip_pcm)
        FreeMem(chip_pcm, AUDIO_MEMORY);
    if (control)
        DeleteIORequest((struct IORequest *)control);
    if (port)
        DeleteMsgPort(port);
    control = NULL;
    port = NULL;
    chip_pcm = NULL;
    opened = allocated = FALSE;
}

int PLATFORM_SoundSetup(Sound_setup_t *setup)
{
    unsigned char choices[] = {ALL_VOICES};
    const unsigned int clock = SysBase->VBlankFrequency == 60 ? 3579545 : 3546895;

    PLATFORM_SoundExit();
    setup->freq = 16000;
    period = (clock + setup->freq / 2) / setup->freq;
    setup->freq = (clock + period / 2) / period;
    setup->channels = 1;
    setup->sample_size = 1;
    setup->buffer_frames = BLOCK;
    POKEYSND_enable_new_pokey = FALSE;
    if (Atari800_use_ahi)
        return ahi_setup(setup);

    port = CreateMsgPort();
    if (port)
        control = (struct IOAudio *)CreateIORequest(port, sizeof(*control));
    chip_pcm = AllocMem(AUDIO_MEMORY, MEMF_CHIP | MEMF_CLEAR);
    if (!control || !chip_pcm ||
        OpenDevice(AUDIONAME, 0, (struct IORequest *)control, 0))
        goto failed;
    opened = TRUE;
    control->ioa_Data = choices;
    control->ioa_Length = sizeof(choices);
    control->ioa_Request.io_Command = ADCMD_ALLOCATE;
    control->ioa_Request.io_Flags = ADIOF_NOWAIT;
    control->ioa_Request.io_Message.mn_Node.ln_Pri = ADALLOC_MINPREC;
    if (DoIO((struct IORequest *)control))
        goto failed;

    old_filter = CIAA_PRA & FILTER_OFF;
    saved_modulation = REG(0x10) & 0xff;
    saved_audio_irqs = REG(0x1c) & 0x780;
    REG(0x9a) = 0x780;
    audio_interrupt.is_Node.ln_Type = NT_INTERRUPT;
    audio_interrupt.is_Node.ln_Name = "Atari800 Paula DMA";
    audio_interrupt.is_Code = audio_boundary;
    saved_interrupt = SetIntVector(10, &audio_interrupt);
    allocated = TRUE;
    filter_state(FILTER_OFF);
    CacheClearE(chip_pcm + BANKS * VOICES * BLOCK, VOICES * BLOCK, CACRF_ClearD);
    printf("POKEY 1/2/3/4 -> Paula AUD0/1/2/3, direct DMA, %u Hz\n", setup->freq);
    return TRUE;

failed:
    PLATFORM_SoundExit();
    puts("Paula unavailable: Atari800 needs all four audio channels.");
    return FALSE;
}

void PLATFORM_SoundContinue(void)
{
    if (ahi_control) {
        if (!active)
            ahi_resume();
        return;
    }
    filter_state(FILTER_OFF);
    active = TRUE;
}

void Paula_Pump(void)
{
    if (allocated && !(CIAA_PRA & FILTER_OFF))
        filter_state(FILTER_OFF);
}

static void submit_block(void)
{
    if (occupied[producer])
        return;
    unsigned char *destination = chip_pcm + producer * VOICES * BLOCK;
    CopyMemQuick(staging, destination, VOICES * BLOCK);
    CacheClearE(destination, VOICES * BLOCK, CACRF_ClearD);
    occupied[producer] = TRUE;
    ready[producer] = TRUE;
    producer = (producer + 1) % BANKS;
    ++blocks;
    if (!started)
        start_dma();
}

void Paula_Sample(const unsigned char *output, const unsigned char *volume)
{
    if (!active)
        return;
    if (ahi_control) {
        ahi_sample(output, volume);
        return;
    }
    for (unsigned int voice = 0; voice < VOICES; ++voice) {
        const unsigned int sample = output[voice] ? volume[voice] * 4U : 0;
        samples[voice][fill] = sample;
#ifdef AMIGA_SMOKE_FRAMES
        if (sample < minimum[voice]) minimum[voice] = sample;
        if (sample > maximum[voice]) maximum[voice] = sample;
#endif
    }
    if (++fill == BLOCK) {
        submit_block();
        fill = 0;
    }
}

void Paula_Report(void)
{
#ifdef AMIGA_SMOKE_FRAMES
    printf("Paula blocks=%u IRQ=%u filter=%s DMA=%x", blocks, interrupts,
           (CIAA_PRA & FILTER_OFF) ? "off" : "on", REG(2) & ALL_VOICES);
    for (unsigned int voice = 0; voice < VOICES; ++voice)
        printf(" AUD%u=%u..%u", voice, minimum[voice], maximum[voice]);
    putchar('\n');
#endif
}

unsigned int PLATFORM_SoundAvailable(void) { return 0; }
void PLATFORM_SoundWrite(const unsigned char *buffer, unsigned int size)
{
    (void)buffer;
    (void)size;
}

