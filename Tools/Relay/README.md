# Coast transit relay

A Cloudflare Worker that passes MTA train times, alerts and schedules to Coast. It is optional: without a relay, Plan shows scheduled times. Each rider deploys their own relay to their own Cloudflare account; this source names no deployed relay. The free plan is enough for one rider.

1. Sign up at cloudflare.com, then run `npx wrangler login`.
2. Optional, for live buses: request a free key at <https://register.developer.obanyc.com>. From this folder, run `npx wrangler secret put BUS_KEY` and paste it. Skip this and buses use the schedule.
3. Run `./refresh.sh`. It needs Node 22.19 or newer. It builds the current schedules and deploys. Wrangler prints the address.
4. Put that address in `CoastTransitRelay` in `project.yml`, run `xcodegen generate` and rebuild.

Run `./refresh.sh` weekly. MTA schedules change, and the app picks up new ones within a day. The generated `public/schedule/` output stays out of git.

Test: `node --test worker.test.mjs`
