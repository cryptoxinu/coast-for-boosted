// node --test Tools/Relay/worker.test.mjs
import assert from 'node:assert/strict'
import { test } from 'node:test'
import worker, { slimAlerts, slimBuses } from './worker.js'

const alert = (start, end, routes, header) => ({ alert: {
  active_period: [{ start, end }], informed_entity: routes.map((route_id) => ({ route_id })),
  header_text: { translation: [{ language: 'en-html', text: '<p>no</p>' }, { language: 'en', text: header }] },
  'transit_realtime.mercury_alert': { alert_type: 'Delays' } } })

test('keeps only alerts in effect', () => {
  const feed = { entity: [alert(10, 20, ['L', 'L'], 'L trains\nare delayed'), alert(30, 40, ['A'], 'Later'), alert(10, undefined, ['G'], 'Open')] }
  assert.deepEqual(slimAlerts(feed, 15), [
    { routes: ['L'], header: 'L trains are delayed', kind: 'Delays' }, { routes: ['G'], header: 'Open', kind: 'Delays' }])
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
  for (const path of ['/', '/v1/subway/other', '/v1/bus/12;key', '/v2/alerts', '/v1/schedule/x.json']) assert.equal((await get(path)).status, 404, path)
  assert.equal((await get('/v1/bus/308214')).status, 503)
  assert.equal((await get('/v1/alerts', { method: 'POST' })).status, 405)
})

test('turns away an address over its limit', async () => {
  const env = { LIMIT: { limit: async ({ key }) => ({ success: key !== '203.0.113.9' }) } }
  const get = (ip) => worker.fetch(new Request('https://relay.example/v1/nope', { headers: { 'cf-connecting-ip': ip } }), env)
  assert.equal((await get('203.0.113.9')).status, 429)
  assert.equal((await get('198.51.100.1')).status, 404)
})
