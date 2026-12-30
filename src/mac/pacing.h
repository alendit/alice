#pragma once
#include <algorithm>
#include <cmath>

namespace alicept {
// Fractions of Performance's lighting ceiling, not of the drawable. Never
// reduce camera rays, output textures, simulation rate or the UI here.
struct Pacing {
    static constexpr int low=8, high=16, window=8;
    int level=0, learned=0;
    int count=0, headroom=0, cooldown=0, steady=0;
    bool borderline=false;
    float sum=0, slowest=0, fastest=0;

    void start(int width,int height,float budget,int saved) {
        *this=Pacing{};
        // 400x225 equivalent at 1440x900, less when native visibility is
        // expensive. A settled measurement supersedes this cold estimate.
        float estimate=10*std::sqrt((budget/15.f)*(1440.f*900/(float(width)*height)));
        level=saved>=low && saved<=high ? saved : std::clamp(int(std::round(estimate)),low,high);
    }
    void observe(float ms,float budget) {
        if (!(ms>0 && ms<500)) return;
        if (!count) slowest=fastest=ms;
        sum+=ms; slowest=std::max(slowest,ms); fastest=std::min(fastest,ms);
        if (++count<window) return;
        // Both long completions and the short ones immediately following
        // them are common with three frames in flight. Drop the extremes.
        float ratio=(sum-slowest-fastest)/((window-2)*budget);
        count=0; sum=0;
        if (cooldown) --cooldown;
        if (ratio>1.12f) {
            steady=headroom=0;
            // Require a second window for a marginal miss, but react to a
            // heavy scene in just eight valid samples.
            if (ratio<1.20f && !borderline) { borderline=true; return; }
            borderline=false;
            if (level>low) {
                level=std::clamp(int(std::round(level/std::sqrt(ratio))),low,level-1);
                cooldown=384/window;
            }
            return;
        }
        borderline=false;
        if (++steady==48/window) learned=level;
        headroom=ratio<.93f ? headroom+1 : 0;
        // Recover one step only after sustained headroom. Don't keep
        // testing a size that recently missed its budget.
        if (!cooldown && headroom>=128/window && level<high) {
            ++level;
            steady=headroom=0;
        }
    }
};
} // namespace alicept
