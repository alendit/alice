#!/usr/bin/env python3
"""Synthetic response fixtures. No original art, GPU or learned weights needed."""
import importlib.util
import json
from types import SimpleNamespace
from unittest.mock import patch
from pathlib import Path
import struct
import tempfile
import unittest

import numpy as np
import reflectance as r
import reconstruct as rc
from alice_data import resident

spec = importlib.util.spec_from_file_location('check', Path(__file__).with_name('check-augment.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def gray(field):
    return np.repeat(field[..., None], 3, axis=2).astype(np.float32)


def ftx(rgb, scale=1, flag=0):
    rgba = np.full((*rgb.shape[:2], 4), 255, np.uint8)
    rgba[:, :, :3] = np.uint8(rgb*255+.5)
    rgba = np.repeat(np.repeat(rgba, scale, axis=0), scale, axis=1)
    return struct.pack('<3i', rgba.shape[1], rgba.shape[0], flag)+rgba.tobytes()


class ResponseTests(unittest.TestCase):
    def test_constant_flat_is_exact_and_dielectric(self):
        rgb = gray(np.full((64, 32), .5))
        gain, detail = r.solve(rgb, 'textures/a.ftx', 'stone')
        self.assertLess(float(np.max(abs(gain))), 1e-6)
        self.assertTrue(np.all(detail == [128, 128, round(255*r.PROFILES['stone'].rough), 0]))

    def test_neutral_gradual_shading_vs_paint_step(self):
        y, x = np.indices((128, 128))
        def adjusted(field):
            gain, _ = r.solve(gray(field), 'textures/a.ftx', 'stone')
            self.assertLessEqual(np.max(abs(gain)), .15001)
            result = field*np.exp(gain)
            self.assertLess(abs(result.mean()-field.mean()), .002)
            return result.std()/field.std()
        # Distinguish illumination from paint without prescribing the strength.
        shading = adjusted(.5*np.exp(.22*np.sin(2*np.pi*x/128)))
        paint = adjusted(.75-.55*((x//32+y//32)%2))
        self.assertLess(shading, paint)

    def test_chroma_discontinuity_suppresses_light_inference(self):
        x = np.linspace(0, 2*np.pi, 128, endpoint=False)
        rgb = gray(np.ones((128, 128))*(.45+.12*np.sin(x)))
        color = rgb.copy()
        color[..., 0] += .24*np.sin(x)
        color[..., 1] -= .24*.299/.587*np.sin(x)
        plain = r.solve(rgb, 'textures/a.ftx', 'ground')[0]
        chroma = r.solve(color, 'textures/a.ftx', 'ground')[0]
        self.assertLess(chroma.std(), plain.std())

    def test_tiled_solver_and_gain_upsampling_are_periodic(self):
        rgb = np.random.default_rng(99).uniform(.12, .65, (32, 64, 3)).astype(np.float32)
        def run(src):
            paint, aux, _ = r.reconstruct(ftx(src), ftx(src, 4), 'textures/a.ftx', 'wood')
            return (np.frombuffer(paint, np.uint8, offset=12).reshape(128, 256, 4),
                    np.frombuffer(aux, np.uint8, offset=12).reshape(32, 64, 4))
        before = run(rgb)
        after = run(np.roll(rgb, (7, -5), (0, 1)))
        for a, b, scale in zip(before, after, (4, 1)):
            self.assertTrue(np.array_equal(np.roll(a, (7*scale, -5*scale), (0, 1)), b))

    def test_face_color_preserved_no_embossed_eyes(self):
        rgb = np.random.default_rng(7).uniform(.38, .78, (128, 128, 3)).astype(np.float32)
        for stem in ('body3', 'blinkface'):
            paint, aux, _ = r.reconstruct(ftx(rgb), ftx(rgb, 2), f'models/alice/{stem}.ftx', 'skin')
            self.assertEqual(paint, ftx(rgb, 2))
            d = np.frombuffer(aux, np.uint8, offset=12).reshape(128, 128, 4)
            self.assertTrue(np.all(d[:, :, :2] == 128))

    def test_oxidation_reduces_metal_coverage_not_brass(self):
        src = gray(np.full((32, 64), .4))
        src[:, 32:] = [.5, .28, .15]
        _, iron = r.solve(src, 'textures/a.ftx', 'weathered')
        _, brass = r.solve(src, 'textures/a.ftx', 'alloy')
        self.assertGreater(iron[16, 8, 3], iron[16, 46, 3])
        self.assertLess(iron[16, 8, 2], iron[16, 46, 2])
        self.assertTrue(np.all(brass[:, :, 3] == round(255*r.PROFILES['alloy'].metal)))

    def test_neural_grain_never_changes_parameters_and_flag_mismatch_rejected(self):
        src = gray(np.full((32, 32), .43))
        other = np.random.default_rng(1).random(src.shape)
        def run(paint):
            return r.reconstruct(ftx(src), paint, 'textures/a.ftx', 'wood')[1]
        self.assertEqual(run(ftx(src, 2)), run(ftx(other, 2)))
        with self.assertRaises(ValueError):
            run(ftx(src, 2, 1))

    def test_ultra_alpha_is_data_not_a_colour_prediction(self):
        name = 'textures/trim/test.ftx'
        rgb = gray(np.full((8, 64), .42))
        job = rc.a.Paint(name, 64, 8, {}, 1, 4)
        for mask in (np.zeros((8, 64), np.uint8), np.arange(512).reshape(8, 64).astype(np.uint8)):
            raw = bytearray(ftx(rgb, flag=1))
            raw[15::4] = mask.tobytes()
            prediction = ftx(gray(np.full((8, 64), .88)), 4)
            anchored = rc.anchored_paint(raw, job, prediction, .7)
            paint, detail, _ = r.reconstruct(raw, anchored, name, 'alloy')
            self.assertEqual(struct.unpack_from('<3i', paint), (256, 32, 1))
            self.assertEqual(struct.unpack_from('<3i', detail), (64, 8, 1))
            samples = np.frombuffer(paint, np.uint8, offset=12).reshape(8, 4, 64, 4, 4)[..., 3]
            self.assertTrue(np.all(samples == mask[:, None, :, None]))
            bad = bytearray(anchored)
            bad[15] ^= 1
            with self.assertRaisesRegex(ValueError, 'modified source alpha'):
                r.reconstruct(raw, bad, name, 'alloy')

    def test_ultra_live_conflict_wins_but_unused_test_shader_does_not(self):
        name = 'textures/trim/bronze.ftx'
        raw = ftx(gray(np.arange(512).reshape(8, 64)/512), flag=1)
        stage = dict(tcgen='base', detail=False, frames=1, rgb='identity', mods=[], blend='blend', cutout=True)
        base = dict(name='wall', route='ray', observations=[dict(base=name)])
        overlay = dict(name='glass', route='overlay', observations=[])
        def decision():
            return rc.ultra_coverage.decide(name, raw, {(64, 8)}, [(overlay, stage), (base, stage)])
        self.assertIsNone(decision())
        overlay['observations'].append(dict(kind='overlay'))
        self.assertIn('glass', decision())
        overlay['observations'].clear()
        base['observations'][0]['lit'] = 1
        self.assertIn('emissive', decision())
        base['observations'].clear()
        self.assertIn('no confirmed base', decision())

    def test_ultra_retains_named_limits_and_forbids_arbitrary_paths(self):
        def reason(w, h, name='textures/trim/line.ftx'):
            raw = ftx(gray(np.zeros((h, w))))
            return rc.ultra_coverage.decide(name, raw, {(w, h)}, [])
        self.assertIn('constant', reason(8, 8))
        self.assertIn('2048', reason(1024, 128))
        self.assertIn('resamples', reason(128, 131))
        self.assertIn('unsafe', reason(8, 8, 'textures/../x.ftx'))

    def test_specific_review_beats_conflicting_detail_and_unknown_defaults(self):
        with patch.dict(r.REVIEW, {'wall/a': 'stone'}):
            self.assertEqual(r.profile('textures/wall/a.ftx', ['metal']), ('stone', 'review'))
        self.assertEqual(r.profile('textures/wall/a.ftx', ['metal']), ('coated', 'detail'))
        self.assertEqual(r.profile('textures/wall/a.ftx', ['stone', 'metal']), ('paint', 'fallback'))
        self.assertEqual(r.profile('textures/wall/painting.ftx', ['metal'])[0], 'art')

    def test_ultra_promotes_reduced_input_without_changing_normal_plan(self):
        name = 'textures/scene/stone.ftx'
        raw = ftx(gray(np.full((32, 32), .5)))
        key = dict(source=rc.digest(raw), scale=2, recipe=rc.a.RECIPE, strength=.7)
        book = SimpleNamespace(read=lambda n: json.dumps(dict(entries={name: key})))
        assets = SimpleNamespace(read=lambda n: raw, maps=lambda: ['scene'])
        rows = [dict(image=name, w=32, h=32, bytes=rc.a.chain(32, 32))]
        stock = dict(resident={'scene': rows}, shaders={})
        with patch.object(rc.a, 'eligible', return_value=([SimpleNamespace(name=name)], {})):
            with patch('builtins.print'):
                ordinary, cost = rc.selection(assets, stock, book, False)
                ultra, new_cost = rc.selection(assets, stock, book, False, True)
            self.assertEqual((ordinary[name]['scale'], ordinary[name]['infer']), (2, False))
            self.assertEqual((ultra[name]['scale'], ultra[name]['infer']), (4, True))
            self.assertEqual(new_cost-cost, 4*32*32*(16-4))
            key['source'] = 'stale'
            with self.assertRaisesRegex(ValueError, 'stale'):
                rc.selection(assets, stock, book, False, True)

    def test_true_fourfold_character_sheet_and_guard(self):
        rgb = gray(np.full((32, 512), .35))
        paint, aux, _ = r.reconstruct(ftx(rgb), ftx(rgb, 4), 'models/alice/body3.ftx', 'skin')
        self.assertEqual(struct.unpack_from('<3i', paint), (2048, 128, 0))
        self.assertEqual(struct.unpack_from('<3i', aux), (512, 32, 1))
        invalid = gray(np.full((32, 1024), .35))
        with self.assertRaises(ValueError):
            r.reconstruct(ftx(invalid), ftx(invalid, 4), 'models/alice/body3.ftx', 'skin')

    def test_ultra_must_retain_real_mip_chains_and_microtextures(self):
        dims = {'textures/test.ftx': (2048, 2048, 23_767_720)}
        row = dict(image='textures/test.tga', response=True, w=2048, h=2048, tw=2048, th=2048, bytes=23_767_720)
        stock = dict(resident={'scene': [row]})
        active = dict(resident={'scene': [row]*12})
        with self.assertRaisesRegex(ValueError, 'microtextures'):
            check.verify_runtime(stock, active, dims, True, ultra=True)
        active['microtextures'] = {'scene': ['textures/test']}
        check.verify_runtime(stock, active, dims, True, ultra=True)
        with self.assertRaisesRegex(ValueError, 'atlas'):
            check.verify_runtime(stock, active, dims, True)
        active['resident']['scene'] = [row]*15
        with self.assertRaisesRegex(ValueError, 'atlas'):
            check.verify_runtime(stock, active, dims, True, ultra=True)
        row['tw'] = 1024
        with self.assertRaisesRegex(ValueError, 'lost paint'):
            check.verify_runtime(stock, active, dims, True, ultra=True)

    def test_blink_probe_must_be_real_and_use_the_correct_decoder(self):
        name = 'models/alice/blinkface.ftx'
        face = dict(image=name, w=1024, h=1024, tw=1024, th=1024, bytes=5941928, response=True)
        other = dict(image='other', bytes=4)
        stock = dict(resident={'scene': [other]})
        dims = {name: (1024, 1024, 5941928)}
        with self.assertRaisesRegex(ValueError, 'No runtime evidence'):
            check.verify_runtime(stock, stock, dims, True)
        with self.assertRaisesRegex(ValueError, 'does not contain'):
            check.verify_runtime(stock, stock, dims, True, blink=[other])
        with self.assertRaisesRegex(ValueError, 'wrong decoder'):
            check.verify_runtime(stock, stock, dims, True, blink=[dict(face, response=False)])
        check.verify_runtime(stock, stock, dims, True, blink=[face])

    def test_live_response_tag_and_dimensions_are_both_required(self):
        with tempfile.TemporaryDirectory() as root:
            f = Path(root)/'probe.log'
            f.write_text('MAT_RESPONSE textures/test.tga\nMAT_TEXTURE 32 32 32 32 6824 textures/test.tga\n')
            rows = resident(f)
            dims = {'textures/test.ftx': (32, 32, 6824)}
            stock = active = dict(resident={'scene': rows})
            check.verify_runtime(stock, active, dims, True)
            del rows[0]['response']
            with self.assertRaisesRegex(ValueError, 'wrong decoder'):
                check.verify_runtime(stock, active, dims, True)
            rows[0]['bytes'] -= 4
            with self.assertRaisesRegex(ValueError, 'lost paint'):
                check.verify_runtime(stock, active, dims)
            f.write_text('MAT_RESPONSE other\nMAT_TEXTURE 32 32 32 32 6824 textures/test.tga\n')
            with self.assertRaisesRegex(ValueError, 'mismatch'):
                resident(f)


if __name__ == '__main__':
    unittest.main()
