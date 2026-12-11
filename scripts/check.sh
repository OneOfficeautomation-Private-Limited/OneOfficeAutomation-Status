#!/usr/bin/env bash
# Runs every check in checks.txt and certs.txt. A failed check is tried again after RETRY_WAIT seconds (default 60)
# so a short blip does not raise an alarm. Writes a Markdown report to $REPORT (default report.md) and exits 1 when
# anything is still down. Needs curl and openssl only.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
REPORT="${REPORT:-report.md}"
RETRY_WAIT="${RETRY_WAIT:-60}"
CERT_MIN_DAYS="${CERT_MIN_DAYS:-14}"
BODY="$(mktemp)"; trap 'rm -f "$BODY"' EXIT

probe() { # <url> <codes> [text]: prints the status code; returns 0 when up
  local code
  code="$(curl -s -o "$BODY" -w '%{http_code}' --max-time 20 -A 'OOA-uptime-check' "$1" || true)"
  echo "$code"
  [[ "|$2|" == *"|$code|"* ]] || return 1
  [ -z "${3:-}" ] || grep -qF -- "$3" "$BODY"
}

cert_days() { # <host>: days until the certificate expires (empty when it cannot be read)
  local end
  end="$(timeout 15 openssl s_client -servername "$1" -connect "$1:443" </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
  [ -n "$end" ] || return 0
  echo $(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
}

run_all() { # prints one line per failure: name|detail
  local name url codes text code days host
  while read -r name url codes text; do
    [ -z "${name:-}" ] || [ "${name:0:1}" = "#" ] && continue
    code="$(probe "$url" "$codes" "$text")" || echo "$name|$url answered $code (wanted $codes${text:+ with \"$text\"})"
  done < "$HERE/checks.txt"
  while read -r host; do
    [ -z "${host:-}" ] || [ "${host:0:1}" = "#" ] && continue
    days="$(cert_days "$host")"
    if [ -z "$days" ]; then echo "cert:$host|certificate of $host could not be read";
    elif [ "$days" -lt "$CERT_MIN_DAYS" ]; then echo "cert:$host|certificate of $host expires in $days day(s)"; fi
  done < "$HERE/certs.txt"
}

first="$(run_all)"
if [ -n "$first" ]; then
  echo "Something failed; trying again in ${RETRY_WAIT}s:"; echo "$first"
  sleep "$RETRY_WAIT"
  final="$(run_all)"
else
  final=""
fi

now="$(date -u '+%Y-%m-%d %H:%M UTC')"
if [ -z "$final" ]; then
  echo "All checks passed ($now)."
  printf 'All checks passed at %s.\n' "$now" > "$REPORT"
  exit 0
fi
{
  printf 'Still failing at %s (after a retry %ss later):\n\n' "$now" "$RETRY_WAIT"
  printf '%s\n' "$final" | while IFS='|' read -r name detail; do printf -- '- **%s**: %s\n' "$name" "$detail"; done
} > "$REPORT"
cat "$REPORT"
exit 1
