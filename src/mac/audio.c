// OpenAL spatial voices. Keep the Alice soundtrack parser and mood transitions.
#include <AudioToolbox/AudioToolbox.h>
#include <OpenAL/al.h>
#include <OpenAL/alc.h>
#include <OpenAL/MacOSX_OALExtensions.h>
#include "snd_local.h"
#include "client.h"
#include "alias.h"

#define VOICES 48
#define MAX_PCM (64 * 1024 * 1024)
typedef struct { void *bytes; int length; } memory_file;
typedef struct {
    ALuint source;
    int handle, entity, channel, follow, loop, touched, priority, started, suspended;
    vec3_t origin;
} voice;
static ALCdevice *device;
static ALCcontext *context;
enum { MOVIE=2, EFFECTS=3, QUEUE=4, FRAMES=8192 };
static voice voices[VOICES]; // 0/1: crossfading music, 2: cinema, 3+: effects
static alcASASetListenerProcPtr setRoom;
static alcASASetSourceProcPtr setSend;
extern void MUSIC_StopAllSongs(void);
static int activeTrack, transition, transitionTime;
static cvar_t *reverb;
static vec3_t ear;
static int roomType;
static float roomLevel;
static ALuint buffers[MAX_SFX];
static soundEntity_t entities[MAX_GENTITIES];
static int listener, movie, generation, count;
static float ambient=1;
static int fadeStart, fadeDuration;
static cvar_t *volume, *musicGain;
sfx_t s_knownSfx[MAX_SFX];
int s_soundStarted;

// Decode directly out of the virtual filesystem. No untrusted temporary paths.
static OSStatus readBytes(void *file, SInt64 pos, UInt32 n, void *out, UInt32 *got) {
    memory_file *f=file;
    *got=0;
    if (pos<0 || pos>=f->length) return noErr;
    if (n>f->length-pos) n=(UInt32)(f->length-pos);
    memcpy(out, (const char *)f->bytes+pos, n); *got=n;
    return noErr;
}
static SInt64 byteCount(void *file) { return ((memory_file *)file)->length; }
typedef struct {
    memory_file memory;
    AudioFileID file;
    ExtAudioFileRef reader;
    AudioStreamBasicDescription fmt;
} decoder;
static void closeDecoder(decoder *d) {
    if (d->reader) ExtAudioFileDispose(d->reader);
    if (d->file) AudioFileClose(d->file);
    free(d->memory.bytes); memset(d,0,sizeof(*d));
}
static int openDecoder(decoder *d,const char *name) {
    // Own the compressed bytes; the filesystem temp hunk is reset on a level
    // transition. Only the small queue of decoded PCM remains resident.
    void *src=NULL;
    int n=FS_ReadFile(name,&src);
    if (n>0 && n<=MAX_PCM) {
        d->memory.bytes=malloc(n);
        if (d->memory.bytes) memcpy(d->memory.bytes,src,n);
        d->memory.length=n;
    }
    if (src) FS_FreeFile(src);
    AudioStreamBasicDescription fmt={0}; UInt32 size=sizeof(fmt);
    if (!d->memory.bytes || AudioFileOpenWithCallbacks(&d->memory,readBytes,NULL,byteCount,NULL,0,&d->file) ||
        ExtAudioFileWrapAudioFileID(d->file,false,&d->reader) ||
        ExtAudioFileGetProperty(d->reader,kExtAudioFileProperty_FileDataFormat,&size,&fmt) ||
        fmt.mChannelsPerFrame<1 || fmt.mChannelsPerFrame>2 || !(fmt.mSampleRate>0 && fmt.mSampleRate<=192000)) goto fail;
    fmt.mFormatID=kAudioFormatLinearPCM;
    fmt.mFormatFlags=kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked;
    fmt.mBitsPerChannel=16; fmt.mFramesPerPacket=1;
    fmt.mBytesPerPacket=fmt.mBytesPerFrame=fmt.mChannelsPerFrame*2;
    if (ExtAudioFileSetProperty(d->reader,kExtAudioFileProperty_ClientDataFormat,sizeof(fmt),&fmt)) goto fail;
    d->fmt=fmt; return 1;
fail:
    closeDecoder(d); return 0;
}
static ALuint decode(int h) {
    if (!context || h<=0 || h>=MAX_SFX || !s_knownSfx[h].soundName[0]) return 0;
    sfx_t *s=&s_knownSfx[h];
    if (buffers[h] || s->defaultSound) return buffers[h];
    decoder d={0}; UInt32 used=0, cap=65536;
    char *pcm=NULL;
    if (!openDecoder(&d,s->soundName)) goto done;
    AudioStreamBasicDescription fmt=d.fmt;
    while (used<MAX_PCM) {
        if (used==cap) cap*=2;
        char *p=realloc(pcm,cap);
        if (!p) goto done;
        pcm=p;
        AudioBufferList list={1,{{fmt.mChannelsPerFrame,cap-used,pcm+used}}};
        UInt32 frames=(cap-used)/fmt.mBytesPerFrame;
        if (ExtAudioFileRead(d.reader,&frames,&list)) goto done;
        if (!frames) break;
        used+=frames*fmt.mBytesPerFrame;
    }
    if (used && used<MAX_PCM) {
        alGetError();
        alGenBuffers(1,&buffers[h]);
        alBufferData(buffers[h],fmt.mChannelsPerFrame==1 ? AL_FORMAT_MONO16 : AL_FORMAT_STEREO16,pcm,used,fmt.mSampleRate);
        if (alGetError()!=AL_NO_ERROR) { alDeleteBuffers(1,&buffers[h]); buffers[h]=0; }
    }
done:
    free(pcm);
    closeDecoder(&d);
    if (!buffers[h]) { s->defaultSound=qtrue; Com_DPrintf("Could not decode %s\n",s->soundName); }
    else if (getenv("ALICE_AUDIO_TEST")) Com_Printf("OpenAL decoded %s (%u PCM bytes)\n",s->soundName,used);
    return buffers[h];
}
static void stop(voice *v) {
    if (!v->handle) return;
    alSourceStop(v->source); alSourcei(v->source,AL_BUFFER,0);
    v->handle=v->suspended=0;
}
static int playing(voice *v) {
    ALint state=0;
    if (v->suspended) return 1;
    if (v->handle) alGetSourcei(v->source,AL_SOURCE_STATE,&state);
    return state==AL_PLAYING;
}
// Two independent music queues plus a cinematic queue. Refill on the main
// thread so no decoder or game filesystem state crosses an audio callback.
typedef struct {
    decoder d;
    ALuint buffers[QUEUE];
    int song,loop,queued,cursor,frames[QUEUE];
    float gain;
} stream;
static stream streams[EFFECTS];
static void closeStream(int i) {
    stream *t=streams+i;
    if (!t->d.reader) return;
    if (i!=MOVIE && t->song>=0 && t->song<music_numsongs) {
        music_song_t *s=music_songs+t->song;
        s->position=(s->flags&SONG_RESTART) ? 0 : t->cursor;
    }
    ALuint src=voices[i].source;
    alSourceStop(src);
    ALint n=0; alGetSourcei(src,AL_BUFFERS_QUEUED,&n);
    if (n>0 && n<=QUEUE) { ALuint old[QUEUE]; alSourceUnqueueBuffers(src,n,old); }
    alSourcei(src,AL_BUFFER,0);
    alDeleteBuffers(QUEUE,t->buffers);
    closeDecoder(&t->d); memset(t,0,sizeof(*t));
    voices[i].handle=voices[i].suspended=0;
}
static int fill(int i,int slot) {
    stream *t=streams+i;
    AudioStreamBasicDescription *f=&t->d.fmt;
    short pcm[FRAMES*2];
    UInt32 used=0;
    for (int pass=0;pass<2 && used<FRAMES;pass++) {
        UInt32 frames=FRAMES-used;
        AudioBufferList list={1,{{f->mChannelsPerFrame,frames*f->mBytesPerFrame,pcm+used*f->mChannelsPerFrame}}};
        if (ExtAudioFileRead(t->d.reader,&frames,&list)) break;
        used+=frames;
        if (used==FRAMES || !t->loop || ExtAudioFileSeek(t->d.reader,0)) break;
        t->cursor=0;
    }
    if (!used) return 0;
    ALuint b=t->buffers[slot]; alGetError();
    alBufferData(b,f->mChannelsPerFrame==1 ? AL_FORMAT_MONO16 : AL_FORMAT_STEREO16,pcm,used*f->mBytesPerFrame,f->mSampleRate);
    alSourceQueueBuffers(voices[i].source,1,&b);
    if (alGetError()!=AL_NO_ERROR) return 0;
    t->frames[slot]=used; t->queued++;
    return 1;
}
static int startStream(int i,int h,int song,int loop,float gain) {
    if (!s_soundStarted || h<1 || h>=MAX_SFX) return 0;
    closeStream(i);
    stream *t=streams+i;
    if (!openDecoder(&t->d,s_knownSfx[h].soundName)) return 0;
    t->song=song; t->loop=loop; t->gain=gain;
    if (song>=0 && music_songs[song].position>0 && !ExtAudioFileSeek(t->d.reader,music_songs[song].position))
        t->cursor=music_songs[song].position;
    ALuint src=voices[i].source;
    alGetError(); alGenBuffers(QUEUE,t->buffers);
    alSourcei(src,AL_SOURCE_RELATIVE,AL_TRUE); alSourcei(src,AL_LOOPING,AL_FALSE);
    alSource3f(src,AL_POSITION,0,0,0); alSourcef(src,AL_GAIN,gain);
    for (int j=0;j<QUEUE;j++) if (!fill(i,j)) break;
    if (!t->queued) { closeStream(i); return 0; }
    voices[i].handle=h;
    alSourcePlay(src);
    if (getenv("ALICE_AUDIO_TEST")) Com_Printf("OpenAL decoded stream %s (%d queued buffers)\n",s_knownSfx[h].soundName,t->queued);
    return 1;
}
static void pump(int i) {
    stream *t=streams+i;
    if (!t->d.reader || voices[i].suspended) return;
    ALuint src=voices[i].source;
    ALint done=0; alGetSourcei(src,AL_BUFFERS_PROCESSED,&done);
    for (int n=0;n<done && n<QUEUE;n++) {
        ALuint b=0; alSourceUnqueueBuffers(src,1,&b);
        for (int j=0;j<QUEUE;j++) if (t->buffers[j]==b) {
            t->queued--; t->cursor+=t->frames[j]; fill(i,j); break;
        }
    }
    if (!t->queued) { closeStream(i); if (i!=MOVIE && i==activeTrack && music_currentsong>=0) music_songs[music_currentsong].position=0; }
    else if (!playing(voices+i)) alSourcePlay(src);
}
static int importance(int channel,int loop) {
    if (channel==CHAN_DIALOG || channel==CHAN_DIALOG_SECONDARY || channel==CHAN_MENU) return 4;
    if (channel==CHAN_WEAPON || channel==CHAN_VOICE) return 3;
    return loop ? 1 : 2;
}
static void position(voice *v) {
    int e=v->entity;
    int local=v->follow && (e==listener || e<0 || e>=MAX_GENTITIES || entities[e].use_listener);
    alSourcei(v->source,AL_SOURCE_RELATIVE,local);
    if (local) alSource3f(v->source,AL_POSITION,0,0,0);
    else alSourcefv(v->source,AL_POSITION,v->follow ? entities[e].origin : v->origin);
}
static void start(voice *v,int h,int entity,int channel,const float *origin,int loop,float gain,float distance) {
    if (!v) return;
    ALuint buffer=decode(h);
    if (!buffer || !v || !v->source) return;
    stop(v);
    v->handle=h; v->entity=entity; v->channel=channel; v->follow=!origin;
    if (origin) VectorCopy(origin,v->origin);
    v->priority=importance(channel,loop); v->started=Sys_Milliseconds();
    v->loop=loop; v->touched=1;
    alSourcei(v->source,AL_BUFFER,buffer);
    alSourcei(v->source,AL_LOOPING,loop!=0);
    alSourcef(v->source,AL_GAIN,gain<0 ? 1 : gain);
    alSourcef(v->source,AL_REFERENCE_DISTANCE,distance>0 ? distance : 120);
    position(v); alSourcePlay(v->source);
}
void S_Init(int full) {
    reverb=Cvar_Get("s_reverb","1",CVAR_ARCHIVE);
    volume=Cvar_Get("s_volume","0.8",CVAR_ARCHIVE);
    musicGain=Cvar_Get("s_musicvolume","0.8",CVAR_ARCHIVE);
    if (context || getenv("ALICE_MUTE") || (getenv("ALICE_HEADLESS") && !getenv("ALICE_AUDIO_TEST"))) return;
    device=alcOpenDevice(NULL);
    if (device) context=alcCreateContext(device,NULL);
    if (!context || !alcMakeContextCurrent(context)) {
        Com_Printf("OpenAL unavailable, continuing silently\n"); S_Shutdown(qtrue); return;
    }
    alListenerf(AL_GAIN,0);
    alDistanceModel(AL_INVERSE_DISTANCE_CLAMPED);
    for (count=0;count<VOICES;count++) {
        alGenSources(1,&voices[count].source);
        if (alGetError()!=AL_NO_ERROR) break;
    }
    setRoom=(alcASASetListenerProcPtr)alcGetProcAddress(device,"alcASASetListener");
    setSend=(alcASASetSourceProcPtr)alcGetProcAddress(device,"alcASASetSource");
    s_soundStarted=count>EFFECTS;
    music_currentsong=-1;
    Com_Printf("OpenAL: %d voices\n",count);
}
void S_ReleaseSong(int h) {
    if (h<=0 || h>=MAX_SFX) return;
    for (int i=0;i<EFFECTS;i++) if (voices[i].handle==h) closeStream(i);
    for (int i=EFFECTS;i<count;i++) if (voices[i].handle==h) stop(&voices[i]);
    if (buffers[h]) alDeleteBuffers(1,&buffers[h]);
    buffers[h]=0;
    memset(&s_knownSfx[h],0,sizeof(sfx_t));
}
void S_Shutdown(qboolean freeSounds) {
    for (int i=0;i<EFFECTS;i++) closeStream(i);
    if (s_soundStarted) MUSIC_FreeAllSongs();
    for (int i=1;i<MAX_SFX;i++) if (s_knownSfx[i].soundName[0]) S_ReleaseSong(i);
    for (int i=0;i<count;i++) alDeleteSources(1,&voices[i].source);
    if (context) { alcMakeContextCurrent(NULL); alcDestroyContext(context); context=NULL; }
    if (device) { alcCloseDevice(device); device=NULL; }
    memset(voices,0,sizeof(voices)); setRoom=NULL; setSend=NULL;
    count=s_soundStarted=movie=music_numsongs=music_active=0;
}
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
    if (music) { MUSIC_StopAllSongs(); closeStream(MOVIE); }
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
    else { VectorCopy(origin,v->origin); v->touched=1; position(v); alSourcef(v->source,AL_GAIN,gain); }
}
void S_UpdateEntity(int e,const vec3_t origin,const vec3_t vel,qboolean local) {
    if (e<0 || e>=MAX_GENTITIES) return;
    if (origin) VectorCopy(origin,entities[e].origin);
    entities[e].use_listener=local;
}
void S_Respatialize(int e,vec3_t origin,vec3_t axis[3]) {
    if (!s_soundStarted) return;
    listener=e; VectorCopy(origin,ear);
    float dir[]={axis[0][0],axis[0][1],axis[0][2],axis[2][0],axis[2][1],axis[2][2]};
    alListenerfv(AL_POSITION,origin); alListenerfv(AL_ORIENTATION,dir);
}
void S_Update(void) {
    if (!s_soundStarted) return;
    if (reverb->modified) { S_SetReverb(roomType,roomLevel); reverb->modified=qfalse; }
    int pause=paused && paused->integer;
    for (int i=0;i<count;i++) {
        voice *v=voices+i;
        if (!v->handle || v->channel==CHAN_MENU) continue;
        if (pause && !v->suspended && playing(v)) { alSourcePause(v->source); v->suspended=1; }
        if (!pause && v->suspended) { v->suspended=0; alSourcePlay(v->source); }
    }
    for (int i=0;i<EFFECTS;i++) pump(i);
    float fade=fadeDuration ? fmaxf(0,1-(Sys_Milliseconds()-fadeStart)/(float)fadeDuration) : 1;
    alListenerf(AL_GAIN,getenv("ALICE_AUDIO_TEST") ? 0 : fade*fmaxf(0,volume->value));
    for (int i=EFFECTS;i<count;i++) {
        voice *v=&voices[i];
        if (v->handle && (!playing(v) || (!v->suspended && v->loop && !v->touched))) stop(v);
        else if (v->handle && v->follow) position(v);
    }
    Music_Update();
}
void S_FadeSound(float seconds) { fadeStart=Sys_Milliseconds(); fadeDuration=fmaxf(1,seconds*1000); }
void S_SetGlobalAmbientVolumeLevel(float v) { ambient=fmaxf(0,v); }
void S_SetReverb(int room,float level) {
    roomType=room; roomLevel=level;
    if (!setRoom || !setSend || !context) return;
    ALuint on=reverb->integer && level>0;
    ALint preset=room>=0 && room<=12 ? room : ALC_ASA_REVERB_ROOM_TYPE_MediumHall;
    ALfloat wet=fmaxf(0,fminf(1,level));
    setRoom(ALC_ASA_REVERB_ON,&on,sizeof(on));
    if (!on) return;
    setRoom(ALC_ASA_REVERB_ROOM_TYPE,&preset,sizeof(preset));
    for (int i=EFFECTS;i<count;i++) setSend(ALC_ASA_REVERB_SEND_LEVEL,voices[i].source,&wet,sizeof(wet));
}
qboolean S_NeedFullRestart(void) { return qtrue; }
void S_MILES_ReleaseMP3Memory(void) { closeStream(MOVIE); if (movie) S_ReleaseSong(movie); movie=0; }
qboolean S_MILES_Preload_MP3File(const char *name) { movie=S_RegisterSound(name); return movie>0 && FS_ReadFile(name,NULL)>0; }
qboolean S_MILES_Play_LoadedMP3(int loop) { return startStream(MOVIE,movie,-1,loop,1); }
int MUSIC_CurrentSongChannel(void) { return streams[activeTrack].queued ? activeTrack : -1; }
void MUSIC_StopChannel(int i) { if (i>=0 && i<2) closeStream(i); }
void MUSIC_CheckForStoppedSongs(void) {
    if (music_currentsong>=0 && MUSIC_CurrentSongChannel()<0) { music_currentsong=-1; MUSIC_SongEnded(); }
}
void MUSIC_UpdateMusicVolumes(void) {
    float blend=transitionTime ? fminf(1,(Sys_Milliseconds()-transition)/(float)transitionTime) : 1;
    for (int i=0;i<2;i++) if (streams[i].queued) {
        stream *t=streams+i;
        if (i!=activeTrack && blend>=1) { closeStream(i); continue; }
        float gain=musicGain->value*music_volume*music_songs[t->song].volume;
        alSourcef(voices[i].source,AL_GAIN,fmaxf(0,gain*(i==activeTrack ? blend : 1-blend)));
    }
}
qboolean MUSIC_PlaySong(const char *name) {
    int n=MUSIC_FindSong(name);
    if (n<0) return qfalse;
    music_song_t *song=music_songs+n;
    int next=1-activeTrack;
    if (!startStream(next,S_RegisterSong(song->path),n,song->flags&SONG_LOOP,0)) return qfalse;
    transition=Sys_Milliseconds(); transitionTime=fmaxf(0,song->fadetime*1000);
    activeTrack=next; music_currentsong=n; MUSIC_UpdateMusicVolumes(); return qtrue;
}
