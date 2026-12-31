// Single-player host inside a dedicated worker. No browser thread ever waits
// for a frame, a PK3 seek or a level transition.
#include <emscripten/emscripten.h>
#include <dirent.h>
#include <sys/stat.h>
#include "tr_local.h"
#include "keycodes.h"
#include "client.h"
#include "server.h"
#include "bg_public.h"
#include "snd_public.h"
#include "scene.h"

extern game_export_t *GetGameAPI(game_import_t *);
extern clientGameExport_t *GetCGameAPI(void);
void *Sys_GetGameAPI(void *in) { return GetGameAPI(in); }
void *Sys_GetCGameAPI(void) { return GetCGameAPI(); }
// Emscripten loads the two site modules once. The engine calls their
// Shutdown/Init hooks on transitions; they are not files in the game data.
void Sys_UnloadGame(void) {}
void Sys_UnloadCGame(void) {}

int g_bIsBigSuspended;
resolution_t g_ValidResolutions[MAX_VALID_RESOLUTIONS] = {{960,540},{1280,720},{1600,900},{1920,1080}};
int g_NumValidRes=4, g_NumValidFreq=1;
int g_ValidFrequencies[MAX_VALID_FREQUENCIES]={60};
static int stopped;
static double away, suspended;
void Sys_Error(const char *fmt,...) {
    char text[1024]; va_list ap;
    va_start(ap,fmt); vsnprintf(text,sizeof(text),fmt,ap); va_end(ap);
    EM_ASM({throw Error(UTF8ToString($0));},text);
    abort();
}
void Sys_Print(const char *s) { fputs(s,stdout); }
void Sys_DebugPrint(const char *s) { fputs(s,stderr); }
int Sys_Milliseconds(void) { return 1+(int)((suspended ? suspended : emscripten_get_now())-away); }
void Sys_Sleep(int ms) {}
void Sys_Quit(void) { stopped=1; }
void Sys_Init(void) { Cvar_Get("arch",CPUSTRING,CVAR_ROM); }
char *Sys_DefaultBasePath(void) { return "/game"; }
char *Sys_DefaultCDPath(void) { return ""; }
const char *Com_GetMyGamesPath(void) { return "/profile/"; }
void Sys_Mkdir(const char *path) { mkdir(path,0700); }
void Sys_BeginStreamedFile(fileHandle_t f, int ahead) {} // PK3 reads are synchronous
void Sys_EndStreamedFile(fileHandle_t f) {}
int Sys_StreamedRead(void *p, int size, int count, fileHandle_t f) {
    return size > 0 ? FS_Read(p, size * count, f) / size : 0;
}
char **Sys_ListFiles(const char *dir, const char *ext, int *n) {
    *n = 0;
    // Load/Save passes save/*.ssv instead of a directory and an extension.
    char parent[MAX_OSPATH];
    const char *leaf=strrchr(dir,'/');
    if (leaf && leaf[1]=='*' && leaf[2]=='.' && (!ext || !*ext)) {
        if (leaf-dir>=sizeof(parent)) return NULL;
        memcpy(parent,dir,leaf-dir);
        parent[leaf-dir]=0;
        ext=leaf+2;
        dir=parent;
    }
    DIR *d = opendir(dir);
    if (!d) return NULL;
    char **files = NULL;
    size_t len = ext ? strlen(ext) : 0;
    struct dirent *entry;
    while ((entry = readdir(d))) {
        char *name = entry->d_name;
        if (*name == '.') continue;
        if (len && !strcmp(ext, "/")) {
            if (entry->d_type != DT_DIR) continue;
        } else if (entry->d_type == DT_DIR || (len && (strlen(name) < len ||
                   strcasecmp(name + strlen(name) - len, ext)))) continue;
        char **next = realloc(files, (*n + 2) * sizeof(*files));
        if (!next) Sys_Error("Directory list allocation failed");
        files = next;
        files[(*n)++] = strdup(name);
        files[*n] = NULL;
    }
    closedir(d);
    return files;
}
void Sys_FreeFileList(char **list) {
    if (list) for (int i=0; list[i]; ++i) free(list[i]);
    free(list);
}
char *Sys_GetWholeClipboard(void) { return NULL; }
void Sys_SetClipboard(const char *text) {}
void IN_Frame(void) {}
static sysEvent_t events[512];
static unsigned first,last,guiChanges;
static int guiRelease[5];
static void release(void) {
    first=last=guiChanges=0;
    memset(guiRelease,0,sizeof(guiRelease));
    cl.guiMouseButtons=0;
    Key_ClearStates();
    memset(cl.joystickAxis,0,sizeof(cl.joystickAxis));
    memset(cl.mouseDx,0,sizeof(cl.mouseDx));
    memset(cl.mouseDy,0,sizeof(cl.mouseDy));
}
EMSCRIPTEN_KEEPALIVE void WebFocus(int active) {
    release();
    if (!active && !suspended) suspended=emscripten_get_now();
    if (active && suspended) { away+=emscripten_get_now()-suspended; suspended=0; }
}
// Report actual playback, not every frame without a valid player snapshot.
// STAT_CINEMATIC bit 1 alone means an actor camera, not a scripted scene.
static int playback(void) {
    if (cls.state==CA_CINEMATIC) return 64;
    if (cls.state==CA_ACTIVE && cl.snap.valid && (cl.snap.ps.stats[STAT_CINEMATIC]&1)) return 8;
    return 0;
}
EMSCRIPTEN_KEEPALIVE void WebInput(int type,int a,int b) {
    if (!type) { release(); return; }
    if (suspended || stopped) return;
    if (type==6) { // Space pressed while the browser was showing a cinematic
        // The worker can be a frame ahead. Never turn a late skip into a menu
        // or a jump. Use the existing skip command for scripted scenes: two
        // Escapes close together would instead trigger the game's pause menu.
        if (a!=playback() || UI_MenuActive() || UI_ConsoleActive()) return;
        if (a==8) Cbuf_AddText("skipcinematic\n");
        if (a==64) {
            WebInput(SE_KEY,K_ESCAPE,1);
            WebInput(SE_KEY,K_ESCAPE,0);
        }
        return;
    }
    if (type==5) { // absolute canvas coordinates in the original menu
        if (!in_guimouse) return;
        type=SE_MOUSE; a-=cl.guiMouseX; b-=cl.guiMouseY;
    }
    if (type==SE_KEY && (a<1 || a>=K_LAST_KEY)) return;
    if (type==SE_MOUSE && first!=last) {
        sysEvent_t *prev=&events[(last-1)%512];
        if (prev->evType==SE_MOUSE) {
            if (in_guimouse) prev->evValue=prev->evValue2=0;
            prev->evValue+=a; prev->evValue2+=b; return;
        }
    }
    if (last-first==512) release();
    events[last++%512]=(sysEvent_t){.evTime=Sys_Milliseconds(),.evType=type,.evValue=a,.evValue2=b};
}
sysEvent_t Sys_GetEvent(void) {
    if (first!=last) {
        sysEvent_t ev=events[first%512];
        // The menu polls button state once, even though Com_Frame drains
        // events twice. Don't collapse a down/up pair into an invisible tap.
        if (in_guimouse && ev.evType==SE_MOUSE && (ev.evValue || ev.evValue2)) guiChanges|=32;
        if (in_guimouse && ev.evType==SE_KEY && ev.evValue>=K_MOUSE1 && ev.evValue<=K_MOUSE5) {
            int i=ev.evValue-K_MOUSE1, now=Sys_Milliseconds();
            unsigned bit=1u<<i;
            if ((guiChanges & (bit|32u)) || (!ev.evValue2 && now<guiRelease[i]))
                return (sysEvent_t){.evTime=now};
            guiChanges|=bit;
            if (ev.evValue2) guiRelease[i]=now+50;
        }
        first++;
        return ev;
    }
    return (sysEvent_t){.evTime=Sys_Milliseconds()};
}
// Keep -1 (Auto) in the profile and menu. Resolve it only at the point
// where the renderer needs a real size, including after a display change.
static int displayMode=1;
static int effectiveMode(int mode) {
    return mode>=0 && mode<g_NumValidRes ? mode : displayMode;
}
qboolean GLimp_ChangeMode(int mode) {
    mode=effectiveMode(mode);
    glConfig.vidWidth=g_ValidResolutions[mode].width;
    glConfig.vidHeight=g_ValidResolutions[mode].height;
    glConfig.windowAspect=(float)glConfig.vidWidth/glConfig.vidHeight;
    glConfig.wideScreen=qtrue;
    AliceRasterSize(glConfig.vidWidth,glConfig.vidHeight,glConfig.vidWidth,glConfig.vidHeight);
    return qtrue;
}
qboolean GLimp_ChangeFullscreen(qboolean full) {
    // Only the page, in a real user gesture, may request browser fullscreen.
    glConfig.isFullscreen=full;
    return qtrue;
}
void GLimp_Init(void) {
    GLimp_ChangeMode(r_mode->integer);
    GLimp_ChangeFullscreen(r_fullscreen->integer ? qtrue : qfalse);
    glConfig.driverType=GLDRV_ICD; glConfig.hardwareType=GLHW_GENERIC;
    glConfig.colorBits=24; glConfig.depthBits=24; glConfig.stencilBits=8; glConfig.displayFrequency=60;
    Q_strncpyz(glConfig.vendor_string,"Browser",sizeof(glConfig.vendor_string));
    Q_strncpyz(glConfig.renderer_string,"WebGPU",sizeof(glConfig.renderer_string));
    Q_strncpyz(glConfig.version_string,"WebGPU",sizeof(glConfig.version_string));
    glConfig.maxActiveTextures=2;
    qglMultiTexCoord2fARB=arMultiTexCoord2f; qglActiveTextureARB=arActiveTexture;
    qglClientActiveTextureARB=arClientActiveTexture; qglTextureEnvCombineExists=1;
    qglTextureNonPowerOfTwoExists=1; qglMaxTextureAnisotropy=4;
    qglBindFramebuffer=NULL;
}
void GLimp_EndFrame(void) {
    // Use one full-size title, menu or console even when comparing the world.
    WebPresent(cl.snap.valid && !in_guimouse && !UI_MenuActive() && !UI_ConsoleActive());
}
void GLimp_Shutdown(void) { AliceRasterStop(); }
qboolean GLimp_SpawnRenderThread(void (*fn)(void)) { return qfalse; }
void *GLimp_RendererSleep(void) { return NULL; }
void GLimp_FrontEndSleep(void) {}
void GLimp_WakeRenderer(void *p) { Sys_Error("Unexpected SMP render call"); }
void GLimp_Suspend(void) {}
void GLimp_Resume(void) {}
void GLimp_LogComment(char *s) {}
void GLimp_SetGamma(unsigned char r[256], unsigned char g[256], unsigned char b[256]) {} // software gamma
// Local gameplay uses net_chan.c's loopback transport only.
void NET_Sleep(int ms) { Sys_Sleep(ms); }
void Sys_SendPacket(int len,const void *data,netadr_t to) {}
qboolean Sys_StringToAdr(const char *s,netadr_t *a) { return qfalse; }
qboolean Sys_IsLANAddress(netadr_t a) { return a.type==NA_LOOPBACK; }
// No registry, Windows launcher, achievement provider or native console.
qboolean LoadRegistryInfo(qboolean u,const char *k,void *v,unsigned long *size) { return qfalse; }
qboolean SaveRegistryInfo(qboolean u,const char *k,void *v,unsigned long size) { return qfalse; }
void Sys_BeginProfiling(void) {}
void Sys_ShowConsole(int l,qboolean q) {}
void Sys_UnlockAchievement(int a) {}
void Sys_ShellOpen(const char *file,const char *params) { Sys_Print("External launch disabled.\n"); }
void Sys_SaveMemoryFile(const char *name,const void *buf,int n) {
    if (!name || strstr(name,"..") || *name=='/' || n<0) return;
    char path[MAX_OSPATH]; snprintf(path,sizeof(path),"/profile/%s",name);
    FILE *f=fopen(path,"wb");
    if (!f) { Sys_Print("Could not save profile file.\n"); return; }
    if (fwrite(buf,1,n,f)!=(size_t)n) Sys_Print("Incomplete profile write.\n");
    fclose(f);
}
void Sys_SaveConfigFile(const void *p,int n) { Sys_SaveMemoryFile("config.cfg",p,n); }
// The PC menu normally latches r_mode for a full vid_restart. Stage both
// lists instead so Cancel never reloads a level or changes the live view.
static void videoMenu(void) {
    if (Cmd_Argc()==1) {
        Cvar_SetValue("ui_webGraphics",WebUltra(-1));
        Cvar_SetValue("ui_webResolution",r_mode->integer);
    } else if (!strcmp(Cmd_Argv(1),"apply")) {
        WebUltra(Cvar_VariableIntegerValue("ui_webGraphics"));
        Cvar_SetValue("r_mode",Cvar_VariableIntegerValue("ui_webResolution"));
    }
}
extern qboolean CL_SetVidMode(int mode);
EMSCRIPTEN_KEEPALIVE int WebResolution(int choice,int display) {
    if (display>=0 && display<g_NumValidRes) displayMode=display;
    if (choice>=-1 && choice<g_NumValidRes) {
        Cvar_SetValue("r_mode",choice);
        Cvar_SetValue("ui_webResolution",choice);
    }
    // Run between frames, not while the UI is handling an Apply click.
    // CL_SetVidMode also refreshes cgame, HUD and menu coordinate systems.
    int mode=effectiveMode(r_mode->integer);
    resolution_t target=g_ValidResolutions[mode];
    if (glConfig.vidWidth!=target.width || glConfig.vidHeight!=target.height) CL_SetVidMode(mode);
    return r_mode->integer==mode ? mode : -1;
}
EMSCRIPTEN_KEEPALIVE void WebStart(int choice,int display) {
    setvbuf(stdout,NULL,_IONBF,0);
    Sys_Mkdir("/profile/" SAVEGAME_DIRECTORY);
    // Match --ultra. r_webUltra controls whether the replacement runs; the
    // base filesystem remains stock, including while comparing the two views.
    if (display>=0 && display<g_NumValidRes) displayMode=display;
    char cmd[256];
    snprintf(cmd,sizeof(cmd),"+set ui_console 1 +set r_metal 10 +set r_ptGeometry ultra "
             "+set r_ptLighting wonderland +set r_ptRelief traced +set r_ptLocalColor 100 "
             "+set r_ptPortrait 100 +set r_mode %d",choice);
    Com_Init(cmd);
    r_mode->flags &= ~CVAR_LATCH;
    Cmd_AddCommand("web_video",videoMenu);
    S_Init(qtrue);
}
EMSCRIPTEN_KEEPALIVE int WebFrame(void) {
    guiChanges=0;
    if (!stopped && !suspended) Com_Frame();
    if (stopped) return -1;
    return (UI_MenuActive()?1:0) | (UI_ConsoleActive()?2:0) | (cl.snap.valid?4:0) |
        playback() | (in_guimouse?16:0) | (UI_TitleMenuActive()?32:0);
}
