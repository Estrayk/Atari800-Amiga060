#include <unistd.h>
#include <sys/time.h>
#include <exec/io.h>
#include <exec/memory.h>
#include <string.h>
#include <stdlib.h>
#include <graphics/view.h>
#include <graphics/sprite.h>
#include <exec/types.h>
#include <dos/dos.h>
#include <devices/inputevent.h>
#include <intuition/screens.h>
#include <graphics/displayinfo.h>
#include <graphics/gfx.h>
#include <graphics/modeid.h>
#include <workbench/startup.h>
#include <proto/dos.h>
#include <proto/exec.h>
#include <proto/icon.h>
#include <proto/utility.h>
#include <proto/intuition.h>
#include <proto/graphics.h>
#include <proto/Picasso96.h>

#include "platform.h"
#include "akey.h"
#include "colours.h"
#include "log.h"
#include "input.h"
#include "memory.h"
#include "screen.h"
#include "util.h"
#include "ui.h"
#include "paula.h"
#include "pcprof.h"
#include "xebank.h"
#include "antic.h"


/* libnix uses this stream device only when launched from Workbench. */
char *__stdiowin = "NIL:";

#define AMIGA_PORT_REVISION "3"
static const char amiga_version[] __attribute__((used)) =
    "\0$VER: Atari800 " PACKAGE_VERSION "." AMIGA_PORT_REVISION "\r\n";

#define VISIBLE_WIDTH 336
#define CPU_MARGIN 16


struct Library *P96Base;
struct Library *IconBase;
extern struct WBStartup *_WBenchMsg;
static struct Screen *screen;
static struct Window *window;
/* A blank 1-row sprite with two control and two terminator words. */
static UWORD *blank_pointer;
enum { AGA_WIDTH = 320, AGA_HEIGHT = 256, AGA_CROP = 192,
              AGA_DEPTH = 8,
       AGA_STRIDE = AGA_WIDTH / 8,
       AGA_PLANE_BYTES = AGA_STRIDE * AGA_HEIGHT };
static struct BitMap aga_bitmap;
static unsigned char *aga_planes;
static unsigned int aga_chunky[AGA_WIDTH * AGA_CROP / sizeof(unsigned int)];
static int experimental_aga;
static unsigned int window_scale;
static struct Screen *workbench_screen;
static unsigned char *window_pixels;
static unsigned char window_previous[AGA_CROP][AGA_WIDTH];
static int window_indexed, window_frame_ready;
static RGBFTYPE window_format;
static unsigned int window_bpp;
static unsigned int window_width, window_height;
static LONG window_pens[256];
static unsigned long window_palette[256];
static int window_pens_allocated;
static char window_title[64];
enum { BLANK_POINTER_BYTES = 6 * sizeof(UWORD) };
static int closing;
static struct Library *keymap_base;
static unsigned char keys_down[128];
static int held_raw = -1;
static int held_atari;
#ifndef ANTIC_LINE_BUFFER
static unsigned int previous_rtg[Screen_HEIGHT][VISIBLE_WIDTH / sizeof(unsigned int)];
#endif
static int previous_rtg_valid;
static double cpu_sample_start;
static double cpu_idle_time;
static unsigned int presented_frames;
static unsigned char cpu_foreground;
static unsigned char cpu_background;
enum { HUD_COLUMNS = 19, HUD_GLYPH = 8, HUD_WIDTH = HUD_COLUMNS * HUD_GLYPH };
enum { AGA_HUD_SPRITES = 3, AGA_HUD_SPRITE_WIDTH = 64,
       AGA_HUD_FIRST_CHANNEL = 2, HUD_RIGHT_MARGIN = 4, HUD_TOP = 2 };
static struct ExtSprite *aga_hud[AGA_HUD_SPRITES];
static unsigned int aga_hud_count;
static unsigned char hud_charset[128 * HUD_GLYPH];
static unsigned char hud_pixels[HUD_GLYPH][HUD_WIDTH];
static unsigned int visible_width = 320;
static unsigned int requested_width;
static int hud_over_image;
static int show_counters = TRUE;
/* Screen_atari, 16-byte aligned so rows start on 68060 cache lines and
   CopyMemQuick/MOVE16 paths stay aligned. */
static void *screen_memory;
/* -profile: average milliseconds spent emulating and blitting, every 2 s. */
static int profile;
static int pc_profile;
static double profile_start, profile_emulation, profile_video;
static unsigned int profile_frames, profile_blits;
static unsigned long profile_bytes;
static unsigned long profile_bank_switches;
extern unsigned long CPU_idle_cycles_skipped; /* cpu-amiga.asm, IDLE_SKIP */
static unsigned long profile_idle_skipped;
#ifdef ANTIC_LINE_SKIP
static unsigned long profile_lines_skipped;
#endif
extern int Atari800_profile;
extern double Atari800_profile_time[3];
extern unsigned int Atari800_profile_count[2];

/* V36 timer.device ABI, with the time fields kept separate from libc timeval. */
struct AmigaTimerRequest {
    struct IORequest io;
    unsigned long seconds;
    unsigned long micros;
};

static struct MsgPort *timer_port;
static struct AmigaTimerRequest *timer_request;
static struct Device *timer_device;
static double eclock_period;

static unsigned long read_eclock(unsigned long ticks[2])
{
    register struct Device *base __asm("a6") = timer_device;
    register unsigned long *output __asm("a0") = ticks;
    register unsigned long hz __asm("d0");
    __asm volatile("jsr -60(a6)" : "=r"(hz), "+r"(output)
                   : "r"(base) : "d1", "a1", "cc", "memory");
    return hz;
}

static void close_timer(void)
{
    if (timer_device)
        CloseDevice(&timer_request->io);
    if (timer_request)
        DeleteIORequest(&timer_request->io);
    if (timer_port)
        DeleteMsgPort(timer_port);
    timer_device = NULL;
    timer_request = NULL;
    timer_port = NULL;
}

static void open_timer(void)
{
    unsigned long ticks[2];
    timer_port = CreateMsgPort();
    if (timer_port)
        timer_request = (struct AmigaTimerRequest *)CreateIORequest(timer_port, sizeof(*timer_request));
    if (timer_request && OpenDevice("timer.device", 0, &timer_request->io, 0) == 0) {
        timer_device = timer_request->io.io_Device;
        const unsigned long hz = read_eclock(ticks);
        if (hz) {
            eclock_period = 1.0 / hz;
            return;
        }
    }
    close_timer();
}

double PLATFORM_Time(void)
{
    if (timer_device) {
        unsigned long ticks[2];
        read_eclock(ticks);
        return (ticks[0] * 4294967296.0 + ticks[1]) * eclock_period;
    }

    struct timeval now;
    gettimeofday(&now, NULL);
    return now.tv_sec + now.tv_usec * 0.000001;
}

void PLATFORM_Sleep(double seconds)
{
    const double start = show_counters ? PLATFORM_Time() : 0.0;
    if (timer_device) {
        timer_request->io.io_Command = CMD_NONSTD;
        timer_request->seconds = (unsigned long)seconds;
        timer_request->micros = (unsigned long)((seconds - timer_request->seconds) * 1000000.0);
        DoIO(&timer_request->io);
    } else {
        usleep(seconds * 1000000.0);
    }
    if (show_counters && cpu_sample_start != 0.0)
        cpu_idle_time += PLATFORM_Time() - start;
}

static void close_aga_hud(void)
{
    while (aga_hud_count) {
        struct ExtSprite *sprite = aga_hud[--aga_hud_count];
        FreeSprite(sprite->es_SimpleSprite.num);
        WaitTOF();
        FreeSpriteData(sprite);
    }
}

static void open_aga_hud(void)
{
    struct BitMap bitmap;
    UWORD blank[2][HUD_GLYPH][AGA_HUD_SPRITE_WIDTH / 16] = {0};
    struct ViewPort *viewport = &screen->ViewPort;
    InitBitMap(&bitmap, 2, AGA_HUD_SPRITE_WIDTH, HUD_GLYPH);
    bitmap.Planes[0] = (PLANEPTR)blank[0];
    bitmap.Planes[1] = (PLANEPTR)blank[1];

    for (unsigned int i = 0; i < AGA_HUD_SPRITES; ++i) {
        struct ExtSprite *sprite = AllocSpriteData(&bitmap, SPRITEA_Width,
                                                   AGA_HUD_SPRITE_WIDTH, TAG_DONE);
        if (!sprite)
            break;
        if (GetExtSprite(sprite, GSTAG_SPRITE_NUM, AGA_HUD_FIRST_CHANNEL + i,
                         TAG_DONE) < 0) {
            FreeSpriteData(sprite);
            break;
        }
        aga_hud[aga_hud_count++] = sprite;
        ChangeExtSprite(viewport, sprite, sprite, TAG_DONE);
        MoveSprite(viewport, &sprite->es_SimpleSprite,
                   screen->Width - HUD_WIDTH - HUD_RIGHT_MARGIN + i * AGA_HUD_SPRITE_WIDTH,
                   HUD_TOP);
    }
    if (aga_hud_count != AGA_HUD_SPRITES)
        close_aga_hud();
}

static void draw_aga_hud(const char *label)
{
    enum { WORDS_PER_PLANE = AGA_HUD_SPRITE_WIDTH / 16,
           WORDS_PER_ROW = 2 * WORDS_PER_PLANE };
    for (unsigned int i = 0; i < aga_hud_count; ++i) {
        /* Wide sprite DMA starts with one padded control row. Each
           image row holds the four words of each of the two planes. */
        UWORD *data = aga_hud[i]->es_SimpleSprite.posctldata + WORDS_PER_ROW;
        for (unsigned int row = 0; row < HUD_GLYPH; ++row) {
            for (unsigned int word = 0; word < WORDS_PER_PLANE; ++word) {
                unsigned int col = i * (AGA_HUD_SPRITE_WIDTH / HUD_GLYPH) + 2 * word;
                UWORD pixels = 0;
                if (col < HUD_COLUMNS) {
                    unsigned int left = (unsigned char)label[col] & 0x7f;
                    pixels = hud_charset[left * HUD_GLYPH + row] << 8;
                }
                if (++col < HUD_COLUMNS) {
                    unsigned int right = (unsigned char)label[col] & 0x7f;
                    pixels |= hud_charset[right * HUD_GLYPH + row];
                }
                data[row * WORDS_PER_ROW + word] = pixels;
                data[row * WORDS_PER_ROW + WORDS_PER_PLANE + word] = pixels;
            }
        }
        CacheClearE(data, HUD_GLYPH * WORDS_PER_ROW * sizeof(*data), CACRF_ClearD);
    }
}

static void update_cpu_meter(void)
{
    const double now = Util_time();
    const double elapsed = now - cpu_sample_start;

    if (elapsed < 0.0) {
        cpu_sample_start = now;
        cpu_idle_time = 0.0;
        presented_frames = 0;
        return;
    }
    if (elapsed < 1.0)
        return;

    const double busy = 1.0 - cpu_idle_time / elapsed;
    const unsigned int percent = busy <= 0.0 ? 0 : busy >= 1.0 ? 100 :
                                 (unsigned int)(busy * 100.0 + 0.5);
    char label[25] = {0};
    const double fps = presented_frames / elapsed;
    if (window_scale) {
        snprintf(window_title, sizeof(window_title), "Atari800  CPU %u%%  FPS %.1f", percent, fps);
        SetWindowTitles(window, window_title, (STRPTR)-1);
    } else {
        snprintf(label, sizeof(label), "CPU %3u%%  FPS %5.1f", percent, fps);
        if (experimental_aga)
            draw_aga_hud(label);
    }
    if (!window_scale && !experimental_aga) {
        for (unsigned int column = 0; column < HUD_COLUMNS; ++column) {
            const unsigned int character = (unsigned char)label[column] & 0x7f;
            const unsigned char *glyph = hud_charset + character * HUD_GLYPH;
            for (unsigned int row = 0; row < HUD_GLYPH; ++row) {
                unsigned int bits = glyph[row];
                for (unsigned int bit = 0; bit < HUD_GLYPH; ++bit, bits <<= 1)
                    hud_pixels[row][column * HUD_GLYPH + bit] =
                        bits & 0x80 ? cpu_foreground : cpu_background;
            }
        }
        const unsigned int left = screen->Width - HUD_WIDTH - HUD_RIGHT_MARGIN;
        WriteChunkyPixels(window->RPort, left, 2, left + HUD_WIDTH - 1, 2 + HUD_GLYPH - 1,
                          hud_pixels[0], HUD_WIDTH);
    }

    cpu_sample_start = now;
    cpu_idle_time = 0.0;
    presented_frames = 0;
}

static void release_window_pens(void)
{
    if (!window_pens_allocated)
        return;
    for (unsigned int i = 0; i < 256; ++i)
        if (window_pens[i] >= 0)
            ReleasePen(workbench_screen->ViewPort.ColorMap, window_pens[i]);
    window_pens_allocated = FALSE;
}

static ULONG pack_window_colour(ULONG r, ULONG g, ULONG b)
{
    switch (window_format) {
    case RGBFB_R8G8B8:
    case RGBFB_A8R8G8B8: return (r << 16) | (g << 8) | b;
    case RGBFB_B8G8R8:
    case RGBFB_A8B8G8R8: return (b << 16) | (g << 8) | r;
    case RGBFB_R8G8B8A8: return (r << 24) | (g << 16) | (b << 8);
    case RGBFB_B8G8R8A8: return (b << 24) | (g << 16) | (r << 8);
    case RGBFB_B5G6R5PC:
    case RGBFB_B5G5R5PC: {
        const ULONG swap = r;
        r = b;
        b = swap;
        break;
    }
    default: break;
    }
    const int rgb565 = window_format == RGBFB_R5G6B5 ||
                       window_format == RGBFB_R5G6B5PC || window_format == RGBFB_B5G6R5PC;
    const ULONG word = rgb565 ? ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
                               : ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
    return window_format == RGBFB_R5G6B5 || window_format == RGBFB_R5G5B5
           ? word : ((word & 255) << 8) | (word >> 8);
}

static void update_window_palette(void)
{
    struct ColorMap *map = workbench_screen->ViewPort.ColorMap;
    release_window_pens();
    for (unsigned int i = 0; i < 256; ++i) {
        const ULONG red = Colours_GetR(i), green = Colours_GetG(i), blue = Colours_GetB(i);
        if (window_indexed) {
            const ULONG r = red * 0x01010101UL, g = green * 0x01010101UL, b = blue * 0x01010101UL;
            window_pens[i] = ObtainBestPen(map, r, g, b,
                                          OBP_Precision, PRECISION_IMAGE, TAG_DONE);
            LONG pen = window_pens[i];
            if (pen < 0)
                pen = FindColor(map, r, g, b, -1);
            window_palette[i] = pen >= 0 ? pen : 0;
        } else {
            window_palette[i] = pack_window_colour(red, green, blue);
        }
    }
    window_pens_allocated = window_indexed;
    window_frame_ready = FALSE;
}

void PLATFORM_PaletteUpdate(void)
{
    static unsigned long palette[1 + 256 * 3 + 1];
    unsigned int index;
    unsigned int min_luma = 256;
    unsigned int max_luma = 0;

    if (workbench_screen) {
        update_window_palette();
        return;
    }
    if (!screen)
        return;

    const unsigned int entries = 256;
    palette[0] = entries << 16;
    for (index = 0; index < entries; ++index) {
        const unsigned int luma = (77 * Colours_GetR(index) +
                                   150 * Colours_GetG(index) +
                                   29 * Colours_GetB(index)) >> 8;
        if (luma < min_luma) {
            min_luma = luma;
            cpu_background = index;
        }
        if (luma > max_luma) {
            max_luma = luma;
            cpu_foreground = index;
        }
        palette[1 + index * 3] = Colours_GetR(index) * 0x01010101UL;
        palette[2 + index * 3] = Colours_GetG(index) * 0x01010101UL;
        palette[3 + index * 3] = Colours_GetB(index) * 0x01010101UL;
    }
    /* Non-attached sprite colour 3 shares the AGA playfield palette.
       Use the odd entries for channels 2/3 and 4. */
    for (unsigned int i = 0; i < aga_hud_count; ++i) {
        unsigned int pen = 16 + (aga_hud[i]->es_SimpleSprite.num / 2) * 4 + 3;
        palette[1 + pen * 3] = 0xffffffffUL;
        palette[2 + pen * 3] = 0xffffffffUL;
        palette[3 + pen * 3] = 0xffffffffUL;
    }
    LoadRGB32(&screen->ViewPort, palette);
}

int PLATFORM_Exit(int run_monitor)
{
    (void)run_monitor;
    /* Atari800_Frame can exit() directly, so the CIA interrupt must be
       removed here, before the code it points to goes away. */
    PCPROF_Stop();
    XEBANK_Exit();
    close_aga_hud();
    if (window) {
        CloseWindow(window);
        window = NULL;
    }
    if (workbench_screen) {
        release_window_pens();
        free(window_pixels);
        window_pixels = NULL;
        UnlockPubScreen(NULL, workbench_screen);
        workbench_screen = NULL;
    }
    if (blank_pointer) {
        FreeMem(blank_pointer, BLANK_POINTER_BYTES);
        blank_pointer = NULL;
    }
    if (screen) {
        CloseScreen(screen);
        screen = NULL;
    }
    if (aga_planes) {
        FreeMem(aga_planes, AGA_PLANE_BYTES * AGA_DEPTH);
        aga_planes = NULL;
    }
    if (P96Base) {
        CloseLibrary(P96Base);
        P96Base = NULL;
    }
    if (keymap_base) {
        CloseLibrary(keymap_base);
        keymap_base = NULL;
    }
    close_timer();
    if (screen_memory) {
        FreeVec(screen_memory);
        screen_memory = NULL;
        Screen_atari = NULL;
    }
    Log_flushlog();
    return FALSE;
}

static int open_workbench_window(void)
{
    workbench_screen = LockPubScreen("Workbench");
    if (!workbench_screen)
        return FALSE;

    struct BitMap *bitmap = workbench_screen->RastPort.BitMap;
    if (!p96GetBitMapAttr(bitmap, P96BMA_ISP96))
        return FALSE;
    window_format = p96GetBitMapAttr(bitmap, P96BMA_RGBFORMAT);
    if (window_format < RGBFB_CLUT || window_format > RGBFB_B5G5R5PC)
        return FALSE;
    window_bpp = p96GetBitMapAttr(bitmap, P96BMA_BYTESPERPIXEL);
    if (window_bpp < 1 || window_bpp > 4)
        return FALSE;
    window_indexed = window_format == RGBFB_CLUT;
    window_width = AGA_WIDTH * window_scale;
    window_height = AGA_CROP * window_scale;
    window_pixels = malloc(window_width * window_height * window_bpp);
    if (!window_pixels)
        return FALSE;

    window = OpenWindowTags(NULL, WA_PubScreen, (ULONG)workbench_screen,
                           WA_InnerWidth, window_width, WA_InnerHeight, window_height,
                           WA_Title, (ULONG)"Atari800", WA_DepthGadget, TRUE,
                           WA_DragBar, TRUE, WA_CloseGadget, TRUE, WA_Activate, TRUE,
                           WA_RMBTrap, TRUE, WA_SimpleRefresh, TRUE,
                           WA_IDCMP, IDCMP_RAWKEY | IDCMP_INACTIVEWINDOW |
                                     IDCMP_CLOSEWINDOW | IDCMP_REFRESHWINDOW,
                           TAG_DONE);
    if (!window)
        return FALSE;

    if (window->Width - window->BorderLeft - window->BorderRight != window_width ||
        window->Height - window->BorderTop - window->BorderBottom != window_height)
        return FALSE;
    update_window_palette();
    return TRUE;
}

static int open_aga_display(void)
{
    aga_planes = AllocMem(AGA_PLANE_BYTES * AGA_DEPTH, MEMF_CHIP | MEMF_CLEAR);
    if (!aga_planes)
        return FALSE;
    InitBitMap(&aga_bitmap, AGA_DEPTH, AGA_WIDTH, AGA_HEIGHT);
    for (unsigned int plane = 0; plane < AGA_DEPTH; ++plane)
        aga_bitmap.Planes[plane] = aga_planes + plane * AGA_PLANE_BYTES;
    screen = OpenScreenTags(NULL, SA_DisplayID, PAL_MONITOR_ID | LORES_KEY,
                            SA_Width, AGA_WIDTH, SA_Height, AGA_HEIGHT,
                            SA_Depth, AGA_DEPTH, SA_BitMap, (ULONG)&aga_bitmap,
                            SA_ShowTitle, FALSE, TAG_DONE);
    if (!screen)
        return FALSE;
    window = OpenWindowTags(NULL, WA_CustomScreen, (ULONG)screen,
                           WA_Width, AGA_WIDTH, WA_Height, AGA_HEIGHT,
                           WA_Borderless, TRUE, WA_Activate, TRUE,
                           WA_RMBTrap, TRUE, WA_IDCMP, IDCMP_RAWKEY | IDCMP_INACTIVEWINDOW,
                           TAG_DONE);
    if (!window)
        return FALSE;
    if (blank_pointer)
        SetPointer(window, blank_pointer, 1, 16, 0, 0);
    if (show_counters)
        open_aga_hud();
    visible_width = AGA_WIDTH;
    register unsigned long w __asm("d0") = AGA_WIDTH;
    register unsigned long h __asm("d1") = AGA_CROP;
    register unsigned long y __asm("d3") = (AGA_HEIGHT - AGA_CROP) / 2;
    register unsigned long stride __asm("d5") = AGA_PLANE_BYTES;
    __asm volatile("jsr _c2p1x1_8_c5_040_init"
                   : "+r"(w), "+r"(h), "+r"(y) : "r"(stride) : "cc", "memory");
    PLATFORM_PaletteUpdate();
    return TRUE;
}

static int open_rtg_display(unsigned int width)
{
    struct List *modes = p96AllocModeListTagList(NULL);
    unsigned long mode = INVALID_ID;
    unsigned long best_area = ~0UL;
    const unsigned int min_height = Screen_HEIGHT + (width != 320 && show_counters ? CPU_MARGIN : 0);
    if (modes) {
        for (struct Node *node = modes->lh_Head; node->ln_Succ; node = node->ln_Succ) {
            const struct P96Mode *entry = (const struct P96Mode *)node;
            const unsigned long area = (unsigned long)entry->Width * entry->Height;
            if (entry->Depth == 8 && entry->Width >= width &&
                entry->Height >= min_height && area < best_area) {
                best_area = area;
                mode = entry->DisplayID;
            }
        }
        p96FreeModeList(modes);
    }
    if (mode == INVALID_ID)
        return FALSE;

    struct Screen *new_screen = OpenScreenTags(NULL, SA_DisplayID, mode, SA_Depth, 8,
                                                SA_ShowTitle, FALSE, TAG_DONE);
    if (!new_screen)
        return FALSE;
    if (new_screen->Width < width || new_screen->Height < min_height) {
        CloseScreen(new_screen);
        return FALSE;
    }

    struct Window *new_window = OpenWindowTags(NULL, WA_CustomScreen, (unsigned long)new_screen,
                                WA_Width, new_screen->Width, WA_Height, new_screen->Height,
                                WA_Borderless, TRUE, WA_Activate, TRUE,
                                WA_RMBTrap, TRUE, WA_IDCMP, IDCMP_RAWKEY | IDCMP_INACTIVEWINDOW,
                                TAG_DONE);
    if (!new_window) {
        CloseScreen(new_screen);
        return FALSE;
    }

    if (window)
        CloseWindow(window);
    if (screen)
        CloseScreen(screen);
    screen = new_screen;
    window = new_window;
    if (blank_pointer)
        SetPointer(window, blank_pointer, 1, 16, 0, 0);
    visible_width = width;
    previous_rtg_valid = FALSE;
    memset(keys_down, 0, sizeof(keys_down));
    held_raw = -1;
    INPUT_key_consol = INPUT_CONSOL_NONE;
    INPUT_key_shift = FALSE;
    hud_over_image = show_counters && screen->Height < Screen_HEIGHT + CPU_MARGIN;
    PLATFORM_PaletteUpdate();
    return TRUE;
}

int PLATFORM_RTGWidth(void)
{
    return window_scale ? AGA_WIDTH : visible_width;
}

int PLATFORM_SetRTGWidth(unsigned int width)
{
    if (experimental_aga || window_scale)
        return width == AGA_WIDTH;
    return width == visible_width || open_rtg_display(width);
}

int PLATFORM_Configure(char *option, char *parameters)
{
    if (strcmp(option, "AMIGA_RTG_MODE") != 0)
        return FALSE;
    if (strcmp(parameters, "320x240") == 0)
        visible_width = 320;
    else if (strcmp(parameters, "384x272") == 0)
        visible_width = VISIBLE_WIDTH;
    else
        return FALSE;
    return TRUE;
}

void PLATFORM_ConfigSave(FILE *fp)
{
    fprintf(fp, "AMIGA_RTG_MODE=%s\n", visible_width == 320 ? "320x240" : "384x272");
}

int PLATFORM_Initialise(int *argc, char *argv[])
{
    (void)argc;
    (void)argv;

    MEMORY_AlignStorage();
    /* Moves MEMORY_mem to page-aligned memory for MMU bank switching. */
    if (XEBANK_Initialise())
        atexit(XEBANK_Free);

    if (!Screen_atari) {
        screen_memory = AllocVec(Screen_HEIGHT * Screen_WIDTH + 15, MEMF_ANY | MEMF_CLEAR);
        if (screen_memory)
            Screen_atari = (ULONG *)(((unsigned long)screen_memory + 15) & ~15UL);
    }
    blank_pointer = AllocMem(BLANK_POINTER_BYTES, MEMF_CHIP | MEMF_CLEAR);
    keymap_base = OpenLibrary("keymap.library", 36);
    if (window_scale) {
        P96Base = OpenLibrary("Picasso96API.library", 0);
        if (P96Base && keymap_base && open_workbench_window())
            return TRUE;
        puts("Atari800 could not open the requested window on Picasso96 Workbench.");
    } else if (experimental_aga) {
        if (keymap_base && open_aga_display())
            return TRUE;
        puts("Atari800 could not open a PAL AGA screen.");
    } else {
        P96Base = OpenLibrary("Picasso96API.library", 0);
        if (P96Base && keymap_base && open_rtg_display(requested_width ? requested_width : visible_width))
            return TRUE;
        puts("Atari800 could not open an 8-bit Picasso96 screen.");
    }
    PLATFORM_Exit(FALSE);
    return FALSE;
}

#ifndef ANTIC_LINE_BUFFER
static unsigned int unchanged_rtg_prefix(const unsigned int *previous, const unsigned int *source, unsigned int end)
{
    unsigned int word = 0;
    for (; word < end; word += 4) {
        if (((previous[word] ^ source[word]) |
             (previous[word + 1] ^ source[word + 1]) |
             (previous[word + 2] ^ source[word + 2]) |
             (previous[word + 3] ^ source[word + 3])) != 0)
            break;
    }
    return word;
}
static void copy_rtg_span(unsigned int *previous, const unsigned int *pixels,
                          unsigned char *destination, unsigned int first,
                          unsigned int end, int aligned)
{
    const unsigned int offset = first * sizeof(*pixels);
    const unsigned int bytes = (end - first) * sizeof(*pixels);
    if (aligned)
        CopyMemQuick((void *)(pixels + first), destination + offset, bytes);
    else
        CopyMem((void *)(pixels + first), destination + offset, bytes);
    memcpy(previous + first, pixels + first, bytes);
}

#endif /* ANTIC_LINE_BUFFER */

static void display_aga_screen(void)
{
    const unsigned char *source = (const unsigned char *)Screen_atari
        + ((Screen_HEIGHT - AGA_CROP) / 2) * Screen_WIDTH
        + (Screen_WIDTH - AGA_WIDTH) / 2;
    for (unsigned int row = 0; row < AGA_CROP; ++row)
        memcpy((unsigned char *)aga_chunky + row * AGA_WIDTH,
               source + row * Screen_WIDTH, AGA_WIDTH);
    register void *input __asm("a0") = aga_chunky;
    register void *output __asm("a1") = aga_planes;
    __asm volatile("jsr _c2p1x1_8_c5_040"
                   : "+r"(input), "+r"(output)
                   : : "d0", "d1", "cc", "memory");
}

static void blit_workbench_window(unsigned int x, unsigned int y,
                                 unsigned int width, unsigned int height)
{
    if (!window_frame_ready)
        return;

    struct RenderInfo pixels = {0};
    pixels.Memory = window_pixels;
    pixels.BytesPerRow = window_width * window_bpp;
    pixels.RGBFormat = window_format;
    p96WritePixelArray(&pixels, x, y, window->RPort,
                       window->BorderLeft + x, window->BorderTop + y, width, height);
}

static void display_workbench_window(void)
{
    const unsigned char *source = (const unsigned char *)Screen_atari
        + ((Screen_HEIGHT - AGA_CROP) / 2) * Screen_WIDTH + (Screen_WIDTH - AGA_WIDTH) / 2;
    const unsigned int stride = window_width * window_bpp;
    unsigned char *row = window_pixels;
    const unsigned int scale = window_scale;
    unsigned int left = AGA_WIDTH, right = 0, top = AGA_CROP, bottom = 0;
    for (unsigned int y = 0; y < AGA_CROP; ++y, source += Screen_WIDTH, row += stride * scale) {
        unsigned int first = 0, end = AGA_WIDTH;
        unsigned char *previous = window_previous[y];
        if (window_frame_ready) {
            if (memcmp(previous, source, AGA_WIDTH) == 0)
                continue;
            while (previous[first] == source[first])
                ++first;
            while (previous[end - 1] == source[end - 1])
                --end;
        }
        memcpy(previous + first, source + first, end - first);
        if (first < left)
            left = first;
        if (end > right)
            right = end;
        if (y < top)
            top = y;
        bottom = y + 1;
        unsigned char *dst = row + first * scale * window_bpp;
        for (unsigned int x = first; x < end; ++x) {
            const ULONG colour = window_palette[source[x]];
            switch (window_bpp) {
            case 1:
                *dst++ = colour;
                if (scale == 2)
                    *dst++ = colour;
                break;
            case 2:
                *(UWORD *)dst = colour;
                if (scale == 2)
                    ((UWORD *)dst)[1] = colour;
                dst += 2 * scale;
                break;
            case 3:
                dst[0] = colour >> 16;
                dst[1] = colour >> 8;
                dst[2] = colour;
                if (scale == 2) {
                    dst[3] = dst[0];
                    dst[4] = dst[1];
                    dst[5] = dst[2];
                }
                dst += 3 * scale;
                break;
            case 4:
                *(ULONG *)dst = colour;
                if (scale == 2)
                    ((ULONG *)dst)[1] = colour;
                dst += 4 * scale;
                break;
            }
        }
        if (scale == 2) {
            const unsigned int offset = first * scale * window_bpp;
            memcpy(row + stride + offset, row + offset, (end - first) * scale * window_bpp);
        }
    }
    window_frame_ready = TRUE;
    if (bottom > top)
        blit_workbench_window(left * scale, top * scale,
                              (right - left) * scale, (bottom - top) * scale);
}

void PLATFORM_DisplayScreen(void)
{
    if (window_scale || experimental_aga) {
        if (window_scale)
            display_workbench_window();
        else
            display_aga_screen();
        if (show_counters)
            ++presented_frames;
        return;
    }
    const unsigned short x = (screen->Width - visible_width) / 2;
    const unsigned int margin = show_counters && !hud_over_image ? CPU_MARGIN : 0;
    const unsigned short y = margin + (screen->Height - Screen_HEIGHT - margin) / 2;
    struct BitMap *bitmap = window->RPort->BitMap;
    const unsigned char *source = (const unsigned char *)Screen_atari + (Screen_WIDTH - visible_width) / 2;
    struct RenderInfo render = {0};
    const long lock = p96LockBitMap(bitmap, (unsigned char *)&render, sizeof(render));
    const int direct = lock && render.Memory && render.RGBFormat == RGBFB_CLUT &&
                       render.BytesPerRow >= x + visible_width;
    const unsigned int hud_rows = hud_over_image ? CPU_MARGIN - y : 0;
    unsigned int hud_left = hud_over_image
        ? (screen->Width - HUD_WIDTH - 4 - x) & ~15U : visible_width;
    if (hud_left > visible_width)
        hud_left = visible_width;
#ifdef ANTIC_LINE_BUFFER
    if (direct) {
        /* ANTIC recorded which longwords of each row changed. Anything that
           writes Screen_atari behind ANTIC's back forces a full blit. */
        const int full = !previous_rtg_valid || UI_is_active || ANTIC_pal_blending ||
                         INPUT_mouse_mode == INPUT_MOUSE_PEN || INPUT_mouse_mode == INPUT_MOUSE_GUN;
        const unsigned int pitch = render.BytesPerRow;
        const unsigned int left = (Screen_WIDTH - visible_width) / 2 / 4;
        unsigned char *destination = (unsigned char *)render.Memory + y * pitch + x;
        const int aligned = (((unsigned long)source | (unsigned long)destination | pitch) & 3) == 0;
        for (unsigned int row = 0; row < Screen_HEIGHT; ++row) {
            const unsigned int limit = (row < hud_rows ? hud_left : visible_width) / 4;
            unsigned int first = 0, end = limit;
            if (!full) {
                const unsigned int dirty_first = ANTIC_dirty_first[row];
                const unsigned int dirty_end = ANTIC_dirty_end[row];
                if (dirty_first >= dirty_end)
                    goto next_row;
                first = dirty_first > left ? dirty_first - left : 0;
                end = dirty_end > left ? dirty_end - left : 0;
                if (end > limit)
                    end = limit;
            }
            if (first < end) {
                const unsigned int offset = first * 4;
                const unsigned int bytes = (end - first) * 4;
                if (aligned)
                    CopyMemQuick((void *)(source + offset), destination + offset, bytes);
                else
                    CopyMem((void *)(source + offset), destination + offset, bytes);
                if (profile) {
                    ++profile_blits;
                    profile_bytes += bytes;
                }
            }
        next_row:
            source += Screen_WIDTH;
            destination += pitch;
        }
        ANTIC_ClearDirty();
        previous_rtg_valid = TRUE;
    }
#else
    if (direct) {
        const unsigned int pitch = render.BytesPerRow;
        unsigned char *destination = (unsigned char *)render.Memory + y * pitch + x;
        const int aligned = (((unsigned long)source | (unsigned long)destination | pitch) & 3) == 0;
        for (unsigned int row = 0; row < Screen_HEIGHT; ++row) {
            unsigned int *previous = previous_rtg[row];
            const unsigned int *pixels = (const unsigned int *)source;
            unsigned int end = (row < hud_rows ? hud_left : visible_width) / sizeof(*pixels);
            unsigned int first = previous_rtg_valid ? unchanged_rtg_prefix(previous, pixels, end) : 0;
            if (first < end) {
                if (previous_rtg_valid) {
                    while (previous[first] == pixels[first])
                        ++first;
                    while (previous[end - 1] == pixels[end - 1])
                        --end;
                }
                unsigned int gap_start = end, gap_end = end;
                if (previous_rtg_valid) {
                    unsigned int run_start = first;
                    /* Skip the longest unchanged interior run of at least 32 pixels.
                       This saves one PCI write span without fragmenting dense rows. */
                    for (unsigned int word = (first + 4) & ~3U; word + 4 < end; word += 4) {
                        if (((previous[word] ^ pixels[word]) |
                             (previous[word + 1] ^ pixels[word + 1]) |
                             (previous[word + 2] ^ pixels[word + 2]) |
                             (previous[word + 3] ^ pixels[word + 3])) != 0) {
                            run_start = word + 4;
                        } else {
                            if (run_start == first)
                                run_start = word;
                            if (word + 4 - run_start >= 8 &&
                                word + 4 - run_start > gap_end - gap_start) {
                                gap_start = run_start;
                                gap_end = word + 4;
                            }
                        }
                    }
                }
                copy_rtg_span(previous, pixels, destination, first, gap_start, aligned);
                if (gap_end < end)
                    copy_rtg_span(previous, pixels, destination, gap_end, end, aligned);
            }
            source += Screen_WIDTH;
            destination += pitch;
        }
        previous_rtg_valid = TRUE;
    }
#endif /* ANTIC_LINE_BUFFER */
    if (lock)
        p96UnlockBitMap(bitmap, lock);
    if (!direct) {
        previous_rtg_valid = FALSE;
        if (hud_rows && hud_left)
            WriteChunkyPixels(window->RPort, x, y, x + hud_left - 1, y + hud_rows - 1,
                              (unsigned char *)source, Screen_WIDTH);
        WriteChunkyPixels(window->RPort, x, y + hud_rows, x + visible_width - 1,
                          y + Screen_HEIGHT - 1,
                          (unsigned char *)source + hud_rows * Screen_WIDTH, Screen_WIDTH);
    }
    if (show_counters)
        ++presented_frames;
}

static int map_amiga_character(const struct IntuiMessage *message)
{
    struct InputEvent event = {0};
    char buffer[16];
    const unsigned short qualifiers = message->Qualifier;
    event.ie_Class = IECLASS_RAWKEY;
    event.ie_Code = message->Code;
    event.ie_Qualifier = qualifiers & ~IEQUALIFIER_CONTROL;
    if (message->IAddress)
        event.ie_EventAddress = *(void **)message->IAddress;

    register struct Library *base __asm("a6") = keymap_base;
    register struct InputEvent *input __asm("a0") = &event;
    register char *output __asm("a1") = buffer;
    register void *keymap __asm("a2") = NULL;
    register long length __asm("d1") = sizeof(buffer);
    register long count __asm("d0");
    __asm volatile("jsr -42(a6)" : "=r"(count), "+r"(input), "+r"(output), "+r"(length)
                   : "r"(base), "r"(keymap) : "cc", "memory");

    if ((short)count != 1)
        return AKEY_NONE;

    static const unsigned char letters[] = {
        AKEY_a,AKEY_b,AKEY_c,AKEY_d,AKEY_e,AKEY_f,AKEY_g,AKEY_h,AKEY_i,
        AKEY_j,AKEY_k,AKEY_l,AKEY_m,AKEY_n,AKEY_o,AKEY_p,AKEY_q,AKEY_r,
        AKEY_s,AKEY_t,AKEY_u,AKEY_v,AKEY_w,AKEY_x,AKEY_y,AKEY_z
    };
    static const unsigned char digits[] = {
        AKEY_0,AKEY_1,AKEY_2,AKEY_3,AKEY_4,AKEY_5,AKEY_6,AKEY_7,AKEY_8,AKEY_9
    };
    static const unsigned char symbols[] = " !\"#$%&'()*+,-./:;<=>?@[\\]^_|";
    static const unsigned char codes[] = {
        AKEY_SPACE,AKEY_EXCLAMATION,AKEY_DBLQUOTE,AKEY_HASH,AKEY_DOLLAR,
        AKEY_PERCENT,AKEY_AMPERSAND,AKEY_QUOTE,AKEY_PARENLEFT,AKEY_PARENRIGHT,
        AKEY_ASTERISK,AKEY_PLUS,AKEY_COMMA,AKEY_MINUS,AKEY_FULLSTOP,AKEY_SLASH,
        AKEY_COLON,AKEY_SEMICOLON,AKEY_LESS,AKEY_EQUAL,AKEY_GREATER,AKEY_QUESTION,
        AKEY_AT,AKEY_BRACKETLEFT,AKEY_BACKSLASH,AKEY_BRACKETRIGHT,AKEY_CIRCUMFLEX,
        AKEY_UNDERSCORE,AKEY_BAR
    };
    const unsigned char ch = buffer[0];
    int key;
    if (ch >= 'a' && ch <= 'z')
        key = letters[ch - 'a'];
    else if (ch >= 'A' && ch <= 'Z')
        key = letters[ch - 'A'] | AKEY_SHFT;
    else if (ch >= '0' && ch <= '9')
        key = digits[ch - '0'];
    else {
        const unsigned char *symbol = ch ? (const unsigned char *)strchr((const char *)symbols, ch) : NULL;
        if (!symbol)
            return AKEY_NONE;
        key = codes[symbol - symbols];
    }
    return key | ((qualifiers & IEQUALIFIER_CONTROL) ? AKEY_CTRL : 0);
}

static int map_amiga_key(unsigned int raw, const struct IntuiMessage *message)
{
    const unsigned short q = message->Qualifier;
    switch (raw) {
    case 0x41: return AKEY_BACKSPACE;
    case 0x42: return q & (IEQUALIFIER_LSHIFT | IEQUALIFIER_RSHIFT) ? AKEY_SETTAB :
                      q & IEQUALIFIER_CONTROL ? AKEY_CLRTAB : AKEY_TAB;
    case 0x43: case 0x44: return AKEY_RETURN;
    case 0x45: return AKEY_ESCAPE;
    case 0x46: return q & (IEQUALIFIER_LSHIFT | IEQUALIFIER_RSHIFT) ? AKEY_DELETE_LINE : AKEY_DELETE_CHAR;
    case 0x4c: return AKEY_UP;
    case 0x4d: return AKEY_DOWN;
    case 0x4e: return AKEY_RIGHT;
    case 0x4f: return AKEY_LEFT;
    case 0x50: return AKEY_UI;
    case 0x54: return q & (IEQUALIFIER_LSHIFT | IEQUALIFIER_RSHIFT) ? AKEY_COLDSTART : AKEY_WARMSTART;
    case 0x55: return AKEY_HELP;
    case 0x56: return AKEY_BREAK;
    case 0x57: return AKEY_ATARI;
    case 0x58: return q & (IEQUALIFIER_LSHIFT | IEQUALIFIER_RSHIFT) ? AKEY_INSERT_LINE : AKEY_INSERT_CHAR;
    case 0x59: return AKEY_EXIT;
    case 0x5f: return AKEY_HELP;
    case 0x62: return AKEY_CAPSTOGGLE;
    default: return map_amiga_character(message);
    }
}

static int console_mask(unsigned int raw)
{
    switch (raw) {
    case 0x51: return INPUT_CONSOL_OPTION;
    case 0x52: return INPUT_CONSOL_SELECT;
    case 0x53: return INPUT_CONSOL_START;
    default: return 0;
    }
}

static int keypad_joystick(unsigned int raw)
{
    return raw == 0x0f || raw == 0x1e || raw == 0x2d || raw == 0x2f || raw == 0x3e;
}

int PLATFORM_Keyboard(void)
{
    struct IntuiMessage *message;
    if (UI_is_active)
        held_raw = -1;
    if (SetSignal(0, SIGBREAKF_CTRL_C) & SIGBREAKF_CTRL_C) {
        closing = TRUE;
        return AKEY_EXIT;
    }

    while ((message = (struct IntuiMessage *)GetMsg(window->UserPort))) {
        if (message->Class == IDCMP_CLOSEWINDOW) {
            ReplyMsg((struct Message *)message);
            closing = TRUE;
            return AKEY_EXIT;
        }
        if (message->Class == IDCMP_REFRESHWINDOW) {
            BeginRefresh(window);
            blit_workbench_window(0, 0, window_width, window_height);
            EndRefresh(window, TRUE);
            ReplyMsg((struct Message *)message);
            continue;
        }
        if (message->Class == IDCMP_INACTIVEWINDOW) {
            memset(keys_down, 0, sizeof(keys_down));
            held_raw = -1;
            INPUT_key_consol = INPUT_CONSOL_NONE;
            INPUT_key_shift = FALSE;
            ReplyMsg((struct Message *)message);
            continue;
        }

        const unsigned int raw = message->Code & 0x7f;
        const int down = !(message->Code & IECODE_UP_PREFIX);
        const int repeat = down && (message->Qualifier & IEQUALIFIER_REPEAT);
        /* Keypad * restarts the PC profile, e.g. once the game is running. */
        if (pc_profile && raw == 0x5d) {
            if (down && !repeat)
                PCPROF_Reset();
            ReplyMsg((struct Message *)message);
            continue;
        }
        const int mask = console_mask(raw);
        INPUT_key_shift = !!(message->Qualifier & (IEQUALIFIER_LSHIFT | IEQUALIFIER_RSHIFT));
        if (repeat) {
            /* Only cursor navigation repeats in the menu. A repeat left
               in the queue after loss of focus must not start a press. */
            int key = AKEY_NONE;
            if (UI_is_active && keys_down[raw] && raw >= 0x4c && raw <= 0x4f)
                key = map_amiga_key(raw, message);
            ReplyMsg((struct Message *)message);
            if (key != AKEY_NONE)
                return key;
            continue;
        }
        const int new_press = down && !keys_down[raw];
        keys_down[raw] = down;
        if (mask) {
            if (down)
                INPUT_key_consol &= ~mask;
            else
                INPUT_key_consol |= mask;
            ReplyMsg((struct Message *)message);
            if (new_press)
                break;
            continue;
        }
        if (new_press && (!keypad_joystick(raw) || UI_is_active)) {
            const int key = map_amiga_key(raw, message);
            if (key >= 0 && !UI_is_active) {
                held_raw = raw;
                held_atari = key;
            }
            ReplyMsg((struct Message *)message);
            if (key != AKEY_NONE)
                return key;
            continue;
        }

        if (!down && held_raw == (int)raw)
            held_raw = -1;
        ReplyMsg((struct Message *)message);
        if (new_press && keypad_joystick(raw))
            break;
    }
    return held_raw >= 0 ? held_atari : AKEY_NONE;
}

int PLATFORM_PORT(int num)
{
    if (num != 0)
        return 0xff;

    /* JOY1DAT is the Amiga's second controller port, normally the joystick. */
    const unsigned short position = *(volatile unsigned short *)0xdff00c;
    const unsigned short vertical = position ^ (position >> 1);
    unsigned int stick = INPUT_STICK_CENTRE;
    if ((vertical & 0x0100) || keys_down[0x3e]) stick &= INPUT_STICK_FORWARD;
    if ((vertical & 0x0001) || keys_down[0x1e]) stick &= INPUT_STICK_BACK;
    if ((position & 0x0200) || keys_down[0x2d]) stick &= INPUT_STICK_LEFT;
    if ((position & 0x0002) || keys_down[0x2f]) stick &= INPUT_STICK_RIGHT;
    return 0xf0 | stick;
}

int PLATFORM_TRIG(int num)
{
    /* CIA-A port A bit 7 is the second port's active-low fire button. */
    return num != 0 || (!keys_down[0x0f] && (*(volatile unsigned char *)0xbfe001 & 0x80));
}

static int read_workbench_tooltypes(char **args, char **paths)
{
    int count = 1;
    if (_WBenchMsg->sm_NumArgs < 1)
        return count;

    const struct WBArg *program = &_WBenchMsg->sm_ArgList[0];
    IconBase = OpenLibrary("icon.library", 36);
    if (!IconBase)
        return count;

    BPTR previous_dir = CurrentDir(program->wa_Lock);
    struct DiskObject *icon = GetDiskObject(program->wa_Name);
    CurrentDir(previous_dir);
    if (icon) {
        if (icon->do_ToolTypes) {
            show_counters = FindToolType(icon->do_ToolTypes, "NOCOUNTERS") == NULL;
            Atari800_use_ahi = FindToolType(icon->do_ToolTypes, "AHI") != NULL;
            experimental_aga = FindToolType(icon->do_ToolTypes, "AGA") != NULL;
            const char *scale = FindToolType(icon->do_ToolTypes, "WINDOW");
            if (scale)
                window_scale = strcmp(scale, "2") == 0 ? 2 : 1;

            static const struct { const char *name; char *option; } machines[] = {
                {"800", "-atari"}, {"1200XL", "-1200"}, {"XL", "-xl"},
                {"800XL", "-xl"}, {"XE", "-xe"}, {"130XE", "-xe"},
                {"320XE", "-320xe"}, {"RAMBO", "-rambo"}, {"576XE", "-576xe"},
                {"1088XE", "-1088xe"}, {"XEGS", "-xegs"}, {"5200", "-5200"}
            };
            const char *machine = FindToolType(icon->do_ToolTypes, "MACHINE");
            if (machine) {
                for (unsigned int i = 0; i < sizeof(machines) / sizeof(machines[0]); ++i) {
                    if (Stricmp(machine, machines[i].name) == 0) {
                        args[count++] = machines[i].option;
                        break;
                    }
                }
            }

            const char *basic = FindToolType(icon->do_ToolTypes, "BASIC");
            if (basic) {
                if (Stricmp(basic, "ON") == 0)
                    args[count++] = "-basic";
                else if (Stricmp(basic, "OFF") == 0)
                    args[count++] = "-nobasic";
            }

            static const char *const keys[] = {"RUN", "CART"};
            static char *const options[] = {"-run", "-cart"};
            for (unsigned int i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
                const char *path = FindToolType(icon->do_ToolTypes, keys[i]);
                if (path && *path) {
                    paths[i] = strdup(path);
                    if (paths[i]) {
                        args[count++] = options[i];
                        args[count++] = paths[i];
                    }
                }
            }
        }
        FreeDiskObject(icon);
    }
    CloseLibrary(IconBase);
    return count;
}

int main(int argc, char **argv)
{
#ifdef AMIGA_SMOKE_FRAMES
    int frames = 0;
#endif

    /* Program name, MACHINE and BASIC flags, RUN and CART pairs, NULL. */
    char *wb_args[8] = {"Atari800-RTG"};
    char *wb_paths[2] = {NULL, NULL};
    if (_WBenchMsg) {
        argc = read_workbench_tooltypes(wb_args, wb_paths);
        argv = wb_args;
    }
    for (int i = 1; i < argc; ++i) {
        const int wide = strcmp(argv[i], "-rtg384") == 0;
        if (strcmp(argv[i], "-help") == 0) {
            puts("  -nocounters         Hide the CPU and FPS counters");
            puts("  -window             Workbench window at 320x192");
            puts("  -window2x           Workbench window at 640x384");
            puts("  -ahi                AHI Direct using Unit 0 (mono)");
            puts("  -aga                256-colour PAL AGA video");
            puts("  -profile            Print emulation and blit times every 2 seconds");
            puts("  -pcprof             Sample the PC and write T:Atari800.pcprof at exit;");
            puts("                      keypad * restarts the sampling");
        }
        if (strcmp(argv[i], "-nocounters") == 0)
            show_counters = FALSE;
        else if (strcmp(argv[i], "-window") == 0)
            window_scale = 1;
        else if (strcmp(argv[i], "-window2x") == 0)
            window_scale = 2;
        else if (strcmp(argv[i], "-ahi") == 0)
            Atari800_use_ahi = TRUE;
        else if (strcmp(argv[i], "-aga") == 0)
            experimental_aga = TRUE;
        else if (strcmp(argv[i], "-profile") == 0)
            profile = Atari800_profile = TRUE;
        else if (strcmp(argv[i], "-pcprof") == 0)
            pc_profile = TRUE;
        else if (wide || strcmp(argv[i], "-rtg320") == 0)
            requested_width = wide ? VISIBLE_WIDTH : 320;
        else
            continue;

        memmove(&argv[i], &argv[i + 1], (argc - i) * sizeof(argv[0]));
        --argc;
        --i;
    }
    open_timer();
    if (!Atari800_Initialise(&argc, argv)) {
        close_timer();
        free(wb_paths[0]);
        free(wb_paths[1]);
        return 0;
    }

    if (pc_profile && !PCPROF_Start())
        pc_profile = FALSE;
    if (show_counters) {
        MEMORY_GetCharset(hud_charset);
        cpu_sample_start = Util_time();
    }
    while (!closing) {
        INPUT_key_code = PLATFORM_Keyboard();
        if (closing)
            break;
        if (profile) {
            const double t0 = PLATFORM_Time();
            Atari800_Frame();
            const double t1 = PLATFORM_Time();
            if (Atari800_display_screen)
                PLATFORM_DisplayScreen();
            const double t2 = PLATFORM_Time();
            profile_emulation += t1 - t0;
            profile_video += t2 - t1;
            ++profile_frames;
            if (profile_start == 0.0)
                profile_start = t0;
            else if (t2 - profile_start >= 2.0) {
                const unsigned int drawn = Atari800_profile_count[0];
                const unsigned int skipped = Atari800_profile_count[1];
                printf("frames %u: emulation %.2f ms, video %.2f ms, blits %u (%lu bytes) per frame\n",
                       profile_frames, 1000.0 * profile_emulation / profile_frames,
                       1000.0 * profile_video / profile_frames,
                       profile_blits / profile_frames, profile_bytes / profile_frames);
                printf("  XE bank switches %lu per frame (%s)\n", (MEMORY_bank_switches - profile_bank_switches) / profile_frames,
                       XEBANK_Active() ? "MMU remapped" : "copied");
                profile_bank_switches = MEMORY_bank_switches;
                printf("  6502 busy-wait cycles skipped %lu per frame\n",
                       (CPU_idle_cycles_skipped - profile_idle_skipped) / profile_frames);
                profile_idle_skipped = CPU_idle_cycles_skipped;
#ifdef ANTIC_LINE_SKIP
                printf("  ANTIC lines skipped (inputs unchanged) %lu per frame\n",
                       (ANTIC_lines_skipped - profile_lines_skipped) / profile_frames);
                profile_lines_skipped = ANTIC_lines_skipped;
#endif
                printf("  ANTIC_Frame drawn %.2f ms (%u), skipped %.2f ms (%u); POKEY+sound %.2f ms; rest %.2f ms\n",
                       drawn ? 1000.0 * Atari800_profile_time[0] / drawn : 0.0, drawn,
                       skipped ? 1000.0 * Atari800_profile_time[1] / skipped : 0.0, skipped,
                       1000.0 * Atari800_profile_time[2] / profile_frames,
                       1000.0 * (profile_emulation - Atari800_profile_time[0] -
                                 Atari800_profile_time[1] - Atari800_profile_time[2]) / profile_frames);
                Atari800_profile_time[0] = Atari800_profile_time[1] = Atari800_profile_time[2] = 0.0;
                Atari800_profile_count[0] = Atari800_profile_count[1] = 0;
                profile_start = t2;
                profile_emulation = profile_video = 0.0;
                profile_frames = profile_blits = 0;
                profile_bytes = 0;
            }
        } else {
            Atari800_Frame();
            if (Atari800_display_screen)
                PLATFORM_DisplayScreen();
        }
        if (!Atari800_turbo || Atari800_turbo_speed != 0)
            Atari800_Sync();
        if (show_counters)
            update_cpu_meter();
#ifdef AMIGA_SMOKE_FRAMES
        if (++frames == AMIGA_SMOKE_FRAMES) {
            Paula_Report();
            printf("Rendered %d Atari800 frames\n", frames);
            break;
        }
#endif
    }

    Atari800_Exit(FALSE);
    free(wb_paths[0]);
    free(wb_paths[1]);
    return 0;
}





















