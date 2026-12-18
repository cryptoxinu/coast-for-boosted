#!/usr/bin/env python3
"""python3 -I -m unittest discover -s Tools/Timetable -p 'test_*.py'. Offline: synthetic feeds and the
committed fixtures in Tests/Fixtures/Timetable only."""
import datetime, hashlib, json, pathlib, struct, sys, tempfile, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import compile as ctt_compile  # noqa: E402
import ctt  # noqa: E402
import fixtures  # noqa: E402
import slice as ctt_slice  # noqa: E402

FIXTURES = ctt_slice.OUT
CompileError = ctt_compile.CompileError
day = ctt_compile.day


def fixture(name):
    return ctt.read(ctt.inflate((FIXTURES / f'{name}.ctt.z').read_bytes()))


def build(kind, groups, today='20261217', **options):
    feeds = [[ctt_compile.Feed('test', files) for files in group] for group in groups]
    raw, info = ctt_compile.compile_part(kind, feeds, day(today), compiled='2026-12-17T23:00:00Z', **options)
    return ctt.read(raw), info


def active(view, trip, date):
    return date in view['services'][trip['service']]


def patterns(view, route=None):
    return [p for p in view['patterns'] if route is None or p['route'] == route]


def bus(stops, lat=40.65):
    b = fixtures.Builder('20261012', '20270102')
    for i, s in enumerate(stops):
        b.stop(s, f'STOP {s}', lat + i * 0.003, -73.93)
    return b


class FormatTests(unittest.TestCase):
    def test_header_and_sections_follow_the_contract(self):
        raw = ctt.inflate((FIXTURES / 'l-sunday.ctt.z').read_bytes())
        self.assertEqual(raw[:4], b'CTT1')
        self.assertEqual(struct.unpack_from('<HH', raw, 4), (1, 0))
        self.assertEqual(raw[8], 1)
        self.assertEqual(raw[9:12], b'\0\0\0')
        first, days, zero, valid_from, valid_through, planned, count = struct.unpack_from('<iHHiiiI', raw, 12)
        self.assertEqual((first, valid_from, valid_through, planned, zero), (20261203, 20261203, 20270515, 0, 0))
        self.assertEqual(days, (datetime.date(2027, 5, 15) - datetime.date(2026, 12, 3)).days + 1)
        self.assertEqual(raw[36:64], b'\0' * 28)
        names = []
        for i in range(count):
            fourcc, offset, length, _ = struct.unpack_from('<4sIII', raw, 64 + 16 * i)
            names.append(fourcc.decode())
            self.assertEqual(offset % 4, 0)
            self.assertLessEqual(offset + length, len(raw))
        self.assertEqual(names, 'STRS STRO STOP ENTR SERV ROUT PATT PSTP PFLG TRIP TKEY PRFV XFER SHAP SHPO PSHP META'.split())
        self.assertEqual(fixture('restricted-loop')['sections'][-1], 'META')
        self.assertNotIn('SHAP', fixture('restricted-loop')['sections'])

    def test_live_keys_are_fnv1a64(self):
        self.assertEqual(ctt_compile.fnv1a64(''), 0xcbf29ce484222325)
        self.assertEqual(ctt_compile.fnv1a64('a'), 0xaf63dc4c8601ec8c)
        view = fixture('l-sunday')
        trip = next(t for p in patterns(view) for t in p['trips'] if t['start'] == '01:03:00' and p['direction'] == 0)
        self.assertEqual(trip['key'], f"{ctt_compile.fnv1a64('006300_L..N'):016x}")
        loop = fixture('restricted-loop')
        self.assertEqual(next(p for p in loop['patterns'] if p['direction'] == 0)['trips'][0]['key'], f"{ctt_compile.fnv1a64('EN_D6-Weekday-000420_B99_0'):016x}")

    def test_same_key_on_a_shared_day_is_ambiguous(self):
        b = fixtures.Builder()
        fixtures.small_line(b, 'G', ['G20', 'G21', 'G22'])
        b.route('G')
        b.service('Weekday', '1111100')
        b.service('Daily', '1111111')
        b.run('A_060000_G..N01R', 'G', 'Weekday', 0, 'Court Sq', ['G20', 'G21'], 36000, [0, 300], '', 'N')
        b.run('B_060000_G..N02R', 'G', 'Daily', 0, 'Court Sq', ['G20', 'G22'], 36000, [0, 600], '', 'N')
        b.run('C_061000_G..N01R', 'G', 'Weekday', 0, 'Court Sq', ['G20', 'G21'], 36600, [0, 300], '', 'N')
        view, info = build('subway', [[b.files()]])
        flags = {t['start']: t['flags'] & ctt_compile.AMBIGUOUS for p in view['patterns'] for t in p['trips']}
        self.assertEqual(flags, {'10:00:00': 1, '10:10:00': 0})
        self.assertEqual(info['counts']['ambiguousTrips'], 2)


class FixtureTests(unittest.TestCase):
    def test_l_sunday_regular(self):
        view = fixture('l-sunday')
        self.assertEqual(ctt.departures(view, 'L08', 'L', 0, 20261220, '01:00:01', '02:00:00'), ['01:14:00', '01:34:00', '01:54:00'])
        late = ctt.departures(view, 'L08', 'L', 0, 20261219, '24:00:00')
        self.assertEqual(late, ['24:01:00', '24:11:30', '24:24:00'])
        self.assertEqual(ctt.departures(view, 'L08', 'L', 0, 20261220, '24:00:00'), [])
        self.assertEqual(ctt.departures(view, 'L08', 'L', 0, 20261225, '01:30:00', '01:40:00'), ['01:34:00'])
        bedford = next(s for s in view['stops'] if s['id'] == 'L08')
        self.assertEqual((bedford['name'], bedford['lat'], bedford['lon']), ('Bedford Av', 40717304, -73956872))
        self.assertEqual(bedford['transfers'], [{'to': 'L08', 'seconds': 180, 'kind': 0}])
        self.assertEqual([s['flags'] for s in view['stops'] if s['id'] in ('L03', 'L08', 'L22')], [1, 0, 0])
        self.assertEqual(view['routes'], [{'name': 'L', 'color': '7C858C', 'mode': 0}])

    def test_entrances_match_station_ids(self):
        doors = fixture('l-sunday')['entrances']
        self.assertEqual([(d['stop'], d['kind'], d['entry'], d['exit']) for d in doors],
                         [('L03', 'ramp', False, True), ('L08', 'elevator', True, False), ('L08', 'stairs', True, True)])

    def test_l_supplement_replaces(self):
        view = fixture('l-supplement')
        self.assertEqual(view['plannedThrough'], 20261220)
        self.assertEqual(ctt.departures(view, 'L08', 'L', 0, 20261220, '01:00:01', '02:00:00'),
                         ['01:09:30', '01:21:30', '01:33:30', '01:45:30', '01:57:30'])
        self.assertEqual(ctt.departures(view, 'L08', 'L', 0, 20261227, '01:00:01', '02:00:00'), ['01:14:00', '01:34:00', '01:54:00'])
        short = [p for p in patterns(view) if p['stops'][-1] == 'L22']
        self.assertEqual(len(short), 1)
        self.assertEqual(short[0]['headsign'], 'Broadway Junction')
        self.assertEqual(sum(active(view, t, 20261220) for t in short[0]['trips']), 4)
        blank = [t for p in patterns(view) for t in p['trips'] if t['flags'] & ctt_compile.APPROXIMATE]
        self.assertEqual(len(blank), 9)
        self.assertTrue(all(active(view, t, 20261220) for t in blank))
        self.assertIsNone(short[0]['shape'])

    def test_overnight_seconds_kept(self):
        view = fixture('overnight')
        starts = [t['start'] for t in view['patterns'][0]['trips']]
        self.assertEqual(starts, ['23:50:00', '23:55:00', '24:30:00', '25:10:00'])
        raw = ctt.inflate((FIXTURES / 'overnight.ctt.z').read_bytes())
        offset = next(struct.unpack_from('<I', raw, 64 + 16 * i + 4)[0] for i in range(struct.unpack_from('<I', raw, 32)[0])
                      if raw[64 + 16 * i:68 + 16 * i] == b'TRIP')
        self.assertEqual(struct.unpack_from('<i', raw, offset + 16 * 3)[0], 90600)
        self.assertEqual(view['patterns'][0]['trips'][1]['times'][-1], ['24:15:00', '24:15:00'])

    def test_dst_origin(self):
        view = fixture('dst')
        self.assertEqual((view['firstDay'], view['validFrom'], view['validThrough']), (20270301, 20270301, 20271130))
        days = view['services'][0]
        self.assertEqual(len(days), view['dayCount'])
        self.assertIn(20270314, days)
        self.assertIn(20271107, days)
        self.assertEqual([t['start'] for t in view['patterns'][0]['trips']], ['01:30:00', '02:30:00', '03:30:00', '25:30:00'])

    def test_restricted_and_loops(self):
        view = fixture('restricted-loop')
        pattern = next(p for p in view['patterns'] if p['direction'] == 0)
        self.assertEqual(pattern['stops'], ['900001', '900002', '900003', '900004', '900002', '900005'])
        self.assertEqual(pattern['flags'], [2, 0, 0, 0, 0, 1])
        self.assertTrue(all(s['flags'] == 3 for s in view['stops']))
        walk = {(s['id'], x['to']): x for s in view['stops'] for x in s['transfers']}
        self.assertEqual(set(walk), {('900005', '900006'), ('900006', '900005')})
        self.assertEqual(walk[('900005', '900006')]['kind'], 1)
        self.assertAlmostEqual(walk[('900005', '900006')]['seconds'], round(99.5 * 1.3 / 1.34), delta=2)

    def test_fifo_split_same_day_only(self):
        view = fixture('overtake')
        groups = [[t['start'] for t in p['trips']] for p in view['patterns']]
        self.assertEqual(groups, [['08:00:00', '08:02:00', '08:30:00'], ['08:05:00']])
        self.assertEqual(view['meta']['counts']['fifoSplits'], 1)

    def test_bus_holiday_independent(self):
        subway, bus_view = fixture('l-sunday'), fixture('bus-holiday')
        runs = lambda date: [t['start'] for t in bus_view['patterns'][0]['trips'] if active(bus_view, t, date)]
        self.assertEqual(runs(20261224), ['08:00:00'])
        self.assertEqual(runs(20261225), ['09:00:00'])
        self.assertEqual(runs(20261226), ['09:00:00'])
        self.assertEqual(ctt.departures(subway, 'L08', 'L', 0, 20261225, '01:30:00', '01:40:00'), ['01:34:00'])
        self.assertEqual(ctt.departures(subway, 'L08', 'L', 0, 20261226, '01:30:00', '01:40:00'), [])

    def test_transition_merge_and_gap(self):
        view = fixture('transition')
        self.assertEqual((view['validFrom'], view['validThrough']), (20261216, 20270515))
        trips = {t['start']: view['services'][t['service']] for p in view['patterns'] for t in p['trips']}
        self.assertEqual(max(trips['07:00:00']), 20270101)  # The old file's last weekday.
        self.assertEqual(min(trips['07:05:00']), 20270104)  # 3 January 2027 is a Sunday.
        weekdays = sorted(trips['07:00:00'] + trips['07:05:00'])
        expected = [int((datetime.date(2026, 12, 16) + datetime.timedelta(d)).strftime('%Y%m%d')) for d in range(151)]
        self.assertEqual(weekdays, [d for d in expected if day(d).weekday() < 5])
        with self.assertRaisesRegex(CompileError, r'no schedule for 20270103 to 20270104 .*\(gap\)'):
            build('bus', [fixtures.transition('20270105')], '20261230')
        view, _ = build('bus', [fixtures.transition()[1:]], '20270104')  # Without the old file, after the change.
        self.assertEqual(view['validFrom'], 20270103)
        with self.assertRaisesRegex(CompileError, 'starts 20270103, after today'):
            build('bus', [fixtures.transition()[1:]], '20261230')

    def test_subway_transition_keeps_each_archive_shapes(self):
        feeds = []
        for start, end, shape in (('20261012', '20270102', '01R'), ('20270103', '20270515', '02R')):
            b = fixtures.Builder(start, end)
            b.service('Saturday', '0000010')
            b.service('Sunday', '0000001')
            fixtures.l_line(b, 'Sunday', 'Saturday')
            files = b.files()
            for name in ('trips.txt', 'stop_times.txt', 'shapes.txt'):  # The new file renames and moves its shapes.
                files[name] = files[name].replace('01R', shape)
            if shape == '02R':
                files['shapes.txt'] = files['shapes.txt'].replace('40.7', '40.6')
            feeds.append(files)
        view, info = build('subway', [feeds], '20261230')
        self.assertEqual((view['validFrom'], view['validThrough']), (20261216, 20270515))
        # Old and new trips share their patterns, and each pattern draws its commonest shape, one per direction.
        self.assertEqual(len(view['shapes']), 2)
        self.assertTrue(all(p['shape'] is not None for p in view['patterns']))
        days = [d for p in view['patterns'] for t in p['trips'] for d in view['services'][t['service']]]
        self.assertTrue(min(days) <= 20270102 < 20270103 <= max(days))

    def test_fixtures_are_current(self):
        for name in fixtures.SYNTHETIC:
            raw, _ = ctt_slice.synthetic(name)
            self.assertEqual(ctt_compile.deflate(raw), (FIXTURES / f'{name}.ctt.z').read_bytes(), name)
            self.assertEqual(json.loads((FIXTURES / f'{name}.expected.json').read_text()),
                             json.loads(json.dumps(ctt_slice.expected(ctt.read(raw)))), name)

    def test_corrupt_fixtures_are_rejected(self):
        names = sorted(p.name[:-6] for p in FIXTURES.glob('corrupt-*.ctt.z'))
        self.assertEqual(names, ['corrupt-magic', 'corrupt-stop-index', 'corrupt-truncated', 'corrupt-unsorted-trips',
                                 'corrupt-version'])
        for name in names:
            with self.assertRaises(ValueError, msg=name):
                fixture(name)
            self.assertIn('rejected', json.loads((FIXTURES / f'{name}.expected.json').read_text()))

    def patched(self, edit):
        """l-sunday with edit(raw, table, view) applied; table maps a FourCC to its offset."""
        raw, _ = ctt_slice.synthetic('l-sunday')
        table = {struct.unpack_from('<4s', raw, 64 + 16 * i)[0].decode(): struct.unpack_from('<I', raw, 64 + 16 * i + 4)[0]
                 for i in range(struct.unpack_from('<I', raw, 32)[0])}
        raw = bytearray(raw)
        edit(raw, table, ctt.read(bytes(raw)))
        return bytes(raw)

    def test_every_trip_belongs_to_one_pattern_in_order(self):
        def shorten_last(raw, table, view):  # The last trip is in no pattern.
            at = table['PATT'] + 32 * (len(view['patterns']) - 1)
            struct.pack_into('<I', raw, at + 16, struct.unpack_from('<I', raw, at + 16)[0] - 1)
        def gap(raw, table, view):  # The second pattern starts one trip late, leaving a trip between the two.
            at = table['PATT'] + 32
            first, count = struct.unpack_from('<II', raw, at + 12)
            struct.pack_into('<II', raw, at + 12, first + 1, count - 1)
        def overlap(raw, table, view):  # The second pattern reuses the first pattern's trips.
            struct.pack_into('<I', raw, table['PATT'] + 32 + 12, struct.unpack_from('<I', raw, table['PATT'] + 12)[0])
        for edit in (shorten_last, gap, overlap):
            with self.assertRaisesRegex(ValueError, "pattern trips don't cover TRIP in order", msg=edit.__name__):
                ctt.read(self.patched(edit))

    def test_trip_starts_are_bounded(self):
        def last_trip(view):
            return max(t['index'] for t in view['patterns'][0]['trips'])
        def start(value, which):
            def edit(raw, table, view):
                trip = view['patterns'][0]['trips'][0]['index'] if which == 'first' else last_trip(view)
                struct.pack_into('<i', raw, table['TRIP'] + 16 * trip, value)
            return edit
        for value, which in ((-1, 'first'), (ctt.LATEST_START + 1, 'last'), (2 ** 31 - 1, 'last')):
            with self.assertRaisesRegex(ValueError, 'trip start out of range', msg=str(value)):
                ctt.read(self.patched(start(value, which)))
        view = ctt.read(self.patched(start(ctt.LATEST_START, 'last')))  # The limit itself is allowed.
        self.assertEqual(view['patterns'][0]['trips'][-1]['start'], '72:00:00')

    def test_every_expected_json_matches_its_part(self):
        for path in sorted(FIXTURES.glob('*.ctt.z')):
            name = path.name[:-6]
            if name.startswith('corrupt-'):
                continue
            want = json.loads((FIXTURES / f'{name}.expected.json').read_text())
            got = json.loads(json.dumps(ctt_slice.expected(fixture(name), name not in ctt_slice.REAL)))
            self.assertEqual(want, got, name)


class ValidationTests(unittest.TestCase):
    def line(self):
        b = bus(stops=('300001', '300002', '300003'))
        b.route('B46', 'B46')
        b.service('Weekday', '1111100')
        return b

    def test_validation_failures(self):
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300009'], 3600, [0, 60])
        with self.assertRaisesRegex(CompileError, 'unknown stop 300009'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B47', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], 3600, [0, 60])
        with self.assertRaisesRegex(CompileError, 'unknown route B47'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002', '300003'], 3600, [0, 120, 60])
        with self.assertRaisesRegex(CompileError, 'goes back in time at stop 300003'):
            build('bus', [[b.files()]])
        b = self.line()
        b.stop('300004', 'NEWARK', 40.73, -74.17 - 0.2)
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300004'], 3600, [0, 60])
        with self.assertRaisesRegex(CompileError, 'stop 300004 .* outside New York'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], 3600, [0, 65536])
        with self.assertRaisesRegex(CompileError, 'runs 65536 s .* over 65535'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], 3600, [0, 65535])
        build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], ctt_compile.LATEST_START + 1, [0, 60])
        with self.assertRaisesRegex(CompileError, 'starts at 72:00:01, after 72:00:00'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], ctt_compile.LATEST_START, [0, 60])
        build('bus', [[b.files()]])
        self.assertEqual(ctt_compile.LATEST_START, ctt.LATEST_START)
        b = self.line()
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], 3600, [0, 60])
        b.run('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', ['300001', '300002'], 3700, [0, 60])
        with self.assertRaisesRegex(CompileError, 'trip T1 is in trips.txt twice'):
            build('bus', [[b.files()]])
        b = self.line()
        b.run('T1', 'B46', 'Holiday', 0, 'KINGS PLAZA', ['300001', '300002'], 3600, [0, 60])
        with self.assertRaisesRegex(CompileError, 'unknown service Holiday'):
            build('bus', [[b.files()]])
        files = self.line().files()
        del files['stop_times.txt']
        with self.assertRaisesRegex(CompileError, 'stop_times.txt is missing'):
            build('bus', [[files]])
        files = self.line().files()
        files['stops.txt'] = files['stops.txt'].replace('stop_lat', 'latitude')
        with self.assertRaisesRegex(CompileError, 'stops.txt lacks stop_lat'):
            build('bus', [[files]])

    def test_blank_times_are_interpolated_and_flagged(self):
        b = self.line()
        b.trip('T1', 'B46', 'Weekday', 0, 'KINGS PLAZA', [('300001', 3600, 3600), ('300002', None, None), ('300003', 3800, 3800)])
        view, _ = build('bus', [[b.files()]])
        self.assertEqual(view['patterns'][0]['flags'], [0, 4, 0])
        self.assertEqual(view['patterns'][0]['trips'][0]['times'][1], ['01:01:40', '01:01:40'])

    def test_stop_conflict_report(self):
        feeds = []
        for name, lat, trips in (('gtfs_b', 40.650, 3), ('gtfs_q', 40.650 + 140 / 110540, 1)):
            b = fixtures.Builder('20261012', '20270102')
            b.stop('300001', 'SHARED', lat, -73.93)
            b.stop(f'30000{len(feeds) + 2}', 'OWN', 40.66, -73.93)
            b.route('B46', 'B46')
            b.service('Weekday', '1111100')
            for i in range(trips):
                b.run(f'{name}-{i}', 'B46', 'Weekday', 0, 'X', ['300001', f'30000{len(feeds) + 2}'], 3600 + 60 * i, [0, 60])
            feeds.append([ctt_compile.Feed(name, b.files())])
        raw, info = ctt_compile.compile_part('bus', feeds, day('20261217'), compiled='2026-12-17T23:00:00Z')
        view = ctt.read(raw)
        self.assertEqual([(c['stop'], c['kept'], c['other']) for c in info['conflicts']], [('300001', 'gtfs_b', 'gtfs_q')])
        self.assertAlmostEqual(info['conflicts'][0]['metres'], 140, delta=1)
        shared = next(s for s in view['stops'] if s['id'] == '300001')
        self.assertEqual(shared['lat'], 40650000)
        self.assertEqual(view['meta']['conflicts'], info['conflicts'])

    def test_express_excluded(self):
        b = bus(stops=('300001', '300002'))
        b.service('Weekday', '1111100')
        for rid, short in (('BM1', 'BM1'), ('QM2', 'QM2'), ('SIM1', 'SIM1'), ('X27', 'X27'), ('B46', 'B46'), ('B46+', 'B46-SBS'),
                           ('BXM4', 'BxM4')):
            b.route(rid, short)
            b.run(f'T-{rid}', rid, 'Weekday', 0, 'X', ['300001', '300002'], 3600, [0, 60])
        view, info = build('bus', [[b.files()]])
        self.assertEqual([r['name'] for r in view['routes']], ['B46', 'B46-SBS'])
        self.assertEqual(info['counts']['expressTripsDropped'], 5)

    def test_slice_option_keeps_named_routes(self):
        b = bus(stops=('300001', '300002'))
        b.service('Weekday', '1111100')
        for rid in ('B44', 'B46'):
            b.route(rid, rid)
            b.run(f'T-{rid}', rid, 'Weekday', 0, 'X', ['300001', '300002'], 3600, [0, 60])
        view, _ = build('bus', [[b.files()]], routes={'B46'})
        self.assertEqual([r['name'] for r in view['routes']], ['B46'])


class PublishTests(unittest.TestCase):
    def test_manifest_written_last_and_digest(self):
        parts = [ctt_slice.synthetic('l-sunday'), ctt_slice.synthetic('restricted-loop')]
        with tempfile.TemporaryDirectory() as folder:
            order = []

            def writer(path, data):
                order.append(path.name)
                path.write_bytes(data)
            manifest = ctt_compile.publish(folder, parts, '2026-12-17T22:40:11Z', writer)
            self.assertEqual(order[-1], 'manifest.json')
            self.assertEqual(order[-2], 'report.json')
            self.assertEqual(json.loads((pathlib.Path(folder) / 'manifest.json').read_text()), manifest)
            self.assertRegex(manifest['generation'], r'^20261217T2240Z-[0-9a-f]{8}$')
            self.assertEqual(manifest['schema'], 1)
            for entry, (raw, info) in zip(manifest['parts'], parts):
                data = (pathlib.Path(folder) / entry['path']).read_bytes()
                self.assertEqual(entry['path'], f"parts/{entry['sha256']}.ctt.z")
                self.assertEqual(hashlib.sha256(data).hexdigest(), entry['sha256'])
                self.assertEqual(entry['bytes'], len(data))
                self.assertEqual(entry['rawBytes'], len(raw))
                self.assertEqual(ctt.inflate(data), raw)
                self.assertEqual((entry['part'], entry['format'], entry['compression']), (info['part'], 1, 'deflate-raw'))
                self.assertEqual(entry['validThrough'], info['validThrough'])
                self.assertEqual(entry['sources'][0]['sha256'], info['sources'][0]['sha256'])

    def test_verify_accepts_a_good_output_and_names_what_is_wrong(self):
        parts = [ctt_slice.synthetic('l-sunday'), ctt_slice.synthetic('restricted-loop')]
        with tempfile.TemporaryDirectory() as folder:
            manifest = ctt_compile.publish(folder, parts, '2026-12-17T22:40:11Z')
            self.assertEqual(ctt.verify(folder, 20261217), manifest)
            with self.assertRaisesRegex(ValueError, 'subway: does not cover 20270516'):
                ctt.verify(folder, 20270516)
            path = pathlib.Path(folder) / manifest['parts'][1]['path']
            data = bytearray(path.read_bytes())
            data[10] ^= 1
            path.write_bytes(bytes(data))
            with self.assertRaisesRegex(ValueError, 'bus: SHA-256 differs'):
                ctt.verify(folder, 20261217)

    def test_unchanged_part_is_reused_byte_for_byte(self):
        with tempfile.TemporaryDirectory() as folder:
            cache, first, second = (pathlib.Path(folder) / n for n in ('cache', 'one', 'two'))
            cache.mkdir()
            today = day('20261217')
            groups = lambda files: [[ctt_compile.Feed('test', files)]]
            subway, loop = fixtures.l_sunday(), fixtures.restricted_loop()
            made = [ctt_compile.compile_part('subway', groups(subway), today, compiled='2026-12-17T09:30:00Z'),
                    ctt_compile.compile_part('bus', groups(loop), today, compiled='2026-12-17T09:30:00Z')]
            old = ctt_compile.publish(first, made, '2026-12-17T09:30:00Z')
            ctt_compile.remember(cache, old)
            self.assertIsNone(ctt_compile.reusable('subway', groups(fixtures.l_supplement()), today, first, cache))
            kept = ctt_compile.reusable('bus', groups(loop), today, first, cache)
            self.assertEqual(kept.entry, old['parts'][1])
            fresh = ctt_compile.compile_part('subway', groups(fixtures.l_supplement()), today, compiled='2026-12-17T21:30:00Z')
            new = ctt_compile.publish(second, [fresh, kept], '2026-12-17T21:30:00Z')
            self.assertEqual(new['parts'][1], old['parts'][1])
            self.assertEqual((second / old['parts'][1]['path']).read_bytes(), (first / old['parts'][1]['path']).read_bytes())
            self.assertNotEqual(new['parts'][0]['sha256'], old['parts'][0]['sha256'])
            self.assertTrue(json.loads((second / 'report.json').read_text())['bus']['reused'])
            self.assertIsNone(ctt_compile.reusable('bus', groups(loop), day('20270103'), first, cache))  # Expired.
            (cache / 'compiled.json').write_text(json.dumps({old['parts'][1]['sha256']: 'older-compiler'}))
            self.assertIsNone(ctt_compile.reusable('bus', groups(loop), today, first, cache))

    def test_failed_compile_writes_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            cache, out = pathlib.Path(folder) / 'cache', pathlib.Path(folder) / 'out'
            cache.mkdir()
            self.assertEqual(ctt_compile.main(['--cache', str(cache), '--out', str(out), '--parts', 'bus', '--offline']), 1)
            self.assertFalse(out.exists())


class RealSliceTests(unittest.TestCase):
    """Worked examples on the committed
    slices of the 17 December 2026 feeds."""

    @classmethod
    def setUpClass(cls):
        cls.subway, cls.regular, cls.bus = (fixture(f'nyc-20261217-{n}') for n in ('subway', 'subway-regular', 'bus'))

    def l_trips(self, view, date):
        return [(p, t) for p in patterns(view, 'L') for t in p['trips'] if active(view, t, date)]

    def test_slice_is_small(self):
        # The spec's 150 KB cap predates TKEY: 9,334 random 8-byte keys add 61 KB that deflate can't shrink.
        self.assertLessEqual((FIXTURES / 'nyc-20261217-subway.ctt.z').stat().st_size, 160 * 1024)
        self.assertLessEqual((FIXTURES / 'nyc-20261217-bus.ctt.z').stat().st_size, 250 * 1024)
        for view, feeds in ((self.subway, ['gtfs_supplemented']), (self.regular, ['gtfs_subway']),
                            (self.bus, ctt_compile.FEEDS['bus'])):
            self.assertEqual([s['feed'] for s in view['meta']['sources']], feeds)
            for source in view['meta']['sources']:
                self.assertRegex(source['sha256'], '^[0-9a-f]{64}$')
                self.assertTrue(source['lastModified'])
        self.assertEqual(self.subway['meta']['sources'][0]['lastModified'], 'Thu, 17 Dec 2026 22:32:53 GMT')
        self.assertEqual(sorted(r['name'] for r in self.subway['routes']), sorted(ctt_slice.SLICE_SUBWAY))
        self.assertEqual(sorted(r['name'] for r in self.bus['routes']), sorted(ctt_slice.SLICE_BUS))

    def test_e1_regular_bedford_at_one_thirty_five_waits_nineteen_minutes(self):
        self.assertEqual(ctt.departures(self.regular, 'L08', 'L', 0, 20261220, '00:30:00', '02:00:00'),
                         ['00:36:00', '00:48:00', '01:00:00', '01:14:00', '01:34:00', '01:54:00'])
        self.assertEqual(ctt.departures(self.regular, 'L08', 'L', 0, 20261219, '24:00:00')[-1], '24:24:00')

    def test_e3c_supplemented_bedford_at_one_thirty_five_boards_at_one_forty_five_thirty(self):
        after = ctt.departures(self.subway, 'L08', 'L', 0, 20261220, '01:35:00', '02:00:00')
        self.assertEqual(after, ['01:45:30', '01:57:30'])
        self.assertIn('01:21:30', ctt.departures(self.subway, 'L08', 'L', 0, 20261220, '01:20:00', '01:35:00'))
        for p in patterns(self.subway, 'L'):
            if p['direction'] == 0 and 'L08' in p['stops'] and 'L03' in p['stops']:
                i, j = p['stops'].index('L08'), p['stops'].index('L03')
                self.assertEqual(p['stops'][i:j + 1], ['L08', 'L06', 'L05', 'L03'])

    def test_e3_l_trip_counts_on_sunday_twentieth(self):
        regular, supplemented = self.l_trips(self.regular, 20261220), self.l_trips(self.subway, 20261220)
        self.assertEqual(len(regular), 446)
        self.assertEqual(len(supplemented), 318)
        heads = {}
        for p, t in supplemented:
            heads[t['headsign']] = heads.get(t['headsign'], 0) + 1
        self.assertEqual(heads, {'8 Av': 158, 'Broadway Junction': 139, 'Canarsie-Rockaway Pkwy': 21})
        self.assertTrue(all(p['stops'][-1] == 'L22' for p, t in supplemented if t['headsign'] == 'Broadway Junction'))
        blank = [t for _, t in supplemented if t['flags'] & ctt_compile.APPROXIMATE]
        self.assertEqual(len(blank), 284)

    def test_planned_through(self):
        # Section 3.4.1's rule: the last added day on a non-base service. The file's last such day is
        # 24 December (L0S9, L1S9); 25 December is added only to the base Sunday services.
        self.assertEqual(self.subway['plannedThrough'], 20261224)
        self.assertEqual(self.regular['plannedThrough'], 0)
        self.assertEqual(self.bus['plannedThrough'], 0)
        self.assertEqual((self.bus['validFrom'], self.bus['validThrough']), (20261217, 20270102))
        self.assertEqual((self.subway['validFrom'], self.subway['validThrough']), (20261217, 20270515))

    def test_e4_b46_variants_share_utica_and_the_next_three_stops(self):
        run = ['307026', '307027', '308799', '306479']
        heads = set()
        for p in patterns(self.bus, 'B46'):
            s = p['stops']
            if any(s[i:i + 4] == run for i in range(len(s))):
                heads.update(t['headsign'] for t in p['trips'])
        self.assertTrue(any('AVENUE H' in h for h in heads), heads)
        self.assertTrue(any('FILLMORE' in h for h in heads), heads)
        self.assertTrue(any('KINGS PLAZA' in h for h in heads), heads)
        utica = next(s for s in self.bus['stops'] if s['id'] == '307026')
        self.assertEqual(utica['flags'], 3)
        self.assertTrue(all(t['flags'] & ctt_compile.APPROXIMATE for p in self.bus['patterns'] for t in p['trips']))

    def test_subway_keys_and_shapes(self):
        self.assertEqual(self.subway['meta']['counts'].get('keysFromFullTripId', 0), 0)
        shaped = [p for p in self.subway['patterns'] if p['shape'] is not None]
        self.assertGreater(len(shaped), 0)
        for p in shaped:
            self.assertEqual(p['shapePoints'], sorted(p['shapePoints']))
        bedford = [d for d in self.subway['entrances'] if d['stop'] == 'L08']
        self.assertGreaterEqual(len(bedford), 3)


if __name__ == '__main__':
    unittest.main()
