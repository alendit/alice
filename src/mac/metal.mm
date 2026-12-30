// Secondary lighting shares the primary renderer's device, commands and targets.
// A static BLAS is built once. A second BLAS contains this frame's posed meshes.
#import <Foundation/Foundation.h>
#include <simd/simd.h>
#import <MetalFX/MetalFX.h>
#include <algorithm>
#include <cmath>
#include <map>
#include <string>
#include <unordered_map>
#include <vector>
#include "raster.h"
#include "metal.h"
#include "geometry.h"
#include "fixtures.h"
#include "pacing.h"
#include "stage-timing.h"
#include <array>
#include "control.h"

static const char *shaderSource =
#include "lighting.inc"
#include "relief.inc"
#include "look.inc"
#include "path.inc"
#include "lens.inc"
;

namespace {
using namespace simd;
struct Frame {
    float4x4 vp, previous;
    float4 eye, effects;
    uint4 info, viewport, counts, options; // resolution/frame/mode, native rect, static triangles & lights
    float4 sun, direction, ambient, gain, floor, cell;
    float4x4 inverse;
    uint4 path;
    float4 jitter, fog, portal, skyX, skyY, skyZ, clouds;
    uint4 sequence, recon;
    float4 lastEye;
    uint4 style, lighting;
    float localColor, portrait;
};
struct Candidates { unsigned ids[8]; };
struct Sample { float4 direct, baked; };
static_assert(sizeof(Frame)==608 && sizeof(AliceVertex)==92 && sizeof(AliceLayers)==272 && sizeof(AliceMedium)==48 && sizeof(AliceLight)==48);
using Emitter=alicefx::Area;
struct AuditFace { unsigned image; const char *route; float area; };
// A small, disposable hint per map + GPU + render configuration. Never touch
// game saves, write from a completion callback, or do file I/O in draw().
struct UltraPacing {
    alicept::Pacing clock;
    std::array<int,7> config{};
    NSString *file, *key;
    NSMutableDictionary *saved;
    bool dirty=false;

    void load(NSString *directory,NSString *map) {
        file=[directory stringByAppendingPathComponent:[map stringByAppendingString:@"-pacing.plist"]];
        saved=[NSMutableDictionary dictionaryWithContentsOfFile:file] ?: [NSMutableDictionary dictionary];
        if (saved.count>16) [saved removeAllObjects];
    }
    void finish() {
        if (!key) return;
        if (clock.learned && ![saved[key] isEqual:@(clock.learned)]) {
            if (!saved[key] && saved.count>=16) [saved removeObjectForKey:saved.allKeys.firstObject];
            saved[key]=@(clock.learned);
            dirty=true;
        }
        key=nil;
    }
    void flush() {
        finish();
        if (dirty && ![saved writeToFile:file atomically:YES])
            fprintf(stderr,"Metal: couldn't save optional pacing cache\n");
    }
    float scale(const AliceView &v,uint64_t gpu,unsigned age) {
        float budget=std::clamp(v.budgetMS,8.f,80.f);
        int flags=v.denoiser | v.reconstruction<<1 | v.adaptive<<2 | v.restir<<3 | v.history<<4;
        std::array<int,7> next={v.width,v.height,v.upscaler,v.gi>0 ? v.bounces : 0,v.samples,flags,int(std::round(budget*100))};
        if (!key || config!=next) {
            finish();
            config=next;
            key=[NSString stringWithFormat:@"v1-%llx-%dx%d-%d-%d-%d-%d-%d",(unsigned long long)gpu,
                 v.width,v.height,v.upscaler,next[3],v.samples,flags,next[6]];
            id value=saved[key];
            NSInteger hint=[value isKindOfClass:NSNumber.class] ? [value integerValue] : 0;
            int start=hint>=clock.low && hint<=clock.high ? int(hint) : 0;
            clock.start(v.width,v.height,budget,start);
            printf("Metal pacing: %.2f ms, %s start %d/16\n",budget,start ? "warm" : "cold",clock.level);
        } else if (age>5) {
            // Discard the old grid's in-flight samples and the first frames
            // without history. A single slow completion isn't a downshift.
            clock.observe(float(AliceGPUIntervalMS()),budget);
        }
        return clock.level/float(clock.high);
    }
};
struct Scene {
    UltraPacing pacing;
    alicept::StageClock stages;
    id<MTLDevice> device;
    id<MTLRenderPipelineState> raster, resolve;
    id<MTLDepthStencilState> writeDepth;
    id<MTLComputePipelineState> prepare, integrate, publish, prefilter, repair, filter, detail;
    id<MTLTexture> hitGuide[2], waveD, waveS;
    id<MTLBuffer> cache, candidatesGI, owners, previousLights;
    uint64_t lightStamp=0;
    std::vector<AliceLight> previousSources;
    unsigned recentlyMoved=0;
    id<MTLFXTemporalScaler> scaler;
    id<MTLTexture> output, radiance, depth, velocity, gloss, surfaceColor[2];
    float sharpness=0; // final display only; never part of a history key
    id<MTLComputePipelineState> sharpenPrimary;
    id<MTLTexture> primaryCopy;
    id<MTLComputePipelineState> scatter, extract, reduce, develop;
    id<MTLRenderPipelineState> motes,pane;
    std::vector<AliceVertex> panes;
    std::unordered_map<unsigned,alicefx::LanternGlass> lanterns;
    std::vector<float3> pixies;
    id<MTLBuffer> paneMesh;
    id<MTLTexture> linearFilm, air, halo[5];
    id<MTLBuffer> accents;
    unsigned numAccents=0;
    struct Ornament { unsigned index,instances; };
    std::vector<Ornament> ornaments;
    bool particles=false;
    id<MTLTexture> specular[2], reservoir[2], fresh;
    id<MTLBuffer> emitters, stripped, layerTable, volumeTable;
    std::vector<AliceLayers> layers;
    size_t staticLayers=0;
    bool auditTextures=false, auditSurfaces=false;
    std::vector<AuditFace> auditFaces;
    std::unordered_map<unsigned,std::string> auditNames;
    std::vector<AliceMedium> volumes;
    std::vector<Emitter> staticEmissive;
    alicefx::Tree staticTree;
    alicefx::Events events;
    unsigned dynamicRoot=0;
    id<MTLBuffer> tree, changed, fixedNodes, fixedAreas;
    std::unordered_map<unsigned,unsigned> roles;
    unsigned details=0, animation=0, testImage=0;
    bool ultra=false;
    unsigned relief=0, look=0, bloom=0, region=0, reliefFaces=0, reliefSkipped=0;
    std::vector<unsigned> reliefPixels;
    std::unordered_map<unsigned,unsigned> reliefMaps;
    id<MTLBuffer> reliefTable;
    alicegeo::Refiner geometry;
    std::unordered_map<unsigned,alicegeo::Height> heights;
    bool imageChanged=false, movingUV=false;
    unsigned numEmitters=0, accumulated=0;
    bool water=false;
    int upscaler=ALICE_SPATIAL;
    uint64_t snapshot=0;
    bool textureHistory=false;
    int allocation=0, outputW=0, outputH=0;
    id<MTLDepthStencilState> depthTest;
    id<MTLComputePipelineState> trace, compose, calibrate;
    id<MTLAccelerationStructure> world, posed, scene, staticScene;
    id<MTLBuffer> mesh, imageTable, texels, lights, candidates, inactiveCounters;
    id<MTLBuffer> staticMesh, staticLights, staticIDs;
    id<MTLTexture> probes;
    id<MTLTexture> position[2], history[2], moments[2], base, baked, z, motion;
    int width=0,height=0;
    unsigned frame=0, staticCount=0, staticLightsCount=0;
    bool dynamicSeen=false, valid=true;
    float quality=1, gpuAverage=0;
    unsigned observed=0, headroom=0, retry=0;
    float ceiling=1, lastBudget=0;
    int lastArea=0,lastPreset=-1;
    Frame last={};
    float3 forward={};
    std::vector<AliceVertex> vertices;
    std::vector<Candidates> shortlist;
    std::vector<AliceLight> sources;
    std::vector<uint4> images;
    // Published offsets address the entire atlas. The CPU stages only the
    // unpublished suffix; it never reallocates a map's worth of old paint.
    size_t residentTexels=0;
    std::vector<unsigned> pixels;
    std::unordered_map<uint64_t,unsigned> index;
    std::unordered_map<uint64_t,unsigned> pose,previousPose;
    std::vector<AliceVertex> previousVertices;
};
Scene *s=nullptr;
const MTLPixelFormat formats[]={MTLPixelFormatRGBA32Float,MTLPixelFormatRGBA8Unorm,MTLPixelFormatRGBA16Float,MTLPixelFormatRGBA32Float};

bool fail(NSString *reason) {
    fprintf(stderr,"Metal RT: %s\n",reason.UTF8String ?: "resource allocation failed");
    return false;
}
float3 xyz(const float *v) { return {v[0],v[1],v[2]}; }
float4 rgba(const float *v) { return {v[0],v[1],v[2],0}; }
bool setup() {
    auto d=s->device=AliceDevice();
    s->stages.start(d);
    // Also bound for empty typed scene arrays. Metal requires room for
    // one element even at count zero (e.g. 48-byte fog, 272-byte layers).
    s->inactiveCounters=[d newBufferWithLength:sizeof(AliceLayers) options:MTLResourceStorageModeShared];
    if (!s->inactiveCounters) return fail(nil);
    if (!d.supportsRaytracing) return fail(@"ray tracing is not supported on this device");
    NSError *error=nil;
    MTLCompileOptions *options=nil;
    if (s->auditSurfaces) {
        options=[MTLCompileOptions new];
        options.preprocessorMacros=@{@"ALICE_SURFACE_AUDIT": @1};
    }
    auto lib=[d newLibraryWithSource:[NSString stringWithUTF8String:shaderSource] options:options error:&error];
    if (!lib) return fail(error.localizedDescription);
    MTLRenderPipelineDescriptor *pipeline=[MTLRenderPipelineDescriptor new];
    pipeline.vertexFunction=[lib newFunctionWithName:@"worldVS"];
    pipeline.fragmentFunction=[lib newFunctionWithName:@"worldPS"];
    for (int i=0;i<4;i++) pipeline.colorAttachments[i].pixelFormat=formats[i];
    pipeline.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    s->raster=[d newRenderPipelineStateWithDescriptor:pipeline error:&error];
    if (!s->raster) return fail(error.localizedDescription);
    MTLDepthStencilDescriptor *depth=[MTLDepthStencilDescriptor new];
    depth.depthWriteEnabled=YES; depth.depthCompareFunction=MTLCompareFunctionLess;
    s->depthTest=[d newDepthStencilStateWithDescriptor:depth];
    s->trace=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"traceLighting"] error:&error];
    if (!s->trace) return fail(error.localizedDescription);
    s->compose=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"composite"] error:&error];
    if (!s->compose) return fail(error.localizedDescription);
    s->sharpenPrimary=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sharpenPrimary"] error:&error];
    if (!s->sharpenPrimary) return fail(error.localizedDescription);
    s->calibrate=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"measure"] error:&error];
    if (!s->calibrate || !s->depthTest) return fail(error.localizedDescription);
    if (s->look) {
        s->scatter=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"scatterAir"] error:&error];
        if (!s->scatter) return fail(error.localizedDescription);
        s->extract=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"extractSources"] error:&error];
        if (!s->extract) return fail(error.localizedDescription);
        s->reduce=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"shrinkGlow"] error:&error];
        if (!s->reduce) return fail(error.localizedDescription);
        s->develop=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"developFilm"] error:&error];
        if (!s->develop) return fail(error.localizedDescription);
        auto dust=[MTLRenderPipelineDescriptor new];
        dust.vertexFunction=[lib newFunctionWithName:@"moteVS"];
        dust.fragmentFunction=[lib newFunctionWithName:@"motePS"];
        auto attachment=dust.colorAttachments[0];
        attachment.pixelFormat=MTLPixelFormatRGBA16Float;
        attachment.blendingEnabled=YES;
        attachment.sourceRGBBlendFactor=attachment.sourceAlphaBlendFactor=MTLBlendFactorOne;
        attachment.destinationRGBBlendFactor=attachment.destinationAlphaBlendFactor=MTLBlendFactorOne;
        s->motes=[d newRenderPipelineStateWithDescriptor:dust error:&error];
        if (!s->motes) return fail(error.localizedDescription);
        if (s->look==ALICE_WONDERLAND) {
            dust.vertexFunction=[lib newFunctionWithName:@"paneVS"];
            dust.fragmentFunction=[lib newFunctionWithName:@"panePS"];
            s->pane=[d newRenderPipelineStateWithDescriptor:dust error:&error];
            if (!s->pane) return fail(error.localizedDescription);
        }
    }
    // Resolve both color and depth so native particles and decals can depth test.
    pipeline=[MTLRenderPipelineDescriptor new];
    pipeline.vertexFunction=[lib newFunctionWithName:@"resolveVS"];
    pipeline.fragmentFunction=[lib newFunctionWithName:@"resolvePS"];
    pipeline.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    pipeline.depthAttachmentPixelFormat=pipeline.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
    s->resolve=[d newRenderPipelineStateWithDescriptor:pipeline error:&error];
    if (!s->resolve) return fail(error.localizedDescription);
    depth.depthCompareFunction=MTLCompareFunctionAlways;
    s->writeDepth=[d newDepthStencilStateWithDescriptor:depth];
    s->prepare=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"preparePaths"] error:&error];
    if (!s->prepare) return fail(error.localizedDescription);
    s->integrate=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"integratePaths"] error:&error];
    if (!s->integrate) return fail(error.localizedDescription);
    s->publish=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"publishCells"] error:&error];
    if (!s->publish) return fail(error.localizedDescription);
    s->repair=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"repairPaths"] error:&error];
    if (!s->repair) return fail(error.localizedDescription);
    s->prefilter=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"prefilterPaths"] error:&error];
    if (!s->prefilter) return fail(error.localizedDescription);
    s->detail=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"resolveDetail"] error:&error];
    if (!s->detail) return fail(error.localizedDescription);
    s->filter=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"filterPaths"] error:&error];
    return (s->filter && s->writeDepth) || fail(error.localizedDescription);
}
template<typename T> id<MTLBuffer> upload(const std::vector<T> &data) {
    return [s->device newBufferWithBytes:data.data() length:data.size()*sizeof(T) options:MTLResourceStorageModeShared];
}
constexpr size_t texelLimit=128u*1024*1024; // RGBA8 words, unchanged 512 MiB cap
bool publishPaint(id<MTLCommandBuffer> cb) {
    if (s->pixels.empty()) return s->texels!=nil;
    const size_t old=s->residentTexels,added=s->pixels.size(),used=old+added;
    if (used>texelLimit) return false;
    // Older frames own their image tables and cannot address the new suffix.
    // Append there without waiting for them. On the rare capacity change,
    // preserve the immutable prefix on the GPU, before the next trace.
    bool grow=used*sizeof(unsigned)>s->texels.length;
    if (grow) {
        size_t spare=(s->ultra ? 16u : 4u)*1024*1024;
        size_t capacity=std::min(texelLimit,used+spare);
        auto next=[s->device newBufferWithLength:capacity*sizeof(unsigned) options:MTLResourceStorageModeShared];
        if (!next && capacity>used)
            next=[s->device newBufferWithLength:used*sizeof(unsigned) options:MTLResourceStorageModeShared];
        if (!next) return false;
        if (old) {
            auto copy=[cb blitCommandEncoder];
            if (!copy) return false;
            [copy copyFromBuffer:s->texels sourceOffset:0 toBuffer:next destinationOffset:0 size:old*sizeof(unsigned)];
            [copy endEncoding];
        }
        s->texels=next;
    }
    memcpy((unsigned *)s->texels.contents+old,s->pixels.data(),added*sizeof(unsigned));
    if (old && getenv("ALICE_PROFILE"))
        printf("Metal paint append: %zu bytes, %.2f MiB resident, prefix blit %zu bytes\n",
               added*sizeof(unsigned),used/262144.,grow ? old*sizeof(unsigned) : size_t(0));
    s->residentTexels=used;
    if (old) s->pixels.clear(); else std::vector<unsigned>().swap(s->pixels);
    return true;
}
id<MTLAccelerationStructure> accelerate(id<MTLCommandBuffer> cb,MTLAccelerationStructureDescriptor *d) {
    auto sizes=[s->device accelerationStructureSizesWithDescriptor:d];
    auto a=[s->device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    auto scratch=[s->device newBufferWithLength:std::max(NSUInteger(256),sizes.buildScratchBufferSize) options:MTLResourceStorageModePrivate];
    if (!a || !scratch) return nil;
    auto e=[cb accelerationStructureCommandEncoder];
    [e buildAccelerationStructure:a descriptor:d scratchBuffer:scratch scratchBufferOffset:0];
    [e endEncoding]; return a;
}
id<MTLAccelerationStructure> triangles(id<MTLCommandBuffer> cb,unsigned start,unsigned count) {
    auto g=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    g.vertexBuffer=s->mesh; g.vertexStride=sizeof(AliceVertex); g.vertexBufferOffset=start*sizeof(AliceVertex);
    g.vertexFormat=MTLAttributeFormatFloat3; g.triangleCount=count/3; g.opaque=YES;
    auto d=[MTLPrimitiveAccelerationStructureDescriptor descriptor]; d.geometryDescriptors=@[g];
    if (start) d.usage=MTLAccelerationStructureUsagePreferFastBuild;
    return accelerate(cb,d);
}
id<MTLAccelerationStructure> instances(id<MTLCommandBuffer> cb) {
    auto d=[MTLInstanceAccelerationStructureDescriptor descriptor];
    d.instancedAccelerationStructures=s->posed ? @[s->world,s->posed] : @[s->world];
    d.instanceCount=d.instancedAccelerationStructures.count;
    MTLAccelerationStructureInstanceDescriptor entries[2]={};
    for (unsigned i=0;i<d.instanceCount;i++) {
        entries[i].mask=0xff; entries[i].accelerationStructureIndex=i;
        for (int j=0;j<3;j++) entries[i].transformationMatrix.columns[j].elements[j]=1;
    }
    d.instanceDescriptorBuffer=[s->device newBufferWithBytes:entries length:sizeof(entries) options:MTLResourceStorageModeShared];
    if (!d.instanceDescriptorBuffer) return nil;
    return accelerate(cb,d);
}
void bind(id<MTLComputeCommandEncoder> e,const Frame &frame) {
    [e setBytes:&frame length:sizeof(frame) atIndex:0]; [e setBuffer:s->mesh offset:0 atIndex:1];
    [e setAccelerationStructure:s->scene atBufferIndex:2];
    [e useResource:s->world usage:MTLResourceUsageRead];
    if (s->posed) [e useResource:s->posed usage:MTLResourceUsageRead];
    [e setBuffer:s->imageTable offset:0 atIndex:3]; [e setBuffer:s->texels offset:0 atIndex:4];
    [e setBuffer:s->lights offset:0 atIndex:5]; [e setBuffer:s->candidates offset:0 atIndex:6];
}
// Cache the measured response, not a replacement lightmap. Key includes the
// posed-independent mesh, material pixels, visibility lists and shader revision.
uint64_t fingerprint(uint64_t h,const void *bytes,size_t size) {
    auto p=(const unsigned char *)bytes;
    for (size_t i=0;i<size;i++) h=(h^p[i])*1099511628211ULL;
    return h;
}
NSArray *triple(float4 v) { return @[@(v.x),@(v.y),@(v.z)]; }
bool loadTriple(id a,float4 &v,float limit) {
    if (![a isKindOfClass:NSArray.class] || [a count]!=3) return false;
    for (int i=0;i<3;i++) {
        if (![a[i] isKindOfClass:NSNumber.class]) return false;
        float x=[a[i] floatValue]; if (!isfinite(x) || x<0 || x>limit) return false;
        v[i]=x;
    }
    return true;
}
// Train a coarse ambient field, not a second lightmap. Linear splats use only
// training triangles. Unsupported cells shrink back to the global fit. Keep
// the lattice small even on maps with outlying sky/portal geometry.
struct Probes {
    unsigned nx,ny,nz;
    std::vector<float4> cells;
    const AliceVertex *mesh;
    Probes(Frame &f) {
        mesh=(const AliceVertex *)s->staticMesh.contents;
        float3 lo=xyz(mesh->p),hi=lo;
        for (unsigned i=1;i<s->staticCount;i++) {
            float3 p=xyz(mesh[i].p);
            lo=simd_min(lo,p); hi=simd_max(hi,p);
        }
        float step=256;
        for (;;) {
            float3 extent=(hi-lo)/step;
            float3 dims={ceilf(extent.x)+2,ceilf(extent.y)+2,ceilf(extent.z)+2};
            if (simd_reduce_max(dims)<=256 && dims.x*dims.y*dims.z<=262144) {
                nx=dims.x; ny=dims.y; nz=dims.z; break;
            }
            step*=2;
        }
        f.cell={lo.x,lo.y,lo.z,1.f/step};
        cells.resize(size_t(nx)*ny*nz);
    }
    template<class Fn> void visit(unsigned id,const Frame &f,Fn apply) const {
        auto a=mesh+3*id;
        float3 center=(xyz(a[0].p)+xyz(a[1].p)+xyz(a[2].p))/3.f;
        float3 p=simd_max((center-f.cell.xyz)*f.cell.w,float3{});
        unsigned x=std::min(unsigned(p.x),nx-2),y=std::min(unsigned(p.y),ny-2),z=std::min(unsigned(p.z),nz-2);
        float3 t=simd_clamp(p-float3{float(x),float(y),float(z)},0.f,1.f);
        for (unsigned k=0;k<8;k++) {
            float w=((k&1) ? t.x : 1-t.x)*((k&2) ? t.y : 1-t.y)*((k&4) ? t.z : 1-t.z);
            apply(x+(k&1)+nx*(y+((k>>1)&1)+ny*(z+(k>>2))),w);
        }
    }
    float4 sample(unsigned id,const Frame &f) const {
        float4 out={}; visit(id,f,[&](unsigned j,float w){out+=w*cells[j];}); return out;
    }
    bool load(id rows) {
        if (![rows isKindOfClass:NSArray.class] || [rows count]>cells.size()) return false;
        for (id row in rows) {
            if (![row isKindOfClass:NSArray.class] || [row count]!=2 || ![row[0] isKindOfClass:NSNumber.class]) return false;
            NSUInteger j=[row[0] unsignedIntegerValue];
            if (j>=cells.size() || !loadTriple(row[1],cells[j],1)) return false;
            cells[j].w=1;
        }
        return true;
    }
    NSArray *train(const Sample *p,const Frame &f) {
        std::fill(cells.begin(),cells.end(),float4{});
        for (unsigned i=0;i<f.counts.x;i++) if (i%5 && p[i].baked.w) {
            float4 err=simd_clamp(p[i].baked-f.gain*p[i].direct-f.floor,-0.4f,0.4f);
            err.w=1;
            visit(i,f,[&](unsigned j,float w){cells[j]+=w*err;});
        }
        NSMutableArray *rows=[NSMutableArray array];
        for (unsigned j=0;j<cells.size();j++) {
            auto &c=cells[j];
            if (c.w<0.25f) { c={}; continue; }
            c=simd_clamp(f.floor+c/(c.w+3.f),0.f,1.f); c.w=1;
            [rows addObject:@[@(j),triple(c)]];
        }
        return rows;
    }
    bool upload(const Frame &f) {
        for (auto &c:cells) if (!c.w) c=f.floor;
        auto d=[MTLTextureDescriptor new];
        d.textureType=MTLTextureType3D; d.pixelFormat=MTLPixelFormatRGBA32Float;
        d.width=nx; d.height=ny; d.depth=nz; d.storageMode=MTLStorageModeShared; d.usage=MTLTextureUsageShaderRead;
        s->probes=[s->device newTextureWithDescriptor:d];
        if (!s->probes) return fail(nil);
        [s->probes replaceRegion:MTLRegionMake3D(0,0,0,nx,ny,nz) mipmapLevel:0 slice:0 withBytes:cells.data()
                   bytesPerRow:nx*sizeof(float4) bytesPerImage:nx*ny*sizeof(float4)];
        return true;
    }
};
bool fit(id<MTLCommandBuffer> cb,const AliceEnvironment &env,const char *map,const char *profile) {
    auto &f=s->last;
    f.sun=rgba(env.sun); f.direction=rgba(env.direction); f.ambient=rgba(env.ambient);
    f.counts={s->staticCount/3,s->staticLightsCount,0,0};
    uint64_t stamp=fingerprint(14695981039346656037ULL,shaderSource,strlen(shaderSource));
    stamp=fingerprint(stamp,&env,sizeof(env));
    for (id<MTLBuffer> b in @[s->mesh,s->lights,s->candidates,s->imageTable]) stamp=fingerprint(stamp,b.contents,b.length);
    // Do not fingerprint the unused streaming capacity or change cache keys.
    stamp=fingerprint(stamp,s->texels.contents,s->residentTexels*sizeof(unsigned));
    NSString *dir=[[NSString stringWithUTF8String:profile] stringByAppendingPathComponent:@"lighting"];
    NSString *name=[NSString stringWithUTF8String:map].lastPathComponent;
    if (AliceUltraPreset() && !s->auditSurfaces) s->pacing.load(dir,name);
    NSString *file=[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%016llx.json",name,stamp]];
    NSData *data=[NSData dataWithContentsOfFile:file];
    NSDictionary *cache=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    Probes grid(f);
    bool cached=[cache isKindOfClass:NSDictionary.class] && [cache[@"solver"] isEqual:@4] &&
                loadTriple(cache[@"gain"],f.gain,3) && loadTriple(cache[@"floor"],f.floor,1) && grid.load(cache[@"probes"]);
    id<MTLBuffer> samples=nil;
    if (!cached) {
        samples=[s->device newBufferWithLength:f.counts.x*sizeof(Sample) options:MTLResourceStorageModeShared];
        if (!samples) return fail(nil);
        auto e=[cb computeCommandEncoder]; [e setComputePipelineState:s->calibrate]; bind(e,f);
        [e setBuffer:samples offset:0 atIndex:7];
        [e dispatchThreads:MTLSizeMake(f.counts.x,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [e endEncoding];
    }
    [cb commit]; [cb waitUntilCompleted];
    if (cb.status!=MTLCommandBufferStatusCompleted) return fail(cb.error.localizedDescription);
    if (cached) { printf("Metal fit: %s cache hit, %s\n",map,file.lastPathComponent.UTF8String); return grid.upload(f); }
    // Robust per-channel response y = floor + gain * visible direct. Reserve
    // one in five triangles to estimate error independently of the fit.
    auto p=(const Sample *)samples.contents;
    float4 mae={},residual={}; unsigned train=0,test=0;
    for (int c=0;c<3;c++) {
        double gain=1,offset=env.ambient[c]*env.ambient[c];
        for (int iter=0;iter<4;iter++) {
            double xx=1,xy=1,x=0,y=offset*2,n=2;
            for (unsigned i=0;i<f.counts.x;i++) {
                if (!p[i].baked.w || !(i%5)) continue;
                if (!iter && !c) train++;
                double a=p[i].direct[c],b=p[i].baked[c];
                double w=std::min(1.0,0.12/(1e-6+fabs(b-offset-gain*a)));
                xx+=a*a*w; xy+=a*b*w; x+=a*w; y+=b*w; n+=w;
            }
            gain=std::clamp((xy-x*y/n)/std::max(0.001,xx-x*x/n),0.05,3.0);
            offset=std::clamp((y-x*gain)/n,0.0,0.7);
        }
        f.gain[c]=gain; f.floor[c]=offset;
    }
    NSArray *rows=grid.train(p,f);
    if (!grid.upload(f)) return false;
    float4 globalMAE={};
    for (unsigned i=0;i<f.counts.x;i+=5) if (p[i].baked.w) {
        test++;
        float4 y=p[i].baked-f.gain*p[i].direct;
        float4 e=y-grid.sample(i,f);
        globalMAE+=simd_abs(y-f.floor); mae+=simd_abs(e); residual+=e;
    }
    float n=float(std::max(test,1u));
    mae/=n; residual/=n; globalMAE/=n;
    NSDictionary *report=@{@"solver":@4,@"map":name,@"training":@(train),@"held_out":@(test),
        @"probes":rows,@"spacing":@(1/f.cell.w),@"global_mae":triple(globalMAE),
        @"gain":triple(f.gain),@"floor":triple(f.floor),@"held_out_mae":triple(mae),@"mean_residual":triple(residual),
        @"ambient":triple(f.ambient),@"sun":triple(f.sun),@"grid_mean":triple(rgba(env.grid))};
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *json=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    if (![json writeToFile:file atomically:YES]) fprintf(stderr,"Metal fit: unable to persist %s\n",map);
    printf("Metal fit: %s %u samples + %u holdout, %lu probes, linear MAE %.3f %.3f %.3f, %s\n",
           map,train,test,(unsigned long)rows.count,mae.x,mae.y,mae.z,file.lastPathComponent.UTF8String);
    return true;
}
// Isolated analytic fixture. Only the bounded hidden runner can enable it.
// Use real BLASes, pose tracking, visibility queries and display conversion.
// The only thing red is *behind* the camera. Its image must move in the
// mirror even while the primary hit, normal and eye are stationary.
void testPanel(float x,float y,float z,float w,float h,unsigned image,unsigned flags,unsigned actor=0) {
    for (int j=0;j<2;j++) {
        AliceVertex tri[3]={};
        int corners[]={0,j?3:1,j?2:3};
        for (int i=0;i<3;i++) {
            auto &a=tri[i];
            a.p[0]=x+((corners[i]&1) ? w : -w); a.p[1]=y+((corners[i]&2) ? h : -h); a.p[2]=z;
            memcpy(a.previous,a.p,sizeof(a.p)); a.diffuse=image; a.flags=flags|(actor ? 512u : 0u);
        }
        AliceMetalTriangle(tri,actor,j);
        memset(&s->shortlist.back(),255,sizeof(Candidates));
    }
}
void testRoom() {
    s->vertices.clear(); s->shortlist.clear(); s->sources.clear(); s->volumes.clear();
    s->testImage=unsigned(s->images.size());
    for (unsigned color:{0xffffc484u,0xff2525ffu,0xff4bc846u}) {
        s->images.push_back(uint4{unsigned(s->pixels.size()),1,1,0}); s->pixels.push_back(color);
    }
    testPanel(-80,0,-96,80,120,0,0x0aff0000u); // polished metal
    testPanel(80,0,-96,80,120,0,0xce000000u);
    testPanel(0,0,48,420,320,s->testImage,0xce000000u);
}
void testTick(AliceView &v,int tick) {
    s->vertices.clear(); s->shortlist.clear(); s->sources.clear(); s->pose.clear();
    float eye=-10.f+2*std::min(tick,10);
    float x=-133.f+8*std::clamp(tick-11,0,11);
    testPanel(x,0,28,21,68,s->testImage+1,0xc0000000u,1);
    if (tick<17) testPanel(33,0,-56,8,32,s->testImage+2,0xce000000u,2);
    s->sources.push_back({{12,34,-18},31,{1,1,1}});
    bool flash=tick>=25 && tick<32;
    if (flash) s->sources.push_back({{64,0,-48},36,{1,.8f,.55f}});
    memset(v.view,0,sizeof(v.view)); memset(v.projection,0,sizeof(v.projection));
    v.view[0]=v.view[5]=v.view[10]=v.view[15]=1; v.view[12]=-eye;
    v.eye[0]=eye; v.eye[1]=v.eye[2]=0;
    v.projection[0]=1; v.projection[5]=float(v.width)/v.height;
    v.projection[10]=v.projection[11]=-1; v.projection[14]=-2;
    v.fog[3]=v.portal[3]=0; v.cloudLayers=0;
    if (v.audit) printf("Stability test: tick %d, eye %.1f, reflected %.1f, occluder %d, flash %d\n",
                        tick,eye,x,tick<17,flash);
}
void reportGeometry(bool posed) {
    const auto &g=s->geometry.stats;
    auto accel=posed ? s->posed : s->world;
    unsigned matched=0;
    if (posed) for (size_t i=0;i<s->vertices.size();i+=3) matched+=s->vertices[i].previousID!=0;
    printf("Geometry %s: %zu triangles, PN %u -> %u (max %.4f), relief %u -> %u (max %.4f), "
           "limited %u, matched %u, BLAS %.3f MiB, seams %u, reduced %u\n",posed ? "frame" : "static",
           posed ? s->vertices.size()/3 : s->staticCount/3,g.parents,g.children,g.maxCurve,
           g.relief,g.displaced,g.maxRelief,g.limited,matched,accel.size/1048576.0,g.seams,g.reduced);
}
bool build(const AliceEnvironment &env,const char *map,const char *profile) {
    s->geometry.finishWorld(AliceMetalTriangle);
    if (AliceStabilityTest()>=0) { testRoom(); s->geometry.stats={}; }
    if (!s->valid || s->vertices.empty()) return fail(@"invalid or empty static scene");
    s->staticLayers=s->layers.size();
    s->staticCount=(unsigned)s->vertices.size(); s->staticLightsCount=(unsigned)s->sources.size();
    printf("Metal: %u triangles, %zu textures, %zu lights, %.1f MiB secondary texels\n",
           s->staticCount/3,s->images.size()-1,s->sources.size(),s->pixels.size()/262144.0);
    auto &emitters=s->staticEmissive;
    float power=0;
    unsigned cutout=0,water=0,glass=0,reflective=0;
    for (unsigned i=0;i<s->staticCount;i+=3) {
        auto &v=s->vertices[i];
        cutout+=bool(v.flags&255); water+=bool(v.flags&2048); glass+=bool(v.flags&4096);
        reflective+=bool((v.flags>>16)&255);
        if (v.scroll[0] || v.scroll[1]) s->movingUV=true;
        if (v.emission) {
            float3 a=xyz(v.p), b=xyz(s->vertices[i+1].p), c=xyz(s->vertices[i+2].p);
            unsigned rgb=v.emission;
            float energy=(.2126f*(rgb&255)+.7152f*((rgb>>8)&255)+.0722f*((rgb>>16)&255))/255;
            power+=.5f*length(cross(b-a,c-a))*energy;
            emitters.push_back({i/3,power});
        }
    }
    printf("Metal materials: %u cutout, %u water, %u glass, %u reflective, %u emissive triangles\n",
           cutout,water,glass,reflective,(unsigned)emitters.size());
    s->water=water>0; s->numEmitters=(unsigned)emitters.size();
    printf("Metal path scene: %u detail maps, %zu volumes\n",s->details,s->volumes.size());
    s->emitters=emitters.empty() ? s->inactiveCounters : upload(emitters);
    if (s->look) {
        auto &tree=s->staticTree;
        tree.root=tree.add(s->vertices,0);
        s->tree=s->fixedNodes=tree.nodes.empty() ? s->inactiveCounters : upload(tree.nodes);
        s->emitters=s->fixedAreas=tree.areas.empty() ? s->inactiveCounters : upload(tree.areas);
        if (!s->tree) return fail(nil);
        printf("Metal fixtures: %zu static groups from %zu triangles\n",tree.order.size(),tree.areas.size());
    }
    s->volumeTable=s->volumes.empty() ? s->inactiveCounters : upload(s->volumes);
    if (!s->emitters || !s->volumeTable) return fail(nil);
    if (s->sources.empty()) s->sources.push_back({});
    s->reliefTable=s->reliefPixels.empty() ? s->inactiveCounters : upload(s->reliefPixels);
    if (!s->reliefTable) return fail(nil);
    if (s->relief) printf("Metal relief: %zu maps, %u bounded triangles, %.2f MiB, %u over budget\n",
                          s->reliefMaps.size(),s->reliefFaces,s->reliefPixels.size()/262144.,s->reliefSkipped);
    std::vector<unsigned>().swap(s->reliefPixels);
    if (strcasestr(map,"chess")) s->region=1;
    else if (strcasestr(map,"hedge") || strcasestr(map,"garden") || strcasestr(map,"forest")) s->region=2;
    else if (strcasestr(map,"hatter") || strcasestr(map,"tower") || strcasestr(map,"facade")) s->region=3;
    else if (strcasestr(map,"keep") || strcasestr(map,"lair") || strcasestr(map,"fortress")) s->region=4;
    s->staticMesh=s->mesh=upload(s->vertices); s->imageTable=upload(s->images);
    if (!publishPaint(nil)) return fail(nil);
    s->staticLights=s->lights=upload(s->sources); s->staticIDs=s->candidates=upload(s->shortlist);
    s->vertices.clear(); s->shortlist.clear(); s->sources.clear();
    if (!s->mesh || !s->texels || !s->imageTable || !s->lights || !s->candidates) return fail(nil);
    auto cb=[[s->device newCommandQueue] commandBuffer];
    s->world=triangles(cb,0,s->staticCount); if (!s->world) return fail(nil);
    reportGeometry(false); s->geometry.stats={}; s->heights.clear();
    s->staticScene=s->scene=instances(cb); if (!s->scene) return fail(nil);
    if (s->testImage) {
        [cb commit]; [cb waitUntilCompleted];
        s->last.counts={s->staticCount/3,1,0,0}; // one empty light in the immutable prefix
        s->last.gain={1,1,1,0}; s->last.floor={.025f,.025f,.025f,0};
        return cb.status==MTLCommandBufferStatusCompleted;
    }
    return fit(cb,env,map,profile);
}
// Append the posed and secondary-only meshes without mutating resources in flight. GPU blits
// copy the immutable prefix; only the dynamic suffix is written by the CPU.
template<typename T> id<MTLBuffer> append(id<MTLBlitCommandEncoder> e,id<MTLBuffer> base,const std::vector<T> &extra) {
    if (extra.empty()) return base;
    size_t n=extra.size()*sizeof(T);
    auto b=[s->device newBufferWithLength:base.length+n options:MTLResourceStorageModeShared];
    if (!b) return nil;
    memcpy((unsigned char *)b.contents+base.length,extra.data(),n);
    [e copyFromBuffer:base sourceOffset:0 toBuffer:b destinationOffset:0 size:base.length];
    return b;
}
bool uploadMesh(id<MTLBlitCommandEncoder> e,bool stripBake,const std::vector<AliceVertex> &pose) {
    if (stripBake) {
        // Negative control: invalidate all lightmap bindings and coordinates
        // *after* fitting. Keep the immutable BLAS and original raster intact.
        if (!s->stripped) {
            s->stripped=[s->device newBufferWithBytes:s->staticMesh.contents length:s->staticMesh.length options:MTLResourceStorageModeShared];
            if (!s->stripped) return fail(nil);
            auto mesh=(AliceVertex *)s->stripped.contents;
            for (unsigned i=0;i<s->staticCount;i++) { mesh[i].lightmap=0; mesh[i].lightUV[0]=mesh[i].lightUV[1]=0; }
            printf("Metal path: post-fit lightmaps stripped\n");
        }
    }
    s->mesh=append(e,stripBake ? s->stripped : s->staticMesh,pose);
    // Do not perturb the CPU's pose/material identity checks for the next frame.
    if (stripBake && s->mesh && !pose.empty()) {
        auto mesh=(AliceVertex *)s->mesh.contents+s->staticCount;
        for (size_t i=0;i<pose.size();i++) { mesh[i].lightmap=0; mesh[i].lightUV[0]=mesh[i].lightUV[1]=0; }
    }
    return s->mesh!=nil || fail(nil);
}
using Housings=std::unordered_map<unsigned,float4>;
bool update(id<MTLCommandBuffer> cb,bool stripBake,const Housings &housings,float localColor) {
    if (!s->valid) return fail(@"RT texture budget exceeded");
    if (s->images.size()*sizeof(uint4)!=s->imageTable.length || s->imageChanged) {
        s->imageTable=upload(s->images); s->imageChanged=false;
        if (!s->imageTable || !publishPaint(cb)) return fail(nil);
    }
    s->layerTable=s->layers.empty() ? s->inactiveCounters : upload(s->layers);
    if (!s->layerTable) return fail(nil);
    // Dynamic emissive geometry is in the posed BLAS, so rebuild the light
    // distribution from the current areas rather than last frame's handles.
    if (s->look) {
        s->tree=s->fixedNodes; s->emitters=s->fixedAreas;
        s->numEmitters=(unsigned)s->staticTree.areas.size(); s->dynamicRoot=0;
        if (std::any_of(s->vertices.begin(),s->vertices.end(),[](auto &v) { return v.emission!=0; })) {
            // Append a second tree without renumbering the immutable leaves.
            auto tree=s->staticTree;
            s->dynamicRoot=tree.add(s->vertices,s->staticCount/3);
            s->tree=upload(tree.nodes); s->emitters=upload(tree.areas);
            if (!s->tree || !s->emitters) return fail(nil);
            s->numEmitters=(unsigned)tree.areas.size();
            s->events.update(tree,(unsigned)s->staticTree.nodes.size());
        } else s->events.update(s->staticTree,(unsigned)s->staticTree.nodes.size());
        s->changed=s->events.bounds.empty() ? s->inactiveCounters : upload(s->events.bounds);
        if (!s->changed) return fail(nil);
    } else {
        std::vector<Emitter> all;
        for (unsigned i=0;i<s->vertices.size();i+=3) {
            auto a=s->vertices.data()+i;
            if (!a->emission) continue;
            if (all.empty()) all=s->staticEmissive;
            float area=.5f*length(cross(xyz(a[1].p)-xyz(a->p),xyz(a[2].p)-xyz(a->p)));
            unsigned e=a->emission;
            float power=area*(.2126f*(e&255)+.7152f*((e>>8)&255)+.0722f*((e>>16)&255))/255;
            all.push_back({(s->staticCount+i)/3,(all.empty() ? 0 : all.back().cumulative)+power});
        }
        if (!all.empty() || s->numEmitters!=s->staticEmissive.size()) {
            if (all.empty()) all=s->staticEmissive;
            s->emitters=all.empty() ? s->inactiveCounters : upload(all);
            if (!s->emitters) return fail(nil);
            s->numEmitters=(unsigned)all.size();
        }
    }
    s->posed=nil; s->scene=s->staticScene;
    auto e=[cb blitCommandEncoder];
    if (!uploadMesh(e,stripBake,s->vertices)) { [e endEncoding]; return false; }
    s->candidates=append(e,s->staticIDs,s->shortlist);
    if (localColor>.75f && !housings.empty()) {
        // Match against the immutable point list. Only modify this frame's
        // copy; outstanding GPU commands still reference previous buffers.
        auto fixed=(const AliceLight *)s->staticLights.contents;
        std::vector<AliceLight> lights(fixed,fixed+s->staticLightsCount);
        for (const auto &[i,bounds]:housings) {
            auto &l=lights[i];
            // A point has no cone axis. Enclose the housing even when the
            // mapper offset its point a few units from the glass center.
            l.direction[0]=bounds.w+distance(xyz(l.position),bounds.xyz);
        }
        lights.insert(lights.end(),s->sources.begin(),s->sources.end());
        s->lights=upload(lights);
    } else s->lights=append(e,s->staticLights,s->sources);
    [e endEncoding];
    if (!s->mesh || !s->candidates || !s->lights) return fail(nil);
    if (!s->vertices.empty()) {
        s->posed=triangles(cb,s->staticCount,(unsigned)s->vertices.size()); if (!s->posed) return fail(nil);
        s->scene=instances(cb); if (!s->scene) return fail(nil);
        if (!s->dynamicSeen) { printf("Metal RT: %zu animated/brush triangles\n",s->vertices.size()/3); s->dynamicSeen=true; }
    }
    return true;
}
id<MTLTexture> target(MTLPixelFormat format,bool compute=false,MTLTextureUsage extra=MTLTextureUsageUnknown,int w=0,int h=0) {
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w ? w : s->width height:h ? h : s->height mipmapped:NO];
    desc.storageMode=MTLStorageModePrivate;
    desc.usage=MTLTextureUsageShaderRead | extra | (compute ? MTLTextureUsageShaderWrite : MTLTextureUsageRenderTarget);
    return [s->device newTextureWithDescriptor:desc];
}
void setupScaler(const AliceView &v) {
    s->scaler=nil; s->output=nil;
    if (s->width==v.width && s->height==v.height) return;
    if (v.upscaler==ALICE_DETAIL) {
        s->output=target(MTLPixelFormatRGBA8Unorm,true,MTLTextureUsageUnknown,v.width,v.height);
        return;
    }
    if (v.upscaler!=ALICE_METALFX || s->width>=v.width || s->height>=v.height) return;
    if (@available(macOS 13.0,*)) {
        if (![MTLFXTemporalScalerDescriptor supportsDevice:s->device]) return;
        auto d=[MTLFXTemporalScalerDescriptor new];
        d.inputWidth=s->width; d.inputHeight=s->height; d.outputWidth=v.width; d.outputHeight=v.height;
        d.colorTextureFormat=d.outputTextureFormat=MTLPixelFormatRGBA16Float;
        d.depthTextureFormat=MTLPixelFormatR32Float; d.motionTextureFormat=MTLPixelFormatRG16Float;
        d.autoExposureEnabled=NO;
        s->scaler=[d newTemporalScalerWithDevice:s->device];
        if (s->scaler) {
            s->output=target(d.outputTextureFormat,true,s->scaler.outputTextureUsage,v.width,v.height);
            if (!s->output) s->scaler=nil;
        }
    }
}
bool resize(int w,int h,const AliceView &v,bool &reuse) {
    bool paths=v.mode>=9 && v.mode<=11;
    bool stable=v.mode==10 && v.history && v.denoiser;
    int allocation=paths ? v.mode : 1;
    if (v.reconstruction) allocation+=16;
    bool sameOutput=s->allocation==allocation && s->textureHistory==stable &&
        s->outputW==v.width && s->outputH==v.height && s->upscaler==v.upscaler;
    if (s->width==w && s->height==h && sameOutput) return true;
    // Only a subnative -> subnative detail transition keeps the same camera
    // targets. MetalFX, native, viewport and mode changes need a new setup.
    reuse=sameOutput && stable && v.upscaler==ALICE_DETAIL && s->gloss && (w!=v.width || h!=v.height);
    if ((size_t)w*h>4096*2160) return fail(@"viewport exceeds the experimental RT memory limit");
    s->width=w; s->height=h; s->allocation=allocation; s->textureHistory=stable;
    s->outputW=v.width; s->outputH=v.height; s->upscaler=v.upscaler;
    if (!reuse) { s->frame=0; setupScaler(v); s->primaryCopy=nil; }
    MTLTextureUsage both=paths ? MTLTextureUsageRenderTarget : MTLTextureUsageUnknown;
    auto hdr=MTLPixelFormatRGBA16Float;
    if (!reuse) s->cache=s->owners=nil;
    s->candidatesGI=nil; s->waveD=s->waveS=nil;
    if (v.reconstruction) {
        // Cell is 64 bytes. One write candidate per 2x2 group, not per ray.
        unsigned groups=((w+1)/2)*((h+1)/2);
        auto storage=MTLResourceStorageModePrivate;
        // The extra 16K slots share the same candidates, not another film.
        unsigned cells=s->look ? 65536+16384 : 65536;
        if (!reuse) {
            s->cache=[s->device newBufferWithLength:cells*64 options:storage];
            s->owners=[s->device newBufferWithLength:cells*4 options:storage];
        }
        s->candidatesGI=[s->device newBufferWithLength:groups*64 options:storage];
        s->waveD=target(hdr,true); s->waveS=target(hdr,true);
        if (!s->cache || !s->owners || !s->candidatesGI || !s->waveD || !s->waveS) return fail(nil);
    }
    for (int i=0;i<2;i++) {
        // The extra history contains only static base color and triangle ID,
        // never the lit framebuffer. MetalFX owns its own temporal filter.
        bool track=stable && !s->scaler;
        if (!reuse) s->surfaceColor[i]=paths ? target(MTLPixelFormatRG32Uint,true,MTLTextureUsageUnknown,
            track ? (s->output ? v.width : w) : 1,track ? (s->output ? v.height : h) : 1) : nil;
        if (paths && !s->surfaceColor[i]) return fail(nil);
        s->hitGuide[i]=v.reconstruction ? target(MTLPixelFormatRG32Uint,true) : nil;
        if (v.reconstruction && !s->hitGuide[i]) return fail(nil);
        s->position[i]=target(formats[0],paths,both);
        s->history[i]=target(v.mode==11 ? MTLPixelFormatRGBA32Float : hdr,true);
        s->moments[i]=target(paths ? hdr : MTLPixelFormatRG16Float,true);
        if (!s->position[i] || !s->history[i] || !s->moments[i]) return fail(nil);
        s->specular[i]=paths ? target(hdr,true) : nil;
        s->reservoir[i]=paths ? target(MTLPixelFormatRGBA32Float,true) : nil;
        if (paths && (!s->specular[i] || !s->reservoir[i])) return fail(nil);
    }
    s->base=target(formats[1],paths,both); s->baked=target(formats[2],paths,both);
    s->motion=target(formats[3],paths,both); s->z=target(MTLPixelFormatDepth32Float);
    if (!reuse) {
        s->linearFilm=s->air=nil;
        for (auto &t:s->halo) t=nil;
    }
    if (paths) {
        s->fresh=target(MTLPixelFormatRGBA32Float,true);
        s->radiance=target(hdr,true,s->scaler.colorTextureUsage);
        bool detail=v.upscaler==ALICE_DETAIL && (w!=v.width || h!=v.height);
        if (detail && !s->output) return fail(nil);
        s->gloss=detail ? target(hdr,true) : nil;
        if (detail && !s->gloss) return fail(nil);
        if (s->look && !reuse) {
            int x=detail ? v.width : w,y=detail ? v.height : h;
            s->linearFilm=target(hdr,true,MTLTextureUsageRenderTarget,x,y);
            s->air=target(hdr,true,MTLTextureUsageUnknown,(x+2)/3,(y+2)/3);
            if (!s->linearFilm || !s->air) return fail(nil);
            if (s->bloom) for (auto &t:s->halo) {
                x=(x+1)/2; y=(y+1)/2;
                t=target(hdr,true,MTLTextureUsageUnknown,x,y);
                if (!t) return fail(nil);
            }
        }
        if (!reuse) s->depth=target(MTLPixelFormatR32Float,true,s->scaler.depthTextureUsage,detail ? v.width : w,detail ? v.height : h);
        s->velocity=target(MTLPixelFormatRG16Float,true,s->scaler.motionTextureUsage);
        if (!s->fresh || !s->radiance || !s->depth || !s->velocity) return fail(nil);
        if (v.reconstruction) printf("Metal reconstruction: virtual hits, radiance cells, adaptive %d\n",v.adaptive);
        printf("Metal path: %dx%d -> %dx%d, %s visibility, %d bounces, %d spp, ReSTIR %d, denoiser %d, %s\n",
            w,h,v.width,v.height,v.mode==9 ? "raster" : "camera ray",v.bounces,v.samples,v.restir,v.denoiser,
            detail ? "native detail" : s->scaler ? "MetalFX temporal" : w==v.width && h==v.height ? "native" : "spatial");
    } else s->gloss=s->fresh=s->radiance=s->depth=s->velocity=nil;
    return (s->base && s->baked && s->z && s->motion) || fail(nil);
}
void rasterize(id<MTLCommandBuffer> cb,const Frame &frame,unsigned index) {
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=s->position[index];
    pass.colorAttachments[1].texture=s->base;
    pass.colorAttachments[2].texture=s->baked;
    pass.colorAttachments[3].texture=s->motion;
    for (int i=0;i<4;i++) {
        pass.colorAttachments[i].loadAction=MTLLoadActionClear;
        pass.colorAttachments[i].storeAction=MTLStoreActionStore;
        pass.colorAttachments[i].clearColor=MTLClearColorMake(0,0,0,0);
    }
    pass.depthAttachment.texture=s->z;
    pass.depthAttachment.loadAction=MTLLoadActionClear;
    pass.depthAttachment.storeAction=MTLStoreActionStore;
    pass.depthAttachment.clearDepth=1;
    auto e=[cb renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:s->raster]; [e setDepthStencilState:s->depthTest];
    [e setVertexBuffer:s->mesh offset:0 atIndex:0]; [e setVertexBytes:&frame length:sizeof(frame) atIndex:1];
    [e setFragmentBuffer:s->imageTable offset:0 atIndex:0]; [e setFragmentBuffer:s->texels offset:0 atIndex:1];
    [e setFragmentBytes:&frame length:sizeof(frame) atIndex:2];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:s->mesh.length/sizeof(AliceVertex)];
    [e endEncoding];
}
bool compute(id<MTLCommandBuffer> cb,const Frame &frame,unsigned index,bool trace) {
    auto e=[cb computeCommandEncoder];
    [e setComputePipelineState:trace ? s->trace : s->compose];
    [e setTexture:s->position[index] atIndex:0]; [e setTexture:s->history[index] atIndex:1];
    if (trace) {
        bind(e,frame);
        [e setTexture:s->base atIndex:2]; [e setTexture:s->baked atIndex:3];
        [e setTexture:s->position[1-index] atIndex:4]; [e setTexture:s->history[1-index] atIndex:5];
        [e setTexture:s->motion atIndex:6];
        [e setTexture:s->moments[1-index] atIndex:7]; [e setTexture:s->moments[index] atIndex:8];
        [e setTexture:s->probes atIndex:9];
        // Optional measurements only on bounded hidden capture frames. Each
        // command has its own counters, read only after GPU completion.
        id<MTLBuffer> stats=s->inactiveCounters;
        if (frame.options.y) {
            stats=[s->device newBufferWithLength:32 options:MTLResourceStorageModeShared];
            if (!stats) { [e endEncoding]; return fail(nil); }
            memset(stats.contents,0,32);
            unsigned frameNumber=frame.info.z;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
                if (buffer.status!=MTLCommandBufferStatusCompleted) return;
                auto p=(const unsigned *)stats.contents;
                printf("Metal audit: frame %u, offscreen %u, holes %u, sheets %u, emitters %u, history %u/%u, posed %u\n",
                       frameNumber,p[0],p[1],p[2],p[3],p[4],p[5],p[6]);
            }];
        }
        [e setBuffer:stats offset:0 atIndex:8];
    } else {
        [e setBytes:&frame length:sizeof(frame) atIndex:0];
        [e setTexture:AliceColor() atIndex:2]; [e setTexture:AliceDepth() atIndex:3]; [e setTexture:s->z atIndex:4];
        [e setTexture:s->moments[index] atIndex:5];
        [e setTexture:s->baked atIndex:6];
    }
    [e dispatchThreads:MTLSizeMake(trace ? s->width : frame.viewport.z, trace ? s->height : frame.viewport.w,1)
        threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [e endEncoding];
    return true;
}
// Legacy enhanced mode composites directly into the primary color target.
// Neighborhood reads need an immutable source; copy only this viewport so
// the edge taps clamp to it, never to the other pane or an adjacent view.
bool sharpenPrimary(id<MTLCommandBuffer> cb,const Frame &frame) {
    auto r=frame.viewport;
    if (!s->primaryCopy) {
        s->primaryCopy=target(AliceColor().pixelFormat,false,MTLTextureUsageUnknown,r.z,r.w);
        if (!s->primaryCopy) return fail(nil);
    }
    auto size=MTLSizeMake(r.z,r.w,1);
    auto copy=[cb blitCommandEncoder];
    [copy copyFromTexture:AliceColor() sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r.x,r.y,0)
        sourceSize:size toTexture:s->primaryCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [copy endEncoding];
    auto e=[cb computeCommandEncoder];
    [e setComputePipelineState:s->sharpenPrimary];
    [e setBytes:&r length:sizeof(r) atIndex:0];
    [e setBytes:&s->sharpness length:sizeof(s->sharpness) atIndex:1];
    [e setTexture:s->primaryCopy atIndex:0]; [e setTexture:AliceColor() atIndex:1];
    [e dispatchThreads:size threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [e endEncoding];
    return true;
}
// Select a small, view-local set of scatterers. These do not enter the
// incident-light sampler a second time. Rank with continuous falloff and fade
// to the first excluded score. Don't let a distant torch pop an entire halo.
// Source RGB and glass radius are separate from the optional game sprite.
// A moving point or a color match alone never qualifies as a hanging lamp.
struct Accent { float4 sphere,params,source,pixie; };
static_assert(sizeof(Accent)==64);
bool selectAccents(const Frame &f,const Housings &housings) {
    struct Candidate { float score; Accent lamp; };
    std::vector<Candidate> options;
    auto fixed=(const AliceLight *)s->staticLights.contents;
    // Match localFocus in look.metal. Only the optional stylized palette
    // gives a warm color guess extra priority or a decorative garden seal.
    float t=std::clamp((f.localColor-.75f)*4,0.f,1.f);
    float palette=1-t*t*(3-2*t);
    auto visit=[&](const AliceLight &l,bool moving,unsigned key) {
        if (l.intensity<=0 || l.radius!=0) return;
        bool effect=moving && f.localColor>.75f;
        if (effect && l.direction[2]) return; // Entity-only lights don't illuminate the air.
        float peak=simd_reduce_max(xyz(l.color));
        if (peak<.035f) return;
        float3 p=xyz(l.position);
        bool paletteGold=palette>0 && (moving ||
            (l.color[0]>1.3f*l.color[2] && l.color[0]>1.13f*l.color[1]) ||
            (f.style.z==2 && l.intensity<32 && l.color[0]>1.12f*l.color[1]));
        bool attached=false;
        // Keep the mist on the animated emitter. It gets no ornaments.
        if (moving) {
            float closest=32;
            for (auto &entry:s->events.previous) {
                float d=distance(entry.second.xyz,xyz(l.position));
                if (d>=closest) continue;
                attached=true; p=entry.second.xyz; key=entry.first; closest=d;
            }
        }
        // Anchor the lens effects to the pane bounds; leave surface lighting alone.
        float casing=0;
        if (!moving) {
            auto it=housings.find(key-1);
            if (it!=housings.end()) { p=it->second.xyz; casing=it->second.w; }
        }
        bool seal=paletteGold && !moving && !casing && f.style.z==2 && l.intensity<32 && l.color[2]>.6f;
        float radius=attached ? 90.f : std::clamp(14.f*sqrtf(l.intensity),48.f,172.f);
        if (seal) radius+=(106.f-radius)*palette;
        if (effect) radius=std::min(radius,l.intensity*.70f);
        float dist=distance(f.eye.xyz,p);
        if (dist>1100+radius) return;
        float4 clip=f.vp*float4{p.x,p.y,p.z,1};
        float overflow=simd_reduce_max(simd_abs(clip.xy))-clip.w;
        float fade=std::clamp(1-overflow/(1.6f*radius),0.f,1.f)*std::clamp((1100.f+radius-dist)/480.f,0.f,1.f);
        if (fade<=0) return;
        float energy=attached ? 1.25f : std::clamp(peak*sqrtf(l.intensity)*.14f,.22f,1.3f);
        if (effect && !attached) energy=std::min(1.3f,peak*(l.direction[1] ? 1.6f : .65f));
        if (seal) energy+=(1.42f-energy)*palette;
        float priority=attached ? 4.f : 1.f+palette*(seal ? 3.f : paletteGold ? .4f : 0.f);
        float rank=priority*fade*energy/(dist+160);
        float phase=float((key*2654435761u)>>16)*(6.2831853f/65536.f);
        // Negative marks a game effect, distinct from either fixture palette.
        Accent lamp={{p.x,p.y,p.z,radius},{phase,energy*fade,effect ? -1.f : float(paletteGold),seal ? -palette : float(attached)},
                     {l.color[0],l.color[1],l.color[2],casing},{}};
        if (casing>0) {
            // No synthetic center light: follow the nearest original pixie
            // inside this specific glass housing, if one is alive.
            float best=casing*casing;
            for (float3 x:s->pixies) {
                float d=distance_squared(x,p);
                if (d>=best) continue;
                best=d; lamp.pixie={x.x,x.y,x.z,1};
            }
        }
        options.push_back({rank,lamp});
    };
    for (unsigned i=0;i<s->staticLightsCount;i++) visit(fixed[i],false,i+1);
    for (unsigned i=0;i<s->sources.size();i++) visit(s->sources[i],true,i+13);
    std::stable_sort(options.begin(),options.end(),[](auto &a,auto &b) { return a.score>b.score; });
    std::vector<Accent> lamps;
    float cutoff=0,scores[10];
    for (auto &c:options) {
        bool duplicate=false;
        for (auto &a:lamps) if (distance(a.sphere.xyz,c.lamp.sphere.xyz)<39) { duplicate=true; break; }
        if (duplicate) continue;
        if (lamps.size()==10) { cutoff=c.score; break; }
        scores[lamps.size()]=c.score;
        lamps.push_back(c.lamp);
    }
    for (size_t i=0;i<lamps.size();i++)
        lamps[i].params.y*=std::clamp((scores[i]-cutoff)/(.36f*scores[i]),0.f,1.f);
    s->paneMesh=s->panes.empty() ? nil : upload(s->panes);
    if (!s->panes.empty() && !s->paneMesh) return fail(nil);
    if (f.options.y && s->paneMesh) printf("Metal lantern: %zu additive triangles, 4x coverage\n",s->panes.size()/3);
    // Only matched static glass gets fireflies. The original sprite's
    // radiance is independent of the decorative particle switch.
    s->ornaments.clear();
    unsigned flies=0,cores=0;
    for (unsigned i=0;i<lamps.size();i++) {
        const auto &a=lamps[i];
        if (a.source.w>0) {
            unsigned count=s->particles ? 3 : 0;
            flies+=count;
            if (a.pixie.w) { count++; cores++; }
            if (count) s->ornaments.push_back({i,count});
        } else if (s->particles && a.params.w<0 && f.style.x>=ALICE_WONDERLAND) {
            s->ornaments.push_back({i,1}); // garden seal
        }
    }
    if (f.options.y) printf("Metal lantern effects: %u pixies, %u fireflies, motes %d\n",cores,flies,int(s->particles));
    s->numAccents=(unsigned)lamps.size();
    s->accents=lamps.empty() ? s->inactiveCounters : upload(lamps);
    if (f.options.y) printf("Metal lens: %zu local lights, %lux%lu HDR, bloom %u\n",lamps.size(),
                            (unsigned long)s->linearFilm.width,(unsigned long)s->linearFilm.height,s->bloom);
    return s->accents!=nil || fail(nil);
}
void develop(id<MTLCommandBuffer> cb,const Frame &f,alicept::StageSample &timer) {
    auto finish=[](id<MTLComputeCommandEncoder> e,id<MTLTexture> tex) {
        [e dispatchThreads:MTLSizeMake(tex.width,tex.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [e endEncoding];
    };
    auto e=timer.encoder(cb,timer.Air);
    [e setComputePipelineState:s->scatter]; bind(e,f);
    [e setBuffer:s->accents offset:0 atIndex:18];
    [e setTexture:s->depth atIndex:0]; [e setTexture:s->air atIndex:1];
    finish(e,s->air);
    bool motes=!s->ornaments.empty();
    if (motes || s->paneMesh) {
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        auto color=pass.colorAttachments[0];
        color.texture=s->linearFilm; color.loadAction=MTLLoadActionLoad; color.storeAction=MTLStoreActionStore;
        auto dust=[cb renderCommandEncoderWithDescriptor:pass];
        [dust setVertexBytes:&f length:sizeof(f) atIndex:0];
        [dust setFragmentTexture:s->depth atIndex:0];
        if (s->paneMesh) {
            uint2 size={(unsigned)s->linearFilm.width,(unsigned)s->linearFilm.height};
            [dust setRenderPipelineState:s->pane];
            [dust setVertexBuffer:s->paneMesh offset:0 atIndex:1];
            [dust setVertexBytes:&size length:sizeof(size) atIndex:2];
            [dust setVertexBuffer:s->accents offset:0 atIndex:3];
            [dust setFragmentBuffer:s->imageTable offset:0 atIndex:0];
            [dust setFragmentBuffer:s->texels offset:0 atIndex:1];
            [dust drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:s->paneMesh.length/sizeof(AliceVertex) instanceCount:4];
        }
        if (motes) {
            [dust setRenderPipelineState:s->motes];
            for (auto ornament:s->ornaments) {
                [dust setVertexBuffer:s->accents offset:ornament.index*sizeof(Accent) atIndex:1];
                [dust drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:ornament.instances];
            }
        }
        [dust endEncoding];
    }
    if (s->bloom) for (int j=0;j<5;j++) {
        e=timer.encoder(cb,timer.Bloom+j);
        [e setComputePipelineState:j ? s->reduce : s->extract];
        [e setTexture:j ? s->halo[j-1] : s->linearFilm atIndex:0];
        [e setTexture:s->halo[j] atIndex:1];
        finish(e,s->halo[j]);
    }
    e=timer.encoder(cb,timer.Film);
    [e setComputePipelineState:s->develop]; [e setBytes:&f length:sizeof(f) atIndex:0];
    [e setTexture:s->linearFilm atIndex:0]; [e setTexture:s->air atIndex:1]; [e setTexture:s->depth atIndex:2];
    for (int j=0;j<5;j++) [e setTexture:s->halo[j] ?: s->air atIndex:3+j];
    auto dst=s->gloss ? s->output : s->radiance;
    [e setTexture:dst atIndex:8]; finish(e,dst);
}
// Fold native camera hits by actual binding, not image alone: the same
// paint may occur on an eligible plane, a curved patch and a cutout.
void reportSurfaces(const unsigned *rays,const std::vector<AuditFace> &faces,
                    const std::unordered_map<unsigned,std::string> &names) {
    struct Totals { unsigned count=0, seen=0, refined=0, filtered=0; double area=0; };
    std::map<std::pair<std::string,std::string>,Totals> rows;
    for (auto &face:faces) {
        auto it=names.find(face.image);
        auto &row=rows[{face.route,it==names.end() ? "-" : it->second}];
        row.count++; row.area+=face.area;
        row.seen+=rays[0]+rays[1]+rays[2]; row.refined+=rays[1]; row.filtered+=rays[2];
        rays+=3; // ReliefResult in relief.metal
    }
    for (auto &[key,r]:rows)
        printf("SURFACE %s %u %.1f %u %u filtered=%u %s\n",key.first.c_str(),r.count,r.area,r.seen,r.refined,
               r.filtered,key.second.c_str());
    printf("SURFACE posed 0 0 %u 0 -\nSURFACE miss 0 0 %u 0 -\n",rays[0],rays[3]);
}
bool paths(id<MTLCommandBuffer> cb,const Frame &frame,unsigned i,bool publish=true,bool paintHistory=false) {
    id<MTLBuffer> stats=s->inactiveCounters;
    if (frame.options.y) {
        // Capture labels by value: the scene can already be gone at GPU completion.
        bool survey=s->auditSurfaces && frame.info.w==10;
        if (survey && s->auditFaces.size()!=frame.counts.x) return fail(@"surface audit: invalid world triangle count");
        auto faces=s->auditFaces;
        auto names=s->auditNames;
        size_t counters=37+(survey ? 3*(faces.size()+2) : 0);
        if (survey) printf("Surface camera: %.2f %.2f %.2f, %ux%u\n",frame.eye.x,frame.eye.y,frame.eye.z,frame.viewport.z,frame.viewport.w);
        stats=[s->device newBufferWithLength:counters*sizeof(unsigned) options:MTLResourceStorageModeShared];
        if (!stats) return fail(nil);
        memset(stats.contents,0,stats.length);
        bool reconstructed=frame.recon.x;
        unsigned n=frame.info.z, spp=frame.sequence.y+frame.counts.w, mode=frame.info.w;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            if (buffer.status!=MTLCommandBufferStatusCompleted) return;
            auto p=(const unsigned *)stats.contents;
            printf("Metal audit: frame %u, offscreen %u, holes %u, sheets %u, emitters %u, history %u/%u, posed %u\n",
                n,p[0],p[1],p[2],p[3],p[4],p[5],p[6]);
            printf("Path audit: primary %u, secondary %u, deeper %u, refracted %u, area %u, temporal %u, spatial %u, spp %u\n",
                p[7],p[8],p[9],p[10],p[11],p[12],p[13],spp);
            printf("Path lighting: dynamic %u, posed shadows %u\n",p[14],p[15]);
            if (mode==10) printf("Path texture: %u/%u reprojected\n",p[19],p[18]);
            if (mode==10 && reconstructed)
                printf("Reconstruction: frame %u, virtual %u/%u (posed %u), light resets %u, cells %u, paths %u, extra %u, repaired %u, shadow changes %u\n",
                       n,p[20],p[21],p[22],p[23],p[24],p[25],p[26],p[27],p[28]);
            if (p[34]) printf("Fixture PDF: %u mismatches / %u draws\n",p[33],p[34]);
            if (p[32]) printf("Radiance cells: %u wide fallbacks\n",p[32]);
            if (p[29] || p[30]) printf("Relief audit: %u intersections, %u shadow tests, %u shaded\n",p[29],p[30],p[31]);
            if (p[7]) printf("Relief camera: %u/%u lighting rays, %u/%u detail rays\n",p[35],p[7],p[36],p[16]);
            if (survey) reportSurfaces(p+37,faces,names);
            if (p[16]) printf("Path detail: %u visibility rays, %u uncovered hits\n",p[16],p[17]);
        }];
    }
    // Diagnostic replays may write scratch but never clear or publish live cells.
    if (frame.recon.x) {
        auto blit=[cb blitCommandEncoder];
        [blit fillBuffer:s->owners range:NSMakeRange(0,s->owners.length) value:255];
        if (publish && (!frame.info.z || frame.recon.z==1))
            [blit fillBuffer:s->cache range:NSMakeRange(0,s->cache.length) value:0];
        [blit endEncoding];
    }
    enum { Prepare, Integrate, Publish, Prefilter, Repair, Filter, Detail };
    alicept::StageSample timer;
    if (s->stages.descriptor && publish) timer.begin(s->stages,s->device);
    id<MTLComputePipelineState> kernels[]={s->prepare,s->integrate,s->publish,s->prefilter,s->repair,s->filter,s->detail};
    for (int pass=Prepare;pass<=Detail;pass++) {
        if ((pass==Prefilter && !frame.path.z) || (pass==Repair && !frame.recon.x) ||
            (pass==Publish && (!frame.recon.x || !publish)) || (pass==Detail && !s->gloss)) continue;
        auto e=timer.encoder(cb,pass);
        [e setComputePipelineState:kernels[pass]];
        if (pass==Integrate || pass==Publish) {
            [e setBuffer:s->cache ?: s->inactiveCounters offset:0 atIndex:11];
            [e setBuffer:s->candidatesGI ?: s->inactiveCounters offset:0 atIndex:12];
            [e setBuffer:s->owners ?: s->inactiveCounters offset:0 atIndex:13];
            [e setBuffer:s->previousLights ?: s->lights offset:0 atIndex:14];
        }
        if (pass==Publish) {
            [e dispatchThreads:MTLSizeMake(s->owners.length/4,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
            [e endEncoding]; continue;
        }
        if (pass==Detail && paintHistory) {
            // resolveDetail uses age only to reproject unlit, triangle-ID
            // checked paint. All lighting kernels still see age zero.
            Frame camera=frame; camera.info.z=1;
            bind(e,camera);
        } else bind(e,frame);
        [e setBuffer:s->reliefTable offset:0 atIndex:15];
        [e setBuffer:s->tree ?: s->inactiveCounters offset:0 atIndex:16];
        [e setBuffer:s->changed ?: s->inactiveCounters offset:0 atIndex:17];
        [e setBuffer:s->layerTable offset:0 atIndex:9]; [e setBuffer:s->volumeTable offset:0 atIndex:10];
        [e setBuffer:s->emitters offset:0 atIndex:7]; [e setBuffer:stats offset:0 atIndex:8];
        [e setTexture:s->position[i] atIndex:0]; [e setTexture:s->history[i] atIndex:1];
        [e setTexture:s->base atIndex:2]; [e setTexture:s->baked atIndex:3];
        [e setTexture:s->position[1-i] atIndex:4]; [e setTexture:s->history[1-i] atIndex:5];
        [e setTexture:s->motion atIndex:6]; [e setTexture:s->moments[1-i] atIndex:7]; [e setTexture:s->moments[i] atIndex:8];
        [e setTexture:s->specular[1-i] atIndex:10]; [e setTexture:s->specular[i] atIndex:11];
        [e setTexture:s->fresh atIndex:12]; [e setTexture:s->reservoir[1-i] atIndex:13]; [e setTexture:s->reservoir[i] atIndex:14];
        [e setTexture:s->radiance atIndex:15]; [e setTexture:s->depth atIndex:16]; [e setTexture:s->velocity atIndex:17];
        // Pre-filter scratch uses two dead inputs (UV and fresh proposals).
        // Never overwrite the temporal history consumed by the next frame.
        if (pass==Filter && frame.path.z) {
            [e setTexture:s->waveD ?: s->baked atIndex:1]; [e setTexture:s->waveS ?: s->fresh atIndex:11];
        }
        [e setTexture:s->gloss ?: s->moments[i] atIndex:18];
        if (pass==Filter && !s->gloss && s->linearFilm) [e setTexture:s->linearFilm atIndex:15];
        if (pass==Detail) [e setTexture:s->linearFilm ?: s->output atIndex:19];
        if (pass>=Filter) {
            [e setTexture:s->surfaceColor[1-i] atIndex:20];
            [e setTexture:s->surfaceColor[i] atIndex:21];
        }
        [e setTexture:s->hitGuide[1-i] ?: s->surfaceColor[1-i] atIndex:22];
        [e setTexture:s->hitGuide[i] ?: s->surfaceColor[i] atIndex:23];
        if (pass==Repair) { [e setTexture:s->waveD atIndex:24]; [e setTexture:s->waveS atIndex:25]; }
        MTLSize size=pass==Detail ? MTLSizeMake(frame.viewport.z,frame.viewport.w,1) : MTLSizeMake(s->width,s->height,1);
        [e dispatchThreads:size threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [e endEncoding];
    }
    if (frame.style.x) develop(cb,frame,timer);
    if (timer.buffer) timer.report(s->stages,cb);
    if (@available(macOS 13.0,*)) {
        if (auto fx=s->scaler) {
            fx.colorTexture=s->radiance; fx.depthTexture=s->depth; fx.motionTexture=s->velocity; fx.outputTexture=s->output;
            fx.inputContentWidth=s->width; fx.inputContentHeight=s->height;
            fx.jitterOffsetX=frame.jitter.x; fx.jitterOffsetY=frame.jitter.y;
            fx.motionVectorScaleX=fx.motionVectorScaleY=1;
            fx.reset=frame.info.z==0; fx.depthReversed=NO; fx.preExposure=1;
            [fx encodeToCommandBuffer:cb];
        }
    }
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=AliceColor(); pass.depthAttachment.texture=AliceDepth(); pass.stencilAttachment.texture=AliceDepth();
    for (MTLRenderPassAttachmentDescriptor *a in @[pass.colorAttachments[0],pass.depthAttachment,pass.stencilAttachment]) {
        a.loadAction=MTLLoadActionLoad; a.storeAction=MTLStoreActionStore;
    }
    auto e=[cb renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:s->resolve]; [e setDepthStencilState:s->writeDepth];
    auto rect=frame.viewport;
    [e setViewport:MTLViewport{double(rect.x),double(rect.y),double(rect.z),double(rect.w),0,1}];
    [e setFragmentBytes:&frame length:sizeof(frame) atIndex:0];
    [e setFragmentTexture:s->output ?: s->radiance atIndex:0]; [e setFragmentTexture:s->depth atIndex:1];
    [e setFragmentBytes:&s->sharpness length:sizeof(s->sharpness) atIndex:1];
    [e setFragmentTexture:s->surfaceColor[i] atIndex:2];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return true;
}
// Slide the film window on the *same* frozen tick after its stationary
// replay. Five native pixels per step changes the phase of a coarse lighting
// grid, but corresponding visibility rays coincide at every depth. That
// lets us measure shimmer without a flow estimator, interpolation, or actor
// animation. A round trip ends at the audited camera for the normal capture.
bool filmShiftTest(Frame f, std::vector<unsigned char> &last) {
    const auto rect=f.viewport;
    if (rect.z!=1920 || rect.w!=1080) return false;
    const auto vp=f.vp, inverse=f.inverse;
    std::vector<unsigned char> current(last.size());
    constexpr int stride=5, steps=12, border=32;
    uint64_t count=0, aligned=0, raw=0, hist[256]={};
    f.options.y=0; // the original centered replay alone owns surface counts
    for (int step=1;step<=steps;step++) @autoreleasepool {
        const int dx=step<=steps/2 ? stride : -stride;
        const float shift=2.f*stride*std::min(step,steps-step)/rect.z;
        f.previous=f.vp;
        f.vp=vp; f.inverse=inverse;
        // Clip x += shift * w. Inverse ray transform undoes the same shift.
        for (auto &col:f.vp.columns) col.x+=shift*col.w;
        f.inverse.columns[3]-=shift*inverse.columns[0];
        f.info.z++; f.sequence.x+=f.counts.w;
        if (!paths(AliceCommands(),f,f.info.z&1)) return false;
        arReadPixels(rect.x,rect.y,rect.z,rect.w,GL_RGBA,GL_UNSIGNED_BYTE,current.data());
        for (int y=border;y<int(rect.w)-border;y++) for (int x=border;x<int(rect.z)-border;x++) {
            int i=4*(y*rect.z+x), peak=0;
            for (int c=0;c<3;c++) {
                int value=current[i+c], diff=std::abs(value-last[i+c-4*dx]);
                aligned+=diff; raw+=std::abs(value-last[i+c]);
                peak=std::max(peak,diff);
            }
            hist[peak]++; count++;
        }
        current.swap(last);
    }
    uint64_t cumulative=0;
    int p999=0;
    while (p999<255 && (cumulative+=hist[p999])*1000<count*999) p999++;
    printf("Film shift: %d x %d px, %.4f aligned RGB MAE, %.4f unaligned, %d peak p99.9\n",
           steps,stride,double(aligned)/(3*count),double(raw)/(3*count),p999);
    return true;
}
// Terminal hidden diagnostic only. Replay the final world tick before HUD/FX,
// without resubmitting poses, advancing time, or freezing the random sequence.
// This consumes both history slots; it must never run during normal play.
bool noiseTest(Frame f) {
    const auto rect=f.viewport;
    const size_t pixels=size_t(rect.z)*rect.w;
    if (s->scaler || pixels>4096*2160) return false;
    constexpr unsigned warmup=32, frames=64;
    std::vector<unsigned char> rgba(4*pixels),rgb(3*pixels);
    std::vector<unsigned> sum(rgb.size()),square(rgb.size());
    f.previous=f.vp; f.options.z=1; f.lastEye=f.eye; f.recon.z=0; f.lighting.z=0;
    for (unsigned t=0;t<warmup+frames;t++) @autoreleasepool {
        f.info.z=t; f.sequence.x=t*f.counts.w; f.sequence.z=t!=0;
        f.options.y=t==warmup+frames-1;
        if (!paths(AliceCommands(),f,t&1)) return false;
        // Commit each replay separately, including the warm-up.
        if (t<warmup) { arReadPixels(rect.x,rect.y,1,1,GL_RGBA,GL_UNSIGNED_BYTE,rgba.data()); continue; }
        arReadPixels(rect.x,rect.y,rect.z,rect.w,GL_RGBA,GL_UNSIGNED_BYTE,rgba.data());
        for (size_t i=0;i<pixels;i++) for (int c=0;c<3;c++) {
            unsigned value=rgba[4*i+c];
            sum[3*i+c]+=value; square[3*i+c]+=value*value;
        }
    }
    double total=0;
    for (int sigma=0;sigma<=1;sigma++) {
        for (size_t i=0;i<rgb.size();i++) {
            double mean=double(sum[i])/frames;
            double variance=double(square[i])/frames-mean*mean;
            if (sigma) total+=variance;
            rgb[i]=std::min(255L,lround(sigma ? 16*sqrt(variance) : mean));
        }
        FILE *out=fopen(sigma ? "test-profile/sigma.ppm" : "test-profile/mean.ppm","wb");
        if (!out) return false;
        fprintf(out,"P6\n%u %u\n255\n",rect.z,rect.w);
        for (size_t y=rect.w;y>0;y--) fwrite(rgb.data()+3*(y-1)*rect.z,3,rect.z,out);
        if (fclose(out)) return false;
    }
    printf("Path noise: %u settling + %u fixed-scene frames, %.4f RGB RMS, sigma x16\n",
           warmup,frames,sqrt(total/rgb.size()));
    if (s->auditSurfaces && getenv("ALICE_CAMERA_GRID")) return filmShiftTest(f,rgba);
    return true;
}
// Compare the pre-overlay world on exactly the same game tick, pose, AS,
// random sequence, material atlas and *previous* histories. Only the bindings
// to the original lightmaps differ. No readback on the interactive path.
bool verifyBake(id<MTLCommandBuffer> cb,Frame frame,unsigned index) {
    const auto rect=frame.viewport;
    const NSUInteger row=(rect.z*4+255)&~255u, bytes=row*rect.w;
    auto pair=[s->device newBufferWithLength:2*bytes options:MTLResourceStorageModeShared];
    if (!pair) return fail(nil);
    const auto original=s->mesh;
    // Freeze holds the rendered pose, not the live game. Copy only the
    // CPU-authored suffix: the immutable prefix may still be blitting.
    std::vector<AliceVertex> held;
    if (frame.options.z && original.length>s->staticMesh.length) {
        const auto start=(const AliceVertex *)original.contents+s->staticCount;
        held.assign(start,start+(original.length-s->staticMesh.length)/sizeof(AliceVertex));
    }
    for (unsigned j=0;j<2;j++) {
        auto e=[cb blitCommandEncoder];
        [e copyFromTexture:AliceColor() sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(rect.x,rect.y,0)
               sourceSize:MTLSizeMake(rect.z,rect.w,1) toBuffer:pair destinationOffset:j*bytes
               destinationBytesPerRow:row destinationBytesPerImage:bytes];
        bool ok=j || uploadMesh(e,true,frame.options.z ? held : s->vertices);
        [e endEncoding]; if (!ok) return false;
        if (!j) {
            frame.options.y=0;
            if (frame.info.w==9) rasterize(cb,frame,index);
            if (!paths(cb,frame,index)) return false;
        }
    }
    s->mesh=original;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        if (b.status!=MTLCommandBufferStatusCompleted) return;
        const auto data=(const unsigned char *)pair.contents;
        unsigned changed=0;
        for (unsigned y=0;y<rect.w;y++) {
            const auto a=(const unsigned *)(data+y*row),c=(const unsigned *)(data+bytes+y*row);
            for (unsigned x=0;x<rect.z;x++) changed+=a[x]!=c[x];
        }
        printf("Path bake check: %u/%u pixels changed before overlays\n",changed,rect.z*rect.w);
    }];
    return true;
}
// Adapt only the ray workload. Keep overlay/HUD resolution and simulation fixed.
// Use completed frames (no extra GPU wait); avoid resizing or discarding
// temporal history for isolated spikes and changes smaller than the dead band.
float tracingScale(const AliceView &v) {
    bool playable=v.mode==9 || v.mode==10;
    float pixels=playable ? (v.quality==0 ? 640.f*360 : v.quality==1 ? 960.f*540 : 1280.f*720) : 768.f*432;
    float maximum=v.mode==11 ? 1.f : std::min(1.f,sqrtf(pixels/(v.width*v.height)));
    bool fixed=(v.mode!=1 && !playable) || v.scale>0 || v.budgetMS<=0;
    if (!fixed && v.mode==10 && !v.quality && s->pacing.file && std::isfinite(v.budgetMS)) {
        s->lastPreset=-1; // reset the standard controller if switching back
        return maximum*s->pacing.scale(v,s->device.registryID,s->frame);
    }
    s->pacing.finish();
    if (fixed || s->last.info.w!=v.mode || s->lastBudget!=v.budgetMS || s->lastArea!=v.width*v.height ||
        s->upscaler!=v.upscaler || s->lastPreset!=v.quality) {
        s->quality=s->ceiling=1; s->observed=s->headroom=s->retry=0;
        s->lastBudget=v.budgetMS; s->lastArea=v.width*v.height; s->lastPreset=v.quality;
    }
    if (fixed) return v.scale>0 ? std::clamp(v.scale,0.25f,1.f) : maximum;
    // A latency estimate counts overlapping work repeatedly, especially on
    // displays with three frames queued. Budget the replacement pass by the
    // incremental completion interval; retain the enhanced mode controller.
    float ms=(float)(playable ? AliceGPUIntervalMS() : AliceGPUTimeMS());
    if (s->frame>5 && ms>0 && ms<500) {
        s->gpuAverage=s->observed ? 0.9f*s->gpuAverage+0.1f*ms : ms;
        if (++s->observed>=32) {
            float ratio=s->gpuAverage/std::clamp(v.budgetMS,8.f,80.f);
            // Work can jump at a tile/memory threshold rather than following
            // pixel count. Don't repeatedly lose history probing a known slow
            // size. Relearn after sustained headroom, a budget/viewport change
            // or a new scene. Downward adjustments always remain available.
            constexpr float step=1.f/16;
            if (s->retry && !--s->retry) s->ceiling=1;
            s->headroom=ratio<(playable ? .78f : .56f) ? s->headroom+1 : 0;
            // Don't let the more expensive preset resolve less lighting than
            // Balanced's ceiling. Preserve a usable minimum even at high DPI.
            float floor=.5f;
            if (playable && v.quality) {
                float minPixels=v.quality==2 ? 960.f*540 : 480.f*270;
                floor=std::min(1.f,ceilf(16.f*sqrtf(minPixels/(v.width*v.height))/maximum)/16.f);
            }
            if (ratio>1.12f && s->quality>floor) {
                s->ceiling=s->quality-step;
                s->retry=playable ? 12 : 64; s->headroom=0;
                float q=roundf(16.f*s->quality/sqrtf(ratio))/16.f;
                s->quality=std::clamp(q,floor,s->ceiling);
            } else if (s->headroom>=4) {
                s->headroom=0;
                if (ratio<0.25f) s->ceiling=1;
                s->quality=std::min(s->ceiling,s->quality+step);
            }
            s->observed=0;
        }
    }
    return maximum*s->quality;
}
bool draw(const AliceView &v) {
    if (v.width<=0 || v.height<=0 || v.x<0 || v.y<0 || v.x+v.width>AliceColor().width || v.y+v.height>AliceColor().height) return true;
    bool replacement=v.mode>=9 && v.mode<=11;
    bool finish=v.mode==1 || ((v.mode==9 || v.mode==10) && v.denoiser);
    s->sharpness=finish ? .01f*std::clamp(v.sharpness,0,100) : 0;
    float scale=tracingScale(v);
    // Campaign regression only: replay the same observed Performance grid
    // for the entire run. Dynamic downscaling would mask a cost regression.
    if (s->auditSurfaces && v.mode==10 && v.width==1920 && v.height==1080) {
        if (const char *grid=getenv("ALICE_CAMERA_GRID")) {
            int width=atoi(grid);
            if (width>=320 && width<=640 && width%40==0) scale=float(width)/1920;
        }
    }
    bool reuse=false,paintHistory=false;
    if (!resize(std::max(1,int(round(v.width*scale))),std::max(1,int(round(v.height*scale))),v,reuse)) return false;
    if (replacement && AliceControlActive()) AliceControlGrid(s->width,s->height);
    Frame f=s->last;
    f.style={replacement ? s->look : 0u,replacement ? s->relief : 0u,s->region,s->bloom};
    // Unlike display sharpness this changes both direct and bounced light.
    // Reset reservoirs, radiance cells, reference accumulation and upscaling.
    f.localColor=f.style.x==ALICE_WONDERLAND ? .01f*std::clamp(v.localColor,0,100) : 0;
    f.portrait=f.style.x==ALICE_WONDERLAND ? .01f*std::clamp(v.portrait,0,100) : 0;
    if (f.localColor!=s->last.localColor || f.portrait!=s->last.portrait) {
        s->frame=0;
        printf("Metal Looking Glass: local color %.0f, portrait %.0f\n",100*f.localColor,100*f.portrait);
    }
    f.effects={v.gi,v.shadow,v.reflection,v.ao};
    f.eye={v.eye[0],v.eye[1],v.eye[2],v.time};
    f.counts.w=(unsigned)std::clamp(v.samples,1,v.mode==11 ? 64 : 16);
    f.viewport={(unsigned)v.x,(unsigned)v.y,(unsigned)v.width,(unsigned)v.height};
    if (s->last.info.w!=v.mode || simd_any(f.effects!=s->last.effects) || distance(f.eye.xyz,s->last.eye.xyz)>128 ||
        f.counts.w!=s->last.counts.w || simd_any(f.viewport!=s->last.viewport)) s->frame=0;
    float4x4 view,projection;
    memcpy(&view,v.view,sizeof(view)); memcpy(&projection,v.projection,sizeof(projection));
    float3 forward={view.columns[0].z,view.columns[1].z,view.columns[2].z};
    if (s->frame && dot(s->forward,forward)<0.707107f) {
        if (v.audit) printf("Metal RT: history reset on camera cut\n");
        s->frame=0;
    }
    s->forward=forward;
    if (f.options.x!=unsigned(v.history)) s->frame=0;
    f.options={unsigned(v.history),unsigned(v.audit),0,0};
    f.lastEye=s->last.eye;
    f.recon={unsigned(v.reconstruction),unsigned(v.adaptive),0,s->last.counts.z};
    if (f.recon.y!=s->last.recon.y) s->frame=0;
    s->previousLights=v.reconstruction ? s->lights : nil;
    if (v.reconstruction) {
        auto stamp=fingerprint(14695981039346656037ULL,s->sources.data(),s->sources.size()*sizeof(AliceLight));
        f.recon.z=s->frame && stamp!=s->lightStamp;
        if (s->look) {
            if (f.recon.z && alicefx::smallMotion(s->previousSources,s->sources)) f.recon.z=2;
            s->previousSources=s->sources;
        }
        s->lightStamp=stamp;
    }
    f.previous=s->last.vp; f.vp=simd_mul(projection,view);
    if (v.audit && (getenv("ALICE_SWEEP_TEST") || s->auditSurfaces)) {
        printf("Sweep camera: %.9g %.9g %.9g",f.eye.x,f.eye.y,f.eye.z);
        for (auto col:f.vp.columns) printf(" %.9g %.9g %.9g %.9g",col.x,col.y,col.z,col.w);
        printf("\n");
    }
    f.counts.z=(unsigned)s->sources.size();
    auto cb=AliceCommands();
    bool frozen=false;
    if (replacement) {
        // Camera-relative ray directions avoid subtracting two large world
        // coordinates on every sample (visible subpixel drift in long pans).
        float4x4 rotation=view;
        rotation.columns[3]={0,0,0,1};
        f.inverse=simd_inverse(simd_mul(projection,rotation));
        f.fog={v.fog[0],v.fog[1],v.fog[2],v.fog[3]};
        f.portal={v.portal[0],v.portal[1],v.portal[2],v.portal[3]};
        f.skyX=rgba(v.skyAxis); f.skyY=rgba(v.skyAxis+3); f.skyZ=rgba(v.skyAxis+6);
        f.clouds={float(v.cloudLayers),v.cloudHeight,0,0};
        f.path={unsigned(v.gi>0 ? std::clamp(v.bounces,1,12) : 0),unsigned(v.restir),unsigned(v.denoiser),s->numEmitters};
        f.options.z=v.freeze; f.options.w=v.unbaked;
        if (simd_any(f.path!=s->last.path) || f.options.z!=s->last.options.z || f.options.w!=s->last.options.w) s->frame=0;
        if (reuse) {
            // A cut or other history invalidation above must also discard
            // paint. On a grid-only change, move the prior paint to slot 1
            // because the lighting reset below restarts writes at slot 0.
            paintHistory=s->frame!=0;
            if (s->frame&1) std::swap(s->surfaceColor[0],s->surfaceColor[1]);
            s->frame=0; f.recon.z=0;
        }
        if (v.mode==11) {
            // Compare actual posed geometry, not the reprojected attributes of
            // the previous frame. Freeze holds only this renderer's snapshot.
            uint64_t stamp=fingerprint(14695981039346656037ULL,s->sources.data(),s->sources.size()*sizeof(AliceLight));
            for (const auto &a:s->vertices) {
                stamp=fingerprint(stamp,&a,offsetof(AliceVertex,previous));
                stamp=fingerprint(stamp,&a.emission,2*sizeof(unsigned));
            }
            stamp=fingerprint(stamp,&s->animation,sizeof(s->animation));
            stamp=fingerprint(stamp,s->layers.data(),s->layers.size()*sizeof(AliceLayers));
            if (memcmp(&f.previous,&f.vp,sizeof(f.vp)) || !v.history) s->frame=0;
            frozen=s->frame && v.freeze;
            if (frozen) {
                f.eye.w=s->last.eye.w; f.counts.z=s->last.counts.z; f.fog=s->last.fog;
                f.portal=s->last.portal; f.skyX=s->last.skyX; f.skyY=s->last.skyY; f.skyZ=s->last.skyZ;
                f.clouds=s->last.clouds;
            } else if (stamp!=s->snapshot || ((s->look>=ALICE_WONDERLAND || s->water || s->movingUV || v.cloudLayers) && f.eye.w!=s->last.eye.w) ||
                       simd_any(f.fog!=s->last.fog) || simd_any(f.portal!=s->last.portal) || simd_any(f.skyX!=s->last.skyX) ||
                       simd_any(f.skyY!=s->last.skyY) || simd_any(f.skyZ!=s->last.skyZ)) s->frame=0;
            s->snapshot=stamp;
        }
        if (!s->frame) s->accumulated=0;
        unsigned first=s->accumulated;
        f.sequence={first,v.mode==11 ? first : 0,unsigned(s->frame && f.counts.z==s->last.counts.z),unsigned(s->volumes.size())};
        float phase=float(first%65536u+1);
        bool jitter=v.mode==11 || (v.mode==10 && s->scaler);
        f.jitter={jitter ? fmodf(.754877666f*phase,1.f)-.5f : 0,jitter ? fmodf(.569840296f*phase,1.f)-.5f : 0,
                  s->last.jitter.x,s->last.jitter.y};
        s->accumulated+=f.counts.w;
        if (v.mode==11 && (s->accumulated<=f.counts.w || !(s->accumulated%64)) && (v.audit || v.freeze))
            printf("Metal reference: %u accumulated spp%s\n",s->accumulated,v.freeze ? " (held scene)" : "");
    }
    f.info={(unsigned)s->width,(unsigned)s->height,s->frame,(unsigned)v.mode};
    Housings housings;
    if (!frozen) {
        auto fixed=(const AliceLight *)s->staticLights.contents;
        for (const auto &[entity,glass]:s->lanterns) {
            float4 housing;
            unsigned i=glass.match(fixed,s->staticLightsCount,housing);
            if (i<s->staticLightsCount) housings[i]=housing;
        }
        if (!update(cb,v.unbaked==1,housings,f.localColor)) return false;
    }
    if (replacement) {
        if (s->look && !frozen && !selectAccents(f,housings)) return false;
        f.path.w=s->numEmitters;
        f.lighting={s->staticTree.root,s->dynamicRoot,unsigned(s->events.bounds.size()),s->numAccents};
        if (s->look && v.reconstruction) {
            // Enforce one-frame cache age until every entry older than an
            // event has expired. Never revive stale lighting after a stop.
            if (!s->frame || f.recon.z==1) s->recentlyMoved=0;
            else if (f.recon.z==2 || f.lighting.z) s->recentlyMoved=6;
            if (s->recentlyMoved) {
                s->recentlyMoved--;
                if (!f.recon.z) f.recon.z=3;
            }
        }
        if (v.audit && s->look) printf("Fixture audit: %u triangles, %zu posed groups, %u changed bounds, history age %u\n",
            f.path.w,s->events.previous.size(),f.lighting.z,s->frame);
    }
    if (v.audit && s->auditTextures && s->look) {
        auto sample=[&](float3 pos,const char *kind,unsigned id,float power,float3 color) {
            float4 clip=f.vp*float4{pos.x,pos.y,pos.z,1};
            if (clip.w<=0 || clip.w>1024 || simd_any(simd_abs(clip.xy)>1.24f*clip.w)) return;
            printf("LOOK_LIGHT %s %u %.0f %.0f %.0f at %.1f %.1f %.1f power %.1f rgb %.3f %.3f %.3f\n",
                   kind,id,pos.x,pos.y,pos.z,(1+clip.x/clip.w)*v.width*.5,(1-clip.y/clip.w)*v.height*.5,
                   clip.w,power,color.x,color.y,color.z);
        };
        auto logLight=[&](const AliceLight &l,unsigned id,const char *kind) {
            sample(xyz(l.position),kind,id,l.intensity,xyz(l.color));
        };
        for (unsigned j=0;j<s->staticLightsCount;j++) logLight(((const AliceLight *)s->staticLights.contents)[j],j,"point");
        for (unsigned j=0;j<s->sources.size();j++) {
            const AliceLight &l=s->sources[j];
            logLight(l,j,"moving");
            printf("LOOK_DLIGHT %u range %.1f additive %d entitiesOnly %d\n",j,l.intensity,int(l.direction[1]),int(l.direction[2]));
        }
        for (auto e:s->staticEmissive) {
            auto a=(const AliceVertex *)s->staticMesh.contents+3*e.triangle;
            unsigned rgb=a->emission;
            sample((xyz(a->p)+xyz(a[1].p)+xyz(a[2].p))/3.f,"surface",e.triangle,e.cumulative,
                   float3{float(rgb&255),float((rgb>>8)&255),float((rgb>>16)&255)}/255.f);
        }
    }
    unsigned index=s->frame&1;
    if (!replacement || v.mode==9) rasterize(cb,f,index);
    if (replacement) {
        // Both diagnostic passes reuse the same scene, seed and previous
        // ping-pong slot. Run the live pass last to restore ALL current-frame
        // targets and advance history exactly once. Never replay a stateful FX.
        int capture=AliceControlCapture();
        if (v.mode==10 && (capture==ALICE_PAIR || capture==ALICE_FRESH_PAIR)) {
            if (s->scaler) AliceControlError("compare requires r_ptUpscaler detail or spatial, not temporal MetalFX");
            else if (auto out=AliceControlPixels(v.width,v.height,s->width,s->height,f.sequence.x,v.time)) {
                Frame test=f;
                test.options.y=0; test.recon.y=0; // exact 1 and 8 paths, even when live sampling is adaptive
                if (capture==ALICE_FRESH_PAIR) { test.info.z=0; test.sequence.z=0; }
                for (unsigned spp : {1u,8u}) {
                    test.counts.w=spp;
                    if (!paths(cb,test,index,false)) { AliceControlError("path comparison failed"); return false; }
                    arReadPixels(v.x,v.y,v.width,v.height,GL_RGBA,GL_UNSIGNED_BYTE,out);
                    out+=size_t(v.width)*v.height*4;
                    cb=AliceCommands(); // readback committed the previous command buffer
                }
            }
        }
        if (v.mode==10 && v.audit && getenv("ALICE_NOISE_TEST")) {
            if (!noiseTest(f)) return false;
            cb=AliceCommands(); // replay readback committed the previous command buffer
        } else if (!paths(cb,f,index,!(v.audit && v.unbaked==2),paintHistory)) return false;
        if (v.audit && v.unbaked==2 && !verifyBake(cb,f,index)) return false;
    }
    else if (!compute(cb,f,index,true) || !compute(cb,f,index,false)) return false;
    else if (s->sharpness>0 && !sharpenPrimary(cb,f)) return false;
    if (!s->frame) {
        int mode=v.mode,w=s->width,h=s->height;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            if (buffer.status==MTLCommandBufferStatusCompleted) printf("Metal: completed %dx%d frame (mode %d)\n",w,h,mode);
        }];
    }
    s->last=f; s->frame++;
    return true;
}
} // namespace

void AliceMetalReset() {
    if (s) s->pacing.flush();
    delete s; s=nullptr;
}
int AliceMetalBegin(int ultra,int geometry,int relief,int lighting,int bloom,int motes) {
    AliceMetalReset(); s=new Scene; s->ultra=ultra!=0;
    s->geometry.tier=geometry;
    s->relief=ultra ? relief : 0; s->look=lighting; s->bloom=bloom; s->particles=motes;
    s->auditTextures=getenv("ALICE_HEADLESS") && getenv("ALICE_MATERIAL_AUDIT");
    s->auditSurfaces=s->auditTextures && getenv("ALICE_SURFACE_AUDIT");
    s->pixels.push_back(0xffffffff); s->images.push_back(uint4{0,1,1,0});
    return setup();
}
void AliceMetalFog(const AliceMedium *medium) { s->volumes.push_back(*medium); }
unsigned AliceMetalLayers(const AliceLayers *layers) {
    s->layers.push_back(*layers); return (unsigned)s->layers.size();
}
void AliceMetalUpdateLayer(unsigned id,const AliceLayers *layers) {
    if (id && id<=s->staticLayers) s->layers[id-1]=*layers;
}
unsigned AliceMetalAlias(unsigned image) {
    if (s->auditSurfaces) s->auditNames[unsigned(s->images.size())]=s->auditNames[image];
    auto frame=s->images[image]; s->images.push_back(frame); return unsigned(s->images.size()-1);
}
void AliceMetalAnimate(unsigned alias,unsigned frame) {
    if (simd_any(s->images[alias]!=s->images[frame])) {
        s->images[alias]=s->images[frame]; s->imageChanged=true; s->animation++;
    }
}
static void downsample(size_t prev,unsigned pw,unsigned ph,size_t dst,unsigned x,unsigned y) {
    for (unsigned j=0;j<y;j++) for (unsigned i=0;i<x;i++) {
        auto a=prev+2*j*pw+2*i, b=a+(pw>1),c=a+(ph>1 ? pw : 0),d=c+(pw>1);
        unsigned result=0;
        for (int k=0;k<32;k+=8) {
            auto byte=[&](size_t n){ return (s->pixels[n]>>k)&255u; };
            result|=((byte(a)+byte(b)+byte(c)+byte(d)+2)/4)<<k;
        }
        s->pixels[dst+j*x+i]=result;
    }
}
// A filtered normal is smoother than its children. Transfer the unresolved
// slope variance to the GGX lobe instead of turning glints into aliased dots.
// This only applies to calibrated maps (perceptual roughness r, alpha=r*r).
static void filterResponse(size_t prev,unsigned pw,unsigned ph,size_t dst,unsigned w,unsigned h) {
    constexpr float scale=4.f*.38f/255.f; // path.metal materialAt, tangent slope per byte
    for (unsigned j=0;j<h;j++) for (unsigned i=0;i<w;i++) {
        size_t a=prev+2*j*pw+2*i,b=a+(pw>1),c=a+(ph>1 ? pw : 0),d=c+(pw>1);
        int x=0,y=0,m=0,energy=0;
        float alpha2=0;
        for (size_t k : {a,b,c,d}) {
            unsigned pixel=s->pixels[k];
            int dx=int(pixel&255)-128,dy=int((pixel>>8)&255)-128;
            x+=dx; y+=dy; m+=pixel>>24; energy+=dx*dx+dy*dy;
            float r=((pixel>>16)&255)*(1.f/255);
            alpha2+=r*r*r*r;
        }
        float variance=scale*scale*(energy*.25f-(x*x+y*y)*.0625f);
        float r=std::sqrt(std::sqrt(alpha2*.25f+variance*.5f));
        // Round signed slopes symmetrically, keeping a flat map at 128.
        auto slope=[](int v){ return unsigned(128+(v+(v<0 ? -2 : 2))/4); };
        unsigned rough=std::min(255u,unsigned(255*r+.5f));
        s->pixels[dst+j*w+i]=slope(x)|(slope(y)<<8)|(rough<<16)|(unsigned((m+2)/4)<<24);
    }
}
void AliceMetalDetail(unsigned index,unsigned w,unsigned h,const void *pixels,int reconstructed) {
    if (!w || !h) return;
    size_t off=s->pixels.size(),n=size_t(w)*h;
    if (s->residentTexels+off+n>texelLimit) return;
    s->pixels.resize(off+n);
    memcpy(s->pixels.data()+off,pixels,n*sizeof(unsigned));
    // Slopes, roughness and metalness are linear packed parameters. Publish
    // the index only once a complete chain is present, including thin maps.
    size_t prev=off;
    for (unsigned pw=w,ph=h;pw>1 || ph>1;) {
        unsigned x=std::max(1u,pw/2),y=std::max(1u,ph/2);
        size_t dst=s->pixels.size(),end=dst+size_t(x)*y;
        if (s->residentTexels+end>texelLimit) { s->pixels.resize(off); return; }
        s->pixels.resize(end);
        if (reconstructed) filterResponse(prev,pw,ph,dst,x,y);
        else downsample(prev,pw,ph,dst,x,y);
        prev=dst; pw=x; ph=y;
    }
    s->images[index].w=(unsigned)s->images.size();
    // Only the base record uses .w as an index. A leaf parameter record
    // uses this otherwise empty slot to select the calibrated decoder.
    s->images.push_back(uint4{unsigned(s->residentTexels+off),w,h,unsigned(reconstructed)}); s->details++;
}
// Separate immutable atlas: relief must never displace paint or change the
// existing per-map residency decisions. Each index points to a complete chain.
void AliceMetalRelief(unsigned index,unsigned w,unsigned h,unsigned depth,const void *pixels) {
    auto &data=s->reliefPixels;
    const size_t start=data.size();
    size_t count=0;
    for (unsigned x=w,y=h;;x=std::max(1u,x/2),y=std::max(1u,y/2)) {
        count+=size_t(x)*y;
        if (x==1 && y==1) break;
    }
    if (start+count>32*1024*1024) { s->reliefSkipped++; return; }
    data.resize(start+count);
    memcpy(data.data()+start,pixels,4*size_t(w)*h);
    size_t prev=start;
    // Average signed derivatives without a rounding bias. Alpha bounds are
    // used only at level zero. The height channel is linear, not sRGB.
    for (unsigned pw=w,ph=h;pw>1 || ph>1;) {
        unsigned nw=std::max(1u,pw/2),nh=std::max(1u,ph/2);
        size_t dst=prev+size_t(pw)*ph;
        for (unsigned j=0;j<nh;j++) for (unsigned i=0;i<nw;i++) {
            size_t a=prev+2*j*pw+2*i,b=a+(pw>1),c=a+(ph>1 ? pw : 0),d=c+(pw>1);
            unsigned value=0;
            for (int k=0;k<24;k+=8) {
                int total=0;
                for (auto tap : {a,b,c,d}) total+=int((data[tap]>>k)&255);
                value|=unsigned((total+(k<16 && total<512 ? 1 : 2))/4)<<k;
            }
            data[dst+j*nw+i]=value;
        }
        prev=dst; pw=nw; ph=nh;
    }
    s->reliefMaps[index]=(unsigned)s->images.size();
    s->images.push_back(uint4{unsigned(start),w,h,depth});
}
unsigned AliceMetalImage(unsigned texture,unsigned w,unsigned h,unsigned cutoff,const char *name) {
    if (!s->valid || !w || !h || !texture) return 0;
    uint64_t key=uint64_t(cutoff)<<32 | texture;
    auto it=s->index.find(key);
    if (it!=s->index.end()) return it->second;
    // Every addressable base image owns a contiguous mip tail down to 1x1.
    // Use the rasterizer's coverage-corrected chain where it exists. Some
    // single-level inputs (e.g. UI textures on models) need a box-filter tail.
    size_t off=s->pixels.size();
    // Pixels are RGBA8 words. Ultra plans to 320 MiB, starts preferring
    // 512-side fallbacks at 352 MiB, and retains the same 512 MiB hard cap.
    size_t offset=s->residentTexels+off;
    unsigned limit=s->ultra ? (offset<88*1024*1024 ? 2048 : 512) : (offset<64*1024*1024 ? 1024 : 512);
    unsigned level=0,tw=w,th=h;
    while (std::max(tw,th)>limit) { tw=std::max(tw/2,1u); th=std::max(th/2,1u); level++; }
    size_t prev=off;
    unsigned pw=tw,ph=th;
    for (unsigned x=tw,y=th;;) {
        size_t dst=s->pixels.size(),end=dst+size_t(x)*y;
        if (s->residentTexels+end>texelLimit) { s->pixels.resize(off); s->valid=false; return 0; }
        s->pixels.resize(end);
        if (!AliceTextureCopy(texture,level,x,y,cutoff,s->pixels.data()+dst)) {
            if (dst==off) {
                s->pixels.resize(off);
                if (!level) return 0;
                level=0; x=tw=w; y=th=h;
                continue;
            }
            downsample(prev,pw,ph,dst,x,y);
        }
        if (x==1 && y==1) break;
        level++; pw=x; ph=y; prev=dst; x=std::max(x/2,1u); y=std::max(y/2,1u);
    }
    auto id=(unsigned)s->images.size();
    s->images.push_back(uint4{(unsigned)offset,tw,th,0});
    AliceReadDetail(id,name);
    if (s->look && name) {
        // Only designated fixtures get a luminous glass mask. Never infer
        // emission from e.g. a bright apron, white paint or a specular draw.
        if (strcasestr(name,"/lamp_wall") || strcasestr(name,"/lamp_floor") || strcasestr(name,"/lantern"))
            s->roles[id]=0xffffffffu;
        // Each cluster of these spotted caps has its own violet BSP point
        // light. Other mushrooms (including the red caps) are ordinary props.
        else if (!strcasecmp(name,"models/mushroom02/skin01.tga")) s->roles[id]=0xfffffffau;
        // Match the supplied UV sheets, not similarly named skins, props,
        // overlays or power-up variants. Roles must match look.metal.
        else if (!strcasecmp(name,"models/alice/body3.tga")) s->roles[id]=0xfffffffdu;
        else if (!strcasecmp(name,"models/alice/blinkface.tga")) s->roles[id]=0xfffffffcu;
        else if (!strcasecmp(name,"models/alice/hair.tga")) s->roles[id]=0xfffffffbu;
        else if (!strncasecmp(name,"models/alice/",13) || !strncasecmp(name,"models/characters/",18))
            s->roles[id]=0xfffffffeu;
    }
    if (s->relief && !s->staticCount && !cutoff && !strncasecmp(name,"textures/",9))
        AliceReadRelief(id,name);
    // Only opaque masonry, rock and bark in the calibrated packs. Choose a
    // band of the *source* gradients, not high frequencies in 4x paint.
    if (s->geometry.tier==ALICE_CINEMATIC && !s->reliefMaps.count(id) && !s->staticCount && !cutoff && s->images[id].w &&
        !strncasecmp(name,"textures/",9)) {
        const char *leaf=strrchr(name,'/')+1;
        auto detail=s->images[s->images[id].w];
        if (detail.w && !strcasestr(leaf,"wind") && !strcasestr(leaf,"glass") && !strcasestr(leaf,"glow")) {
            for (const char *kind : {"brick","brk","rock","stone","rok_","concrete","cave","bark","birch"}) {
                if (!strcasestr(leaf,kind)) continue;
                while (std::max(detail.y,detail.z)>64) {
                    detail.x+=detail.y*detail.z;
                    detail.y=std::max(1u,detail.y/2); detail.z=std::max(1u,detail.z/2);
                }
                s->heights[id].recover(s->pixels.data()+(detail.x-s->residentTexels),detail.y,detail.z);
                break;
            }
        }
    }
    // One record per resident chain (including cutout variants and pose-only
    // images). The offline planner replays the actual per-map insertion order.
    if (s->auditTextures && s->images[id].w && s->images[s->images[id].w].w)
        printf("MAT_RESPONSE %s\n",name);
    if (s->auditTextures) printf("MAT_TEXTURE %u %u %u %u %zu %s\n",w,h,tw,th,
                                 (s->pixels.size()-off)*sizeof(unsigned),name);
    if (s->auditSurfaces && !s->staticCount && name) s->auditNames[id]=name;
    return s->index[key]=id;
}
AliceVertex *AliceMetalVertices(unsigned count) {
    s->geometry.vertices.resize(count);
    return s->geometry.vertices.data();
}
void AliceMetalCamera(const float *eye,float focal) {
    s->geometry.eye=xyz(eye); s->geometry.focal=focal;
}
void AliceMetalSurface(const unsigned *indices,unsigned count,unsigned entity,const float *plane,const char *material) {
    const alicegeo::Height *height=nullptr;
    if (plane && !s->geometry.vertices.empty()) {
        auto &v=s->geometry.vertices.front();
        auto it=s->heights.find(v.diffuse);
        // Independent microtexture layers are fine; only use a base with a
        // known, unmodified UV basis. Never turn a layer mask into geometry.
        bool base=!v.layers;
        if (v.layers && v.layers<=s->layers.size()) {
            auto &l=s->layers[v.layers-1];
            const float *m=l.transform[0],*d=l.offset[0];
            base=l.image[0]==v.diffuse && m[0]==1 && !m[1] && !m[2] && m[3]==1 &&
                 !d[0] && !d[1] && !d[2] && !d[3];
        }
        if (it!=s->heights.end() && base) height=&it->second;
    }
    auto start=s->vertices.size();
    unsigned seams=s->geometry.stats.seams;
    s->geometry.submit(indices,count,entity,plane,height,AliceMetalTriangle);
    if (s->auditTextures && entity && AliceAuditFrame())
        printf("GEO_MODEL %s %u -> %zu, seams %u\n",material,count/3,(s->vertices.size()-start)/3,
               s->geometry.stats.seams-seams);
}
void AliceMetalTriangle(const AliceVertex v[3],unsigned entity,unsigned triangle) {
    float3 n=cross(xyz(v[1].p)-xyz(v[0].p),xyz(v[2].p)-xyz(v[0].p));
    if (dot(n,n)<=1e-10f) return;
    auto start=(unsigned)s->vertices.size();
    s->vertices.insert(s->vertices.end(),v,v+3);
    auto &first=s->vertices[start];
    first.fixture=0;
    if (s->look) {
        if (v->emission) first.fixture=entity;
        else if (auto role=s->roles.find(v->diffuse); role!=s->roles.end()) first.fixture=role->second;
    }
    // Resolve only the first vertex's flat attributes. A material image can also
    // be used by a transparent or animated program; that use must not inherit depth.
    first.relief=0;
    bool eligible=false;
    if (!entity && s->relief && !v->emission && !(v->flags&(511|512|1024|2048|4096|8192|16384|32768)) &&
        !v->scroll[0] && !v->scroll[1] && !(v->layers&ALICE_UNLIT_STACK)) {
        auto it=s->reliefMaps.find(v->diffuse);
        bool base=!v->layers;
        if (v->layers && v->layers<=s->layers.size()) {
            auto &l=s->layers[v->layers-1];
            const float *m=l.transform[0],*d=l.offset[0];
            base=l.image[0]==v->diffuse && m[0]==1 && !m[1] && !m[2] && m[3]==1 &&
                 !d[0] && !d[1] && !d[2] && !d[3] && !(l.blend[0]&(8|16));
        }
        eligible=base;
        if (it!=s->reliefMaps.end() && base) {
            bool traced=s->relief==ALICE_TRACED && v->relief;
            first.relief=it->second|(traced ? 0u : 0x80000000u);
            s->reliefFaces+=traced;
        }
    }
    if (s->auditSurfaces && !s->staticCount) {
        const char *route=first.relief ? (first.relief&0x80000000u ? "normals" : "bound") :
            !eligible ? "excluded" : v->relief ? "plane" : "mesh";
        s->auditFaces.push_back({v->diffuse,route,.5f*length(n)});
    }
    if (entity) {
        uint64_t key=uint64_t(entity)<<32|triangle;
        auto prev=s->previousPose.find(key);
        // Visibility changes reorder batches. Track the prior draw's actual ID,
        // never the current draw index. A repeated key is ambiguous: reject both.
        auto entry=s->pose.emplace(key,start);
        if (!entry.second) {
            unsigned &first=entry.first->second;
            if (first!=UINT_MAX) for (int i=0;i<3;i++) s->vertices[first+i].previousID=0;
            first=UINT_MAX;
        } else if (prev!=s->previousPose.end() && prev->second!=UINT_MAX) {
            const auto *p=s->previousVertices.data()+prev->second;
            float3 pn=cross(xyz(p[1].p)-xyz(p[0].p),xyz(p[2].p)-xyz(p[0].p));
            bool match=dot(normalize(n),normalize(pn))>0.8f;
            for (int i=0;i<3 && match;i++)
                match=p[i].diffuse==v[i].diffuse && p[i].lightmap==v[i].lightmap && p[i].flags==v[i].flags &&
                      distance(xyz(p[i].p),xyz(v[i].p))<96 && fabsf(p[i].uv[0]-v[i].uv[0])<0.001f &&
                      fabsf(p[i].uv[1]-v[i].uv[1])<0.001f;
            if (match) for (int i=0;i<3;i++) {
                auto &cur=s->vertices[start+i];
                memcpy(cur.previous,p[i].p,sizeof(cur.previous));
                cur.previousID=(s->staticCount+prev->second)/3+1;
            }
        }
    }
    float3 center=(xyz(v[0].p)+xyz(v[1].p)+xyz(v[2].p))/3.f;
    float point[]={center.x,center.y,center.z};
    Candidates c; AliceLightList(point,c.ids); s->shortlist.push_back(c);
}
void AliceMetalPixie(const float *p) { s->pixies.push_back(xyz(p)); }
void AliceMetalPane(const AliceVertex v[3],unsigned entity) {
    s->lanterns[entity].include(v);
    if (!(v->flags&1024)) s->panes.insert(s->panes.end(),v,v+3);
}
void AliceMetalSkyStart() {
    s->panes.clear(); s->lanterns.clear(); s->pixies.clear();
    // Sky view precedes its main view. Do not retain orphaned portal batches.
    s->vertices.clear(); s->shortlist.clear(); s->sources.clear(); s->pose.clear(); s->layers.resize(s->staticLayers);
}
void AliceMetalLight(const AliceLight *light) {
    s->sources.push_back(*light);
    if (!light->radius) s->sources.back().direction[0]=0; // reserved for the matched housing
}
int AliceMetalBuild(const AliceEnvironment *env,const char *map,const char *profile) { return build(*env,map,profile); }
int AliceMetalDraw(const AliceView *v) {
    AliceView view=*v;
    if (s->testImage) testTick(view,AliceStabilityTest());
    bool result=draw(view);
    if (view.audit) reportGeometry(true);
    s->geometry.stats={};
    s->panes.clear(); s->lanterns.clear(); s->pixies.clear();
    s->previousPose.swap(s->pose); s->pose.clear(); s->previousVertices.swap(s->vertices);
    s->vertices.clear(); s->shortlist.clear(); s->sources.clear(); s->layers.resize(s->staticLayers);
    return result;
}
