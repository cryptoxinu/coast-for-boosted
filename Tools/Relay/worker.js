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

export function slimAlerts(feed, now) {
  return (feed.entity ?? []).flatMap(({ alert }) => {
    const active = (alert?.active_period ?? []).find((p) => (p.start ?? 0) <= now && (p.end ?? Infinity) > now)
    const routes = [...new Set((alert?.informed_entity ?? []).map((e) => e.route_id).filter(Boolean))]
    const header = text(alert?.header_text).replace(/\s+/g, ' ').trim()
    if (!active || !routes.length || !header) return []
    return [{ routes, header, kind: alert['transit_realtime.mercury_alert']?.alert_type ?? '' }]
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
      return feed.ok ? json(slimAlerts(await feed.json(), Date.now() / 1000), 60) : fail(502)
    }
    if (kind === 'bus' && /^\d{4,7}$/.test(name ?? '')) {
      if (!env.BUS_KEY) return fail(503)
      const query = new URLSearchParams({ key: env.BUS_KEY, version: '2', OperatorRef: 'MTA', MonitoringRef: name, MaximumStopVisits: '20' })
      const feed = await load(`${BUS}?${query}`, 20)
      return feed.ok ? json(slimBuses(await feed.json()), 20) : fail(502)
    }
    if (kind === 'schedule' && ['PlanSubway.json', 'PlanBus.json'].includes(name)) {
      return env.ASSETS.fetch(new Request(new URL(`/schedule/${name}`, request.url), request))
    }
    return fail(404)
  }
}
