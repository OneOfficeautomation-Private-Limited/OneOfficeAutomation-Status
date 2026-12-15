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

cert_secs() { # <host>: seconds until the certificate expires, negative once expired (empty when it cannot be read)
  local end
  end="$(timeout 15 openssl s_client -servername "$1" -connect "$1:443" </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
  [ -n "$end" ] || return 0
  echo $(( $(date -d "$end" +%s) - $(date +%s) ))
}

cert_problem() { # <host> <seconds left>: prints what is wrong with the certificate (nothing when it is fine)
  local days=$(( $2 / 86400 ))
  if [ "$2" -le 0 ]; then
    if [ "$days" -eq 0 ]; then echo "certificate of $1 expired less than a day ago"
    else echo "certificate of $1 expired $(( -days )) day(s) ago"; fi
  elif [ "$days" -lt "$CERT_MIN_DAYS" ]; then
    if [ "$days" -eq 0 ]; then echo "certificate of $1 expires in less than a day"
    else echo "certificate of $1 expires in $days day(s)"; fi
  fi
}

run_all() { # prints one line per failure: name|detail
  local line name url codes text code secs problem host
  # "|| [ -n ... ]" keeps a last line that has no final new line; a trailing CR (file saved on Windows) is dropped.
  while IFS= read -r line || [ -n "$line" ]; do
    read -r name url codes text <<< "${line%$'\r'}"
    [ -z "${name:-}" ] || [ "${name:0:1}" = "#" ] && continue
    code="$(probe "$url" "$codes" "$text")" || echo "$name|$url answered $code (wanted $codes${text:+ with \"$text\"})"
  done < "$HERE/checks.txt"
  while IFS= read -r line || [ -n "$line" ]; do
    read -r host <<< "${line%$'\r'}"
    [ -z "${host:-}" ] || [ "${host:0:1}" = "#" ] && continue
    secs="$(cert_secs "$host")"
    if [ -z "$secs" ]; then echo "cert:$host|certificate of $host could not be read"; continue; fi
    problem="$(cert_problem "$host" "$secs")"
    [ -z "$problem" ] || echo "cert:$host|$problem"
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
