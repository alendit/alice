#!/usr/bin/env python3
"""Synthetic material audit fixtures. No game, proprietary assets, or GPU required."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('audit', Path(__file__).with_name('audit-materials.py'))
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


def fixture(body, name='fixture', observations=()):
    raw = f'{name} {{\n{body}\n}}'.encode()
    s, = audit.definitions(raw, 'test.shader')
    s.update(models=[dict(model_has_dlight=True)], maps={}, observations=observations)
    audit.classify(s)
    return s


class MaterialTests(unittest.TestCase):
    def test_tiki_filenames_alternates_and_globals(self):
        refs = list(audit.bindings(b'''path models/Fixture
          surface left shader Paint.tga
          // surface left shader bad
          surface left shader alt.tga
          surface right shader global
          dlight 1 1 0 100
        ''', 'prop.tik'))
        self.assertEqual([n for n, _ in refs], ['models/fixture/paint', 'models/fixture/alt', 'global'])
        self.assertTrue(all(b['model_has_dlight'] for _, b in refs))

    def test_overrides_and_disabled_stages(self):
        class Assets:
            entries = {'scripts/lo.shader': (Path('pak0'), ''), 'scripts/hi.shader': (Path('pak6'), '')}

            def maps(self):
                return []

            def read(self, path):
                if 'lo.' in path:
                    return b'name { { map old } }'
                return b'''name { { map first } }
                    name { { map second }
                    if 0
                    { map disabled }
                    endif
                    if shaderlod .45
                    { animMap 5 mask1 mask2
                      blendFunc GL_ONE GL_ONE // tcGen environment
                    }
                    endif }'''
        shaders, stats = audit.inventory(Assets())
        self.assertEqual((stats['definitions'], stats['effective']), (3, 1))
        s = shaders['name']
        self.assertEqual([t['image'] for t in s['stages']], ['second', 'mask1'])
        self.assertEqual(s['stages'][1]['frames'], 2)
        audit.classify(s)
        self.assertEqual((s['signal'], s['queue']), ('additive', 'no-binding'))

    def test_lamp_and_shared_image_are_different(self):
        lamp = fixture('''{ map base }
            { map swirl
              blendfunc add }
            { map shared
              blendfunc blend }''', 'torchgnome_ball')
        self.assertEqual(lamp['queue'], 'lamp-control')
        self.assertIn('alpha-cover', lamp['hints'])
        self.assertEqual(fixture('{ map shared }', 'torchgnome_ballmetal')['queue'], 'ordinary')
        self.assertEqual(fixture('{ map glow } { map metal\nblendfunc blend }')['queue'], 'alpha-stack')

    def test_cutouts_overlays_and_reflections(self):
        body = '''{ map base
            depthwrite
            blendfunc blend
            alphafunc gt0 }
            { map glow
            blendfunc gl_src_alpha gl_one }'''
        self.assertEqual(fixture(body)['queue'], 'additive')
        self.assertEqual(fixture(body.replace('alphafunc gt0', ''))['queue'], 'overlay')
        self.assertEqual(fixture(body.replace('map glow', 'map glow\ntcgen environment'))['queue'], 'environment')
        self.assertEqual(fixture(body, observations=[{'map': 'test', 'kind': 'overlay'}])['queue'], 'overlay')

    def test_detail_evidence_and_existing_source(self):
        layers = '''{ map $lightmap } { map fine.tga
              detail
              blendfunc gl_dst_color gl_src_color }
              { map paint.tga
              blendfunc filter }'''
        self.assertEqual(fixture(layers)['signal'], 'ordinary')
        obs = dict(kind='world', map='test', surfaces=5, lightdefs=2, lit=2, base='fine.tga')
        s = fixture(layers+' { map mask\nblendfunc add }', observations=[obs])
        self.assertEqual(s['queue'], 'additive')
        self.assertIn('constant-emission', s['hints'])
        self.assertEqual(audit.summary([s])['additive']['static_detail_selected'], 5)

    def test_program_is_not_a_light(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d)/'test.log'
            data = 'Metal: completed\nMAT_AUDIT world wall base 2 4 0 0\nMAT_AUDIT program wall mixed\nMAT_AUDIT world-end test\n'
            log.write_text(data)
            obs = audit.read_log(log, 'test')[0][1]
            shader = fixture('{ map base } { map mask\n blendfunc add }', observations=[obs])
            totals = audit.summary([shader])['additive']
            self.assertEqual((totals['translated'], totals['translated_surfaces'], totals['lit']), (1, 4, 0))
            for value in ('wrong mixed', 'wall unknown', 'wall mixed\nMAT_AUDIT program wall unlit'):
                log.write_text(data.replace('wall mixed', value))
                with self.assertRaises(ValueError):
                    audit.read_log(log, 'test')

    def test_reject_incomplete_or_wrong_map_observations(self):
        with tempfile.TemporaryDirectory() as d:
            file = Path(d)/'test.log'
            data = 'Metal: completed\nMAT_AUDIT world wall base 2 4 0 0\nMAT_AUDIT world-end test\n'
            file.write_text(data)
            self.assertEqual(audit.read_log(file, 'test')[0][1]['surfaces'], 4)
            with self.assertRaises(ValueError):
                audit.read_log(file, 'other')
            file.write_text(data+'MAT_AUDIT posed lamp mask 2 0 0 0\n')
            with self.assertRaises(ValueError):
                audit.read_log(file, 'test')


if __name__ == '__main__':
    unittest.main()
