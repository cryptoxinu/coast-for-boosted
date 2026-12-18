"""Reads a CTT1 part back: the tests' independent check of compile.py, the source of each fixture's
*.expected.json, and a check before publishing. Raises ValueError on invalid data.

  python3 -I Tools/Timetable/ctt.py verify <folder with manifest.json> [--today YYYYMMDD]
"""
import datetime, hashlib, json, pathlib, struct, sys, zlib

SIZES = {'STOP': 24, 'ENTR': 16, 'ROUT': 12, 'PATT': 32, 'PSTP': 4, 'PFLG': 1, 'TRIP': 16, 'TKEY': 8, 'PRFV': 2,
         'XFER': 12, 'STRS': 1, 'SHAP': 1, 'PSHP': 4, 'META': 1}
REQUIRED = 'STRS STRO STOP SERV ROUT PATT PSTP PFLG TRIP TKEY PRFV XFER META'.split()
KINDS = ['stairs', 'elevator', 'escalator', 'ramp', 'other']
NONE = 0xFFFFFFFF
LATEST_START = 3 * 86400  # Lane B's Timetable.latestStart: a trip starts within three days of its service day.


def inflate(data, cap=64 << 20):
    z = zlib.decompressobj(-15)
    raw = z.decompress(data, cap)
    if z.unconsumed_tail or not z.eof:
        raise ValueError('truncated or oversized deflate stream')
    return raw


def clock(value):
    return f'{value // 3600:02d}:{value // 60 % 60:02d}:{value % 60:02d}'


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def read(raw):
    """Decodes and validates one inflated part. Returns plain Python values."""
    check(len(raw) >= 64, 'shorter than the header')
    magic, version, flags, part, first, days, _, valid_from, valid_through, planned, count = \
        struct.unpack_from('<4sHHB3xiHHiiiI28x', raw)
    check(magic == b'CTT1', 'bad magic')
    check(1 <= version <= 1, f'unsupported version {version}')
    check(days <= 1000, 'dayCount over 1000')
    check(valid_from <= valid_through, 'validFrom after validThrough')
    check(64 + 16 * count <= len(raw), 'section table outside the file')
    sec = {}
    for i in range(count):
        fourcc, offset, length, n = struct.unpack_from('<4sIII', raw, 64 + 16 * i)
        name = fourcc.decode('latin-1')
        check(offset % 4 == 0 and offset + length <= len(raw), f'{name} outside the file')
        if name in ('STRO', 'SHPO'):
            check(length == 4 * (n + 1), f'{name} length')
        elif name == 'SERV':
            check(length == n * (-(-((days + 7) // 8) // 4) * 4), 'SERV length')
        elif name in SIZES:
            check(length == n * SIZES[name], f'{name} length')
        sec[name] = (raw[offset:offset + length], n)
    for name in REQUIRED:
        check(name in sec, f'{name} missing')

    strs, _ = sec['STRS']
    stro = struct.unpack(f'<{sec["STRO"][1] + 1}I', sec['STRO'][0])

    def text(i):
        check(i < len(stro) - 1 and stro[i] <= stro[i + 1] <= len(strs), 'string index out of range')
        return strs[stro[i]:stro[i + 1]].decode()

    def rows(name, fmt):
        data, n = sec.get(name, (b'', 0))
        size = struct.calcsize(fmt)
        return [struct.unpack_from(fmt, data, i * size) for i in range(n)]

    stops = rows('STOP', '<IIiiHHI')
    xfer = rows('XFER', '<IIHBx')
    nstops = len(stops)
    out_stops = []
    for i, (sid, name, lat, lon, f, _, first_x) in enumerate(stops):
        end = stops[i + 1][6] if i + 1 < nstops else len(xfer)
        check(first_x <= end <= len(xfer), 'firstXfer out of range')
        links = []
        for a, b, w, k in xfer[first_x:end]:
            check(a == i and b < nstops, 'transfer stop out of range')
            links.append({'to': text(stops[b][0]), 'seconds': w, 'kind': k})
        out_stops.append({'id': text(sid), 'name': text(name), 'lat': lat, 'lon': lon, 'flags': f, 'transfers': links})
    check(all(xfer[i][0] <= xfer[i + 1][0] for i in range(len(xfer) - 1)), 'XFER not sorted by from')

    entrances = []
    for s, lat, lon, kind, entry, exit_ in rows('ENTR', '<IiiBBBx'):
        check(s < nstops and kind < len(KINDS), 'entrance out of range')
        entrances.append({'stop': text(stops[s][0]), 'lat': lat, 'lon': lon, 'kind': KINDS[kind],
                          'entry': bool(entry), 'exit': bool(exit_)})

    row_bytes = -(-((days + 7) // 8) // 4) * 4
    base = datetime.date(first // 10000, first // 100 % 100, first % 100)
    services = []
    data, n = sec['SERV']
    for i in range(n):
        bits = int.from_bytes(data[i * row_bytes:(i + 1) * row_bytes], 'little')
        services.append([int((base + datetime.timedelta(d)).strftime('%Y%m%d')) for d in range(days) if bits >> d & 1])

    routes = [{'name': text(nm), 'color': None if c == NONE else f'{c:06X}', 'mode': m} for nm, c, m in rows('ROUT', '<IIB3x')]
    pstp = struct.unpack(f'<{sec["PSTP"][1]}I', sec['PSTP'][0])
    pflg = sec['PFLG'][0]
    pshp = struct.unpack(f'<{sec["PSHP"][1]}I', sec['PSHP'][0]) if 'PSHP' in sec else None
    prfv = struct.unpack(f'<{sec["PRFV"][1]}H', sec['PRFV'][0])
    trips = rows('TRIP', '<iIIHH')
    keys = struct.unpack(f'<{sec["TKEY"][1]}Q', sec['TKEY'][0])
    check(len(keys) == len(trips), 'TKEY count differs from TRIP')
    shapes = []
    if 'SHAP' in sec:
        shpo = struct.unpack(f'<{sec["SHPO"][1] + 1}I', sec['SHPO'][0])
        shapes = [decode_polyline(sec['SHAP'][0][shpo[i]:shpo[i + 1]].decode()) for i in range(sec['SHPO'][1])]

    patterns, total, trips_seen = [], 0, 0
    for route, direction, _, n, first_stop, first_trip, trip_count, shape, headsign in rows('PATT', '<IBBHIIIII4x'):
        check(route < len(routes), 'route out of range')
        check(first_stop + n <= len(pstp), 'pattern stops out of range')
        check(first_trip + trip_count <= len(trips), 'firstTrip + tripCount out of range')
        # Patterns hold the trips back to back, so every trip is in exactly one pattern and is checked below.
        check(first_trip == trips_seen, "pattern trips don't cover TRIP in order")
        trips_seen += trip_count
        check(shape == NONE or shape < len(shapes), 'shape out of range')
        total += n
        ids = []
        for s in pstp[first_stop:first_stop + n]:
            check(s < nstops, 'stop index out of range')
            ids.append(out_stops[s]['id'])
        out = {'route': routes[route]['name'], 'direction': direction, 'headsign': text(headsign), 'stops': ids,
               'flags': list(pflg[first_stop:first_stop + n]), 'shape': None if shape == NONE else shape, 'trips': []}
        if shape != NONE:
            out['shapePoints'] = list(pshp[first_stop:first_stop + n])
            check(all(p < len(shapes[shape]) for p in out['shapePoints']), 'shape point out of range')
        last = None
        for t in range(first_trip, first_trip + trip_count):
            start, profile, sign, service, f = trips[t]
            check(0 <= start <= LATEST_START, 'trip start out of range')
            check(last is None or start >= last, 'trips not sorted by start')
            last = start
            check(service < len(services), 'service out of range')
            check(profile + 2 * n <= len(prfv), 'profile out of range')
            values = prfv[profile:profile + 2 * n]
            out['trips'].append({'index': t, 'start': clock(start), 'headsign': text(sign), 'service': service, 'flags': f,
                                 'key': f'{keys[t]:016x}',
                                 'times': [[clock(start + values[2 * i]), clock(start + values[2 * i + 1])] for i in range(n)]})
        patterns.append(out)
    check(total == len(pstp), 'sum of stopCount differs from PSTP')
    check(trips_seen == len(trips), "pattern trips don't cover TRIP in order")
    return {'format': version, 'part': {1: 'subway', 2: 'bus'}.get(part, part), 'firstDay': first, 'dayCount': days,
            'validFrom': valid_from, 'validThrough': valid_through, 'plannedThrough': planned,
            'sections': [struct.unpack_from('<4s', raw, 64 + 16 * i)[0].decode('latin-1') for i in range(count)],
            'stops': out_stops, 'entrances': entrances, 'routes': routes, 'services': services, 'patterns': patterns,
            'shapes': [{'points': len(s), 'first': s[0], 'last': s[-1]} for s in shapes],
            'meta': json.loads(sec['META'][0])}


def decode_polyline(text):
    """Google polyline, five decimals, to [lat, lon] pairs in 1e-5 degrees (exact integers)."""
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
        points.append([lat, lon])
    return points


def departures(view, stop, route, direction, date, after='00:00:00', before='99:99:99'):
    """Departure strings at a stop for trips of one route and direction that run on a service date."""
    out = []
    for p in view['patterns']:
        if p['route'] != route or p['direction'] != direction or stop not in p['stops']:
            continue
        for i, s in enumerate(p['stops']):
            if s != stop or p['flags'][i] & 1 or i == len(p['stops']) - 1:
                continue
            for t in p['trips']:
                at = t['times'][i][1]
                if date in view['services'][t['service']] and after <= at.zfill(8) <= before:
                    out.append(at)
    return sorted(out)


def verify(folder, today):
    """Checks a compiled output folder as the app will: each part's size, SHA-256, inflated size, every
    format rule, the manifest's dates, and that today is inside each part's validity."""
    folder = pathlib.Path(folder)
    manifest = json.loads((folder / 'manifest.json').read_text())
    check(manifest.get('schema') == 1, 'manifest schema is not 1')
    check(sorted(p['part'] for p in manifest['parts']) == sorted({p['part'] for p in manifest['parts']}), 'a part is listed twice')
    for entry in manifest['parts']:
        name = entry['part']
        data = (folder / entry['path']).read_bytes()
        check(entry['path'] == f"parts/{entry['sha256']}.ctt.z", f'{name}: path is not named by its digest')
        check(len(data) == entry['bytes'], f'{name}: {len(data)} bytes, manifest says {entry["bytes"]}')
        check(hashlib.sha256(data).hexdigest() == entry['sha256'], f'{name}: SHA-256 differs from the manifest')
        check(len(data) <= 8 << 20, f'{name}: over 8 MB')
        raw = inflate(data)
        check(len(raw) == entry['rawBytes'], f'{name}: inflates to {len(raw)} bytes, manifest says {entry["rawBytes"]}')
        view = read(raw)
        check(view['part'] == name, f'{name}: the file says it is {view["part"]}')
        for key in ('validFrom', 'validThrough', 'plannedThrough'):
            check(view[key] == entry[key], f'{name}: {key} differs from the manifest')
        check(view['validFrom'] <= today <= view['validThrough'], f'{name}: does not cover {today}')
        check(view['patterns'] and all(p['trips'] for p in view['patterns']), f'{name}: no trips')
    return manifest


if __name__ == '__main__':
    args = sys.argv[1:]
    if len(args) not in (2, 4) or args[0] != 'verify' or (len(args) == 4 and args[2] != '--today'):
        sys.exit('usage: ctt.py verify <folder> [--today YYYYMMDD]')
    if len(args) == 4:
        when = int(args[3])
    else:
        import zoneinfo
        when = int(datetime.datetime.now(zoneinfo.ZoneInfo('America/New_York')).strftime('%Y%m%d'))
    try:
        found = verify(args[1], when)
    except (ValueError, OSError, KeyError, json.JSONDecodeError) as e:
        sys.exit(f'verify failed: {e}')
    print('verified', found['generation'], ', '.join(f"{p['part']} {p['bytes']:,} bytes" for p in found['parts']))
