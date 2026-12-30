// Real dynamic ABI check, without pretending to have initialized the world.
#include "server.h"
#include "client.h"

extern game_export_t *GetGameAPI(game_import_t *);
extern clientGameExport_t *GetCGameAPI(void);

int main(void) {
    static game_import_t imports;
    game_export_t *g = GetGameAPI(&imports);
    clientGameExport_t *cg = GetCGameAPI();
    if (!g || g->apiversion != GAME_API_VERSION || !g->RunFrame || !g->gentitySize ||
        !cg || !cg->CG_Init || !cg->CG_DrawActiveFrame || !cg->CG_GetInterpState) return 1;
    vec3_t pos = {1,1,1}, angles = {1,1,1};
    cg->CG_GetInterpState(0, pos, angles);
    for (int i=0; i<3; ++i) if (pos[i] || angles[i]) return 2;
    printf("WASM API OK: game v%d, entity %d bytes, client interpolation callback OK\n",
           g->apiversion, g->gentitySize);
    return 0;
}
