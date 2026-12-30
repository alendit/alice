// Native, single-player platform layer. Keep module state isolated as in the Win32 build.
#include <SDL3/SDL.h>
#include <SDL3/SDL_metal.h>
#include <dirent.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include "tr_local.h"
#include "keycodes.h"
#include "client.h"
#include "bg_public.h"
#include "snd_public.h"
#include "metal.h"
#include "control.h"

static SDL_Window *window;
static SDL_MetalView metalView;
static SDL_GLContext context;
static char base[MAX_OSPATH], profile[MAX_OSPATH];
static void *game, *client;
static int hidden, referenceRenderer, control, ultraPreset;
int g_bIsBigSuspended;
resolution_t g_ValidResolutions[MAX_VALID_RESOLUTIONS] = {
    {640,480},{800,600},{1024,768},{1280,720},{1440,900},{1920,1080},{2560,1440}
};
int g_NumValidRes = 7, g_NumValidFreq = 1;
int g_ValidFrequencies[MAX_VALID_FREQUENCIES] = {60};

void Sys_Error(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap);
    fputc('\n', stderr);
    exit(1);
}
void Sys_Print(const char *s) { fputs(s, stdout); }
void Sys_DebugPrint(const char *s) { fputs(s, stderr); }
int Sys_Milliseconds(void) { return (int)(SDL_GetTicks() + 1); }
void Sys_Sleep(int ms) { if (ms > 0) SDL_Delay(ms); }
int AliceUltraPreset(void) { return ultraPreset; }
void Sys_Quit(void) { AliceMetalReset(); SDL_Quit(); exit(0); }
void Sys_Init(void) { Cvar_Get("arch", CPUSTRING, CVAR_ROM); }
char *Sys_DefaultBasePath(void) { return base; }
char *Sys_DefaultCDPath(void) { return ""; }
const char *Com_GetMyGamesPath(void) { return profile; }
void Sys_Mkdir(const char *path) { SDL_CreateDirectory(path); }
void Sys_BeginStreamedFile(fileHandle_t f, int ahead) {} // PK3 reads are synchronous
void Sys_EndStreamedFile(fileHandle_t f) {}
int Sys_StreamedRead(void *p, int size, int count, fileHandle_t f) {
    return size > 0 ? FS_Read(p, size * count, f) / size : 0;
}
char **Sys_ListFiles(const char *dir, const char *ext, int *n) {
    *n = 0;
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
extern int AliceModulePath(char *out,size_t cap,const char *name);
extern void AliceMovementKeys(void);
extern int AlicePressAndHold(void);
extern int AliceDataDirectory(const char *profile,int hidden,int ultra);
static void *module(void **handle, const char *name, const char *entry) {
    // Never search the PK3, game-data or working directories for executable code.
    char path[PATH_MAX];
    if (!AliceModulePath(path,sizeof(path),name)) Sys_Error("Invalid module path");
    int flags=RTLD_LOCAL | RTLD_NOW;
#if __has_feature(address_sanitizer)
    // Darwin ASan retains the global descriptors of unmapped dylibs. Keep
    // instrumented images mapped on dlclose, including across vid_restart.
    flags |= RTLD_NODELETE;
#endif
    if (!*handle) *handle = dlopen(path, flags);
    if (!*handle) Sys_Error("%s: %s", path, dlerror());
    void *sym = dlsym(*handle, entry);
    if (!sym) Sys_Error("%s: %s", entry, dlerror());
    return sym;
}
void *Sys_GetGameAPI(void *in) { return ((void *(*)(void *))module(&game,"fgame","GetGameAPI"))(in); }
void *Sys_GetCGameAPI(void) { return ((void *(*)(void))module(&client,"cgame","GetCGameAPI"))(); }
void Sys_UnloadGame(void) { if (game) dlclose(game); game=NULL; }
void Sys_UnloadCGame(void) { if (client) dlclose(client); client=NULL; }
char *Sys_GetWholeClipboard(void) {
    char *text=SDL_GetClipboardText();
    char *out=text ? CopyString(text) : NULL;
    SDL_free(text); return out;
}
void Sys_SetClipboard(const char *s) { SDL_SetClipboardText(s); }
// Called only by the focused console edit widget, never for a gameplay bind.
// Hidden test instances use a fixture, not the user's general pasteboard.
static const char *testPaste="";
int AliceClipboardLine(char *dest,int size) {
    char *clipboard=hidden ? NULL : SDL_GetClipboardText();
    const char *text=hidden ? testPaste : clipboard;
    int n=0,ok=text!=NULL;
    while (ok && *text && *text!='\r' && *text!='\n') {
        unsigned char c=*text++;
        if (c=='\t') c=' ';
        if (c<32 || c>126 || c==';' || n+1>=size) { ok=0; break; }
        dest[n++]=c;
    }
    if (ok && text[strspn(text,"\r\n")]) ok=0;
    if (ok) dest[n]=0;
    SDL_free(clipboard);
    return ok;
}
static int key(SDL_Keycode k) {
    if (k >= SDLK_F1 && k <= SDLK_F12) return K_F1 + (k-SDLK_F1);
    switch (k) {
    case SDLK_LSHIFT: case SDLK_RSHIFT: return K_SHIFT;
    case SDLK_LCTRL: case SDLK_RCTRL: return K_CTRL;
    case SDLK_LALT: case SDLK_RALT: return K_ALT;
    case SDLK_UP: return K_UPARROW;
    case SDLK_DOWN: return K_DOWNARROW;
    case SDLK_LEFT: return K_LEFTARROW;
    case SDLK_RIGHT: return K_RIGHTARROW;
    case SDLK_HOME: return K_HOME;
    case SDLK_END: return K_END;
    case SDLK_PAGEUP: return K_PGUP;
    case SDLK_PAGEDOWN: return K_PGDN;
    case SDLK_INSERT: return K_INS;
    case SDLK_BACKSPACE: return K_BACKSPACE;
    case SDLK_DELETE: return K_DEL;
    case SDLK_KP_ENTER: return K_ENTER;
    default: return k < 128 ? (int)k : 0;
    }
}
// Keep the original PC JOY bindings, including triggers on JOY9/10. Remember
// the button chosen on press: opening a menu must not swallow a gameplay release.
static SDL_Gamepad *pad;
static bool unfocused, triggers[2];
static int padKeys[SDL_GAMEPAD_BUTTON_COUNT];
static void clearPad(void) {
    memset(triggers,0,sizeof(triggers));
    memset(padKeys,0,sizeof(padKeys));
    memset(cl.joystickAxis,0,sizeof(cl.joystickAxis));
}
static int padButton(unsigned b) {
    if (UI_MenuActive()) {
        switch (b) {
        case SDL_GAMEPAD_BUTTON_SOUTH: return K_ENTER;
        case SDL_GAMEPAD_BUTTON_EAST: case SDL_GAMEPAD_BUTTON_START: return K_ESCAPE;
        case SDL_GAMEPAD_BUTTON_DPAD_UP: return K_UPARROW;
        case SDL_GAMEPAD_BUTTON_DPAD_DOWN: return K_DOWNARROW;
        case SDL_GAMEPAD_BUTTON_DPAD_LEFT: return K_LEFTARROW;
        case SDL_GAMEPAD_BUTTON_DPAD_RIGHT: return K_RIGHTARROW;
        default: return 0;
        }
    }
    static const int bindings[SDL_GAMEPAD_BUTTON_COUNT]={
        [SDL_GAMEPAD_BUTTON_BACK]=K_JOY1, [SDL_GAMEPAD_BUTTON_START]=K_JOY4,
        [SDL_GAMEPAD_BUTTON_LEFT_STICK]=K_JOY2, [SDL_GAMEPAD_BUTTON_RIGHT_STICK]=K_JOY3,
        [SDL_GAMEPAD_BUTTON_DPAD_UP]=K_JOY5, [SDL_GAMEPAD_BUTTON_DPAD_DOWN]=K_JOY6,
        [SDL_GAMEPAD_BUTTON_DPAD_LEFT]=K_JOY7, [SDL_GAMEPAD_BUTTON_DPAD_RIGHT]=K_JOY8,
        [SDL_GAMEPAD_BUTTON_LEFT_SHOULDER]=K_JOY11, [SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER]=K_JOY12,
        [SDL_GAMEPAD_BUTTON_WEST]=K_JOY13, [SDL_GAMEPAD_BUTTON_EAST]=K_JOY14,
        [SDL_GAMEPAD_BUTTON_SOUTH]=K_JOY15, [SDL_GAMEPAD_BUTTON_NORTH]=K_JOY16
    };
    return bindings[b];
}
static bool padActive(SDL_JoystickID which) {
    if (hidden) return which==0 && getenv("ALICE_INPUT_TEST");
    return !unfocused && pad && SDL_GetGamepadID(pad)==which;
}
void IN_Frame(void) {
    if (window) {
        bool text=UI_ConsoleActive() || UI_MenuActive() || (cls.keyCatchers & KEYCATCH_MESSAGE);
        if (text && !SDL_TextInputActive(window)) SDL_StartTextInput(window);
        if (!text && SDL_TextInputActive(window)) SDL_StopTextInput(window);
    }
    SDL_PumpEvents();
}
sysEvent_t Sys_GetEvent(void) {
    static int release;
    static bool pasting;
    sysEvent_t ev = { .evTime = Sys_Milliseconds() };
    if (release) { ev.evType=SE_KEY; ev.evValue=release; release=0; return ev; }
    SDL_Event e;
    while (SDL_PollEvent(&e)) {
        switch (e.type) {
        case SDL_EVENT_QUIT: case SDL_EVENT_WINDOW_CLOSE_REQUESTED: Cbuf_AddText("quit\n"); break;
        case SDL_EVENT_WINDOW_FOCUS_LOST:
            unfocused=true; pasting=false;
            if (!hidden && window) SDL_SetWindowRelativeMouseMode(window,false);
            Key_ClearStates(); clearPad();
            break;
        case SDL_EVENT_WINDOW_FOCUS_GAINED:
            unfocused=false;
            if (!hidden && window) SDL_SetWindowRelativeMouseMode(window,true);
            break;
        case SDL_EVENT_GAMEPAD_ADDED:
            if (!hidden && !pad) pad=SDL_OpenGamepad(e.gdevice.which);
            break;
        case SDL_EVENT_GAMEPAD_REMOVED:
            if (pad && e.gdevice.which==SDL_GetGamepadID(pad)) {
                Key_ClearStates(); clearPad(); SDL_CloseGamepad(pad); pad=NULL;
            }
            break;
        case SDL_EVENT_GAMEPAD_AXIS_MOTION: {
            static const int axes[]={AXIS_SIDE,AXIS_FORWARD,AXIS_UP,AXIS_ROLL};
            int axis=e.gaxis.axis, value=e.gaxis.value;
            if (!padActive(e.gaxis.which)) continue;
            if (axis>=SDL_GAMEPAD_AXIS_LEFT_TRIGGER && axis<=SDL_GAMEPAD_AXIS_RIGHT_TRIGGER) {
                int i=axis-SDL_GAMEPAD_AXIS_LEFT_TRIGGER;
                bool down=value>(triggers[i]?6000:10000);
                if (triggers[i]==down || (down && UI_MenuActive())) continue;
                triggers[i]=down;
                ev.evType=SE_KEY; ev.evValue=K_JOY9+i; ev.evValue2=down; return ev;
            }
            if (axis>=SDL_arraysize(axes)) continue;
            ev.evType=SE_JOYSTICK_AXIS; ev.evValue=axes[axis];
            ev.evValue2=abs(value)<6000 ? 0 : (value-(value>0 ? 6000 : -6000))*32767/26768;
            return ev;
        }
        case SDL_EVENT_GAMEPAD_BUTTON_DOWN: case SDL_EVENT_GAMEPAD_BUTTON_UP: {
            unsigned b=e.gbutton.button;
            if (!padActive(e.gbutton.which) || b>=SDL_arraysize(padKeys)) continue;
            if (e.gbutton.down) padKeys[b]=padButton(b);
            ev.evType=SE_KEY; ev.evValue=padKeys[b]; ev.evValue2=e.gbutton.down;
            if (!e.gbutton.down) padKeys[b]=0;
            if (ev.evValue) return ev;
            break;
        }
        case SDL_EVENT_KEY_DOWN: case SDL_EVENT_KEY_UP:
            if (e.key.key==SDLK_V) {
                if (pasting) {
                    if (!e.key.down) pasting=false;
                    if (!e.key.down || e.key.repeat) continue;
                    pasting=false;
                }
                if (e.key.down && !e.key.repeat && (e.key.mod & (SDL_KMOD_GUI|SDL_KMOD_CTRL)) && UI_ConsoleActive()) {
                    pasting=true;
                    ev.evType=SE_CHAR; ev.evValue=CONSOLE_PASTE_CHAR; return ev;
                }
            }
            // Game input is a down/up pair, not a stream of repeated presses.
            if (e.key.repeat && window && !SDL_TextInputActive(window)) continue;
            ev.evValue=key(e.key.key); if (!ev.evValue) continue;
            ev.evType=SE_KEY; ev.evValue2=e.key.down; return ev;
        case SDL_EVENT_TEXT_INPUT:
            if (!window || !SDL_TextInputActive(window)) continue;
            if (pasting && (!strcmp(e.text.text,"v") || !strcmp(e.text.text,"V"))) continue;
            ev.evType=SE_CHAR; ev.evValue=(unsigned char)*e.text.text; return ev;
        case SDL_EVENT_MOUSE_MOTION:
            ev.evType=SE_MOUSE; ev.evValue=lrintf(e.motion.xrel); ev.evValue2=lrintf(e.motion.yrel); return ev;
        case SDL_EVENT_MOUSE_WHEEL:
            ev.evType=SE_KEY; ev.evValue2=1; ev.evValue=release=e.wheel.y>0 ? K_MWHEELUP : K_MWHEELDOWN; return ev;
        case SDL_EVENT_MOUSE_BUTTON_DOWN: case SDL_EVENT_MOUSE_BUTTON_UP: {
            static const int buttons[]={0,K_MOUSE1,K_MOUSE3,K_MOUSE2,K_MOUSE4,K_MOUSE5};
            if (e.button.button >= SDL_arraysize(buttons)) continue;
            ev.evType=SE_KEY; ev.evValue2=e.button.down; ev.evValue=buttons[e.button.button]; return ev;
        }
        }
    }
    return ev;
}
static resolution_t pane;
static void dimensions(void) {
    int w,h;
    SDL_GetWindowSizeInPixels(window,&w,&h);
    glConfig.vidWidth=w; glConfig.vidHeight=h;
    if (aliceCompare) {
        // Fit a pair of full camera frusta. Never tell the engine it has a
        // 32:9 viewport, or stretch the two pictures to fill a 16:9 screen.
        double scale=fmin(.5*w/pane.width,(double)h/pane.height);
        glConfig.vidWidth=(int)lrint(scale*pane.width)&~1;
        glConfig.vidHeight=(int)lrint(scale*pane.height)&~1;
    }
    if (aliceNative) AliceRasterSize(glConfig.vidWidth,glConfig.vidHeight,w,h);
    glConfig.windowAspect=(float)glConfig.vidWidth/glConfig.vidHeight;
    glConfig.wideScreen=glConfig.windowAspect>1.34f;
}
qboolean GLimp_ChangeMode(int mode) {
    if (mode<0 || mode>=g_NumValidRes) mode=3;
    resolution_t r=g_ValidResolutions[mode];
    pane=r;
    if (aliceCompare) {
        // r_mode is the combined window width, with a 640-pixel pane minimum.
        if (r.width>=1280) r.height/=2;
        else r.width*=2;
    }
    if (!SDL_SetWindowSize(window,r.width,r.height)) return qfalse;
    dimensions(); return qtrue;
}
qboolean GLimp_ChangeFullscreen(qboolean full) {
    if (!SDL_SetWindowFullscreen(window,full && !hidden)) return qfalse;
    SDL_SyncWindow(window); dimensions(); glConfig.isFullscreen=full && !hidden; return qtrue;
}
void GLimp_Init(void) {
    aliceNative=!referenceRenderer;
    if (aliceNative) {
        // Opt in explicitly: a Retina backing store can mean four times as
        // many primary rays. SDL window sizes remain in logical points.
        SDL_WindowFlags flags=SDL_WINDOW_METAL | (hidden ? SDL_WINDOW_HIDDEN : 0);
        if (Cvar_Get("r_macHiDPI","0",CVAR_LATCH)->integer) flags|=SDL_WINDOW_HIGH_PIXEL_DENSITY;
        window=SDL_CreateWindow(aliceCompare ? Q3_VERSION "   |   Original Metal     /     Configured" : Q3_VERSION,1280,720,flags);
        if (window) metalView=SDL_Metal_CreateView(window);
        if (!metalView || !AliceRasterStart(SDL_Metal_GetLayer(metalView),hidden)) {
            if (metalView) SDL_Metal_DestroyView(metalView);
            if (window) SDL_DestroyWindow(window);
            metalView=NULL; aliceNative=0;
            if (aliceCompare) Sys_Error("Comparison requires Metal with layered rendering");
            Sys_Print("Metal unavailable: selecting GL reference.\n");
        }
    }
    if (!aliceNative) {
        Sys_Print("Alice renderer: OpenGL reference\n");
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION,2);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION,1);
        SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER,1);
        SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE,24);
        SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE,8);
        window=SDL_CreateWindow(Q3_VERSION,1280,720,SDL_WINDOW_OPENGL | (hidden ? SDL_WINDOW_HIDDEN : 0));
        if (!window || !(context=SDL_GL_CreateContext(window))) Sys_Error("OpenGL: %s",SDL_GetError());
        SDL_GL_SetSwapInterval(!hidden);
    }
    GLimp_ChangeMode(r_mode->integer);
    if (!hidden) {
        GLimp_ChangeFullscreen(r_fullscreen->integer ? qtrue : qfalse);
        SDL_SetWindowRelativeMouseMode(window,true);
        SDL_StopTextInput(window);
    }
    if (aliceCompare) printf("Alice comparison: original Metal left / configured right, %dx%d per pane\n",
                             glConfig.vidWidth,glConfig.vidHeight);
    printf("Alice display: %dx%d drawable, %.2fx pixel density, %s\n",glConfig.vidWidth,glConfig.vidHeight,
           SDL_GetWindowPixelDensity(window),glConfig.isFullscreen ? "fullscreen" : "windowed");
    glConfig.driverType=GLDRV_ICD; glConfig.hardwareType=GLHW_GENERIC;
    glConfig.colorBits=24; glConfig.depthBits=24; glConfig.stencilBits=8; glConfig.displayFrequency=60;
    if (aliceNative) {
        Q_strncpyz(glConfig.vendor_string,"Apple",sizeof(glConfig.vendor_string));
        Q_strncpyz(glConfig.renderer_string,AliceGPUName(),sizeof(glConfig.renderer_string));
        Q_strncpyz(glConfig.version_string,"Metal native",sizeof(glConfig.version_string));
        glConfig.maxActiveTextures=2;
        qglMultiTexCoord2fARB=arMultiTexCoord2f; qglActiveTextureARB=arActiveTexture;
        qglClientActiveTextureARB=arClientActiveTexture; qglTextureEnvCombineExists=1;
        qglTextureNonPowerOfTwoExists=1; qglMaxTextureAnisotropy=4;
        qglBindFramebuffer=NULL;
        return;
    }
#define INFO(field, name) Q_strncpyz(glConfig.field,(const char*)glGetString(name),sizeof(glConfig.field))
    INFO(vendor_string,GL_VENDOR); INFO(renderer_string,GL_RENDERER);
    INFO(version_string,GL_VERSION); INFO(extensions_string,GL_EXTENSIONS);
#undef INFO
    glGetIntegerv(GL_MAX_TEXTURE_UNITS, &glConfig.maxActiveTextures);
    qglMultiTexCoord2fARB=glMultiTexCoord2f; qglActiveTextureARB=glActiveTexture;
    qglClientActiveTextureARB=glClientActiveTexture; qglTextureEnvCombineExists=1;
    qglTextureNonPowerOfTwoExists=1;
    glGetFloatv(GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT,&qglMaxTextureAnisotropy);
    qglGenFramebuffers=glGenFramebuffersEXT; qglBindFramebuffer=glBindFramebufferEXT;
    qglFramebufferTexture2D=glFramebufferTexture2DEXT; qglFramebufferRenderbuffer=glFramebufferRenderbufferEXT;
    qglCheckFramebufferStatus=glCheckFramebufferStatusEXT; qglGenRenderbuffers=glGenRenderbuffersEXT;
    qglBindRenderbuffer=glBindRenderbufferEXT; qglRenderbufferStorage=glRenderbufferStorageEXT;
    qglBlitFramebuffer=glBlitFramebufferEXT;
}
// Capture the last bounded test frame before the swap; never capture interactive sessions.
static int capture, motionTick=-1;
int AliceStabilityTest(void) { return hidden && getenv("ALICE_STABILITY_TEST") ? (motionTick>0 ? motionTick : 0) : -1; }
int AliceAuditFrame(void) { return hidden && capture && getenv("ALICE_RAY_AUDIT"); }
// Rotate only the test view. Do not feed the camera path back into gameplay,
// player angles, collision, saves or the interactive launch path.
void AliceTestCamera(vec3_t axis[3]) {
    if (!hidden || motionTick<0 || motionTick>19 || AliceStabilityTest()>=0) return;
    float step=getenv("ALICE_SWEEP_TEST") ? .43f : 2.0f;
    float degrees=motionTick<18 ? step*motionTick : motionTick==18 ? -100.0f : 0;
    float a=DEG2RAD(degrees),c=cosf(a),s=sinf(a);
    vec3_t forward,left;
    VectorCopy(axis[0],forward); VectorCopy(axis[1],left);
    for (int i=0;i<3;i++) {
        axis[0][i]=c*forward[i]+s*left[i];
        axis[1][i]=c*left[i]-s*forward[i];
    }
    if (motionTick==18) Sys_Print("Camera validation: pan, cut and return\n");
}
void GLimp_EndFrame(void) {
    if (AliceControlCapture()==ALICE_SHOT) {
        int w=glConfig.vidWidth*(1+aliceCompare),h=glConfig.vidHeight;
        unsigned char *rgba=AliceControlPixels(w,h,0,0,0,0);
        if (rgba) qglReadPixels(0,0,w,h,GL_RGBA,GL_UNSIGNED_BYTE,rgba);
    }
    if (hidden && capture) {
        int w=glConfig.vidWidth*(1+aliceCompare), h=glConfig.vidHeight;
        unsigned char *rgb=malloc((size_t)w*h*3);
        char filename[64]="test-profile/frame.ppm";
        if (motionTick>=0 && motionTick<39) snprintf(filename,sizeof(filename),"test-profile/pan-%02d.ppm",motionTick);
        FILE *out=fopen(filename,"wb");
        if (out && rgb) {
            qglPixelStorei(GL_PACK_ALIGNMENT,1);
            qglReadPixels(0,0,w,h,GL_RGB,GL_UNSIGNED_BYTE,rgb);
            qglPixelStorei(GL_PACK_ALIGNMENT,4);
            if (aliceCompare && getenv("ALICE_CHECK_PAIR") && !AliceRasterCheckPair(rgb))
                Sys_Error("Comparison: display differs from capture");
            fprintf(out,"P6\n%d %d\n255\n",w,h);
            for (int y=h-1;y>=0;y--) fwrite(rgb+y*w*3,3,w,out);
        }
        if (out) fclose(out);
        free(rgb);
    }
    if (aliceNative) AliceRasterPresent();
    else SDL_GL_SwapWindow(window);
}
void GLimp_Shutdown(void) {
    AliceMetalReset();
    AliceRasterStop();
    if (metalView) SDL_Metal_DestroyView(metalView);
    metalView=NULL;
    if (context) SDL_GL_DestroyContext(context);
    if (window) SDL_DestroyWindow(window);
    window=NULL; context=NULL; memset(&glConfig,0,sizeof(glConfig));
}
// macOS GL stays on the main thread. The engine already falls back from r_smp.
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
    char path[PATH_MAX]; snprintf(path,sizeof(path),"%s%s",profile,name);
    if (!SDL_SaveFile(path,buf,n)) Sys_Print(SDL_GetError());
}
void Sys_SaveConfigFile(const void *p,int n) { Sys_SaveMemoryFile("config.cfg",p,n); }
// Exercise the actual SDL -> Com_Frame -> binding path, without generating OS input.
extern qboolean Key_IsDown(int key);
static void inputTest(int tick, bool check) {
    if (tick<0 || tick>=18) return;
    if (tick>=12) {
        int i=tick-12;
        if (check) {
            if ((cl.joystickAxis[AXIS_SIDE]>0)!=(i==0) || Key_IsDown(K_JOY9)!=(i==2) ||
                Key_IsDown(K_JOY15)!=(i==4)) Sys_Error("Gamepad test failed at tick %i",tick);
            if (i==5) Sys_Print("SDL gamepad check passed: axis, dead zone, trigger and button\n");
        } else {
            SDL_Event e={0};
            if (i<4) {
                e.type=SDL_EVENT_GAMEPAD_AXIS_MOTION;
                e.gaxis.axis=i<2 ? SDL_GAMEPAD_AXIS_LEFTX : SDL_GAMEPAD_AXIS_LEFT_TRIGGER;
                e.gaxis.value=i%2 ? 1500 : 24000;
            } else {
                e.type=i==4 ? SDL_EVENT_GAMEPAD_BUTTON_DOWN : SDL_EVENT_GAMEPAD_BUTTON_UP;
                e.gbutton.button=SDL_GAMEPAD_BUTTON_SOUTH; e.gbutton.down=i==4;
            }
            if (!SDL_PushEvent(&e)) Sys_Error("SDL test pad: %s", SDL_GetError());
        }
        return;
    }
    int code=tick<6 ? SDLK_A : SDLK_D;
    bool held=tick%6!=5;
    if (check) {
        if (Key_IsDown(code)!=held || SDL_TextInputActive(window) || AlicePressAndHold() ||
            SDL_GetHintBoolean(SDL_HINT_MAC_PRESS_AND_HOLD,true)) Sys_Error("Held-key test failed at tick %i",tick);
        if (tick==11) Sys_Print("SDL held-key check passed: A/D, repeats, release, no composition\n");
    } else {
        SDL_Event e={0};
        e.type=held ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
        e.key.key=code; e.key.down=held; e.key.repeat=held && tick%6!=0;
        if (!SDL_PushEvent(&e)) Sys_Error("SDL test input: %s", SDL_GetError());
    }
}
// Send only in-process SDL events. The fixture never reads or changes the
// system clipboard and assertions use the same command path as real Enter.
static void consoleKey(SDL_Keycode key,SDL_Keymod mod,bool down,bool repeat) {
    SDL_Event e={0};
    e.type=down ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
    e.key.key=key; e.key.mod=mod; e.key.down=down; e.key.repeat=repeat;
    if (!SDL_PushEvent(&e)) Sys_Error("SDL console test: %s",SDL_GetError());
}
static void tap(SDL_Keycode key) {
    consoleKey(key,0,true,false); consoleKey(key,0,false,false);
}
static void typeChar(const char *text) {
    SDL_Event e={0}; e.type=SDL_EVENT_TEXT_INPUT; e.text.text=text;
    if (!SDL_PushEvent(&e)) Sys_Error("SDL text test: %s",SDL_GetError());
}
static void pasteTest(SDL_Keymod mod,const char *text) {
    testPaste=text;
    consoleKey(SDLK_V,mod,true,false); consoleKey(SDLK_V,mod,true,true);
    typeChar("v"); consoleKey(SDLK_V,mod,false,false);
}
static void consoleTest(int tick,bool check) {
    if (tick<0 || tick>10) return;
    if (check) {
        if (UI_ConsoleActive()!=(tick<10) || Cvar_VariableValue("aliceSmokeAlpha")!=(tick>=5 ? 4 : 0) ||
            Cvar_VariableValue("aliceSmokeBeta")!=(tick>=3 ? 3 : 0) ||
            Q_stricmp(Cvar_VariableString("r_ptQuality"),tick==8 ? "native" : "balanced"))
            Sys_Error("Console test tick %d: open=%d a=%g b=%g quality=%s",tick,UI_ConsoleActive(),
                      Cvar_VariableValue("aliceSmokeAlpha"),Cvar_VariableValue("aliceSmokeBeta"),Cvar_VariableString("r_ptQuality"));
        if (tick==10) Sys_Print("SDL console check passed: paste, Tab, reverse, undo, suffix, Enter\n");
        return;
    }
    switch (tick) {
    case 0:
        Cvar_Get("aliceSmokeAlpha","0",0); Cvar_Get("aliceSmokeBeta","0",0);
        tap(SDLK_GRAVE); break;
    case 1: pasteTest(SDL_KMOD_GUI,"set\tALIceSm 3\r\n"); break;
    case 2:
        tap(SDLK_LEFT); tap(SDLK_LEFT); tap(SDLK_TAB); tap(SDLK_TAB);
        consoleKey(SDLK_LSHIFT,SDL_KMOD_SHIFT,true,false); tap(SDLK_TAB);
        consoleKey(SDLK_LSHIFT,0,false,false); break;
    case 3: tap(SDLK_RETURN); break;
    case 4:
        pasteTest(SDL_KMOD_CTRL,"set aliceSmoke"); tap(SDLK_TAB); tap(SDLK_TAB);
        tap(SDLK_BACKSPACE); typeChar("a"); tap(SDLK_TAB); typeChar("4"); break;
    case 5: tap(SDLK_RETURN); break;
    case 6: pasteTest(SDL_KMOD_GUI,"set aliceSmokeAlpha 1\nset aliceSmokeBeta 2"); tap(SDLK_RETURN); break;
    case 7: pasteTest(SDL_KMOD_GUI,"set aliceSmokeAlpha 1;set aliceSmokeBeta 2"); tap(SDLK_RETURN); break;
    case 8:
        pasteTest(SDL_KMOD_GUI,"set r_ptQua"); tap(SDLK_TAB); tap(SDLK_TAB);
        typeChar("n"); tap(SDLK_TAB); tap(SDLK_RETURN); break;
    case 9: pasteTest(SDL_KMOD_GUI,"set r_ptQuality balanced"); tap(SDLK_RETURN); break;
    case 10: tap(SDLK_GRAVE); break;
    }
}
static int compareDuration(const void *p,const void *q) {
    double a=*(const double *)p,b=*(const double *)q;
    return (a>b)-(a<b);
}
void AliceFrame(void) {
    static double durations[60];
    static int used;
    Uint64 start=SDL_GetTicksNS();
    if (control) {
        static Uint64 previous;
        if (previous) AliceControlFrameMS((start-previous)*1e-6);
        previous=start;
        AliceControlPoll();
    }
    IN_Frame(); Com_Frame();
    if (control) AliceControlEndFrame();
    if (getenv("ALICE_PROFILE")) {
        // Flush the partial window but exclude the terminal camera audit:
        // it may synchronously replay the same view 96 times for noise.
        if (hidden && capture && getenv("ALICE_CAMERA_GRID")) {
            if (used) {
                printf("Alice intervals (ms):");
                for (int i=0;i<used;i++) printf(" %.3f",durations[i]);
                printf("\n");
            }
            return;
        }
        durations[used++]=(SDL_GetTicksNS()-start)*1e-6;
        if (used==60) {
            // Keep individual intervals in order: a median hides repeated
            // hitches, and averaging per-window percentiles loses the tail.
            printf("Alice intervals (ms):");
            for (int i=0;i<used;i++) printf(" %.3f",durations[i]);
            printf("\n");
            qsort(durations,used,sizeof(double),compareDuration);
            printf("Alice frame: %.2f ms p50 %.2f ms p95 (including waits)\n",durations[30],durations[57]);
            used=0;
        }
    }
}
extern void AliceRunFrame(void);
static const char usage[]=
    "Usage: alice [--control] [--ultra | --renderer pathtraced|reference|hybrid|enhanced|metal|gl] [+set NAME VALUE] [+map MAP]\n"
    "  --ultra     Path tracing, Ultra paint and geometry, Looking Glass (100/100) and traced relief\n"
    "              Targets 60 fps with adaptive lighting, 2 bounces and a 15 ms GPU budget.\n"
    "              Override with +set r_ptQuality balanced or +set r_rtBudgetMS N.\n"
    "              Requires ultra/alice-paint.pk3 and ultra/alice-relief.pk3 beside base/.\n"
    "  pathtraced  Output-size camera rays and adaptive multi-bounce illumination\n"
    "  reference   Progressive path tracing at native resolution\n"
    "  hybrid      Raster visibility with fully replaced lighting\n"
    "  enhanced  Native Metal + ray-traced lighting when supported (default)\n"
    "  metal     Native Metal with original lighting, no rays\n"
    "  gl        Reference OpenGL renderer\n"
    "  --geometry original|enhanced|ultra|cinematic  Map curves and models (hybrid, pathtraced or reference)\n"
    "  --lighting original|cinematic|wonderland|nightmare  wonderland = Looking Glass\n"
    "       +set r_ptLocalColor 100 for local color (Ultra), 75 for distant moonlight (0..100, standalone default 0)\n"
    "       +set r_ptPortrait 100 for Alice face and hair materials in Looking Glass (0..100, default 0)\n"
    "       +set r_ptBloom 0 disables bloom; +set r_ptMotes 0 disables lantern fireflies and garden seals\n"
    "  --relief original|normals|traced  Needs +set fs_game ultra and alice-relief.pk3; traced requires camera rays\n"
    "  --compare original [--compare-layout side-by-side]  Original Metal left, configured Metal right\n"
    "       Windowed mode 5 gives two matched 960x540 views. Fullscreen fits both without stretching.\n"
    "  --control  Enable same-user tools/alice-ctl renderer diagnostics for this process\n"
    "Use +set r_metal 0..11 instead of --renderer for numeric modes and diagnostics.\n"
    "Paths: +set r_ptQuality performance|balanced|quality|native +set r_ptBounces 3 +set r_ptSamples 0\n"
    "       native: Balanced with lighting fixed at output resolution (overrides r_rtScale).\n"
    "       +set r_ptReconstruction 1 +set r_ptAdaptive 1 (pathtraced, samples 0; 1..16 fixes the count)\n"
    "       +set r_ptReSTIR 1 +set r_ptDenoiser 1 +set r_ptSharpness 50 +set r_ptUpscaler detail|metalfx|spatial\n"
    "       +set r_macHiDPI 1 requests a Retina Metal drawable (more work on high-DPI displays).\n"
    "Optional: +set r_rtGI 0 to disable GI only; +set fs_game ultra for just the installed paint overlay.\n";

// Resolve the backend before SDL creates a window. Pass only engine arguments
// to Com_Init; no remembered launch preference may override an explicit mode.
static int launchArgs(int argc,char **argv,char *cmd,size_t cap) {
    const char *preset=NULL,*geometry=NULL;
    struct { const char *option,*cvar,*value; int (*parse)(const char *); int custom; } look[]={
        {"--lighting","r_ptLighting",NULL,AliceLightingStyle,0},
        {"--relief","r_ptRelief",NULL,AliceReliefTier,0}
    };
    int numeric=0,customGeometry=0,layout=0,customGame=0,localColor=0,portrait=0;
    for (int i=1;i<argc;i++) {
        const char *arg=argv[i];
        if (!strcmp(arg,"--help") || !strcmp(arg,"-h")) { fputs(usage,stdout); return 0; }
        if (!strcmp(arg,"--control")) { control=1; continue; }
        if (!strcmp(arg,"--ultra")) {
            if (ultraPreset) { fputs("Specify --ultra only once.\n",stderr); return -1; }
            ultraPreset=1; continue;
        }
        if (!strcmp(arg,"--compare") || !strncmp(arg,"--compare=",10)) {
            const char *value=arg[9]=='=' ? arg+10 : (++i<argc ? argv[i] : "");
            if (aliceCompare || strcmp(value,"original")) {
                fputs("Use --compare original once.\n",stderr); return -1;
            }
            aliceCompare=1; continue;
        }
        if (!strcmp(arg,"--compare-layout") || !strncmp(arg,"--compare-layout=",17)) {
            const char *value=arg[16]=='=' ? arg+17 : (++i<argc ? argv[i] : "");
            if (layout || strcmp(value,"side-by-side")) {
                fputs("Use --compare-layout side-by-side once.\n",stderr); return -1;
            }
            layout=1; continue;
        }
        int consumed=0;
        for (int k=0;k<2;k++) {
            const char *option=look[k].option;
            size_t len=strlen(option);
            if (!SDL_strcasecmp(arg,"+set") && i+1<argc && !SDL_strcasecmp(argv[i+1],look[k].cvar)) look[k].custom=1;
            if (strncmp(arg,option,len) || (arg[len] && arg[len]!='=')) continue;
            if (look[k].value) { fprintf(stderr,"Specify %s only once.\n",option); return -1; }
            look[k].value=arg[len]=='=' ? arg+len+1 : (++i<argc ? argv[i] : "");
            if (look[k].parse(look[k].value)<0) {
                fprintf(stderr,"Invalid or missing %s value '%s'.\n%s",option,look[k].value,usage);
                return -1;
            }
            consumed=1; break;
        }
        if (consumed) continue;
        if (!strcmp(arg,"--geometry") || !strncmp(arg,"--geometry=",11)) {
            if (geometry) { fputs("Specify --geometry only once.\n",stderr); return -1; }
            geometry=arg[10]=='=' ? arg+11 : (++i<argc ? argv[i] : "");
            if (AliceGeometryTier(geometry)<0) {
                fprintf(stderr,"Invalid or missing --geometry value '%s'.\n%s",geometry,usage);
                return -1;
            }
            continue;
        }
        if (!strcmp(arg,"--renderer") || !strncmp(arg,"--renderer=",11)) {
            if (preset) { fputs("Specify --renderer only once.\n",stderr); return -1; }
            preset=arg[10]=='=' ? arg+11 : (++i<argc ? argv[i] : "");
            if (strcmp(preset,"enhanced") && strcmp(preset,"metal") && strcmp(preset,"gl") &&
                strcmp(preset,"hybrid") && strcmp(preset,"pathtraced") && strcmp(preset,"reference")) {
                fprintf(stderr,"Invalid or missing --renderer value '%s'.\n%s",preset,usage);
                return -1;
            }
            continue;
        }
        if (!SDL_strcasecmp(arg,"+set") && i+1<argc) {
            const char *name=argv[i+1];
            if (!SDL_strcasecmp(name,"r_metal")) numeric=1;
            if (!SDL_strcasecmp(name,"r_ptGeometry")) customGeometry=1;
            if (!SDL_strcasecmp(name,"fs_game")) customGame=1;
            if (!SDL_strcasecmp(name,"r_ptLocalColor")) localColor=1;
            if (!SDL_strcasecmp(name,"r_ptPortrait")) portrait=1;
        }
        if (SDL_strlcat(cmd,arg,cap)>=cap-1) Sys_Error("Command line too long");
        strcat(cmd," ");
    }
    // Expand once, after parsing, so explicit color and portrait overrides
    // work on either side of --ultra. Sampling and quality stay independent.
    if (ultraPreset) {
        if (preset || numeric || geometry || customGeometry || customGame ||
            look[0].value || look[0].custom || look[1].value || look[1].custom) {
            fputs("Use --ultra instead of specifying renderer, geometry, lighting, relief or fs_game separately.\n",stderr);
            return -1;
        }
        preset="pathtraced";
        geometry="ultra";
        look[0].value="wonderland";
        look[1].value="traced";
        if (SDL_strlcat(cmd,"+set fs_game ultra ",cap)>=cap ||
            (!localColor && SDL_strlcat(cmd,"+set r_ptLocalColor 100 ",cap)>=cap) ||
            (!portrait && SDL_strlcat(cmd,"+set r_ptPortrait 100 ",cap)>=cap))
            Sys_Error("Command line too long");
    }
    if (preset && numeric) {
        fputs("Use either --renderer or +set r_metal, not both.\n",stderr);
        return -1;
    }
    if (geometry) {
        if (customGeometry) { fputs("Use either --geometry or +set r_ptGeometry, not both.\n",stderr); return -1; }
        if (AliceGeometryTier(geometry)>0 && !numeric && (!preset || (strcmp(preset,"pathtraced") &&
            strcmp(preset,"reference") && strcmp(preset,"hybrid")))) {
            fputs("Select --renderer pathtraced, reference or hybrid for refined geometry.\n",stderr);
            return -1;
        }
        if (SDL_strlcat(cmd,"+set r_ptGeometry ",cap)>=cap || SDL_strlcat(cmd,geometry,cap)>=cap-1)
            Sys_Error("Command line too long");
        strcat(cmd," ");
    }
    for (int k=0;k<2;k++) if (look[k].value) {
        if (look[k].custom) {
            fprintf(stderr,"Use either %s or +set %s, not both.\n",look[k].option,look[k].cvar);
            return -1;
        }
        int level=look[k].parse(look[k].value);
        if (!numeric && level && (!preset || (strcmp(preset,"pathtraced") && strcmp(preset,"reference") &&
            (strcmp(preset,"hybrid") || (k==1 && level==ALICE_TRACED))))) {
            fprintf(stderr,"Select --renderer pathtraced or reference for %s %s.\n",look[k].option,look[k].value);
            return -1;
        }
        size_t used=strlen(cmd);
        if (snprintf(cmd+used,cap-used,"+set %s %s ",look[k].cvar,look[k].value)>=(int)(cap-used))
            Sys_Error("Command line too long");
    }
    referenceRenderer=preset ? !strcmp(preset,"gl") : getenv("ALICE_GL")!=NULL;
    if ((layout && !aliceCompare) || (aliceCompare && referenceRenderer)) {
        fputs("Side-by-side requires --compare original and a Metal renderer.\n",stderr); return -1;
    }
    if (preset) {
        const char *mode=!strcmp(preset,"pathtraced") ? "+set r_metal 10 " :
                         !strcmp(preset,"reference") ? "+set r_metal 11 " :
                         !strcmp(preset,"hybrid") ? "+set r_metal 9 " :
                         !strcmp(preset,"enhanced") ? "+set r_metal 1 " : "+set r_metal 0 ";
        if (SDL_strlcat(cmd,mode,cap)>=cap) Sys_Error("Command line too long");
    }
    return 1;
}
int AliceMain(int argc,char **argv) {
    setvbuf(stdout,NULL,_IONBF,0);
    char cmd[4096]="";
    int launch=launchArgs(argc,argv,cmd,sizeof(cmd));
    if (launch<=0) return launch ? 2 : 0;
    hidden=getenv("ALICE_HEADLESS")!=NULL;
    // Process-local: never change the user's system-wide ApplePressAndHoldEnabled.
    AliceMovementKeys();
    SDL_SetHintWithPriority(SDL_HINT_MAC_PRESS_AND_HOLD, "0", SDL_HINT_OVERRIDE);
    if (!SDL_Init(SDL_INIT_VIDEO|SDL_INIT_EVENTS|(hidden ? 0 : SDL_INIT_GAMEPAD))) Sys_Error("SDL: %s",SDL_GetError());
    char *pref=hidden ? NULL : SDL_GetPrefPath("Alice1","Alice");
    if (!hidden && !pref) Sys_Error("Unable to resolve preferences path");
    int data=AliceDataDirectory(pref,hidden,ultraPreset);
    if (data<=0) { SDL_free(pref); SDL_Quit(); return hidden || data<0 ? 1 : 0; }
    if (!getcwd(base,sizeof(base)-MAX_QPATH)) Sys_Error("Game directory path too long");
    if (hidden) snprintf(profile,sizeof(profile),"%s/test-profile/",base);
    else if (!pref || SDL_strlcpy(profile,pref,sizeof(profile))>=sizeof(profile)) Sys_Error("Invalid profile");
    SDL_free(pref);
    if (strlen(profile)+MAX_QPATH>=sizeof(profile)) Sys_Error("Profile path too long");
    Sys_Mkdir(profile);
    char dir[PATH_MAX]; snprintf(dir,sizeof(dir),"%s%s",profile,SAVEGAME_DIRECTORY); Sys_Mkdir(dir);
    Com_Init(cmd);
    S_Init(qtrue);
    if (control && !AliceControlStart()) Sys_Error("Unable to start private renderer control");
    int limit=hidden && getenv("ALICE_FRAMES") ? atoi(getenv("ALICE_FRAMES")) : 0;
    int survey=hidden && getenv("ALICE_SURFACE_AUDIT");
    int waitPlay=survey && getenv("ALICE_WAIT_PLAY"), ordinary=0;
    for (int frame=0; !limit || frame<limit; ++frame) {
        // Bounded survey only. Wait for 60 consecutive non-cinematic snapshots
        // to avoid grabbing a fade or a brief gap between two scripted shots.
        if (waitPlay) {
            ordinary=cl.snap.valid && !cl.snap.ps.stats[STAT_CINEMATIC] ? ordinary+1 : 0;
            if (ordinary>=60 && frame+1>=300) {
                printf("Surface camera ready: %d ordinary ticks\n",ordinary);
                limit=frame+1;
            }
        }
        motionTick=hidden && getenv("ALICE_MOTION_TEST") ? frame-limit+40 : -1;
        if (hidden && getenv("ALICE_STABILITY_TEST")) motionTick=frame-limit+40;
        capture=getenv("ALICE_CAPTURE") && ((motionTick>=0 && getenv("ALICE_STABILITY_TEST")) || frame+1==limit || motionTick==0 || motionTick==8 ||
            (motionTick>=0 && motionTick<12 && getenv("ALICE_SWEEP_TEST")) ||
            (motionTick>=17 && motionTick<=19) || motionTick==32 || motionTick>=36);
        int keyTick=hidden && getenv("ALICE_INPUT_TEST") ? frame-limit+18 : -1;
        int consoleTick=hidden && getenv("ALICE_CONSOLE_TEST") ? frame-limit+11 : -1;
        inputTest(keyTick,false);
        consoleTest(consoleTick,false);
        AliceRunFrame();
        if (survey && capture)
            printf("Surface snapshot: tick %d, camera flags %d\n",frame+1,
                   cl.snap.valid ? cl.snap.ps.stats[STAT_CINEMATIC] : -1);
        consoleTest(consoleTick,true);
        inputTest(keyTick,true);
    }
    if (hidden && getenv("ALICE_TITLE_TEST")) {
        if (!UI_MenuActive() || UI_ConsoleActive() || !SDL_TextInputActive(window))
            Sys_Error("Title menu did not activate");
        Sys_Print("SDL title check passed: menu active, console closed, text available\n");
    }
    if (aliceNative) arFinish();
    S_Shutdown(qtrue);
    Sys_Quit(); return 0;
}
