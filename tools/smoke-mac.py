#!/usr/bin/env python3
"""Bounded hidden native map runs, isolated from the interactive profile."""
import argparse
import os
import re
import subprocess
from alice_data import Assets, GAME, ROOT


PAN_FRAMES = (0, 8, 17, 18, 19, 32, 36, 37, 38)
AUDIT = re.compile(r'Metal audit: frame (\d+), offscreen (\d+), holes (\d+), sheets (\d+), emitters (\d+), '
                   r'history (\d+)/(\d+), posed (\d+)')


def valid_frame(path, check_content):
    if not path.is_file():
        return False
    with path.open('rb') as f:
        if f.readline() != b'P6\n':
            return False
        size = f.readline().split()
        if len(size)!=2 or not all(n.isdigit() for n in size) or f.readline()!=b'255\n':
            return False
        w,h = map(int,size)
        data = f.read()
        # Diagnostic modes can legitimately be entirely black. Regular
        # gameplay must have a complete image and non-uniform RGB samples.
        return w>0 and h>0 and len(data)==w*h*3 and (not check_content or len(set(data[::501]))>2)


def geometry_errors(text, tier, paint):
    """Audit both static and posed counters, also usable on saved smoke logs."""
    reports = re.findall(r'Geometry (static|frame): (\d+) triangles, PN (\d+) -> (\d+) \(max ([.\d]+)\), '
                         r'relief (\d+) -> (\d+) \(max ([.\d]+)\), limited (\d+), matched (\d+)', text)
    errors = []
    if {r[0] for r in reports} != {'static', 'frame'}:
        errors.append('parseable static and frame geometry counters')
    for kind, total, parents, children, curve, planes, desc, depth, limited, matched in reports:
        budget = {'enhanced': 16000, 'ultra': 40000, 'cinematic': 80000}.get(tier, 0)
        if kind == 'static' and budget:
            budget = 64000
        if not 0 <= int(children)-int(parents) <= budget or int(matched) > int(total):
            errors.append('bounded PN geometry and valid pose IDs')
        relief = kind == 'static' and tier == 'cinematic' and paint in ('reconstructed', 'ultra')
        if not 0 <= int(desc)-int(planes) <= (96000 if relief else 0) or float(depth) > .3501:
            errors.append('bounded static-only calibrated displacement')
    return errors


def main():
    maps = Assets().maps()
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--map', choices=maps, action='append')
    p.add_argument('--title', action='store_true', help='check normal startup through the legal plate and title menu')
    p.add_argument('--all', action='store_true', help='boot every original map separately')
    p.add_argument('--metal', type=int, default=1, choices=range(12))
    p.add_argument('--frames', type=int, default=80)
    builds = p.add_mutually_exclusive_group()
    builds.add_argument('--app', action='store_true', help='run the packaged app binary')
    builds.add_argument('--asan', action='store_true', help='use the instrumented build in build/asan')
    p.add_argument('--gl', action='store_true', help='force reference renderer, no ray tracing')
    p.add_argument('--transition', action='store_true', help='change maps and restart video in one process')
    p.add_argument('--audio', action='store_true', help='decode sounds at zero listener gain')
    p.add_argument('--input', action='store_true', help='exercise A/D hold, repeat and release')
    p.add_argument('--fixed-rt', action='store_true', help='disable adaptive lighting scale for A/B captures')
    p.add_argument('--no-gi', action='store_true', help='disable only GI in enhanced mode')
    p.add_argument('--samples', type=int, choices=range(1,17), help='override the renderer sample count')
    p.add_argument('--bounces',type=int,choices=range(1,13))
    p.add_argument('--scale',type=float,help='fixed internal scale, 0.25 to 1')
    p.add_argument('--lighting',choices=('original','cinematic','wonderland','nightmare'))
    p.add_argument('--local-color',type=int,default=0,metavar='0..100',help='Looking Glass local light color')
    p.add_argument('--portrait',type=int,default=0,metavar='0..100',help='Looking Glass face and hair response')
    p.add_argument('--relief',choices=('original','normals','traced'))
    p.add_argument('--min-detail-relief',type=float,metavar='FRACTION',
                   help='require this fraction of final native detail rays to hit height fields (0 < fraction <= 1)')
    p.add_argument('--no-bloom',action='store_true')
    p.add_argument('--no-motes',action='store_true')
    p.add_argument('--geometry',choices=('original','enhanced','ultra','cinematic'),help='render mesh preset, separate from --ultra paint')
    p.add_argument('--quality',choices=('performance','balanced','quality','native'))
    p.add_argument('--legacy',action='store_true',help='prior path reconstruction, for matched comparisons')
    p.add_argument('--no-adaptive',action='store_true',help='disable additional paths, not dynamic resolution')
    p.add_argument('--torch',action='store_true',help='capture the torch bearer at a fixed pose')
    p.add_argument('--stability',action='store_true',help='hidden mirror, moving target, reveal and light step sequence')
    p.add_argument('--no-denoiser',action='store_true')
    p.add_argument('--no-restir',action='store_true')
    scaler=p.add_mutually_exclusive_group()
    scaler.add_argument('--spatial',action='store_true',help='use simple bilinear upscaling')
    scaler.add_argument('--metalfx',action='store_true',help='request MetalFX temporal instead of the default resolve')
    p.add_argument('--verify-bake',action='store_true',help='compare both lightmap binding states on the same captured world tick')
    p.add_argument('--strip-bake',action='store_true',help='discard lightmap IDs and UVs after fitting')
    p.add_argument('--reference-spp',type=int,choices=(2,4,8,16,32,64),help='take an independent high-spp sample only on the last tick')
    previews = {'lamp_wall02': '2', 'lamp_face02': '2', 'w_ragebox': '3', 'alice': '3'}
    p.add_argument('--material-preview', choices=previews, help='fixed wchess2 model preview for the layer audit')
    p.add_argument('--wait-for-play',action='store_true',help='surface survey: wait for a normal camera for 60 ticks; --frames is an upper bound')
    p.add_argument('--skip-intro',action='store_true',help='request a cinematic skip after +wait 90 (ms, not ticks; can be too early to take effect)')
    p.add_argument('--surface-audit',action='store_true',help='count native first hits per map material and relief route (includes --material-audit)')
    p.add_argument('--material-audit',action='store_true',help='log material import decisions for the stage audit')
    overlays=p.add_mutually_exclusive_group()
    overlays.add_argument('--augmented',dest='paint',action='store_const',const='augmented',help='check the selective high-resolution overlay')
    overlays.add_argument('--reconstructed',dest='paint',action='store_const',const='reconstructed',help='check the material-aware overlay')
    overlays.add_argument('--ultra',dest='paint',action='store_const',const='ultra',help='check full 4x and authored microtextures')
    powerups={'tea': 'w_grasshopperteaitem', 'rage': 'w_ragebox'}
    p.add_argument('--powerup',choices=powerups,help='exercise alternate player skins using give/use on wchess2')
    p.add_argument('--materials',action='store_true',help='load the private relit material overlay')
    p.add_argument('--freeze',action='store_true',help='hold the reference scene until the camera changes')
    p.add_argument('--motion', action='store_true', help='capture a fixed pan, camera cut, return and hold')
    p.add_argument('--settled-grid', action='store_true', help='with --noise or --motion, test at the live adaptive grid instead of the preset ceiling')
    p.add_argument('--noise', action='store_true', help='replay one fixed world tick; save pre-HUD mean and temporal deviation x16')
    p.add_argument('--sweep', action='store_true', help='record a slow continuous pan with projection data, then cut and hold')
    p.add_argument('--no-history', action='store_true', help='disable temporal reuse without freezing the ray sequence')
    p.add_argument('--no-offscreen', action='store_true', help='exclude secondary-only culled models and brush faces')
    p.add_argument('--camera-grid', type=int, choices=range(320,641,40), help='campaign fixture: lock lighting width and measure pre-capture intervals plus frozen noise')
    p.add_argument('--profile', action='store_true', help='save 60-frame timing windows separately from comparison captures')
    p.add_argument('--timeout', type=int, default=60, help='maximum seconds per game process')
    p.add_argument('--remacri', action='store_true')
    p.add_argument('--roundtrip', action='store_true', help='save and reload each selected map instead of just starting it')
    p.add_argument('--hidpi',action='store_true',help='request a high-density Metal drawable')
    p.add_argument('--resolution', type=int, default=0, choices=range(7), help='r_mode, e.g. 5 for 1080p')
    p.add_argument('--save-load', action='store_true', help='save wchess1 and reload in a fresh process')
    args = p.parse_args()
    if args.camera_grid:
        if (not args.surface_audit or args.resolution != 5 or args.hidpi or args.frames < 300 or args.wait_for_play or
                args.quality != 'performance' or args.bounces != 1 or args.geometry != 'ultra' or args.lighting != 'wonderland' or
                args.samples or args.no_adaptive or args.scale or args.settled_grid or args.input or args.no_history):
            p.error('camera-grid is for tools/campaign.py, at 1080p with full native detail')
        args.profile = args.noise = True
    if args.min_detail_relief is not None and not (
            0 < args.min_detail_relief <= 1 and args.metal==10 and args.relief=='traced' and
            not (args.metalfx or args.spatial or args.all) and args.quality!='native' and args.scale!=1):
        p.error('min-detail-relief needs a fraction in (0,1] and a specific scene with traced relief, --metal 10 and sub-native lighting without MetalFX')
    if args.sweep:
        if args.gl or args.metal!=10:
            p.error('sweep requires --metal 10')
        args.motion=True
    if args.torch:
        if (args.metal not in (0,9,10,11) or args.frames!=144 or args.map!=['wchess2'] or args.all or
                args.resolution or args.hidpi or args.noise or args.motion or args.sweep or args.stability or
                args.title or args.profile or args.transition or args.save_load or args.input or args.roundtrip):
            p.error('torch requires isolated --map wchess2 --frames 144 --resolution 0 on native raster or a path mode')
        args.fixed_rt=True
    if args.stability:
        if (args.metal!=10 or args.gl or args.motion or args.noise or args.metalfx or args.verify_bake or
                args.title or args.profile or args.transition or args.save_load or args.input or args.roundtrip or
                args.frames<96 or args.all or args.map!=['wchess2']):
            p.error('stability requires isolated --map wchess2 --metal 10 --frames 96 without motion or MetalFX')
        args.fixed_rt=True
    if args.noise:
        if (args.metal!=10 or args.gl or args.motion or args.metalfx or args.verify_bake or (args.profile and not args.camera_grid) or
                args.title or args.transition or args.save_load or args.input or args.roundtrip):
            p.error('noise requires an isolated --metal 10 map without motion, MetalFX, bake proof or profiling')
        if not args.settled_grid:
            args.fixed_rt=True
    if args.settled_grid and (not (args.noise or args.motion) or args.fixed_rt or args.scale):
        p.error('settled-grid needs --noise or --motion without --fixed-rt or --scale')
    if args.frames < 20:
        p.error('need at least 20 frames to reach the world')
    if args.transition and args.frames < 55:
        p.error('need at least 55 frames for map change and renderer restart')
    if args.title and (args.input or args.roundtrip or args.map or args.all or args.transition or args.save_load or args.remacri or args.audio):
        p.error('run the title check separately from gameplay checks')
    if args.motion and (args.frames<85 or args.title or args.roundtrip or args.transition or args.save_load or args.input or args.profile):
        p.error('motion requires an isolated map run of at least 85 frames, without input or profiling')
    if args.timeout<1:
        p.error('timeout must be positive')
    if args.gl:
        args.metal = 0
    if not args.metal and (args.no_history or args.no_offscreen):
        p.error('these comparisons require ray tracing')
    label = 'gl' if args.gl else str(args.metal)
    presets={0:'metal',1:'enhanced',9:'hybrid',10:'pathtraced',11:'reference'}
    paths=args.metal>=9
    if args.wait_for_play:
        if not args.surface_audit or args.frames<300:
            p.error('wait-for-play requires a surface survey with a limit of 300 or more ticks')
        label+='-play'
    if args.skip_intro:
        if not args.surface_audit or args.frames<120:
            p.error('skip-intro requires a surface survey of at least 120 ticks')
        label+='-skip'
    if args.surface_audit:
        if (args.metal!=10 or args.relief!='traced' or args.gl or args.stability or args.motion or
                (args.noise and not args.camera_grid) or args.metalfx or args.spatial or args.save_load or args.roundtrip or args.transition):
            p.error('surface-audit needs --metal 10 --ultra --relief traced, one camera capture and the default resolve')
        args.material_audit=True
        label+='-surface-'+str(args.frames)+'-r'+str(args.resolution)
    if args.material_audit:
        if not paths or args.title or args.transition or args.roundtrip or args.save_load:
            p.error('material-audit requires a replacement mode and one map per process')
        label+='-material-audit'
    if args.powerup:
        if (not args.material_audit or args.material_preview or args.torch or args.motion or args.noise or
                args.stability or args.map!=['wchess2'] or args.all or args.frames!=300):
            p.error('powerup needs an isolated --material-audit --map wchess2 --frames 300')
        label+='-powerup-'+args.powerup
        args.fixed_rt=True
    if args.material_preview:
        if (args.metal not in (0,10) or args.gl or args.map != ['wchess2'] or args.frames != 144 or
                args.all or (args.resolution and args.material_preview!='alice') or args.hidpi or args.title or
                args.input or args.torch or args.motion or
                args.stability or args.noise or args.transition or args.roundtrip or args.save_load or args.profile):
            p.error('material-preview requires isolated --map wchess2 --frames 144 on Metal raster or pathtraced')
        label+='-preview-'+args.material_preview
        args.fixed_rt=True
    if args.scale is not None and not .25<=args.scale<=1:
        p.error('scale must be 0.25 to 1')
    if args.verify_bake and (not paths or args.strip_bake or args.title):
        p.error('verify-bake requires a replacement mode without strip-bake')
    if args.reference_spp and (args.metal!=11 or args.freeze or args.motion or args.title):
        p.error('reference-spp is only for single reference captures')
    if args.paint and (args.remacri or args.materials or not paths):
        p.error('paint packs require a path mode and no other texture overlay')
    if args.materials and (args.remacri or not paths):
        p.error('materials requires a path mode and its own fs_game')
    if args.freeze and args.metal!=11:
        p.error('freeze requires reference mode')
    if args.reference_spp: label+=f'-ref{args.reference_spp}'
    if args.paint: label+='-'+args.paint
    if args.materials: label+='-materials'
    if args.bounces: label+=f'-{args.bounces}b'
    if args.scale: label+=f'-x{args.scale:g}'
    if args.hidpi: label+='-hidpi'
    if args.geometry:
        if not paths or args.title: p.error('geometry requires a map in a replacement mode')
        label+='-geo-'+args.geometry
    if args.quality: label+='-'+args.quality
    if args.legacy: label+='-legacy'
    if args.no_adaptive: label+='-fixed-spp'
    if args.stability: label+='-stability'
    if args.local_color or args.portrait:
        if args.lighting!='wonderland' or not (0<=args.local_color<=100 and 0<=args.portrait<=100):
            p.error('local color and portrait require --lighting wonderland and integer strengths in 0..100')
        label+=f'-local{args.local_color}-portrait{args.portrait}'
    if args.lighting or args.relief or args.no_bloom or args.no_motes:
        if not paths or args.title: p.error('lighting and relief require a replacement renderer')
        if args.relief=='traced' and args.metal==9: p.error('traced relief requires ray visibility')
        if args.relief in ('normals', 'traced') and (args.paint!='ultra' or not (GAME/'ultra/alice-relief.pk3').is_file()):
            p.error('relief tests need --ultra and a private library built by tools/relief.py')
        if args.lighting: label+='-light-'+args.lighting
        if args.relief: label+='-relief-'+args.relief
        if args.no_bloom: label+='-no-bloom'
        if args.no_motes: label+='-no-motes'
    if args.torch: label+='-torch'
    if args.no_denoiser: label+='-raw'
    if args.no_restir: label+='-no-restir'
    if args.spatial: label+='-spatial'
    if args.metalfx: label+='-metalfx'
    if args.verify_bake: label+='-proof'
    if args.strip_bake: label+='-stripped'
    if args.freeze: label+='-freeze'
    if args.no_gi:
        label += '-no-gi'
    if args.samples and args.samples != 1:
        label += f'-{args.samples}spp'
    if args.remacri:
        label += '-remacri'
    if args.no_history:
        label += '-no-history'
    if args.no_offscreen:
        label += '-no-offscreen'
    if args.motion:
        label += '-sweep' if args.sweep else '-motion'
    if args.profile:
        label += '-profile'
    if args.noise: label+='-noise'
    if args.settled_grid: label+='-settled'
    if args.camera_grid: label+='-grid'+str(args.camera_grid)
    env_keys = {'ALICE_CHECK_PAIR','ALICE_CAMERA_GRID','ALICE_PROFILE','ALICE_WAIT_PLAY','ALICE_SURFACE_AUDIT','ALICE_MATERIAL_AUDIT','ALICE_STABILITY_TEST','ALICE_NOISE_TEST','ALICE_SWEEP_TEST','ALICE_MOTION_TEST','ALICE_RAY_AUDIT','ALICE_TITLE_TEST','ALICE_DATA','ALICE_GL','ALICE_INPUT_TEST','ALICE_CONSOLE_TEST','ALICE_AUDIO_TEST','ALICE_MUTE'}
    logs = ROOT / 'build' / ('smoke-' + ('asan-' if args.asan else 'app-' if args.app else '') + label)
    logs.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, ALICE_HEADLESS='1', ALICE_FRAMES=str(args.frames), ALICE_CAPTURE='1')
    for k in env_keys:
        env.pop(k, None)
    if args.camera_grid: env['ALICE_CAMERA_GRID']=str(args.camera_grid)
    if args.material_audit: env['ALICE_MATERIAL_AUDIT']='1'
    if args.surface_audit: env['ALICE_SURFACE_AUDIT']='1'
    if args.wait_for_play: env['ALICE_WAIT_PLAY']='1'
    if args.stability: env['ALICE_STABILITY_TEST']='1'
    if args.noise:
        env['ALICE_NOISE_TEST']='1'
    if args.sweep:
        env['ALICE_SWEEP_TEST']='1'
    if args.motion:
        env.update(ALICE_MOTION_TEST='1', ALICE_RAY_AUDIT='1')
    if paths:
        env.update(ALICE_RAY_AUDIT='1')
    if args.profile:
        env['ALICE_PROFILE'] = '1'
    if args.title:
        env.update(ALICE_TITLE_TEST='1', ALICE_FRAMES=str(max(args.frames,180)))
    if args.audio:
        env['ALICE_AUDIO_TEST'] = '1'
    if args.input:
        env['ALICE_INPUT_TEST'] = '1'
    folder = 'Alice.app/Contents/MacOS' if args.app else 'asan' if args.asan else 'mac'
    exe = ROOT/'build'/folder/'alice'
    if not exe.is_file():
        p.error('Build the game first; see docs/mac-roadmap.md')
    flags = ['+set', 'r_mode', str(args.resolution), '+set', 'r_fullscreen', '0', '+set', 'fixedtime', '60',
             '+set', 'developer', '0' if args.title else '1']
    if args.gl or args.metal in presets:
        flags += ['--renderer', 'gl' if args.gl else presets[args.metal]]
    else:
        flags += ['+set', 'r_metal', str(args.metal)]
    flags += ['+set', 'r_rtGI', '0' if args.no_gi else '1', '+set', 'r_rtSamples', str(args.samples or 1)]
    flags += ['+set', 'r_rtOffscreen', '0' if args.no_offscreen else '1',
              '+set', 'r_rtHistory', '0' if args.no_history else '1']
    if args.hidpi: flags+=['+set','r_macHiDPI','1']
    if args.scale: flags+=['+set','r_rtScale',str(args.scale)]
    if paths:
        if args.samples or args.reference_spp: flags+=['+set','r_ptSamples',str(args.samples or 1)]
        flags+=['+set','r_ptBounces',str(args.bounces or 0),
                '+set','r_ptReconstruction',str(int(not args.legacy)),'+set','r_ptAdaptive',str(int(not args.no_adaptive)),
                '+set','r_ptReSTIR',str(int(not args.no_restir)),'+set','r_ptDenoiser',str(int(not args.no_denoiser)),
                '+set','r_ptFreeze',str(int(args.freeze)),'+set','r_ptStripBake',str(2 if args.verify_bake else int(args.strip_bake))]
        if args.spatial or args.metalfx: flags+=['+set','r_ptUpscaler','spatial' if args.spatial else 'metalfx']
        if args.reference_spp: flags+=['+set','r_ptCaptureSamples',str(args.reference_spp)]
        if args.paint: flags+=['+set','fs_game',args.paint,'+set','fs_debug','1']
        if args.materials: flags+=['+set','fs_game','relit']
        if args.lighting: flags+=['--lighting',args.lighting]
        if args.local_color or args.portrait:
            flags+=['+set','r_ptLocalColor',str(args.local_color),'+set','r_ptPortrait',str(args.portrait)]
        if args.relief: flags+=['--relief',args.relief]
        if args.no_bloom: flags+=['+set','r_ptBloom','0']
        if args.no_motes: flags+=['+set','r_ptMotes','0']
        if args.geometry: flags+=['--geometry',args.geometry]
        if args.quality: flags+=['+set','r_ptQuality',args.quality]
    if args.fixed_rt or (args.motion and not args.settled_grid):
        flags += ['+set', 'r_rtBudgetMS', '0']
    if args.remacri:
        flags += ['+set', 'fs_game', 'remacri', '+set', 'fs_debug', '1']
    capture = GAME/'test-profile/frame.ppm'
    errors = []

    def run(name, cmd, mapname, extra=()):
        captures = {'':capture}
        if args.noise:
            captures.update({f'-{k}':capture.with_name(f'{k}.ppm') for k in ('mean','sigma')})
        if args.motion or args.stability:
            ticks=range(39) if args.stability else sorted(set(PAN_FRAMES).union(range(12))) if args.sweep else PAN_FRAMES
            captures.update({f'-pan-{t:02d}':capture.with_name(f'pan-{t:02d}.ppm') for t in ticks})
        for path in captures.values():
            path.unlink(missing_ok=True)
        if args.skip_intro: cmd = [*cmd, '+wait', '90', '+skipcinematic']
        if args.torch: cmd = [*cmd, '+wait', '90', '+actor', 'c_torchgnome']
        if args.powerup:
            item='models/'+powerups[args.powerup]+'.tik'
            cmd = [*cmd, '+wait', '90', '+give', item, '+wait', '4', '+use', item]
        if args.material_preview:
            cmd = [*cmd, '+wait', '90', '+viewspawn', 'models/'+args.material_preview+'.tik',
                   '+viewscale', previews[args.material_preview]]
        log = logs/(name+'.log')
        with log.open('wb') as out:
            try:
                status = subprocess.run([exe, *flags, *cmd], cwd=ROOT if args.app else GAME, env=env, stdout=out,
                                        stderr=subprocess.STDOUT, timeout=args.timeout).returncode
            except subprocess.TimeoutExpired:
                status = 'timeout'
        text = log.read_text(errors='replace')
        required = [f'Server: {mapname}', 'CL_InitCGame:', 'CS_PRIMED to CS_ACTIVE', *extra]
        if args.title:
            required = ['SDL title check passed']
        required += ['Alice renderer: OpenGL reference' if args.gl else 'native stage renderer']
        if args.metal and not args.title:
            required += ['Metal: completed', f'(mode {args.metal})']
        if args.material_audit:
            required += [f'MAT_AUDIT world-end {mapname}', 'MAT_AUDIT world ']
        if args.lighting or args.relief:
            enabled=int(bool(args.lighting and args.lighting!='original' and not args.no_bloom))
            required += [f'Metal look: lighting {args.lighting or "original"}, relief {args.relief or "original"}, bloom {enabled}']
        if args.local_color or args.portrait:
            required += [f'Metal Looking Glass: local color {args.local_color}, portrait {args.portrait}']
        if args.geometry:
            required += [f'Metal geometry: {args.geometry}, patch error', 'Geometry static:', 'Geometry frame:']
        if args.input:
            required += ['SDL held-key check passed', 'SDL gamepad check passed']
        if args.audio:
            required += ['OpenAL decoded stream', 'PCM bytes']
        if args.stability:
            required += [f'Stability test: tick {i},' for i in range(40)]
        if args.noise:
            required += ['Path noise: 32 settling + 64 fixed-scene frames']
        missing = [line for line in required if line not in text]
        if any(int(bad) for bad in re.findall(r'Fixture PDF: (\d+) mismatches', text)):
            missing.append('matching spatial light PDFs')
        if args.relief in ('normals', 'traced'):
            # A requested tier in the startup log is not proof of loaded materials.
            atlas=re.findall(r'Metal relief: (\d+) maps, (\d+) bounded triangles, [0-9.]+ MiB, (\d+) over budget',text)
            if not atlas or any(int(skipped) for _,_,skipped in atlas):
                missing.append('relief atlas within budget')
            elif name=='wchess2' and not args.stability:
                maps,bounded,_=map(int,atlas[-1])
                if not maps or bool(bounded)!=(args.relief=='traced'):
                    missing.append('White Chess relief material coverage')
                if args.relief=='traced' and not re.search(r'Relief audit: [1-9]\d* intersections',text):
                    missing.append('White Chess height-field intersections')
        if args.surface_audit:
            from surface_audit import parse
            try:
                shot=parse(text)
                if args.wait_for_play and (shot.flags!=0 or 'Surface camera ready:' not in text):
                    missing.append('non-cinematic camera before survey limit')
            except ValueError as e:
                missing.append(f'surface audit: {e}')
        if args.min_detail_relief is not None:
            # Bound textures and even secondary intersections can all be off camera.
            counts=re.findall(r'Relief camera: \d+/\d+ lighting rays, (\d+)/(\d+) detail rays',text)
            hits,total=map(int,counts[-1]) if counts else (0,0)
            if not total or not args.min_detail_relief <= hits/total <= 1:
                missing.append(f'native detail relief >= {args.min_detail_relief:.1%} (found {hits}/{total})')
        if args.geometry:
            missing.extend(geometry_errors(text, args.geometry, args.paint))
        if not args.metal and 'Metal: completed' in text:
            missing.append('ray pass disabled')
        if name == 'transition':
            # The first map's successful frame cannot stand in for the restart.
            if text.count('CL_InitCGame:') < 3 or text.count('CS_PRIMED to CS_ACTIVE') < 2:
                missing.append('second activation and video restart')
            if not args.gl and text.count('native stage renderer') < 2:
                missing.append('native renderer after restart')
            if args.metal and 'Metal: completed' not in text.rsplit('CL_InitCGame:', 1)[-1]:
                missing.append('lighting after restart')
        if args.powerup:
            from reconstruct import VARIANTS
            loaded = {line.split(' ',6)[-1].lower().rsplit('.',1)[0] for line in text.splitlines() if line.startswith('MAT_TEXTURE ')}
            missing.extend('power-up texture '+stem for stem in VARIANTS[args.powerup] if 'models/alice/'+stem not in loaded)
        if args.paint:
            if args.paint in ('reconstructed','ultra') and args.material_audit and 'MAT_RESPONSE ' not in text:
                missing.append('calibrated material response')
            if not any('.ftx (found in' in line and f"/{args.paint}/alice-paint.pk3')" in line and 'pt/' not in line for line in text.splitlines()):
                missing.append(f'an FTX read from the {args.paint} overlay')
        if args.remacri:
            if not any('.ftx (found in' in line and "/remacri')" in line for line in text.splitlines()):
                missing.append('an FTX read from the Remacri cache')
        if args.metal and ('RT unavailable:' in text or 'Metal lighting unavailable:' in text):
            missing.append('uninterrupted lighting')
        if paths and not args.title:
            counts=re.findall(r'Path audit: primary (\d+), secondary (\d+), deeper (\d+), refracted (\d+), area (\d+), temporal (\d+), spatial (\d+), spp (\d+)',text)
            if not counts or any((int(row[0])>0)!=(args.metal!=9) for row in counts):
                missing.append('verified primary visibility mode')
            rebuilt = [tuple(map(int, row)) for row in re.findall(
                r'Reconstruction: frame (\d+), virtual (\d+)/(\d+) \(posed (\d+)\), light resets (\d+), '
                r'cells (\d+), paths (\d+), extra (\d+), repaired (\d+), shadow changes (\d+)',text)]
            expected = args.metal==10 and not (args.legacy or args.no_history or args.no_denoiser)
            if len(rebuilt)!=(len(counts) if expected else 0):
                missing.append('appropriate reconstruction mode')
            for frame,used,traced,posed,resets,cells,reused,extra,repaired,shadows in rebuilt:
                if used>traced or posed>used or reused>cells or shadows>resets:
                    missing.append('consistent reconstruction counters')
                if not frame and (used or cells or reused or resets or repaired):
                    missing.append('clean virtual and indirect reset on cut')
                if extra and (args.samples or args.no_adaptive or args.no_gi):
                    missing.append('strict fixed path count')
            if args.quality=='native' and args.metal in (9,10):
                sizes=re.findall(r'Metal path: (\d+)x(\d+) -> (\d+)x(\d+), (.*)',text)
                if not sizes or any((w,h)!=(ow,oh) or not config.endswith(', native')
                                    for w,h,ow,oh,config in sizes) or 'Path detail:' in text:
                    missing.append('native 1:1 lighting without upscaling')
                elif args.metal==10 and (not counts or int(counts[-1][0])!=int(sizes[-1][2])*int(sizes[-1][3])):
                    missing.append('one native lighting primary per output pixel')
            elif args.metal==10 and not (args.spatial or args.metalfx):
                # A low-rate path grid is fine; a low-rate silhouette is not.
                sizes=re.findall(r'Metal path: (\d+)x(\d+) -> (\d+)x(\d+), (.*)',text)
                hits=re.findall(r'Path detail: (\d+) visibility rays, (\d+) uncovered hits',text)
                if not sizes:
                    missing.append('path grid and output dimensions')
                elif sizes[-1][:2]!=sizes[-1][2:4]:
                    pixels=int(sizes[-1][2])*int(sizes[-1][3])
                    if 'native detail' not in sizes[-1][4] or not hits or int(hits[-1][0])!=pixels:
                        missing.append('output-resolution ray visibility')
            if (args.materials or args.paint) and not re.search(r'Metal path scene: [1-9]\d* detail maps',text):
                missing.append('offline material detail maps')
            if args.reference_spp and (not counts or int(counts[-1][-1])!=args.reference_spp):
                missing.append('fresh high-spp reference')
            if args.verify_bake:
                proof=re.findall(r'Path bake check: (\d+)/(\d+) pixels changed before overlays',text)
                if len(proof)!=len(counts) or not proof or any(int(a) or not int(b) for a,b in proof):
                    missing.append('bit-identical pre-overlay world without lightmaps')
            if (args.strip_bake or args.verify_bake) and 'post-fit lightmaps stripped' not in text:
                missing.append('lightmap negative control')
        if 'offscreen surface limit reached' in text or 'too many skeleton models visible' in text:
            missing.append('full geometry capacity')
        if 'Save restore: unexpected' in text:
            missing.append('clean event restoration')
        if args.motion:
            if args.sweep and text.count('Sweep camera: ')!=len(captures):
                missing.append('sweep matrices')
            if 'Camera validation: pan, cut and return' not in text:
                missing.append('scripted camera cut')
            if args.metal:
                audit = [tuple(map(int, row)) for row in AUDIT.findall(text)]
                if paths and len(counts)==len(audit) and any(int(c[5]) for row,c in zip(audit,counts) if not row[0]):
                    missing.append('light reservoir invalidation on cuts')
                if args.metal==10:
                    texture = [tuple(map(int, row)) for row in re.findall(r'Path texture: (\d+)/(\d+) reprojected',text)]
                    if len(texture)!=len(audit) or any(used>total or (not row[0] and used)
                            for row,(used,total) in zip(audit,texture)):
                        missing.append('texture history audit or clean texture reset on cuts')
                    if (args.no_history or args.no_denoiser) and any(total for _,total in texture):
                        missing.append('texture history disabled')
                    if args.sweep and not (args.no_history or args.no_denoiser or args.metalfx) and not any(
                            used for used,_ in texture[1:12]):
                        missing.append('moving static texture reprojection')
                if len(audit)!=len(captures) or text.count('history reset on camera cut')<2:
                    missing.append('GPU audit or camera-cut resets')
                if any(row[0]==0 and row[5] for row in audit):
                    missing.append('clean disocclusion history')
                if args.no_offscreen and any(row[1] for row in audit):
                    missing.append('culled surfaces excluded')
                expected = not args.no_history and not args.no_denoiser and args.metal not in (2,11)
                if any(row[5] for row in audit)!=expected:
                    missing.append('expected temporal reuse')
        if args.profile and ('Alice frame:' not in text or (not args.gl and 'Metal GPU:' not in text)):
            missing.append('profiling windows')
        for suffix, path in captures.items():
            output = logs/(name+suffix+'.ppm')
            output.unlink(missing_ok=True)
            if valid_frame(path, suffix!='-sigma' and (args.metal<2 or paths)):
                path.replace(output)
            else:
                missing.append('complete, nonblank capture'+suffix)
        if status or missing or 'ERROR:' in text or 'recursive error' in text:
            print(f'FAIL {name}: exit {status}, missing {missing}, check {log}', flush=True)
            errors.append(name)
            return False
        if args.noise:
            print('PASS', name, next(line for line in text.splitlines() if 'Path noise: ' in line), flush=True)
        else:
            print('PASS', name, flush=True)
        return True

    def roundtrip(level, label):
        slot = 'mac_smoke'
        save = GAME/'test-profile/save'/slot
        for suffix in ('.sav', '.ssv', '.spv', '.tga'):
            save.with_suffix(suffix).unlink(missing_ok=True)
        if not run(label+'save', ['+map', level, '+wait', '750', '+savegame', slot], level):
            return
        if not all(save.with_suffix(ext).is_file() and save.with_suffix(ext).stat().st_size
                   for ext in ('.sav', '.ssv')):
            errors.append(level+': no new save pair')
            return
        run(label+'load', ['+loadgame', slot], level, ('Loading game...'+slot, 'G_ArchiveLevel:'))

    selected = maps if args.all else args.map
    if args.title:
        run('menu', [], None)
        selected = []
    elif not selected:
        selected = ['gvillage'] if args.roundtrip or not (args.save_load or args.transition) else []
    for name in selected:
        if args.roundtrip:
            roundtrip(name, name+'-')
        else:
            run(name, ['+map',name], name)
    if args.transition:
        run('transition', ['+map','gvillage','+wait','750','+map','wchess1','+wait','750',
                           '+vid_restart'], 'wchess1', ('Server: gvillage',))
    if args.save_load:
        roundtrip('wchess1', '')
    if errors:
        raise SystemExit('Failed: '+', '.join(errors))
    print('Logs and captures:', logs)


if __name__ == '__main__':
    main()
