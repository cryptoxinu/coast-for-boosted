#!/usr/bin/env python3
"""Compile MTA GTFS schedules into Coast's CTT1 timetable parts. Standard library only, and it runs on
macOS's own /usr/bin/python3 (3.9).

  python3 -I Tools/Timetable/compile.py --cache <dir> --out <dir> --parts subway,bus
          [--first YYYYMMDD] [--today YYYYMMDD] [--slice routes.json] [--offline]
          [--previous <published dir>] [--bundle Coast/PlanData/Timetable]

The cache keeps each feed's current archive and, during an MTA schedule change, the previous one.
The output gets parts/<sha256>.ctt.z, report.json and, written last, manifest.json. The reader in
ctt.py verifies the format. Any validation failure stops
the compile with a message, and nothing is written.
"""
import argparse, collections, csv, datetime, hashlib, io, json, math, pathlib, re, struct, sys, urllib.request, zipfile, zlib

MTA = 'https://rrgtfsfeeds.s3.amazonaws.com/'
FEEDS = {'subway': ['gtfs_supplemented'], 'bus': ['gtfs_m', 'gtfs_b', 'gtfs_bx', 'gtfs_q', 'gtfs_si', 'gtfs_busco']}
PART_ID, MODE = {'subway': 1, 'bus': 2}, {'subway': 0, 'bus': 3}
ENTRANCES = 'https://data.ny.gov/resource/i9wp-a4ja.json?$limit=5000'
ENTRANCE_COUNT = 'https://data.ny.gov/resource/i9wp-a4ja.json?$select=count(*)'
STATIONS = 'https://data.ny.gov/resource/39hk-dx4f.json?$limit=2000'
WEST, SOUTH, EAST, NORTH = -74.26, 40.49, -73.69, 40.92  # Tools/PlanData/build.py
EXPRESS = ('BM', 'BXM', 'QM', 'SIM', 'X')  # The MTA bars personal electric vehicles from express buses.
BASE_SERVICE = re.compile(r'(Weekday|Saturday|Sunday)(_C\d+)?$')
SUBWAY_KEY = re.compile(r'\d{6}_[A-Z0-9]+\.{1,2}[NS]')  # 000650_L..N, 036000_GS.N: what GTFS-rt sends
NONE = 0xFFFFFFFF
MAX_DAYS, MAX_OFFSET, HISTORY_DAYS = 1000, 65535, 14
LATEST_START = 3 * 86400  # The latest first departure the app's reader accepts (Timetable.latestStart).
SELF_TRANSFER, BUS_WALK, STREET, WALK_SPEED, CONFLICT = 180, 150, 1.3, 1.34, 25
NO_PICKUP, NO_DROP_OFF, INTERPOLATED = 1, 2, 4
AMBIGUOUS, APPROXIMATE = 1, 2
ACCESSIBLE, BUS = 1, 2
ENTRANCE_KIND = (('stair', 0), ('elevator', 1), ('escalator', 2), ('ramp', 3), ('easement', 3))
FORMAT = 1
COMPILER = hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest()[:16]  # Reuse a part only from this code.
Reused = collections.namedtuple('Reused', 'entry data')


class CompileError(Exception):
    pass


def need(condition, message):
    if not condition:
        raise CompileError(message)


def day(value):
    """yyyymmdd (str or int) to a date."""
    text = str(value).strip()
    try:
        return datetime.date(int(text[:4]), int(text[4:6]), int(text[6:8]))
    except ValueError:
        raise CompileError(f'bad date {value!r}') from None


def number(date):
    return int(date.strftime('%Y%m%d'))


def seconds(text):
    """'25:34:00' to 92040. Times past 24:00 are kept as published."""
    h, m, s = text.strip().split(':')
    return int(h) * 3600 + int(m) * 60 + int(s)


def clock(value):
    return f'{value // 3600:02d}:{value // 60 % 60:02d}:{value % 60:02d}'


def fnv1a64(text):
    h = 0xcbf29ce484222325
    for b in text.encode():
        h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


def metres(a, b):
    """Straight-line distance between (lat, lon) pairs, as build.py's simplify measures it."""
    kx = 111320 * math.cos(math.radians((a[0] + b[0]) / 2))
    return math.hypot((a[1] - b[1]) * kx, (a[0] - b[0]) * 110540)


def encode(points):
    """Google polyline, five decimals, from (lat, lon) pairs."""
    out, last = [], (0, 0)
    for lat, lon in points:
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


class Feed:
    """One GTFS archive: a .zip, a folder of .txt files, or a dict of file name to text (tests)."""

    def __init__(self, name, source, url='', last_modified=''):
        self.name, self.url, self.last_modified = name, url, last_modified
        if isinstance(source, dict):
            self.files = {k: v.encode() if isinstance(v, str) else v for k, v in source.items()}
            digest = hashlib.sha256()
            for k in sorted(self.files):
                digest.update(k.encode() + b'\0' + self.files[k] + b'\0')
            self.sha256, self.zip = digest.hexdigest(), None
        else:
            path = pathlib.Path(source)
            if path.is_dir():
                self.files = {p.name: p.read_bytes() for p in path.glob('*.txt')}
                self.sha256, self.zip = Feed(name, self.files).sha256, None
            else:
                self.sha256 = hashlib.sha256(path.read_bytes()).hexdigest()
                self.zip, self.files = zipfile.ZipFile(path), None
        self.version = (self.first('feed_info.txt') or {}).get('feed_version', '')

    def has(self, file):
        return file in (self.zip.namelist() if self.zip else self.files)

    def open(self, file):
        raw = self.zip.open(file) if self.zip else io.BytesIO(self.files[file])
        return io.TextIOWrapper(raw, 'utf-8-sig', newline='')

    def rows(self, file, columns, optional=()):
        """(column index, row iterator). Fails on a missing file or required column."""
        need(self.has(file), f'{self.name}: {file} is missing')
        reader = csv.reader(self.open(file))
        header = [h.strip() for h in next(reader, [])]
        missing = [c for c in columns if c not in header]
        need(not missing, f'{self.name}: {file} lacks {", ".join(missing)}')
        index = {c: header.index(c) for c in list(columns) + [c for c in optional if c in header]}
        return index, (r for r in reader if r)

    def first(self, file):
        if not self.has(file):
            return None
        return next(csv.DictReader(self.open(file)), None)

    def source(self):
        return {'feed': self.name, 'url': self.url, 'lastModified': self.last_modified,
                'sha256': self.sha256, 'feedVersion': self.version}


# ---------------------------------------------------------------- calendar

def calendar(feed):
    """service id to (weekday flags, start, end), the dated exceptions, and the feed's own dates."""
    weekly, dated = {}, collections.defaultdict(dict)
    names = ('monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday')
    if feed.has('calendar.txt'):
        c, rows = feed.rows('calendar.txt', ('service_id',) + names + ('start_date', 'end_date'))
        for r in rows:
            sid = r[c['service_id']]
            need(sid not in weekly, f'{feed.name}: service {sid} is in calendar.txt twice')
            weekly[sid] = ([r[c[n]].strip() == '1' for n in names], day(r[c['start_date']]), day(r[c['end_date']]))
    if feed.has('calendar_dates.txt'):
        c, rows = feed.rows('calendar_dates.txt', ('service_id', 'date', 'exception_type'))
        for r in rows:
            sid, date, kind = r[c['service_id']], day(r[c['date']]), r[c['exception_type']].strip()
            need(kind in ('1', '2'), f'{feed.name}: exception_type {kind!r} for {sid}')
            need(date not in dated[sid], f'{feed.name}: {sid} on {number(date)} is in calendar_dates.txt twice')
            dated[sid][date] = kind == '1'
    need(weekly or dated, f'{feed.name}: calendar.txt and calendar_dates.txt are both missing or empty')
    info = feed.first('feed_info.txt') or {}
    if info.get('feed_start_date') and info.get('feed_end_date'):
        span = (day(info['feed_start_date']), day(info['feed_end_date']))
    else:
        dates = [d for _, a, b in weekly.values() for d in (a, b)] + [d for x in dated.values() for d in x]
        span = (min(dates), max(dates))
    need(span[0] <= span[1], f'{feed.name}: feed ends before it starts')
    return weekly, dated, span


def bitsets(weekly, dated, first, lo, hi):
    """Each service's active days in [lo, hi] as an int, bit 0 = first."""
    out = {}
    for sid in set(weekly) | set(dated):
        bits = 0
        if sid in weekly:
            days, start, end = weekly[sid]
            d = max(start, lo)
            while d <= min(end, hi):
                if days[d.weekday()]:
                    bits |= 1 << (d - first).days
                d += datetime.timedelta(1)
        for d, on in dated.get(sid, {}).items():
            if lo <= d <= hi:
                bit = 1 << (d - first).days
                bits = bits | bit if on else bits & ~bit
        out[sid] = bits
    return out


def planned_through(dated):
    """The last day of dated planned work: an added day on a service that isn't a base service."""
    days = [d for sid, x in dated.items() if not BASE_SERVICE.match(sid) for d, on in x.items() if on]
    return number(max(days)) if days else 0


def coverage(group, today):
    """Which archive covers which days. group = [previous, current], previous optional.

    When a previous archive still covers today and the current one starts later, both are used: old
    trips before the new start and new trips from it. A day covered by neither fails the compile."""
    previous, current = (group[0], group[1]) if len(group) == 2 else (None, group[0])
    cal = calendar(current)
    span = cal[2]
    if previous and span[0] > today:
        old = calendar(previous)
        if old[2][0] <= today <= old[2][1]:
            gap = old[2][1] + datetime.timedelta(1)
            need(gap >= span[0], f'{current.name}: no schedule for {number(gap)} to '
                 f'{number(span[0] - datetime.timedelta(1))} between the old and new archives (gap)')
            return [(previous, old, old[2][0], span[0] - datetime.timedelta(1)), (current, cal, span[0], span[1])], \
                (old[2][0], span[1])
    return [(current, cal, span[0], span[1])], span


# ---------------------------------------------------------------- reading one feed

class Part:
    """Everything one part collects from its feeds before it is packed."""

    def __init__(self, kind, first, last):
        self.kind, self.first, self.last = kind, first, last
        self.routes = {}  # name -> colour
        self.stops = {}  # id -> {feed: [trips, name, lat, lon]}
        self.patterns = collections.defaultdict(dict)  # (route, dir, stops, flags) -> trip identity -> [bits, shapes]
        self.transfers = {}
        self.shapes = {}  # (feed, shape id) -> points
        self.sources, self.conflicts = [], []
        self.counts = collections.Counter()

    def add(self, source, route, direction, headsign, shape, calls, bits, key):
        """calls = [(stop, flags, arrival, departure)] in order. source = (feed name, archive SHA-256), so the
        shapes of an old and a new archive of one feed never mix during a schedule change."""
        start = calls[0][3]
        need(0 <= start <= LATEST_START, f'{source[0]}: a trip of {route} starts at {clock(start)}, after '
             f'{clock(LATEST_START)}' if start > 0 else f'{source[0]}: a trip of {route} starts before its service day')
        profile = []
        for stop, flags, arr, dep in calls:
            profile += [max(0, arr - start), dep - start]
        if calls[0][2] < start:
            self.counts['originArrivalClamped'] += 1
        need(max(profile) <= MAX_OFFSET, f'{source[0]}: a trip of {route} at {clock(start)} runs '
             f'{max(profile)} s from its first departure, over {MAX_OFFSET}')
        pattern = (route, direction, tuple(c[0] for c in calls), tuple(c[1] for c in calls))
        trips = self.patterns[pattern]
        identity = (start, tuple(profile), headsign, key)
        if identity in trips:
            trips[identity][0] |= bits
        else:
            trips[identity] = [bits, collections.Counter()]
        trips[identity][1][(source, shape)] += 1
        self.counts['sourceTrips'] += 1
        self.counts['sourceCalls'] += len(calls)


def read_feed(part, feed, cal, lo, hi, routes_wanted):
    """Validates one archive and adds its trips active in [lo, hi] to the part."""
    kind, name = part.kind, feed.name
    source = (name, feed.sha256)
    first, last = part.first, part.last
    lo, hi = max(lo, first), min(hi, last)
    services = bitsets(cal[0], cal[1], first, lo, hi) if lo <= hi else {}

    c, rows = feed.rows('stops.txt', ('stop_id', 'stop_name', 'stop_lat', 'stop_lon'), ('parent_station', 'location_type'))
    stops = {}
    for r in rows:
        sid = r[c['stop_id']].strip()
        need(sid not in stops, f'{name}: stop {sid} is in stops.txt twice')
        parent = r[c['parent_station']].strip() if 'parent_station' in c else ''
        try:
            lat, lon = float(r[c['stop_lat']] or 'nan'), float(r[c['stop_lon']] or 'nan')
        except ValueError:
            raise CompileError(f'{name}: stop {sid} has a bad coordinate') from None
        stops[sid] = (r[c['stop_name']].strip(), lat, lon, parent)
    for sid, (_, _, _, parent) in stops.items():
        need(not parent or parent in stops, f'{name}: stop {sid} has unknown parent_station {parent}')
    point = (lambda sid: stops[sid][3] or sid) if kind == 'subway' else (lambda sid: sid)

    c, rows = feed.rows('routes.txt', ('route_id',), ('route_short_name', 'route_color'))
    routes = {}
    for r in rows:
        rid = r[c['route_id']].strip()
        need(rid not in routes, f'{name}: route {rid} is in routes.txt twice')
        short = r[c['route_short_name']].strip() if 'route_short_name' in c else ''
        colour = r[c['route_color']].strip() if 'route_color' in c else ''
        need(not colour or re.fullmatch(r'[0-9A-Fa-f]{6}', colour), f'{name}: route {rid} has colour {colour!r}')
        routes[rid] = (rid if kind == 'subway' else short or rid, int(colour, 16) if colour else NONE)

    c, rows = feed.rows('trips.txt', ('route_id', 'service_id', 'trip_id'), ('trip_headsign', 'direction_id', 'shape_id'))
    trips, every = {}, set()
    for r in rows:
        tid, rid, sid = r[c['trip_id']].strip(), r[c['route_id']].strip(), r[c['service_id']].strip()
        need(tid not in every, f'{name}: trip {tid} is in trips.txt twice')
        every.add(tid)
        need(rid in routes, f'{name}: trip {tid} has unknown route {rid}')
        need(sid in cal[0] or sid in cal[1], f'{name}: trip {tid} has unknown service {sid}')
        route = routes[rid][0]
        if kind == 'bus' and route.upper().startswith(EXPRESS):
            part.counts['expressTripsDropped'] += 1
            continue
        if routes_wanted is not None and route not in routes_wanted:
            continue
        bits = services.get(sid, 0)
        if not bits:
            continue
        direction = r[c['direction_id']].strip() if 'direction_id' in c else ''
        need(direction in ('', '0', '1'), f'{name}: trip {tid} has direction_id {direction!r}')
        key = tid
        if kind == 'subway':
            found = SUBWAY_KEY.search(tid)
            if found:
                key = found.group(0)
            else:
                part.counts['keysFromFullTripId'] += 1
        trips[tid] = (route, int(direction or 0), (r[c['trip_headsign']] if 'trip_headsign' in c else '').strip(),
                      (r[c['shape_id']] if 'shape_id' in c else '').strip() if kind == 'subway' else '', bits, key)
        part.routes.setdefault(route, routes[rid][1])

    c, rows = feed.rows('stop_times.txt', ('trip_id', 'arrival_time', 'departure_time', 'stop_id', 'stop_sequence'),
                        ('pickup_type', 'drop_off_type'))
    ti, ai, di, si, qi = c['trip_id'], c['arrival_time'], c['departure_time'], c['stop_id'], c['stop_sequence']
    pi, oi = c.get('pickup_type'), c.get('drop_off_type')
    done, block, current, used = set(), [], None, collections.Counter()

    def finish(tid, block):
        if tid not in trips:
            return
        route, direction, headsign, shape, bits, key = trips[tid]
        block.sort()
        calls, blanks = [], []
        for i, (seq, stop, arr, dep, pickup, drop) in enumerate(block):
            need(i == 0 or seq > block[i - 1][0], f'{name}: trip {tid} repeats stop_sequence {seq}')
            if arr is None and dep is None:
                blanks.append(i)
            arr, dep = arr if arr is not None else dep, dep if dep is not None else arr
            flags = (NO_PICKUP if pickup == '1' else 0) | (NO_DROP_OFF if drop == '1' else 0)
            calls.append([point(stop), flags, arr, dep])
        if len(calls) < 2:
            part.counts['tripsWithOneCall'] += 1
            return
        need(calls[0][3] is not None and calls[-1][2] is not None, f'{name}: trip {tid} has no time at its first or last stop')
        for i in blanks:  # Linear by position between the timed neighbours.
            a = max(j for j in range(i) if calls[j][3] is not None)
            b = min(j for j in range(i + 1, len(calls)) if calls[j][2] is not None)
            calls[i][2] = calls[i][3] = calls[a][3] + (calls[b][2] - calls[a][3]) * (i - a) // (b - a)
            calls[i][1] |= INTERPOLATED
        for i, (stop, _, arr, dep) in enumerate(calls):
            need(arr <= dep and (i == 0 or calls[i - 1][3] <= arr), f'{name}: trip {tid} goes back in time at stop {stop}')
            used[stop] += 1
        part.add(source, route, direction, headsign, shape, [tuple(x) for x in calls], bits, key)

    for r in rows:
        tid = r[ti]
        if tid != current:
            if current is not None:
                finish(current, block)
                done.add(current)
            need(tid not in done, f'{name}: stop_times for trip {tid} are not together')
            need(tid in every, f'{name}: stop_times names unknown trip {tid}')
            current, block = tid, []
        stop = r[si].strip()
        need(stop in stops, f'{name}: trip {tid} calls at unknown stop {stop}')
        if tid in trips:
            try:
                arr = seconds(r[ai]) if r[ai].strip() else None
                dep = seconds(r[di]) if r[di].strip() else None
                seq = int(r[qi])
            except ValueError:
                raise CompileError(f'{name}: trip {tid} has a bad time or stop_sequence') from None
            block.append((seq, stop, arr, dep, r[pi].strip() if pi is not None else '', r[oi].strip() if oi is not None else ''))
    if current is not None:
        finish(current, block)

    for sid, calls in used.items():
        stop_name, lat, lon, _ = stops[sid]
        need(SOUTH <= lat <= NORTH and WEST <= lon <= EAST, f'{name}: stop {sid} at {lat}, {lon} is outside New York')
        part.stops.setdefault(sid, {})[name] = [calls, stop_name, lat, lon]

    if kind == 'subway' and feed.has('transfers.txt'):
        c, rows = feed.rows('transfers.txt', ('from_stop_id', 'to_stop_id'), ('min_transfer_time',))
        for r in rows:
            a, b = r[c['from_stop_id']].strip(), r[c['to_stop_id']].strip()
            need(a in stops and b in stops, f'{name}: transfer {a} to {b} names an unknown stop')
            wait = r[c['min_transfer_time']].strip() if 'min_transfer_time' in c else ''
            pair = (point(a), point(b))
            part.transfers[pair] = max(part.transfers.get(pair, 0), int(wait) if wait else SELF_TRANSFER)

    if kind == 'subway':
        wanted = {s for trips_ in part.patterns.values() for t in trips_.values() for (f, s) in t[1] if f == source and s}
        if wanted:
            c, rows = feed.rows('shapes.txt', ('shape_id', 'shape_pt_sequence', 'shape_pt_lat', 'shape_pt_lon'))
            points = collections.defaultdict(list)
            for r in rows:
                sid = r[c['shape_id']].strip()
                if sid in wanted:
                    points[sid].append((int(r[c['shape_pt_sequence']]), float(r[c['shape_pt_lat']]), float(r[c['shape_pt_lon']])))
            for sid in wanted:
                need(sid in points, f'{name}: shape {sid} is missing from shapes.txt')
                part.shapes[(source, sid)] = [(lat, lon) for _, lat, lon in sorted(points[sid])]
    part.sources.append(feed.source())


# ---------------------------------------------------------------- packing

class Strings:
    def __init__(self):
        self.index, self.data, self.offsets = {'': 0}, bytearray(), [0, 0]

    def __call__(self, text):
        if text not in self.index:
            self.index[text] = len(self.offsets) - 1
            self.data += text.encode()
            self.offsets.append(len(self.data))
        return self.index[text]


def fifo(trips):
    """Split one pattern's trips so no trip overtakes another that runs on a shared day (D8).

    trips: [(start, profile, headsign, key, bits, approximate)], sorted by start. Greedy: each trip joins
    the first group it doesn't overtake or get overtaken in."""
    span = max(t[1][-1] for t in trips)
    groups = []
    for t in trips:
        times = [t[0] + v for v in t[1]]
        for group in groups:
            clash = False
            for u in reversed(group):
                if u[0] + span < t[0]:
                    break
                if u[4] & t[4] and any(u[0] + v > w for v, w in zip(u[1], times)):
                    clash = True
                    break
            if not clash:
                group.append(t)
                break
        else:
            groups.append([t])
    return groups


def shape_index(shape, points):
    """Each pattern stop's nearest shape point, never moving backwards along the shape."""
    out, at = [], 0
    for p in points:
        best, where = None, at
        for i in range(at, len(shape)):
            d = metres(p, shape[i])
            if best is None or d < best:
                best, where = d, i
        out.append(where)
        at = where
    return out


def entrance_kind(text):
    lower = text.lower()
    for prefix, kind in ENTRANCE_KIND:
        if lower.startswith(prefix):
            return kind
    return 4


def pack(part, valid, planned, entrances, stations, compiled):
    """The CTT1 bytes for one part, plus its counts."""
    kind, first, last = part.kind, part.first, part.last
    day_count = (last - first).days + 1
    strings = Strings()

    # Stops: one id is one stop. A bus id in several feeds keeps the most-used coordinate (D12).
    stops = {}
    for sid, seen in part.stops.items():
        ranked = sorted(seen.items(), key=lambda x: (-x[1][0], x[0]))
        _, (_, stop_name, lat, lon) = ranked[0]
        for other, (_, _, la, lo) in ranked[1:]:
            d = metres((lat, lon), (la, lo))
            if d > CONFLICT:
                part.conflicts.append({'stop': sid, 'metres': round(d), 'kept': ranked[0][0], 'other': other})
        stops[sid] = (stop_name, lat, lon)
    ids = sorted(stops)
    index = {s: i for i, s in enumerate(ids)}

    # Transfers: GTFS rows at station level for the subway, short walks between poles for buses.
    links = {}
    if kind == 'subway':
        for (a, b), wait in part.transfers.items():
            if a in index and b in index:
                links[(index[a], index[b])] = (wait, 0)
    else:
        grid = collections.defaultdict(list)
        for i, s in enumerate(ids):
            grid[(int(stops[s][1] / 0.002), int(stops[s][2] / 0.002))].append(i)
        for (gy, gx), members in grid.items():
            near = [j for dy in (-1, 0, 1) for dx in (-1, 0, 1) for j in grid.get((gy + dy, gx + dx), ())]
            for i in members:
                for j in near:
                    if i != j:
                        d = metres(stops[ids[i]][1:], stops[ids[j]][1:])
                        if d <= BUS_WALK:
                            links[(i, j)] = (round(d * STREET / WALK_SPEED), 1)
    links = sorted(links.items())
    need(all(w <= 0xFFFF for _, (w, _) in links), 'a transfer is longer than 65,535 s')
    first_xfer, at = [], 0
    for i in range(len(ids)):
        while at < len(links) and links[at][0][0] < i:
            at += 1
        first_xfer.append(at)

    access = {}
    if kind == 'subway':
        for row in stations or []:
            access[row.get('gtfs_stop_id', '')] = str(row.get('ada', '')) == '1'
    stop_bytes = b''.join(struct.pack('<IIiiHHI', strings(s), strings(stops[s][0]), round(stops[s][1] * 1e6),
                                      round(stops[s][2] * 1e6), BUS | ACCESSIBLE if kind == 'bus' else
                                      ACCESSIBLE if access.get(s) else 0, 0, first_xfer[i]) for i, s in enumerate(ids))

    doors = []
    for row in entrances or []:
        for sid in str(row.get('gtfs_stop_id', '')).split(';'):
            sid = sid.strip()
            if sid in index:
                doors.append((index[sid], round(float(row['entrance_latitude']) * 1e6), round(float(row['entrance_longitude']) * 1e6),
                              entrance_kind(row.get('entrance_type', '')), int(row.get('entry_allowed') == 'YES'),
                              int(row.get('exit_allowed') == 'YES')))
    doors.sort()

    route_names = sorted(part.routes)
    route_index = {r: i for i, r in enumerate(route_names)}
    route_bytes = b''.join(struct.pack('<IIB3x', strings(r), part.routes[r], MODE[kind]) for r in route_names)

    # Shapes, deduplicated by their points.
    shape_ids, shape_list = {}, []

    def shape_of(key):
        points = tuple(part.shapes[key])
        if points not in shape_ids:
            shape_ids[points] = len(shape_list)
            shape_list.append(points)
        return shape_ids[points]

    services, service_list = {}, []
    profiles, prfv = {}, []
    patt, pstp, pflg, pshp, trip_bytes, keys, key_days = [], [], [], [], [], [], collections.defaultdict(list)
    splits = 0
    nearest = {}
    for pattern in sorted(part.patterns):
        route, direction, pstops, pflags = pattern
        merged = part.patterns[pattern]
        rows = sorted((start, profile, headsign, key, v[0], all(not s for _, s in v[1]))
                      for (start, profile, headsign, key), v in merged.items())
        groups = fifo(rows)
        splits += len(groups) - 1
        shapes_used = collections.Counter()
        for v in merged.values():
            for (feed, s), n in v[1].items():
                if s:
                    shapes_used[(feed, s)] += n
        shape = NONE
        if shapes_used:
            best = min(shapes_used, key=lambda k: (-shapes_used[k], k))
            shape = shape_of(best)
            cache = (shape, pstops)
            if cache not in nearest:
                nearest[cache] = shape_index(shape_list[shape], [stops[s][1:] for s in pstops])
        for group in groups:
            headsigns = collections.Counter(t[2] for t in group)
            common = min(headsigns, key=lambda h: (-headsigns[h], h))
            patt.append(struct.pack('<IBBHIIIII4x', route_index[route], direction, 0, len(pstops), len(pstp),
                                    len(trip_bytes), len(group), shape, strings(common)))
            pstp += [index[s] for s in pstops]
            pflg += list(pflags)
            pshp += nearest[(shape, pstops)] if shape != NONE else [NONE] * len(pstops)
            for start, profile, headsign, key, bits, approximate in group:
                if bits not in services:
                    services[bits] = len(service_list)
                    service_list.append(bits)
                if profile not in profiles:
                    profiles[profile] = len(prfv)
                    prfv += profile
                key_days[key].append((len(trip_bytes), bits))
                trip_bytes.append([start, profiles[profile], strings(headsign), services[bits],
                                   APPROXIMATE if approximate else 0])
                keys.append(fnv1a64(key))
    need(len(service_list) <= 0xFFFF, 'more than 65,535 distinct calendars')
    ambiguous = 0
    for found in key_days.values():
        for i, (a, bits_a) in enumerate(found):
            for b, bits_b in found[i + 1:]:
                if bits_a & bits_b:
                    for t in (a, b):
                        if not trip_bytes[t][4] & AMBIGUOUS:
                            trip_bytes[t][4] |= AMBIGUOUS
                            ambiguous += 1
    row_bytes = (day_count + 7) // 8
    row_bytes += -row_bytes % 4
    serv = b''.join(b.to_bytes(row_bytes, 'little') for b in service_list)

    shap = bytearray()
    shpo = [0]
    for points in shape_list:
        shap += encode(points).encode()
        shpo.append(len(shap))

    counts = {'stops': len(ids), 'routes': len(route_names), 'services': len(service_list), 'patterns': len(patt),
              'patternStops': len(pstp), 'trips': len(trip_bytes), 'profiles': len(profiles), 'profileValues': len(prfv),
              'transfers': len(links), 'entrances': len(doors), 'shapes': len(shape_list),
              'shapePoints': sum(len(s) for s in shape_list), 'fifoSplits': splits, 'ambiguousTrips': ambiguous,
              'stopConflicts': len(part.conflicts), **dict(sorted(part.counts.items()))}
    meta = json.dumps({'sources': part.sources, 'compiled': compiled, 'counts': counts, 'conflicts': part.conflicts},
                      separators=(',', ':'), sort_keys=True).encode()

    sections = [
        ('STRS', bytes(strings.data), len(strings.data)),
        ('STRO', struct.pack(f'<{len(strings.offsets)}I', *strings.offsets), len(strings.offsets) - 1),
        ('STOP', stop_bytes, len(ids)),
        ('ENTR', b''.join(struct.pack('<IiiBBBx', *d) for d in doors), len(doors)),
        ('SERV', serv, len(service_list)),
        ('ROUT', route_bytes, len(route_names)),
        ('PATT', b''.join(patt), len(patt)),
        ('PSTP', struct.pack(f'<{len(pstp)}I', *pstp), len(pstp)),
        ('PFLG', bytes(pflg), len(pflg)),
        ('TRIP', b''.join(struct.pack('<iIIHH', *t) for t in trip_bytes), len(trip_bytes)),
        ('TKEY', struct.pack(f'<{len(keys)}Q', *keys), len(keys)),
        ('PRFV', struct.pack(f'<{len(prfv)}H', *prfv), len(prfv)),
        ('XFER', b''.join(struct.pack('<IIHBx', a, b, w, k) for (a, b), (w, k) in links), len(links)),
    ]
    if kind == 'subway':
        sections += [('SHAP', bytes(shap), len(shap)), ('SHPO', struct.pack(f'<{len(shpo)}I', *shpo), len(shape_list)),
                     ('PSHP', struct.pack(f'<{len(pshp)}I', *pshp), len(pshp))]
    sections.append(('META', meta, len(meta)))
    return write(PART_ID[kind], number(first), day_count, valid, planned, sections), counts


def write(part_id, first, day_count, valid, planned, sections):
    """Header, section table, then each section at a 4-byte boundary."""
    offset = 64 + 16 * len(sections)
    table, body = [], bytearray()
    for fourcc, data, count in sections:
        table.append(struct.pack('<4sIII', fourcc.encode(), offset + len(body), len(data), count))
        body += data + b'\0' * (-len(data) % 4)
    header = struct.pack('<4sHHB3xiHHiiiI28x', b'CTT1', FORMAT, 0, part_id, first, day_count, 0, valid[0], valid[1],
                         planned, len(sections))
    return header + b''.join(table) + bytes(body)


def deflate(raw):
    """Raw DEFLATE, as build.py and PlanStreets.swift use."""
    z = zlib.compressobj(9, zlib.DEFLATED, -15)
    return z.compress(raw) + z.flush()


# ---------------------------------------------------------------- one part, end to end

def compile_part(kind, groups, today, first=None, routes=None, entrances=None, stations=None, compiled=None):
    """groups: one [previous?, current] list of Feeds per source feed. Returns (raw CTT1 bytes, info)."""
    plans = [coverage(g, today) for g in groups]
    valid_from = max(span[0] for _, span in plans)
    valid_through = min(span[1] for _, span in plans)
    need(valid_from <= today, f'{kind}: the schedule starts {number(valid_from)}, after today ({number(today)})')
    need(today <= valid_through, f'{kind}: the schedule ended {number(valid_through)}')
    start = first or max(valid_from, today - datetime.timedelta(HISTORY_DAYS))
    valid_from = max(valid_from, start)
    need((valid_through - start).days + 1 <= MAX_DAYS, f'{kind}: more than {MAX_DAYS} days')
    part = Part(kind, start, valid_through)
    planned = 0
    for segments, _ in plans:
        for feed, cal, lo, hi in segments:
            read_feed(part, feed, cal, lo, hi, routes)
            if kind == 'subway':
                planned = max(planned, planned_through({s: {d: on for d, on in x.items() if lo <= d <= hi}
                                                        for s, x in cal[1].items()}))
    need(part.patterns, f'{kind}: no trips')
    compiled = compiled or datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    raw, counts = pack(part, (number(valid_from), number(valid_through)), planned, entrances, stations, compiled)
    info = {'part': kind, 'validFrom': number(valid_from), 'validThrough': number(valid_through), 'plannedThrough': planned,
            'firstDay': number(start), 'counts': counts, 'conflicts': part.conflicts,
            'sources': [{k: s[k] for k in ('feed', 'lastModified', 'sha256')} for s in part.sources]}
    return raw, info


def reusable(kind, groups, today, folder, cache):
    """The published part to keep instead of recompiling: same sources, same compiler, still valid. A part
    recompiled from unchanged sources would differ only in META.compiled and cost the app a download."""
    folder, cache = pathlib.Path(folder), pathlib.Path(cache)
    try:
        previous = json.loads((folder / 'manifest.json').read_text())
        known = json.loads((cache / 'compiled.json').read_text())
    except (OSError, ValueError):
        return None
    entry = next((p for p in previous.get('parts', []) if p.get('part') == kind), None)
    if not entry or entry.get('format') != FORMAT or known.get(entry['sha256']) != COMPILER:
        return None
    if not entry['validFrom'] <= number(today) <= entry['validThrough']:
        return None
    used = [feed.sha256 for group in groups for feed, *_ in coverage(group, today)[0]]
    if [s['sha256'] for s in entry['sources']] != used:
        return None
    try:
        data = (folder / entry['path']).read_bytes()
    except OSError:
        return None
    return Reused(entry, data) if hashlib.sha256(data).hexdigest() == entry['sha256'] else None


def remember(cache, manifest, previous=None):
    """Records which compiler made each published part, for reusable(). Keeps the current and previous parts."""
    path = pathlib.Path(cache) / 'compiled.json'
    try:
        known = json.loads(path.read_text())
    except (OSError, ValueError):
        known = {}
    keep = {p['sha256'] for m in (manifest, previous or {}) for p in m.get('parts', [])}
    known = {sha: c for sha, c in known.items() if sha in keep}
    known.update({p['sha256']: known.get(p['sha256'], COMPILER) for p in manifest['parts']})
    path.write_text(json.dumps(known, indent=1, sort_keys=True))


def publish(out, parts, compiled, writer=None):
    """Writes parts/<sha>.ctt.z for each part, report.json, and manifest.json last. Returns the manifest.
    parts: (raw, info) pairs for new parts, or Reused(entry, data) for unchanged ones."""
    writer = writer or (lambda path, data: path.write_bytes(data))
    out = pathlib.Path(out)
    (out / 'parts').mkdir(parents=True, exist_ok=True)
    entries, report = [], {}
    for item in parts:
        if isinstance(item, Reused):
            writer(out / item.entry['path'], item.data)
            entries.append(item.entry)
            report[item.entry['part']] = {**item.entry, 'reused': True}
            continue
        raw, info = item
        data = deflate(raw)
        sha = hashlib.sha256(data).hexdigest()
        writer(out / 'parts' / f'{sha}.ctt.z', data)
        entries.append({'part': info['part'], 'format': FORMAT, 'path': f'parts/{sha}.ctt.z', 'sha256': sha,
                        'bytes': len(data), 'rawBytes': len(raw), 'compression': 'deflate-raw',
                        'validFrom': info['validFrom'], 'validThrough': info['validThrough'],
                        'plannedThrough': info['plannedThrough'], 'sources': info['sources']})
        report[info['part']] = {**info, 'bytes': len(data), 'rawBytes': len(raw), 'sha256': sha}
    stamp = datetime.datetime.strptime(compiled, '%Y-%m-%dT%H:%M:%SZ').strftime('%Y%m%dT%H%MZ')
    generation = f"{stamp}-{hashlib.sha256(''.join(e['sha256'] for e in entries).encode()).hexdigest()[:8]}"
    manifest = {'schema': 1, 'generation': generation, 'created': compiled, 'parts': entries}
    text = json.dumps(manifest, indent=1, sort_keys=True).encode()
    need(len(text) < 64 * 1024, 'manifest is over 64 KiB')
    writer(out / 'report.json', json.dumps(report, indent=1, sort_keys=True).encode())
    writer(out / 'manifest.json', text)
    return manifest


# ---------------------------------------------------------------- downloads

def http(url, headers=None):
    request = urllib.request.Request(url, headers={'User-Agent': 'coast-timetable', **(headers or {})})
    return urllib.request.urlopen(request, timeout=600)


def fetch_feed(cache, name, today):
    """Refreshes <name>.zip in the cache. When a new archive arrives and the cached one still covers
    today, the cached one becomes <name>.previous.zip, so a schedule change has both."""
    cache = pathlib.Path(cache)
    meta_path, zip_path = cache / f'{name}.json', cache / f'{name}.zip'
    meta = json.loads(meta_path.read_text()) if meta_path.exists() and zip_path.exists() else {}
    url = MTA + name + '.zip'
    headers = {'If-Modified-Since': meta['lastModified']} if meta.get('lastModified') else {}
    try:
        response = http(url, headers)
    except urllib.error.HTTPError as e:
        if e.code == 304:
            return
        raise CompileError(f'{name}: download failed with HTTP {e.code}') from None
    except OSError as e:
        raise CompileError(f'{name}: download failed ({e})') from None
    with response:
        data = response.read()
        modified = response.headers.get('Last-Modified', '')
    need(data[:2] == b'PK', f'{name}: the download is not a zip archive')
    sha = hashlib.sha256(data).hexdigest()
    if sha == meta.get('sha256'):
        return
    temporary = cache / f'{name}.zip.tmp'
    temporary.write_bytes(data)
    Feed(name, temporary)  # Fails here on a damaged archive, before anything is replaced.
    if zip_path.exists():
        span = calendar(Feed(name, zip_path))[2]
        if span[0] <= today <= span[1]:
            zip_path.replace(cache / f'{name}.previous.zip')
            meta_path.replace(cache / f'{name}.previous.json')
    temporary.replace(zip_path)
    meta_path.write_text(json.dumps({'url': url, 'lastModified': modified, 'sha256': sha}))


def fetch_json(cache, name, url, count_url=None):
    """A data.ny.gov list, checked against the row count the source reports (as build.py does)."""
    try:
        with http(url) as r:
            rows = json.loads(r.read())
        if count_url:
            with http(count_url) as r:
                expected = int(json.loads(r.read())[0]['count'])
            need(len(rows) == expected, f'{name}: {len(rows)} of {expected} rows')
    except OSError as e:
        raise CompileError(f'{name}: download failed ({e})') from None
    need(isinstance(rows, list) and rows, f'{name}: no rows')
    (pathlib.Path(cache) / f'{name}.json').write_text(json.dumps(rows))


def cached_feeds(cache, names):
    groups = []
    for name in names:
        group = []
        for suffix in ('.previous', ''):
            path = pathlib.Path(cache) / f'{name}{suffix}.zip'
            if path.exists():
                meta_path = path.with_suffix('.json')
                meta = json.loads(meta_path.read_text()) if meta_path.exists() else {}
                group.append(Feed(name, path, meta.get('url', MTA + name + '.zip'), meta.get('lastModified', '')))
        need((pathlib.Path(cache) / f'{name}.zip').exists(), f'{name}: not in the cache')
        groups.append(group)
    return groups


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--cache', required=True, type=pathlib.Path)
    parser.add_argument('--out', required=True, type=pathlib.Path)
    parser.add_argument('--parts', default='subway,bus')
    parser.add_argument('--first', help='first service day, yyyymmdd (default: today minus 14 days)')
    parser.add_argument('--today', help='New York service date, yyyymmdd (default: now)')
    parser.add_argument('--slice', type=pathlib.Path, help='JSON {"subway": [routes], "bus": [routes]}')
    parser.add_argument('--offline', action='store_true', help='use the cache only')
    parser.add_argument('--compiled', help='timestamp to record, ISO 8601 UTC (default: now)')
    parser.add_argument('--bundle', type=pathlib.Path, help='also write <part>.ctt.z here (the app\'s bundled baseline)')
    parser.add_argument('--previous', type=pathlib.Path,
                        help='published folder (manifest.json, parts/): keep its part when nothing changed')
    args = parser.parse_args(argv)
    kinds = [k for k in args.parts.split(',') if k]
    try:
        need(kinds and all(k in FEEDS for k in kinds), f'--parts must name subway and/or bus, not {args.parts}')
        today = day(args.today) if args.today else new_york_today()
        args.cache.mkdir(parents=True, exist_ok=True)
        if not args.offline:
            for kind in kinds:
                for name in FEEDS[kind]:
                    fetch_feed(args.cache, name, today)
            if 'subway' in kinds:
                fetch_json(args.cache, 'entrances', ENTRANCES, ENTRANCE_COUNT)
                fetch_json(args.cache, 'stations', STATIONS)
        wanted = json.loads(args.slice.read_text()) if args.slice else {}
        load = lambda n: json.loads((args.cache / f'{n}.json').read_text()) if (args.cache / f'{n}.json').exists() else None
        compiled = args.compiled or datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        parts = []
        for kind in kinds:
            routes = set(wanted[kind]) if kind in wanted else None
            entrances, stations = (load('entrances'), load('stations')) if kind == 'subway' else (None, None)
            need(kind != 'subway' or (entrances and stations), 'subway: entrances.json or stations.json missing from the cache')
            groups = cached_feeds(args.cache, FEEDS[kind])
            kept = reusable(kind, groups, today, args.previous, args.cache) if args.previous and not args.slice else None
            parts.append(kept or compile_part(kind, groups, today, day(args.first) if args.first else None, routes,
                                              entrances, stations, compiled))
        manifest = publish(args.out, parts, compiled)
        if args.bundle:
            args.bundle.mkdir(parents=True, exist_ok=True)
            for entry in manifest['parts']:
                (args.bundle / f"{entry['part']}.ctt.z").write_bytes((args.out / entry['path']).read_bytes())
        previous = args.previous / 'manifest.json' if args.previous else None
        remember(args.cache, manifest, json.loads(previous.read_text()) if previous and previous.exists() else None)
    except CompileError as e:
        print(f'compile failed: {e}', file=sys.stderr)
        return 1
    for item, entry in zip(parts, manifest['parts']):
        print(f"{entry['part']}{' (unchanged)' if isinstance(item, Reused) else ''}: {entry['bytes']:,} bytes ({entry['rawBytes']:,} raw), "
              f"{entry['validFrom']}-{entry['validThrough']}, planned through {entry['plannedThrough']}")
    print('generation', manifest['generation'])
    return 0


def new_york_today():
    import zoneinfo
    return datetime.datetime.now(zoneinfo.ZoneInfo('America/New_York')).date()


if __name__ == '__main__':
    sys.exit(main())
