// Keep Alice's soundtrack/mood logic, aliases, spatial voices and channel
// priorities in the simulation. Web Audio owns asynchronous decode/playback.
#include <emscripten/emscripten.h>
#include "snd_local.h"
#include "client.h"
#include "alias.h"
#define VOICES 48
enum { MOVIE=2, EFFECTS=3, count=VOICES };
typedef struct {
    int handle,entity,channel,follow,loop,touched,priority,started,serial,song;
    float gain,distance;
    vec3_t origin;
} voice;
static voice voices[VOICES];
static int activeTrack, transition, transitionTime, serial;
static vec3_t ear,left;
static unsigned char sent[MAX_SFX];
extern void MUSIC_StopAllSongs(void);
static soundEntity_t entities[MAX_GENTITIES];
static int listener, movie, generation;
static float ambient=1;
static int fadeStart, fadeDuration;
static cvar_t *volume, *musicGain;
sfx_t s_knownSfx[MAX_SFX];
int s_soundStarted;
static int importance(int channel,int loop) {
    if (channel==CHAN_DIALOG || channel==CHAN_DIALOG_SECONDARY || channel==CHAN_MENU) return 4;
    if (channel==CHAN_WEAPON || channel==CHAN_VOICE) return 3;
    return loop ? 1 : 2;
}
static void stop(voice *v) {
    if (!v->handle) return;
    EM_ASM({postMessage({sound:'stop',id:$0});},(int)(v-voices));
    *v=(voice){0};
}
EMSCRIPTEN_KEEPALIVE void WebEnded(int id,int token) {
    if (id>=0 && id<count && voices[id].serial==token) voices[id]=(voice){0};
}
static int play(voice *v,int h,int loop) {
    if (!v || h<=0 || h>=MAX_SFX || !s_soundStarted) return 0;
    sfx_t *s=s_knownSfx+h;
    if (!s->soundName[0] || s->defaultSound) return 0;
    if (!sent[h]) {
        void *bytes=NULL;
        int n=FS_ReadFile(s->soundName,&bytes);
        if (n>0 && n<=64*1024*1024) {
            EM_ASM({const bytes=HEAPU8.slice($1,$1+$2).buffer;
                postMessage({sound:'data',h:$0,bytes:bytes},[bytes]);},h,bytes,n);
            sent[h]=1;
        } else s->defaultSound=qtrue;
        if (bytes) FS_FreeFile(bytes);
        if (!sent[h]) return 0;
    }
    stop(v);
    v->handle=h; v->loop=loop; v->touched=1; v->started=Sys_Milliseconds(); v->serial=++serial;
    EM_ASM({postMessage({sound:'play',id:$0,h:$1,loop:!!$2,token:$3});},(int)(v-voices),h,loop,serial);
    return 1;
}
static void start(voice *v,int h,int entity,int channel,const float *origin,int loop,float gain,float distance) {
    if (!play(v,h,loop)) return;
    v->entity=entity; v->channel=channel; v->follow=!origin;
    if (origin) VectorCopy(origin,v->origin);
    v->priority=importance(channel,loop); v->gain=gain<0?1:gain; v->distance=distance>0?distance:120;
}
void S_Init(int full) {
    if (s_soundStarted) return;
    volume=Cvar_Get("s_volume","0.8",CVAR_ARCHIVE);
    musicGain=Cvar_Get("s_musicvolume","0.8",CVAR_ARCHIVE);
    music_currentsong=-1; s_soundStarted=1;
}
void S_ReleaseSong(int h) {
    if (h<=0 || h>=MAX_SFX) return;
    for (int i=0;i<count;i++) if (voices[i].handle==h) stop(&voices[i]);
    if (sent[h]) EM_ASM({postMessage({sound:'release',h:$0});},h);
    sent[h]=0; memset(s_knownSfx+h,0,sizeof(sfx_t));
}
void S_Shutdown(qboolean freeSounds) {
    if (s_soundStarted) MUSIC_FreeAllSongs();
    for (int i=1;i<MAX_SFX;i++) if (s_knownSfx[i].soundName[0]) S_ReleaseSong(i);
    s_soundStarted=movie=music_numsongs=music_active=0;
}
static int playing(voice *v) { return v->handle!=0; }
int S_RegisterSound(const char *name) {
    if (!name || !*name || strlen(name)>=MAX_QPATH) return 0;
    int empty=0;
    for (int h=1;h<MAX_SFX;h++) {
        if (!s_knownSfx[h].soundName[0]) { if (!empty) empty=h; continue; }
        if (!Q_stricmp(name,s_knownSfx[h].soundName)) {
            s_knownSfx[h].registration_sequence=generation; return h;
        }
    }
    if (empty) {
        Q_strncpyz(s_knownSfx[empty].soundName,name,MAX_QPATH);
        s_knownSfx[empty].registration_sequence=generation;
    }
    return empty;
}
int S_RegisterSong(const char *name) { return S_RegisterSound(name); }
void S_BeginRegistration(void) { generation++; fadeDuration=0; }
void S_EndRegistration(void) {
    for (int i=0;i<music_numsongs;i++) S_RegisterSong(music_songs[i].path);
    for (int i=1;i<MAX_SFX;i++) if (i!=movie && s_knownSfx[i].soundName[0] &&
        s_knownSfx[i].registration_sequence!=generation) S_ReleaseSong(i);
}
static voice *available(int priority) {
    voice *victim=NULL; float worst=-1;
    for (int i=EFFECTS;i<count;i++) {
        voice *v=voices+i;
        if (!playing(v)) return v;
        if (v->priority>priority) continue;
        vec3_t delta; VectorSubtract(v->origin,ear,delta);
        float cost=(4-v->priority)*100000.f+fminf(30000,Sys_Milliseconds()-v->started);
        if (!v->follow) cost+=fminf(30000,VectorLength(delta));
        if (cost>worst) { worst=cost; victim=v; }
    }
    return victim;
}
void S_StopSound(int e,int channel) {
    for (int i=EFFECTS;i<count;i++) if (voices[i].entity==e && voices[i].channel==channel) stop(&voices[i]);
}
void S_StartSound(vec3_t origin,int e,int channel,int h,float gain,float distance) {
    if (channel) S_StopSound(e,channel);
    start(available(importance(channel,0)),h,e,channel,origin,0,gain,distance);
}
void S_StartLocalSound(const char *name) {
    if (!s_soundStarted || !name) return;
    const char *alias=Alias_FindRandom(name);
    S_StartSound(NULL,-1,CHAN_MENU,S_RegisterSound(alias ? alias : name),1,0);
}
void S_StopAllSounds(qboolean music) {
    for (int i=EFFECTS;i<count;i++) stop(&voices[i]);
    if (music) { MUSIC_StopAllSongs(); stop(voices+MOVIE); }
}
void S_ClearLoopingSounds(void) { for (int i=EFFECTS;i<count;i++) voices[i].touched=0; }
void S_AddLoopingSound(const vec3_t origin,const vec3_t vel,int h,float gain,float distance) {
    if (!h || !origin) return;
    voice *v=NULL;
    float closest=4096;
    for (int i=EFFECTS;i<count;i++) if (voices[i].handle==h && voices[i].loop && !voices[i].touched) {
        vec3_t d; VectorSubtract(origin,voices[i].origin,d);
        float dd=DotProduct(d,d);
        if (dd<closest) { closest=dd; v=&voices[i]; }
    }
    gain=ambient*(gain<0 ? 1 : gain);
    if (!v) start(available(1),h,-1,0,origin,1,gain,distance);
    else { VectorCopy(origin,v->origin); v->touched=1; v->gain=gain; }
}
void S_UpdateEntity(int e,const vec3_t origin,const vec3_t vel,qboolean local) {
    if (e<0 || e>=MAX_GENTITIES) return;
    if (origin) VectorCopy(origin,entities[e].origin);
    entities[e].use_listener=local;
}
void S_Respatialize(int e,vec3_t origin,vec3_t axis[3]) {
    if (!s_soundStarted) return;
    listener=e; VectorCopy(origin,ear);
    VectorCopy(axis[1],left);
}
void S_Update(void) {
    if (!s_soundStarted) return;
    Music_Update();
    float fade=fadeDuration ? fmaxf(0,1-(Sys_Milliseconds()-fadeStart)/(float)fadeDuration) : 1;
    float mix[VOICES*3]; int used=0;
    for (int i=0;i<count;i++) {
        voice *v=voices+i;
        if (!v->handle) continue;
        if (i>=EFFECTS && v->loop && !v->touched) { stop(v); continue; }
        float gain=v->gain, pan=0;
        int e=v->entity;
        if (i>=EFFECTS && !(v->follow && (e==listener || e<0 || e>=MAX_GENTITIES || entities[e].use_listener))) {
            vec3_t delta; const float *p=v->follow ? entities[e].origin : v->origin;
            VectorSubtract(p,ear,delta);
            float d=VectorLength(delta);
            gain*=v->distance/fmaxf(v->distance,d);
            pan=-DotProduct(delta,left)/fmaxf(1,d);
        }
        mix[used++]=i; mix[used++]=gain*fade*volume->value; mix[used++]=pan;
    }
    if (used) EM_ASM({Module.mix(HEAPF32.subarray($0>>2,($0>>2)+$1),!!$2);},mix,used,paused && paused->integer);
}
void S_FadeSound(float seconds) { fadeStart=Sys_Milliseconds(); fadeDuration=fmaxf(1,seconds*1000); }
void S_SetGlobalAmbientVolumeLevel(float v) { ambient=fmaxf(0,v); }
void S_SetReverb(int room,float level) {}
qboolean S_NeedFullRestart(void) { return qtrue; }
void S_MILES_ReleaseMP3Memory(void) { stop(voices+MOVIE); if (movie) S_ReleaseSong(movie); movie=0; }
qboolean S_MILES_Preload_MP3File(const char *name) { movie=S_RegisterSound(name); return movie>0 && FS_ReadFile(name,NULL)>0; }
qboolean S_MILES_Play_LoadedMP3(int loop) {
    if (!play(voices+MOVIE,movie,loop)) return qfalse;
    voices[MOVIE].gain=1; return qtrue;
}
int MUSIC_CurrentSongChannel(void) { return playing(voices+activeTrack) ? activeTrack : -1; }
void MUSIC_StopChannel(int i) { if (i>=0 && i<2) stop(voices+i); }
void MUSIC_CheckForStoppedSongs(void) {
    if (music_currentsong>=0 && MUSIC_CurrentSongChannel()<0) { music_currentsong=-1; MUSIC_SongEnded(); }
}
void MUSIC_UpdateMusicVolumes(void) {
    float blend=transitionTime ? fminf(1,(Sys_Milliseconds()-transition)/(float)transitionTime) : 1;
    for (int i=0;i<2;i++) if (voices[i].handle) {
        if (i!=activeTrack && blend>=1) { stop(voices+i); continue; }
        float gain=musicGain->value*music_volume*music_songs[voices[i].song].volume;
        voices[i].gain=fmaxf(0,gain*(i==activeTrack ? blend : 1-blend));
    }
}
qboolean MUSIC_PlaySong(const char *name) {
    int n=MUSIC_FindSong(name);
    if (n<0) return qfalse;
    music_song_t *song=music_songs+n;
    int next=1-activeTrack;
    if (!play(voices+next,S_RegisterSong(song->path),song->flags&SONG_LOOP)) return qfalse;
    voices[next].song=n;
    transition=Sys_Milliseconds(); transitionTime=fmaxf(0,song->fadetime*1000);
    activeTrack=next; music_currentsong=n; MUSIC_UpdateMusicVolumes(); return qtrue;
}
