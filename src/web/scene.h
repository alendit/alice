#pragma once
// Hooks on the live renderer thread. The game still owns all primary draws.
#ifdef __cplusplus
extern "C" {
#endif
void WebWorld(const void *defs,int size);
void WebView(void);
void WebMaterial(void);
void WebPose(void);
void WebResolve(void);
void WebPresent(int gameplay);

// Private capture ABI between scene.c, rays.cpp and raster.cpp.
typedef struct { float pos[4], rgb[4], spot[4]; } WebLight;
void WebBeginRays(void);
void WebTriangle(const float *a,const float *b,const float *c,
                 const float *ta,const float *tb,const float *tc,unsigned image,unsigned flags);
void WebStatic(const WebLight *lights,int count);
void WebMoving(const WebLight *lights,int count,const float *view,const float *projection,
               const float *eye,float time);
void WebBasis(const float *view);
void WebPaint(float kind,float roughness,float metal,unsigned texnum);
#ifdef __cplusplus
}
#endif
