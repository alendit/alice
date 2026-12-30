#pragma once
#import <Metal/Metal.h>

namespace alicept {
// Opt-in diagnostics only. Stage boundaries may change GPU overlap, so use
// normal ALICE_PROFILE intervals, not a sum of these, for performance claims.
struct StageClock {
    MTLCounterSampleBufferDescriptor *descriptor;
    MTLTimestamp cpu=0,gpu=0;
    double msPerTick=0;
    unsigned serial=0;
    void start(id<MTLDevice> device) {
        if (!getenv("ALICE_PROFILE_STAGES")) return;
        if (@available(macOS 11.0,*)) {
            if ([device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
                for (id<MTLCounterSet> set in device.counterSets) {
                    if (![set.name isEqualToString:MTLCommonCounterSetTimestamp]) continue;
                    descriptor=[MTLCounterSampleBufferDescriptor new];
                    descriptor.counterSet=set; descriptor.storageMode=MTLStorageModeShared;
                    [device sampleTimestamps:&cpu gpuTimestamp:&gpu];
                    return;
                }
            }
        }
        fprintf(stderr,"Metal: GPU stage timing unavailable\n");
    }
    void calibrate(id<MTLDevice> device) {
        MTLTimestamp endCPU,endGPU;
        [device sampleTimestamps:&endCPU gpuTimestamp:&endGPU];
        // Metal's paired CPU timestamp is in nanoseconds, not raw Mach ticks.
        if (endGPU>gpu && endCPU>cpu)
            msPerTick=1e-6*double(endCPU-cpu)/double(endGPU-gpu);
    }
};
struct StageSample {
    // Seven path kernels, mist, five bloom levels and final film development.
    enum { Air=7, Bloom=8, Film=13, Count=14 };
    id<MTLCounterSampleBuffer> buffer;
    unsigned used=0;
    void begin(StageClock &clock,id<MTLDevice> device) {
        if (!clock.msPerTick) clock.calibrate(device);
        clock.descriptor.sampleCount=2*Count;
        buffer=[device newCounterSampleBufferWithDescriptor:clock.descriptor error:nil];
        if (!buffer || !clock.msPerTick) {
            fprintf(stderr,"Metal: skipping unavailable stage timestamps\n");
            clock.descriptor=nil; buffer=nil;
        }
    }
    id<MTLComputeCommandEncoder> encoder(id<MTLCommandBuffer> cb,int index) {
        if (buffer) {
            auto pass=[MTLComputePassDescriptor computePassDescriptor];
            auto sample=pass.sampleBufferAttachments[0];
            sample.sampleBuffer=buffer;
            sample.startOfEncoderSampleIndex=2*index;
            sample.endOfEncoderSampleIndex=2*index+1;
            used|=1u<<index;
            return [cb computeCommandEncoderWithDescriptor:pass];
        }
        return [cb computeCommandEncoder];
    }
    void report(StageClock &clock,id<MTLCommandBuffer> cb) {
        // Capture only data owned by this submission. No reference to the
        // current scene, no extra commit, and no render-thread GPU wait.
        auto samples=buffer;
        unsigned mask=used,number=++clock.serial;
        double scale=clock.msPerTick;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> result) {
            if (result.status!=MTLCommandBufferStatusCompleted) return;
            NSData *data=[samples resolveCounterRange:NSMakeRange(0,2*Count)];
            auto t=static_cast<const MTLCounterResultTimestamp *>(data.bytes);
            if (data.length<2*Count*sizeof(*t)) return;
            double ms[Count]={};
            for (int i=0;i<Count;i++) if (mask&(1u<<i)) {
                auto a=t[2*i].timestamp,b=t[2*i+1].timestamp;
                if (b==MTLCounterErrorValue || b<a) return;
                ms[i]=(b-a)*scale;
            }
            double bloom=0;
            for (int i=Bloom;i<Film;i++) bloom+=ms[i];
            printf("Metal stages (ms): %u %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f\n",
                   number,ms[0],ms[1],ms[2],ms[3],ms[4],ms[5],ms[6],ms[Air],bloom,ms[Film]);
        }];
    }
};
} // namespace alicept
