// The engine's scene collector and shader compiler live in ../mac/scene.c.
// This backend always uses the player's unmodified base directory.
#include "tr_local.h"
#include "metal.h"
#include "scene.h"
#include <emscripten/emscripten.h>

int aliceCompare;
static cvar_t *ultra;
EMSCRIPTEN_KEEPALIVE int WebUltra(int value) {
    if (!ultra) ultra=ri.Cvar_Get("r_webUltra","1",CVAR_ARCHIVE);
    if (value>=0 && value<=2) {
        const char *choice=value==2?"2":value?"1":"0";
        ri.Cvar_Set("r_webUltra",choice);
        ri.Cvar_Set("ui_webGraphics",choice); // F8 with the Video list open
    }
    aliceCompare=ultra->integer==2;
    return aliceCompare?2:ultra->integer!=0;
}
int AliceUltraPreset(void) { return 1; }
int AliceAuditFrame(void) { return 0; }

// Compact the existing BSP potential-light lists once. Consecutive
// offsets delimit each leaf's list. As in AliceLightList, an empty list
// means a solid/boundary leaf, so consider the entire static light set.
unsigned WebLightCells(unsigned *table) {
    const mnode_t *first=tr.world->nodes+tr.world->numDecisionNodes;
    int count=tr.world->numnodes-tr.world->numDecisionNodes;
    unsigned at=count+1;
    for (int i=0;i<count;i++) {
        const mnode_t *leaf=first+i;
        if (table) {
            table[i]=at;
            for (int j=0;j<leaf->numlights;j++) table[at+j]=(unsigned)(leaf->lights[j]-tr.sLights);
        }
        at+=leaf->numlights;
    }
    if (table) table[count]=at;
    return at;
}
unsigned WebLightCell(const float *p) {
    return (unsigned)(R_PointInLeaf(p)-tr.world->nodes-tr.world->numDecisionNodes);
}

void WebSource(unsigned texture,int w,int h,const unsigned char *pixels) {
    if (!pixels || w<=0 || h<=0 || w>512 || h>512 || (w&(w-1)) || (h&(h-1))) return;
    EM_ASM({Module.gpu.source(HEAPU8,$0,$1,$2,$3);},texture,w,h,pixels);
}
