#ifndef PCPROF_H_
#define PCPROF_H_
int PCPROF_Start(void);
void PCPROF_Stop(void);
/* Clears the counts, so the profile covers only what follows. */
void PCPROF_Reset(void);
#endif
