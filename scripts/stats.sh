#!/bin/bash
# Shows how Corral is spreading: visits to the website, Terminal installs and downloads, by day.
# It reads what Cloudflare and GitHub count anyway. The app sends nothing.
#
#   scripts/stats.sh          the last 7 days
#   scripts/stats.sh 14       the last 14 days
#
# Needs `gh`, signed in, and a `cf` login for the Cloudflare account that has the domain
# (CORRAL_CF_PROFILE names its profile).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
days="${1:-7}"
cf() { "$root/site/node_modules/.bin/cf" "$@" --profile "${CORRAL_CF_PROFILE:-personal}"; }
zone="$(cf zones list --name noahpham.me 2>/dev/null | jq -r '.[0].id')"

# Most bots never load the page's script, and Corral is for Macs. Updates run the installer
# that's inside the app, so /install is people installing by hand.
by_day() {
  cf sql query "SELECT toDate(timestamp) AS day, SUM(sampleInterval) AS n FROM events.httpRequests WHERE clientRequestHttpHost = 'corral.noahpham.me' AND $1 GROUP BY day ORDER BY day LIMIT 100" \
    --scope-zone "$zone" --time-since "$(date -u -v-"$days"d +%FT%TZ)" --time-until "$(date -u +%FT%TZ)" \
    | jq -r --arg what "$2" '.data[] | "\(.day[:10]) \($what) \(.n)"'
}

{
  by_day "clientRequestPath LIKE '/assets/%.js' AND edgeResponseStatus = 200 AND userAgent LIKE '%Macintosh%'" visits
  by_day "clientRequestPath = '/install' AND userAgent LIKE 'curl/%'" installs
  gh api "repos/noah-pham/corral/contents/downloads.csv?ref=stats" --jq .content | base64 -d \
    | awk -F, 'NR > 1 { print $1, "downloads", $2 }' | tail -n "$days"
} | sort | awk '
  !($1 in seen) { seen[$1] = 1; order[++count] = $1 }
  { value[$1, $2] = $3 }
  END {
    printf "%-12s %12s %18s %18s\n", "Day (UTC)", "Mac visits", "Terminal installs", "Downloads so far"
    for (i = 1; i <= count; i++) { day = order[i]; printf "%-12s %12s %18s %18s\n", day, value[day, "visits"] + 0, value[day, "installs"] + 0, value[day, "downloads"] }
  }'
