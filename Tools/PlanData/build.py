#!/usr/bin/env python3
"""Build Coast's bundled Plan data from free public sources. Standard library only.

  python3 Tools/PlanData/build.py <cache-dir> Coast/PlanData

Writes PlanStreets.json and PlanElevation.json. The cache directory keeps the raw downloads. Delete it to
refresh. Transit comes from
Tools/Timetable; build 19's PlanSubway and PlanBus files are made by Tools/Relay/legacy_schedule.py.
"""
import base64, collections, json, math, pathlib, struct, sys, urllib.parse, urllib.request, zlib

NYC = 'https://data.cityofnewyork.us/resource/'
BIKES = NYC + 'mzxg-pwib.geojson?$limit=60000'
RATINGS = NYC + '6yyb-pb25.json?' + urllib.parse.urlencode({
    '$select': 'oftcode,systemrating,inspection', '$where': "inspection>'2023-01-01' AND systemrating>0",
    '$limit': 600000})
POOR = NYC + '6yyb-pb25.json?' + urllib.parse.urlencode({
    '$select': 'oftcode,systemrating,inspection,the_geom',
    '$where': "inspection>'2023-01-01' AND systemrating>0 AND systemrating<4", '$limit': 100000})
# Busy roads: truck routes (the arterial network), streets posted 30 to 45 mph, and Vision Zero priority corridors.
BUSY = {name: NYC + f'{dataset}.geojson?' + urllib.parse.urlencode({**query, '$limit': limit}) for name, dataset, query, limit in (
    ('trucks', 'jjja-shxy', {}, 60000),
    ('fast', '5mad-ntua', {'$where': "postvz_sl in('30','35','40','45')"}, 60000),
    ('corridors', '36nr-7fbp', {}, 1000))}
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


def count(cache, name, url):
    """The row count the source reports for the same query, so a capped download can't pass as complete."""
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
    where = {'$where': query['$where'][0]} if '$where' in query else {}
    base = url.split('.geojson')[0] + '.json?'
    return int(json.loads(fetch(cache, name + '-count.json', base + urllib.parse.urlencode({'$select': 'count(*)', **where})))[0]['count'])


def busy(cache):
    lines = []
    for name, url in BUSY.items():
        features = json.loads(fetch(cache, name + '.geojson', url))['features']
        expected = count(cache, name, url)
        if len(features) != expected:
            raise ValueError(f'{name}: {len(features)} of {expected} rows')
        found = [line for f in features if f['geometry']
                 for line in (f['geometry']['coordinates'] if f['geometry']['type'] == 'MultiLineString' else [f['geometry']['coordinates']])
                 if len(line) > 1]
        if not found:
            raise ValueError(f'{name}: no lines')
        lines += found
    return lines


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
    groups['busy'] = busy(cache)
    print({k: len(v) for k, v in groups.items()})
    return {k: [encode(simplify(line)) for line in join(v)] for k, v in sorted(groups.items())}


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
    wanted = set(sys.argv[3:])  # Optional names, such as PlanStreets
    for name, build in (('PlanStreets', streets), ('PlanElevation', elevation)):
        if wanted and name not in wanted:
            continue
        text = json.dumps(build(cache), separators=(',', ':'), ensure_ascii=False)
        (target / f'{name}.json').write_text(text)
        print(name, len(text) // 1024, 'KB')
