#!/usr/bin/env python3
"""Synthetic camera-coverage regressions. No installed game data needed."""
import unittest
from surface_audit import parse


SAMPLE = """Metal: 6 triangles, 2 textures, 0 lights, 1.0 MiB secondary texels
Metal relief: 1 maps, 2 bounded triangles, 1.00 MiB, 0 over budget
Surface camera: -1.50 0.00 1.00, 4x2
Relief camera: 1/2 lighting rays, 2/8 detail rays
SURFACE bound 2 4.0 3 2 textures/floor/a.tga
SURFACE normals 3 2.0 1 0 textures/floor/a.tga
SURFACE plane 1 2.0 2 0 textures/wall/b.tga
SURFACE posed 0 0 1 0 -
SURFACE miss 0 0 1 0 -
Surface snapshot: tick 300, camera flags 0
"""


class SurfaceTests(unittest.TestCase):
    def test_native_detail_only_and_same_image_different_roles(self):
        shot = parse(SAMPLE)
        self.assertEqual((shot.hits, shot.pixels, shot.tick, shot.flags), (2, 8, 300, 0))
        self.assertEqual([r.route for r in shot.rows if r.image.endswith('/a.tga')], ['bound', 'normals'])

    def test_no_detail_no_visible_refinements_is_not_a_broken_log(self):
        shot = parse(SAMPLE.replace('1/2 lighting rays, 2/8', '0/8 lighting rays, 0/0')
                     .replace('4.0 3 2', '4.0 3 0').replace('camera flags 0', 'camera flags 1'))
        self.assertEqual((shot.hits, shot.pixels, shot.maps, shot.flags), (0, 8, 1, 1))

    def test_reject_incomplete_or_contradictory_evidence(self):
        for before, after in [('6 triangles', '5 triangles'), ('0 over', '1 over'), ('2/8', '1/8'),
                              ('4x2', '3x3'), ('2 bounded', '1 bounded'), ('0 0 1 0 -', '0 0 2 0 -'),
                              ('bound 2', 'plane 2'), ('miss 0', 'posed 0')]:
            with self.subTest(before=before), self.assertRaises(ValueError):
                parse(SAMPLE.replace(before, after))
        with self.assertRaises(ValueError):
            parse(SAMPLE + SAMPLE)


if __name__ == '__main__':
    unittest.main()
