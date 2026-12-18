#!/usr/bin/env python3
"""Writes the timetable test fixtures to Tests/Fixtures/Timetable: <name>.ctt.z plus <name>.expected.json.

  python3 -I Tools/Timetable/slice.py [--cache <dir>] [--out <dir>]

Synthetic fixtures (fixtures.py) and the corrupt-* parts are always rebuilt. The real nyc-20261217-*
slices need --cache: a folder holding the MTA archives of 17 December 2026 (gtfs_supplemented.zip,
gtfs_subway.zip and the six bus archives, each with its <feed>.json from compile.py) plus
entrances.json and stations.json. Their source SHA-256 values are recorded in each part's META.
"""
import argparse, json, pathlib, struct, sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import compile as ctt_compile  # noqa: E402
import ctt  # noqa: E402
import fixtures  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / 'Tests' / 'Fixtures' / 'Timetable'
COMPILED = '2026-12-17T23:00:00Z'  # Fixed, so a rebuild gives the same bytes.
SLICE_SUBWAY = ['L', 'G', 'J', 'M', 'Z', '3', '4', 'A', 'C']
SLICE_BUS = ['B46', 'B46-SBS', 'B44', 'B44-SBS', 'B62', 'Q59']
REAL = {  # name -> (part, feeds, routes)
    'nyc-20261217-subway': ('subway', ['gtfs_supplemented'], SLICE_SUBWAY),
    'nyc-20261217-subway-regular': ('subway', ['gtfs_subway'], SLICE_SUBWAY),
    'nyc-20261217-bus': ('bus', ctt_compile.FEEDS['bus'], SLICE_BUS),
}


def synthetic(name):
    """(raw bytes, info) for one synthetic fixture."""
    kind, groups, today, entrances, stations = fixtures.SYNTHETIC[name]
    feeds = [[ctt_compile.Feed(f'synthetic-{name}', files) for files in group] for group in groups()]
    return ctt_compile.compile_part(kind, feeds, ctt_compile.day(today), entrances=entrances, stations=stations,
                                    compiled=COMPILED)


def real(name, cache):
    kind, names, routes = REAL[name]
    load = lambda n: json.loads((cache / f'{n}.json').read_text())
    groups = ctt_compile.cached_feeds(cache, names)
    entrances, stations = (load('entrances'), load('stations')) if kind == 'subway' else (None, None)
    today = ctt_compile.day('20261217')  # Starting today, not two weeks back, keeps the subway slice under 150 KB.
    return ctt_compile.compile_part(kind, groups, today, first=today, routes=set(routes),
                                    entrances=entrances, stations=stations, compiled=COMPILED)


def corrupt(raw):
    """Damaged copies of a good part, for lane B's reader. name -> (bytes, reason)."""
    view = ctt.read(raw)
    table = {struct.unpack_from('<4s', raw, 64 + 16 * i)[0].decode(): struct.unpack_from('<III', raw, 64 + 16 * i + 4)
             for i in range(struct.unpack_from('<I', raw, 32)[0])}
    out = {'corrupt-truncated': (raw[:len(raw) // 2], 'a section ends past the end of the file'),
           'corrupt-magic': (b'CTT0' + raw[4:], 'magic is not CTT1'),
           'corrupt-version': (raw[:4] + struct.pack('<H', 2) + raw[6:], 'format version 2')}
    stops = len(view['stops'])
    offset = table['PSTP'][0]
    out['corrupt-stop-index'] = (raw[:offset] + struct.pack('<I', stops) + raw[offset + 4:],
                                 f'PSTP[0] = {stops}, one past the last stop')
    pattern = next(i for i, p in enumerate(view['patterns']) if len(p['trips']) >= 2)
    first = view['patterns'][pattern]['trips'][0]['index']
    at = table['TRIP'][0] + 16 * first
    a, b = raw[at:at + 4], raw[at + 16:at + 20]
    out['corrupt-unsorted-trips'] = (raw[:at] + b + raw[at + 4:at + 16] + a + raw[at + 20:],
                                     f'pattern {pattern}: its first two trips are out of start order')
    return out


def expected(view, every_time=True):
    """The decoded view. Real slices list each trip's times for the first and last trip of a pattern only,
    which keeps the file near 1 MB; every trip still has its start, service, flags and key."""
    def trip(t, keep):
        out = {'trip': t['index'], **{k: v for k, v in t.items() if k not in ('index', 'times')}}
        return {**out, 'times': t['times']} if keep else out
    view = dict(view)
    view['patterns'] = [{**p, 'trips': [trip(t, every_time or i in (0, len(p['trips']) - 1)) for i, t in enumerate(p['trips'])]}
                        for p in view['patterns']]
    return view


def save(out, name, raw, view=None, reason=None):
    (out / f'{name}.ctt.z').write_bytes(ctt_compile.deflate(raw))
    body = {'rejected': reason} if reason else expected(view, name not in REAL)
    (out / f'{name}.expected.json').write_text(json.dumps(body, indent=None, separators=(',', ':'), ensure_ascii=False) + '\n')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--cache', type=pathlib.Path)
    parser.add_argument('--out', type=pathlib.Path, default=OUT)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    for name in fixtures.SYNTHETIC:
        raw, _ = synthetic(name)
        save(args.out, name, raw, ctt.read(raw))
        if name == 'l-sunday':
            for bad, (data, reason) in corrupt(raw).items():
                save(args.out, bad, data, reason=reason)
    for name in REAL if args.cache else ():
        raw, info = real(name, args.cache)
        save(args.out, name, raw, ctt.read(raw))
        print(name, len(ctt_compile.deflate(raw)), 'bytes', info['counts']['trips'], 'trips')
    for path in sorted(args.out.glob('*.ctt.z')):
        print(path.name, path.stat().st_size)


if __name__ == '__main__':
    main()
