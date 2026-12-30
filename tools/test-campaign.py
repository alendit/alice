#!/usr/bin/env python3
"""Synthetic negative tests for the gameplay fixture; no installed art needed."""
import json
import runpy
from unittest.mock import patch
from types import SimpleNamespace

import campaign as c


def rejected(fn, *args):
    try:
        fn(*args)
    except ValueError:
        return
    raise AssertionError(f'accepted corrupt camera data: {fn.__name__}')


def check():
    specs = json.loads(c.FIXTURE.read_text())
    assert len(specs)==36 and sum(s['tick']==300 for s in specs.values())==26
    for s in specs.values():
        assert len(s['pose'])==19 and s['grid'][0] in range(320,641,40)
        assert s['eye']==' '.join('%.2f'%v for v in s['pose'][:3])
        assert 0 < s['baseline']['hits'] <= 2073600 and s['baseline']['MiB'] <= 128
        assert 0 < s['baseline']['motion_mae'] < s['baseline']['motion_raw']
        assert not c.compare(s['baseline'],s['baseline'])
    # The playable shortcut has no NumPy/Pillow dependency. Make sure its
    # named presets actually start with the same values as the test fixtures.
    launcher = runpy.run_path(str(c.SMOKE.with_name('alice-look')))
    assert launcher['LOOKS'] == c.LOOKS
    assert launcher['DEFAULT_LOOK'] == 'local'
    for look, (local, portrait) in c.LOOKS.items():
        cmd = launcher['launch'](look, True, 'wchess2')
        assert cmd.count('--ultra') == 1 and cmd[cmd.index('--compare')+1] == 'original'
        assert not set(cmd) & {'--renderer', '--lighting', '--relief', '--geometry', 'fs_game'}
        for key, value in (('r_ptLocalColor', str(local)), ('r_ptPortrait', str(portrait))):
            if look == launcher['DEFAULT_LOOK']:
                assert key not in cmd  # native defaults checked by test-mac-fireflies.py
            else:
                assert cmd.count(key) == 1 and cmd[cmd.index(key)+1] == value
        assert cmd[-2:] == ['+map', 'wchess2']
    c.validate_look('', c.LOOKS['classic'])
    for look in ('local', 'depth'):
        pair = c.LOOKS[look]
        line = 'Metal Looking Glass: local color %d, portrait %d\n' % pair
        c.validate_look(line, pair)
        rejected(c.validate_look, line, c.LOOKS['classic'])
        rejected(c.validate_look, '', pair)
        rejected(c.validate_look, line+line, pair)
        rejected(c.validate_look, line.replace('portrait 100', 'portrait 0'), pair)
    tick = 300
    line = 'Alice intervals (ms): '+' '.join(['17.0']*(tick-1))
    assert c.timing(line,tick)['p50_ms']==17
    rejected(c.timing,line+' 5200',tick)  # terminal replay must be excluded
    rejected(c.timing,line.replace('17.0','nan',1),tick)
    rejected(c.pose,'Sweep camera: 1 2 3')
    rejected(c.pose,'Sweep camera: '+'nan '*19)
    slide = 'Film shift: 12 x 5 px, 0.2610 aligned RGB MAE, 2.1189 unaligned, 7 peak p99.9'
    assert c.motion(slide)['motion999']==7
    for bad in ['',slide+'\n'+slide,slide.replace('2.1189','0.001'),slide.replace('0.2610','0'),slide.replace('12 x','10 x')]:
        rejected(c.motion,bad)
    transform = list(range(19))
    spec = {'tick':tick, 'eye':'1 2 3', 'grid':[320,180], 'pose':transform}
    shot = SimpleNamespace(eye='1 2 3',tick=300,flags=0,width=1920,height=1080)
    text = ('Camera fixture: game seed 1001\nServer: garden4\nMetal path: 320x180 -> 1920x1080, camera ray visibility, 1 bounces, 1 spp, '
            'ReSTIR 1, denoiser 1, native detail\nSweep camera: '+' '.join(map(str,transform))+'\n')
    with patch.object(c,'parse',return_value=shot):
        assert c.validate_pose('garden4',spec,text)==shot
        rejected(c.validate_pose,'wrong',spec,text)
        rejected(c.validate_pose,'garden4',spec,text.replace('16 17 18','15 17 18'))
        rejected(c.validate_pose,'garden4',spec,text.replace('1001','1002'))
        rejected(c.validate_pose,'garden4',spec,text.replace('320x180','360x203'))
        rejected(c.validate_pose,'garden4',spec,text+text)
        for field,value in [('tick',301),('flags',1),('eye','4 5 6'),('width',960)]:
            with patch.object(shot,field,value):
                rejected(c.validate_pose,'garden4',spec,text)
    base = dict(hits=1000000,normals=90000,materials={'brick':200000},p50_ms=17,p95_ms=21,
                over33=0,rms=.3,sigma999=4,motion_mae=.25,motion999=7)
    assert not c.compare(base,dict(base,over33=1,p50_ms=18,hits=999001))
    for key,value in dict(hits=960000,normals=0,materials={},p50_ms=22,p95_ms=36,over33=6,
                          rms=.45,sigma999=6,motion_mae=.4,motion999=11).items():
        assert c.compare(base,dict(base,**{key:value})),key
    group = {n:{'baseline':base} for n in specs}
    slow = {n:dict(base,p50_ms=19) for n in specs}
    assert c.aggregate(group,slow) and not c.compare(base,slow['garden4'])
    print('PASS classic, local and depth looks; 36 fixed cameras; reject timing contamination, changed grid, pose, view, coverage, noise and hitches')


if __name__=='__main__':
    check()
