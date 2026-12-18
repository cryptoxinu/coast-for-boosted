#!/usr/bin/env python3
"""python3 Tools/PlanData/test_build.py. Offline: every download is put in the cache first."""
import json, pathlib, sys, tempfile, unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import build


def decode(text):
    """Google polyline, five decimals, back to [lon, lat] pairs."""
    points, index, lat, lon = [], 0, 0, 0
    while index < len(text):
        values = []
        for _ in range(2):
            shift = result = 0
            while True:
                byte = ord(text[index]) - 63
                index += 1
                result |= (byte & 31) << shift
                shift += 5
                if byte < 32:
                    break
            values.append(~(result >> 1) if result & 1 else result >> 1)
        lat, lon = lat + values[0], lon + values[1]
        points.append([lon / 1e5, lat / 1e5])
    return points


TRUCK = [[-73.97, 40.68], [-73.96, 40.681]]
FAST = [[-73.95, 40.70], [-73.95, 40.71]]
CORRIDOR = [[-73.99, 40.73], [-73.98, 40.735]]


class BusyLayerTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.cache = pathlib.Path(self.folder.name)
        self.write('bike.geojson', {'features': []})
        self.write('ratings.json', [])
        self.write('poor.json', [])

    def tearDown(self):
        self.folder.cleanup()

    def write(self, name, value):
        (self.cache / name).write_text(json.dumps(value))

    def source(self, name, lines, rows=None, kind='MultiLineString'):
        features = [{'geometry': {'type': kind, 'coordinates': [line] if kind == 'MultiLineString' else line}} for line in lines]
        self.write(name + '.geojson', {'features': features})
        self.write(name + '-count.json', [{'count': str(len(features) if rows is None else rows)}])

    def test_three_sources_become_one_busy_key(self):
        self.source('trucks', [TRUCK])
        self.source('fast', [FAST], kind='LineString')
        self.source('corridors', [CORRIDOR])
        result = build.streets(self.cache)
        self.assertEqual(sorted(result), ['busy'])
        decoded = [decode(line) for line in result['busy']]
        self.assertEqual(len(decoded), 3)
        # Joining may flip a line's direction. Busy has none.
        for line in (TRUCK, FAST, CORRIDOR):
            self.assertTrue(line in decoded or line[::-1] in decoded, line)

    def test_a_capped_download_fails(self):
        self.source('trucks', [TRUCK], rows=2)
        self.source('fast', [FAST])
        self.source('corridors', [CORRIDOR])
        with self.assertRaisesRegex(ValueError, 'trucks: 1 of 2 rows'):
            build.busy(self.cache)

    def test_an_empty_layer_fails(self):
        self.source('trucks', [TRUCK])
        self.source('fast', [])
        self.source('corridors', [CORRIDOR])
        with self.assertRaisesRegex(ValueError, 'fast: no lines'):
            build.busy(self.cache)

    def test_count_asks_for_the_same_rows(self):
        self.assertIn("postvz_sl", build.BUSY['fast'])
        self.write('fast-count.json', [{'count': '7'}])
        self.assertEqual(build.count(self.cache, 'fast', build.BUSY['fast']), 7)


if __name__ == '__main__':
    unittest.main()
