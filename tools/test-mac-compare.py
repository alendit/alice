#!/usr/bin/env python3
"""Check both halves against independent renders, then exercise the display and screenshot paths."""
import argparse
import os
from pathlib import Path
import subprocess
import uuid

import numpy as np
from PIL import Image

from alice_data import GAME, ROOT

# Per-mode aspect and pixel count, not a rescaled reference screenshot.
MODES = {0: (0, 640, 480), 6: (3, 1280, 720)}
CASES = {'wchess2': (0,75), 'garden4': (6,300), 'hatter1': (0,300),
         'gvillage': (6,1110), 'garden3': (0,480), 'hedge2': (6,300)}
ORIGINAL = ['--renderer', 'metal']
CONFIGURED = ['--ultra', '+set', 'r_ptQuality', 'performance',
              '+set', 'r_ptBounces', '1', '+set', 'r_rtBudgetMS', '0']
PAIR = ['--compare', 'original', '--compare-layout', 'side-by-side']


def check_portrait(render):
    """Keep the original pane invariant as the other pane's settings change."""
    camera = ['+set','cg_cameraheight','60','+set','cg_cameradist','-12',
              '+set','cg_cameraverticaldisplacement','0']
    spawn = ['+wait','90','+viewspawn','models/alice.tik','+viewscale','2']
    # These three camera variables are archived. Never leave close-up offsets
    # in the shared test profile for the next gameplay or campaign check.
    cfg = GAME/'test-profile/config.cfg'
    saved = cfg.read_bytes() if cfg.exists() else None
    try:
        frames = [render('wchess2',144,6,f'portrait-{light}-{skin}', CONFIGURED+PAIR+camera+
                         ['+set','r_ptLocalColor',light,'+set','r_ptPortrait',skin],spawn)
                  for light,skin in [('0','0'),('100','0'),('100','100'),('75','0'),('75','100')]]
    finally:
        if saved is not None:
            cfg.write_bytes(saved)
        else:
            cfg.unlink(missing_ok=True)
    assert all(im.shape==(720,2560,3) and np.array_equal(im[:,:1280],frames[0][:,:1280]) for im in frames)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--app', action='store_true')
    p.add_argument('--validate-metal', action='store_true')
    p.add_argument('--map', action='append', choices=CASES)
    args = p.parse_args()
    root = ROOT/'build'
    exe = root/('Alice.app/Contents/MacOS/alice' if args.app else 'mac/alice')
    output = root/('compare-app' if args.app else 'compare-dev')
    output.mkdir(exist_ok=True)
    env = {k:v for k,v in os.environ.items() if not k.startswith('ALICE_')}
    env.update(ALICE_HEADLESS='1', ALICE_CHECK_PAIR='1', ALICE_RAY_AUDIT='1', ALICE_CAPTURE='1', ALICE_FRAMES='40')
    if args.validate_metal:
        env['MTL_DEBUG_LAYER']='1'
    cwd = ROOT if args.app else GAME
    if subprocess.run(['pgrep','-ix','alice'],stdout=subprocess.DEVNULL).returncode != 1:
        p.error('quit the game first')
    for invalid in (PAIR+['--renderer','gl'], PAIR[2:], ['--compare=other'], PAIR+PAIR[:2],
                    ['--compare','original','--compare-layout=stacked']):
        proc = subprocess.run([exe,*invalid], env=env, cwd=cwd, capture_output=True, timeout=30)
        assert proc.returncode>0 and b'compare' in proc.stderr, invalid

    for invalid in (['--ultra', '--ultra'], ['--renderer', 'gl', '--ultra'],
                    ['--ultra', '+set', 'fs_game', 'other'], ['+set', 'r_ptLighting', 'original', '--ultra']):
        proc = subprocess.run([exe,*invalid], env=env, cwd=cwd, capture_output=True, timeout=30)
        assert proc.returncode==2 and b'--ultra' in proc.stderr, invalid

    def render(name, frames, mode, label, options, extra=()):
        log = output/f'{name}-{label}.log'
        frame = GAME/'test-profile/frame.ppm'
        frame.unlink(missing_ok=True)
        env['ALICE_FRAMES'] = str(frames)
        cmd = [exe,'+set','r_mode',str(mode),'+set','r_fullscreen','0','+set','fixedtime','60',
               '+set','developer','1',*options,'+map',name,*extra]
        with log.open('wb') as f:
            proc = subprocess.run(cmd, env=env, cwd=cwd, stdout=f, stderr=subprocess.STDOUT, timeout=180)
        text = log.read_text(errors='replace')
        assert proc.returncode==0 and frame.exists() and 'ERROR:' not in text, log
        assert 'Camera fixture: game seed 1001' in text and f'Server: {name}' in text, log
        assert ('(mode 10)' in text) == ('--ultra' in options), log
        if '--compare' in options:
            assert 'Comparison: display compositor verified' in text and 'no base FTX' not in text, log
        dest = output/f'{name}-{label}.ppm'
        frame.replace(dest)
        with Image.open(dest) as im:
            return np.array(im,dtype=np.int16)

    for name in (args.map or ['wchess2','garden4']):
        mode,frames = CASES[name]
        single,w,h = MODES[mode]
        pair = render(name, frames, mode, 'pair', CONFIGURED+PAIR)
        assert pair.shape==(h,2*w,3),pair.shape
        assert not np.array_equal(pair[:,:w],pair[:,w:]), 'duplicated picture'
        for i,(label,opts) in enumerate((('original',ORIGINAL),('configured',CONFIGURED))):
            control = render(name,frames,single,label,opts)
            delta = np.abs(control-pair[:,i*w:(i+1)*w])
            print(name,label,'mean RGB error %.5f, p99 %.1f, max %d'%(delta.mean(),np.percentile(delta,99),delta.max()),flush=True)
            # Roundoff in temporal reconstruction and subpixel visibility
            # differences near refined curved bounds are possible.
            assert delta.mean()<.35 and np.percentile(delta,99)<=3, (name,label)

        if name=='wchess2':
            # The control operates only on the configured pane.
            for label,opts in [('path',CONFIGURED),('enhanced',['--renderer','enhanced','+set','r_rtBudgetMS','0'])]:
                off,high=[render(name,frames,mode,f'{label}-sharp-{v}',opts+PAIR+['+set','r_ptSharpness',v])
                          for v in ('0','100')]
                assert np.array_equal(off[:,:w],high[:,:w]),label
                assert not np.array_equal(off[:,w:],high[:,w:]),label
                if label=='path':
                    assert np.array_equal(off[:,:w],pair[:,:w])

            check_portrait(render)

    # Map registration and vid_restart must recreate both texture sets,
    # grids and targets, without changing the paired renderer selection.
    restart = render('gvillage',180,0,'restart',CONFIGURED+PAIR,
                     ['+wait','2100','+map','wchess1','+wait','2100','+vid_restart'])
    text = (output/'gvillage-restart.log').read_text(errors='replace')
    assert 'Server: wchess1' in text and text.count('CL_InitCGame:')>=3
    assert text.count('Alice comparison:')>=2 and text.count('CS_PRIMED to CS_ACTIVE')>=2
    assert 'Metal: completed' in text.rsplit('CL_InitCGame:',1)[-1]
    assert restart.shape==(480,1280,3) and not np.array_equal(restart[:,:640],restart[:,640:])

    # An explicit console screenshot is not the headless readback. Keep
    # its test name unique; never touch existing user captures or saves.
    token = 'pair_'+uuid.uuid4().hex[:12]
    result = render('wchess2',85,5,'screenshot',CONFIGURED+PAIR,['+wait','2400','+screenshot',token])
    assert result.shape==(540,1920,3)
    path = GAME/'ultra/screenshots'/(token+'.tga')
    dest = output/'console.tga'
    path.replace(dest)
    with Image.open(dest) as img:
        assert img.size==(1920,540) and any(lo!=hi for lo,hi in img.convert('RGB').getextrema())
    print('PASS matched panes, compositor, level change, vid_restart, CLI errors and paired console screenshot:',output)


if __name__=='__main__':
    main()
