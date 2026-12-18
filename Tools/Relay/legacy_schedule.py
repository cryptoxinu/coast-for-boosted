#!/usr/bin/env python3
"""Builds build 19's averaged schedule files for the Cloudflare relay's legacy v1/schedule path. Standard
library only. LEGACY: the app stopped reading these in build 20, which ships its own timetable
(Tools/Timetable). Delete this script, public/schedule and the worker's schedule route once build 20
has shipped and build 19 is no longer in use.

  python3 -I -B Tools/Relay/legacy_schedule.py <cache-dir> Tools/Relay/public/schedule

The cache keeps the MTA archives and the station list. The code moved here unchanged from
Tools/PlanData/build.py.
"""
import collections, csv, datetime, io, json, pathlib, statistics, sys, urllib.request, zipfile

STATIONS = 'https://data.ny.gov/resource/39hk-dx4f.json?$limit=2000'


def fetch(cache, name, url):
    path = cache / name
    if not path.exists():
        with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': 'plan-data'}), timeout=600) as r:
            path.write_bytes(r.read())
    return path.read_bytes()


def minutes(text):
    h, m, s = text.split(':')
    return int(h) * 60 + int(m) + int(s) / 60


def typical_days(cal, exceptions):
    """Services on an ordinary Wednesday, Saturday and Sunday inside the timetable's dates."""
    first, last = max(c['start_date'] for c in cal if c['sunday'] == '1'), max(c['end_date'] for c in cal)
    first = max(first, datetime.date.today().strftime('%Y%m%d'))
    special = collections.Counter(x['date'] for x in exceptions)
    result = {}
    for kind, weekday, column in (('W', 2, 'wednesday'), ('A', 5, 'saturday'), ('U', 6, 'sunday')):
        day = datetime.datetime.strptime(first, '%Y%m%d').date()
        days = [day + datetime.timedelta(d) for d in range(28)]
        days = [d for d in days if d.weekday() == weekday and d.strftime('%Y%m%d') <= last]
        days.sort(key=lambda d: special[d.strftime('%Y%m%d')])
        if not days:
            continue
        date = days[0].strftime('%Y%m%d')
        active = {c['service_id'] for c in cal if c[column] == '1' and c['start_date'] <= date <= c['end_date']}
        for x in exceptions:
            if x['date'] == date:
                (active.add if x['exception_type'] == '1' else active.discard)(x['service_id'])
        result[kind] = active
    return result, last


EXPRESS = ('BM', 'BXM', 'QM', 'SIM', 'X')  # The MTA bars personal electric vehicles from express buses.


def network(cache, feeds, bus):
    stops, patterns, links, through, holidays = {}, collections.defaultdict(list), {}, [], {}
    names = {}
    for feed in feeds:
        url = f'https://rrgtfsfeeds.s3.amazonaws.com/{feed}.zip'
        archive = zipfile.ZipFile(io.BytesIO(fetch(cache, feed + '.zip', url)))
        read = lambda name: csv.DictReader(io.TextIOWrapper(archive.open(name), 'utf-8-sig'))
        here = {s['stop_id']: s for s in read('stops.txt')}
        parent = lambda i: here[i].get('parent_station') or i
        exceptions = list(read('calendar_dates.txt'))
        cal = list(read('calendar.txt'))
        days, last = typical_days(cal, exceptions)
        through.append(last)
        if not bus:
            kinds = {c['service_id']: 'W' if c['monday'] == '1' else 'A' if c['saturday'] == '1' else 'U' for c in cal}
            holidays = {x['date']: kinds.get(x['service_id'], 'U') for x in exceptions if x['exception_type'] == '1'}
        for r in read('routes.txt'):
            names[r['route_id']] = r['route_short_name'] or r['route_id']
        trips = {t['trip_id']: t for t in read('trips.txt')
                 if any(t['service_id'] in s for s in days.values())
                 and not (bus and names[t['route_id']].upper().startswith(EXPRESS))}
        times = collections.defaultdict(list)
        for r in read('stop_times.txt'):
            if r['trip_id'] in trips:
                times[r['trip_id']].append((int(r['stop_sequence']), parent(r['stop_id']), minutes(r['departure_time'])))
        for trip, rows in times.items():
            rows.sort()
            t = trips[trip]
            seen = []
            for _, s, m in rows:  # A loop back to the first stop would confuse the router.
                if s not in [x for x, _ in seen]:
                    seen.append((s, m))
            for kind, services in days.items():
                if t['service_id'] in services and len(seen) > 1:
                    patterns[(t['route_id'], tuple(s for s, _ in seen))].append((kind, [m for _, m in seen], t['trip_headsign']))
        for key in {s for _, seq in patterns for s in seq} - stops.keys():
            if key in here:
                stops[key] = here[key]
        if not bus:
            for x in read('transfers.txt'):
                a, b = parent(x['from_stop_id']), parent(x['to_stop_id'])
                if a != b:
                    links[(a, b)] = round(int(x['min_transfer_time'] or 180) / 60, 1)
    ada = {} if bus else {s['gtfs_stop_id']: int(s['ada']) for s in json.loads(fetch(cache, 'stations.json', STATIONS))}
    kept = {k: v for k, v in patterns.items() if len(v) >= (4 if bus else 1)}
    ids = sorted({s for _, seq in kept for s in seq})
    index = {s: i for i, s in enumerate(ids)}
    out = []
    for (route, seq), runs in sorted(kept.items()):
        offsets = [round(statistics.median(r[1][i] - r[1][0] for r in runs), 1) for i in range(len(seq))]
        counts = {}
        for kind, clock, _ in runs:
            counts.setdefault(kind, [0] * 30)[min(29, int(clock[0] // 60))] += 1
        out.append({'r': names[route] if bus else route, 'h': collections.Counter(r[2] for r in runs).most_common(1)[0][0],
                    's': [index[s] for s in seq], 'm': offsets, 'n': counts})
    print(len(ids), 'stops', len(out), 'patterns', 'through', min(through))
    return {'through': min(through), 'holidays': holidays,
            'stations': [[s, stops[s]['stop_name'], round(float(stops[s]['stop_lat']), 5),
                          round(float(stops[s]['stop_lon']), 5), 1 if bus else ada.get(s, 0)] for s in ids],
            'patterns': out, 'transfers': [[index[a], index[b], m] for (a, b), m in sorted(links.items())
                                           if a in index and b in index]}


def subway(cache):
    return network(cache, ['gtfs_subway'], bus=False)


def buses(cache):
    return network(cache, ['gtfs_m', 'gtfs_b', 'gtfs_bx', 'gtfs_q', 'gtfs_si', 'gtfs_busco'], bus=True)


if __name__ == '__main__':
    cache, target = map(pathlib.Path, sys.argv[1:3])
    cache.mkdir(parents=True, exist_ok=True)
    target.mkdir(parents=True, exist_ok=True)
    for name, build in (('PlanSubway', subway), ('PlanBus', buses)):
        text = json.dumps(build(cache), separators=(',', ':'), ensure_ascii=False)
        (target / f'{name}.json').write_text(text)
        print(name, len(text) // 1024, 'KB')
