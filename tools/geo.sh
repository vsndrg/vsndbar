#!/usr/bin/env bash
# Public-IP location lookup, matching Sources/Net.swift and Config.geo*.
# Requires curl and jq. Usage: ./tools/geo.sh [--json]
set -euo pipefail

usage() {
  printf 'Usage: geo.sh [--json]\nLook up the public IP location (the VPN exit when routed through a VPN).\n'
}

mode=text
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --json) mode=json ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac
if (( $# > 1 )); then
  usage >&2
  exit 2
fi

for dependency in curl jq; do
  if ! command -v "$dependency" >/dev/null 2>&1; then
    printf 'Required command not found: %s\n' "$dependency" >&2
    exit 1
  fi
done

services=(
  'https://api.ip.sb/geoip'
  'https://ipwho.is/'
  'https://get.geojs.io/v1/ip/geo.json'
)

# Initial attempt, then retries after 3 and 10 seconds, as in the bar.
for delay in 0 3 10; do
  if (( delay > 0 )); then sleep "$delay"; fi
  for service in "${services[@]}"; do
    if ! response=$(curl --disable --fail --silent --show-error \
      --connect-timeout 5 --max-time 5 --proto '=https' \
      --write-out $'\n%{http_code}' "$service" 2>/dev/null); then
      continue
    fi
    [[ ${response##*$'\n'} == 200 ]] || continue
    if ! location=$(printf '%s' "${response%$'\n'*}" | jq -ce '
      select(type == "object")
      | select(.success != false)
      | select(.ip | type == "string")
      | select(.country_code | type == "string" and length == 2)
      | {
          ip: .ip,
          city: (if (.city | type) == "string" then .city else "" end),
          country: .country_code,
          country_name: (if (.country | type) == "string" then .country else .country_code end),
          provider: ([.isp, .connection.isp?, .organization_name]
                     | map(select(type == "string")) | .[0] // "")
        }
    ' 2>/dev/null); then
      continue
    fi

    if [[ $mode == json ]]; then
      printf '%s\n' "$location" | jq 'del(.country_name)'
    else
      printf '%s\n' "$location" | jq -r '
        (.country | ascii_upcase | explode | map(. + 127397) | implode) as $flag
        | "\($flag) \(if .city == "" then .country_name else .city end)",
          "Country: \(.country_name)",
          "IP: \(.ip)",
          (if .provider == "" then empty else "Provider: \(.provider)" end)
      '
    fi
    exit 0
  done
done

printf 'Location unavailable: all services failed after retries.\n' >&2
exit 1
