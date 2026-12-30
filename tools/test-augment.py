#!/usr/bin/env python3
"""Synthetic texture tests: NumPy and Pillow, no checkpoint or stock art."""
from collections import Counter
from pathlib import Path
import struct
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

import numpy as np
import augment as a


def job(w=32, h=16):
    return a.Paint('textures/test/paint.ftx', w, h, Counter(scene=2), 42)


class TextureTests(unittest.TestCase):
    def test_exact_cost_and_duplicate_residency(self):
        q = job()
        base = 2*a.chain(32, 16)
        self.assertEqual(a.chain(4, 1), 28)
        totals = Counter(scene=base)
        self.assertEqual(a.allocate([q], totals, q.size(2)-1), [])
        self.assertEqual(a.allocate([q], totals, q.size(4)), [q])
        self.assertEqual(q.scale, 4)
        self.assertEqual(totals['scene'], base + 2*a.chain(128, 64))

    def test_global_and_per_map_caps(self):
        q = job(512, 16)
        self.assertEqual(a.allocate([q], Counter(), 100*a.MIB)[0].scale, 2)
        q = job()
        totals = Counter(scene=a.ATLAS-2*q.cost(2))
        self.assertEqual(a.allocate([q], totals, q.size(4))[0].scale, 2)
        self.assertEqual(totals['scene'], a.ATLAS)

    def test_mask_and_animation_win_over_shared_paint(self):
        t = dict(image='textures/a.tga', images=['textures/a.tga'], frames=1, detail=False,
                 cutout=False, tcgen='base', rgb='default', blend='replace', mods=[])
        s = dict(stages=[t], route='ray', observations=[])
        self.assertFalse(a.protected({'paint': s}))
        for variant in (dict(blend='add'), dict(tcgen='environment'), dict(cutout=True), dict(detail=True)):
            mixed = dict(s, stages=[dict(t, **variant)])
            self.assertEqual(a.protected({'paint': s, 'other': mixed}), {'textures/a.ftx'})
        animated = dict(t, images=['textures/a.tga', 'textures/b.tga'], frames=2)
        self.assertEqual(a.protected({'s': dict(s, stages=[animated])}), {'textures/a.ftx', 'textures/b.ftx'})

    def test_broad_color_is_anchored_and_relief_does_not_follow_ai(self):
        q = job()
        def pixels(w, h, gray):
            return struct.pack('<3i', w, h, 0) + bytes([gray]*3+[255])*w*h
        raw = pixels(32, 16, 110)
        aux = []
        for q.scale in (2, 4):
            paint, params = a.augment(raw, q, pixels(128, 64, 170), .7)
            self.assertEqual(paint, pixels(32*q.scale, 16*q.scale, 110))
            aux.append(params)
        self.assertEqual(aux[0], aux[1])

    def test_wrap_and_fine_detail(self):
        rng = np.random.default_rng(42)
        src = rng.integers(10, 245, (12, 12, 3), dtype=np.uint8)
        pred = rng.integers(10, 245, (48, 48, 3), dtype=np.uint8)
        for scale in (2, 4):
            out = a.anchor(src, pred, scale, 'wrap', .7)
            self.assertFalse(np.array_equal(out, a.anchor(src, pred, scale, 'wrap', 0)))
            shifted = a.anchor(np.roll(src, 1, 1), np.roll(pred, 4, 1), scale, 'wrap', .7)
            np.testing.assert_array_equal(np.roll(out, scale, 1), shifted)

    def test_interrupted_publish_and_reuse(self):
        q = job()
        q.scale = 2
        args = SimpleNamespace(strength=.7, replace=True, weights='unused')
        raw = struct.pack('<3i', 32, 16, 0)+bytes(32*16*4)
        assets = SimpleNamespace(read=lambda name: raw)
        fake = struct.pack('<3i', 128, 64, 0)+bytes(128*64*4)
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d)/'overlay'/'test.pk3'
            with (patch.object(a, 'GAME', Path(d)), patch.object(a, 'PACK', dest),
                  patch.object(a.shutil, 'disk_usage', return_value=SimpleNamespace(free=8*1024*a.MIB)),
                  patch.object(a.remacri, 'OUTPUT', Path(d)), patch.object(a.remacri, 'load_model'),
                  patch.object(a.remacri, 'render', return_value=fake) as render):
                a.build(assets, [q], args)
                with zipfile.ZipFile(dest) as z:
                    self.assertEqual(set(z.namelist()), {q.name, 'pt/'+q.name, a.MANIFEST})
                render.side_effect = RuntimeError('interrupted')
                a.build(assets, [q], args)
                self.assertEqual(render.call_count, 1)
                before = dest.read_bytes()
                args.strength = .6
                with self.assertRaises(RuntimeError):
                    a.build(assets, [q], args)
                self.assertEqual(dest.read_bytes(), before)


if __name__ == '__main__':
    unittest.main()
