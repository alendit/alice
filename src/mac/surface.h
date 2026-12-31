#pragma once
#include "metal.h"
#include <string>

namespace alicescene {
// A role is a property of the original sheet, not of its replacement pixels.
// IDs are shared with look.metal and the WebGPU surface program.
inline unsigned role(const char *name) {
    std::string s(name ? name : "");
    for (char &c:s) if (c>='A' && c<='Z') c+='a'-'A';
    if (s.find("/lamp_wall")!=s.npos || s.find("/lamp_floor")!=s.npos || s.find("/lantern")!=s.npos)
        return 0xffffffffu;
    if (s=="models/mushroom02/skin01.tga") return 0xfffffffau;
    if (s=="models/alice/body3.tga") return 0xfffffffdu;
    if (s=="models/alice/blinkface.tga") return 0xfffffffcu;
    if (s=="models/alice/hair.tga") return 0xfffffffbu;
    if (!s.compare(0,13,"models/alice/") || !s.compare(0,18,"models/characters/")) return 0xfffffffeu;
    return 0;
}
// Only the primary, untransformed base of an opaque static program can
// bound relief. Independent microtexture layers don't change that basis.
inline bool reliefBase(const AliceVertex &v,const AliceLayers *layers,unsigned count) {
    if (v.emission || (v.flags&65535u) || v.scroll[0] || v.scroll[1]) return false;
    if (!v.layers) return true;
    if (v.layers>count || (v.layers&ALICE_UNLIT_STACK)) return false;
    const auto &l=layers[v.layers-1];
    const float *m=l.transform[0],*d=l.offset[0];
    return l.image[0]==v.diffuse && m[0]==1 && !m[1] && !m[2] && m[3]==1 &&
           !d[0] && !d[1] && !d[2] && !d[3] && !(l.blend[0]&(8|16));
}
}
