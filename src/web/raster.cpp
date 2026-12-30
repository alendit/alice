// Capture the original renderer's animated, lit stages. Pack a whole frame
// in WASM, not a JS call or an allocation per vertex / per uniform update.
#include <emscripten/emscripten.h>
#include <vector>
#include <algorithm>
#include "raster.h"
#include "scene.h"
namespace {
struct Matrix { float v[16]; };
constexpr Matrix identity={{1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1}};
struct Color { float x,y,z,w; };
struct Vertex { float p[3], uv[2][2]; unsigned char c[4]; };
struct Array {
    const unsigned char *ptr=nullptr;
    int stride=0;
    bool active=false;
    void set(const void *p,int step) { ptr=(const unsigned char *)p; stride=step; }
    void fetch(void *dest,int i,size_t len) const { if (ptr && active) memcpy(dest,ptr+i*stride,len); }
};
struct Unit { unsigned name=0,mode=GL_MODULATE,op=GL_MODULATE; bool enabled=false; Array uv; };
struct State {
    Matrix projection, model;
    Color fog, clip, params;
    unsigned flags[4];
    Color basis[3],paint; // reuse the alignment padding for perspective draws
};
// First 16 words are pipeline state. The remaining fields are the per-draw
// reference, texture IDs, viewport, scissor, and range into the vertex buffer.
struct Draw {
    unsigned primitive,mask,src,dst,cull,depth,write,stencil,readMask,writeMask,op[3];
    float slope,offset;
    unsigned clear,ref,texture[2],first,count;
    float x,y,w,h,nearZ,farZ;
    int rect[4];
    unsigned pad;
};
static_assert(sizeof(Vertex)==32 && sizeof(State)==256 && sizeof(Draw)==128,"WebGPU layout");
struct Raster {
    Matrix matrix[2]={identity,identity};
    Color basis[3]={},paint={};
    std::vector<Matrix> stack[2];
    struct {float originX,originY,width,height,znear,zfar;} viewport={0,0,1,1,0,1};
    int rect[4]={};
    Color clear={},fogColor={},plane={}; float clearZ=1,fogEnd=1,alphaRef=0,slope=0,offset=0;
    unsigned clearS=0;
    unsigned matrixUnit=0,unit=0,client=0;
    Unit units[2];
    Vertex current={{},{},{255,255,255,255}};
    Array positions,colors;
    std::vector<Vertex> batch;
    GLenum primitive=GL_TRIANGLES;
    bool blend=false,alpha=false,depthTest=false,depthWrite=true,stencil=false;
    bool cull=false,bias=false,scissor=false,fog=false,clip=false,lines=false,stipple=false;
    unsigned mask=15,cullSide=GL_BACK,src=GL_ONE,dst=GL_ZERO;
    unsigned alphaFunc=GL_ALWAYS,depthFunc=GL_LESS,stencilFunc=GL_ALWAYS,ref=0,readMask=255,writeMask=255;
    unsigned op[3]={GL_KEEP,GL_KEEP,GL_KEEP};
    float repeat=1,pattern=65535;
    int pack=4;
    std::vector<Vertex> vertices;
    std::vector<State> states;
    std::vector<Draw> draws;
} storage, *r=&storage;
void flush() {
    if (r->draws.empty()) return;
    EM_ASM({Module.gpu.submit(HEAPU8,$0,$1,$2,$3,$4);},r->vertices.data(),r->vertices.size(),
           r->states.data(),r->draws.data(),r->draws.size());
    r->vertices.clear(); r->states.clear(); r->draws.clear();
}
Vertex fetch(int i) {
    Vertex v=r->current;
    r->positions.fetch(v.p,i,12); r->colors.fetch(v.c,i,4);
    for (int j=0;j<2;j++) r->units[j].uv.fetch(v.uv[j],i,8);
    return v;
}
void draw(GLenum primitive,int count,const void *indices=nullptr,GLenum type=0) {
    if (count<=0 || r->viewport.width<=0 || r->viewport.height<=0) return;
    unsigned kind=GL_TRIANGLES;
    int n=count;
    switch (primitive) {
        case GL_TRIANGLE_STRIP: case GL_LINES: case GL_LINE_STRIP: kind=primitive; break;
        case GL_QUADS: n=(count/4)*6; break;
        case GL_TRIANGLE_FAN: case GL_POLYGON: n=(count-2)*3; break;
        case GL_LINE_LOOP: kind=GL_LINE_STRIP; n++; break;
    }
    if (n<=0) return;
    if (r->vertices.size()+n>1024*1024 || r->draws.size()>=8192) flush();
    auto &v=r->viewport;
    const auto &a=r->units[0], &b=r->units[1];
    State s={r->matrix[1],r->matrix[0],r->fogColor,r->clip?r->plane:Color{0,0,0,1},
             {r->fog?r->fogEnd:0,r->alphaRef,r->stipple && kind<=GL_LINE_STRIP?r->repeat:0,r->pattern},
             {a.enabled?a.mode:0,b.enabled?b.mode:0,r->alpha?r->alphaFunc:0,a.op}};
    memcpy(s.basis,r->basis,sizeof(s.basis)); s.paint=r->paint;
    r->states.push_back(s);
    unsigned first=r->vertices.size();
    Draw d={kind,r->mask,r->blend?r->src:GL_ONE,r->blend?r->dst:GL_ZERO,r->cull?r->cullSide:0,
            r->depthTest?r->depthFunc:GL_ALWAYS,r->depthWrite && r->depthTest,r->stencil?r->stencilFunc:0,
            r->readMask,r->writeMask,{r->op[0],r->op[1],r->op[2]},r->bias?r->slope:0,r->bias?r->offset:0,
            0,r->ref,{a.enabled?a.name:0,b.enabled?b.name:0},first,(unsigned)n,
            v.originX,v.originY,v.width,v.height,v.znear,v.zfar,{0,0,INT_MAX,INT_MAX}};
    if (r->scissor) memcpy(d.rect,r->rect,sizeof(r->rect));
    r->draws.push_back(d);
    r->vertices.resize(first+n);
    Vertex *dst=r->vertices.data()+first;
    for (int i=0;i<n;i++) {
        int j=i;
        if (primitive==GL_QUADS) { static const int q[]={0,1,2,0,2,3}; j=i/6*4+q[i%6]; }
        if (primitive==GL_POLYGON || primitive==GL_TRIANGLE_FAN) j=i%3 ? i/3+i%3 : 0;
        if (primitive==GL_LINE_LOOP && i==count) j=0;
        if (!indices) dst[i]=r->batch[j];
        else dst[i]=fetch(type==GL_UNSIGNED_INT ? ((const unsigned *)indices)[j] : ((const unsigned short *)indices)[j]);
    }
}
void enable(GLenum cap,bool on) {
    switch (cap) {
        case GL_TEXTURE_2D: r->units[r->unit].enabled=on; break;
        case GL_COLOR_ARRAY: r->colors.active=on; break;
        case GL_VERTEX_ARRAY: r->positions.active=on; break;
        case GL_TEXTURE_COORD_ARRAY: r->units[r->client].uv.active=on; break;
        case GL_CULL_FACE: r->cull=on; break;
        case GL_BLEND: r->blend=on; break;
        case GL_SCISSOR_TEST: r->scissor=on; break;
        case GL_STENCIL_TEST: r->stencil=on; break;
        case GL_DEPTH_TEST: r->depthTest=on; break;
        case GL_ALPHA_TEST: r->alpha=on; break;
        case GL_CLIP_PLANE0: r->clip=on; break;
        case GL_POLYGON_OFFSET_FILL: r->bias=on; break;
        case GL_FOG: r->fog=on; break;
        case GL_LINE_STIPPLE: r->stipple=on; break;
    }
}
void multiply(Matrix &a,const Matrix &b) {
    Matrix c={};
    for (int j=0;j<4;j++) for (int i=0;i<4;i++) for (int k=0;k<4;k++) c.v[4*j+i]+=a.v[4*k+i]*b.v[4*j+k];
    a=c;
}
} // namespace
void WebPaint(float kind,float roughness,float metal,unsigned texnum) {
    r->paint={kind,roughness,metal,(float)texnum};
}
void WebBasis(const float *view) {
    flush();
    r->paint={};
    if (!view) return;
    for (int i=0;i<3;i++) r->basis[i]={view[4*i],view[4*i+1],view[4*i+2],0};
    EM_ASM({Module.gpu.begin();});
}
void AliceRasterStop() { flush(); EM_ASM({Module.gpu.reset();}); storage=Raster{}; }
void AliceRasterSize(int w,int h,int,int) { flush(); EM_ASM({Module.gpu.size($0,$1);},w,h); }
void WebPresent(int gameplay) { flush(); EM_ASM({Module.gpu.present($0);},gameplay); }
extern "C" void WebScreenshot(const char *file,int w,int h) {
    flush();
    EM_ASM({Module.gpu.capture(Module.FS,UTF8ToString($0),$1,$2);},file,w,h);
}
void arFinish() { flush(); }
void arClear(GLbitfield bits) {
    Draw d={}; d.clear=bits; d.ref=r->clearS; d.nearZ=r->clearZ;
    State s={}; s.fog=r->clear;
    r->states.push_back(s); r->draws.push_back(d);
}
void arClearColor(float a,float b,float c,float d) { r->clear={a,b,c,d}; }
void arClearDepth(double z) { r->clearZ=z; }
void arClearStencil(int v) { r->clearS=v; }
void arViewport(int x,int y,int w,int h) {
    auto &v=r->viewport; v.originX=x; v.originY=y; v.width=w; v.height=h;
}
void arScissor(int x,int y,int w,int h) { r->rect[0]=x; r->rect[1]=y; r->rect[2]=w; r->rect[3]=h; }
void arDepthRange(double a,double b) { r->viewport.znear=a; r->viewport.zfar=b; }
void arDepthMask(GLboolean b) { r->depthWrite=b; }
void arDepthFunc(GLenum f) { r->depthFunc=f; }
void arStencilMask(unsigned v) { r->writeMask=v&255; }
void arStencilFunc(GLenum f,int ref,unsigned mask) { r->stencilFunc=f; r->ref=ref; r->readMask=mask&255; }
void arStencilOp(GLenum a,GLenum b,GLenum c) { r->op[0]=a; r->op[1]=b; r->op[2]=c; }
void arColorMask(GLboolean a,GLboolean b,GLboolean c,GLboolean d) { r->mask=(a<<3)|(b<<2)|(c<<1)|d; }
void arBlendFunc(GLenum a,GLenum b) { r->src=a; r->dst=b; }
void arAlphaFunc(GLenum f,float ref) { r->alphaFunc=f; r->alphaRef=ref; }
void arCullFace(GLenum v) { r->cullSide=v; }
void arEnable(GLenum cap) { enable(cap,true); }
void arDisable(GLenum cap) { enable(cap,false); }
void arEnableClientState(GLenum cap) { enable(cap,true); }
void arDisableClientState(GLenum cap) { enable(cap,false); }
void arPolygonOffset(float a,float b) { r->slope=a; r->offset=b; }
void arPolygonMode(GLenum,GLenum mode) { r->lines=mode==GL_LINE; }
void arLineStipple(int repeat,unsigned short pattern) { r->repeat=repeat; r->pattern=pattern; }
void arLineWidth(float) {} // WebGPU raster lines are one pixel wide.
void arShadeModel(GLenum) {} // Alice supplies interpolated colors.
void arDrawBuffer(GLenum) {} // Single, non-stereo render target.
void arCallList(unsigned) {} // Display lists are never generated on this backend.
void arFogf(GLenum p,float v) { if (p==GL_FOG_END) r->fogEnd=v; }
void arFogfv(GLenum p,const float *v) { if (p==GL_FOG_COLOR) memcpy(&r->fogColor,v,16); }
void arClipPlane(GLenum,const double *eq) {
    // The engine defines portal planes in a rigid view transform.
    auto m=r->matrix[0].v;
    float x=m[0]*eq[0]+m[4]*eq[1]+m[8]*eq[2];
    float y=m[1]*eq[0]+m[5]*eq[1]+m[9]*eq[2];
    float z=m[2]*eq[0]+m[6]*eq[1]+m[10]*eq[2];
    r->plane={x,y,z,float(eq[3]-m[12]*x-m[13]*y-m[14]*z)};
}
void arMatrixMode(GLenum mode) { r->matrixUnit=mode==GL_PROJECTION; }
void arLoadIdentity() { r->matrix[r->matrixUnit]=identity; }
void arLoadMatrixf(const float *m) { memcpy(&r->matrix[r->matrixUnit],m,64); }
void arPushMatrix() { auto i=r->matrixUnit; r->stack[i].push_back(r->matrix[i]); }
void arPopMatrix() { auto i=r->matrixUnit; auto &s=r->stack[i]; if (!s.empty()) { r->matrix[i]=s.back(); s.pop_back(); } }
void arOrtho(double a,double b,double c,double d,double e,double f) {
    Matrix t=identity;
    t.v[0]=2/(b-a); t.v[5]=2/(d-c); t.v[10]=-2/(f-e);
    t.v[12]=-(a+b)/(b-a); t.v[13]=-(c+d)/(d-c); t.v[14]=-(e+f)/(f-e);
    multiply(r->matrix[r->matrixUnit],t);
}
void arTranslatef(float x,float y,float z) {
    Matrix t=identity; t.v[12]=x; t.v[13]=y; t.v[14]=z; multiply(r->matrix[r->matrixUnit],t);
}
void arActiveTexture(GLenum v) { r->unit=v==GL_TEXTURE1; }
void arClientActiveTexture(GLenum v) { r->client=v==GL_TEXTURE1; }
void arBindTexture(GLenum,unsigned name) { r->units[r->unit].name=name; }
void arDeleteTextures(int count,const unsigned *names) {
    flush();
    for (int i=0;i<count;i++) EM_ASM({Module.gpu.remove($0);},names[i]);
}
void arTexParameterf(GLenum,GLenum key,float x) {
    EM_ASM({Module.gpu.parameter($0,$1,$2);},r->units[r->unit].name,key,x);
}
void arTexParameterfv(GLenum,GLenum,const float *) {} // Border colors: clamp to last valid texel.
void arTexEnvf(GLenum,GLenum key,float x) {
    if (key==GL_TEXTURE_ENV_MODE) r->units[r->unit].mode=x;
    if (key==GL_COMBINE_RGB) r->units[r->unit].op=x;
}
void arTexImage2D(GLenum,int level,int format,int w,int h,int,GLenum,GLenum,const void *data) {
    if (w<1 || h<1 || level<0 || !data) return;
    if (!level) flush(); // preserve ordering when a cinematic reuses its texture
    int opaque=format==3 || format==GL_RGB || format==GL_RGB8 || format==GL_RGB5;
    EM_ASM({Module.gpu.upload(HEAPU8,$0,$1,$2,$3,$4,$5);},r->units[r->unit].name,level,w,h,data,opaque);
}
void arVertexPointer(int,GLenum,int stride,const void *p) { r->positions.set(p,stride ?: 12); }
void arColorPointer(int,GLenum,int stride,const void *p) { r->colors.set(p,stride ?: 4); }
void arTexCoordPointer(int,GLenum,int stride,const void *p) { r->units[r->client].uv.set(p,stride ?: 8); }
void arMultiTexCoord2f(GLenum unit,float x,float y) { float *v=r->current.uv[unit==GL_TEXTURE1 || unit==1]; v[0]=x; v[1]=y; }
void arTexCoord2f(float x,float y) { arMultiTexCoord2f(0,x,y); }
void arTexCoord2fv(const float *v) { arTexCoord2f(v[0],v[1]); }
void arColor4f(float a,float b,float c,float d) {
    float rgba[]={a,b,c,d}; for (int j=0;j<4;j++) r->current.c[j]=lrintf(255*std::max(0.f,std::min(rgba[j],1.f)));
}
void arColor3f(float a,float b,float c) { arColor4f(a,b,c,1); }
void arColor3fv(const float *v) { arColor3f(v[0],v[1],v[2]); }
void arColor4ubv(const unsigned char *c) { memcpy(r->current.c,c,4); }
void arVertex3f(float x,float y,float z) {
    auto &v=r->current; v.p[0]=x; v.p[1]=y; v.p[2]=z; r->batch.push_back(v);
}
void arVertex3fv(const float *p) { arVertex3f(p[0],p[1],p[2]); }
void arVertex2f(float x,float y) { arVertex3f(x,y,0); }
void arVertex2i(int x,int y) { arVertex3f(x,y,0); }
void arBegin(GLenum mode) { r->primitive=mode; r->batch.clear(); }
void arEnd() { draw(r->primitive,(int)r->batch.size()); }
void arArrayElement(int i) { r->batch.push_back(fetch(i)); }
void arDrawElements(GLenum mode,int count,GLenum type,const void *indices) { draw(mode,count,indices,type); }
GLenum arGetError() { return GL_NO_ERROR; }
void arGetIntegerv(GLenum key,int *v) { *v=key==GL_MAX_TEXTURE_SIZE ? 16384 : 0; }
void arPixelStorei(GLenum key,int v) { if (key==GL_PACK_ALIGNMENT) r->pack=v; }
void arReadPixels(int,int,int w,int h,GLenum format,GLenum,void *dst) {
    // Screenshots use asynchronous capture. Never stall for diagnostic counters.
    if (format==GL_DEPTH_COMPONENT) std::fill_n((float *)dst,w*h,1.f);
    else memset(dst,0,((w*(format==GL_RGB?3:1)+r->pack-1)&-r->pack)*h);
}
