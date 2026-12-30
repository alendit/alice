// clang++ -std=c++17 -Isrc/mac tools/test-pacing.cpp -o build/test-pacing && build/test-pacing
#include "pacing.h"
#include <cassert>
#include <cstdio>
#include <limits>

int main() {
    alicept::Pacing p;
    auto frames=[&](int n,float ms) { while (n--) p.observe(ms,15); };
    p.start(1440,900,15,0);
    assert(p.level==10 && !p.learned);
    frames(47,16); assert(!p.learned);
    frames(1,16); assert(p.learned==10);
    frames(1,80); frames(1,3); frames(6,16);
    frames(20,std::numeric_limits<float>::quiet_NaN()); frames(10,0); frames(1,501);
    assert(p.level==10 && !p.count);
    frames(7,19); assert(p.level==10);
    frames(1,19); assert(p.level==9 && p.learned==10);
    frames(383,11); assert(p.level==9 && p.learned==9);
    frames(1,11); assert(p.level==10);
    frames(8,40); assert(p.level==8);
    frames(512,23); assert(p.level==8 && p.learned==9);
    p.start(1920,1080,15,1000); assert(p.level==8 && !p.learned);
    p.start(1920,1080,15,11); assert(p.level==11);
    frames(127,10); assert(p.level==11);
    frames(1,10); assert(p.level==12);
    frames(4096,6); assert(p.level==16);
    frames(4096,15); assert(p.level==16 && p.learned==16);
    p.start(640,480,15,-9); assert(p.level==16);
    frames(8,17); frames(8,16); frames(8,17); assert(p.level==16);
    frames(8,17); assert(p.level==15);
    p.start(1440,900,15,8); frames(128,13.7f); assert(p.level==9);
    std::puts("Ultra pacing: cold start, saved grid, outliers, sustained overload, recovery and limits passed");
}
