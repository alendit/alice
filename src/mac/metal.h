#pragma once
// C ABI between the Alice renderer frontend and Metal scene rendering.
#ifdef __cplusplus
extern "C" {
#endif
// A layer handle indexes the shared static + per-frame program table.
// Independent of emission, whose low 24 bits are the physical source weight.
#define ALICE_UNLIT_STACK 0x80000000u
typedef struct {
    float p[3], uv[2], lightUV[2];
    unsigned diffuse, lightmap;
    float previous[3];
    unsigned emission, flags, previousID;
    float normal[3], scroll[2];
    unsigned layers, relief, fixture;
} AliceVertex;
typedef struct {
    float position[3], intensity;
    float color[3], falloff;
    // Spot: direction and cone. Dynamic point: direction.y = additive,
    // direction.z = entities only; intensity holds the game's range.
    float direction[3], radius;
} AliceLight;
enum { ALICE_SPATIAL, ALICE_METALFX, ALICE_DETAIL };
typedef struct {
    float view[16], projection[16], eye[3];
    int x, y, width, height, mode, samples, history, audit;
    int bounces, restir, denoiser, sharpness, localColor, portrait, reconstruction, adaptive, upscaler, quality, freeze, unbaked;
    float fog[4], portal[4], skyAxis[9];
    unsigned cloudLayers;
    float cloudHeight;
    float gi, shadow, reflection, ao, scale, budgetMS, time;
} AliceView;
typedef struct {
    float sun[3], direction[3], ambient[3], grid[3];
} AliceEnvironment;
typedef struct {
    unsigned image[4], blend[4];
    float transform[4][4], weight[4];
    float offset[4][4], tint[4][4], range[4][2];
} AliceLayers;
void AliceMetalUpdateLayer(unsigned id,const AliceLayers *layers);
typedef struct { float lo[4], hi[4], fog[4]; } AliceMedium;
void AliceMetalFog(const AliceMedium *medium);
unsigned AliceMetalLayers(const AliceLayers *layers);
unsigned AliceMetalAlias(unsigned image);
void AliceMetalAnimate(unsigned alias,unsigned frame);
// Read the optional, private high-resolution relief library for an Ultra image.
void AliceReadRelief(unsigned index,const char *name);
void AliceMetalRelief(unsigned index,unsigned w,unsigned h,unsigned depth,const void *pixels);
void AliceReadDetail(unsigned index,const char *name);
void AliceMetalDetail(unsigned index,unsigned width,unsigned height,const void *pixels,int reconstructed);
void AliceGetEnvironment(AliceEnvironment *environment);
// Render geometry is fixed at map load, independently of paint and ray quality.
enum { ALICE_ORIGINAL, ALICE_ENHANCED, ALICE_ULTRA, ALICE_CINEMATIC };
enum { ALICE_FLAT, ALICE_NORMALS, ALICE_TRACED };
enum { ALICE_CLASSIC, ALICE_FILMIC, ALICE_WONDERLAND, ALICE_NIGHTMARE };
int AliceReliefTier(const char *name);
int AliceLightingStyle(const char *name);
int AliceGeometryTier(const char *name);
float AliceMapGeometry(float subdivisions);
AliceVertex *AliceMetalVertices(unsigned count);
void AliceMetalSurface(const unsigned *indices,unsigned count,unsigned entity,const float *plane,const char *material);
void AliceMetalCamera(const float *eye,float focal);
int AliceUltraPreset(void);
void AliceMetalReset(void);
int AliceMetalBegin(int ultra,int geometry,int relief,int lighting,int bloom,int motes);
unsigned AliceMetalImage(unsigned texture, unsigned width, unsigned height, unsigned cutoff,const char *name);
void AliceMetalPixie(const float *position);
void AliceMetalPane(const AliceVertex v[3],unsigned entity);
void AliceMetalTriangle(const AliceVertex v[3],unsigned entity,unsigned triangle);
void AliceMetalSkyStart(void);
void AliceMetalLight(const AliceLight *light);
int AliceMetalBuild(const AliceEnvironment *env,const char *map,const char *profile);
void AliceLightList(const float *point, unsigned indices[8]);
int AliceMetalDraw(const AliceView *view);
void AliceSceneReset(const void *defs,int size);
int AliceAuditFrame(void);
int AliceStabilityTest(void);
void AliceSceneStart(void);
void AliceSceneBatch(void);
int AliceSceneDraw(void);
int AliceSceneReplacement(void);
int AliceSceneOverlay(const void *shader,int entity);
#ifdef __cplusplus
}
#endif
