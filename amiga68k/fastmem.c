/* memcpy() and memset() for the 68060 build.

   libnix's memcpy() hands every copy to exec's CopyMem(). That is fine for
   big blocks, but the emulator makes thousands of small copies per frame
   (ANTIC fetches 40-48 screen bytes per mode line, draw_partial_scanline()
   saves and restores a few words around every line), and for those the
   library call costs more than the copy: profiling Prince of Persia showed
   CopyMem() and memcpy() at about 7 % of all samples.

   These versions copy inline with longwords. The 68060 handles misaligned
   longword accesses in hardware, so only the destination is aligned. They
   replace libnix's because object files are linked before the library. */

/* Keep GCC from turning the loops below back into memcpy/memset calls. */
#pragma GCC optimize ("no-tree-loop-distribute-patterns")

#include <stddef.h>

typedef unsigned int u32; /* 32 bits */

void *memcpy(void *dst, const void *src, size_t n)
{
	unsigned char *d = (unsigned char *) dst;
	const unsigned char *s = (const unsigned char *) src;

	if (n >= 16) {
		while ((unsigned long) d & 3) {
			*d++ = *s++;
			n--;
		}
		{
			u32 *dl = (u32 *) d;
			const u32 *sl = (const u32 *) s;
			size_t blocks = n >> 4; /* at least 0: n >= 13 after aligning */
			while (blocks--) {
				u32 a = sl[0], b = sl[1], c = sl[2], e = sl[3];
				dl[0] = a;
				dl[1] = b;
				dl[2] = c;
				dl[3] = e;
				sl += 4;
				dl += 4;
			}
			if (n & 8) {
				u32 a = sl[0], b = sl[1];
				dl[0] = a;
				dl[1] = b;
				sl += 2;
				dl += 2;
			}
			if (n & 4)
				*dl++ = *sl++;
			d = (unsigned char *) dl;
			s = (const unsigned char *) sl;
		}
		n &= 3;
	}
	else {
		while (n >= 4) {
			*(u32 *) d = *(const u32 *) s;
			d += 4;
			s += 4;
			n -= 4;
		}
	}
	while (n--)
		*d++ = *s++;
	return dst;
}

void *memset(void *dst, int c, size_t n)
{
	unsigned char *d = (unsigned char *) dst;
	u32 v = (unsigned char) c;
	v |= v << 8;
	v |= v << 16;

	if (n >= 16) {
		while ((unsigned long) d & 3) {
			*d++ = (unsigned char) c;
			n--;
		}
		{
			u32 *dl = (u32 *) d;
			size_t blocks = n >> 4;
			while (blocks--) {
				dl[0] = v;
				dl[1] = v;
				dl[2] = v;
				dl[3] = v;
				dl += 4;
			}
			if (n & 8) {
				dl[0] = v;
				dl[1] = v;
				dl += 2;
			}
			if (n & 4)
				*dl++ = v;
			d = (unsigned char *) dl;
		}
		n &= 3;
	}
	while (n--)
		*d++ = (unsigned char) c;
	return dst;
}
