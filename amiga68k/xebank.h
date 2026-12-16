#ifndef XEBANK_H_
#define XEBANK_H_
/* XE bank switching through the MMU; see xebank.c. */
int XEBANK_Initialise(void); /* call first in PLATFORM_Initialise */
void XEBANK_Exit(void);      /* in PLATFORM_Exit: restores the MMU mapping */
void XEBANK_Free(void);      /* at program end (atexit) */
int XEBANK_Active(void);
#endif
