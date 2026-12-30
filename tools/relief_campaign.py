"""Reviewed additions to the Ultra height library, not filename heuristics.

Each entry is the *base image* seen on a compatible world surface. An image
used again for a cutout, animated layer, portal etc. is still rejected at bind.
Never add an entire folder: portraits, windows, signs, masks, suit emblems,
clock faces and lit variants are mixed in with structural materials.
"""

# Depth in fractions of a repeat, capped again in world space by relief.metal.
DEPTH = {'ice': .019, 'padding': .046, 'char': .021, 'bone': .016,
         'mechanism': .016, 'hedge': .028, 'tile': .013}
# The high word of a relief depth selects the corresponding BRDF in path.metal.
# Zero is the original RL1 response. Do not assign new numbers by dict order.
RESPONSE = {'ice': 1, 'padding': 2, 'char': 3, 'bone': 4, 'mechanism': 5, 'hedge': 6}

CHESS_STONE = ('bw_concrete_trim1_1 bw_concrete_trim2_1 bw_concrete_trim3_1 bw_concrete_trim3_2 '
               'bw_plaster_wall1_1 bw_shortpost1_11 bw_shortpost1_3 bw_shortpost1_4 bw_shortpost1_5 '
               'bw_shortpost1_6 bw_shortpost1_7 bw_shortpost1_8 bw_shortpost_base bw_trim1_1 '
               'bw_trim2_1 bw_trim_3_1 bw_trim_base gray_trim1_2 stair1_1 stair1_2')
CHECKERS = 'checkerbrd1_1 checkerbrd_sm1_1 checkerbrd_sm1_2'
BOARDS = 'bw_wood00sh bw_wood01sh bw_wood02sh wood_base1_1'
GROUPS = {
    'brick': {
        'chess': 'bw_brick5_2 mosiac1_1 roof_tile1_1 roof_tile1_2',
        'chess_red': 'bw_brick5_2 roof_tile1_1 roof_tile1_2',
        'wall': 'b_wall1_1 b_wall1_2 bdg_brk2_7 brk_gry mossy_brk_out8 moss_coral3_3',
        'queen': 'keep_ceiling2_1',
    },
    'cobble': {'chess': 'bw_rock_wall3_1 bw_rock_wall_2_1 bw_rock_wall_2_2',
               'chess_red': 'bw_rock_wall3_1 bw_rock_wall_2_1', 'wall': 'brick2_2'},
    'pale': {'chess': 'cement_wall2_1 w_trim1_1', 'chess_red': 'w_trim1_2'},
    'rock': {
        'chess': CHESS_STONE + ' bw_shortpost1_2 bw_shortpost_base1_2 bw_concrete_trim3_3 bw_trim_3_2',
        'chess_red': CHESS_STONE + ' bw_shortpost_base1_3 gray_trim1_3',
        'ceiling': 'cla_grnrun',
        'enlarged': 'limestone_trans1_4 rock_01 rock_02 rock_05 rock_trans_04 wet_ground1_3',
        'natural': ('cave_02 rok_gry01 rok_gryflr01 rok_gryflr01fade rok_gryflr04 rok_gryxl02bp01 '
                    'rok_gryxl02bp02 rok_lvaxl02_or rok_lvaxl06 rok_tanxl01 rok_tanxl03 stalagmite1_2'),
        'wall': 'cla_grey1_1 cla_grnblu cla_red01 cla_tan cracked_wall1_1 marb_brn1_1 moss_marble',
        'gnome': 'plaster_stained', 'stair': 'stairs1_1',
    },
    'earth': {
        'enlarged': ('clay_ground1_3 clay_ground_trans1_4 drt_grnd1_7 drt_loose1_1 drt_loose1_2 '
                     'drt_loose_trans1_1 grass1_5 grnd_drt1_10 grnd_drt1_14 ground_slimycrack1sh '
                     'moss_grnd1_1 moss_grnd_trrans1_1 muddy_grnd1_3 muddy_grnd1_4sh trans1_1 trans1_2 trans1_3'),
        'natural': 'drt_brn drt_brn01 drt_gry drt_moss2 drt_root1 snow_ground2_9',
        'wall': 'moss_base1_1 moss_checkerbrd1_2',
    },
    'bark': {'enlarged': 'bark_trans3_1 bark_trans_01 bark_water3_1 bark_water_trans3_1 root_02 root_03 vines_sideways_trans'},
    'plank': {
        'chess': BOARDS, 'chess_red': BOARDS,
        'ceiling': 'wod_brnshing02 wod_plas01',
        'enlarged': 'scary_wood1_3 tears_house2_1',
        'jlair': 'wall_shingle1_1 wall_trim1_2 wood_bm1_3', 'trim': 'wood_str01',
        'wall': 'wall_trim1_1',
        'wood': ('bench_wood1_2 brn_flt02 brn_flt03 broken_end01 bwood_trim2_3 gry_wood1_4 gry_wood1_5 '
                 'gstump1 paintedwood1_1sh paintedwood1_4sh paintedwood_not rwood1_14 rwood1_18 rwood4_1 '
                 'rwood4_3 rwood5_2 rwood5_3 rwood_trim1_3 rwood_trim1_4 rwood_trim1_7 rwood_trim2_1 '
                 'wood1_9 wood_beam1_1 wood_beam1_2 wood_bm1_1 wood_bm1_2 wood_bm1_5 wood_stairs1_2 '
                 'wood_stairs2_1 wood_wall1_1 wood_wall1_4 woodpanel01sh woodroof1sh'),
    },
    'iron': {
        'metal': ('bellows2_3 bmetal1_1 brn_dor1 grn_dor1 gear_metal1_1sh h_machine1_2 irn_rust metal1_1 '
                  'metal1_2sh metal1_33 metal3_13 metal3_25 pipewall1_1sh pot_metal1_12 pot_metal1_13 '
                  'sm_metal1_2 tower_metal02_1sh tower_metal03_1sh'),
        'wall': 'brmetal1_1 brmetal1_2 brmetal1_3 brmetal1_4 brmetal1_5 brmetal2_1_track',
        'tower': 'bmetal10_1 bronze1_6 bronze2_1 bronze4_4 bronze4_5 bronze5_2',
    },
    'weave': {
        'chess': 'bw_carpet1_1sh bw_carpet1_2sh', 'chess_red': 'bw_carpet1_1sh',
        'floor': ('carpet1_18 carpet1_20 carpet1_22 carpet_trim fulcrum_flr1_4 fulcrum_flr2_1 '
                  'fulcrum_flr3_1 fulcrum_flr4_1 fulcrum_flr7_1'),
    },
    'tile': {
        'chess': CHECKERS, 'chess_red': CHECKERS,
        'floor': ('dia_brnred01 dia_grnyel til_chxblu til_chxgrn01 til_chxtan01 til_chxtan02 til_chxtan03 '
                  'tile1_1 tile_sm1_1 tower2floor1_1'),
        'wall': 'til_tan01 til_tan_sml moss_checkerbrd1_1 moss_checkerbrd1_3 moss_marble1_4',
        'queen': 'keep_floor01 tile1_1 tile1_2', 'stair': 'con_met01 con_met02',
    },
    'hedge': {'wall': 'hedgewall01_2sh hedgewall01_3sh hedgewall02_3sh hedgewall02_5sh'},
    'ice': {
        'enlarged': 'ice2_1sh ice3_1sh ice5_1sh ice_wall_trans1_1 iceground1_1sh iceground1_1shbp01 icewall3_2 icewall3_2fade',
        'natural': 'icewall1_3 icewall1_3bp01 icewall1_4 icewall2_2 icewall3_2 icewall3_3 icewall3_trans1 icewall3_trans2',
    },
    'padding': {'wall': 'pad_brn'},
    'char': {'jlair': 'charred_flr1_1 charred_flr1_3 charred_wd1_2'},
    'bone': {'natural': 'bone1_1 bone1_1bp01 bone1_2 bone1_5 bone2_1 bone_test'},
    'mechanism': {
        'detail': ('clockparts1_1sh clockparts9_1sh clockrim1_1sh fan_motor01_1sh gear01_1sh gear02_1sh '
                   'gear03_1sh gear04_2sh gear05_1sh gear06_1sh gearhub01_1sh gearpedalarm1sh '
                   'h_machine1_1 h_machine1_2 screw3sh screw4sh towerlid01_1sh towerlid02_1sh'),
        'metal': 'bras_old03 brn_03 grn_03', 'tower': 'gear1_23', 'wall': 'clockparts1_1',
    },
}

# The zero-alpha originals are opaque on the reviewed BSP programs. Read
# only their RGB, never treat slot 4 as coverage or fabricate a paint override.
ZERO_ALPHA = set(('enlarged/rock_01 enlarged/rock_02 enlarged/rock_05 natural/rok_gry01 '
                  'natural/rok_gryflr04 natural/rok_lvaxl06 natural/rok_tanxl03 wall/til_tan01').split())
QUILT = 'wall/pad_brn'  # the authored fourth channel is a 4x4 upholstery mask

# Reserve the most detail for the high-coverage or fine-featured variants.
# Existing tiles retain their full resolution. The new atlas stays per-map.
HERO = set(('enlarged/drt_loose1_1 enlarged/limestone_trans1_4 jlair/charred_flr1_3 '
            'wood/rwood1_18 wall/hedgewall01_2sh wall/hedgewall01_3sh detail/clockparts9_1sh '
            'metal/metal1_33 floor/tile1_1 floor/tower2floor1_1 natural/bone1_1').split())


def variants():
    for kind, folders in GROUPS.items():
        for folder, stems in folders.items():
            for stem in stems.split():
                yield f'textures/{folder}/{stem}.ftx', kind
