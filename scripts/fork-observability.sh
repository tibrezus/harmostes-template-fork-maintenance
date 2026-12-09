#!/usr/bin/env bash
# fork-observability.sh — the three facts fork observability is built on
# (k8s-config #98 / forgejo-monorepo #98 Phase 3), derived from state the
# sync flow ALREADY computes. This lib re-reads NO host and re-derives NO
# identity: a second derivation is a second truth, and the two disagreeing
# silently is the failure class this whole line of work exists to kill
# (#627's v1.18.0-forever, #601/#603's shallow-tag-window anchor).
#
#   upstream_lag          — upstream commits owed by the fork's release branch
#   release_lines_pending — release lines cut OFF the synced branch, owed
#                           (#627: a converged master can still owe these)
#   feature_lost          — a declared fork feature vanished in the merge
#                           (Gate 4b's own verdict, not a guess)
#   patch_review          — the patch-signature verdict (needs-review | ok)
#   release_pending       — the identity the fork has mapped from its tree
#                           with no <identity>-rezus.N cut at it yet. tri-state
#                           deliberately: true / false / null (null = the tag
#                           phase never ran, so it is NOT KNOWN — reporting
#                           unknown as false is the silent-green lie).
#
# Emitted as `event.fork-observability` on the PluginResult contract line, so
# the attempt timeline (ADR-0005: the authoritative cross-surface history)
# carries them and any consumer — UI, alert, schedule — reads ONE source.
#
# Sourced by sync-fork.sh (functions only, no side effects at source time).
# =============================================================================

# Collect the facts from the flow's globals into FO_* globals.
# Call at the END of a flow, after the last phase that can change them.
fork_observability_state() {
  # Lag: the merge phase already resolved MERGE_BASE + UPSTREAM_HEAD; a
  # resolvable count is a number, an unresolvable one stays UNKNOWN ("?")
  # rather than collapsing to 0 (0 means "in sync" downstream).
  FO_LAG="null"
  case "${NEW_COMMITS:-}" in
    '' | '?') ;;
    *[!0-9]*) ;;
    *) FO_LAG="$NEW_COMMITS" ;;
  esac
  # The up-to-date path never counts commits — it decides by containment.
  # A resolved "contained" IS a lag answer of 0, so read the check's own
  # verdict rather than leaving a resolved question as UNKNOWN.
  if [ "$FO_LAG" = "null" ] && [ "${MASTER_UPTODATE:-0}" = 1 ]; then
    FO_LAG=0
  fi

  # Release lines owed: the #627 loop's own verdict.
  FO_LINES="[]"
  if [ -n "${REFS_PENDING// /}" ]; then
    FO_LINES="[$(printf '%s' "$(for r in $REFS_PENDING; do printf '"%s",' "$r"; done | sed 's/,$//')")]"
  fi

  # Integrity: read the gates' verdicts, never re-run them.
  FO_LOST=false
  [ "${DIVERGENCE_FAILED:-false}" = true ] && FO_LOST=true
  FO_PATCH="${PATCH_STATUS:-unknown}"

  # Release owed: only what the tag phase actually established.
  FO_PENDING="null"; FO_IDENTITY="null"; FO_RELEASED="null"
  if [ -n "${IDENTITY:-}" ]; then
    FO_IDENTITY="\"$IDENTITY\""
    if [ -n "${RELEASE_TAG:-}" ]; then
      FO_RELEASED="\"$RELEASE_TAG\""; FO_PENDING=false
    else
      # The identity is mapped and nothing was cut at it. Still pending unless
      # HEAD already carried a tag for it (the tag phase's skip path clears
      # HEAD_TAG, so a non-empty HEAD_TAG means the release IS at HEAD).
      [ -n "${HEAD_TAG:-}" ] && FO_PENDING=false || FO_PENDING=true
    fi
  fi
}

# The event object, as a JSON fragment for embedding in the contract line.
fork_observability_json() {
  printf '{"upstream_lag":%s,"release_lines_pending":%s,"feature_lost":%s,"patch_review":"%s","release_pending":%s,"release_identity":%s,"released_tag":%s}' \
    "$FO_LAG" "$FO_LINES" "$FO_LOST" "$FO_PATCH" "$FO_PENDING" "$FO_IDENTITY" "$FO_RELEASED"
}

# One human line so the fact is legible in the attempt message and job log,
# not only in JSON. Same numbers, same tri-state honesty.
fork_observability_summary() {
  local lag="unknown" lines="none" pending="unknown"
  [ "$FO_LAG" != "null" ] && lag="$FO_LAG commits"
  case "$FO_LINES" in '[]') ;; *) lines="${FO_LINES//\"/}" ;; esac
  case "$FO_PENDING" in
    true)  pending="$IDENTITY owed (no -rezus cut yet)" ;;
    false) pending="$IDENTITY released${RELEASE_TAG:+ as $RELEASE_TAG}" ;;
  esac
  printf 'lag=%s lines-pending=%s patch=%s lost=%s release=%s' \
    "$lag" "$lines" "$FO_PATCH" "$FO_LOST" "$pending"
}
