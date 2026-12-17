#!/usr/bin/env python3
"""Build Coast's bundled Plan data from free public sources. Standard library only.

  python3 Tools/PlanData/build.py <cache-dir> Coast/PlanData

The cache directory keeps the raw downloads (about 110 MB). Delete it to refresh. Rerun when the MTA
publishes a new schedule: the transit files carry the last day they cover, and the app stops
using them after that day. The app credits each source under the Plan map's bicycle button.
"""
import base64, collections, csv, datetime, io, json, math, pathlib, statistics, struct, sys, urllib.parse, urllib.request, zipfile, zlib

NYC = 'https://data.cityofnewyork.us/resource/'
BIKES = NYC + 'mzxg-pwib.geojson?$limit=60000'
RATINGS = NYC + '6yyb-pb25.json?' + urllib.parse.urlencode({
    '$select': 'oftcode,systemrating,inspection', '$where': "inspection>'2023-01-01' AND systemrating>0",
    '$limit': 600000})
POOR = NYC + '6yyb-pb25.json?' + urllib.parse.urlencode({
    '$select': 'oftcode,systemrating,inspection,the_geom',
    '$where': "inspection>'2023-01-01' AND systemrating>0 AND systemrating<4", '$limit': 100000})
STATIONS = 'https://data.ny.gov/resource/39hk-dx4f.json?$limit=2000'
WEST, SOUTH, EAST, NORTH, COLUMNS, ROWS = -74.26, 40.49, -73.69, 40.92, 570, 430  # Square cells, or the server widens the box.
ELEVATION = ('https://elevation.nationalmap.gov/arcgis/rest/services/3DEPElevation/ImageServer/exportImage?'
             f'bbox={WEST},{SOUTH},{EAST},{NORTH}&bboxSR=4326&imageSR=4326&size={COLUMNS},{ROWS}'
             '&format=tiff&pixelType=F32&interpolation=RSP_BilinearInterpolation&f=image')


def fetch(cache, name, url):
    path = cache / name
    if not path.exists():
        with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': 'plan-data'}), timeout=600) as r:
            path.write_bytes(r.read())
    return path.read_bytes()


def encode(points):
    """Google polyline algorithm, five decimals."""
    out, last = [], (0, 0)
    for lon, lat in points:
        now = (round(lat * 1e5), round(lon * 1e5))
        for a, b in zip(now, last):
            v = (a - b) << 1
            v = ~v if v < 0 else v
            while v >= 32:
                out.append(chr((32 | (v & 31)) + 63))
                v >>= 5
            out.append(chr(v + 63))
        last = now
    return ''.join(out)


def simplify(points, metres=4):
    if len(points) < 3:
        return points
    kx, ky = 111320 * math.cos(math.radians(points[0][1])), 110540
    (ax, ay), (bx, by) = points[0], points[-1]
    dx, dy = (bx - ax) * kx, (by - ay) * ky
    length = dx * dx + dy * dy
    worst, index = 0, 0
    for i, (x, y) in enumerate(points[1:-1], 1):
        px, py = (x - ax) * kx, (y - ay) * ky
        t = max(0, min(1, (px * dx + py * dy) / length)) if length else 0
        d = math.hypot(px - t * dx, py - t * dy)
        if d > worst:
            worst, index = d, i
    if worst <= metres:
        return [points[0], points[-1]]
    return simplify(points[:index + 1], metres)[:-1] + simplify(points[index:], metres)


def join(lines):
    """Chain segments that share an endpoint so each needs one header and fewer points."""
    key = lambda p: (round(p[0], 5), round(p[1], 5))
    ends = collections.defaultdict(set)
    for i, line in enumerate(lines):
        ends[key(line[0])].add(i)
        ends[key(line[-1])].add(i)
    used, result = set(), []

    def extend(chain):
        while True:
            options = [i for i in sorted(ends[key(chain[-1])]) if i not in used]
            if not options:
                return chain
            used.add(options[0])
            line = lines[options[0]]
            chain += line[1:] if key(line[0]) == key(chain[-1]) else line[::-1][1:]

    for i, line in enumerate(lines):
        if i not in used:
            used.add(i)
            result.append(extend(extend(list(line))[::-1]))
    return result


PROTECTED = {'Protected'}
PAINTED = {'Conventional', 'Conventional Buffered', 'Curbside', 'Curbside Buffered'}
SHARED = {'Shared', 'Signed Route', 'Wide Parking Lane', 'Link'}
ROUGH = {'Unpaved', 'Boardwalk', 'Sidewalk', 'Ped Plaza'}


def lane_class(p):
    """A two-way line takes the worse direction, so the map never overstates protection."""
    kinds = {p.get('ft_facilit'), p.get('tf_facilit')} - {None}
    if kinds & ROUGH:
        return 'avoid'
    if kinds and kinds <= PROTECTED:
        return 'greenway' if p.get('grnwy') else 'protected'
    if kinds and kinds <= PROTECTED | PAINTED:
        return 'painted'
    return 'shared'


def streets(cache):
    groups, bikes = collections.defaultdict(list), json.loads(fetch(cache, 'bike.geojson', BIKES))['features']
    for f in bikes:
        if f['properties']['status'] == 'Current' and f['geometry']:
            for line in f['geometry']['coordinates']:
                if len(line) > 1:
                    groups[lane_class(f['properties'])].append(line)
    latest = {}
    for row in json.loads(fetch(cache, 'ratings.json', RATINGS)):
        latest[row['oftcode']] = max(latest.get(row['oftcode'], ''), row['inspection'])
    seen = set()
    for row in json.loads(fetch(cache, 'poor.json', POOR)):
        code = row['oftcode']
        if row.get('the_geom') and row['inspection'] == latest.get(code) and code not in seen:
            seen.add(code)
            groups['poor'] += [l for l in row['the_geom']['coordinates'] if len(l) > 1]
    print({k: len(v) for k, v in groups.items()})
    return {k: [encode(simplify(line)) for line in join(v)] for k, v in sorted(groups.items())}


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


def elevation(cache):
    """One byte per cell: metres + 10, or 255 for water and missing data."""
    data = fetch(cache, 'dem.tif', ELEVATION)
    count = struct.unpack_from('<H', data, struct.unpack_from('<I', data, 4)[0])[0]
    tags, base = {}, struct.unpack_from('<I', data, 4)[0] + 2
    for i in range(count):
        tag, kind, n, value = struct.unpack_from('<HHII', data, base + 12 * i)
        if kind == 3 and n == 1:
            value &= 0xFFFF
        tags[tag] = (kind, n, value)
    assert tags[256][2] == COLUMNS and tags[257][2] == ROWS and tags[259][2] == 1, 'unexpected TIFF layout'
    tiled = 322 in tags
    offsets_tag = tags[324 if tiled else 273]
    n = offsets_tag[1]
    offsets = [offsets_tag[2]] if n == 1 else list(struct.unpack_from(f'<{n}I', data, offsets_tag[2]))
    scale = struct.unpack_from('<2d', data, tags[33550][2])
    corner = struct.unpack_from('<6d', data, tags[33922][2])[3:5]
    assert max(abs(scale[0] - (EAST - WEST) / COLUMNS), abs(scale[1] - (NORTH - SOUTH) / ROWS)) < 1e-6 and \
        max(abs(corner[0] - WEST), abs(corner[1] - NORTH)) < 1e-3, 'elevation grid is not the box requested'
    grid = [[0.0] * COLUMNS for _ in range(ROWS)]
    if tiled:
        tw, th = tags[322][2], tags[323][2]
        across = math.ceil(COLUMNS / tw)
        for t, o in enumerate(offsets):
            cells = struct.unpack_from(f'<{tw * th}f', data, o)
            for y in range(th):
                for x in range(tw):
                    gy, gx = t // across * th + y, t % across * tw + x
                    if gy < ROWS and gx < COLUMNS:
                        grid[gy][gx] = cells[y * tw + x]
    else:
        per = tags[278][2]
        for s, o in enumerate(offsets):
            for y in range(min(per, ROWS - s * per)):
                grid[s * per + y] = list(struct.unpack_from(f'<{COLUMNS}f', data, o + y * COLUMNS * 4))
    cell = lambda v: 255 if not -5 < v < 240 or abs(v) < 0.05 else round(v) + 10
    raw = bytes(cell(v) for row in grid for v in row)
    print('elevation', min(v for r in grid for v in r if v > -100), max(map(max, grid)), raw.count(255), 'water cells')
    deflate = zlib.compressobj(9, zlib.DEFLATED, -15)
    return {'west': WEST, 'south': SOUTH, 'east': EAST, 'north': NORTH, 'columns': COLUMNS, 'rows': ROWS,
            'deflate': base64.b64encode(deflate.compress(raw) + deflate.flush()).decode()}


if __name__ == '__main__':
    cache, target = map(pathlib.Path, sys.argv[1:3])
    cache.mkdir(parents=True, exist_ok=True)
    wanted = set(sys.argv[3:])  # Optional names, such as PlanBus
    for name, build in (('PlanStreets', streets), ('PlanSubway', subway), ('PlanBus', buses), ('PlanElevation', elevation)):
        if wanted and name not in wanted:
            continue
        text = json.dumps(build(cache), separators=(',', ':'), ensure_ascii=False)
        (target / f'{name}.json').write_text(text)
        print(name, len(text) // 1024, 'KB')
