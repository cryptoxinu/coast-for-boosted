"""Synthetic GTFS feeds for the timetable fixtures and tests. Each builder returns small in-memory feeds
(file name to CSV text). Times, stop IDs and coordinates follow the real MTA files, cut down to what
each case needs."""
import collections

L_STOPS = {  # parent: (name, lat, lon), from the 17 December 2026 subway files
    'L03': ('14 St-Union Sq', 40.734789, -73.990730), 'L05': ('3 Av', 40.732849, -73.986122),
    'L06': ('1 Av', 40.730953, -73.981628), 'L08': ('Bedford Av', 40.717304, -73.956872),
    'L22': ('Broadway Junction', 40.678856, -73.903240), 'L29': ('Canarsie-Rockaway Pkwy', 40.646654, -73.901850)}
NORTH = ['L29', 'L22', 'L08', 'L06', 'L05', 'L03']  # toward 8 Av, direction 0
NORTH_TIMES = [0, 660, 1860, 2070, 2130, 2400]  # Canarsie to Union Sq, as the Sunday L runs
SOUTH = ['L03', 'L05', 'L06', 'L08', 'L22', 'L29']
SOUTH_TIMES = [0, 150, 210, 360, 1680, 2250]
L_ENTRANCES = [
    {'gtfs_stop_id': 'L08', 'entrance_type': 'Stair', 'entry_allowed': 'YES', 'exit_allowed': 'YES',
     'entrance_latitude': '40.717669', 'entrance_longitude': '-73.957588'},
    {'gtfs_stop_id': 'L08', 'entrance_type': 'Elevator', 'entry_allowed': 'YES', 'exit_allowed': 'NO',
     'entrance_latitude': '40.7169125', 'entrance_longitude': '-73.9563763'},
    {'gtfs_stop_id': 'L03; R20', 'entrance_type': 'Easement - Passage', 'entry_allowed': 'NO', 'exit_allowed': 'YES',
     'entrance_latitude': '40.734900', 'entrance_longitude': '-73.990500'}]
L_STATIONS = [{'gtfs_stop_id': 'L03', 'ada': '1'}, {'gtfs_stop_id': 'L08', 'ada': '0'}, {'gtfs_stop_id': 'L22', 'ada': '2'}]


def table(header, rows):
    def cell(v):
        v = '' if v is None else str(v)
        return f'"{v}"' if ',' in v else v
    return '\n'.join([','.join(header)] + [','.join(cell(v) for v in r) for r in rows]) + '\n'


def clock(value):
    return f'{value // 3600:02d}:{value // 60 % 60:02d}:{value % 60:02d}'


def hms(text):
    h, m, s = (text.split(':') + ['0'])[:3]
    return int(h) * 3600 + int(m) * 60 + int(s)


class Builder:
    """Collects one feed's rows. Times are seconds; calls are (stop, arrival, departure[, pickup, drop_off])."""

    def __init__(self, start='20261101', end='20270515', version='synthetic'):
        self.stops, self.routes, self.trips, self.times = [], [], [], []
        self.calendar, self.dates, self.transfers, self.shapes = [], [], [], []
        self.info = (start, end, version)

    def stop(self, sid, name, lat, lon, parent='', location_type='0'):
        self.stops.append((sid, name, f'{lat:.6f}', f'{lon:.6f}', location_type, parent))

    def station(self, sid, name, lat, lon):
        """A subway station with its N and S platforms, as the MTA lists them."""
        self.stop(sid, name, lat, lon, location_type='1')
        for d in 'NS':
            self.stop(sid + d, name, lat, lon, sid)

    def route(self, rid, short='', color=''):
        self.routes.append((rid, short or rid, color, '3' if short else '1'))

    def service(self, sid, days, start=None, end=None):
        """days: seven 0/1 characters, Monday first."""
        self.calendar.append((sid, *days, start or self.info[0], end or self.info[1]))

    def date(self, sid, date, kind):
        self.dates.append((sid, date, kind))

    def trip(self, tid, route, service, direction, headsign, calls, shape=''):
        self.trips.append((route, tid, service, headsign, direction, shape))
        for seq, call in enumerate(calls, 1):
            stop, arr, dep = call[:3]
            pickup, drop = (call[3:] + (0, 0))[:2]
            self.times.append((tid, '' if arr is None else clock(arr), '' if dep is None else clock(dep), stop, seq, pickup, drop))

    def run(self, tid, route, service, direction, headsign, stops, start, offsets, shape='', suffix=''):
        self.trip(tid, route, service, direction, headsign,
                  [(s + suffix, start + o, start + o) for s, o in zip(stops, offsets)], shape)

    def shape(self, sid, points):
        self.shapes += [(sid, i, f'{lat:.6f}', f'{lon:.6f}') for i, (lat, lon) in enumerate(points)]

    def files(self):
        out = {
            'agency.txt': table(['agency_id', 'agency_name', 'agency_url', 'agency_timezone'],
                                [('MTA NYCT', 'MTA New York City Transit', 'http://www.mta.info', 'America/New_York')]),
            'feed_info.txt': table(['feed_publisher_name', 'feed_publisher_url', 'feed_lang', 'feed_start_date',
                                    'feed_end_date', 'feed_version'], [('MTA', 'https://www.mta.info/', 'EN', *self.info)]),
            'stops.txt': table(['stop_id', 'stop_name', 'stop_lat', 'stop_lon', 'location_type', 'parent_station'], self.stops),
            'routes.txt': table(['route_id', 'route_short_name', 'route_color', 'route_type'], self.routes),
            'trips.txt': table(['route_id', 'trip_id', 'service_id', 'trip_headsign', 'direction_id', 'shape_id'], self.trips),
            'stop_times.txt': table(['trip_id', 'arrival_time', 'departure_time', 'stop_id', 'stop_sequence', 'pickup_type',
                                     'drop_off_type'], self.times),
            'calendar.txt': table(['service_id', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday',
                                   'start_date', 'end_date'], self.calendar),
            'calendar_dates.txt': table(['service_id', 'date', 'exception_type'], self.dates)}
        if self.transfers:
            out['transfers.txt'] = table(['from_stop_id', 'to_stop_id', 'transfer_type', 'min_transfer_time'], self.transfers)
        if self.shapes:
            out['shapes.txt'] = table(['shape_id', 'shape_pt_sequence', 'shape_pt_lat', 'shape_pt_lon'], self.shapes)
        return out


def subway_key(prefix, start, route, direction, suffix):
    """A static trip ID in the MTA's form: origin time in hundredths of a minute, route, N or S."""
    return f'{prefix}_{start * 100 // 60:06d}_{route}..{"NS"[direction]}{suffix}'


def l_line(b, sunday, saturday):
    for sid, (name, lat, lon) in L_STOPS.items():
        b.station(sid, name, lat, lon)
        b.transfers.append((sid, sid, 2, 180))
    b.route('L', color='7C858C')
    for shape, stops in (('L..N01R', NORTH), ('L..S01R', SOUTH)):
        points = []
        for a, c in zip(stops, stops[1:]):
            (_, la, lo), (_, lc, lc2) = L_STOPS[a], L_STOPS[c]
            points += [(la, lo), ((la + lc) / 2 + 0.0004, (lo + lc2) / 2)]
        b.shape(shape, points + [L_STOPS[stops[-1]][1:]])
    north = {'Sunday': ['00:36', '00:48', '01:00', '01:14', '01:34', '01:54', '02:14'],
             'Saturday': ['23:41', '23:51', '24:01', '24:11:30', '24:24']}
    south = {'Sunday': ['01:09:30', '01:35:30'], 'Saturday': ['23:50', '24:10']}
    for kind, service in (('Sunday', sunday), ('Saturday', saturday)):
        for bedford in north[kind]:
            start = hms(bedford) - NORTH_TIMES[2]
            b.run(subway_key(f'BFA26GEN-L028-{kind}-00', start, 'L', 0, '01R'), 'L', service, 0, '8 Av', NORTH, start,
                  NORTH_TIMES, 'L..N01R', 'N')
        for origin in south[kind]:
            start = hms(origin)
            b.run(subway_key(f'BFA26GEN-L028-{kind}-00', start, 'L', 1, '01R'), 'L', service, 1, 'Canarsie-Rockaway Pkwy',
                  SOUTH, start, SOUTH_TIMES, 'L..S01R', 'S')


def l_sunday():
    """Regular Saturday and Sunday L. Christmas runs the Sunday schedule, as in the MTA file."""
    b = Builder(version='synthetic-l-sunday')
    b.service('Saturday', '0000010')
    b.service('Sunday', '0000001')
    b.date('Sunday', '20261225', 1)
    l_line(b, 'Sunday', 'Saturday')
    return b.files()


def l_supplement():
    """l-sunday as the supplemented file has it on 20 December: Sunday_C5 is off and the dated L0S5 runs
    every 12 minutes, with short turns to Broadway Junction. The dated trips have no shape."""
    b = Builder(version='synthetic-l-supplement')
    b.service('Saturday_C1', '0000010')
    b.service('Sunday_C5', '0000001')
    b.date('Sunday_C5', '20261225', 1)
    b.date('Sunday_C5', '20261220', 2)
    b.date('L0S5', '20261220', 1)
    l_line(b, 'Sunday_C5', 'Saturday_C1')
    for bedford in ('01:09:30', '01:21:30', '01:33:30', '01:45:30', '01:57:30'):
        start = hms(bedford) - NORTH_TIMES[2]
        b.run(subway_key('L0S5-L-3028-S05', start, 'L', 0, '24R'), 'L', 'L0S5', 0, '8 Av', NORTH, start, NORTH_TIMES, '', 'N')
    for origin in ('01:15', '01:27', '01:39', '01:51'):
        start = hms(origin)
        b.run(subway_key('L0S5-L-3028-S05', start, 'L', 1, '24X001'), 'L', 'L0S5', 1, 'Broadway Junction', SOUTH[:5],
              start, SOUTH_TIMES[:5], '', 'S')
    start = hms('01:45')
    b.run(subway_key('L0S5-L-3028-S05', start, 'L', 1, '24R'), 'L', 'L0S5', 1, 'Canarsie-Rockaway Pkwy', SOUTH, start,
          SOUTH_TIMES, 'L..S01R', 'S')
    return b.files()


def small_line(b, prefix, stops, lat=40.70, lon=-73.95, step=0.004, bus=False):
    for i, sid in enumerate(stops):
        if bus:
            b.stop(sid, f'{prefix} STOP {i + 1}', lat + i * step, lon)
        else:
            b.station(sid, f'{prefix} {i + 1}', lat + i * step, lon)


def overnight():
    """Friday-night G trips past midnight: 25:10:00 is kept as 90,600 s."""
    b = Builder(version='synthetic-overnight')
    small_line(b, 'G', ['G20', 'G21', 'G22'])
    b.route('G', color='6CBE45')
    b.service('Friday', '0000100')
    for i, start in enumerate(('23:50:00', '23:55:00', '24:30:00', '25:10:00')):
        s = hms(start)
        b.run(subway_key('AFA26GEN-G001-Friday-00', s, 'G', 0, '01R'), 'G', 'Friday', 0, 'Court Sq', ['G20', 'G21', 'G22'],
              s, [0, 600, 1200], '', 'N')
    return b.files()


def dst():
    """A daily G across both 2027 clock changes (14 March and 7 November). Times stay as published."""
    b = Builder('20270301', '20271130', 'synthetic-dst')
    small_line(b, 'G', ['G20', 'G21'])
    b.route('G', color='6CBE45')
    b.service('Daily', '1111111')
    for start in ('01:30:00', '02:30:00', '03:30:00', '25:30:00'):
        s = hms(start)
        b.run(subway_key('AFA27GEN-G001-Daily-00', s, 'G', 0, '01R'), 'G', 'Daily', 0, 'Court Sq', ['G20', 'G21'], s,
              [0, 300], '', 'N')
    return b.files()


def restricted_loop():
    """A bus that may not drop off at its first stop or pick up near its end, and loops back past a stop.
    Stop 900006 is 100 m from 900005, so the two get a walking link."""
    b = Builder('20261012', '20270102', 'synthetic-restricted-loop')
    small_line(b, 'B99', ['900001', '900002', '900003', '900004', '900005'], bus=True)
    b.stop('900006', 'B99 STOP 6', 40.70 + 4 * 0.004 + 0.0009, -73.95)
    b.route('B99', 'B99', '00AEEF')
    b.service('Weekday', '1111100')
    for i, start in enumerate((hms('07:00'), hms('07:20'))):
        b.trip(f'EN_D6-Weekday-{start // 60:06d}_B99_{i}', 'B99', 'Weekday', 0, 'LOOP via 4 ST', [
            ('900001', start, start, 0, 1), ('900002', start + 120, start + 120), ('900003', start + 300, start + 300),
            ('900004', start + 420, start + 420), ('900002', start + 600, start + 600),
            ('900005', start + 780, start + 780, 1, 0)])
    b.run('EN_D6-Weekday-000480_B99_2', 'B99', 'Weekday', 1, 'BAY RIDGE', ['900006', '900004'], hms('08:00'), [0, 240])
    return b.files()


def overtake():
    """Weekday trips 08:00 (slow) and 08:05 (fast) overtake: they split. A fast Sunday trip at 08:02 never
    runs with the slow weekday one, so it stays in the first group."""
    b = Builder('20261012', '20270102', 'synthetic-overtake')
    stops = ['910001', '910002', '910003', '910004']
    small_line(b, 'B98', stops, bus=True)
    b.route('B98', 'B98', '00AEEF')
    b.service('Weekday', '1111100')
    b.service('Sunday', '0000001')
    slow, fast = [0, 600, 1200, 1800], [0, 300, 600, 900]
    for tid, service, start, offsets in (('W1', 'Weekday', '08:00', slow), ('S1', 'Sunday', '08:02', fast),
                                         ('W2', 'Weekday', '08:05', fast), ('W3', 'Weekday', '08:30', slow)):
        b.run(f'OV-{tid}', 'B98', service, 0, 'TERMINAL', stops, hms(start), offsets)
    return b.files()


def bus_holiday():
    """The bus drops its weekday service on Christmas and runs Saturday's; the subway (l-sunday) runs Sunday's."""
    b = Builder('20261012', '20270102', 'synthetic-bus-holiday')
    stops = ['920001', '920002', '920003']
    small_line(b, 'B97', stops, bus=True)
    b.route('B97', 'B97', '00AEEF')
    b.service('Weekday', '1111100')
    b.service('Saturday', '0000010')
    b.date('Weekday', '20261225', 2)
    b.date('Saturday', '20261225', 1)
    b.run('HOL-W-0800', 'B97', 'Weekday', 0, 'NORTH', stops, hms('08:00'), [0, 300, 600])
    b.run('HOL-A-0900', 'B97', 'Saturday', 0, 'NORTH', stops, hms('09:00'), [0, 300, 600])
    return b.files()


def transfer():
    """The 3 reaches station 302 at 08:10. The 4 leaves station 401 at 08:12 and 08:14, with a 180 s
    minimum change from 302 to 401: the 2-minute change is missed, the 4-minute one is made."""
    b = Builder(version='synthetic-transfer')
    b.station('301', 'Nevins St', 40.688246, -73.980492)
    b.station('302', 'Atlantic Av-Barclays Ctr', 40.684359, -73.977666)
    b.station('401', 'Atlantic Av-Barclays Ctr', 40.684359, -73.977666)
    b.station('402', 'Franklin Av', 40.670682, -73.958131)
    b.route('3', color='EE352E')
    b.route('4', color='00933C')
    b.service('Weekday', '1111100')
    b.transfers += [('302', '401', 2, 180), ('401', '302', 2, 180), ('302', '302', 2, 180), ('401', '401', 2, 180)]
    b.run(subway_key('AFA26GEN-3001-Weekday-00', hms('08:00'), '3', 1, '01R'), '3', 'Weekday', 1, 'New Lots Av',
          ['301', '302'], hms('08:00'), [0, 600], '', 'S')
    for start in ('08:12', '08:14'):
        b.run(subway_key('AFA26GEN-4001-Weekday-00', hms(start), '4', 1, '01R'), '4', 'Weekday', 1, 'Utica Av',
              ['401', '402'], hms(start), [0, 300], '', 'S')
    return b.files()


def transition(new_start='20270103'):
    """The old bus file runs to 2 January. The new one starts on new_start: the 3rd is seamless, the 5th a gap."""
    stops = ['930001', '930002']
    feeds = []
    for start, end, depart, version in (('20261012', '20270102', '07:00', 'old'), (new_start, '20270515', '07:05', 'new')):
        b = Builder(start, end, f'synthetic-transition-{version}')
        small_line(b, 'B96', stops, bus=True)
        b.route('B96', 'B96', '00AEEF')
        b.service('Weekday', '1111100')
        b.run(f'{version.upper()}-Weekday-{depart}', 'B96', 'Weekday', 0, 'SOUTH', stops, hms(depart), [0, 400])
        feeds.append(b.files())
    return feeds


# name -> (part, [[previous?, current] per source feed], today, entrances, stations)
SYNTHETIC = collections.OrderedDict([
    ('l-sunday', ('subway', lambda: [[l_sunday()]], '20261217', L_ENTRANCES, L_STATIONS)),
    ('l-supplement', ('subway', lambda: [[l_supplement()]], '20261217', L_ENTRANCES, L_STATIONS)),
    ('overnight', ('subway', lambda: [[overnight()]], '20261217', [], [])),
    ('dst', ('subway', lambda: [[dst()]], '20270310', [], [])),
    ('restricted-loop', ('bus', lambda: [[restricted_loop()]], '20261217', None, None)),
    ('overtake', ('bus', lambda: [[overtake()]], '20261217', None, None)),
    ('bus-holiday', ('bus', lambda: [[bus_holiday()]], '20261217', None, None)),
    ('transfer', ('subway', lambda: [[transfer()]], '20261217', [], [])),
    ('transition', ('bus', lambda: [transition()], '20261230', None, None)),
])
