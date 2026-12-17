#!/bin/zsh
# Rebuilds the MTA schedules and publishes them with the relay. Run weekly, and before a schedule expires.
set -euo pipefail
here=${0:A:h}
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
python3 -B "$here/../PlanData/build.py" "$cache" "$here/public/schedule" PlanSubway PlanBus
cd "$here" && npx wrangler deploy
