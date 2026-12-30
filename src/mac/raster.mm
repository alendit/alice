// Alice's fixed-function stage frontend, backed by Metal on Apple Silicon.
// No GL object or context is used by this backend. The old backend is selectable
// at startup so the same frontend can produce reference captures.
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#include <simd/simd.h>
#include <algorithm>
#include <unordered_map>
#include <vector>
#include "raster.h"
#include "control.h"

static const char *shaderSource =
#include "raster.inc"
;

int aliceNative,aliceCompare;
namespace {
using namespace simd;
constexpr auto colorFormat=MTLPixelFormatRGBA8Unorm, depthFormat=MTLPixelFormatDepth32Float_Stencil8;
struct Vertex { float p[3], uv[2][2]; unsigned char c[4]; };
struct State { float4x4 projection, model; float4 fog, clip, params; uint4 flags; };
static_assert(sizeof(Vertex)==32 && sizeof(State)==192);
struct Array {
    const unsigned char *ptr=nullptr;
    int stride=0;
    bool active=false;
    void set(const void *p,int step) { ptr=(const unsigned char *)p; stride=step; }
    void fetch(void *dest,int i,size_t len) const { if (ptr && active) memcpy(dest,ptr+i*stride,len); }
};
struct Texture {
    id<MTLTexture> tex,coverage[2];
    bool checked[2]={};
    bool clampS=false,clampT=false,nearest=false,mips=false;
    unsigned levels=0;
};
struct Unit { unsigned name=0,mode=GL_MODULATE,op=GL_MODULATE; bool enabled=false; Array uv; };
// Each slot owns all upload blocks until its final command buffer completes.
struct Slot {
    id<MTLCommandBuffer> fence;
    bool frame=false;
    std::vector<id<MTLBuffer>> blocks;
    size_t index=0, used=0;
};
struct Raster {
    CAMetalLayer *layer;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLLibrary> lib;
    id<MTLCommandBuffer> cb;
    id<MTLRenderCommandEncoder> encoder;
    id<MTLTexture> color,depth; // configured 2D views, including RT input and output
    id<MTLTexture> colorLayers,depthLayers,original;
    int view=ALICE_BOTH;
    id<MTLRenderPipelineState> present;
    std::unordered_map<uint64_t,id<MTLRenderPipelineState>> pipelines;
    std::unordered_map<uint64_t,id<MTLDepthStencilState>> depths;
    id<MTLSamplerState> samplers[16];
    std::unordered_map<unsigned,Texture> textures;
    Slot slots[3];
    unsigned slot=0;
    bool hidden=false,first=true;
    MTLViewport viewport={0,0,1,1,0,1};
    int rect[4]={};
    int width=0,height=0;
    float4x4 matrix[2]={matrix_identity_float4x4,matrix_identity_float4x4};
    std::vector<float4x4> stack[2];
    unsigned matrixUnit=0,unit=0,client=0;
    Unit units[2];
    Vertex current={{},{},{255,255,255,255}};
    Array positions,colors;
    std::vector<Vertex> batch;
    GLenum primitive=GL_TRIANGLES;
    MTLClearColor clear={}; double clearZ=1; unsigned clearS=0;
    bool blend=false,alpha=false,depthTest=false,depthWrite=true,stencil=false;
    bool cull=false,bias=false,scissor=false,fog=false,clip=false,lines=false,stipple=false;
    unsigned mask=15,cullSide=GL_BACK,src=GL_ONE,dst=GL_ZERO;
    unsigned alphaFunc=GL_ALWAYS,depthFunc=GL_LESS,stencilFunc=GL_ALWAYS,ref=0,readMask=255,writeMask=255;
    unsigned op[3]={GL_KEEP,GL_KEEP,GL_KEEP};
    float4 fogColor={}, plane={}; float fogEnd=1,alphaRef=0,slope=0,offset=0;
    float repeat=1,pattern=65535;
    int pack=4;
    bool profile=false;
    double gpuMS=0,intervalMS=0,previousEnd=0;
    std::vector<double> times,intervals;
};
Raster *r;
void check(bool condition,NSString *why=nil) {
    if (!condition) { fprintf(stderr,"Metal raster ERROR: %s\n",why.UTF8String ?: "resource allocation failed"); exit(1); }
}
void endPass() { [r->encoder endEncoding]; r->encoder=nil; }
void wait(id<MTLCommandBuffer> buffer) {
    if (!buffer) return;
    [buffer waitUntilCompleted];
    check(buffer.status==MTLCommandBufferStatusCompleted,buffer.error.localizedDescription);
}
id<MTLCommandBuffer> commands() {
    if (!r->cb) {
        Slot &s=r->slots[r->slot];
        wait(s.fence);
        if (s.fence && s.frame) {
            // Three in-flight command buffers can overlap substantially. The
            // start-to-end latency of one can then cover almost three frames.
            // Measure the part after the preceding frame ended, excluding any
            // idle gap. Keep both series so overlap can be audited separately.
            double start=s.fence.GPUStartTime,end=s.fence.GPUEndTime;
            if (start>0 && end>start && end>r->previousEnd) {
                r->gpuMS=1e3*(end-start);
                r->intervalMS=1e3*(end-std::max(start,r->previousEnd));
                r->previousEnd=end;
                AliceControlGPUMS(r->intervalMS);
                if (r->profile) {
                    r->times.push_back(r->gpuMS);
                    r->intervals.push_back(r->intervalMS);
                }
            }
        }
        s.fence=nil; s.index=s.used=0;
        r->cb=[r->queue commandBuffer]; check(r->cb!=nil);
    }
    return r->cb;
}
void commit(bool sync) {
    endPass();
    if (!r->cb) { if (sync) for (Slot &s:r->slots) wait(s.fence); return; }
    r->slots[r->slot].fence=r->cb;
    // Only the normal present is a frame boundary; uploads, an explicit
    // finish or a test readback must not masquerade as cheap frames.
    r->slots[r->slot].frame=!sync;
    [r->cb commit];
    if (sync) wait(r->cb);
    r->cb=nil;
    r->slot=(r->slot+1)%3;
}
void pass(unsigned clear=0) {
    if (clear) endPass();
    if (r->encoder) return;
    check(r->color && r->depth);
    if (r->first) {
        r->first=false;
        if (aliceCompare && r->view!=ALICE_BOTH) {
            int view=r->view;
            r->view=ALICE_BOTH; pass(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT|GL_STENCIL_BUFFER_BIT); endPass();
            r->view=view;
        } else clear|=GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT|GL_STENCIL_BUFFER_BIT;
    }
    auto d=[MTLRenderPassDescriptor renderPassDescriptor];
    // A layered pass lets a single UI batch reach both views, with the
    // original blend, depth and stencil semantics. World clears, on the
    // other hand, must never discard the other view (including portals).
    if (aliceCompare) {
        d.renderTargetArrayLength=r->view==ALICE_BOTH ? 2 : 1;
        NSUInteger layer=r->view==ALICE_ORIGINAL_VIEW ? 1 : 0;
        d.colorAttachments[0].slice=layer; d.depthAttachment.slice=layer; d.stencilAttachment.slice=layer;
    }
    d.colorAttachments[0].texture=r->colorLayers;
    d.colorAttachments[0].loadAction=clear&GL_COLOR_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
    d.colorAttachments[0].storeAction=MTLStoreActionStore; d.colorAttachments[0].clearColor=r->clear;
    d.depthAttachment.texture=r->depthLayers; d.depthAttachment.clearDepth=r->clearZ;
    d.depthAttachment.loadAction=clear&GL_DEPTH_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
    d.depthAttachment.storeAction=MTLStoreActionStore;
    d.stencilAttachment.texture=r->depthLayers; d.stencilAttachment.clearStencil=r->clearS;
    d.stencilAttachment.loadAction=clear&GL_STENCIL_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
    d.stencilAttachment.storeAction=MTLStoreActionStore;
    r->encoder=[commands() renderCommandEncoderWithDescriptor:d];
    [r->encoder setFrontFacingWinding:MTLWindingClockwise];
}
MTLBlendFactor factor(GLenum v) {
    switch (v) {
    case GL_ZERO: return MTLBlendFactorZero;
    case GL_SRC_COLOR: return MTLBlendFactorSourceColor;
    case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
    case GL_DST_COLOR: return MTLBlendFactorDestinationColor;
    case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
    case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
    case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
    case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
    case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
    case GL_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
    default: return MTLBlendFactorOne;
    }
}
id<MTLRenderPipelineState> pipeline(MTLPrimitiveType kind) {
    unsigned key=r->mask|(r->blend ? (1u<<30)|(r->src<<4)|(r->dst<<16) : 0);
    bool line=kind==MTLPrimitiveTypeLine || kind==MTLPrimitiveTypeLineStrip;
    if (aliceCompare && line) key|=1u<<31;
    auto &p=r->pipelines[key];
    if (p) return p;
    auto d=[MTLRenderPipelineDescriptor new];
    if (aliceCompare) d.inputPrimitiveTopology=line ? MTLPrimitiveTopologyClassLine : MTLPrimitiveTopologyClassTriangle;
    d.vertexFunction=[r->lib newFunctionWithName:@"stageVS"];
    d.fragmentFunction=[r->lib newFunctionWithName:@"stagePS"];
    d.depthAttachmentPixelFormat=d.stencilAttachmentPixelFormat=depthFormat;
    auto a=d.colorAttachments[0]; a.pixelFormat=colorFormat;
    a.writeMask=(MTLColorWriteMask)r->mask;
    a.blendingEnabled=r->blend;
    a.sourceRGBBlendFactor=a.sourceAlphaBlendFactor=factor(r->src);
    a.destinationRGBBlendFactor=a.destinationAlphaBlendFactor=factor(r->dst);
    NSError *error=nil;
    p=[r->device newRenderPipelineStateWithDescriptor:d error:&error];
    check(p!=nil,error.localizedDescription); return p;
}
MTLStencilOperation op(GLenum v) {
    switch (v) {
        case GL_INCR: return MTLStencilOperationIncrementClamp;
        case GL_DECR: return MTLStencilOperationDecrementClamp;
        case GL_ZERO: return MTLStencilOperationZero;
        case GL_REPLACE: return MTLStencilOperationReplace;
        default: return MTLStencilOperationKeep;
    }
}
id<MTLDepthStencilState> depthState() {
    uint64_t key=r->depthTest ? 16|(r->depthWrite<<3)|(r->depthFunc&7) : 0;
    if (r->stencil) {
        key|=32|(r->stencilFunc&7)<<6|r->readMask<<9|r->writeMask<<17;
        for (int i=0;i<3;i++) key|=uint64_t(op(r->op[i]))<<(25+i*4);
    }
    auto &p=r->depths[key]; if (p) return p;
    auto d=[MTLDepthStencilDescriptor new];
    d.depthWriteEnabled=r->depthTest && r->depthWrite;
    d.depthCompareFunction=r->depthTest ? (MTLCompareFunction)(r->depthFunc&7) : MTLCompareFunctionAlways;
    if (r->stencil) {
        auto a=[MTLStencilDescriptor new];
        a.stencilCompareFunction=(MTLCompareFunction)(r->stencilFunc&7);
        a.stencilFailureOperation=op(r->op[0]); a.depthFailureOperation=op(r->op[1]);
        a.depthStencilPassOperation=op(r->op[2]); a.readMask=r->readMask; a.writeMask=r->writeMask;
        d.frontFaceStencil=d.backFaceStencil=a;
    }
    p=[r->device newDepthStencilStateWithDescriptor:d]; check(p!=nil); return p;
}
id<MTLSamplerState> sampler(const Texture &t) {
    const bool mip=t.mips && t.levels>1;
    auto &p=r->samplers[t.clampS|(t.clampT<<1)|(t.nearest<<2)|(mip<<3)];
    if (p) return p;
    auto d=[MTLSamplerDescriptor new];
    d.sAddressMode=t.clampS ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
    d.tAddressMode=t.clampT ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
    d.magFilter=d.minFilter=t.nearest ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    d.mipFilter=mip ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNotMipmapped;
    if (mip && !t.nearest) d.maxAnisotropy=4;
    p=[r->device newSamplerStateWithDescriptor:d]; check(p!=nil); return p;
}
Vertex *allocate(size_t count) {
    Slot &s=r->slots[r->slot];
    size_t len=count*sizeof(Vertex);
    if (s.index<s.blocks.size() && s.used+len>s.blocks[s.index].length) { s.index++; s.used=0; }
    if (s.index==s.blocks.size()) s.blocks.push_back(nil);
    auto &b=s.blocks[s.index];
    if (b.length<len) b=[r->device newBufferWithLength:std::max(len,size_t(2<<20)) options:MTLResourceStorageModeShared];
    check(b!=nil);
    [r->encoder setVertexBuffer:b offset:s.used atIndex:0];
    auto dst=(Vertex *)((unsigned char *)b.contents+s.used);
    s.used+=len; return dst;
}
Vertex fetch(int i) {
    Vertex v=r->current;
    r->positions.fetch(v.p,i,12); r->colors.fetch(v.c,i,4);
    for (int j=0;j<2;j++) r->units[j].uv.fetch(v.uv[j],i,8);
    return v;
}
// Only alpha-tested draws use this variant. The same image can also be
// referenced by an ordinary alpha blend, whose unmodified mip chain must stay
// intact. Match the area passing the original alpha test at each resolution;
// equal-alpha texels stay equal rather than introducing a dither pattern.
id<MTLTexture> cutout(Texture &t,unsigned cutoff) {
    if (!t.tex || t.levels<2 || (cutoff!=1 && cutoff!=128)) return t.tex;
    int slot=cutoff==128;
    if (t.checked[slot]) return t.coverage[slot] ?: t.tex;
    t.checked[slot]=true;
    unsigned w=t.tex.width,h=t.tex.height;
    std::vector<unsigned char> data(size_t(w)*h*4);
    id<MTLTexture> variant=nil;
    double target=0,before=0,after=0;
    for (unsigned level=0;level<t.levels;level++) {
        size_t count=size_t(w)*h;
        auto region=MTLRegionMake2D(0,0,w,h);
        [t.tex getBytes:data.data() bytesPerRow:w*4 fromRegion:region mipmapLevel:level];
        unsigned hist[256]={};
        for (size_t j=3;j<count*4;j+=4) hist[data[j]]++;
        unsigned passing=0;
        for (unsigned a=cutoff;a<=255;a++) passing+=hist[a];
        if (!level) {
            if (!passing || passing==count) return t.tex;
            target=double(passing)/count;
            auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFormat width:w height:h mipmapped:YES];
            d.storageMode=MTLStorageModeShared; d.usage=MTLTextureUsageShaderRead;
            variant=[r->device newTextureWithDescriptor:d];
            if (!variant) return t.tex;
        } else {
            double best=fabs(double(passing)/count-target);
            before+=best;
            int split=cutoff;
            for (int a=255,n=0;a>0;a--) {
                n+=hist[a];
                double error=fabs(double(n)/count-target);
                if (error<best || (error==best && abs(a-int(cutoff))<abs(split-int(cutoff)))) {
                    best=error; split=a;
                }
            }
            if (split!=cutoff) {
                unsigned char lut[256];
                for (int a=0;a<256;a++) {
                    if (cutoff==1) lut[a]=a<split ? 0 : a;
                    else if (a<split) lut[a]=(128*a)/split;
                    else lut[a]=128+127*(a-split)/std::max(1,255-split);
                }
                lut[255]=255;
                for (size_t j=3;j<count*4;j+=4) data[j]=lut[data[j]];
            }
            unsigned accepted=0;
            for (size_t j=3;j<count*4;j+=4) accepted+=data[j]>=cutoff;
            after+=fabs(double(accepted)/count-target);
        }
        [variant replaceRegion:region mipmapLevel:level withBytes:data.data() bytesPerRow:w*4];
        w=std::max(w/2,1u); h=std::max(h/2,1u);
    }
    if (r->hidden) printf("Metal cutout: threshold %u, %u mips, coverage MAE %.6f -> %.6f\n",
                          cutoff,t.levels-1,before/(t.levels-1),after/(t.levels-1));
    t.coverage[slot]=variant;
    return variant;
}
void draw(GLenum primitive,int count,const void *indices=nullptr,GLenum type=0) {
    if (count<=0 || r->viewport.width<=0 || r->viewport.height<=0) return;
    int x=0,y=0,w=r->width,h=r->height;
    if (r->scissor) {
        x=std::max(0,r->rect[0]); y=std::max(0,r->rect[1]);
        w=std::min(w,r->rect[0]+r->rect[2])-x; h=std::min(h,r->rect[1]+r->rect[3])-y;
        if (w<=0 || h<=0) return;
    }
    MTLPrimitiveType kind=MTLPrimitiveTypeTriangle;
    int n=count;
    switch (primitive) {
        case GL_TRIANGLE_STRIP: kind=MTLPrimitiveTypeTriangleStrip; break;
        case GL_QUADS: n=(count/4)*6; break;
        case GL_TRIANGLE_FAN: case GL_POLYGON: n=(count-2)*3; break;
        case GL_LINES: kind=MTLPrimitiveTypeLine; break;
        case GL_LINE_LOOP: kind=MTLPrimitiveTypeLineStrip; n++; break;
        case GL_LINE_STRIP: kind=MTLPrimitiveTypeLineStrip; break;
    }
    if (n<=0) return;
    pass();
    auto e=r->encoder;
    MTLScissorRect sc={(NSUInteger)x,(NSUInteger)y,(NSUInteger)w,(NSUInteger)h};
    [e setViewport:r->viewport]; [e setScissorRect:sc];
    [e setRenderPipelineState:pipeline(kind)]; [e setDepthStencilState:depthState()];
    [e setStencilReferenceValue:r->ref];
    [e setDepthBias:r->bias ? r->offset : 0 slopeScale:r->bias ? r->slope : 0 clamp:0];
    [e setCullMode:!r->cull ? MTLCullModeNone : (r->cullSide==GL_BACK ? MTLCullModeBack : MTLCullModeFront)];
    [e setTriangleFillMode:r->lines ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
    State s={r->matrix[1],r->matrix[0],r->fogColor,r->clip ? r->plane : float4{0,0,0,1},
             {r->fog ? r->fogEnd : 0,r->alphaRef,r->stipple && kind<=MTLPrimitiveTypeLineStrip ? r->repeat : 0,r->pattern},
             {0,0,r->alpha ? r->alphaFunc : 0,r->units[0].op}};
    for (int i=0;i<2;i++) {
        const auto &u=r->units[i];
        unsigned name=u.enabled ? u.name : 0;
        if (r->view==ALICE_ORIGINAL_VIEW && r->textures.count(~name)) name=~name;
        Texture &t=r->textures[name];
        if (u.enabled && t.tex) s.flags[i]=u.mode;
        unsigned threshold=0;
        if (r->alpha && t.mips && u.enabled) {
            if (r->alphaFunc==GL_GREATER && r->alphaRef==0) threshold=1;
            if ((r->alphaFunc==GL_GEQUAL || r->alphaFunc==GL_LESS) && r->alphaRef==0.5f) threshold=128;
        }
        auto tex=threshold ? cutout(t,threshold) : t.tex;
        [e setFragmentTexture:tex ?: r->textures[0].tex atIndex:i];
        [e setFragmentSamplerState:sampler(t) atIndex:i];
    }
    [e setVertexBytes:&s length:sizeof(s) atIndex:1]; [e setFragmentBytes:&s length:sizeof(s) atIndex:1];
    Vertex *dst=allocate(n);
    for (int i=0;i<n;i++) {
        int j=i;
        if (primitive==GL_QUADS) { static const int q[]={0,1,2,0,2,3}; j=i/6*4+q[i%6]; }
        if (primitive==GL_POLYGON || primitive==GL_TRIANGLE_FAN) j=i%3 ? i/3+i%3 : 0;
        if (primitive==GL_LINE_LOOP && i==count) j=0;
        if (!indices) dst[i]=r->batch[j];
        else dst[i]=fetch(type==GL_UNSIGNED_INT ? ((const unsigned *)indices)[j] : ((const unsigned short *)indices)[j]);
    }
    [e drawPrimitives:kind vertexStart:0 vertexCount:n instanceCount:(aliceCompare && r->view==ALICE_BOTH ? 2 : 1)];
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
}

id<MTLDevice> AliceDevice() { return r->device; }
id<MTLCommandBuffer> AliceCommands() { endPass(); return commands(); }
id<MTLTexture> AliceColor() { return r->color; }
id<MTLTexture> AliceDepth() { return r->depth; }
double AliceGPUTimeMS() { return r->gpuMS; }
double AliceGPUIntervalMS() { return r->intervalMS; }
int AliceRasterStart(void *layer,int hidden) {
    r=new Raster;
    r->device=MTLCreateSystemDefaultDevice(); r->hidden=hidden;
    r->layer=(__bridge CAMetalLayer *)layer;
    r->layer.device=r->device; r->layer.pixelFormat=MTLPixelFormatBGRA8Unorm;
    r->layer.framebufferOnly=YES; r->layer.displaySyncEnabled=YES;
    r->profile=getenv("ALICE_PROFILE")!=nullptr;
    r->queue=[r->device newCommandQueue];
    NSError *error=nil;
    auto opts=[MTLCompileOptions new];
    opts.preprocessorMacros=@{@"ALICE_COMPARE":@(aliceCompare)};
    r->lib=[r->device newLibraryWithSource:[NSString stringWithUTF8String:shaderSource] options:opts error:&error];
    if (r->lib) {
        auto d=[MTLRenderPipelineDescriptor new];
        d.vertexFunction=[r->lib newFunctionWithName:@"screenVS"];
        d.fragmentFunction=[r->lib newFunctionWithName:@"screenPS"];
        d.colorAttachments[0].pixelFormat=r->layer.pixelFormat;
        r->present=[r->device newRenderPipelineStateWithDescriptor:d error:&error];
    }
    if (!r->present || !r->queue || !r->layer) {
        fprintf(stderr,"Metal raster: %s\n",error.localizedDescription.UTF8String ?: "device unavailable");
        AliceRasterStop(); return 0;
    }
    unsigned white=0xffffffff;
    arTexImage2D(GL_TEXTURE_2D,0,GL_RGBA,1,1,0,GL_RGBA,GL_UNSIGNED_BYTE,&white);
    printf("Metal raster: %s; native stage renderer; ray tracing %s\n",AliceGPUName(),r->device.supportsRaytracing ? "available" : "unavailable");
    return 1;
}
const char *AliceGPUName() { return r->device.name.UTF8String; }
void AliceRasterStop() {
    if (!r) return;
    commit(true);
    for (Slot &s:r->slots) wait(s.fence);
    delete r; r=nullptr;
}
void AliceRasterView(int view) {
    if (!aliceCompare || r->view==view) return;
    endPass();
    r->view=view;
}
int AliceOriginalView() { return aliceCompare && r->view==ALICE_ORIGINAL_VIEW; }
void AliceRasterSize(int w,int h,int dw,int dh) {
    if (!r || w<1 || h<1) return;
    r->layer.drawableSize=CGSizeMake(dw,dh);
    if (w==r->width && h==r->height) return;
    endPass();
    r->width=w; r->height=h; r->first=true;
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFormat width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModePrivate;
    d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    if (aliceCompare) { d.textureType=MTLTextureType2DArray; d.arrayLength=2; }
    r->colorLayers=[r->device newTextureWithDescriptor:d];
    d.pixelFormat=depthFormat; d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    r->depthLayers=[r->device newTextureWithDescriptor:d];
    r->color=r->colorLayers; r->depth=r->depthLayers;
    if (aliceCompare) {
        auto view=[](id<MTLTexture> tex,NSUInteger i) {
            return [tex newTextureViewWithPixelFormat:tex.pixelFormat textureType:MTLTextureType2D
                        levels:NSMakeRange(0,1) slices:NSMakeRange(i,1)];
        };
        r->color=view(r->colorLayers,0); r->depth=view(r->depthLayers,0); r->original=view(r->colorLayers,1);
        check(r->original && r->color && r->depth);
    }
    arViewport(0,0,w,h); arScissor(0,0,w,h);
}
static void presentInto(id<MTLTexture> target) {
    auto d=[MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture=target;
    d.colorAttachments[0].loadAction=aliceCompare ? MTLLoadActionClear : MTLLoadActionDontCare;
    d.colorAttachments[0].clearColor=MTLClearColorMake(.008,.009,.012,1);
    d.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto e=[commands() renderCommandEncoderWithDescriptor:d];
    [e setRenderPipelineState:r->present];
    for (int i=0;i<=aliceCompare;i++) {
        if (aliceCompare) {
            double dw=target.width,dh=target.height;
            double scale=std::min(dw/(2*r->width),dh/r->height);
            double w=floor(scale*r->width),h=floor(scale*r->height);
            MTLViewport v={floor(dw*.5)+(i-1)*w,floor((dh-h)*.5),w,h,0,1};
            [e setViewport:v];
        }
        [e setFragmentTexture:(aliceCompare && !i ? r->original : r->color) atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
}
// Exercise the real viewport, vertical orientation, color conversion and
// letterbox clear on a hidden frame. A raw two-texture copy proves none of
// those. The test target mimics a fullscreen drawable with twice the height.
int AliceRasterCheckPair(const unsigned char *rgb) {
    int w=2*r->width,h=r->height;
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:r->layer.pixelFormat width:w height:2*h mipmapped:NO];
    d.storageMode=MTLStorageModeShared; d.usage=MTLTextureUsageRenderTarget;
    auto test=[r->device newTextureWithDescriptor:d];
    if (!test) return 0;
    presentInto(test); commit(true);
    std::vector<unsigned char> bgra(size_t(w)*h*8);
    [test getBytes:bgra.data() bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,2*h) mipmapLevel:0];
    for (int y=0;y<2*h;y++) for (int x=0;x<w;x++) for (int c=0;c<3;c++) {
        int row=y-h/2, value=bgra[4*(y*w+x)+2-c];
        if (row<0 || row>=h) { if (value>4) return 0; }
        else if (abs(value-rgb[3*((h-row-1)*w+x)+c])>1) return 0;
    }
    printf("Comparison: display compositor verified %dx%d\n",w,2*h);
    return 1;
}
void AliceRasterPresent() {
    endPass();
    if (!r->hidden) {
        auto drawable=[r->layer nextDrawable];
        if (drawable) {
            presentInto(drawable.texture);
            if (AliceControlActive()) [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
                AliceControlPresented(shown.presentedTime);
            }];
            [r->cb presentDrawable:drawable];
        }
    }
    commit(false);
    if (r->times.size()>=60) {
        auto &v=r->times;
        std::sort(v.begin(),v.end());
        printf("Metal GPU: %.2f ms p50 %.2f ms p95, %.1f MiB allocated\n",v[30],v[57],r->device.currentAllocatedSize/1048576.0);
        auto &u=r->intervals;
        std::sort(u.begin(),u.end());
        printf("Metal interval: %.2f ms p50 %.2f ms p95\n",u[30],u[57]);
        v.clear(); u.clear();
    }
}
int AliceTextureCopy(unsigned name,unsigned level,unsigned w,unsigned h,unsigned cutoff,void *out) {
    auto t=cutout(r->textures[name],cutoff);
    if (!t || level>=r->textures[name].levels || std::max(NSUInteger(1),t.width>>level)!=w || std::max(NSUInteger(1),t.height>>level)!=h) return 0;
    [t getBytes:out bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:level];
    return 1;
}
void arFinish() { commit(true); }
void arClear(GLbitfield bits) { pass(bits); }
void arClearColor(float a,float b,float c,float d) { r->clear=MTLClearColorMake(a,b,c,d); }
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
void arLineWidth(float) {} // Metal raster lines are one pixel wide.
void arShadeModel(GLenum) {} // Alice supplies interpolated colors.
void arDrawBuffer(GLenum) {} // Single, non-stereo render target.
void arCallList(unsigned) {} // Display lists are never generated on this backend.
void arFogf(GLenum p,float v) { if (p==GL_FOG_END) r->fogEnd=v; }
void arFogfv(GLenum p,const float *v) { if (p==GL_FOG_COLOR) memcpy(&r->fogColor,v,16); }
void arClipPlane(GLenum,const double *eq) {
    float4 v={(float)eq[0],(float)eq[1],(float)eq[2],(float)eq[3]};
    r->plane=simd_mul(simd_transpose(simd_inverse(r->matrix[0])),v);
}
void arMatrixMode(GLenum mode) { r->matrixUnit=mode==GL_PROJECTION; }
void arLoadIdentity() { r->matrix[r->matrixUnit]=matrix_identity_float4x4; }
void arLoadMatrixf(const float *m) { memcpy(&r->matrix[r->matrixUnit],m,64); }
void arPushMatrix() { auto i=r->matrixUnit; r->stack[i].push_back(r->matrix[i]); }
void arPopMatrix() { auto i=r->matrixUnit; auto &s=r->stack[i]; if (!s.empty()) { r->matrix[i]=s.back(); s.pop_back(); } }
void arOrtho(double a,double b,double c,double d,double e,double f) {
    auto &m=r->matrix[r->matrixUnit]; auto t=matrix_identity_float4x4;
    t.columns[0].x=2/(b-a); t.columns[1].y=2/(d-c); t.columns[2].z=-2/(f-e);
    t.columns[3].x=-(a+b)/(b-a); t.columns[3].y=-(c+d)/(d-c); t.columns[3].z=-(e+f)/(f-e);
    m=simd_mul(m,t);
}
void arTranslatef(float x,float y,float z) { auto &m=r->matrix[r->matrixUnit]; m.columns[3]=simd_mul(m,float4{x,y,z,1}); }
void arActiveTexture(GLenum v) { r->unit=v==GL_TEXTURE1; }
void arClientActiveTexture(GLenum v) { r->client=v==GL_TEXTURE1; }
void arBindTexture(GLenum,unsigned name) { r->units[r->unit].name=name; }
// Engine image names run from 1024 to 1024+MAX_DRAWIMAGES; the complement
// is private to this backend and never enters the engine or the ray atlas.
void AliceBindOriginal(unsigned name) { arBindTexture(GL_TEXTURE_2D,~name); }
void arDeleteTextures(int count,const unsigned *names) {
    for (int i=0;i<count;i++) if (names[i]) {
        r->textures.erase(names[i]);
        if (aliceCompare) r->textures.erase(~names[i]);
    }
}
void arTexParameterf(GLenum,GLenum key,float x) {
    auto &t=r->textures[r->units[r->unit].name];
    if (key==GL_TEXTURE_WRAP_S) t.clampS=x!=GL_REPEAT;
    if (key==GL_TEXTURE_WRAP_T) t.clampT=x!=GL_REPEAT;
    if (key==GL_TEXTURE_MAG_FILTER) t.nearest=x==GL_NEAREST;
    if (key==GL_TEXTURE_MIN_FILTER) t.mips=x!=GL_NEAREST && x!=GL_LINEAR;
}
void arTexParameterfv(GLenum,GLenum,const float *) {} // Border colors: clamp to last valid texel.
void arTexEnvf(GLenum,GLenum key,float x) {
    if (key==GL_TEXTURE_ENV_MODE) r->units[r->unit].mode=x;
    if (key==GL_COMBINE_RGB) r->units[r->unit].op=x;
}
void arTexImage2D(GLenum,int level,int format,int w,int h,int,GLenum,GLenum,const void *data) {
    if (w<1 || h<1 || level<0) return;
    Texture &t=r->textures[r->units[r->unit].name];
    if (level==0) {
        // New storage for cinematic frames: a previous upload can still be in flight.
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFormat width:w height:h mipmapped:YES];
        d.storageMode=MTLStorageModeShared; d.usage=MTLTextureUsageShaderRead;
        t.tex=[r->device newTextureWithDescriptor:d]; t.levels=0;
        check(t.tex!=nil);
    }
    if (level>=t.tex.mipmapLevelCount || !data) return;
    for (int i=0;i<2;i++) { t.checked[i]=false; t.coverage[i]=nil; }
    std::vector<unsigned> opaque;
    if (format==3 || format==GL_RGB || format==GL_RGB8 || format==GL_RGB5) {
        opaque.resize(w*h); memcpy(opaque.data(),data,w*h*4);
        for (auto &v:opaque) v|=0xff000000;
        data=opaque.data();
    }
    [t.tex replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:level withBytes:data bytesPerRow:w*4];
    t.levels=level+1;
}
void arVertexPointer(int,GLenum,int stride,const void *p) { r->positions.set(p,stride ?: 12); }
void arColorPointer(int,GLenum,int stride,const void *p) { r->colors.set(p,stride ?: 4); }
void arTexCoordPointer(int,GLenum,int stride,const void *p) { r->units[r->client].uv.set(p,stride ?: 8); }
void arMultiTexCoord2f(GLenum unit,float x,float y) { float *v=r->current.uv[unit==GL_TEXTURE1 || unit==1]; v[0]=x; v[1]=y; }
void arTexCoord2f(float x,float y) { arMultiTexCoord2f(0,x,y); }
void arTexCoord2fv(const float *v) { arTexCoord2f(v[0],v[1]); }
void arColor4f(float a,float b,float c,float d) {
    float rgba[]={a,b,c,d}; for (int j=0;j<4;j++) r->current.c[j]=lrintf(255*std::clamp(rgba[j],0.f,1.f));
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
void arReadPixels(int x,int y,int w,int h,GLenum format,GLenum,void *dst) {
    bool depth=format==GL_DEPTH_COMPONENT,stencil=format==GL_STENCIL_INDEX;
    bool pair=aliceCompare && !x && w==2*r->width && !depth && !stencil;
    if (!dst || w<=0 || h<=0 || x<0 || y<0 || (!pair && x+w>r->width) || y+h>r->height) return;
    size_t row=(w*(stencil ? 1 : 4)+255)&~255;
    auto buf=[r->device newBufferWithLength:row*h options:MTLResourceStorageModeShared]; check(buf!=nil);
    auto e=[AliceCommands() blitCommandEncoder];
    int width=pair ? r->width : w;
    for (int i=0;i<=(int)pair;i++) {
        auto source=depth || stencil ? r->depth : (pair && !i ? r->original : r->color);
        [e copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x,y,0)
            sourceSize:MTLSizeMake(width,h,1) toBuffer:buf destinationOffset:i*width*4 destinationBytesPerRow:row destinationBytesPerImage:0
            options:depth ? MTLBlitOptionDepthFromDepthStencil : (stencil ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone)];
    }
    [e endEncoding]; commit(true);
    size_t bytes=w*(stencil ? 1 : format==GL_RGB ? 3 : 4),stride=(bytes+r->pack-1)&~size_t(r->pack-1);
    for (int j=0;j<h;j++) {
        auto src=(const unsigned char *)buf.contents+j*row;
        auto out=(unsigned char *)dst+j*stride;
        if (format==GL_RGB) for (int i=0;i<w;i++) memcpy(out+3*i,src+4*i,3);
        else memcpy(out,src,bytes);
    }
}

extern "C" int AliceMain(int argc,char **argv);
extern "C" void AliceFrame();
extern "C" void AliceRunFrame() { @autoreleasepool { AliceFrame(); } }
int main(int argc,char **argv) { @autoreleasepool { return AliceMain(argc,argv); } }
