#!/usr/bin/env python3
"""Exercise the height generator; optionally validate a local, private Ultra library."""
import argparse
import struct
from pathlib import Path
from zipfile import ZipFile

import numpy as np
import relief
import relief_campaign as campaign


def check():
    recipes = dict(relief.materials())
    assert len(recipes) == len(list(relief.materials()))
    assert all(n.startswith('textures/') and n.endswith('.ftx') for n in recipes)
    assert set(recipes.values()) == set(relief.RECIPES)
    for key in ('natural/cave_01', 'natural/cave_03', 'natural/cave_04', 'wood/wood_beam1_4', 'wood/rwood1_7'):
        assert 'textures/'+key+'.ftx' in recipes, key
    assert not any('/tre_bark' in name or '/gn_sign' in name for name in recipes)
    y,x = np.indices((256,256))
    joints = (np.abs((x+1)%64-1)<3) | (np.abs((y+1)%32-1)<3)
    a = np.repeat(np.where(joints,15,111)[:,:,None],3,axis=2).astype('uint8')
    depth,m = relief.reconstruct(a,'granite')
    assert 0<depth<=4096 and m[0,0,2]<m[16,32,2]
    assert m[16,4,0]>128 and m[16,60,0]<128
    assert m[4,32,1]>128 and m[28,32,1]<128
    # A translated, tiled input must produce the same seams and shadow bound.
    shifted = np.roll(a, (23,11), (0,1))
    _,other = relief.reconstruct(shifted,'granite')
    assert np.abs(np.roll(m.astype(int),(23,11),(0,1))-other).max()<=1
    _,pale = relief.reconstruct(255-a,'cobble')
    assert pale[0,0,2]<pale[16,32,2]
    peak = np.zeros((64,64),np.uint8)
    peak[0,1]=217
    expected = sum(int(a) for a in relief.envelope(peak).flat)
    assert expected == 217*13**2 and relief.envelope(peak)[-6,-5]==217
    for recipe in relief.RECIPES:
        d,r = relief.reconstruct(a,recipe)
        assert d and r.dtype==np.uint8 and np.all(r[:,:,3]>=r[:,:,2]) and r[:,:,:2].min()>=1
    # Compare shape with the same signed and unsigned lighting inputs.
    # The tuft's center sits proud of the seam and the intersection sinks.
    solid = np.full(a.shape,130,np.uint8)
    pad = relief.reconstruct(solid,'padding')[1][:,:,2].astype(int)
    assert pad[32,32] > pad[32,0] > pad[0,0]
    checker = np.repeat(np.where((x//128)^(y//128),25,213)[:,:,None],3,axis=2).astype('uint8')
    tiles = relief.reconstruct(checker,'tile','textures/chess/checkerbrd1_1.ftx')[1][:,:,2].astype(int)
    assert abs(tiles[64,64]-tiles[64,192])<=1 and tiles[64,64]>tiles[64,128]
    # A real cut must be recessed even under a broad illumination gradient.
    line = np.repeat((120+x*.22)[:,:,None],3,axis=2).astype('uint8')
    line[:,95:98]=25
    fields = []
    for kind in ('ice','bone','char','mechanism'):
        m = relief.reconstruct(line,kind)[1]
        height = m[120,:,2].astype(int)
        assert height[96] < height[80], (kind,height[96],height[80])
        assert abs(height[32]-height[64])<5, kind
        fields.append(tuple(height))
        shifted = relief.reconstruct(np.roll(line,-96,axis=1),kind)[1]
        assert np.max(np.abs(shifted.astype(int)-np.roll(m,-96,axis=1)))<=2, kind
    assert len(set(fields))==4
    green = np.full(a.shape,80,np.uint8); green[:,70:125,:]=[60,120,60]
    hedge = relief.reconstruct(green,'hedge')[1][:,:,2].astype(int)
    assert hedge[120,90]>hedge[120,140]
    assert set(campaign.RESPONSE.values())==set(range(1,7))
    for key in ('natural/icewall3_trans1','wall/pad_brn','detail/clockparts9_1sh','floor/til_chxtan02',
                'natural/rok_gryflr04','wall/hedgewall02_5sh','jlair/charred_flr1_3','natural/bone1_1'):
        assert 'textures/'+key+'.ftx' in recipes
    for key in ('wood/rwood_faces1_2','detail/clockface1_1sh','queen/keep_brick2_3sh','wall/hedgewall01_6sh'):
        assert 'textures/'+key+'.ftx' not in recipes
    print('PASS fracture, tuft, char, porous cortex, recessed cuts, hedge, coplanar tiles and exclusions')
    print('PASS dark and light joints, derivative orientation, wrapped seams, conservative steps and recipes')


def verify(path):
    expected = {'relief/'+k[:-4]+'.rl1': value for k,value in relief.materials()}
    with ZipFile(path) as pack:
        assert len(pack.namelist())==len(expected) and set(pack.namelist())==expected.keys()
        for name,kind in expected.items():
            raw=pack.read(name)
            w,h,d=struct.unpack_from('<3I',raw)
            assert all(16<=k<=1024 and not k&(k-1) for k in (w,h)), name
            assert d>>16==campaign.RESPONSE.get(kind,0) and len(raw)==12+4*w*h, name
            assert d&65535==round(65536*relief.RECIPES[kind]), name
            p=np.frombuffer(raw,np.uint8,offset=12).reshape(h,w,4)
            assert np.array_equal(relief.envelope(p[:,:,2]),p[:,:,3]), name
            assert p[:,:,:2].min()>0 and np.ptp(p[:,:,2])>0, name
    print('PASS',len(expected),'private tiles, dimensions, depth and all wrapped peak bounds')


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--library',type=Path)
    args=p.parse_args()
    check()
    if args.library:
        verify(args.library)
