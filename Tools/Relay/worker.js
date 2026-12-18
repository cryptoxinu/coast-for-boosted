// Serves MTA data to Coast. The MTA's terms ask apps to read from their own server, not the MTA's,
// and the bus key has to stay out of the app. Nothing about the rider is stored or logged.

const FEEDS = new Set(['gtfs', 'gtfs-ace', 'gtfs-bdfm', 'gtfs-g', 'gtfs-jz', 'gtfs-nqrw', 'gtfs-l', 'gtfs-si'])
const MTA = 'https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/'
const BUS = 'https://bustime-classic.mta.info/api/siri/stop-monitoring.json'

const json = (value, seconds) => new Response(JSON.stringify(value), {
  headers: { 'content-type': 'application/json', 'cache-control': `public, max-age=${seconds}` }
})
const fail = (status) => new Response(null, { status })
const load = (url, seconds) => fetch(url, { cf: { cacheTtl: seconds, cacheEverything: true } })
const text = (value) => (value?.translation ?? []).find((t) => t.language === 'en')?.text ?? value?.translation?.[0]?.text ?? ''

// The design caps an alert's station list. Past it the alert counts line-wide, never as a cut list that hides stations.
const MOST_STOPS = 50
const station = (stop) => stop?.replace(/^(\w{3})[NS]$/, '$1')
// MTA's direction_id 0 runs to the N platforms and 1 to the S ones. A platform stop_id says it too.
const way = (e) => (e.direction_id === 0 ? 'N' : e.direction_id === 1 ? 'S' : /^\w{3}([NS])$/.exec(e.stop_id ?? '')?.[1] ?? null)

// Stations the alert names, without the platform's N or S, so the app can tell whether a ride's stops are affected.
// `ways` names the stations where every selector gives one direction, so the other direction there is unaffected.
// Both are left out when the feed doesn't say, so older app builds see the same fields as before.
export function slimAlerts(feed, now) {
  return (feed.entity ?? []).flatMap(({ alert }) => {
    const active = (alert?.active_period ?? []).find((p) => (p.start ?? 0) <= now && (p.end ?? Infinity) > now)
    const entities = alert?.informed_entity ?? []
    const routes = [...new Set(entities.map((e) => e.route_id).filter(Boolean))]
    const header = text(alert?.header_text).replace(/\s+/g, ' ').trim()
    if (!active || !routes.length || !header) return []
    const directions = new Map()
    for (const e of entities) {
      const name = station(e.stop_id)
      if (name) directions.set(name, (directions.get(name) ?? new Set()).add(way(e)))
    }
    const stops = directions.size <= MOST_STOPS ? [...directions.keys()] : []
    const ways = !stops.length ? {} : Object.fromEntries([...directions].filter(([, d]) => d.size === 1 && !d.has(null)).map(([name, d]) => [name, [...d][0]]))
    return [{ routes, header, kind: alert['transit_realtime.mercury_alert']?.alert_type ?? '',
      ...(stops.length ? { stops } : {}), ...(Object.keys(ways).length ? { ways } : {}) }]
  })
}

export function slimBuses(feed) {
  const visits = feed?.Siri?.ServiceDelivery?.StopMonitoringDelivery?.[0]?.MonitoredStopVisit ?? []
  const one = (value) => (Array.isArray(value) ? value[0] : value) ?? ''
  return visits.flatMap(({ MonitoredVehicleJourney: bus }) => {
    const time = Date.parse(bus?.MonitoredCall?.ExpectedDepartureTime ?? bus?.MonitoredCall?.ExpectedArrivalTime ?? '')
    const line = one(bus?.PublishedLineName)
    return time && line ? [{ line, to: one(bus.DestinationName), at: Math.round(time / 1000) }] : []
  })
}

// One visit at a time through slimBuses, so its rules stay in one place, plus the run's trip, direction and
// its onward calls in feed order. MTA's example OnwardCall has no time, and its docs say the first may come
// before the monitored stop, so `at` is optional and the app finds the stops it needs. Old builds ignore all three.
export function slimBusTrips(feed) {
  const visits = feed?.Siri?.ServiceDelivery?.StopMonitoringDelivery?.[0]?.MonitoredStopVisit ?? []
  const wrap = (visit) => ({ Siri: { ServiceDelivery: { StopMonitoringDelivery: [{ MonitoredStopVisit: [visit] }] } } })
  return visits.flatMap((visit) => slimBuses(wrap(visit)).map((slim) => ({ ...slim, ...busRun(visit?.MonitoredVehicleJourney) })))
}

const first = (value) => (Array.isArray(value) ? value[0] : value)
const ONWARD_LIMIT = 30

function busRun(bus) {
  const trip = String(first(bus?.FramedVehicleJourneyRef?.DatedVehicleJourneyRef) ?? '').replace(/^(MTA NYCT|MTABC)_/, '')
  const dir = String(first(bus?.DirectionRef) ?? '')
  const onward = (bus?.OnwardCalls?.OnwardCall ?? []).flatMap((call) => {
    const stop = String(first(call?.StopPointRef) ?? '').replace(/^MTA_/, '')
    const time = Date.parse(call?.ExpectedArrivalTime ?? call?.ExpectedDepartureTime ?? '')
    return stop ? [{ stop, ...(time ? { at: Math.round(time / 1000) } : {}) }] : []
  }).slice(0, ONWARD_LIMIT)
  return { ...(trip ? { trip } : {}), ...(dir ? { dir } : {}), ...(onward.length ? { onward } : {}) }
}

// Each alert as slimAlerts keeps it, plus `until`: the end of the period in effect, when the feed gives one.
export function timedAlerts(feed, now) {
  return (feed.entity ?? []).flatMap((entity) => slimAlerts({ entity: [entity] }, now).map((alert) => {
    const end = (entity.alert?.active_period ?? []).find((p) => (p.start ?? 0) <= now && (p.end ?? Infinity) > now)?.end
    return end ? { ...alert, until: end } : alert
  }))
}

export default {
  async fetch(request, env) {
    if (request.method !== 'GET') return fail(405)
    if (env.LIMIT) {
      const { success } = await env.LIMIT.limit({ key: request.headers.get('cf-connecting-ip') ?? 'unknown' })
      if (!success) return fail(429)
    }
    const [version, kind, name] = new URL(request.url).pathname.split('/').filter(Boolean)
    if (version !== 'v1') return fail(404)

    if (kind === 'subway' && FEEDS.has(name)) {
      const feed = await load(MTA + 'nyct%2F' + name, 15)
      if (!feed.ok) return fail(502)
      return new Response(feed.body, { headers: { 'content-type': 'application/x-protobuf', 'cache-control': 'public, max-age=15' } })
    }
    if (kind === 'alerts') {
      const feed = await load(MTA + 'camsys%2Fsubway-alerts.json', 60)
      return feed.ok ? json(timedAlerts(await feed.json(), Date.now() / 1000), 60) : fail(502)
    }
    if (kind === 'bus' && /^\d{4,7}$/.test(name ?? '')) {
      if (!env.BUS_KEY) return fail(503)
      const query = new URLSearchParams({ key: env.BUS_KEY, version: '2', OperatorRef: 'MTA', MonitoringRef: name, MaximumStopVisits: '20',
        StopMonitoringDetailLevel: 'calls', MaximumNumberOfCallsOnwards: String(ONWARD_LIMIT) })
      const feed = await load(`${BUS}?${query}`, 20)
      return feed.ok ? json(slimBusTrips(await feed.json()), 20) : fail(502)
    }
    // Legacy: build 19's schedule files (legacy_schedule.py). Remove after build 20 ships.
    if (env.ASSETS && kind === 'schedule' && ['PlanSubway.json', 'PlanBus.json'].includes(name)) {
      return env.ASSETS.fetch(new Request(new URL(`/schedule/${name}`, request.url), request))
    }
    return fail(404)
  }
}
