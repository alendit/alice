"""Shared surface responses, priorities and height recipes (no image data).

The offline tools import these directly. The browser build exports just the
metadata, with no dependency on OpenCV, Python imaging packages or game files.
"""
from dataclasses import dataclass
import relief_campaign as campaign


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


PROTECTED = 'painting|window|wndw|sign|glow|fire|wallpaper|picture|light|glass|starfield|clockface|mural|write|faces|bulb|lava|unlit'
MOTIFS = (
    ('checkerbrd', 'tile'), ('marb', 'marble'), ('carpet|curtain', 'fabric'),
    ('bark|birch|root_', 'bark'), ('wood|^wod_|charred_wd', 'wood'),
    ('brick|brk', 'brick'), ('rock|stone|concrete|cement|^rok_|cave|stalag', 'stone'),
    ('dirt|drt|muddy', 'ground'), ('^ice', 'ice'), ('^til[e_]|roof_tile', 'tile'),
    ('rust|brmetal|bmetal|pot_metal', 'weathered'), ('bronze|bras|gear|screw|iron|metal|^irn_', 'alloy'))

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


REPEATS = {'tile1_1': 2, 'tile_sm1_1': 2, 'til_chxblu': 4, 'til_chxgrn01': 8,
           'til_chxtan01': 8, 'til_chxtan02': 4, 'til_chxtan03': 4,
           'til_tan01': 16, 'til_tan_sml': 4, 'tower2floor1_1': 8,
           'moss_checkerbrd1_1': 2, 'moss_checkerbrd1_3': 2}
