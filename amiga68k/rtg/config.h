#define HAVE_ATEXIT 1
#define HAVE_CHMOD 1
#define HAVE_CLOCK 1
#define HAVE_DIRENT_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_FDOPEN 1
#define HAVE_FFLUSH 1
#define HAVE_FLOOR 1
#define HAVE_FSTAT 1
#define HAVE_GETCWD 1
#define HAVE_GETTIMEOFDAY 1
#define HAVE_INTTYPES_H 1
#define HAVE_LOCALTIME 1
#define HAVE_MEMMOVE 1
#define HAVE_MEMSET 1
#define HAVE_MKDIR 1
#define HAVE_MKTEMP 1
#define HAVE_MODF 1
#define HAVE_OPENDIR 1
#define HAVE_RENAME 1
#define HAVE_REWIND 1
#define HAVE_RMDIR 1
#define HAVE_SIGNAL 1
#define HAVE_SIGNAL_H 1
#define HAVE_SNPRINTF 1
#define HAVE_STAT 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRCASECMP 1
#define HAVE_STRCHR 1
#define HAVE_STRDUP 1
#define HAVE_STRERROR 1
#define HAVE_STRINGS_H 1
#define HAVE_STRING_H 1
#define HAVE_STRRCHR 1
#define HAVE_STRSTR 1
#define HAVE_STRTOL 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_TIME 1
#define HAVE_TIME_H 1
#define HAVE_TMPFILE 1
#define HAVE_TMPNAM 1
#define HAVE_UNISTD_H 1
#define HAVE_UNLINK 1
#define HAVE_USLEEP 1
#define HAVE_VPRINTF 1
#define HAVE_VSNPRINTF 1
#define RETSIGTYPE void
#define STDC_HEADERS 1
#define TIME_WITH_SYS_TIME 1
#define WORDS_BIGENDIAN 1
#define EMUOS_ALTIRRA 1
#define VERSION "7.3.1"
#define PACKAGE_VERSION "7.3.1"
#define DEFAULT_CFG_NAME "Atari800.cfg"
#define NEW_CYCLE_EXACT 1
#define SUPPORTS_PLATFORM_PALETTEUPDATE 1

#define SUPPORTS_PLATFORM_SLEEP 1
#define SUPPORTS_PLATFORM_TIME 1
#define SOUND 1
#define SOUND_GAIN 2
#define AMIGA_PAULA 1
#define AMIGA_RTG_FRAME_SYNC 1
#define SUPPORTS_PLATFORM_CONFIGURE 1
#define SUPPORTS_PLATFORM_CONFIGSAVE 1

/* 68060 performance options. */
/* The 68060 handles misaligned word/long accesses in hardware, so ANTIC can
   test 4 PMG bytes and draw 8 background pixels with single long accesses. */
#define WORDS_UNALIGNED_OK 1
/* ANTIC draws each scanline into a cache-resident buffer and commits only the
   changed span to Screen_atari, recording it for the RTG blit. */
#define ANTIC_LINE_BUFFER 1
#define ANTIC_LINE_SKIP 1
/* PORTB bank and ROM switching copies by 16-byte longword blocks instead of
   libnix memcpy (exec CopyMem). */
#define AMIGA_FAST_BANKCOPY 1
/* XE banks are switched by remapping memory with mmu.library when it is
   available (amiga68k/xebank.c); MEMORY_mem becomes a pointer. */
#define MEMORY_BANK_REMAP 1
