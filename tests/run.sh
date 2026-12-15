#!/usr/bin/env bash
# Tests for scripts/check.sh and scripts/alert.sh. Plain bash, no extra tools, no network:
# fake curl, openssl, date, sleep and gh (tests/fakes) come first on PATH, so nothing reaches a real site or GitHub.
# Each test gets its own folder with a copy of the scripts and its own checks.txt / certs.txt.
# Run: bash tests/run.sh   (exit 0 when every test passes; "todo" tests are known problems and do not fail the run)
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAKES="$ROOT/tests/fakes"
REAL_DATE="$(command -v date)"; export REAL_DATE
export FAKE_NOW="$("$REAL_DATE" -u -d '2026-12-15 00:00:00' +%s)"
export LC_ALL=C
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

passed=0; failed=0; todo=0; failures=""

# ---- helpers ------------------------------------------------------------------------------------------------------

new_sandbox() { # fresh folder: scripts copied in, empty checks/certs, empty fake state
  SB="$WORK/t$((passed + failed + todo))"
  mkdir -p "$SB/scripts" "$SB/fake/http" "$SB/fake/certs"
  cp "$ROOT/scripts/check.sh" "$ROOT/scripts/alert.sh" "$SB/scripts/"
  : > "$SB/checks.txt"; : > "$SB/certs.txt"
  export FAKE_DIR="$SB/fake"
  unset FAKE_GH_OPEN FAKE_GH_LAST FAKE_GH_LABEL_RC FAILED
}

respond() { # <url> <code|timeout> [body] [call number]: what the fake curl answers for this address
  local key; key="$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"
  printf '%s\n%s\n' "$2" "${3:-}" > "$FAKE_DIR/http/$key${4:+.$4}"
}

cert_in() { # <host> <days> : certificate of <host> ends <days> days (and one hour) after "now"
  local end=$(( FAKE_NOW + $2 * 86400 + ($2 < 0 ? -3600 : 3600) ))
  "$REAL_DATE" -u -d "@$end" '+%b %e %H:%M:%S %Y GMT' > "$FAKE_DIR/certs/$1"
}

run_check() { # runs check.sh in the sandbox; sets OUT (stdout+stderr), RC, REPORT_TEXT
  OUT="$(cd "$SB" && PATH="$FAKES:$PATH" RETRY_WAIT="${RETRY_WAIT:-7}" bash scripts/check.sh 2>&1)"; RC=$?
  REPORT_TEXT="$(cat "$SB/report.md" 2>/dev/null)"
}

run_alert() { # [report text]: runs alert.sh in the sandbox with GitHub cut off; sets OUT, RC, GH_LOG
  [ $# -eq 0 ] || printf '%s\n' "$1" > "$SB/report.md"
  OUT="$(cd "$SB" && PATH="$FAKES:$PATH" GH_TOKEN="" GH_HOST="github.invalid" bash scripts/alert.sh 2>&1)"; RC=$?
  GH_LOG="$(cat "$FAKE_DIR/gh.log" 2>/dev/null)"
}

fail() { CUR_FAIL="${CUR_FAIL}    $*"$'\n'; }
eq()       { [ "$1" = "$2" ] || fail "$3: expected [$2], got [$1]"; }
has()      { [[ "$1" == *"$2"* ]] || fail "$3: expected to contain [$2], got [$1]"; }
lacks()    { [[ "$1" != *"$2"* ]] || fail "$3: expected not to contain [$2], got [$1]"; }
lines_of() { if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | grep -c ''; fi; }

t() { # <name> <function> [todo reason]: runs one test
  CUR_FAIL=""; new_sandbox; "$2"
  if [ -n "${3:-}" ]; then
    todo=$((todo + 1))
    if [ -n "$CUR_FAIL" ]; then echo "todo  $1  ($3)"; else echo "todo  $1  ($3) -- now passes, remove the todo"; fi
  elif [ -z "$CUR_FAIL" ]; then passed=$((passed + 1)); echo "ok    $1"
  else failed=$((failed + 1)); echo "FAIL  $1"; printf '%s' "$CUR_FAIL"; failures="$failures  $1"$'\n'
  fi
}

# ---- safety: the fakes are the ones used ----------------------------------------------------------------------------

test_fakes_shadow_real_tools() {
  local c; for c in curl openssl date sleep gh; do
    eq "$(PATH="$FAKES:$PATH" command -v "$c")" "$FAKES/$c" "$c comes from tests/fakes"
  done
}

# ---- check.sh: sites ----------------------------------------------------------------------------------------------

test_site_up() {
  echo "site https://a.example/ 200" > "$SB/checks.txt"
  respond https://a.example/ 200 "hello"
  run_check
  eq "$RC" 0 "exit code"; has "$OUT" "All checks passed (2026-12-15 00:00 UTC)." "output"
  eq "$REPORT_TEXT" "All checks passed at 2026-12-15 00:00 UTC." "report"
  [ ! -s "$FAKE_DIR/sleep.log" ] || fail "no retry wait when everything is up"
}

test_site_up_with_one_of_several_codes() {
  echo "gated https://g.example/x 200|401" > "$SB/checks.txt"
  respond https://g.example/x 401
  run_check
  eq "$RC" 0 "401 counts as up when 200|401 is listed"
}

test_site_up_with_required_text() {
  printf '%s\n' 'health https://h.example/api 200 "ok":true' > "$SB/checks.txt"
  respond https://h.example/api 200 '{"ok":true,"db":"up"}'
  run_check
  eq "$RC" 0 "exit code"
}

test_site_down() {
  echo "site https://down.example/ 200" > "$SB/checks.txt"
  run_check   # no answer: like a host that cannot be reached
  eq "$RC" 1 "exit code"
  has "$OUT" "Something failed; trying again in 7s:" "first failure announced"
  has "$REPORT_TEXT" "Still failing at 2026-12-15 00:00 UTC (after a retry 7s later):" "report heading"
  has "$REPORT_TEXT" '- **site**: https://down.example/ answered 000 (wanted 200)' "report line"
  eq "$(cat "$FAKE_DIR/sleep.log")" 7 "waited RETRY_WAIT before the retry"
  eq "$(grep -c '' "$FAKE_DIR/curl.log")" 2 "asked twice (first try + retry)"
}

test_site_timeout() {
  echo "slow https://slow.example/ 200" > "$SB/checks.txt"
  respond https://slow.example/ timeout
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **slow**: https://slow.example/ answered 000 (wanted 200)' "report line"
}

test_site_wrong_status_code() {
  echo "site https://a.example/ 200" > "$SB/checks.txt"
  respond https://a.example/ 503 "maintenance"
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **site**: https://a.example/ answered 503 (wanted 200)' "report line"
}

test_site_missing_required_text() {
  printf '%s\n' 'health https://h.example/api 200 "ok":true' > "$SB/checks.txt"
  respond https://h.example/api 200 '{"ok":false}'
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **health**: https://h.example/api answered 200 (wanted 200 with ""ok":true")' "report line"
}

test_site_blip_recovers_on_retry() {
  echo "site https://a.example/ 200" > "$SB/checks.txt"
  respond https://a.example/ 502 "" 1     # first call fails
  respond https://a.example/ 200 "" 2     # the retry is fine
  run_check
  eq "$RC" 0 "a short blip does not count"
  has "$OUT" "Something failed; trying again in 7s:" "retry announced"
  eq "$REPORT_TEXT" "All checks passed at 2026-12-15 00:00 UTC." "report"
}

test_only_still_failing_checks_reported() {
  printf '%s\n' "a https://a.example/ 200" "b https://b.example/ 200" > "$SB/checks.txt"
  respond https://a.example/ 500 "" 1; respond https://a.example/ 200 "" 2
  respond https://b.example/ 500
  run_check
  eq "$RC" 1 "exit code"
  lacks "$REPORT_TEXT" "**a**" "a recovered on the retry"
  has "$REPORT_TEXT" "**b**: https://b.example/ answered 500" "b still down"
}

test_every_failure_listed() {
  printf '%s\n' "a https://a.example/ 200" "b https://b.example/ 200" "c https://c.example/ 200" > "$SB/checks.txt"
  respond https://a.example/ 500; respond https://b.example/ 200; respond https://c.example/ 404
  run_check
  eq "$(printf '%s\n' "$REPORT_TEXT" | grep -c '^- ')" 2 "two failure lines"
  has "$REPORT_TEXT" "**a**" "a listed"; has "$REPORT_TEXT" "**c**" "c listed"; lacks "$REPORT_TEXT" "**b**" "b not listed"
}

test_report_path_from_env() {
  echo "site https://a.example/ 200" > "$SB/checks.txt"; respond https://a.example/ 200
  OUT="$(cd "$SB" && PATH="$FAKES:$PATH" REPORT=out/r.md bash -c 'mkdir -p out; bash scripts/check.sh' 2>&1)"; RC=$?
  eq "$RC" 0 "exit code"; [ -f "$SB/out/r.md" ] || fail "report written to \$REPORT"
  [ ! -f "$SB/report.md" ] || fail "no report.md when REPORT is set"
}

# ---- check.sh: certificates -----------------------------------------------------------------------------------------

test_cert_valid() {
  echo "ok.example" > "$SB/certs.txt"; cert_in ok.example 60
  run_check
  eq "$RC" 0 "exit code"
  eq "$(cat "$FAKE_DIR/openssl.log")" "ok.example" "certificate was looked at"
}

test_cert_exactly_at_warning_limit_is_fine() {
  echo "edge.example" > "$SB/certs.txt"; cert_in edge.example 14
  run_check
  eq "$RC" 0 "14 days left with CERT_MIN_DAYS=14 is fine"
}

test_cert_expiring_within_window() {
  echo "soon.example" > "$SB/certs.txt"; cert_in soon.example 13
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **cert:soon.example**: certificate of soon.example expires in 13 day(s)' "report line"
}

test_cert_warning_window_from_env() {
  echo "mid.example" > "$SB/certs.txt"; cert_in mid.example 20
  OUT="$(cd "$SB" && PATH="$FAKES:$PATH" RETRY_WAIT=0 CERT_MIN_DAYS=30 bash scripts/check.sh 2>&1)"; RC=$?
  eq "$RC" 1 "20 days left is too few with CERT_MIN_DAYS=30"
  has "$(cat "$SB/report.md")" "expires in 20 day(s)" "report line"
}

test_cert_expired() {
  echo "old.example" > "$SB/certs.txt"; cert_in old.example -3
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **cert:old.example**: certificate of old.example expired 3 day(s) ago' "report line"
  lacks "$REPORT_TEXT" "expires in -" "no negative day count"
}

test_cert_expired_hours_ago() {
  echo "old.example" > "$SB/certs.txt"
  "$REAL_DATE" -u -d "@$(( FAKE_NOW - 7200 ))" '+%b %e %H:%M:%S %Y GMT' > "$FAKE_DIR/certs/old.example"
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **cert:old.example**: certificate of old.example expired less than a day ago' "report line"
}

test_cert_expires_within_a_day() {
  echo "soon.example" > "$SB/certs.txt"; cert_in soon.example 0
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **cert:soon.example**: certificate of soon.example expires in less than a day' "report line"
}

test_cert_unreadable() {
  echo "nocert.example" > "$SB/certs.txt"   # fake openssl has no answer for it
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **cert:nocert.example**: certificate of nocert.example could not be read' "report line"
}

test_sites_and_certs_together() {
  echo "site https://a.example/ 200" > "$SB/checks.txt"; respond https://a.example/ 500
  printf '%s\n' good.example soon.example > "$SB/certs.txt"; cert_in good.example 90; cert_in soon.example 2
  run_check
  eq "$RC" 1 "exit code"
  eq "$(printf '%s\n' "$REPORT_TEXT" | grep -c '^- ')" 2 "site + one certificate listed"
  lacks "$REPORT_TEXT" "good.example" "good certificate not listed"
}

# ---- check.sh: odd lines in checks.txt / certs.txt ---------------------------------------------------------------------

test_comments_and_blank_lines_ignored() {
  printf '%s\n' "# a comment" "" "   " "   # indented comment" "site https://a.example/ 200" "#off https://off.example/ 200" > "$SB/checks.txt"
  printf '%s\n' "# hosts" "" "  " "ok.example" > "$SB/certs.txt"
  respond https://a.example/ 200; cert_in ok.example 60
  run_check
  eq "$RC" 0 "exit code"
  eq "$(cat "$FAKE_DIR/curl.log")" "https://a.example/" "only the real check was asked"
  eq "$(cat "$FAKE_DIR/openssl.log")" "ok.example" "only the real host was looked at"
}

test_extra_spaces_and_tabs_between_fields() {
  printf 'site\t  https://a.example/ \t 200|401   \n' > "$SB/checks.txt"
  respond https://a.example/ 401
  run_check
  eq "$RC" 0 "spaces/tabs between fields are fine"
}

test_line_without_address_is_reported_not_crashed() {
  printf '%s\n' "lonely" "site https://a.example/ 200" > "$SB/checks.txt"; respond https://a.example/ 200
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" '- **lonely**:  answered 000 (wanted )' "bad line shows up in the report"
  lacks "$REPORT_TEXT" "**site**" "the good check still runs and passes"
}

test_line_without_codes_is_reported() {
  echo "nocodes https://a.example/" > "$SB/checks.txt"; respond https://a.example/ 200
  run_check
  eq "$RC" 1 "a check with no status codes can never pass"
  has "$REPORT_TEXT" '- **nocodes**: https://a.example/ answered 200 (wanted )' "report line"
}

test_cert_line_with_extra_words_is_reported() {
  echo "ok.example extra" > "$SB/certs.txt"; cert_in ok.example 60
  run_check
  eq "$RC" 1 "exit code"
  has "$REPORT_TEXT" "certificate of ok.example extra could not be read" "whole line taken as host name"
}

test_last_line_without_newline_still_checked() {
  printf 'site https://a.example/ 200' > "$SB/checks.txt"; printf 'ok.example' > "$SB/certs.txt"
  respond https://a.example/ 500; cert_in ok.example 60
  run_check
  eq "$RC" 1 "the last line counts even without a final new line"
  has "$REPORT_TEXT" '- **site**: https://a.example/ answered 500 (wanted 200)' "last check line reported"
  eq "$(cat "$FAKE_DIR/openssl.log")" $'ok.example\nok.example' "last host line looked at (first try + retry)"
}

test_windows_line_endings_in_checks() {
  printf 'site https://a.example/ 200\r\n' > "$SB/checks.txt"; respond https://a.example/ 200
  printf 'ok.example\r\n' > "$SB/certs.txt"; cert_in ok.example 60
  run_check
  eq "$RC" 0 "files saved with Windows line endings still pass"
  eq "$(cat "$FAKE_DIR/curl.log")" "https://a.example/" "address asked without a CR"
}

test_windows_line_endings_and_no_final_newline() {
  printf '# list\r\nsite https://a.example/ 200\r\nhealth https://h.example/api 200|401 "ok":true' > "$SB/checks.txt"
  printf 'ok.example\r\nold.example' > "$SB/certs.txt"
  respond https://a.example/ 200; respond https://h.example/api 200 '{"ok":false}'
  cert_in ok.example 60; cert_in old.example -2
  run_check
  eq "$RC" 1 "exit code"
  eq "$(printf '%s\n' "$REPORT_TEXT" | grep -c '^- ')" 2 "the last line of each file is reported, nothing else"
  has "$REPORT_TEXT" '- **health**: https://h.example/api answered 200 (wanted 200|401 with ""ok":true")' "last check line, no CR"
  has "$REPORT_TEXT" '- **cert:old.example**: certificate of old.example expired 2 day(s) ago' "last host line"
  [[ "$REPORT_TEXT" != *$'\r'* ]] || fail "no CR in the report"
}

test_empty_files_pass() {
  run_check
  eq "$RC" 0 "nothing to check is a pass"
}

test_repo_checks_and_certs_parse() {
  cp "$ROOT/checks.txt" "$ROOT/certs.txt" "$SB/"
  local name url codes text host
  while read -r name url codes text; do
    [ -z "${name:-}" ] || [ "${name:0:1}" = "#" ] && continue
    respond "$url" "${codes%%|*}" "page with $text in it"
  done < "$SB/checks.txt"
  while read -r host; do
    [ -z "${host:-}" ] || [ "${host:0:1}" = "#" ] && continue
    cert_in "$host" 60
  done < "$SB/certs.txt"
  run_check
  eq "$RC" 0 "the real checks.txt and certs.txt pass when every site answers as listed"
  eq "$(grep -c '' "$FAKE_DIR/curl.log")" "$(grep -vc '^#' "$ROOT/checks.txt")" "one request per check"
  eq "$(grep -c '' "$FAKE_DIR/openssl.log")" "$(grep -vc '^#' "$ROOT/certs.txt")" "one certificate per host"
}

# ---- alert.sh -------------------------------------------------------------------------------------------------------

DOWN_REPORT='Still failing at 2026-12-15 00:00 UTC (after a retry 60s later):

- **website**: https://a.example/ answered 500 (wanted 200)
- **docs**: https://d.example/ answered 000 (wanted 200)'

test_alert_opens_issue_when_down_and_none_open() {
  export FAILED=true
  run_alert "$DOWN_REPORT"
  eq "$RC" 0 "exit code"
  has "$GH_LOG" "issue | create | --label | outage | --title | Down: docs website | --body-file | report.md" "issue opened, names sorted"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(comment\|close\)')" 0 "no comment, no close"
}

test_alert_quiet_when_same_failures_already_reported() {
  export FAILED=true FAKE_GH_OPEN=12 FAKE_GH_LAST="Down: docs website"
  run_alert "$DOWN_REPORT"
  eq "$RC" 0 "exit code"
  has "$GH_LOG" "issue | view | 12" "looked at the open issue"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(create\|comment\|close\)')" 0 "nothing sent"
}

test_alert_quiet_when_last_comment_has_same_failures() {
  export FAILED=true FAKE_GH_OPEN=12 FAKE_GH_LAST=$'Now failing: docs website\n\nStill failing ...'
  run_alert "$DOWN_REPORT"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(create\|comment\|close\)')" 0 "nothing sent"
}

test_alert_comments_when_failures_change() {
  export FAILED=true FAKE_GH_OPEN=12 FAKE_GH_LAST="Down: website"
  run_alert "$DOWN_REPORT"
  eq "$RC" 0 "exit code"
  has "$GH_LOG" 'issue | comment | 12 | --body | Now failing: docs website\n\nStill failing at' "comment added"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(create\|close\)')" 0 "no new issue, no close"
}

test_alert_comments_when_failure_name_is_part_of_old_one() {
  # was "docs-content", now "docs": the list changed, so a comment is expected
  export FAILED=true FAKE_GH_OPEN=12 FAKE_GH_LAST="Down: docs-content"
  run_alert $'Still failing:\n\n- **docs**: https://d.example/ answered 500 (wanted 200)'
  has "$GH_LOG" "issue | comment | 12" "comment added for the new failure list"
}

test_alert_comments_when_fewer_failures_than_reported() {
  # was "docs website", now only "docs": the old title contains "docs", but the list changed
  export FAILED=true FAKE_GH_OPEN=12 FAKE_GH_LAST="Down: docs website"
  run_alert $'Still failing:\n\n- **docs**: https://d.example/ answered 500 (wanted 200)'
  has "$GH_LOG" "issue | comment | 12 | --body | Now failing: docs\\n" "comment added for the shorter list"
}

test_alert_closes_open_issue_when_up() {
  export FAILED=false FAKE_GH_OPEN=12
  run_alert "All checks passed at 2026-12-15 00:00 UTC."
  eq "$RC" 0 "exit code"
  has "$GH_LOG" "issue | close | 12 | --comment | All checks passed at 2026-12-15 00:00 UTC. Everything is back up." "issue closed with a note"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(create\|comment\)')" 0 "nothing else sent"
}

test_alert_silent_when_up_and_nothing_open() {
  export FAILED=false
  run_alert "All checks passed at 2026-12-15 00:00 UTC."
  eq "$RC" 0 "exit code"
  eq "$(printf '%s\n' "$GH_LOG" | grep -c 'issue | \(create\|comment\|close\)')" 0 "nothing sent"
  eq "$(lines_of "$GH_LOG")" 2 "only the label check and the issue lookup"
}

test_alert_treats_missing_failed_as_up() {
  FAKE_GH_OPEN=7; export FAKE_GH_OPEN
  run_alert "All checks passed."
  has "$GH_LOG" "issue | close | 7" "FAILED unset counts as up"
}

test_alert_goes_on_when_label_exists() {
  export FAILED=true FAKE_GH_LABEL_RC=1
  run_alert "$DOWN_REPORT"
  eq "$RC" 0 "a failing 'label create' (label already there) does not stop the alert"
  has "$GH_LOG" "issue | create" "issue still opened"
}

test_alert_report_path_from_env() {
  export FAILED=true
  printf '%s\n' "$DOWN_REPORT" > "$SB/other.md"
  OUT="$(cd "$SB" && PATH="$FAKES:$PATH" GH_TOKEN="" GH_HOST="github.invalid" REPORT=other.md bash scripts/alert.sh 2>&1)"; RC=$?
  eq "$RC" 0 "exit code"
  has "$(cat "$FAKE_DIR/gh.log")" "--body-file | other.md" "uses \$REPORT"
}

test_check_then_alert_end_to_end() {
  printf '%s\n' "website https://a.example/ 200" > "$SB/checks.txt"; respond https://a.example/ 500
  run_check
  eq "$RC" 1 "check fails"
  export FAILED=true
  run_alert
  has "$GH_LOG" "issue | create | --label | outage | --title | Down: website | --body-file | report.md" "outage issue opened"
}

# ---- run ------------------------------------------------------------------------------------------------------------

t "the fake tools are used instead of the real ones" test_fakes_shadow_real_tools
t "check: a site that answers 200 passes and nothing is retried" test_site_up
t "check: 401 counts as up when the line allows 200|401" test_site_up_with_one_of_several_codes
t "check: a page containing the required text passes" test_site_up_with_required_text
t "check: a site that cannot be reached fails after one retry" test_site_down
t "check: a site that times out is reported as answering 000" test_site_timeout
t "check: a wrong status code is reported with the code wanted" test_site_wrong_status_code
t "check: a page without the required text fails" test_site_missing_required_text
t "check: a failure that is gone on the retry does not count" test_site_blip_recovers_on_retry
t "check: only checks still failing after the retry are reported" test_only_still_failing_checks_reported
t "check: every failing check gets its own line in the report" test_every_failure_listed
t "check: the report goes where REPORT says" test_report_path_from_env
t "check: a certificate with plenty of days left passes" test_cert_valid
t "check: a certificate with exactly 14 days left passes" test_cert_exactly_at_warning_limit_is_fine
t "check: a certificate ending within 14 days fails" test_cert_expiring_within_window
t "check: CERT_MIN_DAYS changes the warning window" test_cert_warning_window_from_env
t "check: an expired certificate fails and says how long ago" test_cert_expired
t "check: a certificate that expired hours ago says less than a day ago" test_cert_expired_hours_ago
t "check: a certificate ending within the day says less than a day" test_cert_expires_within_a_day
t "check: a certificate that cannot be read fails" test_cert_unreadable
t "check: site and certificate failures are listed together" test_sites_and_certs_together
t "check: comments and blank lines are skipped" test_comments_and_blank_lines_ignored
t "check: tabs and extra spaces between fields are fine" test_extra_spaces_and_tabs_between_fields
t "check: a line with only a name is reported, the rest still runs" test_line_without_address_is_reported_not_crashed
t "check: a line with no status codes is reported" test_line_without_codes_is_reported
t "check: a certs.txt line with extra words is reported" test_cert_line_with_extra_words_is_reported
t "check: the last line is checked even without a final new line" test_last_line_without_newline_still_checked
t "check: checks.txt/certs.txt saved with Windows line endings still work" test_windows_line_endings_in_checks
t "check: Windows line endings and no final new line together" test_windows_line_endings_and_no_final_newline
t "check: empty checks.txt and certs.txt pass" test_empty_files_pass
t "check: the repository's own checks.txt and certs.txt are read correctly" test_repo_checks_and_certs_parse
t "alert: down and no open issue opens one titled with the failures" test_alert_opens_issue_when_down_and_none_open
t "alert: still down with the same failures sends nothing" test_alert_quiet_when_same_failures_already_reported
t "alert: same failures as the last comment sends nothing" test_alert_quiet_when_last_comment_has_same_failures
t "alert: a changed list of failures adds one comment" test_alert_comments_when_failures_change
t "alert: a new failure whose name is part of the old one still adds a comment" test_alert_comments_when_failure_name_is_part_of_old_one
t "alert: a shorter list of failures still adds a comment" test_alert_comments_when_fewer_failures_than_reported
t "alert: back up with an open issue closes it with a note" test_alert_closes_open_issue_when_up
t "alert: up and no open issue sends nothing" test_alert_silent_when_up_and_nothing_open
t "alert: FAILED not set counts as up" test_alert_treats_missing_failed_as_up
t "alert: an existing outage label does not stop the alert" test_alert_goes_on_when_label_exists
t "alert: the report is read from REPORT" test_alert_report_path_from_env
t "check then alert: a down site ends in an outage issue" test_check_then_alert_end_to_end

echo
echo "$passed passed, $failed failed, $todo todo"
[ "$failed" -eq 0 ] || { printf 'Failed:\n%s' "$failures"; exit 1; }
