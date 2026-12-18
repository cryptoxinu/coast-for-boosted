// node --test Tools/Relay/worker.test.mjs
import assert from 'node:assert/strict'
import { test } from 'node:test'
import worker, { slimAlerts, slimBuses, slimBusTrips, timedAlerts } from './worker.js'

const alert = (start, end, routes, header) => ({ alert: {
  active_period: [{ start, end }], informed_entity: routes.map((route_id) => ({ route_id })),
  header_text: { translation: [{ language: 'en-html', text: '<p>no</p>' }, { language: 'en', text: header }] },
  'transit_realtime.mercury_alert': { alert_type: 'Delays' } } })

test('keeps only alerts in effect', () => {
  const feed = { entity: [alert(10, 20, ['L', 'L'], 'L trains\nare delayed'), alert(30, 40, ['A'], 'Later'), alert(10, undefined, ['G'], 'Open')] }
  assert.deepEqual(slimAlerts(feed, 15), [
    { routes: ['L'], header: 'L trains are delayed', kind: 'Delays' }, { routes: ['G'], header: 'Open', kind: 'Delays' }])
})

test('names the stations an alert affects', () => {
  const suspended = { id: 'lmm:alert:1', alert: { active_period: [{ start: 10 }],
    informed_entity: [{ route_id: 'L', stop_id: 'L01N' }, { route_id: 'L', stop_id: 'L01S' }, { route_id: 'L', stop_id: 'L02' }, { route_id: 'L' }],
    header_text: { translation: [{ language: 'en', text: 'No L at 8 Av' }] }, 'transit_realtime.mercury_alert': { alert_type: 'Suspended' } } }
  assert.deepEqual(slimAlerts({ entity: [suspended] }, 15), [
    { routes: ['L'], header: 'No L at 8 Av', kind: 'Suspended', stops: ['L01', 'L02'] }])
})

test('says which way a one-direction alert runs at each station', () => {
  // MTA's direction_id 0 is the N platforms and 1 the S ones, as in "Manhattan-bound [D]" (0) and "Downtown [1]" (1).
  const partSuspended = { alert: { active_period: [{ start: 10 }],
    informed_entity: [{ route_id: 'J', stop_id: 'J20', direction_id: 1 }, { route_id: 'J', stop_id: 'J21' },
      { route_id: 'J', stop_id: 'J27', direction_id: 0 }, { route_id: 'J', stop_id: 'J24', direction_id: 0 },
      { route_id: 'J', stop_id: 'J24', direction_id: 1 }, { route_id: 'J', stop_id: 'M11S' }, { route_id: 'J' }],
    header_text: { translation: [{ language: 'en', text: 'No J between Crescent St and Broadway Junction' }] },
    'transit_realtime.mercury_alert': { alert_type: 'Planned - Part Suspended' } } }
  assert.deepEqual(slimAlerts({ entity: [partSuspended] }, 15), [{ routes: ['J'], header: 'No J between Crescent St and Broadway Junction',
    kind: 'Planned - Part Suspended', stops: ['J20', 'J21', 'J27', 'J24', 'M11'], ways: { J20: 'S', J27: 'N', M11: 'S' } }])
})

test('treats an alert naming more than 50 stations as line-wide', () => {
  const stations = (count) => Array.from({ length: count }, (_, i) => ({ route_id: 'A', stop_id: `A${String(i + 2).padStart(2, '0')}`, direction_id: 0 }))
  const wide = (count) => ({ alert: { active_period: [{ start: 10 }], informed_entity: stations(count),
    header_text: { translation: [{ language: 'en', text: 'A trains run local' }] }, 'transit_realtime.mercury_alert': { alert_type: 'Delays' } } })
  assert.equal(slimAlerts({ entity: [wide(50)] }, 15)[0].stops.length, 50)
  // A cut list would hide stations the alert covers, so the whole line counts instead.
  assert.deepEqual(slimAlerts({ entity: [wide(51)] }, 15), [{ routes: ['A'], header: 'A trains run local', kind: 'Delays' }])
})

test('reads bus arrivals and skips ones without a time', () => {
  const bus = (call) => ({ MonitoredVehicleJourney: { PublishedLineName: ['B63'], DestinationName: ['PIER 6'], MonitoredCall: call } })
  const feed = { Siri: { ServiceDelivery: { StopMonitoringDelivery: [{ MonitoredStopVisit: [
    bus({ ExpectedArrivalTime: '2026-12-16T22:00:00.000-05:00' }), bus({})] }] } } }
  assert.deepEqual(slimBuses(feed), [{ line: 'B63', to: 'PIER 6', at: 1797476400 }])
  assert.deepEqual(slimBuses({}), [])
})

test('serves only known paths', async () => {
  const get = (path, init) => worker.fetch(new Request('https://relay.example' + path, init), {})
  for (const path of ['/', '/v1/subway/other', '/v1/bus/12;key', '/v2/alerts', '/v1/schedule/x.json', '/v1/schedule/PlanBus.json', '/v1/timetable/manifest.json']) assert.equal((await get(path)).status, 404, path)
  assert.equal((await get('/v1/bus/308214')).status, 503)
  assert.equal((await get('/v1/alerts', { method: 'POST' })).status, 405)
})

test('turns away an address over its limit', async () => {
  const env = { LIMIT: { limit: async ({ key }) => ({ success: key !== '203.0.113.9' }) } }
  const get = (ip) => worker.fetch(new Request('https://relay.example/v1/nope', { headers: { 'cf-connecting-ip': ip } }), env)
  assert.equal((await get('203.0.113.9')).status, 429)
  assert.equal((await get('198.51.100.1')).status, 404)
})

// The shape of MTA Bus Time SIRI 2 JSON with StopMonitoringDetailLevel=calls, after the documented example
// (bustime.mta.info/developers/siri/stop-monitoring). Times are those seen at 307026 on 17 December.
const visit = (onward, extra = {}) => ({ MonitoredVehicleJourney: {
  LineRef: 'MTA NYCT_B46', DirectionRef: '0', PublishedLineName: ['B46'], DestinationName: ['KINGS PLAZA'],
  FramedVehicleJourneyRef: { DataFrameRef: '2026-12-17', DatedVehicleJourneyRef: 'MTA NYCT_FP_D6-Weekday-SDon-108300_B46_602' },
  MonitoredCall: { StopPointRef: 'MTA_307026', ExpectedArrivalTime: '2026-12-17T18:05:00.000-05:00' },
  ...(onward ? { OnwardCalls: { OnwardCall: onward } } : {}), ...extra } })

test('bus visits carry trip and onward calls', async () => {
  const calls = [
    { StopPointRef: 'MTA_307027', ExpectedArrivalTime: '2026-12-17T18:06:00.000-05:00' },
    { StopPointRef: ['MTA_308799'], ExpectedDepartureTime: '2026-12-17T18:07:30.000-05:00' },
    { StopPointRef: 'MTA_306479' }, { ExpectedArrivalTime: '2026-12-17T18:09:00.000-05:00' }]
  const feed = { Siri: { ServiceDelivery: { StopMonitoringDelivery: [{ MonitoredStopVisit: [
    visit(calls), visit(null, { DirectionRef: '1', FramedVehicleJourneyRef: { DatedVehicleJourneyRef: 'MTABC_29074123-JKPD6-JK_D6-Weekday-10' } }),
    visit(null, { FramedVehicleJourneyRef: undefined, DirectionRef: undefined }),
    visit(calls, { MonitoredCall: {} })] }] } } }
  assert.deepEqual(slimBusTrips(feed), [
    { line: 'B46', to: 'KINGS PLAZA', at: 1797548700, trip: 'FP_D6-Weekday-SDon-108300_B46_602', dir: '0',
      onward: [{ stop: '307027', at: 1797548760 }, { stop: '308799', at: 1797548850 }, { stop: '306479' }] },
    { line: 'B46', to: 'KINGS PLAZA', at: 1797548700, trip: '29074123-JKPD6-JK_D6-Weekday-10', dir: '1' },
    { line: 'B46', to: 'KINGS PLAZA', at: 1797548700 }])
  assert.deepEqual(slimBusTrips(feed).map(({ line, to, at }) => ({ line, to, at })), slimBuses(feed))
  const many = Array.from({ length: 40 }, (_, i) => ({ StopPointRef: `MTA_${300000 + i}` }))
  assert.equal(slimBusTrips({ Siri: { ServiceDelivery: { StopMonitoringDelivery: [{ MonitoredStopVisit: [visit(many)] }] } } })[0].onward.length, 30)
  assert.deepEqual(slimBusTrips({}), [])
})

test('asks Bus Time for onward calls', async (t) => {
  const asked = []
  t.mock.method(globalThis, 'fetch', async (url) => {
    asked.push(new URL(url))
    return new Response(JSON.stringify({ Siri: { ServiceDelivery: { StopMonitoringDelivery: [{ MonitoredStopVisit: [visit(null)] }] } } }))
  })
  const response = await worker.fetch(new Request('https://relay.example/v1/bus/307026'), { BUS_KEY: 'test-key' })
  assert.equal(response.status, 200)
  assert.equal((await response.json())[0].trip, 'FP_D6-Weekday-SDon-108300_B46_602')
  assert.equal(asked[0].searchParams.get('StopMonitoringDetailLevel'), 'calls')
  assert.equal(asked[0].searchParams.get('MaximumNumberOfCallsOnwards'), '30')
  assert.equal(asked[0].searchParams.get('MonitoringRef'), '307026')
})

test('alerts carry until', async (t) => {
  const feed = { entity: [alert(10, 20, ['L'], 'Ends'), alert(10, undefined, ['G'], 'Open'), alert(30, 40, ['A'], 'Later'),
    { alert: { ...alert(5, 8, ['C'], 'Two periods').alert, active_period: [{ start: 5, end: 8 }, { start: 12, end: 50 }] } }] }
  assert.deepEqual(timedAlerts(feed, 15), [
    { routes: ['L'], header: 'Ends', kind: 'Delays', until: 20 }, { routes: ['G'], header: 'Open', kind: 'Delays' },
    { routes: ['C'], header: 'Two periods', kind: 'Delays', until: 50 }])
  assert.deepEqual(timedAlerts(feed, 15).map(({ until, ...rest }) => rest), slimAlerts(feed, 15))
  const now = Date.now() / 1000
  const live = { entity: [alert(now - 10, now + 600, ['L'], 'Soon over')] }
  t.mock.method(globalThis, 'fetch', async () => new Response(JSON.stringify(live)))
  const served = await (await worker.fetch(new Request('https://relay.example/v1/alerts'), {})).json()
  assert.equal(served[0].until, live.entity[0].alert.active_period[0].end)
})
