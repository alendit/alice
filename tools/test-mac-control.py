#!/usr/bin/env python3
"""Exercise the local CLI against a bounded hidden instance (needs installed game data + Pillow)."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import time
from PIL import Image, ImageChops, ImageStat

ROOT = Path(__file__).resolve().parents[1]
GAME = ROOT/'build/game'
CLI = ROOT/'tools/alice-ctl'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    build = p.add_mutually_exclusive_group()
    build.add_argument('--app', action='store_true')
    build.add_argument('--asan', action='store_true')
    p.add_argument('--map', default='wforest')
    p.add_argument('--materials', action='store_true')
    p.add_argument('--side-by-side', action='store_true', help='check paired shots and configured-only 1/8-spp captures')
    p.add_argument('--resolution', choices=range(7), type=int, default=3)
    args = p.parse_args()
    if subprocess.run(['pgrep','-ix','alice'], stdout=subprocess.DEVNULL).returncode != 1:
        p.error('quit the game first')
    target = 'app' if args.app else 'asan' if args.asan else 'mac'
    exe = ROOT/'build'/('Alice.app/Contents/MacOS' if args.app else target)/'alice'
    output = ROOT/'build'/(f'control-{target}'+('-pair' if args.side_by_side else ''))
    output.mkdir(exist_ok=True)
    log = output/'run.log'
    env = {k: v for k, v in os.environ.items() if not k.startswith('ALICE_')}
    env.update(ALICE_HEADLESS='1', ALICE_FRAMES='160', ALICE_CONSOLE_TEST='1')
    flags = ['--renderer', 'pathtraced', '--control', '+set', 'r_mode', str(args.resolution),
             '+set', 'r_fullscreen', '0', '+set', 'fixedtime', '60', '+set', 'developer', '0',
             '+set', 'ui_console', '1', '+set', 'r_ptQuality', 'balanced', '+set', 'r_ptUpscaler', 'detail',
             '+set', 'r_rtBudgetMS', '0', '+set', 'r_ptSamples', '1']
    if args.side_by_side:
        flags += ['--compare=original','--compare-layout=side-by-side','--lighting','wonderland']
    if args.materials:
        flags += ['+set', 'fs_game', 'relit']
    flags += ['+map', args.map]

    def ctl(*cmd, reject=False):
        run = subprocess.run([CLI, '--pid', str(game.pid), *cmd], cwd=output, text=True, capture_output=True, timeout=30)
        if reject:
            assert run.returncode and 'renderer' in run.stderr, run
            return
        assert run.returncode == 0, (cmd, run.stderr, log)
        return json.loads(run.stdout)

    with log.open('wb') as out, subprocess.Popen([exe, *flags], cwd=ROOT if args.app else GAME, env=env,
                                                stdout=out, stderr=subprocess.STDOUT) as game:
        try:
            until = time.monotonic() + 100
            while 'Metal: completed' not in log.read_text(errors='replace'):
                assert game.poll() is None and time.monotonic() < until, log
                time.sleep(.025)
            status = ctl('status')
            assert status['pid'] == game.pid and status['map'] == args.map and status['mode'] == '10', status
            assert ctl('get', 'r_ptsamples') == {'r_ptSamples': '1'}
            for knob in ('r_ptReconstruction', 'r_ptAdaptive'):
                assert ctl('get', knob) == {knob: '1'}
                ctl('set', knob, '2', reject=True)
                assert ctl('set', knob, '0') == {knob: '0'}
                assert ctl('set', knob, '1') == {knob: '1'}
            for knob, default in [('r_ptSharpness', '50'), ('r_ptLocalColor', '0'), ('r_ptPortrait', '0')]:
                assert ctl('get', knob) == {knob: default}
                for level in ('-1', '101', '1.5'):
                    ctl('set', knob, level, reject=True)
                for level in ('0', '100', '50', default):
                    assert ctl('set', knob, level) == {knob: level}
            ctl('set', 'r_ptSamples', '17', reject=True)
            ctl('set', 'r_ptQuality', 'inaccurate', reject=True)
            ctl('set', 'ui_console', '0', reject=True)
            assert ctl('set', 'r_ptSamples', '2') == {'r_ptSamples': '2'}
            assert ctl('get', 'r_ptSamples') == {'r_ptSamples': '2'}
            assert ctl('set', 'r_ptSamples', '1') == {'r_ptSamples': '1'}
            for name in ('shot.png', 'live-1.png', 'live-8.png', 'fresh-1.png', 'fresh-8.png'):
                (output/name).unlink(missing_ok=True)
            shot = ctl('shot', 'shot.png')
            live = ctl('compare', 'live')
            fresh = ctl('compare', 'fresh', '--fresh')
            assert ctl('status') == status
            timings = ctl('timings')
            assert timings['presentMS'] == {'samples':0}, timings  # truly hidden
            assert timings['lastLightingGrid'] == live['grid'], timings
            for key in ('frameMS','gpuIntervalMS'):
                t = timings[key]
                assert 0 < t['samples'] <= 300 and 0 <= t['p50'] <= t['p95'] <= t['p99'] <= t['max'], t
                assert t['samples'] >= t['over20'] >= t['over25'] >= t['over33'] >= 0, t
            assert not live['fresh'] and fresh['fresh'] and live['grid'] == fresh['grid']
            with Image.open(output/'shot.png') as image:
                assert image.size == (shot['width'], shot['height']) and any(lo != hi for lo, hi in image.convert('RGB').getextrema())
            if args.side_by_side:
                assert shot['width']==2*live['width'] and shot['height']==live['height']
            for data in (live, fresh):
                assert data['spp'] == [1, 8]
                a, b = [Image.open(output/f).convert('RGB') for f in data['files']]
                assert a.size == b.size == (data['width'], data['height'])
                diff = ImageStat.Stat(ImageChops.difference(a, b))
                assert max(diff.mean) > 0 and any(lo != hi for lo, hi in a.getextrema())
                print(data, 'mean RGB absolute difference:', round(sum(diff.mean)/3, 3))
            assert game.wait(timeout=180) == 0, log
            assert not Path(f'/tmp/alice-ctl-{os.getuid()}/{game.pid}.sock').exists()
        finally:
            if game.poll() is None:
                game.wait(timeout=180)
    text = log.read_text(errors='replace')
    assert 'SDL console check passed' in text, log
    if args.side_by_side:
        assert 'Metal Looking Glass: local color 100, portrait 0' in text, log
        assert 'Metal Looking Glass: local color 0, portrait 100' in text, log
        assert text.count('Metal Looking Glass: local color 0, portrait 0')>=2, log
    print('Renderer CLI and SDL console checks passed:', output)


if __name__ == '__main__':
    main()
