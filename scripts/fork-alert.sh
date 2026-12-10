#!/usr/bin/env bash
# =============================================================================
# fork-alert.sh — the health record's consumer (forgejo-monorepo#98 phase 3)
# =============================================================================
# fork-health.sh turns the walk's facts into MACHINE-READABLE data; a record
# nobody reads is still silence. This is the other half: the data becomes an
# ISSUE on the fork's own tracker, ONE per fork, updated in place.
#
# WHY THE CONSUMER LIVES IN THE ENGINE AND NOT IN FLUX (this answers the
# "route it to the existing flux alerts channel" acceptance line): a Flux
# Alert's eventSources can name GitRepository / Kustomization / HelmRelease /
# the resource kinds Flux reconciles — NOT an arbitrary CRD object, so no
# Flux-side Alert can read an Attempt record's node payload at all. The
# existing flux-health Alert (eventSeverity: error, every Kustomization in
# flux-system) covers reconciliation failure and is left untouched; lag and
# drift are not reconciliation errors and were never in its reach. Minting a
# fake Flux "error" to make lag look like a broken deploy would be the
# workaround this repo's doctrine forbids. So: the engine, which HOLDS the
# numbers, files the issue. Same split as conflict-event.sh (the engine files
# the needs-conflict-resolution PR; nothing downstream re-derives it).
#
# THE STABLE-ISSUE CONTRACT (identical reasoning to conflict_branch_for /
# #637): one health issue per fork, matched by LABEL + TITLE PREFIX, force-
# UPDATED (PATCH) never re-created. A date-stamped issue opened a fresh one
# every cycle — the daily pileup #637 killed for PRs. When the axes clear, the
# issue is CLOSED with the record that cleared it, so "visible" also means
# "gone when it stops being true".
#
# POLARITY IS THE EMITTER'S, NOT THIS FILE'S:
#   * lockstep "unknown" NEVER alerts — a registry outage is not drift
#     (fork-health.sh established that; repeating it here would widen it).
#   * lockstep "not-configured" NEVER alerts — an opted-out def cannot
#     produce a false alarm.
#   * lag is REPORTED, not alarmed, UNLESS it is a state a consumer would
#     refuse to mint on: an unreleased line (unreleased-pending) or lost
#     patch signatures are conditions; a plain "behind" rides the SAME issue
#     body as information, because being behind is what a weekly sync
#     exists for.
#
# NO RE-DERIVATION: every field is read from the FORK_HEALTH_* globals the
# walk already set. A second derivation would be a second truth, and the two
# would drift — the exact failure class this whole tracker kills.
#
# Functions-only (sourced by sync-fork.sh and mapping-mode.sh; unit-tested by
# scripts/tests/fork-alert.test.sh). No global set-flags at source time; the
# one return channel is FORK_ALERT_URL, set only when an issue was touched.
#
# Caller contract (dynamic scope — both callers define these):
#   FORK_NAME, FORK_URL (fork repo url), and host_* from git-host.sh
#   (host_platform, host_owner_repo, FORK_TOKEN, FORGEJO_API)
#   FORK_HEALTH_* globals from fork-health.sh
#   CALLER ORDER CONTRACT: call this BEFORE fork_health_emit_json, whose line
#   must stay the walk's LAST stdout line (the kernel parses only that one).
#   This function's own stdout is a single URL or empty, so the caller prints
#   its prose first and emits JSON last exactly as before.
# =============================================================================

# Reportable-condition predicate over the walk's own axes.
# fork_alert_conditions — echoes a space-separated list of condition tokens
# ("" = healthy, no alert). Kept as ONE place so the vocabulary the body
# prints and the decision to file cannot diverge.
fork_alert_conditions() {
  local out=""   # condition tokens; "" = healthy, no issue
  # lockstep: mismatch and unreleased-pending are conditions; unknown and
  # not-configured are NOT (see header). "lockstep" is the healthy state.
  # DIRECTION decides WHAT IS AN ALARM — see fork-health.sh's truth table for
  # the vocabulary, and the rows below are the SAME rows that table asserts,
  # so the emitter and this predicate cannot drift into different meanings:
  #   fleet-ahead   — the pin runs an identity/ordinal this fork never
  #                   released. THE pin is wrong. ALARM.
  #   fleet-behind  — the line has cut a release the Flux policy has not
  #                   consumed yet. TRANSIENT by nature (weekly walk vs the
  #                   policy's cadence); a permanently frozen pin is ALREADY
  #                   refused at MR time by k8-config's check-fork-lockstep
  #                   sh, so this axis does not also own that case. Reported
  #                   in the body, NOT a condition: alarming on every normal
  #                   inter-update window is how a channel gets ignored.
  #   mismatch      — the pre-split spelling: understood so records already
  #                   stored on live attempts still alert, never emitted.
  #   unknown / not-configured — NEVER a condition (see fork-health.sh).
  case "${FORK_HEALTH_LOCKSTEP_STATUS:-}" in
    fleet-ahead|mismatch) out="$out lockstep-fleet-ahead" ;;
    unreleased-pending) out="$out unreleased-pending" ;;
  esac
  # fleet-behind is DELIBERATELY absent from this list: this function returns
  # the CONDITIONS that open an issue, so a token here IS an alarm. The stale
  # pin still reaches the reader — fork_alert_state_json prints the whole
  # record including status and both tags — it just does not, on its own,
  # make the fork look broken.
  # drift: a declared patch signature lost on the line. This is the divergence
  # class the gates also block on; here it is REPORTED so a fork whose gates
  # pass still cannot silently ship with a signature gone.
  if [ -n "${FORK_HEALTH_DRIFT_LOST:-}" ] && [ "${FORK_HEALTH_DRIFT_LOST:-}" != "[]" ]; then
    out="$out patch-signature-lost"
  fi
  # an unreleased line is also visible as lag with no identity: the engine
  # knows the line was never released even when the registry is down.
  if [ -z "${FORK_HEALTH_LAG_IDENTITY:-}" ] && [ -n "${FORK_HEALTH_LAG_REMOTE_LATEST:-}" ]; then
    out="$out upstream-release-unmerged"
  fi
  printf '%s\n' "$out"
}

# fork_alert_state_json — the axes as ONE fenced JSON block for the issue body.
# Built from the globals only; mirrors fork_health_emit_json's shape so the
# issue body and the Attempt payload are the SAME record, not two renderings.
fork_alert_state_json() {
  python3 - <<'PY'
import json, os
lost = os.environ.get("FORK_HEALTH_DRIFT_LOST") or "[]"
rows = [r for r in (os.environ.get("FORK_HEALTH_LAG_ROWS_BEHIND") or "").split(",") if r]
print(json.dumps({
  "lag": {
    "identity_state": os.environ.get("FORK_HEALTH_LAG_IDENTITY_STATE") or "",
    "identity": os.environ.get("FORK_HEALTH_LAG_IDENTITY") or "",
    "remote_latest": os.environ.get("FORK_HEALTH_LAG_REMOTE_LATEST") or "",
    "rows_behind": rows,
    "trunk_commits_pending": int(os.environ.get("FORK_HEALTH_TRUNK_PENDING") or 0),
  },
  "drift": {
    "patches_checked": int(os.environ.get("FORK_HEALTH_DRIFT_PATCH_COUNT") or 0),
    "signatures_lost": json.loads(lost) if lost != "[]" else [],
  },
  "lockstep": {
    "status": os.environ.get("FORK_HEALTH_LOCKSTEP_STATUS") or "not-configured",
    "vendored_tag": os.environ.get("FORK_HEALTH_LOCKSTEP_VENDORED") or "",
    "fleet_image_tag": os.environ.get("FORK_HEALTH_LOCKSTEP_FLEET") or "",
  },
}, indent=2))
PY
}

# fork_alert_title_prefix — the STABLE identity of this fork's health issue.
# THE DELIMITER IS NOT COSMETIC: an undelimited prefix made the short fork
# name "forgejo" match "[fork-health] forgejo-e2e — …", i.e. a healthy fork
# would claim and CLOSE its sibling's alarm. "<prefix> <fork> —" ends the
# identity at a character a fork name cannot contain, so the match is one
# fork or none.
fork_alert_title_prefix() { printf '[fork-health] %s —\n' "$FORK_NAME"; }

# fork_alert_issue_find — the OPEN health issue(s) for this fork, by number.
# LABEL picks the candidates, the TITLE PREFIX is matched LOCALLY with jq
# --arg: interpolating the fork name into the query string would widen the
# filter under a crafted value (destructive action: closes issues) — the
# same defensive choice host_pr_close_conflicts made for #637 review finding
# 2. Echoes newline-separated issue numbers, oldest first.
fork_alert_issue_find() {
  local platform owner_repo prefix
  prefix=$(fork_alert_title_prefix)
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  case "$platform" in
    github)
      GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh api \
        "repos/${owner_repo}/issues?labels=fork-health&state=open&per_page=100" \
        --paginate 2>/dev/null \
        | jq -r --arg p "$prefix" '[.[] | select(.pull == null) | select(.title | startswith($p))] | sort_by(.number) | .[].number' 2>/dev/null
      ;;
    forgejo)
      curl -sf "${FORGEJO_API}/repos/${owner_repo}/issues?state=open&labels=fork-health&per_page=100" \
        -H "Authorization: token ${FORK_TOKEN}" 2>/dev/null \
        | jq -r --arg p "$prefix" '[.[] | select(.pull == null) | select(.title | startswith($p))] | sort_by(.number) | .[].number' 2>/dev/null
      ;;
    local) ;;
  esac
}

# fork_alert_open — create, or force-update in place, this fork's health issue.
fork_alert_open() {
  local conds body platform owner_repo num n nums
  conds=$(fork_alert_conditions)
  [ -z "$conds" ] && return 0
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  body=$(printf 'Conditions: %s\n\nFork: %s\n\nHealth record (the SAME axes the attempt payload carries):\n```json\n%s\n```\n' \
    "${conds// /, }" "$FORK_NAME" "$(fork_alert_state_json)")
  case "$platform" in
    local) return 0 ;;   # no issue API on a file:// repo
  esac
  host_label_create "fork-health" "B9386B"
  nums=$(fork_alert_issue_find)
  num=$(printf '%s\n' "$nums" | head -1)
  if [ -z "$num" ]; then
    num=$(host_issue_create "$(fork_alert_title_prefix) ${conds// /, }" "$body")
  else
    host_issue_update "$num" "$body"
  fi
  # SELF-HEAL A PILEUP: more than one open health issue for one fork means the
  # stable-issue contract was broken upstream (a pre-contract date-stamped
  # one, or a manual duplicate). Keep the OLDEST, supersede the rest, so the
  # contract repairs itself on the next cycle instead of relying on a human
  # to notice the fork has three health issues.
  for n in $(printf '%s\n' "$nums" | tail -n +2); do
    [ "$n" = "$num" ] && continue
    host_issue_supersede "$n"
  done
  FORK_ALERT_URL=$(host_issue_url "$num")
  export FORK_ALERT_URL
  printf '%s\n' "$conds" >&2
}

# fork_alert_apply — the ONE call site both transports use, next to
# fork_health_emit_json. Decides open-vs-close from the SAME predicate the
# body prints, so "is this a condition?" cannot be answered differently by
# the filing path and the reporting path.
# CONTRACT: call immediately BEFORE fork_health_emit_json, whose JSON line
# must remain the walk's LAST stdout line (the kernel parses only that one).
fork_alert_apply() {
  if [ -n "$(fork_alert_conditions)" ]; then
    fork_alert_open
  else
    fork_alert_close
  fi
}

# fork_alert_close — the record stopped being true; the issue must stop
# being open. Silence here would leave a stale alarm asserting a condition
# the fork no longer has, which is worse than no alarm at all.
fork_alert_close() {
  local platform nums n reason
  platform=$(host_platform)
  [ "$platform" = "local" ] && return 0
  nums=$(fork_alert_issue_find)
  [ -z "$nums" ] && return 0
  reason="conditions cleared — last health record:
\`\`\`json
$(fork_alert_state_json)
\`\`\`"
  for n in $nums; do host_issue_close "$n" "$reason"; done
}

# ---- host_* issue primitives (github / forgejo / local) ---------------------
# Deliberately adjacent to git-host.sh's PR primitives, not inside it: these
# are health-tracker operations with their own contract (stable issue per
# fork), and git-host.sh stays the sync-transport surface its callers and
# tests already pin.

host_issue_create() {
  local title="$1" body="$2" platform owner_repo body_json num
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  case "$platform" in
    github)
      num=$(GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh api "repos/${owner_repo}/issues" \
        -f title="$title" -f body="$body" -f labels[]=fork-health \
        --jq '.number' 2>/dev/null || true)
      printf '%s\n' "${num:-}"
      ;;
    forgejo)
      body_json=$(printf '%s' "$body" | jq -Rs .)
      num=$(jq -n --arg t "$title" --argjson b "$body_json" '{title:$t, body:$b, labels:["fork-health"]}' \
        | curl -sf -X POST "${FORGEJO_API}/repos/${owner_repo}/issues" \
            -H "Authorization: token ${FORK_TOKEN}" -H "Content-Type: application/json" \
            -d @- 2>/dev/null | jq -r '.number // empty' 2>/dev/null || true)
      printf '%s\n' "${num:-}"
      ;;
    local) printf '\n' ;;
  esac
}

host_issue_update() {
  local num="$1" body="$2" platform owner_repo body_json
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  [ -z "$platform" ] && return 0
  case "$platform" in
    github)
      GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh api "repos/${owner_repo}/issues/${num}" \
        -X PATCH -F body="$body" >/dev/null 2>&1 || true
      ;;
    forgejo)
      body_json=$(printf '%s' "$body" | jq -Rs .)
      jq -n --argjson b "$body_json" '{body:$b}' \
        | curl -sf -X PATCH "${FORGEJO_API}/repos/${owner_repo}/issues/${num}" \
            -H "Authorization: token ${FORK_TOKEN}" -H "Content-Type: application/json" \
            -d @- >/dev/null 2>&1 || true
      ;;
  esac
}

host_issue_close() {
  local num="$1" reason="${2:-}" platform owner_repo
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  case "$platform" in
    github)
      GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh issue close "$num" --repo "$owner_repo" \
        --reason completed --comment "$reason" >/dev/null 2>&1 \
        || GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh api "repos/${owner_repo}/issues/${num}" \
             -X PATCH -F state=closed >/dev/null 2>&1 || true
      ;;
    forgejo)
      [ -n "$reason" ] && jq -n --arg b "$reason" '{body:$b}' \
        | curl -sf -X POST "${FORGEJO_API}/repos/${owner_repo}/issues/${num}/comments" \
            -H "Authorization: token ${FORK_TOKEN}" -H "Content-Type: application/json" \
            -d @- >/dev/null 2>&1 || true
      curl -sf -X PATCH "${FORGEJO_API}/repos/${owner_repo}/issues/${num}" \
        -H "Authorization: token ${FORK_TOKEN}" -H "Content-Type: application/json" \
        -d '{"state":"closed"}' >/dev/null 2>&1 || true
      ;;
  esac
}

host_issue_supersede() {
  local num="$1" platform owner_repo
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  case "$platform" in
    github)
      GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh issue close "$num" --repo "$owner_repo" \
        --reason completed --comment "superseded — one health issue per fork (stable-issue contract)" \
        >/dev/null 2>&1 || true
      ;;
    forgejo)
      curl -sf -X PATCH "${FORGEJO_API}/repos/${owner_repo}/issues/${num}" \
        -H "Authorization: token ${FORK_TOKEN}" -H "Content-Type: application/json" \
        -d '{"state":"closed"}' >/dev/null 2>&1 || true
      ;;
  esac
}

# host_issue_url — the issue's html_url for the walk's prose ("" = unknown).
host_issue_url() {
  local num="$1" platform owner_repo
  platform=$(host_platform)
  owner_repo=$(host_owner_repo)
  case "$platform" in
    github)
      GH_TOKEN="${FORK_TOKEN:-${GITHUB_TOKEN:-}}" gh api "repos/${owner_repo}/issues/${num}" \
        --jq '.html_url' 2>/dev/null || true
      ;;
    forgejo)
      curl -sf "${FORGEJO_API}/repos/${owner_repo}/issues/${num}" \
        -H "Authorization: token ${FORK_TOKEN}" 2>/dev/null \
        | jq -r '.html_url // empty' 2>/dev/null || true
      ;;
    local) ;;
  esac
}
