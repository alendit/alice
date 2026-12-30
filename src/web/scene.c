// Translate the engine's *loaded* world. No second BSP reader, map name
// assumptions or separate animation clock. See also mac/scene.c.
#include "tr_local.h"
#include "scene.h"
#include <emscripten/emscripten.h>

static cvar_t *ultra;
static int active;
static unsigned image,flags;
static int pane;
static float housing[MAX_MAP_SPHERE_LIGHTS][4];
static WebLight points[MAX_MAP_SPHERE_LIGHTS];
static int count;

EMSCRIPTEN_KEEPALIVE int WebUltra(int value) {
    if (!ultra) ultra=ri.Cvar_Get("r_webUltra","1",CVAR_ARCHIVE);
    // Original, Enhanced, or both. A comparison still has just one live scene.
    if (value>=0 && value<=2) ri.Cvar_Set("r_webUltra",value==2?"2":value?"1":"0");
    return ultra->integer==2?2:ultra->integer!=0;
}

static image_t *paint(const shader_t *sh) {
    if (!sh || sh->isSky || sh->isPortalSky || (sh->surfaceFlags&SURF_NODRAW)) return NULL;
    for (int j=0;j<sh->numUnfoggedPasses;j++) {
        shaderStage_t *s=sh->stages[j];
        if (!s || s->isDetail) continue;
        for (int k=0;k<NUM_TEXTURE_BUNDLES;k++) {
            textureBundle_t *b=s->bundle+k;
            if (!b->image[0] || b->isLightmap || b->image[0]->imgName[0]=='*') continue;
            if (!active || b->numImageAnimations<2 || !backEnd.currentEntity) return b->image[0];
            // Same phase as R_BindAnimatedImage: select the live frame, not
            // just frame zero, when requesting neural reconstruction.
            int frame=b->frameFromEntity?backEnd.currentEntity->e.frame:
                myftol(backEnd.refdef.floatTime*b->imageAnimationSpeed*FUNCTABLE_SIZE)>>FUNCTABLE_SIZE2;
            if (frame<0) frame=0;
            if (b->flags&BUNDLE_ANIMATE_ONCE) {
                if (frame>=b->numImageAnimations) frame=b->numImageAnimations-1;
            } else frame%=b->numImageAnimations;
            return b->image[frame];
        }
    }
    return NULL;
}
static int solid(const shader_t *sh) {
    if (!sh->stages[0] || sh->contentFlags&CONTENTS_WATER) return 0;
    unsigned bits=sh->stages[0]->stateBits;
    return sh->sort==SS_OPAQUE || (sh->sort==SS_SEE_THROUGH && (bits&GLS_DEPTHMASK_TRUE));
}
static unsigned cutout(const shader_t *sh) {
    unsigned bits=sh->stages[0]->stateBits;
    switch (bits&GLS_ATEST_BITS) {
        case GLS_ATEST_GT_0: return 1;
        case GLS_ATEST_LT_80: return 128|256;
        case GLS_ATEST_GE_80: return 128;
    }
    unsigned ref=(bits&GLS_ATEST_REF_BITS)>>GLS_ATEST_REF_SHIFT;
    return ref && ((bits>>GLS_ATEST_FUNC_SHIFT)&15)==ATEST_FUNC_LESS ? ref|256 : ref;
}
static void facet(const drawVert_t *a,const drawVert_t *b,const drawVert_t *c) {
    WebTriangle(a->xyz,b->xyz,c->xyz,a->st,b->st,c->st,image,flags);
}
static void surface(const msurface_t *s,const dlightdef_t *def) {
    image_t *im=paint(s->shader);
    if (!im || !s->data || s->shader->numDeforms || !solid(s->shader)) return;
    image=im->texnum; flags=cutout(s->shader);
    if (def && def->lightIntensity>0) {
        // Keep emission separate from the receiver's albedo at a bounce.
        for (int i=0;i<3;i++) flags|=(unsigned)(fminf(1,fmaxf(0,def->lightColor[i]*
            sqrtf(def->lightIntensity/400.f)))*127)<<(9+7*i);
    }
    if (*s->data==SF_FACE) {
        srfSurfaceFace_t *f=(void *)s->data;
        int *idx=(int *)((byte *)f+f->ofsIndices);
        for (int j=0;j+2<f->numIndices;j+=3) {
            const float *a=f->points[idx[j]],*b=f->points[idx[j+1]],*c=f->points[idx[j+2]];
            WebTriangle(a,b,c,a+3,b+3,c+3,image,flags);
        }
    } else if (*s->data==SF_TRIANGLES) {
        srfTriangles_t *t=(void *)s->data;
        for (int j=0;j+2<t->numIndexes;j+=3) {
            int *p=t->indexes+j;
            facet(t->verts+p[0],t->verts+p[1],t->verts+p[2]);
        }
    } else if (*s->data==SF_GRID) {
        srfGridMesh_t *g=(void *)s->data;
        int w=g->width;
        for (int y=0;y<g->height-1;y++) for (int x=0;x<w-1;x++) {
            drawVert_t *v=g->verts+y*w+x;
            facet(v,v+w,v+w+1); facet(v,v+w+1,v+1);
        }
    }
}
void WebWorld(const void *defs,int size) {
    ultra=ri.Cvar_Get("r_webUltra","1",CVAR_ARCHIVE);
    active=0;
    const dlightdef_t *sources=size==tr.world->numsurfaces*sizeof(dlightdef_t)?defs:NULL;
    bmodel_t *world=tr.world->bmodels;
    WebBeginRays();
    for (int i=0;i<world->numSurfaces;i++) {
        const msurface_t *s=world->firstSurface+i;
        surface(s,sources?sources+(s-tr.world->surfaces):NULL);
    }
    count=tr.numSLights;
    for (int i=0;i<count;i++) {
        const spherel_t *l=tr.sLights+i;
        WebLight *p=points+i;
        VectorCopy(l->origin,p->pos); p->pos[3]=l->intensity;
        VectorCopy(l->color,p->rgb); p->rgb[3]=l->falloff;
        VectorCopy(l->spot_dir,p->spot); p->spot[3]=l->spot_light?l->spot_radiusbydistance:0;
    }
    WebStatic(points,count);
}
void WebView(void) {
    viewParms_t *v=&backEnd.viewParms;
    active=ultra && ultra->integer && tr.world && !v->isPortal && !v->isSkyView &&
        !(backEnd.refdef.rdflags&RDF_NOWORLDMODEL) && !v->viewportX && !v->viewportY &&
        v->viewportWidth==glConfig.vidWidth && v->viewportHeight==glConfig.vidHeight;
    if (!active) return;
    memset(housing,0,sizeof(housing[0])*count);
    WebBasis(v->world.modelMatrix);
    WebBeginRays();
}
void WebMaterial(void) {
    if (!active) return;
    const shader_t *sh=tess.shader;
    image_t *im=paint(sh);
    image=0; pane=0;
    int world=backEnd.currentEntity==&tr.worldEntity;
    if (!im || !backEnd.currentEntity || (!world && (backEnd.currentEntity->e.reType!=RT_MODEL ||
        backEnd.currentEntity->e.renderfx&RF_DEPTHHACK))) {
        WebPaint(0,0,0,0);return;
    }
    // Same additive glass *shader* as the native lens. The light must also
    // fall inside the actual posed glass, never just be yellow or nearby.
    pane=!world && sh->numUnfoggedPasses==1 && !Q_stricmp(sh->name,"models/lantern/glass") &&
         (sh->stages[0]->stateBits&(GLS_SRCBLEND_BITS|GLS_DSTBLEND_BITS))==(GLS_SRCBLEND_ONE|GLS_DSTBLEND_ONE);
    int receiver=solid(sh);
    if (receiver && (!world || sh->numDeforms)) {image=im->texnum;flags=cutout(sh);}
    // Use authored physical types, not light hue, map or texture names. An
    // environment-map stage is evidence of a deliberately polished surface.
    int metal=sh->surfaceFlags&(SURF_TYPE_METAL|SURF_TYPE_GRILL),env=0;
    // Only opaque, fixed UV world paint can follow the previous camera.
    // IDs 3..1538 fit exactly in the half-float position buffer. Keep 1 for
    // untracked world surfaces, 2 for actors and 0 for non-receivers.
    int stable=world && sh->sort==SS_OPAQUE && !sh->numDeforms && !cutout(sh);
    for (int j=0;j<sh->numUnfoggedPasses;j++) if (sh->stages[j]) {
        for (int k=0;k<NUM_TEXTURE_BUNDLES;k++) {
            const textureBundle_t *b=sh->stages[j]->bundle+k;
            if (!b->image[0] || b->isLightmap) continue;
            env|=b->tcGen==TCGEN_ENVIRONMENT_MAPPED;
            if (b->numImageAnimations>1 || b->frameFromEntity || b->tcGen!=TCGEN_TEXTURE) stable=0;
            // Fixed transforms (especially tiled detail) don't animate UVs.
            for (int m=0;m<b->numTexMods;m++) {
                texMod_t type=b->texMods[m].type;
                if (type!=TMOD_NONE && type!=TMOD_SCALE && type!=TMOD_TRANSFORM && type!=TMOD_OFFSET)
                    stable=0;
            }
        }
    }
    float r=env?.23f:metal?.41f:sh->surfaceFlags&SURF_TYPE_WOOD?.68f:world?.82f:.89f;
    int kind=stable?3+(int)im->texnum-1024:world?1:2;
    WebPaint(pane?-1:receiver?kind:0,r,metal?.68f:env?.42f:0,im->texnum);
}
static void matchPane(void) {
    vec3_t lo,hi,p,mid;
    ClearBounds(lo,hi);
    for (int j=0;j<tess.numVertexes;j++) {
        const float *q=tess.xyz[j];
        for (int c=0;c<3;c++) p[c]=backEnd.or.origin[c]+q[0]*backEnd.or.axis[0][c]+
                              q[1]*backEnd.or.axis[1][c]+q[2]*backEnd.or.axis[2][c];
        AddPointToBounds(p,lo,hi);
    }
    VectorAdd(lo,hi,mid);VectorScale(mid,.5f,mid);
    VectorSubtract(hi,mid,p);
    float radius=VectorLength(p),best=radius*radius;
    int found=-1;
    for (int j=0;j<count;j++) {
        if (points[j].pos[3]<=0 || points[j].spot[3]!=0) continue;
        VectorSubtract(points[j].pos,mid,p);
        float d=DotProduct(p,p);
        if (d<best) {found=j;best=d;}
    }
    if (found>=0) {VectorCopy(mid,housing[found]);housing[found][3]=radius;}
}
void WebPose(void) {
    if (!active) return;
    if (pane && tess.numVertexes) matchPane();
    if (!image) return;
    int world=backEnd.currentEntity==&tr.worldEntity;
    // After deformation. Include posed, visible meshes and moving brush models.
    for (int j=0;j+2<tess.numIndexes;j+=3) {
        float p[3][3]; const float *uv[3];
        for (int k=0;k<3;k++) {
            int n=tess.indexes[j+k]; const float *q=tess.xyz[n];
            uv[k]=tess.texCoords[n][0];
            for (int c=0;c<3;c++) p[k][c]=world?q[c]:backEnd.or.origin[c]+
                q[0]*backEnd.or.axis[0][c]+q[1]*backEnd.or.axis[1][c]+q[2]*backEnd.or.axis[2][c];
        }
        WebTriangle(p[0],p[1],p[2],uv[0],uv[1],uv[2],image,flags);
    }
}
// A small view-local set of scattering volumes, not a limit on light transport.
// Static matched glass alone receives ornaments. Never attach them to a
// moving light, character, weapon or a backpack.
static void accents(const WebLight *moving,int num) {
    enum { LIMIT=10 };
    struct Accent {float sphere[4],color[4],params[4],pixie[4];} picks[LIMIT]={0};
    float scores[LIMIT]={0};int used=0;
    for (int i=0;i<count+num;i++) {
        int dynamic=i>=count;
        const WebLight *l=dynamic?moving+i-count:points+i;
        if (l->pos[3]<=0 || l->spot[3]!=0 || (dynamic && l->spot[2])) continue;
        float casing=dynamic?0:housing[i][3];
        const float *pos=casing?housing[i]:l->pos;
        float peak=fmaxf(l->rgb[0],fmaxf(l->rgb[1],l->rgb[2]));
        float low=fminf(l->rgb[0],fminf(l->rgb[1],l->rgb[2]));
        if (peak<.035f || (!dynamic && !casing && low>.75f*peak)) continue;
        float radius=fminf(146,fmaxf(40,12*sqrtf(l->pos[3])));
        vec3_t delta;VectorSubtract(pos,backEnd.refdef.vieworg,delta);
        float dist=VectorLength(delta);
        if (dist>1100+radius || DotProduct(delta,backEnd.refdef.viewaxis[0])<-radius) continue;
        float fade=fminf(1,(1100+radius-dist)/480);
        float energy=fminf(1.3f,dynamic?peak*(l->spot[1]?1.6f:.65f):peak*sqrtf(l->pos[3])*.14f)*fade;
        float score=energy*(casing?4:1)/(160+dist);
        if (score<=scores[LIMIT-1]) continue;
        int k=LIMIT-1;
        while (k && scores[k-1]<score) {picks[k]=picks[k-1];scores[k]=scores[k-1];k--;}
        scores[k]=score;if (used<LIMIT) used++;
        struct Accent *a=picks+k;memset(a,0,sizeof(*a));
        VectorCopy(pos,a->sphere);a->sphere[3]=radius;
        VectorScale(l->rgb,1.f/peak,a->color);a->color[3]=casing;
        a->params[0]=energy;a->params[1]=dynamic;a->params[2]=(float)(((unsigned)i*2654435761u)>>16)*.000095874f;
    }
    if (r_drawsprites->integer) for (int j=0;j<backEnd.refdef.num_sprites;j++) {
        const refSprite_t *s=backEnd.refdef.sprites+j;
        if (s->renderfx&(RF_THIRD_PERSON|RF_SKYENTITY|RF_PORTALENTITY) || s->scale<=0) continue;
        const model_t *m=R_GetModelByHandle(s->hModel);
        if (!m || !m->sprite || Q_stricmp(m->sprite->shader->name,"sparkparticle")) continue;
        for (int k=0;k<used;k++) {
            struct Accent *a=picks+k;
            if (!a->color[3]) continue;
            vec3_t offset;VectorSubtract(s->origin,a->sphere,offset);
            float d=VectorLength(offset);
            if (d>=a->color[3] || (a->pixie[3] && d>a->pixie[3])) continue;
            VectorCopy(s->origin,a->pixie);a->pixie[3]=fmaxf(.001f,d);
        }
    }
    EM_ASM({Module.gpu.accents(HEAPU8,$0,$1);},picks,used);
}
void WebResolve(void) {
    if (!active) return;
    active=0;
    WebBasis(NULL);
    WebLight moving[MAX_DLIGHTS]={0};
    for (int i=0;i<backEnd.refdef.num_dlights;i++) {
        const dlight_t *l=backEnd.refdef.dlights+i;
        WebLight *p=moving+i;
        VectorCopy(l->origin,p->pos); p->pos[3]=l->radius;
        VectorCopy(l->color,p->rgb); p->spot[1]=(l->type&additive)!=0;
        p->spot[2]=(l->type&onlylightents)!=0;
    }
    viewParms_t *v=&backEnd.viewParms;
    accents(moving,backEnd.refdef.num_dlights);
    WebMoving(moving,backEnd.refdef.num_dlights,v->world.modelMatrix,v->projectionMatrix,
              backEnd.refdef.vieworg,backEnd.refdef.floatTime);
}
