#!/usr/bin/env bash
# mapping-mode.sh — mode: mapping (the forgejo self-sync, in the plugin)
# =============================================================================
# Sourced by sync-fork.sh when the def carries `mode: mapping`. Reproduces
# sync.yml's mapping-table walk with plugin conventions; the equivalence
# checklist (docs/forgejo-cutover.md) is the contract this implements:
#
#   per row (theirs → ours):
#     1. ours ⊇ theirs already → no-op verdict (the common case)
#     2. merge --no-ff "RZ/sync: <theirs> → <ours> (DATE)"
#     3. validation delegate (repo-local, called with the pre-merge ref):
#        green AND its regen output (SDK/tidy) commits on top as
#        "RZ/sync: post-merge regen for <theirs>"
#     4. direct push to ours on green — the green run IS the review
#     5. conflicts: force-push conflict/<theirs>-<date> + ONE PR labelled
#        needs-conflict-resolution (conflict-resolver machinery downstream)
#   THEN (fork.delta_trunk set — cross-major delta propagation, 2026-11-30):
#     6. delta trunk ⊆ ours already → no-op
#     7. merge --no-ff "RZ/trunk: <trunk> → <ours> (DATE)" — ALWAYS after
#        step 2, so the fork delta is applied on top of the line's FRESH
#        upstream state; same marker scan → validate → regen → push chain;
#        conflicts escalate exactly like a sync conflict.
#   A sync NEVER mints a version (tags: derive — deliberate cuts only);
#   release.auto_cut mints right after a VALIDATED UPSTREAM push (the trunk
#   never moves the upstream identity, so a trunk-only push reports but
#   never cuts).
#
# Identity scoping (branch-per-major): each row carries `line: v16` (its
# upstream release line). The pattern derives as "<line>.*" — the line's
# own releases, minors included. The legacy per-row `upstream_pattern` is
# still honored as an alias. The DEF-LEVEL versioning.upstream_pattern
# fallback is DELETED: with two majors tracked, a def-level pattern
# mis-scopes the other major's rows (the v17 row derived a v16 identity
# until per-row patterns existed — the 2026-11-29 lesson). A row carrying
# NEITHER line: nor upstream_pattern is a config error — fail loud, never
# guess.
#
# Phases: merge|all — the row walk is atomic (validate runs per-merge,
# repo-locally). gates/pr/tag are structural no-ops here: there is no PR
# to watch for clean merges, and releases are deliberate.
# =============================================================================

MAPPING_VALIDATE_CMD=$(read_yaml '.validation_command // ".github/fork/sync-validate.sh"')
# #627 identity-mapping helper — the same derivation sync mode uses.
# shellcheck source=scripts/derive-release-version.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/derive-release-version.sh"
# #98 phase 3: the health emitter (lag / drift / lockstep as DATA, not prose).
# Sourced for the same reason as above; never changes control flow.
# shellcheck source=scripts/fork-health.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/fork-health.sh"

# #98 phase 3: the health record's consumer (see scripts/fork-alert.sh for
# WHY the alert is engine-side). Sourced here too: mapping mode is where a
# multi-row fork's lag is most likely to be a condition.
# shellcheck source=scripts/fork-alert.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/fork-alert.sh"
# #627 release contract: tags mirror upstream major.minor.patch exactly,
# -rezus.NN counts addon builds on top and resets at every upstream change.
# auto_cut: true → the walk mints the tag right after a validated push
# (same semantics as sync mode's auto.release); "label-pr" → a cut-request
# PR with the correct next tag name; "none" → describe-only (anchor
# staleness is always reported, never silently aged).
RELEASE_AUTO_CUT=$(read_yaml '.release.auto_cut // "none"')
# Cross-major delta trunk: fork-side development lands on ONE branch and
# every release line pulls it in each walk. Merge dedupe handles "upstream
# later covered the feature" for free — converging content produces no
# delta, a divergence produces a normal conflict the resolver settles
# ("the rezus intent lives on our side"). Empty → propagation off
# (single-line forks don't need it).
DELTA_TRUNK=$(read_yaml '.fork.delta_trunk // ""')

# row_identity_pattern <line> <legacy-upstream_pattern> — per-row identity
# scope. `line: v16` → pattern "v16.*" (the line's own releases, minors
# included). Legacy per-row upstream_pattern stays honored as an alias.
# Neither → empty (the walk errors; see header).
row_identity_pattern() {
  if [ -n "$1" ]; then echo "$1.*"; else echo "$2"; fi
}

# mapping_release_report <ours-ref> [row-pattern] — describe the identity
# state for one row (always cheap; runs even on no-op rows so staleness is
# visible). The row's resolved pattern scopes the claim to the row's own
# release line. Trunk staleness is reported too, never silently aged.
mapping_release_report() {
  local ours="$1" pattern="${2:-auto}"
  git fetch --quiet origin "+refs/tags/*:refs/tags/*" 2>/dev/null || true
  if ! derive_upstream_identity "origin/$ours" "$UPSTREAM_URL" "$pattern"; then
    echo "  identity: (none derivable — pattern '$pattern' matched no upstream release)"
  else
    local anchor
    anchor=$(previous_anchor "$FORK_URL")
    if [ "$IDENTITY_STATE" = "behind" ]; then
      echo "  identity: $anchor STALE — upstream $REMOTE_LATEST not in tree (release line unmapped; exact mapping blocked)"
    elif [ -n "$anchor" ] && [ "$anchor" != "$IDENTITY" ]; then
      echo "  identity: $IDENTITY (exact) — next cut re-bases: $anchor → $IDENTITY-rezus.1"
    else
      echo "  identity: $IDENTITY (exact, anchored)"
    fi
  fi
  if [ -n "$DELTA_TRUNK" ] && git rev-parse --verify --quiet "origin/$DELTA_TRUNK" >/dev/null; then
    if git merge-base --is-ancestor "origin/$DELTA_TRUNK" "origin/$ours" 2>/dev/null; then
      echo "  trunk: $DELTA_TRUNK ⊆ $ours"
    else
      echo "  trunk: $DELTA_TRUNK — $(git rev-list --count "origin/$ours..origin/$DELTA_TRUNK") commit(s) not in $ours"
    fi
  fi
}

# mapping_maybe_cut <ours-ref> [row-pattern] — mint or nudge per
# release.auto_cut after a validated push. Never mints a "behind" identity
# (exact mapping). The row pattern scopes the claim to the row's own
# release line — a v17 row never claims (or mints) a v16 identity.
mapping_maybe_cut() {
  local ours="$1" pattern="${2:-auto}"
  [ "$RELEASE_AUTO_CUT" = "none" ] && { mapping_release_report "$ours" "$pattern"; return 0; }
  derive_upstream_identity "origin/$ours" "$UPSTREAM_URL" "$pattern" || return 0
  if [ "$IDENTITY_STATE" = "behind" ]; then
    echo "  NOT cutting: upstream $REMOTE_LATEST content is not in $ours (exact mapping) — map its release line first" >&2
    mapping_release_report "$ours" "$pattern"
    return 0
  fi
  local next_tag="${IDENTITY}-rezus.$(next_rezus_ordinal "$IDENTITY" "$FORK_URL")"
  if [ "$RELEASE_AUTO_CUT" = "true" ]; then
    local minted
    minted=$(mint_release_tag "origin/$ours" "$IDENTITY" "$FORK_URL") && {
      [ -n "$minted" ] && echo "  released: $minted (identity $IDENTITY — upstream-mirrored, ordinal reset on change)"
    } || echo "  WARNING: mint/push failed for $next_tag" >&2
  elif [ "$RELEASE_AUTO_CUT" = "label-pr" ]; then
    local pr_url
    pr_url=$(host_pr_create "$ours" "$ours" \
      "cut $next_tag (identity $IDENTITY re-based)" \
      "#627 contract: identity moved to $IDENTITY — deliberate cut request. Merge to release." \
      "cut-release") || echo "  (cut-request PR may already exist)"
    echo "  cut-request PR: ${pr_url:-<none>} (tag $next_tag)"
  fi
}

# mapping_conclude_push <label> — the shared tail of every clean merge
# (upstream sync AND trunk propagation): marker gate, repo-local validation
# delegate, regen commit on top, direct push. Returns 0 iff pushed.
mapping_conclude_push() {
  local label="$1"
  # #627 residue: the marker gate, BEFORE validation and push. A clean
  # merge can still carry marker TEXT (an upstream commit that added a
  # conflict-marker line merges without conflict) — the same vacuous-
  # gates class sync mode guards at its final assertion. The delegate
  # cannot be trusted to scan: it is repo-local and may only build.
  local marker_files
  marker_files=$(git grep -l -E '^(<<<<<<<|>>>>>>>|=======) ' -- . 2>/dev/null || true)
  if [ -n "$marker_files" ]; then
    echo "ERROR: conflict markers present after a clean merge of $label; nothing pushed" >&2
    echo "$marker_files" | sed 's/^/  - /' >&2
    return 1
  fi
  if bash "$MAPPING_VALIDATE_CMD" "$base"; then
    # Regen output (SDK/tidy) rides on top of the merge commit.
    if ! git diff --quiet || ! git diff --cached --quiet; then
      git add -A
      git commit -q -m "RZ/sync: post-merge regen for $label"
    fi
    git push origin "HEAD:$ours"
    return 0
  fi
  echo "ERROR: validation failed for $label → $ours; nothing pushed" >&2
  return 1
}

# mapping_escalate <label> <conflict-files> — conclude a conflicted merge
# with markers, force-push the stable per-label conflict branch, open ONE
# labelled PR, emit the resolver event. The caller accounts the escalation.
mapping_escalate() {
  local label="$1" files="$2"
  local row_conflict_files
  row_conflict_files=$(git diff --name-only --diff-filter=U 2>/dev/null | grep -v '^$' || true)
  git add -A 2>/dev/null || true
  git commit --no-edit --quiet 2>/dev/null || true
  local conflict_branch
  conflict_branch="$(conflict_branch_for "$label")"   # stable per label — one PR, force-updated
  git push --force-with-lease origin "HEAD:$conflict_branch"
  local pr_url
  pr_url=$(host_pr_create "$ours" "$conflict_branch" \
    "sync: $label → $ours needs conflict resolution" \
    "The delta moved into files our line touches. Resolve the 3-way regions on this branch (the rezus intent lives in our side of each marker); merging this PR restores \`ours ⊇ theirs\`. The conflict-resolver resolves this automatically." \
    needs-conflict-resolution) || echo "  (PR may already exist)"
  echo "  conflict PR: ${pr_url:-<none>} (label: needs-conflict-resolution)"
  emit_conflict_event "${row_conflict_files:-$files}" "$label" "$ours" "$conflict_branch"
}

mapping_walk() {
  local rows theirs ours row_line row_legacy row_pattern sync_date conflicted=0 row_n=0
  # Per-row identity scoping: line: (preferred, derives "<line>.*") or the
  # legacy per-row upstream_pattern. No def-level fallback — see header.
  rows=$(read_yaml '.mappings[] | .theirs + " " + .ours + " " + (.line // "") + " " + (.upstream_pattern // "")')
  sync_date=$(date +%F)
  # #98: one health record per fork, emitted as the walk's LAST stdout line
  # (the kernel parses only that line, and keeps {artifact,changed,event,status}).
  fork_health_reset

  while read -r theirs ours row_line row_legacy; do
    [ -z "$theirs" ] && continue
    row_n=$((row_n + 1))
    row_pattern=$(row_identity_pattern "$row_line" "$row_legacy")
    if [ -z "$row_pattern" ]; then
      echo "ERROR: mapping row $theirs → $ours carries neither line: nor upstream_pattern — identity scope unknown; fix the def" >&2
      return 1
    fi
    echo ""
    echo "══ row: $theirs → $ours ══"

    git fetch -q upstream "$theirs" 2>/dev/null || { echo "ERROR: upstream has no $theirs" >&2; return 1; }
    git fetch -q origin "$ours"

    local base pushed_upstream=0 row_conflicted=0 trunk_done=0
    # ── Step 1: sync upstream (the ⊇ invariant) ──────────────────────────
    if git merge-base --is-ancestor "upstream/$theirs" "origin/$ours"; then
      echo "  ⊇ holds — no-op"
    else
      base=$(git rev-parse "origin/$ours")
      git checkout -q -B sync-work "origin/$ours"
      if git merge --no-ff --no-edit \
           -m "RZ/sync: $theirs → $ours ($sync_date)" \
           "upstream/$theirs"; then
        echo "  merged clean — propagating the delta trunk before validating"
        # ── Step 1b: the trunk rides INTO this row's validation (#210
        #    aftermath, 2026-12-08). The old order validated + pushed the
        #    UPSTREAM-ONLY tree and returned on failure — so a line whose
        #    committed generated layer went stale (a conflict-PR merge
        #    landed a generator change without a delegate pass) failed
        #    validation BEFORE the trunk — carrying the unconditional-regen
        #    delegate that regenerates that exact staleness — could ever
        #    land. A deadlock only the trunk resolves: every walk replayed
        #    the identical failure (rezus/forgejo-17, Dec 6→8). One
        #    validation now covers line+upstream+trunk, one push; when the
        #    trunk is already an ancestor this is exactly the old behavior.
        if [ -n "$DELTA_TRUNK" ]; then
          git fetch -q origin "$DELTA_TRUNK" 2>/dev/null || {
            echo "ERROR: delta trunk $DELTA_TRUNK is not on origin — fix fork.delta_trunk in the def" >&2
            return 1
          }
          if ! git merge-base --is-ancestor "origin/$DELTA_TRUNK" HEAD; then
            trunk_done=1
            HEALTH_TRUNK_N=$(git rev-list --count "HEAD..origin/$DELTA_TRUNK")
            echo "  trunk: $HEALTH_TRUNK_N commit(s) pending from $DELTA_TRUNK"
            fork_health_trunk "$HEALTH_TRUNK_N"
            if git merge --no-ff --no-edit \
                 -m "RZ/trunk: $DELTA_TRUNK → $ours ($sync_date)" \
                 "origin/$DELTA_TRUNK"; then
              :
            else
              echo "  trunk conflicts — concluding with markers for resolution"
              conflicted=1
              row_conflicted=1
              trunk_done=1
              mapping_escalate "trunk/$DELTA_TRUNK" "trunk delta"
            fi
          fi
        fi
        if [ "$row_conflicted" = 0 ]; then
          if mapping_conclude_push "$theirs"; then
            pushed_upstream=1
            echo "  pushed — invariant restored (dev-build fires)"
          else
            return 1
          fi
        fi
      else
        echo "  conflicts — concluding with markers for resolution"
        row_conflicted=1
        conflicted=1
        mapping_escalate "$theirs" "$theirs"
      fi
    fi

    # ── Step 2: propagate the delta trunk (AFTER upstream — the fork delta
    #    is always applied on top of the line's fresh upstream state) ────
    if [ -n "$DELTA_TRUNK" ] && [ "$row_conflicted" = 0 ] && [ "$trunk_done" = 0 ]; then
      git fetch -q origin "$DELTA_TRUNK" 2>/dev/null || {
        echo "ERROR: delta trunk $DELTA_TRUNK is not on origin — fix fork.delta_trunk in the def" >&2
        return 1
      }
      if ! git merge-base --is-ancestor "origin/$DELTA_TRUNK" "origin/$ours"; then
        HEALTH_TRUNK_N=$(git rev-list --count "origin/$ours..origin/$DELTA_TRUNK")
        echo "  trunk: $HEALTH_TRUNK_N commit(s) pending from $DELTA_TRUNK"
        fork_health_trunk "$HEALTH_TRUNK_N"
        base=$(git rev-parse "origin/$ours")
        git checkout -q -B sync-work "origin/$ours"
        if git merge --no-ff --no-edit \
             -m "RZ/trunk: $DELTA_TRUNK → $ours ($sync_date)" \
             "origin/$DELTA_TRUNK"; then
          if mapping_conclude_push "$DELTA_TRUNK"; then
            echo "  propagated — fork delta applied (dev-build fires)"
          else
            return 1
          fi
        else
          echo "  trunk conflicts — concluding with markers for resolution"
          conflicted=1
          mapping_escalate "trunk/$DELTA_TRUNK" "trunk delta"
        fi
      fi
    fi

    # ── Step 3: identity report / cut. Mint ONLY after a validated
    #    UPSTREAM push — the trunk never moves the upstream identity. ────
    if [ "$pushed_upstream" = 1 ]; then
      mapping_maybe_cut "$ours" "$row_pattern"
    else
      mapping_release_report "$ours" "$row_pattern"
    fi
    # ── #98: record this row's lag/drift/lockstep. Runs after step 3 so
    # IDENTITY/IDENTITY_STATE/REMOTE_LATEST hold the values derive just
    # computed for the row — the emitter reads them, it never re-derives.
    fork_health_row "$ours"
    fork_health_patches "$PWD" "$ours"
    fork_health_lockstep "$PWD" "$ours"
  done <<< "$rows"

  # #98: the walk's LAST stdout line is the PluginResult — the kernel parses
  # only that line (internal/worker/plugin.go:36-41) and exposes its "event"
  # keys as node outputs and attempt-timeline payload, which is where the UI
  # shows a fork's lag/drift/lockstep ("visible in one place").
  # DELIBERATELY AFTER the conflict branch, never before it: on exit 2 the
  # builtin wrapper mints the conflict record
  # ({"changed":false,"artifact":"conflict",…}) that the run surfaces, and a
  # JSON line here would be passed through INSTEAD of it — losing the conflict
  # signal. A conflicted walk is already loud (PR + label + resolver event).
  if [ "$conflicted" = "1" ]; then
    echo "::notice::one or more rows await conflict resolution (PRs above) — resolver escalated"
    return 2   # same escalation code as legacy merge mode's conflict path (#637)
  fi
  # #98: alert-or-clear BEFORE the emit (the emit line must stay LAST on
  # stdout — the kernel parses only that line; fork_alert_apply keeps its
  # own prose on stderr for exactly that reason).
  fork_alert_apply
  fork_health_emit_json "$FORK_NAME"
  return 0
}

mapping_dispatch() {
  # PHASE is always "all" here (the arg gate rejects the former per-phase
  # invocations — #636 Option A).
  case "$PHASE" in
    all)
      echo "=== [$PHASE] fork: $FORK_NAME (mode: mapping) ==="
      if [ "${DRY_RUN:-0}" = "1" ]; then
        echo "DRY RUN — fetch-only detect (nothing merged/pushed):"
        git ls-remote --heads "$UPSTREAM_URL" | head -5
        echo "  rows: $(read_yaml '.mappings[] | .theirs + " → " + .ours + " (line " + (.line // "?") + ")"' | tr '\n' ';')"
        [ -n "$DELTA_TRUNK" ] && echo "  trunk: $DELTA_TRUNK"
        exit 0
      fi
      # Full-history clone: merge-base must not lie (sync.yml's fetch-depth 0).
      echo ""
      echo "=== Cloning target (FULL history) ==="
      WORKDIR=$(mktemp -d)
      git clone -q "$FORK_URL" "$WORKDIR"
      cd "$WORKDIR"
      # shellcheck source=scripts/git-host.sh
      # shellcheck disable=SC1091
      source "$SCRIPT_DIR/git-host.sh"
      host_setup
      git remote add upstream "$UPSTREAM_URL" 2>/dev/null || true
      local walk_rc=0
      mapping_walk || walk_rc=$?
      # Propagate the walk's verdict: 2 = conflict (resolver escalated), 1 =
      # validation failure — both must reach the plugin (set -e would have
      # killed the bare call; an explicit exit keeps that contract visible).
      [ "$walk_rc" -eq 0 ] || exit "$walk_rc"
      ;;
    *) echo "ERROR: unknown phase '$PHASE'" >&2; exit 1 ;;
  esac
}
