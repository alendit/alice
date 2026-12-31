#include "tr_local.h"
#include "metal.h"
#ifdef __EMSCRIPTEN__
#include "../web/scene.h"
#endif

// The secondary scene includes submitted poses outside the primary frustum.
// This port runs renderer submission and tessellation on the main thread.
int aliceRaySubmission,aliceRayTess;
static cvar_t *offscreen,*history;
static int reported,reportedFull;
static unsigned culledMesh,culledBrush;
static int ready,collecting,ultraMaterials,geometry;
static int relief,lighting,bloom,motes;
static const char *reliefNames[]={"original","normals","traced"};
static const char *lightingNames[]={"original","cinematic","wonderland","nightmare"};
int AliceReliefTier(const char *name) {
    for (int i=0;i<=ALICE_TRACED;i++) if (!Q_stricmp(name,reliefNames[i])) return i;
    return -1;
}
int AliceLightingStyle(const char *name) {
    for (int i=0;i<=ALICE_NIGHTMARE;i++) if (!Q_stricmp(name,lightingNames[i])) return i;
    return -1;
}
static const char *geometryNames[]={"original","enhanced","ultra","cinematic"};
int AliceGeometryTier(const char *name) {
    for (int i=0;i<=ALICE_CINEMATIC;i++) if (!Q_stricmp(name,geometryNames[i])) return i;
    return -1;
}
// Freeze this decision before ParseMesh, not after loading the map. Do not
// write r_subdivisions: it is archived and also affects ordinary raster runs.
float AliceMapGeometry(float subdivisions) {
    int metal=ri.Cvar_Get("r_metal","1",0)->integer;
    geometry=AliceGeometryTier(ri.Cvar_Get("r_ptGeometry","original",0)->string);
    if (geometry<0 || (geometry && (!aliceNative || metal<9 || metal>11))) {
        ri.Printf(PRINT_WARNING,"Invalid geometry setting or unsupported renderer; using original geometry.\n");
        geometry=0;
    }
    lighting=AliceLightingStyle(ri.Cvar_Get("r_ptLighting","original",0)->string);
    relief=AliceReliefTier(ri.Cvar_Get("r_ptRelief","original",0)->string);
    bloom=ri.Cvar_Get("r_ptBloom","1",0)->integer!=0;
    motes=ri.Cvar_Get("r_ptMotes","1",0)->integer!=0;
    if (lighting<0 || (lighting && (!aliceNative || metal<9 || metal>11))) {
        ri.Printf(PRINT_WARNING,"Unsupported lighting setting; using original lighting.\n");
        lighting=0;
    }
    if (relief<0 || (relief && (!aliceNative || metal<9 || metal>11))) {
        ri.Printf(PRINT_WARNING,"Unsupported relief setting; using original materials.\n");
        relief=0;
    }
    if (metal==9 && relief==ALICE_TRACED) {
        ri.Printf(PRINT_WARNING,"Raster visibility only supports normals.\n");
        relief=ALICE_NORMALS;
    }
    ri.Printf(PRINT_ALL,"Metal look: lighting %s, relief %s, bloom %d\n",lightingNames[lighting],reliefNames[relief],lighting && bloom);
    const float tolerance[]={0,2,1,.5f};
    if (geometry) subdivisions=fminf(subdivisions,tolerance[geometry]);
    ri.Printf(PRINT_ALL,"Metal geometry: %s, patch error %g\n",geometryNames[geometry],subdivisions);
    return subdivisions;
}
static cvar_t *ptQuality,*ptBounces,*ptSamples,*ptReSTIR,*ptDenoiser,*ptSharpness,*ptLocalColor,*ptPortrait,*ptReconstruction,*ptAdaptive,*ptUpscaler,*ptFreeze,*ptUnbaked,*ptCapture;
static unsigned flags,emission,layers;
static float scroll[2],tile[2];
static cvar_t *gameFolder;
static struct { textureBundle_t *bundle; unsigned alias,cutoff; } animations[MAX_SHADERS];
static unsigned numAnimations;
static const shader_t *cloudDome;
static dlightdef_t *definitions;
static cvar_t *mode, *gi, *shadows, *reflections, *ao, *scale, *samples, *budget;

// Headless material audit only. Count submitted world surfaces, not triangles or
// pixels. Posed/deformed draws and overlay decisions are sightings, not counts.
typedef struct {
    const char *base,*program;
    unsigned surfaces, defined, lit, seen;
} MaterialAudit;
static MaterialAudit *audit;

void AliceSceneReset(const void *defs,int size) {
    audit=NULL;
    if (getenv("ALICE_HEADLESS") && getenv("ALICE_MATERIAL_AUDIT")) {
        audit=ri.Hunk_Alloc(sizeof(*audit)*MAX_SHADERS);
        memset(audit,0,sizeof(*audit)*MAX_SHADERS);
    }
    numAnimations=0; cloudDome=NULL;
    gameFolder=ri.Cvar_Get("fs_game","",0);
    definitions=NULL; collecting=reported=reportedFull=aliceRaySubmission=aliceRayTess=0;
    history=ri.Cvar_Get("r_rtHistory","1",0);
    offscreen=ri.Cvar_Get("r_rtOffscreen","1",0);
    if (size>0 && size==tr.world->numsurfaces*sizeof(dlightdef_t)) {
        definitions=ri.Hunk_Alloc(size);
        memcpy(definitions,defs,size);
    }
    // Launch default only. Explicit +set and live quality changes still win.
    ptQuality=ri.Cvar_Get("r_ptQuality",AliceUltraPreset() ? "performance" : "balanced",0);
    ptBounces=ri.Cvar_Get("r_ptBounces","0",0);
    ptSamples=ri.Cvar_Get("r_ptSamples","0",0);
    ptReSTIR=ri.Cvar_Get("r_ptReSTIR","1",0);
    ptDenoiser=ri.Cvar_Get("r_ptDenoiser","1",0);
    ptSharpness=ri.Cvar_Get("r_ptSharpness","50",0);
    ptLocalColor=ri.Cvar_Get("r_ptLocalColor","0",0);
    ptPortrait=ri.Cvar_Get("r_ptPortrait","0",0);
    ptReconstruction=ri.Cvar_Get("r_ptReconstruction","1",0);
    ptAdaptive=ri.Cvar_Get("r_ptAdaptive","1",0);
    ptUpscaler=ri.Cvar_Get("r_ptUpscaler","detail",0);
    ptCapture=ri.Cvar_Get("r_ptCaptureSamples","0",0);
    ptFreeze=ri.Cvar_Get("r_ptFreeze","0",0);
    ptUnbaked=ri.Cvar_Get("r_ptStripBake","0",0);
    scale=ri.Cvar_Get("r_rtScale","0",0);
    budget=ri.Cvar_Get("r_rtBudgetMS","25",0);
    samples=ri.Cvar_Get("r_rtSamples","1",0);
    AliceMetalReset();
    ready=0;
    mode=ri.Cvar_Get("r_metal","1",0);
    gi=ri.Cvar_Get("r_rtGI","1",0);
    shadows=ri.Cvar_Get("r_rtShadows","1",0);
    reflections=ri.Cvar_Get("r_rtReflections","1",0);
    ao=ri.Cvar_Get("r_rtAO","1",0);
}
static int queueEnabled(void) {
#ifdef __EMSCRIPTEN__
    if (!WebUltra(-1)) return 0;
#endif
    return aliceNative && mode && mode->integer>0 && ready>=0 && offscreen->integer &&
        !tr.viewParms.isPortal && !tr.skyRendering && !(tr.refdef.rdflags&RDF_NOWORLDMODEL);
}
static int eligible(const trRefEntity_t *ent) {
    return ent && ent->e.reType==RT_MODEL &&
        !(ent->e.renderfx&(RF_DEPTHHACK|RF_FIRST_PERSON|RF_THIRD_PERSON|RF_SKYENTITY|RF_PORTALENTITY));
}
void AliceQueueSurface(surfaceType_t *surface,shader_t *shader) {
    if (!queueEnabled() || !surface || !shader || tr.currentEntityNum>=tr.refdef.num_entities ||
        !eligible(tr.currentEntity) || shader==tr.shadowShader || shader==tr.projectionShadowShader) return;
    switch (*surface) {
    case SF_MD3: case SF_TIKI_MESH: case SF_SKEL_MESH:
    case SF_FACE: case SF_GRID: case SF_TRIANGLES: break;
    default: return;
    }
    backEndData_t *data=backEndData[tr.smpFrame];
    if (data->rayUsed>=MAX_RAY_SURFACES) {
        if (!reportedFull) ri.Printf(PRINT_WARNING,"Metal RT: offscreen surface limit reached\n");
        reportedFull=1;
        return;
    }
    raySurface_t *item=&data->raySurfaces[data->rayUsed++];
    tr.viewParms.numRaySurfaces++;
    item->entity=tr.currentEntityNum; item->shader=shader; item->surface=surface;
    if (*surface==SF_TIKI_MESH) {
        item->pose=*(tiki_tess_data_t *)surface;
        item->surface=&item->pose.surfaceType;
    }
}
void AliceQueueCulledModels(void) {
    if (!queueEnabled()) return;
    trRefEntity_t *saved=tr.currentEntity;
    int number=tr.currentEntityNum;
    model_t *model=tr.currentModel;
    orientationr_t orientation=tr.or;
    aliceRaySubmission=1;
    for (int i=0;i<tr.refdef.num_entities;i++) {
        trRefEntity_t *e=tr.refdef.entities+i;
        if (!e->rayCandidate || !eligible(e)) continue;
        tr.currentEntityNum=i; tr.currentEntity=e;
        tr.currentModel=R_GetModelByHandle(e->e.hModel);
        R_RotateForEntity(e,&tr.viewParms,&tr.or);
        if (tr.currentModel->type==MOD_TIKI) R_AddTikiSurfaces(e);
        else if (tr.currentModel->type==MOD_MESH) R_AddMD3Surfaces(e);
    }
    aliceRaySubmission=0;
    tr.currentEntity=saved; tr.currentEntityNum=number; tr.currentModel=model; tr.or=orientation;
}
static unsigned image(image_t *i,unsigned cutoff) {
    return i ? AliceMetalImage(i->texnum,i->uploadWidth,i->uploadHeight,cutoff,i->imgName) : 0;
}
// The optional private relit overlay pairs albedo FTXs with packed tangent
// normal XY, roughness and metallic maps. A missing pair uses the live shader.
void AliceReadDetail(unsigned index,const char *name) {
    int reconstructed=ultraMaterials || !Q_stricmp(gameFolder->string,"reconstructed");
    if (!reconstructed && Q_stricmp(gameFolder->string,"relit") && Q_stricmp(gameFolder->string,"augmented")) return;
    if (Q_stricmpn(name,"textures/",9) && Q_stricmpn(name,"models/",7)) return;
    char path[MAX_QPATH+16];
    snprintf(path,sizeof(path),"pt/%s",name);
    char *ext=strrchr(path,'.'); if (ext) *ext=0;
    strcat(path,".ftx"); Q_strlwr(path);
    fileHandle_t file=0;
    int len=ri.FS_FOpenFileRead(path,&file,qfalse,qtrue);
    if (!file) return;
    int header[3]={0};
    if (len>=12 && ri.FS_Read(header,12,file)==12 && header[0]>0 && header[1]>0 && header[0]<=512 &&
        header[1]<=512 && len==12+4*header[0]*header[1]) {
        void *pixels=ri.Malloc(len-12);
        if (ri.FS_Read(pixels,len-12,file)==len-12) AliceMetalDetail(index,header[0],header[1],pixels,reconstructed);
        ri.Free(pixels);
    }
    ri.FS_FCloseFile(file);
}
void AliceReadRelief(unsigned index,const char *name) {
    if (!ultraMaterials || !relief || Q_stricmpn(name,"textures/",9)) return;
    char path[MAX_QPATH+16];
    snprintf(path,sizeof(path),"relief/%s",name);
    char *ext=strrchr(path,'.'); if (ext) *ext=0;
    strcat(path,".rl1"); Q_strlwr(path);
    fileHandle_t file=0;
    int len=ri.FS_FOpenFileRead(path,&file,qfalse,qtrue);
    if (!file) return;
    unsigned header[3]={0};
    if (len>=12 && ri.FS_Read(header,12,file)==12) {
        // RL1: old tiles have response zero. Accept only the six named
        // response profiles, with the original height and size limits.
        unsigned w=header[0],h=header[1],d=header[2]&65535u,response=header[2]>>16;
        if (response<=6 && w>=16 && h>=16 && w<=1024 && h<=1024 && !(w&(w-1)) && !(h&(h-1)) &&
            d && d<=4096 && (unsigned)len==12+4*w*h) {
            void *pixels=ri.Malloc(len-12);
            if (ri.FS_Read(pixels,len-12,file)==len-12) AliceMetalRelief(index,w,h,header[2],pixels);
            ri.Free(pixels);
        }
    }
    ri.FS_FCloseFile(file);
}
static image_t *currentImage(textureBundle_t *b) {
    if (!collecting || b->numImageAnimations<2) return b->image[0];
    int frame=b->frameFromEntity ? backEnd.currentEntity->e.frame :
        myftol(backEnd.refdef.floatTime*b->imageAnimationSpeed*FUNCTABLE_SIZE)>>FUNCTABLE_SIZE2;
    if (frame<0) frame=0;
    if (b->flags&BUNDLE_ANIMATE_ONCE) {
        if (frame>=b->numImageAnimations) frame=b->numImageAnimations-1;
    } else frame%=b->numImageAnimations;
    return b->image[frame];
}
static void texTransform(const textureBundle_t *b,float *scale,float *speed) {
    scale[0]=scale[1]=1; speed[0]=speed[1]=0;
    for (int j=0;j<b->numTexMods;j++) {
        const texModInfo_t *t=b->texMods+j;
        for (int i=0;i<2;i++) {
            if (t->type==TMOD_SCALE) { scale[i]*=t->scale[i]; speed[i]*=t->scale[i]; }
            if (t->type==TMOD_SCROLL) speed[i]+=t->scroll[i];
        }
    }
}
static unsigned skyLayers(const shader_t *sh) {
    AliceLayers l={0};
    for (int i=0;i<4 && i<sh->numUnfoggedPasses;i++) {
        shaderStage_t *stage=sh->stages[i]; if (!stage) continue;
        textureBundle_t *b=stage->bundle;
        if (b->isLightmap || !b->image[0]) continue;
        l.image[i]=image(currentImage(b),0);
        l.weight[i]=1;
        if (stage->rgbGen==CGEN_WAVEFORM && stage->rgbWave.func==GF_SIN) {
            const waveForm_t *w=&stage->rgbWave;
            float value=w->base+w->amplitude*sinf(6.2831853f*(w->phase+backEnd.refdef.floatTime*w->frequency));
            l.weight[i]=value<0 ? 0 : value>1 ? 1 : value;
        }
        l.blend[i]=stage->stateBits&(GLS_SRCBLEND_BITS|GLS_DSTBLEND_BITS);
        texTransform(b,l.transform[i],l.transform[i]+2);
    }
    return AliceMetalLayers(&l);
}
// A recipe is ordered by the native iterator, not by texture name. A collapsed
// stage can contain two authored maps. Keep LIGHTMAP as a lighting boundary,
// never as a color input; `detail` cannot be a material's primary texture.
enum { OP_BASE, OP_ADD, OP_OVER, OP_MUL, OP_DOUBLE, OP_ALPHA_ADD,
       OP_GLOW=8, OP_ENV=16, OP_DOT=32, OP_INV_DOT=64, OP_PRIMARY=128, OP_MICRO=256 };
typedef struct {
    shaderStage_t *stage;
    textureBundle_t *bundle;
    unsigned op;
} MapLayer;
typedef struct {
    MapLayer slot[4];
    int count, base, unlit, animated;
} LayerPlan;
static unsigned staticLayer[MAX_SHADERS];
static struct { LayerPlan plan; unsigned id,cutoff; } movingLayers[MAX_SHADERS];
static unsigned numMovingLayers;

static int blendOp(const shaderStage_t *s,int k) {
    if (k) return (s->multitextureEnv&MTENV_MASK)==MTENV_ADD ? OP_ADD : OP_MUL;
    switch (s->stateBits&(GLS_SRCBLEND_BITS|GLS_DSTBLEND_BITS)) {
    case 0: case GLS_SRCBLEND_ONE|GLS_DSTBLEND_ZERO: return OP_BASE;
    case GLS_SRCBLEND_ONE|GLS_DSTBLEND_ONE: return OP_ADD;
    case GLS_SRCBLEND_SRC_ALPHA|GLS_DSTBLEND_ONE: return OP_ALPHA_ADD;
    case GLS_SRCBLEND_SRC_ALPHA|GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA: return OP_OVER;
    case GLS_SRCBLEND_DST_COLOR|GLS_DSTBLEND_ZERO:
    case GLS_SRCBLEND_ZERO|GLS_DSTBLEND_SRC_COLOR: return OP_MUL;
    case GLS_SRCBLEND_DST_COLOR|GLS_DSTBLEND_SRC_COLOR: return OP_DOUBLE;
    default: return -1;
    }
}
static int compileLayers(const shader_t *sh,LayerPlan *p) {
    int boundary=-1,hasLit=0,hasAdd=0,ordinary=0;
    for (int j=0;j<sh->numUnfoggedPasses;j++) {
        shaderStage_t *s=sh->stages[j]; if (!s) continue;
        for (int k=0;k<NUM_TEXTURE_BUNDLES;k++) {
            textureBundle_t *b=s->bundle+k;
            if (!b->image[0]) continue;
            if (b->isLightmap) { boundary=p->count; continue; }
            int op=blendOp(s,k);
            if (op<0 || p->count==4) return 0;
            if (!s->isDetail) ordinary++;
            if (b->numImageAnimations>1 || s->rgbGen==CGEN_WAVEFORM ||
                s->rgbGen==CGEN_MULTIPLY_BY_WAVEFORM || s->alphaGen==AGEN_WAVEFORM) p->animated=1;
            for (int h=0;h<b->numTexMods;h++) {
                int type=b->texMods[h].type;
                if (type==TMOD_TURBULENT || type==TMOD_SCROLL || type==TMOD_ROTATE || type==TMOD_STRETCH)
                    p->animated=1;
            }
            int env=b->tcGen==TCGEN_ENVIRONMENT_MAPPED;
            if (env) op|=OP_ENV;
            if (!env && (op==OP_ADD || op==OP_ALPHA_ADD)) hasAdd=1;
            // Prefer a painted lit cover to an unlit underlay or reflection.
            // An alpha-tested first stage must still own intersection coverage.
            int lit=s->rgbGen==CGEN_LIGHTING_DIFFUSE;
            if (!s->isDetail && !env && (!p->count || p->slot[p->base].stage->isDetail ||
                (p->slot[p->base].op&OP_ENV) || (lit && !hasLit && !(flags&255)))) p->base=p->count;
            hasLit|=lit;
            p->slot[p->count++]=(MapLayer){s,b,(unsigned)op};
        }
    }
    // Only the high tier restores the original single-paint microtexture.
    // Keep the artist's independent UV scale (often non-integral); baking
    // it into a repeating base creates phase resets at every tile boundary.
    if (ordinary<2) {
        if (!ultraMaterials || !r_detailTextures->integer || ordinary!=1 || p->count!=2 ||
            p->base!=0 || p->animated || (p->slot[0].op!=OP_BASE && p->slot[0].op!=OP_MUL) ||
            !p->slot[1].stage->isDetail || p->slot[1].op!=OP_DOUBLE) return 0;
        p->slot[1].op|=OP_MICRO;
    }
    p->unlit=1;
    for (int i=0;i<p->count;i++) {
        MapLayer *m=p->slot+i;
        int op=m->op&7;
        if (op==OP_DOUBLE || (op==OP_MUL && i>0 && i!=p->base)) continue;
        // Independent, unlit layers are self-visible. A later $lightmap
        // modulates *everything so far*. LightingDiffuse, detail and environment
        // stages never create light, even when blended additively.
        int unlit=!(m->op&OP_ENV) && !m->stage->isDetail &&
            m->stage->rgbGen!=CGEN_LIGHTING_DIFFUSE && i>=boundary &&
            (op==OP_ADD || op==OP_ALPHA_ADD || (boundary<0 && (hasLit || hasAdd)));
        if (unlit) m->op|=OP_GLOW;
        else p->unlit=0;
    }
    p->slot[p->base].op|=OP_PRIMARY;
    return 1;
}
static float layerWave(const waveForm_t *w,float t) {
    int k=(int)((w->phase+t*w->frequency)*FUNCTABLE_SIZE)&FUNCTABLE_MASK;
    float a=0;
    switch (w->func) {
    case GF_SIN: a=tr.sinTable[k]; break;
    case GF_TRIANGLE: a=tr.triangleTable[k]; break;
    case GF_SQUARE: a=tr.squareTable[k]; break;
    case GF_SAWTOOTH: a=tr.sawToothTable[k]; break;
    case GF_INVERSE_SAWTOOTH: a=tr.inverseSawToothTable[k]; break;
    case GF_NOISE: a=R_NoiseGet4f(0,0,0,(t+w->phase)*w->frequency); break;
    default: break;
    }
    return w->base+w->amplitude*a;
}
// Compose authored affine operations in order, including centered rotation
// and stretch. Turbulence uses interpolated model-space vertex coordinates.
static void transformLayer(const textureBundle_t *b,float t,float *m,float *offset) {
    m[0]=m[3]=1;
    for (int i=0;i<b->numTexMods;i++) {
        const texModInfo_t *x=b->texMods+i;
        float a=1,d=1,c=0,e=0,u=0,v=0;
        switch (x->type) {
        case TMOD_TURBULENT:
            offset[2]=x->wave.amplitude; offset[3]=x->wave.phase+t*x->wave.frequency; continue;
        case TMOD_SCROLL: u=x->scroll[0]*t; v=x->scroll[1]*t; u-=floorf(u); v-=floorf(v); break;
        case TMOD_SCALE: a=x->scale[0]; d=x->scale[1]; break;
        case TMOD_ROTATE: {
            int k=(int)(-t*x->rotateSpeed*(FUNCTABLE_SIZE/360.f));
            a=d=tr.sinTable[(k+FUNCTABLE_SIZE/4)&FUNCTABLE_MASK];
            e=tr.sinTable[k&FUNCTABLE_MASK]; c=-e;
            u=.5f*(1-a-c); v=.5f*(1-e-d); break;
        }
        case TMOD_STRETCH: {
            float w=layerWave(&x->wave,t); a=d=fabsf(w)>.0001f ? 1/w : 1;
            u=v=.5f*(1-a); break;
        }
        case TMOD_TRANSFORM:
            a=x->matrix[0][0]; c=x->matrix[1][0]; e=x->matrix[0][1]; d=x->matrix[1][1];
            u=x->translate[0]; v=x->translate[1]; break;
        default: continue;
        }
        for (int j=0;j<2;j++) {
            float old=m[j]; m[j]=a*old+c*m[j+2]; m[j+2]=e*old+d*m[j+2];
        }
        float old=offset[0]; offset[0]=a*old+c*offset[1]+u; offset[1]=e*old+d*offset[1]+v;
    }
}
static int evaluateLayers(const LayerPlan *p,AliceLayers *l,unsigned cutoff,int posed) {
    float t=backEnd.refdef.floatTime;
    const byte *rgba=posed ? backEnd.currentEntity->e.shaderRGBA : NULL;
    for (int i=0;i<p->count;i++) {
        const MapLayer *m=p->slot+i;
        shaderStage_t *s=m->stage;
        l->image[i]=image(currentImage(m->bundle),i==p->base ? cutoff : 0);
        if (!l->image[i]) return 0;
        l->blend[i]=m->op;
        transformLayer(m->bundle,t,l->transform[i],l->offset[i]);
        float *color=l->tint[i],value=s->rgbGen==CGEN_IDENTITY_LIGHTING ? tr.identityLight : 1;
        if (s->rgbGen==CGEN_WAVEFORM || s->rgbGen==CGEN_MULTIPLY_BY_WAVEFORM)
            value=fminf(1,fmaxf(0,layerWave(&s->rgbWave,t)*tr.identityLight));
        for (int j=0;j<3;j++) {
            color[j]=value;
            if (s->rgbGen==CGEN_CONSTANT || s->rgbGen==CGEN_MULTIPLY_BY_WAVEFORM) color[j]*=s->constantColor[j]/255.f;
            if (s->rgbGen==CGEN_ENTITY && rgba) color[j]*=rgba[j]/255.f;
        }
        color[3]=1;
        if (s->alphaGen==AGEN_WAVEFORM) color[3]=fminf(1,fmaxf(0,layerWave(&s->alphaWave,t)));
        if (s->alphaGen==AGEN_CONSTANT) color[3]=s->constantColor[3]/255.f;
        if (s->alphaGen==AGEN_ENTITY && rgba) color[3]=rgba[3]/255.f;
        if (s->alphaGen==AGEN_DOT || s->alphaGen==AGEN_ONE_MINUS_DOT) {
            l->blend[i]|=s->alphaGen==AGEN_DOT ? OP_DOT : OP_INV_DOT;
            l->range[i][0]=s->alphaMin; l->range[i][1]=s->alphaMax;
        }
    }
    return 1;
}
static unsigned bindLayers(const shader_t *sh,const LayerPlan *p) {
    if (!collecting && staticLayer[sh->index]) return staticLayer[sh->index];
    AliceLayers l={0};
    if (!evaluateLayers(p,&l,flags&255,collecting)) return 0;
    unsigned id=AliceMetalLayers(&l);
    unsigned key=id|(p->unlit ? ALICE_UNLIT_STACK : 0);
    if (!collecting) {
        staticLayer[sh->index]=key;
        if (audit && p->count==2 && (p->slot[1].op&OP_MICRO))
            printf("MAT_MICRO %s %s\n",sh->name,p->slot[1].bundle->image[0]->imgName);
        if (!p->animated) return key;
        movingLayers[numMovingLayers].plan=*p;
        movingLayers[numMovingLayers].cutoff=flags&255;
        movingLayers[numMovingLayers++].id=id;
    }
    return key;
}
static void vertex(AliceVertex *v,const float *p,const float *uv,const float *lm,unsigned base,unsigned light) {
    VectorCopy(p,v->p); VectorCopy(p,v->previous); v->flags=flags; v->emission=emission;
    for (int i=0;i<2;i++) { v->uv[i]=uv[i]*tile[i]; v->scroll[i]=scroll[i]; }
    v->layers=layers; memcpy(v->lightUV,lm,sizeof(v->lightUV));
    v->previousID=v->fixture=v->relief=0; VectorClear(v->normal);
    v->diffuse=base; v->lightmap=light;
}
static int material(const shader_t *sh,unsigned *diffuse,unsigned *light) {
    if (!sh || sh->isSky || sh->isPortalSky || !sh->stages[0]) return 0;
    unsigned bits=sh->stages[0]->stateBits,cutout=bits&GLS_ATEST_BITS;
    flags=cutout ? (cutout==GLS_ATEST_GT_0 ? 1 : 128) : 0;
    if (cutout==GLS_ATEST_LT_80) flags|=256;
    if (!cutout && (bits&GLS_ATEST_REF_BITS)) {
        unsigned fn=(bits>>GLS_ATEST_FUNC_SHIFT)&15, ref=(bits&GLS_ATEST_REF_BITS)>>GLS_ATEST_REF_SHIFT;
        if (fn==ATEST_FUNC_LESS || fn==ATEST_FUNC_GEQUAL || fn==ATEST_FUNC_GREATER)
            flags=ref|(fn==ATEST_FUNC_LESS ? 256 : 0);
    }
    int trans=(sh->contentFlags&CONTENTS_TRANSLUCENT) || sh->sort>SS_OPAQUE;
    int water=(sh->contentFlags&CONTENTS_WATER) && (trans || strstr(sh->name,"/liquid/"));
    int glass=trans && !(flags&255) && (strstr(sh->name,"/glass/") || strstr(sh->name,"glass_pane"));
    if (sh->sort!=SS_OPAQUE && !water && !glass && !((flags&255) &&
        (sh->sort==SS_SEE_THROUGH || (bits&GLS_DEPTHMASK_TRUE)))) return 0;
    if (sh->surfaceFlags&SURF_NODRAW) return 0;
    if (!diffuse) return 1; // classification only, without touching the image table
    emission=0;
    image_t *base=NULL, *lm=NULL; textureBundle_t *bundle=NULL;
    int environmentMap=0,baseDetail=0;
    for (int j=0;j<sh->numUnfoggedPasses;j++) {
        if (!sh->stages[j]) continue;
        for (int k=0;k<NUM_TEXTURE_BUNDLES;k++) {
            textureBundle_t *b=&sh->stages[j]->bundle[k];
            if (!b->image[0]) continue;
            if (b->tcGen==TCGEN_ENVIRONMENT_MAPPED) environmentMap=1;
            if (b->isLightmap) lm=b->image[0];
            else if (!base || (baseDetail && !sh->stages[j]->isDetail)) {
                base=currentImage(b); bundle=b; baseDetail=sh->stages[j]->isDetail;
            }
        }
    }
    if (!lm && sh->lightmapIndex>=0 && sh->lightmapIndex<tr.numLightmaps) lm=tr.lightmaps[sh->lightmapIndex];
    // Reflectivity belongs to a material, not its shared texture. Preserve the
    // native animated/blended shader, adding only the traced specular response.
    int mirror=strstr(sh->name,"mirror")!=NULL;
    int metal=(sh->surfaceFlags&(SURF_TYPE_METAL|SURF_TYPE_GRILL)) || strstr(sh->name,"metal") ||
        strstr(sh->name,"bronze") || strstr(sh->name,"chrome");
    if (water) flags|=2048;
    if (glass) flags|=4096;
    unsigned reflectivity=mirror ? 255 : water ? 225 : glass ? 185 : metal ? (environmentMap ? 165 : 95) : environmentMap ? 65 : 0;
    flags|=reflectivity<<16;
    // High byte is perceptual roughness. The lower reflectivity byte remains
    // compatible with the original diagnostic and enhanced modes.
    unsigned roughness=mirror ? 6 : glass ? 15 : water ? 22 : metal ? (environmentMap ? 51 : 105) :
        environmentMap ? 91 : sh->surfaceFlags&SURF_TYPE_WOOD ? 158 : 204;
    flags|=roughness<<24;
    layers=0; scroll[0]=scroll[1]=0; tile[0]=tile[1]=1;
    LayerPlan plan={0};
    if (!water && !glass && compileLayers(sh,&plan) && (layers=bindLayers(sh,&plan))) {
        bundle=plan.slot[plan.base].bundle; base=currentImage(bundle);
        if (plan.animated) flags|=32768; // don't project a stale layer phase onto the new frame
    }
    if (audit) {
        MaterialAudit *a=audit+sh->index;
        a->base=base ? base->imgName : "-";
        int glow=0;
        for (int j=0;j<plan.count;j++) glow|=plan.slot[j].op&OP_GLOW;
        a->program=!layers ? NULL : plan.unlit ? "unlit" : glow ? "mixed" : "reflectance";
    }
    *diffuse=image(base,flags&255);
    if (bundle) {
        if (!layers) texTransform(bundle,tile,scroll);
        if (!collecting && bundle->numImageAnimations>1 && *diffuse) {
            unsigned j=0;
            flags|=32768; // animated albedo must not reuse a previous texture frame
            while (j<numAnimations && animations[j].bundle!=bundle) j++;
            if (j==numAnimations && j<MAX_SHADERS) {
                animations[j].bundle=bundle; animations[j].alias=AliceMetalAlias(*diffuse);
                animations[j].cutoff=flags&255; numAnimations++;
            }
            if (j<numAnimations) *diffuse=animations[j].alias;
        }
    }
    // Recover self-luminous shader materials even without a LIGHTDEF.
    if (!layers && (strstr(sh->name,"lava") || strstr(sh->name,"neon") || strstr(sh->name,"/glow") ||
        strstr(sh->name,"flame") || strstr(sh->name,"/torchlight"))) emission=0x909090;
    // Keep the calibrated backpack area source. This policy affects only
    // sampling, not translation. Other masks are visible to BSDF rays without
    // promoting every decorative pulse or entire actor to a local light.
    if ((layers&ALICE_UNLIT_STACK) && !Q_stricmp(sh->name,"torchgnome_ball")) emission=0xffffffu;
    *light=image(lm,0);
    return 1;
}
// Include both bundles of a collapsed multitexture pass. Keep the actual
// selected base separate from the number of available non-lightmap layers.
static void auditMaterial(const shader_t *sh,const char *kind) {
    const MaterialAudit *a=audit+sh->index;
    unsigned textures=0;
    for (int j=0;j<sh->numUnfoggedPasses;j++) if (sh->stages[j]) {
        for (int k=0;k<NUM_TEXTURE_BUNDLES;k++) {
            const textureBundle_t *b=sh->stages[j]->bundle+k;
            if (b->image[0] && !b->isLightmap) textures++;
        }
    }
    ri.Printf(PRINT_ALL,"MAT_AUDIT %s %s %s %u %u %u %u\n",kind,sh->name,a->base,textures,
              a->surfaces,a->defined,a->lit);
    if (a->program) ri.Printf(PRINT_ALL,"MAT_AUDIT program %s %s\n",sh->name,a->program);
}
static void surface(const msurface_t *s) {
    unsigned diffuse,light;
    if (!s->data || !s->shader || s->shader->numDeforms) return;
    if (s->shader->isPortalSky || s->shader->isSky) {
        // The BSP sky mask and a camera portal are different. A skyparms
        // dome shades ray misses with animated layers, not a model at infinity.
        if (s->shader->isSky && !s->shader->isPortalSky && s->shader->sky.cloudHeight>0 && s->shader->stages[0])
            cloudDome=s->shader;
        // Stop the primary ray at the portal instead of hitting a black BSP
        // backing wall. The legacy renderer still uses its own raster sky.
        diffuse=light=emission=layers=0; flags=16384;
        tile[0]=tile[1]=1; scroll[0]=scroll[1]=0;
    } else if (!material(s->shader,&diffuse,&light)) return;
    if (definitions && !(flags&16384)) {
        const dlightdef_t *d=definitions+(s-tr.world->surfaces);
        // Avoid counting the same shader and an explicit surface source twice.
        if (d->lightIntensity>0 && DotProduct(d->lightColor,d->lightColor)>0) emission=0;
        if (d->lightIntensity>0) for (int c=0;c<3;c++) {
            float x=d->lightColor[c]*sqrtf(d->lightIntensity/400.f);
            emission|=(unsigned)(fminf(1,fmaxf(0,x))*255)<<(8*c);
        }
    }
    if (audit && !(flags&16384) && s->shader->explicitlyDefined) {
        MaterialAudit *a=audit+s->shader->index;
        a->surfaces++;
        a->defined+=definitions && definitions[s-tr.world->surfaces].lightIntensity>0;
        a->lit+=emission!=0;
    }
    // A flat face can serve as the outer bound of an inward height field.
    // Curved meshes receive filtered normals only; never move collision planes.
    // Refine one material/index domain at a time. Never promote a sky mask,
    // animated texture, cutout or transmissive sheet to displaced geometry.
    int solid=geometry && !(flags&(511|2048|4096|16384|32768)) && !emission &&
              !(layers&ALICE_UNLIT_STACK) && !scroll[0] && !scroll[1];
    AliceVertex v[3];
    if (*s->data==SF_FACE) {
        srfSurfaceFace_t *f=(void *)s->data;
        int *idx=(int *)((byte *)f+f->ofsIndices);
        if (solid && geometry==ALICE_CINEMATIC && f->numPoints>0 && f->numIndices>0) {
            AliceVertex *mesh=AliceMetalVertices(f->numPoints);
            for (int i=0;i<f->numPoints;i++) {
                float *a=f->points[i]; vertex(mesh+i,a,a+3,a+5,diffuse,light); mesh[i].relief=1;
            }
            AliceMetalSurface((const unsigned *)idx,f->numIndices,0,f->plane.normal,NULL);
            return;
        }
        for (int j=0;j+2<f->numIndices;j+=3) {
            for (int k=0;k<3;k++) {
                int p=idx[j+k]; if ((unsigned)p>=f->numPoints) return;
                float *a=f->points[p]; vertex(v+k,a,a+3,a+5,diffuse,light); v[k].relief=1;
            }
            AliceMetalTriangle(v,0,0);
        }
    } else if (*s->data==SF_TRIANGLES) {
        srfTriangles_t *t=(void *)s->data;
        if (solid && t->numVerts>0 && t->numIndexes>0) {
            AliceVertex *mesh=AliceMetalVertices(t->numVerts);
            for (int i=0;i<t->numVerts;i++) {
                drawVert_t *a=t->verts+i; vertex(mesh+i,a->xyz,a->st,a->lightmap,diffuse,light);
                VectorCopy(a->normal,mesh[i].normal);
            }
            AliceMetalSurface((const unsigned *)t->indexes,t->numIndexes,0,NULL,NULL);
            return;
        }
        for (int j=0;j+2<t->numIndexes;j+=3) {
            for (int k=0;k<3;k++) {
                int p=t->indexes[j+k]; if ((unsigned)p>=t->numVerts) return;
                drawVert_t *a=t->verts+p; vertex(v+k,a->xyz,a->st,a->lightmap,diffuse,light);
                VectorCopy(a->normal,v[k].normal);
            }
            AliceMetalTriangle(v,0,0);
        }
    } else if (*s->data==SF_GRID) {
        srfGridMesh_t *g=(void *)s->data;
        int w=g->width, offsets[]={0,w,w+1, 0,w+1,1};
        for (int y=0;y<g->height-1;y++) for (int x=0;x<w-1;x++) {
            for (int k=0;k<6;k++) {
                drawVert_t *a=&g->verts[y*w+x+offsets[k]];
                vertex(v+k%3,a->xyz,a->st,a->lightmap,diffuse,light);
                VectorCopy(a->normal,v[k%3].normal);
                if (k%3==2) AliceMetalTriangle(v,0,0);
            }
        }
    }
}
static int buildScene(void) {
#ifdef __EMSCRIPTEN__
    // Material maps are reconstructed on demand from the engine's own uploads.
    ultraMaterials=1;
#else
    ultraMaterials=!Q_stricmp(gameFolder->string,"ultra");
#endif
    if (relief && !ultraMaterials) ri.Printf(PRINT_WARNING,"Relief needs +set fs_game ultra and tools/relief.py; keeping existing surfaces.\n");
    if (!AliceMetalBegin(ultraMaterials,geometry,relief,lighting,bloom,motes)) return -1;
    memset(staticLayer,0,sizeof(staticLayer)); numMovingLayers=0;
    bmodel_t *world=&tr.world->bmodels[0];
    unsigned candidates=0, luminous=0;
    for (int i=0;i<world->numSurfaces;i++) {
        const msurface_t *item=world->firstSurface+i;
        emission=0;
        surface(item);
        if (definitions && definitions[item-tr.world->surfaces].lightIntensity>0) {
            candidates++; luminous+=emission!=0;
        }
    }
    if (audit) {
        for (int i=0;i<tr.numShaders;i++) if (audit[i].surfaces) auditMaterial(tr.shaders[i],"world");
        ri.Printf(PRINT_ALL,"MAT_AUDIT world-end %s\n",tr.world->baseName);
    }
    if (cloudDome) ri.Printf(PRINT_ALL,"Metal sky: %s, %d cloud stages at height %.0f\n",cloudDome->name,cloudDome->numUnfoggedPasses,cloudDome->sky.cloudHeight);
    ri.Printf(PRINT_ALL,"Metal sources: %d lights, %u static candidates, %u radiating surfaces\n",
              tr.numSLights,candidates,luminous);
    for (int i=0;i<tr.numSLights;i++) {
        const spherel_t *l=tr.sLights+i;
        AliceLight a;
        VectorCopy(l->origin,a.position); VectorCopy(l->color,a.color); VectorCopy(l->spot_dir,a.direction);
        a.intensity=l->intensity; a.falloff=l->falloff; a.radius=l->spot_light ? l->spot_radiusbydistance : 0;
        AliceMetalLight(&a);
    }
    for (int i=1;i<tr.world->numfogs;i++) {
        const fog_t *fog=tr.world->fogs+i;
        if (fog->parms.depthForOpaque<=0) continue;
        AliceMedium medium={0};
        VectorCopy(fog->bounds[0],medium.lo); VectorCopy(fog->bounds[1],medium.hi);
        VectorCopy(fog->parms.color,medium.fog); medium.fog[3]=3.f/fog->parms.depthForOpaque;
        AliceMetalFog(&medium);
    }
    ri.Printf(PRINT_ALL,"Metal scene: %u animated textures, %d fog volumes\n",numAnimations,tr.world->numfogs-1);
    AliceEnvironment env={0}; AliceGetEnvironment(&env);
    const int *bounds=tr.world->lightGridBounds;
    int n=bounds[0]*bounds[1]*bounds[2],valid=0;
    if (tr.world->lightGridData) for (int i=0;i<n;i++) {
        const byte *grid=tr.world->lightGridData+8*i;
        if (grid[0]+grid[1]+grid[2]==0) continue;
        for (int c=0;c<3;c++) env.grid[c]+=grid[c]/255.f;
        valid++;
    }
    if (valid) VectorScale(env.grid,1.f/valid,env.grid);
    return AliceMetalBuild(&env,tr.world->baseName,Com_GetMyGamesPath()) ? 1 : -1;
}
// Prefer the BSP's per-leaf potential lights. Boundary centroids in solid leaves
// have no list, so fall back to all sources. The GPU tests actual visibility.
void AliceLightList(const float *p,unsigned ids[8]) {
    const mnode_t *leaf=R_PointInLeaf(p);
    int count=leaf->numlights ? leaf->numlights : tr.numSLights;
    float weights[8]={0}; memset(ids,255,8*sizeof(*ids));
    for (int i=0;i<count;i++) {
        const spherel_t *l=leaf->numlights ? leaf->lights[i] : tr.sLights+i;
        vec3_t delta; VectorSubtract(p,l->origin,delta);
        float weight=fabsf(l->intensity)*30000.f/fmaxf(16,DotProduct(delta,delta));
        if (weight<1 || weight<=weights[7]) continue;
        if (l->spot_light && DotProduct(delta,l->spot_dir)<=0) continue;
        int j=7;
        while (j>0 && weight>weights[j-1]) { weights[j]=weights[j-1]; ids[j]=ids[j-1]; j--; }
        weights[j]=weight; ids[j]=(unsigned)(l-tr.sLights);
    }
}
void AliceSceneStart(void) {
    collecting=0;
    int sky=backEnd.viewParms.isSkyView;
#ifdef __EMSCRIPTEN__
    // Preserve the actual animated portal sky in the raster background.
    const viewParms_t *view=&backEnd.viewParms;
    if (!WebUltra(-1) || sky || view->viewportX || view->viewportY ||
        view->viewportWidth!=glConfig.vidWidth || view->viewportHeight!=glConfig.vidHeight) return;
#endif
    if (!aliceNative || !mode || mode->integer<=0 || ready<0 || backEnd.viewParms.isPortal || (sky && mode->integer<9) || !tr.world ||
        !tr.world->bmodels || backEnd.refdef.rdflags & RDF_NOWORLDMODEL) return;
    if (!ready) ready=buildScene();
    if (ready<0) { ri.Printf(PRINT_WARNING,"RT unavailable: keeping native raster for this map.\n"); return; }
    if (sky) { AliceMetalSkyStart(); collecting=2; return; }
    collecting=1;
    if (geometry) AliceMetalCamera(backEnd.refdef.vieworg,.5f*backEnd.viewParms.viewportHeight*
                                   fabsf(backEnd.viewParms.projectionMatrix[5]));
    for (unsigned j=0;j<numMovingLayers;j++) {
        AliceLayers l={0};
        if (evaluateLayers(&movingLayers[j].plan,&l,movingLayers[j].cutoff,0)) AliceMetalUpdateLayer(movingLayers[j].id,&l);
    }
    for (unsigned j=0;j<numAnimations;j++) {
        image_t *item=currentImage(animations[j].bundle);
        AliceMetalAnimate(animations[j].alias,image(item,animations[j].cutoff));
    }
    for (int i=0;i<backEnd.refdef.num_dlights;i++) {
        const dlight_t *l=backEnd.refdef.dlights+i;
        AliceLight a={0};
        VectorCopy(l->origin,a.position); VectorCopy(l->color,a.color); a.intensity=l->radius;
        a.direction[1]=(l->type & additive)!=0;
        a.direction[2]=(l->type & onlylightents)!=0;
        AliceMetalLight(&a);
    }
}
int AliceSceneReplacement(void) {
    return collecting==1 && mode->integer>=9 && mode->integer<=11;
}
// The hanging lantern's single ONE+ONE stage is visible through both faces.
// Keep it out of the solid/shadow geometry, but give it subpixel coverage and
// bloom in Looking Glass. Do not steal arbitrary translucent mod shaders.
static unsigned lensPane(const shader_t *sh) {
    if (lighting!=ALICE_WONDERLAND || Q_stricmp(sh->name,"models/lantern/glass") ||
        sh->numUnfoggedPasses!=1 || !sh->stages[0]) return 0;
    shaderStage_t *stage=sh->stages[0];
    textureBundle_t *b=stage->bundle;
    if (blendOp(stage,0)!=OP_ADD || stage->rgbGen!=CGEN_IDENTITY || b->numTexMods ||
        b->numImageAnimations>1 || b->tcGen!=TCGEN_TEXTURE || stage->bundle[1].image[0]) return 0;
    return image(b->image[0],0);
}
// Only overlays need the original stage iterator in replacement modes. Do
// not draw an opaque fallback underneath the world or lit water on top of it.
int AliceSceneOverlay(const void *shader,int entity) {
    const shader_t *sh=shader;
    if (!sh || sh->isSky || sh->isPortalSky || sh==tr.shadowShader || sh==tr.projectionShadowShader) return 0;
    if (entity!=ENTITYNUM_WORLD) {
        const refEntity_t *e=&backEnd.refdef.entities[entity].e;
        if (e->reType!=RT_MODEL || (e->renderfx&RF_DEPTHHACK)) return 1;
        if (lensPane(sh)) return 0;
    }
    int overlay=!material(sh,NULL,NULL) && sh->sort>SS_OPAQUE && !(sh->surfaceFlags&SURF_NODRAW);
    if (audit && overlay && sh->explicitlyDefined && !(audit[sh->index].seen&4)) {
        audit[sh->index].seen|=4;
        ri.Printf(PRINT_ALL,"MAT_AUDIT overlay %s\n",sh->name);
    }
    return overlay;
}
void AliceSceneBatch(void) {
    if (!collecting || backEnd.projection2D || !backEnd.currentEntity || !tess.shader) return;
    const trRefEntity_t *ent=backEnd.currentEntity;
    int world=ent==&tr.worldEntity;
    if (world ? !tess.shader->numDeforms : ent->e.reType!=RT_MODEL || (ent->e.renderfx & RF_DEPTHHACK)) return;
    unsigned diffuse,light;
    unsigned pane=collecting==1 && !world ? lensPane(tess.shader) : 0;
    if (pane) {
        // Off-camera glass still anchors a halo crossing the view edge.
        diffuse=pane; light=emission=flags=layers=0;
        tile[0]=tile[1]=1; scroll[0]=scroll[1]=0;
    } else if (collecting==2) {
        if (world || !(ent->e.renderfx&RF_SKYENTITY) || !tess.shader->stages[0]) return;
        diffuse=image(currentImage(tess.shader->stages[0]->bundle),0);
        if (!diffuse) return;
        layers=skyLayers(tess.shader); tile[0]=tile[1]=1; scroll[0]=scroll[1]=0;
        light=emission=0; flags=8192|1024; // sky-camera geometry, never a world occluder
    } else if (!material(tess.shader,&diffuse,&light)) return;
    if (!pane && audit && collecting==1 && tess.shader->explicitlyDefined) {
        MaterialAudit *a=audit+tess.shader->index;
        unsigned bit=world ? 1 : 2;
        if (!(a->seen&bit)) {
            a->seen|=bit;
            auditMaterial(tess.shader,world ? "deform" : "posed");
            ri.Printf(PRINT_ALL,"MAT_AUDIT emission %s %s\n",tess.shader->name,
                      layers && emission ? "layered" : emission ? "constant" : "none");
        }
    }
    flags|=512; // dynamic geometry; motion comes from the previous posed mesh
    if (aliceRayTess) {
        flags|=1024; // secondary intersections only; never replace the visible G-buffer
        if (aliceRayTess==1) culledMesh+=tess.numIndexes/3;
        else culledBrush+=tess.numIndexes/3;
    }
    unsigned key=1u+((unsigned)ent->e.entityNumber<<16)+(unsigned)tess.shader->index;
    // TIKI (including skeletons) and MD3 always fill posed normals. Brush
    // models follow the ordinary shader-dependent tessellation contract.
    int model=!pane && geometry && collecting==1 && !world && !tess.shader->numDeforms &&
              !(flags&(511|2048|4096)) && tess.numVertexes>0 &&
              R_GetModelByHandle(ent->e.hModel)->type!=MOD_BRUSH && !r_skelsubdivision->integer;
    AliceVertex *mesh=model ? AliceMetalVertices(tess.numVertexes) : NULL;
    AliceVertex tri[3];
    int count=model ? tess.numVertexes : tess.numIndexes;
    for (int j=0;j<count;j++) {
        int i=model ? j : tess.indexes[j]; if ((unsigned)i>=tess.numVertexes) return;
        AliceVertex *v=model ? mesh+j : tri+j%3;
        const float *p=tess.xyz[i]; vec3_t pos;
        if (world) { VectorCopy(p,pos); }
        else for (int c=0;c<3;c++) pos[c]=backEnd.or.origin[c]+p[0]*backEnd.or.axis[0][c]
                                  +p[1]*backEnd.or.axis[1][c]+p[2]*backEnd.or.axis[2][c];
        vertex(v,pos,tess.texCoords[i][0],tess.texCoords[i][1],diffuse,light);
        if (layers && collecting==1) {
            // Turbulence needs posed model coordinates, not world translation.
            v->scroll[0]=(p[0]+p[2])/1024.f; v->scroll[1]=p[1]/1024.f;
        }
        if (model || tess.shader->needsNormal || tess.shader->needsLighting || tr.refdef.num_dlights) {
            const float *n=tess.normal[i];
            if (world) { VectorCopy(n,v->normal); }
            else for (int c=0;c<3;c++) v->normal[c]=n[0]*backEnd.or.axis[0][c]
                +n[1]*backEnd.or.axis[1][c]+n[2]*backEnd.or.axis[2][c];
        }
        if (!model && j%3==2) {
            if (pane) AliceMetalPane(tri,key); else AliceMetalTriangle(tri,key,j/3);
        }
    }
    if (model) AliceMetalSurface(tess.indexes,tess.numIndexes,key,NULL,tess.shader->name);
}
static void addCulled(void) {
    viewParms_t *view=&backEnd.viewParms;
    trRefEntity_t *entity=backEnd.currentEntity;
    orientationr_t orientation=backEnd.or;
    float time=backEnd.refdef.floatTime;
    culledMesh=culledBrush=0;
    for (int i=0;i<view->numRaySurfaces;i++) {
        raySurface_t *item=view->raySurfaces+i;
        surfaceType_t type=*item->surface;
        backEnd.currentEntity=backEnd.refdef.entities+item->entity;
        backEnd.refdef.floatTime=time-backEnd.currentEntity->e.shaderTime;
        R_RotateForEntity(backEnd.currentEntity,view,&backEnd.or);
        aliceRayTess=(type==SF_FACE || type==SF_GRID || type==SF_TRIANGLES) ? 2 : 1;
        RB_BeginSurface(item->shader,0);
        rb_surfaceTable[type](item->surface);
        RB_EndSurface();
    }
    aliceRayTess=0;
    backEnd.currentEntity=entity; backEnd.or=orientation; backEnd.refdef.floatTime=time;
    int seen=(culledMesh ? 1 : 0)|(culledBrush ? 2 : 0);
    if (seen&~reported) {
        ri.Printf(PRINT_ALL,"Metal RT offscreen: %u model, %u brush triangles\n",culledMesh,culledBrush);
        reported|=seen;
    }
}
int AliceSceneDraw(void) {
    if (!collecting) return 0;
    if (collecting==2) { collecting=0; return 0; }
    if (backEnd.viewParms.numRaySurfaces) addCulled();
    collecting=0;
    viewParms_t *p=&backEnd.viewParms;
    AliceView v={0};
    memcpy(v.projection,p->projectionMatrix,sizeof(v.projection));
    memcpy(v.view,p->world.modelMatrix,sizeof(v.view));
    VectorCopy(backEnd.refdef.vieworg,v.eye);
    v.x=p->viewportX; v.y=p->viewportY;
    v.width=p->viewportWidth; v.height=p->viewportHeight;
    v.history=history->integer!=0; v.audit=AliceAuditFrame();
    v.time=backEnd.refdef.floatTime; v.budgetMS=budget->value; v.samples=samples->integer;
    v.sharpness=ptSharpness->integer;
    v.localColor=ptLocalColor->integer;
    v.portrait=ptPortrait->integer;
    v.mode=mode->integer; v.gi=gi->value; v.shadow=shadows->value;
    v.reflection=reflections->value; v.ao=ao->value; v.scale=scale->value;
    if (v.mode>=9 && v.mode<=11) {
        int ref=v.mode==11;
        v.quality=!Q_stricmp(ptQuality->string,"performance") ? 0 : !Q_stricmp(ptQuality->string,"quality") ? 2 : 1;
        // Native is the Balanced integrator with a 1:1 lighting grid. Override
        // only this view, so switching back restores the user's scale/budget.
        if (!ref && !Q_stricmp(ptQuality->string,"native")) v.scale=1.f;
        v.bounces=ptBounces->integer>0 ? ptBounces->integer : ref ? 8 : v.quality+2;
        v.samples=ptSamples->integer>0 ? ptSamples->integer : ref ? 4 : 1;
        // The hidden comparison harness can sample a *single* game tick at
        // high spp, without conflating animation or prior frames with quality.
        if (ref && v.audit && ptCapture->integer>0) {
            v.samples=ptCapture->integer; v.history=0;
        }
        v.freeze=ref && ptFreeze->integer;
        v.restir=!ref && ptReSTIR->integer;
        v.denoiser=!ref && ptDenoiser->integer;
        v.unbaked=ptUnbaked->integer==2 ? 2 : ptUnbaked->integer!=0;
        if (v.mode==10) {
            v.reconstruction=v.history && v.denoiser && ptReconstruction->integer;
            v.adaptive=v.reconstruction && ptAdaptive->integer && ptSamples->integer<=0;
            // Never jitter a native visibility sample. Only the optional external
            // temporal scaler needs jitter, and it cannot run twice for a proof.
            if (!Q_stricmp(ptUpscaler->string,"metalfx")) {
                if (v.history && v.denoiser && v.unbaked!=2) v.upscaler=ALICE_METALFX;
            } else if (Q_stricmp(ptUpscaler->string,"spatial")) v.upscaler=ALICE_DETAIL;
        }
        // 25 is the engine's auto-budget sentinel. Resolve per view so switching
        // to Balanced, Quality or Native also restores that preset's budget.
        if (v.budgetMS==25 && !ref) {
            float performance=AliceUltraPreset() ? 15.f : 16.67f;
            v.budgetMS=v.quality==0 ? performance : v.quality==2 ? 45.f : 30.f;
        }
        if (p->farplane_glFog && p->farplane_distance>0) {
            VectorCopy(p->farplane_color,v.fog); v.fog[3]=p->farplane_distance;
        }
        if (cloudDome) {
            v.cloudLayers=skyLayers(cloudDome);
            v.cloudHeight=cloudDome->sky.cloudHeight;
        }
        if (backEnd.refdef.sky_portal) {
            VectorCopy(backEnd.refdef.sky_origin,v.portal); v.portal[3]=1;
            memcpy(v.skyAxis,backEnd.refdef.sky_axis,sizeof(v.skyAxis));
        }
    }
    // The hanging lantern's moving pixie is an original additive sprite.
    // Hand its pose to the lens before bloom; the game still draws the spark.
    if (lighting==ALICE_WONDERLAND && v.localColor>75 && r_drawsprites->integer) {
        for (int i=0;i<backEnd.refdef.num_sprites;i++) {
            const refSprite_t *sprite=backEnd.refdef.sprites+i;
            if (sprite->renderfx&(RF_THIRD_PERSON|RF_SKYENTITY|RF_PORTALENTITY) || sprite->scale<=0) continue;
            const model_t *model=R_GetModelByHandle(sprite->hModel);
            if (model && model->sprite && !Q_stricmp(model->sprite->shader->name,"sparkparticle"))
                AliceMetalPixie(sprite->origin);
        }
    }
    if (!AliceMetalDraw(&v)) {
        ready=-1;
        ri.Printf(PRINT_WARNING,"Metal lighting unavailable: using native raster.\n");
        return 0;
    }
    return 1;
}
