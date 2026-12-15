/* XE bank switching through the 68060 MMU, for the Amiga port.

   The 130XE and larger machines switch 16 KB banks into 0x4000-0x7fff with
   PORTB. Atari800 implements that by copying 32 KB per switch, and games
   such as Prince of Persia switch many times per frame. Here the window of
   MEMORY_mem is instead mapped onto the bank's storage, through
   mmu.library's indirect page descriptors (MAPP_INDIRECT): a switch rewrites
   the descriptors of the window's pages with SetIndirectArray().

   This follows mmu.library's IndirectTest example and only changes the
   mapping of pages this program allocated. Without mmu.library, with an
   MMU page size that does not divide 16 KB, or if any step fails, nothing
   is remapped and memory.c copies as before. */
#include <exec/memory.h>
#include <exec/tasks.h>
#include <utility/tagitem.h>
#include <proto/exec.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "config.h"
#include "atari.h"
#include "log.h"
#include "memory.h"
#include "platform.h"
#include "xebank.h"

/* From mmu/context.h, mmu/mmutags.h and mmu/descriptor.h of the MMU
   library developer kit (NDK 3.2 MuManual). */
#define MAPP_USED         (1UL << 3)
#define MAPP_MODIFIED     (1UL << 4)
#define MAPP_INDIRECT     (1UL << 22)
#define MAPTAG_DESCRIPTOR (TAG_USER + 0x03e00000 + 4)
#define BAD_DESCRIPTOR    3

static struct Library *MMUBase;
static void *context;
static unsigned long page_size;


#ifdef XEBANK_DIAG
/* Diagnostic log written straight to disk with dos.library, closed and
   reopened every few lines so that it survives a crash or reboot. */
#include <dos/dos.h>
#include <proto/dos.h>
#include <stdarg.h>
#define DIAG_FILE "DH3:Atari800/claude/xediag.txt"
static BPTR diag_fh;
static unsigned long diag_lines;
void XEBANK_Diag(const char *fmt, ...)
{
	char line[200];
	va_list ap;
	if (diag_lines > 400000)
		return;
	if (diag_fh == 0) {
		diag_fh = Open(DIAG_FILE, diag_lines ? MODE_OLDFILE : MODE_NEWFILE);
		if (diag_fh == 0)
			return;
		Seek(diag_fh, 0, OFFSET_END);
	}
	va_start(ap, fmt);
	vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	Write(diag_fh, line, strlen(line));
	if (++diag_lines % 64 == 0) {
		Close(diag_fh);
		diag_fh = 0;
	}
}
void XEBANK_DiagClose(void)
{
	if (diag_fh) {
		Close(diag_fh);
		diag_fh = 0;
	}
}
#define DIAG(...) XEBANK_Diag(__VA_ARGS__)
#else
#define DIAG(...) ((void) 0)
#endif

/* mmu.library calls (offsets from mmu_lib.fd). */
static void *mmu_CurrentContext(struct Task *task)
{
	register void *d0 __asm("d0");
	register struct Task *a1 __asm("a1") = task;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -240(a6)" : "=r"(d0), "+r"(a1) : "r"(a6) : "d1", "a0", "cc", "memory");
	return d0;
}

static unsigned long mmu_GetPageSize(void *ctx)
{
	register unsigned long d0 __asm("d0");
	register void *a0 __asm("a0") = ctx;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -48(a6)" : "=r"(d0), "+r"(a0) : "r"(a6) : "d1", "a1", "cc", "memory");
	return d0;
}

static unsigned long mmu_PhysicalLocation(void *ctx, void **address, unsigned long *length)
{
	register unsigned long d0 __asm("d0");
	register void *d1 __asm("d1") = ctx;
	register void **a0 __asm("a0") = address;
	register unsigned long *a1 __asm("a1") = length;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -258(a6)" : "=r"(d0), "+r"(d1), "+r"(a0), "+r"(a1) : "r"(a6) : "cc", "memory");
	return d0;
}

static void mmu_Lock(void *ctx, int offset)
{
	register void *a0 __asm("a0") = ctx;
	register struct Library *a6 __asm("a6") = MMUBase;
	if (offset == -72)
		__asm volatile("jsr -72(a6)" : "+r"(a0) : "r"(a6) : "d0", "d1", "a1", "cc", "memory");
	else
		__asm volatile("jsr -78(a6)" : "+r"(a0) : "r"(a6) : "d0", "d1", "a1", "cc", "memory");
}
#define mmu_LockMMUContext(ctx)   mmu_Lock((ctx), -72)
#define mmu_UnlockMMUContext(ctx) mmu_Lock((ctx), -78)

static void *mmu_GetMapping(void *ctx)
{
	register void *d0 __asm("d0");
	register void *a0 __asm("a0") = ctx;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -36(a6)" : "=r"(d0), "+r"(a0) : "r"(a6) : "d1", "a1", "cc", "memory");
	return d0;
}

static void mmu_ListCall(void *ctx, void *list, int offset)
{
	register void *a0 __asm("a0") = ctx;
	register void *a1 __asm("a1") = list;
	register struct Library *a6 __asm("a6") = MMUBase;
	if (offset == -42)
		__asm volatile("jsr -42(a6)" : "+r"(a0), "+r"(a1) : "r"(a6) : "d0", "d1", "cc", "memory");
	else
		__asm volatile("jsr -228(a6)" : "+r"(a0), "+r"(a1) : "r"(a6) : "d0", "d1", "cc", "memory");
}
#define mmu_ReleaseMapping(ctx, list)  mmu_ListCall((ctx), (list), -42)
#define mmu_SetPropertyList(ctx, list) mmu_ListCall((ctx), (list), -228)

static int mmu_SetPropertiesA(void *ctx, unsigned long flags, unsigned long mask,
                              unsigned long lower, unsigned long size, struct TagItem *tags)
{
	register unsigned long d0 __asm("d0") = size;
	register void *a0 __asm("a0") = ctx;
	register unsigned long d1 __asm("d1") = flags;
	register unsigned long d2 __asm("d2") = mask;
	register unsigned long a1 __asm("a1") = lower;
	register struct TagItem *a2 __asm("a2") = tags;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -84(a6)" : "+r"(d0), "+r"(a0), "+r"(d1), "+r"(a1) : "r"(d2), "r"(a2), "r"(a6) : "cc", "memory");
	return (int) d0;
}

static int mmu_RebuildTree(void *ctx)
{
	register unsigned long d0 __asm("d0");
	register void *a0 __asm("a0") = ctx;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -96(a6)" : "=r"(d0), "+r"(a0) : "r"(a6) : "d1", "a1", "cc", "memory");
	return (int) d0;
}

static unsigned long mmu_BuildIndirect(void *ctx, unsigned long address, unsigned long props)
{
	register unsigned long d0 __asm("d0") = address;
	register void *a0 __asm("a0") = ctx;
	register unsigned long d1 __asm("d1") = props;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -336(a6)" : "+r"(d0), "+r"(a0), "+r"(d1) : "r"(a6) : "a1", "cc", "memory");
	return d0;
}

static void mmu_SetIndirect(unsigned long *destination, unsigned long logical, unsigned long descriptor)
{
	register unsigned long d0 __asm("d0") = descriptor;
	register unsigned long *a0 __asm("a0") = destination;
	register unsigned long a1 __asm("a1") = logical;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -342(a6)" : "+r"(d0), "+r"(a0), "+r"(a1) : "r"(a6) : "d1", "cc", "memory");
}

static void mmu_SetIndirectArray(unsigned long *destination, const unsigned long *descriptors, unsigned long number)
{
	register unsigned long d0 __asm("d0") = number;
	register unsigned long *a0 __asm("a0") = destination;
	register const unsigned long *a1 __asm("a1") = descriptors;
	register struct Library *a6 __asm("a6") = MMUBase;
	__asm volatile("jsr -372(a6)" : "+r"(d0), "+r"(a0), "+r"(a1) : "r"(a6) : "d1", "cc", "memory");
}

/* Page-aligned blocks: AllocMem() with room to align, freed with the raw
   pointer and size. */
struct block {
	void *raw;
	unsigned long size;
};

static void *alloc_aligned(struct block *b, unsigned long size, unsigned long align)
{
	b->size = size + align;
	b->raw = AllocMem(b->size, MEMF_FAST | MEMF_CLEAR);
	if (b->raw == NULL)
		b->raw = AllocMem(b->size, MEMF_ANY | MEMF_CLEAR);
	if (b->raw == NULL)
		return NULL;
	return (void *) (((unsigned long) b->raw + align - 1) & ~(align - 1));
}

static void free_block(struct block *b)
{
	if (b->raw)
		FreeMem(b->raw, b->size);
	b->raw = NULL;
}

static struct block mem_block, bank_block;
static unsigned long align_for_banks = 16;

/* Remapping state */
static int active;
static unsigned long pages;        /* MMU pages per 16 KB */
static unsigned long *descriptors; /* the pages' hardware descriptors, logical */
static void *descriptors_raw;      /* AllocMem()ed block holding them */
static UBYTE *window_logical;
static unsigned long *descriptors_phys;
static unsigned long descriptors_size;
static unsigned long *values;      /* (1 + banks) * pages precomputed descriptors */
static unsigned long values_size;
static void *saved_mapping;
static int active_banks;

int XEBANK_Initialise(void)
{
	UBYTE *mem;

	MMUBase = OpenLibrary("mmu.library", 46);
	if (MMUBase == NULL) {
		Log_print("XE banks: no mmu.library V46, banks are copied");
		return FALSE;
	}
	context = mmu_CurrentContext(NULL);
	page_size = mmu_GetPageSize(context);
	if (context == NULL || page_size == 0 || page_size > 0x4000 || (0x4000 % page_size) != 0) {
		Log_print("XE banks: MMU page size %lu unsuitable, banks are copied", page_size);
		CloseLibrary(MMUBase);
		MMUBase = NULL;
		return FALSE;
	}
	/* MEMORY_mem in pages of its own, so the window pages can be remapped */
	mem = alloc_aligned(&mem_block, 65536 + 2, page_size);
	if (mem == NULL) {
		CloseLibrary(MMUBase);
		MMUBase = NULL;
		return FALSE;
	}
	memcpy(mem, MEMORY_mem, 65536 + 2);
	MEMORY_mem = mem;
	DIAG("init page %lu MEMORY_mem %p raw %p size %lu\n", page_size, mem, mem_block.raw, mem_block.size);
	align_for_banks = page_size;
	return TRUE;
}

void XEBANK_Exit(void)
{
	MEMORY_BankRemapExit();
	/* MEMORY_mem and the banks may still be read until the program ends;
	   free them in XEBANK_Free from an atexit handler. */
}

void XEBANK_Free(void)
{
	MEMORY_BankRemapExit();
#ifdef XEBANK_DIAG
	XEBANK_DiagClose();
#endif
	free_block(&bank_block);
	if (mem_block.raw) {
		free_block(&mem_block);
	}
	if (MMUBase) {
		CloseLibrary(MMUBase);
		MMUBase = NULL;
	}
}

UBYTE *PLATFORM_AllocBankMemory(ULONG size)
{
	UBYTE *banks;
	DIAG("AllocBankMemory %lu\n", size);
	free_block(&bank_block);
	banks = alloc_aligned(&bank_block, size, align_for_banks);
	if (banks == NULL) {
		Atari800_ErrExit();
		printf("Fatal error: out of memory\n");
		exit(1);
	}
	return banks;
}

void PLATFORM_FreeBankMemory(UBYTE *memory, ULONG size)
{
	(void) memory;
	(void) size;
	DIAG("FreeBankMemory %p %lu\n", memory, size);
	free_block(&bank_block);
}

/* Hardware descriptor for the page at logical address, or BAD_DESCRIPTOR. */
static unsigned long descriptor_for(unsigned long logical)
{
	void *physical = (void *) logical;
	unsigned long length = page_size;
	unsigned long props = mmu_PhysicalLocation(context, &physical, &length);
	if (physical == NULL || length < page_size)
		return BAD_DESCRIPTOR;
	return mmu_BuildIndirect(context, (unsigned long) physical, props | MAPP_USED | MAPP_MODIFIED);
}

static void release_tables(void)
{
	if (descriptors_raw)
		FreeMem(descriptors_raw, descriptors_size);
	descriptors_raw = NULL;
	if (values)
		FreeMem(values, values_size);
	descriptors = NULL;
	values = NULL;
}

/* Puts the window's pages' descriptors in place. */
static void install(const unsigned long *v)
{
#ifdef XEBANK_SINGLE
	unsigned long i;
	for (i = 0; i < pages; i++)
		mmu_SetIndirect(descriptors_phys + i, (unsigned long) window_logical + i * page_size, v[i]);
#else
	mmu_SetIndirectArray(descriptors_phys, v, pages);
#endif
}

#ifdef XEBANK_STARTLOG
#include <dos/dos.h>
#include <proto/dos.h>
static void start_log(UBYTE *window, UBYTE *banks, int num_banks)
{
	char line[300];
	BPTR fh = Open("DH3:Atari800/claude/xestart.txt", MODE_NEWFILE);
	if (fh) {
		snprintf(line, sizeof(line), "window %p banks %p num %d page %lu pages %lu raw %p desc %p phys %p values %p v0 %08lx v1 %08lx\n",
		         window, banks, num_banks, page_size, pages, descriptors_raw, descriptors, descriptors_phys, values,
		         values[0], values[pages]);
		Write(fh, line, strlen(line));
		Close(fh);
	}
}
#endif

int PLATFORM_BankRemapStart(UBYTE *window, UBYTE *banks, int num_banks)
{
	unsigned long length;
	unsigned long i;
	int bank;
	int ok = TRUE;

	DIAG("BankRemapStart window %p banks %p num %d active %d\n", window, banks, num_banks, active);
	if (MMUBase == NULL || active)
		return FALSE;
	pages = 0x4000 / page_size;

	/* Descriptor slots in cache lines of their own: 16-byte aligned, and
	   nothing else of ours or anyone's shares their lines. The block is
	   cleared and pushed out of the data cache before the library writes
	   the descriptors, so no stale dirty line can be written back over
	   them later. */
	descriptors_size = ((pages * sizeof(unsigned long) + 15) & ~15UL) + 32;
	descriptors_raw = AllocMem(descriptors_size, MEMF_PUBLIC | MEMF_CLEAR);
	descriptors = descriptors_raw ?
		(unsigned long *) (((unsigned long) descriptors_raw + 15) & ~15UL) : NULL;
	if (descriptors_raw)
		CacheClearE(descriptors_raw, descriptors_size, CACRF_ClearD);
	values_size = (1 + num_banks) * pages * sizeof(unsigned long);
	values = AllocMem(values_size, MEMF_PUBLIC | MEMF_CLEAR);
	if (descriptors == NULL || values == NULL) {
		release_tables();
		return FALSE;
	}
	descriptors_phys = descriptors;
	length = pages * sizeof(unsigned long);
	mmu_PhysicalLocation(context, (void **) &descriptors_phys, &length);
	if (descriptors_phys == NULL || length < pages * sizeof(unsigned long)) {
		release_tables();
		return FALSE;
	}

	/* values[0..pages): the window's own pages; then each bank's pages */
	for (i = 0; i < pages && ok; i++)
		ok = (values[i] = descriptor_for((unsigned long) window + i * page_size)) != BAD_DESCRIPTOR;
	for (bank = 0; bank < num_banks && ok; bank++)
		for (i = 0; i < pages && ok; i++)
			ok = (values[(1 + bank) * pages + i] =
			      descriptor_for((unsigned long) banks + bank * 0x4000 + i * page_size)) != BAD_DESCRIPTOR;
	if (!ok) {
		Log_print("XE banks: no page descriptors, banks are copied");
		release_tables();
		return FALSE;
	}

	mmu_LockMMUContext(context);
	/* Backup of the memory map, only to undo the SetProperties() calls
	   below if one of them or RebuildTree() fails: SetPropertyList()
	   cannot undo anything once RebuildTree() has succeeded. */
	saved_mapping = mmu_GetMapping(context);
	if (saved_mapping == NULL) {
		mmu_UnlockMMUContext(context);
		release_tables();
		return FALSE;
	}
	window_logical = window;
	install(values);
	for (i = 0; i < pages && ok; i++) {
		struct TagItem tags[2];
		tags[0].ti_Tag = MAPTAG_DESCRIPTOR;
		tags[0].ti_Data = (ULONG) (descriptors_phys + i);
		tags[1].ti_Tag = TAG_DONE;
		tags[1].ti_Data = 0;
		ok = mmu_SetPropertiesA(context, MAPP_INDIRECT, MAPP_INDIRECT,
		                        (unsigned long) window + i * page_size, page_size, tags);
	}
	if (ok)
		ok = mmu_RebuildTree(context);
	if (!ok)
		mmu_SetPropertyList(context, saved_mapping);
	mmu_ReleaseMapping(context, saved_mapping);
	saved_mapping = NULL;
	if (!ok) {
		mmu_RebuildTree(context);
		mmu_UnlockMMUContext(context);
		release_tables();
		Log_print("XE banks: MMU setup failed, banks are copied");
		return FALSE;
	}
	mmu_UnlockMMUContext(context);
	active = TRUE;
	active_banks = num_banks;
#ifdef XEBANK_STARTLOG
	start_log(window, banks, num_banks);
#endif
	DIAG("start window %p banks %p num %d page %lu pages %lu desc %p phys %p values %p\n",
	     window, banks, num_banks, page_size, pages, descriptors, descriptors_phys, values);
	for (i = 0; i < (1 + num_banks) * pages; i++)
		DIAG(" v[%lu]=%08lx\n", i, values[i]);
	return TRUE;
}

void PLATFORM_BankRemap(int bank)
{
	DIAG("remap %d\n", bank);
	if (bank < -1 || bank >= active_banks) {
		DIAG("BAD BANK %d (banks %d)\n", bank, active_banks);
		return;
	}
	if (active)
		install(values + (1 + bank) * pages);
}

void PLATFORM_BankRemapStop(void)
{
	struct TagItem done[1];
	unsigned long i;
	DIAG("BankRemapStop active %d\n", active);
	if (!active)
		return;
	/* As mmu.library's IndirectTest: the window's own pages back in the
	   descriptors, then the pages made ordinary again with SetProperties()
	   and RebuildTree(), before the descriptors' memory is freed. */
	done[0].ti_Tag = TAG_DONE;
	done[0].ti_Data = 0;
	mmu_LockMMUContext(context);
	install(values);
	for (i = 0; i < pages; i++)
		if (!mmu_SetPropertiesA(context, 0, MAPP_INDIRECT,
		                        (unsigned long) window_logical + i * page_size, page_size, done))
			Log_print("XE banks: SetProperties failed restoring page %lu", i);
	if (!mmu_RebuildTree(context))
		Log_print("XE banks: RebuildTree failed restoring the MMU table");
	mmu_UnlockMMUContext(context);
	release_tables();
	active = FALSE;
	active_banks = 0;
	DIAG("stopped\n");
}

int XEBANK_Active(void)
{
	return active;
}
