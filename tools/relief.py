#!/usr/bin/env python3
"""Rebuild private, tileable relief from installed tiles, never from screenshots.

Output is a separate archive. It contains NO replacement color, model or script.
RL1 payload = <width,height,depth Q16 | response<<16> + RGBA8 tangent slopes, height, peak.
The last byte conservatively bounds the 13x13 neighbourhood for short ray skips.
"""
import argparse
from contextlib import closing
from collections import Counter
from pathlib import Path
import struct
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

import cv2
import numpy as np

from alice_data import Assets
import relief_campaign as campaign

# Reviewed tiles only. In particular NOT the other keep_brick*, wind*, portrait,
# floor plaques, hedgepost icons, transparency variants, mixed masks or models.
RECIPES = {
    'granite': .035, 'brick': .026, 'pale': .018, 'cobble': .031,
    'rock': .024, 'earth': .015, 'bark': .023, 'plank': .012,
    'iron': .007, 'weave': .0035, **campaign.DEPTH,
}
GROUPS = {
    'granite': {
        'chess': 'bw_stone_wall1_1 bw_stone_wall1_5',
    },
    'brick': {
        'chess': 'bw_brick3_1 bw_brick3_2 bw_brick3_4 bw_brick4_1 bw_brick5_1 gry_brk3_1 gry_brk3_4',
        'chess_red': 'bw_brick3_2 bw_brick3_3 bw_brick3_4 bw_brick4_1 gry_brk3_1',
        'enlarged': 'temple_stone1_2sh',
        'floor': 'stone_floor01',
        'gnome': 'brick7_1sh brick8_1sh brick8_2sh floor_stone1_1sh floor_tile1_1sh stone01_1sh',
        'queen': 'keep_brick1_2sh keep_brick2_1sh q_brick1_1',
        'wall': (
            'block_09sh brick3_1sh brick3_3sh brick_moss1_1 brick_moss1_2 brick_moss2_1 brick_moss2_2 '
            'brick_moss2_3 brick_moss3_1 brick_moss_crack1_1 brick_moss_crack1_2 brk_brn01 brk_out1 '
            'brk_out5 brk_out6 brk_redbrn gbrk_sch3_19 gbrk_sch3_20 hedgewall01_1sh swrl_brick1_1 '
            'swrl_brick1_2'),
    },
    'pale': {
        'chess': 'bw_brick2_1 bw_brick5_4 bw_brick5_5 gry_brk2_11',
        'chess_red': 'bw_brick2_1',
    },
    'cobble': {
        'chess': 'bw_rock_wall1_1 bw_rock_wall1_2 bw_rock_wall1_3 bw_rock_wall1_4',
        'chess_red': 'bw_rock_wall1_1 bw_rock_wall1_2 bw_rock_wall1_3 bw_rock_wall1_4',
        'jlair': 'brick1_1 brick1_2',
        'wall': 'brick1_2sh brick1sh brick2_1 rock_wall_2_1',
    },
    'rock': {
        'enlarged': 'limestone1_1 mossrocks01_1sh rock_03 rock_04 rock_06 rock_wall',
        'natural': 'cave_01 cave_03 cave_04 cave_05 cave_08 rock_wall1_1 rock_wall1_6 rock_wall1_8 rock_wall2_1 rok_lvas01 rok_lvaxl02 rok_lvaxl05',
    },
    'earth': {
        'chess': 'bw_dirt_wall2_9',
        'chess_red': 'bw_dirt_wall2_9',
        'enlarged': (
            'dirt_wall1_4 dirt_wall1_5 dirt_wall1_slimy dirt_wall2_1 dirt_wall2_11 dirt_wall2_9 '
            'dirt_wall2_slimy dirt_wall4_1 dirt_wall4_2 dirt_wall4_3 grnd_drt1_11 grnd_drt1_13'),
        'floor': 'concretemoss grass02_1sh stone_grass02 stone_grass04',
        'natural': 'moss1_2',
        'gnome': 'plaster1_3sh',
    },
    'bark': {
        'enlarged': ('bark1_1 bark2_1 bark3_1 bark_01 bark_03 bark_05 bark_07 bark_08 '
                     'birch_01 root_01 vines_sideways1_3'),
    },
    'plank': {
        'chess': 'bw_woodfloor01sh',
        'chess_red': 'bw_woodfloor01sh',
        'enlarged': 'scary_wood1_4',
        'floor': 'wood_tile_flr2_1',
        'wood': ('plank_grundgy1sh wood_beam1_3 woodfloor01ash woodfloor01bsh woodfloor01sh woodfloor03sh '
                 'brn_flt04 gn_win_frame01 rwood1_15 rwood1_17 rwood1_7 rwood2_1 wood_beam1_4'),
        'ceiling': 'wod_grnshing01',
        'jlair': 'shingles1_1',
    },
    'iron': {
        'metal': (
            'biron1_6 biron1_7 biron1_8 brn_01 brn_02 brn_m01 brn_m02 brn_m03 brn_plr01 brn_plrs02 '
            'brn_plrs03 brn_s01 brn_s03 grn_01 grn_02 grn_m01 grn_m02 grn_m03 grn_plr01 grn_plrs01 '
            'grn_plrs03 hedgebolts01_1sh hedgebolts01_2sh metal1_32 metal_trim1_1 screw1_7 tin_02'),
    },
    'weave': {
        'floor': 'carpet1_12 carpet1_2 skcarpet1sh skcarpet2ash skcarpet2end skcarpet2sh',
    },
}


def materials():
    for kind, folders in GROUPS.items():
        for folder, stems in folders.items():
            for stem in stems.split():
                yield f'textures/{folder}/{stem}.ftx', kind
    yield from campaign.variants()


def blur(a, sigma):
    return cv2.GaussianBlur(a, (0, 0), sigma)


def unit(a):
    return np.clip(a, 0, 1)


def envelope(h):
    # Upper bound in the quantized domain, including the opposite tile edges.
    return cv2.dilate(np.pad(h, 6, 'wrap'), np.ones((13, 13), np.uint8))[6:-6, 6:-6]


def masonry(lum, kind, scale, name):
    """Detect the mortar network, not the broad illumination painted on each rock."""
    soft = blur(lum, max(.65, 1.35*scale))
    wide = blur(lum, 10*scale)
    if kind == 'granite':
        mortar = soft < 49
    elif name == 'textures/chess/bw_brick4_1.ftx':
        mortar = soft < 53
    elif kind == 'cobble':  # pale cement between darker cobbles
        # At T/cross junctions the narrow average is mostly mortar too.
        # A wider annulus keeps those crossings recessed instead of sprouting
        # a tiny extra stone, without accepting broad pale faces as cement.
        threshold = np.clip(.10*wide, 7, 23)
        mortar = ((soft-wide > threshold) |
                  ((soft-wide > .28*threshold) & (soft-blur(lum, 18*scale) > 1.15*threshold)))
    elif kind == 'pale':  # thin joints on whitewashed stone
        mortar = wide-soft > np.clip(.075*wide, 8, 15)
    else:
        mortar = (wide-soft > np.maximum(.21*wide, 6)) | (soft < np.percentile(soft, 6))
    core = (~mortar).astype('uint8')
    for op, size in ((cv2.MORPH_CLOSE, 3 if kind == 'granite' else 1), (cv2.MORPH_OPEN, 4)):
        k = round(scale*size)*2+1
        core = cv2.morphologyEx(core, op, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k)))
    dist = np.minimum(cv2.distanceTransform(core, cv2.DIST_L2, 5), 66*scale)
    radius = {'granite': 24, 'brick': 17, 'pale': 13, 'cobble': 16}[kind]*scale
    lip = unit(blur(dist, 2*scale)/radius)
    profile = blur(np.sqrt(lip*(2-lip)), 2*scale)
    # A gentle crown with small face-to-face height differences, chips and pits.
    crown = blur(dist, 6*scale)/(66*scale)
    grain = np.clip(blur(lum, 1.6*scale)-wide, -32, 32)
    level = np.clip((blur(lum, 13*scale)-np.median(lum))*.0018, -.105, .105)
    return .04+profile*(.66+level+.0022*grain)+.20*crown


def lattice(shape, border, repeats):
    """Distance from the tile's true joint lines in fractions of a cell."""
    h, w = shape
    y, x = np.ogrid[-border:h+border, -border:w+border]
    def axis(coord, size):
        u = ((coord.astype(np.float32)+.5)*repeats/size) % 1
        return np.minimum(u, 1-u)
    return axis(x, w), axis(y, h)


def sculpt(rgb, lum, kind, name, scale, border, mask):
    """Recover shape from local structure, not the color of baked highlights.

    Work on the wrapped apron, in units of a 1024-texel repeat. Output is
    relative height (high = toward camera), not a bump multiplier.
    """
    shape = rgb.shape[:2]
    soft = blur(lum, max(.6, 1.65*scale))
    mid = blur(lum, 6*scale)
    wide = blur(lum, 21*scale)
    grain = np.tanh((soft-mid)/14)
    broad = np.tanh((mid-wide)/19)

    def grooves(radius):
        k = 2*max(1, round(radius*scale))+1
        kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))
        # Black top hat: suppress broad shadows while retaining thin cuts.
        return cv2.morphologyEx(soft, cv2.MORPH_CLOSE, kernel)-soft

    if kind == 'padding':
        # Four billowed panels per axis. The stitched crosses sink deeper
        # at the tufts. The source mask adds folds, never red stains.
        x,y = lattice(shape, border, 4)
        pillow = np.sqrt(np.sin(np.pi*x)*np.sin(np.pi*y))
        pin = np.exp(-(x*x+y*y)/.009)
        seam = np.exp(-(np.minimum(x,y)/.04)**2)
        folds = grain*.025
        if mask is not None:
            a = np.pad(mask.astype(np.float32)/255, border, 'wrap')
            folds = .17*(blur(a, 2*scale)-blur(a, 13*scale))
        return blur(.39+.55*pillow-.12*seam-.20*pin+folds, 2*scale)
    if kind == 'tile':
        # Do not raise all the white squares above the dark ones. Fit the
        # authored grout lattice; irregular/slanted inlays use actual cuts.
        leaf = Path(name).stem
        repeats = {'tile1_1': 2, 'tile_sm1_1': 2, 'til_chxblu': 4, 'til_chxgrn01': 8,
                   'til_chxtan01': 8, 'til_chxtan02': 4, 'til_chxtan03': 4,
                   'til_tan01': 16, 'til_tan_sml': 4, 'tower2floor1_1': 8,
                   'moss_checkerbrd1_1': 2, 'moss_checkerbrd1_3': 2}.get(leaf)
        if leaf.startswith('checkerbrd'):
            repeats = 2
        if repeats:
            x,y = lattice(shape, border, repeats)
            t = unit(np.minimum(x,y)/min(.18,.013*repeats+.014))
            lip = np.sqrt(t*(2-t))
            return blur(.11+.67*lip+.025*grain, max(.55, 1.3*scale))
        return .72-.55*unit(grooves(10)/26)+.05*broad+.035*grain
    if kind == 'ice':
        # Clear facets separated by dark fissures and fine bright fractures.
        # Differentiate frost from snow masses; the intact planes stay smooth.
        vein = np.maximum(grooves(8), .67*np.maximum(soft-mid, 0))
        crack = unit((vein-6)/21)
        intact = (vein<13).astype('uint8')
        distance = cv2.distanceTransform(intact, cv2.DIST_L2, 5)
        shoulder = unit(distance/(17*scale))
        facet = .67+.14*shoulder+.07*broad-.38*crack
        return blur(facet, max(.72, 2.8*scale))
    if kind == 'char':
        # Long splits follow the timber, with a second, shorter network
        # of cross-grain checks. Ash flakes sit on the surviving ridges.
        dx,dy = np.mean(np.abs(np.diff(mid,axis=1))),np.mean(np.abs(np.diff(mid,axis=0)))
        along,across = 13*scale, max(.58,1.3*scale)
        sx,sy = (across,along) if dx>dy else (along,across)
        cut = unit(grooves(12)/14)
        split = cv2.GaussianBlur(cut, (0,0), sx, sigmaY=sy)
        return blur(.71+.10*broad+.07*grain-.37*split-.23*cut, max(.5,1.4*scale))
    if kind == 'bone':
        # A rounded cortex with isolated pores, worn hairline cracks and
        # low, broad ridges. Keep mottled pigment off the specular ridges.
        pores = unit((grooves(4)-2)/19)
        fissure = unit((grooves(16)-7)/26)
        cortex = .68+.155*np.tanh((blur(lum,11*scale)-wide)/13)
        return blur(cortex-.16*pores-.26*fissure+.023*grain, max(.58,1.7*scale))
    if kind == 'mechanism':
        # Recessed engraving, a rounded lip on each side and a broad
        # boss underneath. No radial template: follow the actual cut teeth.
        cut = unit((grooves(10)-2)/21)
        halo = cv2.dilate(cut, np.ones((2*round(5*scale)+1,)*2,np.uint8))
        lip = blur(halo, max(.6,2*scale))-cut
        return blur(.60+.135*broad+.16*lip-.36*cut+.04*grain, max(.64,1.6*scale))
    if kind == 'hedge':
        # Raise foliage clusters away from their backing wall. Avoid sharp
        # isolated normals on individual painted leaf highlights.
        color = rgb.astype(np.float32)
        green = color[:,:,1]-.5*(color[:,:,0]+color[:,:,2])
        leaves = unit((np.pad(green,border,'wrap')+1)/14)
        clumps = blur(leaves, 9*scale)
        return blur(.37+.35*clumps+.11*leaves+.13*broad+.10*grain-.13*unit(grooves(9)/18), 2*scale)
    raise ValueError(f'No relief algorithm for {kind}')


def reconstruct(rgb, kind, name='', mask=None):
    h, w, _ = rgb.shape
    scale = max(.25, min(w,h)/1024)
    border = int(np.ceil(112*scale))
    lum = np.pad(rgb.mean(axis=2, dtype=np.float32), border, 'wrap')
    if kind in ('granite', 'brick', 'pale', 'cobble'):
        relief = masonry(lum, kind, scale, name)
    elif kind in campaign.DEPTH:
        relief = sculpt(rgb, lum, kind, name, scale, border, mask)
    else:
        # Suppress baked lighting and stains. Do not interpret pigment as absolute height.
        mid = blur(lum, 6*scale)
        high = blur(lum, max(.58, 1.4*scale))-mid
        low = mid-blur(lum, 22*scale)
        contrast = max(6, np.std(low)+np.std(high))
        if kind == 'plank':  # recessed seams; smaller grain
            field = .28*np.minimum(low, 0)+.21*high+.08*low
        elif kind == 'bark':
            field = .34*low+.21*high
        elif kind == 'iron':  # rounded bosses with worn rims
            field = .26*low+.22*high
        elif kind == 'weave':  # don't emboss the painted pattern
            y,x = np.ogrid[-border:h+border, -border:w+border]
            field = .18*high+.14*contrast*np.sin(np.pi*x/4)*np.cos(np.pi*y/4)
        elif kind == 'earth':
            field = .19*low+.32*high
        else:
            field = .36*low+.16*high
        relief = .59+.43*np.tanh(field/(contrast*.65))
    height = unit(relief[border:-border,border:-border]).astype(np.float32)
    # Store slopes in normalized-tile distance. Apply the actual triangle's UV
    # Jacobian in Metal. A mirrored texture then mirrors the normal exactly once.
    depth = round(65536*RECIPES[kind])
    scale = min(w,h)*depth/65536
    out = np.empty((h,w,4), np.uint8)
    for j in (0,1):
        delta = (np.roll(height,-1,1-j)-np.roll(height,1,1-j))*.5
        out[:,:,j] = np.clip(np.rint(128+delta*(48*scale)),1,255)
    out[:,:,2] = np.rint(height*255)
    out[:,:,3] = envelope(out[:,:,2])
    return depth, out


def tile_source(name, kind, src, stock, additions):
    short = name[len('textures/'):-4]
    # Never substitute stock for a broken or incomplete paint installation.
    stock_only = short in campaign.ZERO_ALPHA or short in {
        'natural/cave_03', 'natural/rok_gryflr01', 'wall/brk_gry', 'floor/dia_brnred01',
        'metal/bellows2_3', campaign.QUILT,
    }
    original = stock_only and name not in src.NameToInfo
    raw = stock.read(name) if original else src.read(name)
    w,h,_ = struct.unpack_from('<3i', raw)
    if not all(16<=k<=2048 and k&(k-1)==0 for k in (w,h)) or len(raw)!=12+4*w*h:
        raise ValueError(f'Unexpected tile: {name}')
    im = np.frombuffer(raw, np.uint8, offset=12).reshape(h,w,4)
    a = im[:,:,3]
    quilt = short==campaign.QUILT
    if quilt:
        # The new pack replicates each original mask texel in a 4x4 block.
        # Check the tuft centres on the authored grid for both pack versions.
        f = 1 if original else 4
        mask = a[::f,::f]
        if (w,h)!=(256*f,256*f) or mask[32::64,32::64].mean()-mask[::64,::64].mean()<90:
            raise ValueError(f'Unexpected tuft layout: {name}')
    elif short in campaign.ZERO_ALPHA:
        if a.max()!=0:
            raise ValueError(f'Expected unused alpha channel: {name}')
    elif a.min()!=255:
        raise ValueError(f'Not an opaque material: {name}')
    limit = 1024 if name not in additions or kind=='ice' or short in campaign.HERO else 512
    if quilt:
        im = cv2.resize(im,(512,512),interpolation=cv2.INTER_CUBIC if original else cv2.INTER_AREA)
    elif max(w,h)>limit:
        factor = max(w,h)//limit
        im = cv2.resize(im,(w//factor,h//factor),interpolation=cv2.INTER_AREA)
    return im[:,:,:3], im[:,:,3] if quilt else None


def build(root, target=None):
    counts = Counter()
    target = target or root/'alice-relief.pk3'
    target.parent.mkdir(parents=True, exist_ok=True)
    additions = dict(campaign.variants())
    entries = dict(materials())
    if len(entries)!=len(list(materials())):
        raise ValueError('Duplicate material assignment')
    with ZipFile(root/'alice-paint.pk3') as src, closing(Assets()) as stock, tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        path = Path(tmp)/target.name
        with ZipFile(path, 'w') as dst:
            for name, kind in sorted(entries.items()):
                rgb,mask = tile_source(name, kind, src, stock, additions)
                h,w,_ = rgb.shape
                depth, pixels = reconstruct(rgb, kind, name, mask)
                if not np.ptp(pixels[:,:,2]):
                    raise ValueError(f'Flat height field: {name}')
                response = campaign.RESPONSE.get(kind, 0)
                header = struct.pack('<3I', w,h,depth | response<<16)
                dst.writestr(ZipInfo('relief/'+name[:-4]+'.rl1'), header+pixels.tobytes(), ZIP_DEFLATED, 2)
                counts[kind]+=1
        if sum(counts.values()) != len(list(materials())):
            raise ValueError(f'Incomplete height library: {counts}')
        path.replace(target)
    print(target, sum(counts.values()), 'surfaces, %.1f MiB' % (target.stat().st_size/1048576), dict(counts))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--ultra', type=Path, default=Path(__file__).resolve().parents[1]/'build/game/ultra')
    p.add_argument('--output', type=Path, help='stage and validate a private pack before installing')
    args = p.parse_args()
    build(args.ultra, args.output)
