// A single request per local connection. Nothing is evaluated as console
// input; the client, not the game, owns filenames and image encoding.
#import <Foundation/Foundation.h>
#include <atomic>
#include <algorithm>
#include <array>
#include <mutex>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include "q_shared.h"
#include "qcommon.h"
#include "control.h"

namespace {
int listener=-1,client=-1,capture=ALICE_NO_CAPTURE;
sockaddr_un address={};
char request[128];
size_t used;
double deadline;
std::atomic<bool> sending{false};
NSMutableDictionary *header;
NSMutableData *pixels;

// Roughly five seconds at 60 Hz. Do not retain frame contents or require a
// synchronous GPU readback. Only the drawable series has an asynchronous writer.
struct Intervals {
    std::array<double,300> ms{};
    size_t count=0,next=0;
    void add(double dt) {
        ms[next]=dt; next=(next+1)%ms.size(); if (count<ms.size()) count++;
    }
    NSDictionary *report() const {
        if (!count) return @{@"samples":@0};
        auto sorted=ms;
        std::sort(sorted.begin(),sorted.begin()+count);
        auto pct=[&](size_t p) { return @(round(sorted[(count*p-1)/100]*100)/100.); };
        auto over=[&](double v) { return @(sorted.begin()+count-std::upper_bound(sorted.begin(),sorted.begin()+count,v)); };
        return @{@"samples":@(count),@"p50":pct(50),@"p95":pct(95),@"p99":pct(99),
                 @"max":pct(100),@"over20":over(20),@"over25":over(25),@"over33":over(33)};
    }
};
Intervals frames,gpu,display;
unsigned gridW,gridH;
std::mutex displayLock;
double lastPresentation;


void cleanup() {
    if (listener>=0) { close(listener); unlink(address.sun_path); }
    if (client>=0) close(client);
}
bool nonblocking(int fd) { return fcntl(fd,F_SETFL,O_NONBLOCK)==0; }
void discard() {
    close(client); client=-1; used=0; capture=ALICE_NO_CAPTURE;
    pixels=nil; header=nil;
}
void reply(NSDictionary *fields) {
    const int fd=client;
    NSData *json=[NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
    NSData *image=pixels;
    pixels=nil; header=nil; client=-1; used=0; capture=ALICE_NO_CAPTURE;
    // Bound the number of images in flight and never wait for the CLI on the
    // render thread, even if a reader stops partway through a Retina image.
    sending=true;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        double end=NSProcessInfo.processInfo.systemUptime+10;
        bool ok=true;
        for (NSData *part in @[json,[NSData dataWithBytes:"\n" length:1],image ?: [NSData data]]) {
            auto p=(const char *)part.bytes;
            size_t left=part.length;
            while (ok && left) {
                pollfd out={fd,POLLOUT,0};
                int ms=int(1000*(end-NSProcessInfo.processInfo.systemUptime));
                if (ms<=0 || poll(&out,1,ms)<=0) { ok=false; break; }
                ssize_t n=send(fd,p,left,0);
                if (n<0 && (errno==EAGAIN || errno==EINTR)) continue;
                if (n<=0) { ok=false; break; }
                p+=n; left-=n;
            }
        }
        close(fd); sending=false;
    });
}
NSString *value(const char *name) { return [NSString stringWithUTF8String:Cvar_VariableString(name)] ?: @""; }
// Only live, non-archived renderer controls, with explicit domains. No map
// loads, file operations, binds, game commands or arbitrary variable access.
struct Setting { const char *name; int maximum; const char *choices; };
const Setting settings[]={
    {"r_ptQuality",0,"performance balanced quality native"}, {"r_ptUpscaler",0,"detail metalfx spatial"},
    {"r_ptSamples",16}, {"r_ptBounces",12}, {"r_ptReSTIR",1}, {"r_ptDenoiser",1}, {"r_ptSharpness",100}, {"r_ptLocalColor",100}, {"r_ptPortrait",100},
    {"r_ptReconstruction",1}, {"r_ptAdaptive",1}, {"r_ptFreeze",1},
    {"r_rtHistory",1}, {"r_rtBudgetMS",80}, {"r_rtScale",1}, {"r_rtGI",1},
    {"r_rtShadows",1}, {"r_rtReflections",1}, {"r_rtAO",1}
};
bool valid(Setting s,NSString *v) {
    if (s.choices) return [[@(s.choices) componentsSeparatedByString:@" "] containsObject:v];
    bool scale=!strcmp(s.name,"r_rtScale");
    const char *text=v.UTF8String;
    if (!*text || text[strspn(text,scale ? "0123456789." : "0123456789")]) return false;
    char *end;
    double n=strtod(text,&end);
    return end!=text && !*end && n>=0 && n<=s.maximum && (!scale || n==0 || n>=.25);
}
void process(NSString *line) {
    NSArray<NSString *> *parts=[line componentsSeparatedByString:@" "];
    header=[@{@"pid":@(getpid()),@"map":value("mapname"),@"mode":value("r_metal")} mutableCopy];
    if ([line isEqual:@"shot"]) capture=ALICE_SHOT;
    else if ([line isEqual:@"compare"]) capture=ALICE_PAIR;
    else if ([line isEqual:@"compare fresh"]) capture=ALICE_FRESH_PAIR;
    else if ([line isEqual:@"timings"]) {
        Intervals current;
        { std::lock_guard<std::mutex> guard(displayLock); current=display; }
        header[@"frameMS"]=frames.report(); header[@"gpuIntervalMS"]=gpu.report();
        header[@"presentMS"]=current.report();
        if (gridW) header[@"lastLightingGrid"]=@[@(gridW),@(gridH)];
        reply(header);
    } else if ([line isEqual:@"status"]) {
        for (auto s:settings) header[@(s.name)]=value(s.name);
        reply(header);
    } else if ((parts.count==2 && [parts[0] isEqual:@"get"]) || (parts.count==3 && [parts[0] isEqual:@"set"])) {
        for (auto s:settings) if ([parts[1] caseInsensitiveCompare:@(s.name)]==NSOrderedSame) {
            if (parts.count==3) {
                if (!valid(s,parts[2])) { AliceControlError("invalid renderer value"); return; }
                Cvar_Set(s.name,parts[2].UTF8String);
            }
            reply(@{@(s.name):value(s.name)}); return;
        }
        AliceControlError("not a supported renderer variable; see status");
    } else AliceControlError("expected status, timings, get, set, shot or compare");
}
} // namespace

int AliceControlStart() {
    char dir[64];
    snprintf(dir,sizeof(dir),"/tmp/alice-ctl-%u",getuid());
    struct stat st;
    if ((mkdir(dir,0700) && errno!=EEXIST) || lstat(dir,&st) || !S_ISDIR(st.st_mode) ||
        st.st_uid!=getuid() || (st.st_mode&077)) return 0;
    address.sun_family=AF_UNIX; address.sun_len=sizeof(address);
    snprintf(address.sun_path,sizeof(address.sun_path),"%s/%d.sock",dir,getpid());
    int fd=socket(AF_UNIX,SOCK_STREAM,0);
    if (fd<0) return 0;
    unlink(address.sun_path); // stale socket following PID reuse
    if (!nonblocking(fd) || bind(fd,(sockaddr *)&address,sizeof(address)) || listen(fd,4)) {
        close(fd); return 0;
    }
    listener=fd; atexit(cleanup);
    printf("Local renderer control enabled: tools/alice-ctl --pid %d status\n",getpid());
    return 1;
}
int AliceControlActive() { return listener>=0; }
void AliceControlFrameMS(double ms) { frames.add(ms); }
void AliceControlGPUMS(double ms) { if (listener>=0) gpu.add(ms); }
void AliceControlGrid(unsigned w,unsigned h) { gridW=w; gridH=h; }
void AliceControlPresented(double seconds) {
    // Zero denotes a drawable that was never shown. The next valid delta
    // then spans the entire gap, not just the final refresh interval.
    std::lock_guard<std::mutex> guard(displayLock);
    if (!(seconds>lastPresentation)) return;
    if (lastPresentation) display.add((seconds-lastPresentation)*1000.);
    lastPresentation=seconds;
}
void AliceControlPoll() {
    if (listener<0 || sending) return;
    if (client<0) {
        client=accept(listener,nullptr,nullptr);
        if (client<0) return;
        uid_t uid; gid_t gid; int one=1;
        if (getpeereid(client,&uid,&gid) || uid!=getuid() || !nonblocking(client) ||
            setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof(one))) { discard(); return; }
        deadline=NSProcessInfo.processInfo.systemUptime+3;
    }
    if (NSProcessInfo.processInfo.systemUptime>deadline) { discard(); return; }
    ssize_t n=recv(client,request+used,sizeof(request)-used,0);
    if (n<0 && (errno==EAGAIN || errno==EINTR)) return;
    if (n<=0) { discard(); return; }
    used+=n;
    if (request[used-1]!='\n' && used<sizeof(request)) return;
    if (request[used-1]!='\n') { AliceControlError("request too long"); return; }
    for (size_t i=0;i<used-1;i++) if (request[i]<' ' || request[i]>'~') {
        AliceControlError("expected one ASCII request"); return;
    }
    request[used-1]=0;
    process([NSString stringWithUTF8String:request]);
}
int AliceControlCapture() { return capture; }
void AliceControlError(const char *error) { reply(@{@"error":@(error)}); }
unsigned char *AliceControlPixels(int w,int h,int gridW,int gridH,unsigned sequence,float time) {
    if (w<=0 || h<=0 || size_t(w)*h>4096*4096) { AliceControlError("invalid or oversized capture"); return nullptr; }
    bool pair=capture!=ALICE_SHOT;
    header[@"width"]=@(w); header[@"height"]=@(h);
    if (pair) {
        header[@"grid"]=@[@(gridW),@(gridH)]; header[@"spp"]=@[@1,@8];
        header[@"sequence"]=@(sequence); header[@"gameTime"]=@(time);
        header[@"fresh"]=@(capture==ALICE_FRESH_PAIR);
    }
    pixels=[NSMutableData dataWithLength:size_t(w)*h*4*(pair ? 2 : 1)];
    capture=ALICE_NO_CAPTURE;
    return (unsigned char *)pixels.mutableBytes;
}
void AliceControlEndFrame() {
    if (pixels) reply(header);
    else if (capture) AliceControlError("no matching view this frame; compare needs an active pathtraced world");
}
