#ifndef AMIGA_PAULA_H
#define AMIGA_PAULA_H
extern int Atari800_use_ahi;
void Paula_Sample(const unsigned char *output, const unsigned char *volume);
void Paula_Pump(void);
void Paula_Report(void);
#endif
