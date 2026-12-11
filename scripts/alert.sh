#!/usr/bin/env bash
# One open issue (label "outage") per outage. FAILED=true: open it, or add a comment only when the list of failures
# changed (so a long outage does not send a mail every 10 minutes). FAILED=false: close an open one with a note.
set -euo pipefail

REPORT="${REPORT:-report.md}"
gh label create outage --color d73a4a --description "A site or certificate check is failing" >/dev/null 2>&1 || true
open="$(gh issue list --label outage --state open --json number --jq '.[0].number // empty')"

if [ "${FAILED:-false}" = true ]; then
  summary="$(grep '^- ' "$REPORT" | sed 's/^- \*\*\([^*]*\)\*\*.*/\1/' | sort | tr '\n' ' ')"
  if [ -z "$open" ]; then
    gh issue create --label outage --title "Down: ${summary% }" --body-file "$REPORT"
  else
    last="$(gh issue view "$open" --json title,comments --jq '[.title] + [.comments[].body] | last')"
    if ! printf '%s' "$last" | grep -qF -- "${summary% }"; then
      gh issue comment "$open" --body "$(printf 'Now failing: %s\n\n%s' "${summary% }" "$(cat "$REPORT")")"
    fi
  fi
elif [ -n "$open" ]; then
  gh issue close "$open" --comment "$(cat "$REPORT") Everything is back up."
fi
