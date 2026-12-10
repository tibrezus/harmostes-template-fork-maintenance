#!/usr/bin/env bash
# Tests for the health record's CONSUMER (rezusforks/forgejo-monorepo#98, phase
# 3): the axes fork-health.sh emits must become an ISSUE, because a record
# nobody reads is still silence.
#
# THE CONTRACT UNDER TEST, not the transport: ONE issue per fork, force-UPDATED
# (never re-created), CLOSED when the conditions clear. That is the same
# reasoning as conflict_branch_for / #637 — a date-stamped issue per cycle is
# the daily pileup that killed the PR path.
#
# Hermetic: a PATH SHIM provides gh + curl and records EVERY call as one
# structured line (METHOD, URL, BODY — the body arrives on stdin as `-d @-`,
# so a log of the argv alone would assert on nothing). platform: forgejo (the
# live shape for our forks) + github (the mirror) + local (must stay silent).
#
# Run: bash scripts/tests/fork-alert.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }

WORK=$(mktemp -d /var/tmp/fa.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
command -v python3 >/dev/null 2>&1 || { echo "python3 required (the record builder)"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq required (the host primitives)"; exit 1; }

# ── PATH shim ───────────────────────────────────────────────────────────────
SHIM="$WORK/shim"; mkdir -p "$SHIM"
export CALLS="$WORK/calls.log"; : > "$CALLS"
cat > "$SHIM/curl" <<'SHIM'
#!/usr/bin/env bash
# one record per call: METHOD ||| URL ||| BODY(stdin; the -d @- payload)
m="GET"; u=""; d=@-
for ((i=1;i<=$#;i++)); do
  case "${!i}" in
    -X) j=$((i+1)); m="${!j}";;
    -d) j=$((i+1)); d="${!j}";;
    http*) u="${!i}";;
  esac
done
if [ "$d" = "@-" ]; then BODY=$(cat); else BODY="$d"; fi
printf '%s ||| %s ||| %s\n' "$m" "$u" "$(printf '%s' "$BODY" | tr '\n' ' ')" >> "$CALLS"
printf '%s' "${FAKE_ISSUES_JSON:-[]}"
exit "${CURL_RC:-0}"
SHIM
cat > "$SHIM/gh" <<'SHIM'
#!/usr/bin/env bash
printf 'GH ||| %s ||| %s\n' "$*" "$(printf '%s' "${GH_BODY:-}" | tr '\n' ' ')" >> "$CALLS"
printf '%s' "${FAKE_ISSUES_JSON:-[]}"
exit "${GH_RC:-0}"
SHIM
printf '#!/bin/sh\nexit 0\n' > "$SHIM/sleep"
chmod +x "$SHIM/curl" "$SHIM/gh" "$SHIM/sleep"
export PATH="$SHIM:$PATH"

# ── the lib's dynamic-scope contract (what its callers define) ──────────────
cd "$ROOT" || exit 1
export FORK_NAME=forgejo-e2e
export FORK_URL="https://git.example.invalid/rezusforks/forgejo-e2e"
export FORGEJO_API="https://git.example.invalid/api/v1"
export FORK_TOKEN="test-token"
DEF="$WORK/def.yaml"
printf 'fork:\n  platform: forgejo\n  url: %s\n' "$FORK_URL" > "$DEF"
export DEF_FILE="$DEF"
source scripts/git-host.sh   # real host resolution, not a stub
source scripts/fork-health.sh # for the exported-globals contract
source scripts/fork-alert.sh
# exported so the composition scenario (9b) can run them in a subshell the
# way the real walk does — sync-fork.sh runs them in ITS OWN process.
export -f fork_alert_apply fork_alert_open fork_alert_close fork_alert_conditions fork_alert_state_json fork_alert_issue_find fork_alert_title_prefix host_issue_create host_issue_update host_issue_close host_issue_supersede host_issue_url host_label_create host_platform host_owner_repo fork_health_emit_json 2>/dev/null || true

# reset_axes / set_axes: EXPORTED on purpose — fork-health.sh's own reset
# exports these, and the record builder reads them through python3's
# environment. A test that set them unexported would exercise a shape the
# emitter never produces.
reset_axes() { fork_health_reset; }
set_axes() { local kv; for kv in "$@"; do export "$kv"; done; }

calls() { cat "$CALLS"; }
n_calls() { local pat="$1"; grep -cE -- "$pat" "$CALLS" 2>/dev/null || true; }
clear_calls() { : > "$CALLS"; }

# ── 1. vocabulary: WHICH states are conditions, and which are NOT ──────────
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=not-configured
[ -z "$(fork_alert_conditions)" ] && ok "not-configured lockstep: no condition (an opted-out def cannot false-alarm)" || fail "not-configured raised a condition"
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=unknown
[ -z "$(fork_alert_conditions)" ] && ok "unknown lockstep: no condition (a registry outage is never drift)" || fail "unknown raised a condition"
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=lockstep FORK_HEALTH_LAG_IDENTITY_STATE=behind FORK_HEALTH_LAG_IDENTITY=v17.0.1 FORK_HEALTH_LAG_REMOTE_LATEST=v17.0.2
[ -z "$(fork_alert_conditions)" ] && ok "plain lag with in-step lockstep: no condition (a weekly sync EXISTS to be behind)" || fail "plain lag alarmed: '$(fork_alert_conditions)'"
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead FORK_HEALTH_LOCKSTEP_VENDORED=v17.0.1-rezus.2 FORK_HEALTH_LOCKSTEP_FLEET=18.0.0-dev.000001
C="$(fork_alert_conditions)"
case "$C" in *lockstep-fleet-ahead*) ok "fleet-ahead (the pin runs an identity the fork does not ship) IS a condition ($C)";; *) fail "fleet-ahead not a condition: '$C'";; esac
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead
C="$(fork_alert_conditions)"
case "$C" in *lockstep-fleet-ahead*) ok "the pre-split 'mismatch' status STILL alerts (records already stored on live attempts)";; *) fail "legacy mismatch stopped alerting: '$C'";; esac
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-behind
C="$(fork_alert_conditions)"
[ -z "$C" ] && ok "fleet-behind is NOT an alarm (the policy catches up on its own cadence; check-fork-lockstep.sh refuses a permanently frozen pin at MR time)" || fail "a transient policy lag alarmed: '$C'"
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=unreleased-pending FORK_HEALTH_LAG_IDENTITY_STATE=behind
C="$(fork_alert_conditions)"
case "$C" in *unreleased-pending*) ok "unreleased-pending IS a condition ($C)";; *) fail "unreleased-pending not a condition: '$C'";; esac
reset_axes; set_axes 'FORK_HEALTH_DRIFT_LOST=["services/pull/merge.go"]' FORK_HEALTH_DRIFT_PATCH_COUNT=3
C="$(fork_alert_conditions)"
case "$C" in *patch-signature-lost*) ok "lost patch signature IS a condition ($C)";; *) fail "drift not a condition: '$C'";; esac

# ── 2. THE ACCEPTANCE LINE: an induced mismatch alerts IN THE SAME CYCLE ───
# "raises an alert within one cycle" = in the cycle that computed it, not
# "eventually". Asserted on the CALLS the engine makes AND on the evidence
# the body carries — an alert that does not name the two tags that made it a
# mismatch would not be actionable.
clear_calls
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead FORK_HEALTH_LOCKSTEP_VENDORED=v17.0.1-rezus.2 FORK_HEALTH_LOCKSTEP_FLEET=18.0.0-dev.000001 FORK_HEALTH_LAG_IDENTITY=v17.0.1 FORK_HEALTH_LAG_REMOTE_LATEST=v17.0.2
FAKE_ISSUES_JSON='[]' fork_alert_apply >/dev/null 2>&1
[ "$(n_calls '/issues')" -ge 1 ] && ok "mismatch within the walk: issue API called ($(n_calls '/issues'))" || { fail "mismatch produced NO issue API call — the acceptance line is unmet"; calls; }
for want in '18.0.0-dev.000001' 'v17.0.1-rezus.2' 'lockstep-fleet-ahead'; do
  case "$(calls)" in *"$want"*) ok "the issue carries $want";; *) fail "issue lacks '$want' — alert not actionable";; esac
done

# ── 3. STABLE-ISSUE: an existing open issue is PATCHED, never re-created ───
clear_calls
FAKE_ISSUES_JSON='[{"number":41,"title":"[fork-health] forgejo-e2e — lockstep-mismatch","pull":null}]' fork_alert_apply >/dev/null 2>&1
[ "$(n_calls 'PATCH ||| [^ ]*/issues/41')" -ge 1 ] && ok "existing health issue force-UPDATED" || { fail "issue #41 not updated"; calls; }
grep -E -- 'POST' "$CALLS" | grep -E -- '/issues' | grep -q . && { fail "opened a SECOND health issue instead of updating #41"; calls; } || ok "no second issue opened (a labels POST is expected, not an issue POST)"

# ── 4. CLEARING ⇒ the alarm must stop being open ──────────────────────────
# The stale-alarm half of the contract: without it a fork keeps "alerting"
# after one bad cycle, which is worse than no alarm at all.
clear_calls
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=lockstep
FAKE_ISSUES_JSON='[{"number":41,"title":"[fork-health] forgejo-e2e — lockstep-mismatch","pull":null}]' fork_alert_apply >/dev/null 2>&1
grep -q '"state":"closed"' "$CALLS" && ok "conditions cleared ⇒ health issue CLOSED with the clearing record" || { fail "cleared conditions left the issue open"; calls; }
grep -q 'trunk_commits_pending\|lockstep' "$CALLS" && ok "the close comment carries the last record (a close must say what cleared)" || fail "close left no record of the clearing state"

# ── 5. PILEUP self-heal: several open health issues ⇒ keep the oldest ──────
clear_calls
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead
FAKE_ISSUES_JSON='[{"number":41,"title":"[fork-health] forgejo-e2e — a","pull":null},{"number":57,"title":"[fork-health] forgejo-e2e — b","pull":null}]' fork_alert_apply >/dev/null 2>&1
grep -q '/issues/57' "$CALLS" && ok "duplicate health issue superseded (contract repairs itself)" || { fail "pileup not healed"; calls; }
grep -q '/issues/41' "$CALLS" && ok "the OLDEST issue is the one kept" || fail "did not keep the oldest issue"

# ── 6. ONE FORK'S ISSUE IS NOT ANOTHER'S: prefix collision ────────────────
# "forgejo" is a STRING PREFIX of "forgejo-e2e". An undelimited title prefix
# let a healthy short-named fork claim and CLOSE its sibling's alarm.
clear_calls
reset_axes; FORK_NAME="forgejo"; set_axes FORK_HEALTH_LOCKSTEP_STATUS=mismatch
FAKE_ISSUES_JSON='[{"number":99,"title":"[fork-health] forgejo-e2e — sibling","pull":null}]' fork_alert_apply >/dev/null 2>&1
grep -q '/issues/99' "$CALLS" && fail "claimed the sibling fork's issue #99 (title-prefix collision)" || ok "sibling fork's issue NOT claimed"
FORK_NAME="forgejo-e2e"

# ── 7. platform: local ⇒ NO API, and no fake tracker ──────────────────────
clear_calls
printf 'fork:\n  platform: local\n  url: %s\n' "$FORK_URL" > "$DEF"
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead
fork_alert_apply >/dev/null 2>&1
[ ! -s "$CALLS" ] && ok "local platform: no issue API (nothing to file into)" || { fail "local platform touched an API"; calls; }
printf 'fork:\n  platform: forgejo\n  url: %s\n' "$FORK_URL" > "$DEF"

# ── 8. ONE RECORD, NOT TWO RENDERINGS ─────────────────────────────────────
# If the issue body re-derived the numbers, the issue and the attempt payload
# could DISAGREE — the drift class this whole tracker kills. Same field names,
# same values, both read the globals.
reset_axes; set_axes FORK_HEALTH_LAG_IDENTITY_STATE=behind FORK_HEALTH_LAG_IDENTITY=v17.0.1 FORK_HEALTH_LAG_REMOTE_LATEST=v17.0.2 FORK_HEALTH_TRUNK_PENDING=7 'FORK_HEALTH_DRIFT_LOST=["a.go"]' FORK_HEALTH_DRIFT_PATCH_COUNT=3 FORK_HEALTH_LOCKSTEP_STATUS=mismatch FORK_HEALTH_LOCKSTEP_VENDORED=v17.0.1-rezus.2 FORK_HEALTH_LOCKSTEP_FLEET=18.0.0-dev.000001
BODY=$(fork_alert_state_json)
for f in '"identity_state": "behind"' '"trunk_commits_pending": 7' '"vendored_tag": "v17.0.1-rezus.2"' '"fleet_image_tag": "18.0.0-dev.000001"' '"signatures_lost": ['; do
  case "$BODY" in *"$f"*) ok "record field $f";; *) fail "record missing $f — got: $BODY";; esac
done

# ── 9. THE JSON ORDERING CONTRACT STILL HOLDS ────────────────────────────
# fork_alert_apply keeps its OWN prose on STDERR: the walk's LAST stdout line
# must remain the PluginResult, or the kernel loses the record it was built
# for (internal/worker/plugin.go parses only that line).
clear_calls
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead FORK_HEALTH_LAG_IDENTITY=v17.0.1 FORK_HEALTH_LAG_REMOTE_LATEST=v17.0.2
OUT=$(FAKE_ISSUES_JSON='[]' fork_alert_apply 2>/dev/null)
[ -z "$OUT" ] && ok "consumer prints NOTHING on STDOUT (the PluginResult line stays LAST)" || fail "consumer polluted STDOUT: '$OUT'"

# ── 9b. the CALLERS' ordering, pinned at the source ────────────────────────
# fork_health_emit_json's line MUST be the walk's LAST stdout line (the kernel
# parses only that one), so the consumer has to run BEFORE it. Scenario 9 pins
# the consumer's own silence; this pins the CALLERS — a reordering that put
# the alert AFTER the emit would silently make every health record lose the
# kernel's JSON line, and no per-function test could see it.
for f in scripts/sync-fork.sh scripts/mapping-mode.sh; do
  grep -qE 'fork_alert_apply' "$f" && ok "$f calls the consumer" || fail "$f never calls fork_alert_apply — health data would never become an alert"
  awk '/fork_alert_apply/{a=NR} /fork_health_emit_json/{e=NR} END{exit !(a>0 && e>a)}' "$f" && ok "$f: alert runs BEFORE the emit line" || fail "$f: emit line is not after fork_alert_apply — the PluginResult would stop being LAST"
done
# and every emit site is preceded (three transports, not just one)
# call sites, not mentions: a comment naming the function is not a call.
calls_of() { grep -hE '^[[:space:]]*fork_alert_apply|^[[:space:]]*fork_health_emit_json' scripts/sync-fork.sh scripts/mapping-mode.sh | grep -c "$1"; }
[ "$(calls_of fork_alert_apply)" -eq "$(calls_of fork_health_emit_json)" ] && ok "every emit site has its alert call ($(calls_of fork_health_emit_json) transports)" || { fail "$(calls_of fork_alert_apply) alert calls for $(calls_of fork_health_emit_json) emit sites — a transport records health but never alerts"; grep -nE 'fork_alert_apply|fork_health_emit_json' scripts/sync-fork.sh scripts/mapping-mode.sh; }

# ── 10. github mirror: same contract, gh instead of curl ───────────────────
printf 'fork:\n  platform: github\n  url: https://github.com/rezusforks/forgejo-e2e\n' > "$DEF"
clear_calls
reset_axes; set_axes FORK_HEALTH_LOCKSTEP_STATUS=fleet-ahead
FAKE_ISSUES_JSON='[]' fork_alert_apply >/dev/null 2>&1
grep -q '^GH ' "$CALLS" && ok "github platform routes through gh" || { fail "github did not use gh"; calls; }
grep -qE 'issues\?labels=fork-health' "$CALLS" && ok "the lookup filters BY LABEL (stable-issue identity, not title search)" || fail "github lookup does not filter by label"

echo
echo "fork-alert: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
