// The archive decoder is a separate, little-endian WASM module. Supply only
// the engine functions needed by qcommon/unzip.c, without linking the game.
#include "q_shared.h"
#include "qcommon.h"

short LittleShort(short n) { return n; }
int LittleLong(int n) { return n; }
void *Z_Malloc(int size) { return calloc(1,size); }
void Z_Free(void *p) { free(p); }
void Com_Printf(const char *fmt, ...) {
    va_list ap; va_start(ap,fmt); vfprintf(stderr,fmt,ap); va_end(ap);
}
