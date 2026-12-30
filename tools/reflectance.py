"""Private offline intrinsic-image estimates for the path renderer. NumPy + Pillow only.

Paint is in the engine's perceptual space (linear RGB = paint squared). The
log-illumination estimate is consequently half a linear log exposure. This is
a constrained prior, not a recovery of ground truth from a single image.
"""
from collections import defaultdict
from dataclasses import dataclass
from pathlib import PurePosixPath
import re
import struct

import numpy as np
from PIL import Image

from augment import ftx


@dataclass(frozen=True)
class Response:
    rough: float             # perceptual GGX roughness
    metal: float             # effective conductor coverage, not brightness
    relief: float            # cap per tangent slope, before renderer scale
    light: float             # fraction of estimated illumination to remove
    glint: float = 0         # fraction of plausible painted highlights to remove


PROFILES = {
    'paint':    Response(.76, 0, .065, .12),
    'art':      Response(.74, 0, .015, 0),
    'skin':     Response(.62, 0, 0, 0),
    'hair':     Response(.55, 0, .045, 0),
    'fabric':   Response(.87, 0, .055, .16),
    'leather':  Response(.58, 0, .10, .22, .10),
    'bone':     Response(.63, 0, .09, .18, .07),
    'stone':    Response(.79, 0, .32, .40, .10),
    'brick':    Response(.78, 0, .28, .34, .08),
    'tile':     Response(.48, 0, .12, .20, .17),
    'marble':   Response(.40, 0, .055, .20, .19),
    'wood':     Response(.64, 0, .21, .32, .12),
    'bark':     Response(.84, 0, .34, .41, .06),
    'ground':   Response(.89, 0, .26, .36),
    'organic':  Response(.74, 0, .19, .25, .08),
    'ice':      Response(.35, 0, .10, .18, .18),
    'alloy':    Response(.40, .80, .115, .31, .30),
    'weathered':Response(.51, .67, .145, .34, .23),
    'coated':   Response(.51, .09, .085, .16, .15),
}

# Review takes precedence over noisy detail hints. E.g. checkerboard uses
# detail_metal03; the queen's organic surfaces are not conventional masonry.
REVIEW = {
    'enlarged/dirt_wall1_4': 'ground', 'enlarged/dirt_wall2_9': 'ground',
    'enlarged/drt_loose1_1': 'ground', 'enlarged/rock_06': 'stone',
    'enlarged/bark_01': 'bark', 'enlarged/bark3_1': 'bark',
    'metal/metal1_33': 'weathered', 'metal/metal1_2sh': 'weathered',
    'metal/bmetal1_1': 'weathered', 'metal/gear_metal1_1sh': 'weathered',
    'metal/brn_01': 'alloy', 'metal/bras_old03': 'alloy',
    'wall/brmetal1_1': 'weathered', 'wall/brmetal1_2': 'weathered',
    'wall/brmetal1_3': 'weathered', 'wall/brick_moss1_1': 'brick',
    'floor/tile1_1': 'tile', 'floor/carpet1_2': 'fabric',
    'natural/rock_wall2_1': 'stone', 'natural/rok_lvaxl02_or': 'stone',
    'natural/cave_01': 'stone', 'chess/bw_shortpost_base1_2': 'stone',
    'chess/bw_brick5_4': 'brick', 'chess/checkerbrd1_1': 'tile',
    'chess/bw_marble1_4_sm': 'marble', 'wood/wood_beam1_3': 'wood',
    'wood/wood_beam1_4': 'wood', 'wood/gry_wood1_5': 'wood',
    'wood/rwood1_7': 'wood', 'detail/gear04_2sh': 'alloy',
    'queen/q_wall1_1': 'organic', 'queen/q_brick1_1': 'organic',
}
HERO = {'blinkface': 'skin', 'body3': 'skin', 'body': 'fabric', 'body2': 'fabric',
        'bowstraps': 'fabric', 'hair': 'hair', 'r_arm': 'skin', 'skull': 'bone',
        'g_face': 'skin', 'g_arm': 'skin', 'rage_face': 'skin', 'rage_arm': 'skin', 'ragehair': 'hair',
        'backhorns': 'bone', 'rage_claw': 'skin', 'grasshoppertea/headgear/skin01': 'organic'}
HINTS = {'iced': 'ice', 'carpet': 'fabric', 'grass': 'organic', 'viny': 'organic',
         'smooth': 'paint', 'metal': 'coated', 'jumble': 'paint'}


def detail_hints(shaders):
    """Associate authored microtexture families with the *base*, never the mask."""
    result = defaultdict(set)
    for s in shaders.values():
        tags = set()
        for t in s['stages']:
            if t['detail']:
                m = re.search(r'/detail_([a-z]+)\d+\.', t['image'])
                if m:
                    tags.add(m[1])
        for t in s['stages']:
            if not t['detail'] and t['tcgen'] == 'base' and not t['image'].startswith('$'):
                result[ftx(t['image'])].update(tags)
    return {n: sorted(v) for n, v in result.items() if v}


def profile(name, hints):
    p = PurePosixPath(name)
    root, family, stem = p.parts[0], p.parts[1], p.stem
    actor = name.removeprefix('models/alice/')[:-4]
    if name.startswith('models/alice/') and actor in HERO:
        return HERO[actor], 'hero'
    if root == 'models':
        # Mixed UV atlases: no illumination transfer between unrelated islands.
        if family.startswith('banner'):
            return 'fabric', 'model'
        if family in ('barrel', 'table', 'chair02', 'wheelbarrow'):
            return 'wood', 'model'
        if family == 'giant' or family.startswith(('mushroom', 'vine', 'kelp')):
            return 'organic', 'model'
        return 'art', 'protected paint'
    short = name[len('textures/'):-4]
    if short in REVIEW:
        return REVIEW[short], 'review'
    if re.search('painting|window|wndw|sign|glow|fire|wallpaper|picture|light|glass|starfield|clockface|mural|write|faces|bulb|lava|unlit', stem):
        return 'art', 'protected paint'
    # A specific paint name beats a generic material detail (especially metal).
    for pattern, kind in (
        ('checkerbrd', 'tile'), ('marb', 'marble'), ('carpet|curtain', 'fabric'),
        ('bark|birch|root_', 'bark'), ('wood|^wod_|charred_wd', 'wood'),
        ('brick|brk', 'brick'), ('rock|stone|concrete|cement|^rok_|cave|stalag', 'stone'),
        ('dirt|drt|muddy', 'ground'), ('^ice', 'ice'), ('^til[e_]|roof_tile', 'tile'),
        ('rust|brmetal|bmetal|pot_metal', 'weathered'), ('bronze|bras|gear|screw|iron|metal|^irn_', 'alloy')):
        if re.search(pattern, stem):
            return kind, 'motif'
    if family == 'metal':
        return 'weathered', 'folder'
    if family == 'wood':
        return 'wood', 'folder'
    if len(hints) == 1:
        kind = HINTS.get(hints[0], hints[0])
        if kind in PROFILES:
            return kind, 'detail'
    return 'paint', 'fallback'


def box(a, r, tile):
    """Centered box mean, including opposite edges of world tiles only."""
    n = 2*r+1
    for axis in (0, 1):
        pad = [(0, 0)]*a.ndim
        pad[axis] = (r+1, r)
        sums = np.pad(a, pad, mode='wrap' if tile else 'edge').cumsum(axis=axis, dtype=np.float64)
        a = (sums[n:]-sums[:-n]) if axis == 0 else (sums[:, n:]-sums[:, :-n])
        a = (a/n).astype(np.float32)
    return a


def next_pixel(a, axis, tile):
    b = np.roll(a, -1, axis=axis)
    if not tile:
        if axis:
            b[:, -1] = a[:, -1]
        else:
            b[-1] = a[-1]
    return b


def illumination(log_y, rgb, tile):
    """Fit a screened Poisson field to broad, achromatic, non-step gradients.

    Strong paint edges (including neutral checker boundaries) and gradients
    with a change of hue have low confidence. Reconstruct only the coherent
    part. Periodic BC on tiles, zero normal flux on a model via even reflection.
    """
    h, w = log_y.shape
    r = max(1, min(h, w)//48)
    low = box(box(log_y, r, tile), r, tile)
    chroma = box(box(rgb, r, tile), r, tile)
    chroma = (chroma+.02)/(chroma.sum(axis=2, keepdims=True)+.06)
    div = np.zeros_like(low)
    for axis in (0, 1):
        d = next_pixel(low, axis, tile)-low
        c = next_pixel(chroma, axis, tile)-chroma
        # A blurred step occupies ~2r texels. Gate by the estimated step
        # amplitude, not by the unscaled per-texel derivative.
        span = 2*r+1
        weight = 1/(1+(d*span/.22)**4+(c*c).sum(axis=2)*(span/.038)**2)
        flux = weight*d
        div += np.roll(flux, 1, axis=axis)-flux
    if not tile:
        div = np.pad(div, ((0, h), (0, w)), mode='symmetric')
    # D^T D eigenvalues and a small screen to limit long-range drift.
    y = np.sin(np.pi*np.fft.fftfreq(div.shape[0]))[:, None]**2
    x = np.sin(np.pi*np.fft.rfftfreq(div.shape[1]))[None, :]**2
    spectrum = np.fft.rfft2(div)/(4*(x+y)+(3/max(w, h))**2)
    spectrum[0, 0] = 0
    return np.fft.irfft2(spectrum, s=div.shape, axes=(0, 1))[:h, :w].astype(np.float32)


def smooth(x):
    t = np.clip(x, 0, 1)
    return t*t*(3-2*t)


def hero_zones(stem, y, rough, metal, relief, remove):
    """Soft UV masks fitted to the supplied sheets; never reinterpret facial lines as depth."""
    h, w = y.shape
    u = (np.arange(w, dtype=np.float32)[None, :]+.5)/w
    v = (np.arange(h, dtype=np.float32)[:, None]+.5)/h
    def oval(cx, cy, rx, ry):
        return smooth((1-((u-cx)/rx)**2-((v-cy)/ry)**2)*3)
    if stem in ('body3', 'blinkface'):
        eye = oval(.989, .378, .079, .047)
        if stem == 'body3':
            eye += oval(.652, .379, .093, .045)
        rough -= .23*eye*smooth((y-.06)/.22)
    elif stem == 'body':
        lower = smooth((v-.49)/.05)
        boot = lower*smooth((.51-u)/.04)
        buckles = boot*smooth((u-.24)/.04)*smooth((v-.63)/.05)*smooth((.89-v)/.04)*smooth((y-.22)/.17)
        rough -= .32*boot+.13*buckles
        metal += .62*buckles
        neck = oval(.17, .01, .13, .077)
        relief *= 1-neck
        rough -= .23*neck
        remove *= (1-neck)*(1-lower)
    elif stem == 'body2':
        apron = smooth((u-.565)/.035)*smooth((.92-u)/.035)*smooth((.61-v)/.045)
        rough -= .065*apron
        remove *= 1-apron
    elif stem in ('r_arm', 'g_arm'):
        cuff = smooth((.167-v)/.025)*smooth((.77-u)/.025)
        rough += .23*cuff
        relief += .04*cuff
    elif stem == 'ragehair':
        horn = smooth((u-.40)/.20)*smooth((v-.42)/.10)
        rough += .13*horn
        relief += .06*horn


def solve(rgb, name, kind):
    """Return source-sized log gain and XY/roughness/coverage. No learned input."""
    tile = name.startswith('textures/')
    p = PROFILES[kind]
    y = .299*rgb[..., 0]+.587*rgb[..., 1]+.114*rgb[..., 2]
    log_y = np.log(y+.045)
    fine = box(log_y, 1, tile)
    mid = box(fine, 3, tile)
    grain = box(np.abs(log_y-fine), 1, tile)
    # Bright, locally less saturated lobes are more likely painted glints than
    # a bright pigment. Never scrub individual high-frequency texels.
    sat = (rgb.max(axis=2)-rgb.min(axis=2))/(.12+y)
    neutral = smooth(.5+(box(sat, 4, tile)-box(sat, 1, tile))*4)
    sheen = smooth((fine-mid-.028)/.27)*neutral*smooth((y-.16)/.27)
    dark = smooth((y-.025)/.115)
    rough = np.full_like(y, p.rough)
    metal = np.full_like(y, p.metal)
    relief = np.full_like(y, p.relief)
    remove = np.full_like(y, p.light)
    if kind == 'weathered':
        # Reduce conductor coverage in warm, rough oxide patches. Do not
        # apply this prior to polished brass, gold trim or painted wood.
        warm = (rgb[..., 0]-rgb[..., 2])/(.10+y)
        oxide = smooth((box(warm, 1, tile)-.035)/.37+.65*grain)
        metal *= 1-.86*oxide
        rough += .21*oxide
    if kind not in ('skin', 'art'):
        rough += .085*smooth(grain/.18)-.15*p.glint*sheen
    if name.startswith('models/alice/'):
        hero_zones(PurePosixPath(name).stem, y, rough, metal, relief, remove)
    gain = np.zeros_like(y)
    if p.light:
        # Preserve the average value of the tile rather than normalizing the
        # palette between maps. Leave UV gutters and extreme highlights alone.
        strength = dark*smooth((1-rgb.max(axis=2))/.14)
        mask = strength*remove
        light = illumination(log_y, rgb, tile)
        field = light+p.glint*.32*sheen/p.light
        center = (mask*y*field).sum()/max(1e-6, (mask*y).sum())
        gain = -.15*np.tanh(mask*(field-center)/.15)
    # Recover only a band of relief, suppress colored print boundaries and
    # ambiguous shadows. Linear XY remains filterable, 128 is exactly flat.
    height = .35*log_y+.65*fine-mid
    channels = []
    for axis in (1, 0):
        d = next_pixel(height, axis, tile)-height
        chroma = next_pixel(sat, axis, tile)-sat
        edge = d/(1+12*chroma**2)
        prev = np.roll(edge, 1, axis=axis)
        if not tile:
            if axis:
                prev[:, 0] = 0
            else:
                prev[0] = 0
        slope = relief*np.tanh(2.6*(edge+prev))*(.4+.6*dark)
        channels.append(128-63.75*slope)
    detail = np.stack((*channels, 255*np.clip(rough, .33, .95), 255*metal), axis=2)
    return gain, np.uint8(np.clip(detail+.5, 0, 255))


def reconstruct(raw, paint, name, kind):
    w, h, flag = struct.unpack_from('<3i', raw)
    x, y, alpha = struct.unpack_from('<3i', paint)
    f = x//w
    if (flag not in (0, 1) or flag != alpha or f not in (2, 4) or (x, y) != (w*f, h*f) or max(x, y) > 2048 or
            len(raw) != 12+w*h*4 or len(paint) != 12+x*y*4):
        raise ValueError(f'{name}: expected matching 2x/4x paint')
    if flag:
        mask = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)[..., 3]
        enlarged = np.frombuffer(paint, np.uint8, offset=12).reshape(h, f, w, f, 4)
        if np.any(enlarged[..., 3] != mask[:, None, :, None]):
            raise ValueError(f'{name}: modified source alpha')
    base = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)[..., :3]
    gain, aux = solve(base.astype(np.float32)/255, name, kind)
    if np.any(gain):
        # Bilinear log gains with a one-texel halo; RGB ratios stay fixed and
        # learned brush strokes are never used as a surface signal.
        halo = np.pad(gain, 1, mode='wrap' if name.startswith('textures/') else 'edge')
        up = Image.fromarray(halo).resize((x+2*f, y+2*f), Image.Resampling.BILINEAR)
        factor = np.exp(np.asarray(up)[f:-f, f:-f])
        rgba = np.frombuffer(paint, np.uint8, offset=12).reshape(y, x, 4).copy()
        rgb = rgba[..., :3]
        factor = np.minimum(factor, 255/np.maximum(1, rgb.max(axis=2).astype(np.float32)))
        rgb[:] = np.uint8(rgb*factor[..., None]+.5)
        paint = paint[:12]+rgba.tobytes()
    return paint, struct.pack('<3i', w, h, 1)+aux.tobytes(), gain
