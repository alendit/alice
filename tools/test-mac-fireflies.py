#!/usr/bin/env python3
"""Exercise the particle switch and record matched lamp and backpack views for inspection."""
import argparse
import os
import re
import shutil
import subprocess
from pathlib import Path

from PIL import Image

from alice_data import GAME, ROOT
from campaign import LOOKS, validate_look


# Same model and tick, quarter turn. Only r_ptMotes changes in each pair.
VIEWS = (270, 0, 'empty', 'village')


def capture(directory, app):
    exe = ROOT/'build'/('Alice.app/Contents/MacOS/alice' if app else 'mac/alice')
    directory.mkdir(exist_ok=True, parents=True)
    env = {k:v for k,v in os.environ.items() if not k.startswith('ALICE_')}
    env.update(ALICE_HEADLESS='1', ALICE_RAY_AUDIT='1', ALICE_CAPTURE='1', ALICE_FRAMES='144')
    flags = ('+set r_mode 5 +set r_fullscreen 0 +set fixedtime 60 +set developer 1 '
             '--ultra +set r_ptQuality performance +set r_ptBounces 1 +set r_rtBudgetMS 0 '
             '+set cg_cameraheight 2 '
             '+set cg_cameradist 52 +set cg_cameraverticaldisplacement 0').split()
    cfg = GAME/'test-profile/config.cfg'
    frame = cfg.with_name('frame.ppm')
    for yaw in VIEWS:
        for suffix,enabled in (('', '1'), ('off', '0')):
            if subprocess.run(['pgrep','-ix','alice'], stdout=subprocess.DEVNULL).returncode != 1:
                raise RuntimeError('Quit Alice before running this check')
            target = directory/f'{yaw}{suffix}'
            level = 'gvillage' if yaw == 'village' else 'wchess2'
            args = ['+set','r_ptMotes',enabled,'+map',level]
            if isinstance(yaw, int):
                args += ['+wait','90','+viewspawn','models/c_torchgnome.tik','+viewyaw',str(yaw),
                         '+vieworigin','212','-4890','0.125']
            saved = cfg.read_bytes() if cfg.exists() else None
            try:
                frame.unlink(missing_ok=True)
                with target.with_suffix('.log').open('wb') as log:
                    subprocess.run([exe,*flags,*args], cwd=ROOT if app else GAME, env=env,
                                   stdout=log, stderr=subprocess.STDOUT, check=True, timeout=150)
                shutil.copyfile(frame, target.with_suffix('.ppm'))
            finally:  # The camera controls are archived, even in the isolated test profile.
                if saved is not None:
                    cfg.write_bytes(saved)
                else:
                    cfg.unlink(missing_ok=True)


def check(directory, yaw):
    def read(suffix):
        target = directory/f'{yaw}{suffix}'
        text = target.with_suffix('.log').read_text(errors='replace')
        validate_look(text, LOOKS['local'])
        required = ('/ultra/alice-paint.pk3', '/ultra/alice-relief.pk3',
                    'Metal look: lighting wonderland, relief traced, bloom 1',
                    'Metal geometry: ultra, patch error 1', 'camera ray visibility',
                    'Metal lens:')
        if 'ERROR:' in text or not all(item in text for item in required):
            raise ValueError(f'{target}: incomplete Ultra preset')
        if isinstance(yaw, int) and f'yaw = {yaw}.000000' not in text:
            raise ValueError(f'{target}: wrong pose')
        with Image.open(target.with_suffix('.ppm')) as im:
            if im.size != (1920,1080) or im.mode != 'RGB':
                raise ValueError(f'{target}: wrong capture format')
        # Check that the switch reaches the renderer. Report what it drew;
        # do not require a particular particle layout or image difference.
        info = re.findall(r'Metal lantern effects: (\d+) pixies, (\d+) fireflies, motes ([01])', text)
        if not info or info[-1][2] != ('0' if suffix else '1'):
            raise ValueError(f'{target}: wrong particle setting')
        pixies, flies, _ = info[-1]
        if suffix and int(flies):
            raise ValueError(f'{target}: disabled particles submitted')
        print(f'{target.name}: {pixies} pixies, {flies} fireflies')

    read('')
    read('off')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--app', action='store_true', help='test the packaged game instead of the developer build')
    source.add_argument('--shots', type=Path, help='recheck a saved directory without running the game')
    args = parser.parse_args()
    shots = args.shots or ROOT/'build'/('fireflies-app' if args.app else 'fireflies-dev')
    if not args.shots:
        capture(shots, args.app)
    for angle in VIEWS:
        check(shots, angle)
