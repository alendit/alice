// Run with bash tools/check-movement.sh on macOS after tools/prepare-mac.sh.
#include "cm_local.h"
#include "bg_public.h"
#include <assert.h>
#include <stdarg.h>

// Standalone services for the real BSP loader and collision system.
static FILE *bsp;
int FS_FOpenFileRead(const char *name, fileHandle_t *h, qboolean unique, qboolean quiet) {
    bsp = fopen(name, "rb");
    if (!bsp) return -1;
    fseek(bsp, 0, SEEK_END);
    int size = ftell(bsp);
    rewind(bsp);
    *h = 1;
    return size;
}
void FS_FCloseFile(fileHandle_t h) { fclose(bsp); }
int FS_Seek(fileHandle_t h, long offset, int mode) { assert(mode == FS_SEEK_SET); return fseek(bsp, offset, SEEK_SET); }
int FS_Read(void *buf, int len, fileHandle_t h) { return fread(buf, 1, len, bsp); }
void *Hunk_Alloc(int size) { return calloc(1, size); }
void *Hunk_AllocateTempMemory(int size) { return malloc(size); }
void Hunk_FreeTempMemory(void *p) { free(p); }
void *Z_Malloc(int size) { return calloc(1, size); }
void Z_Free(void *p) { free(p); }
void UI_SetLoadingStage(int stage) {}
void CL_UpdateLoadingScreen(void) {}
void Com_Printf(const char *fmt, ...) { va_list v; va_start(v,fmt); vfprintf(stderr,fmt,v); va_end(v); }
void Com_DPrintf(const char *fmt, ...) {}
void Com_Error(int level, const char *fmt, ...) {
    va_list v;
    va_start(v, fmt);
    vfprintf(stderr, fmt, v);
    va_end(v);
    abort();
}
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
    static cvar_t zero, one = { .integer=1, .value=1 };
    return atoi(value) ? &one : &zero;
}
static cvar_t quiet;
cvar_t *developer = &quiet;


static void trace(trace_t *hit, const vec3_t from, const vec3_t mins, const vec3_t maxs,
                  const vec3_t to, int pass, int mask, qboolean capsule) {
    CM_BoxTrace(hit, from, to, mins, maxs, 0, mask, capsule);
    hit->entityNum = hit->fraction < 1 ? ENTITYNUM_WORLD : ENTITYNUM_NONE;
}

static int contents(const vec3_t p, int pass) { return CM_PointContents(p, 0); }

static playerState_t drop(void) {
    playerState_t ps = {.speed = 200, .gravity = DEFAULT_GRAVITY, .groundEntityNum = ENTITYNUM_NONE};
    ps.stats[STAT_HEALTH] = 100;
    VectorSet(ps.origin, -2500, 3375.25f, 28);
    return ps;
}

static void step(playerState_t *ps, int dt, int server, int right) {
    pmove_t move = {.ps = ps, .trace = trace, .pointcontents = contents, .tracemask = MASK_PLAYERSOLID};
    move.cmd.serverTime = ps->commandTime + dt;
    move.cmd.rightmove = right;
    if (server) Pmove_GroundTrace(&move); // Player::CheckGround before ClientMove's Pmove
    Pmove(&move);
}

static void escape(int dt, int server) {
    playerState_t ps = drop();
    while (ps.commandTime < 800) step(&ps, dt, server, 0);
    // Grounded IN the gap (not moved onto the ledge or pushed through a wall).
    assert(ps.walking && ps.groundEntityNum == ENTITYNUM_WORLD);
    assert(fabsf(ps.origin[2] + 46.17f) < 1 && ps.groundTrace.plane.normal[2] < MIN_WALK_NORMAL);
    assert(ps.velocity[2] == 0);

    // Player::Jump supplies this impulse only once the state machine sees ONGROUND.
    ps.velocity[2] += ps.gravity * 0.5f;
    ps.walking = qfalse;
    for (int t = 0; t < 1200; t += dt) {
        step(&ps, dt, server, 127); // steer toward the wooden platform
        if (ps.walking) break;
    }
    assert(ps.walking && ps.groundTrace.plane.normal[2] >= MIN_WALK_NORMAL);
    assert(ps.origin[1] < 3360 && fabsf(ps.origin[2] - 16) < 1);
}

static void openGap(int removePlank, int removePlatform) {
    // Negative controls: remove only the indicated contacts IN MEMORY.
    // A stalled slide probe alone must not make an open chute walkable.
    const int ids[] = {668, 378, 380};
    int saved[3];
    for (int i = 0; i < 3; i++) {
        assert(ids[i] < cm.numBrushes);
        saved[i] = cm.brushes[ids[i]].contents;
        if (i == 0 ? removePlank : removePlatform) cm.brushes[ids[i]].contents = 0;
    }
    playerState_t ps = drop();
    VectorSet(ps.origin, -2500.14331f, 3375.125f, -46.17096f);
    for (int i = 0; i < 14; i++) step(&ps, 16, 1, 0);
    assert(!ps.walking && ps.origin[2] < -65);
    for (int i = 0; i < 3; i++) cm.brushes[ids[i]].contents = saved[i];
}

int main(int argc, char **argv) {
    int checksum;
    assert(argc == 2);
    Swap_Init();
    CM_LoadMap(argv[1], qfalse, &checksum);
    for (int dt = 1; dt <= 50; dt++) {
        escape(dt, 0);
        escape(dt, 1);
    }
    openGap(1, 0);
    openGap(0, 1);
    openGap(1, 1);
    puts("PASS: Village drop and jump (1-50 ms, prediction and server), two open corners and a single slope");
}
