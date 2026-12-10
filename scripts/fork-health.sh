#!/usr/bin/env bash
# fork-health.sh — the fork-maintenance health emitter (rezusforks/forgejo-monorepo#98, phase 3)
# =============================================================================
# SOURCED LIBRARY (like conflict-event.sh / derive-release-version.sh): no
# global set-flags here, exported globals are the return channel, and the
# walk owns the exit code. This file NEVER changes control flow: by polarity
# (skill/references/architecture.md — declared regressions BLOCK, upstream-side
# residue only EMITS) a lag is information, not a failure. The existing
# identity-STALE reporting already "never silently ages"; this file makes the
# same facts MACHINREADABLE so they are visible in one place.
#
# WHY data and not prose: the kernel parses only the LAST stdout line as JSON
# and keeps exactly {artifact, changed, event, status} (kernel
# internal/worker/plugin.go:36-41) — a top-level "message" is DROPPED. Structured
# payload must ride "event":{...}, which the graph copies into node outputs
# (internal/graph/plugin_executor.go:181-185) and persists into the attempt
# timeline when artifact != "" (l.104-110). So every axis below lands in
# "event", keyed by the axis name, and the attempt timeline is the one place
# a human reads lag/drift/lockstep for a fork.
#
# Axes (each has an upstream truth the walk ALREADY computes — no second
# ls-remote, no re-clone):
#   lag.identity_state  exact | behind | none     (+ lag.identity, lag.remote_latest)
#                               from derive_upstream_identity; "behind" is exactly
#                               the state every consumer refuses to MINT on, i.e.
#                               UNRELEASED-PENDING: upstream released, we have not.
#   lag.trunk_commits_pending  count from fork.delta_trunk not in this line
#   lag.rows_behind            rows whose identity is behind/none
#   drift.patch_signatures     def .patches[] verified against origin/<ours>
#                               (gate 4's check, reported rather than asserted)
#   lockstep                   the line's -rezus tag vs the fleet's OCI tag.
#                               DEF-OPT-IN: a def without .lockstep reports
#                               {"configured": false} and nothing else — an
#                               unconfigured fork can never emit a false alarm.
#                               FLEET TAG comes from the container registry, never
#                               from the cluster: the worker pod has no cluster
#                               read path and k8s-config carries no engine code.
#                               The comparison is against the line's HEAD identity,
#                               NOT "newest tag in the repo" (the dev channel
#                               moves by design; a tag-vs-dev diff would fire
#                               forever). What matters and what we report:
#                               the fleet is behind the line, or the line moved
#                               without the fleet following within the def's
#                               stated tolerance.
#
# The fleet tag is resolved OFFLINE-SAFE: an unreachable registry yields
# {"status":"unknown"} — a network fault is never reported as drift.
# =============================================================================

FORK_HEALTH_LAG_IDENTITY_STATE=""
FORK_HEALTH_LAG_IDENTITY=""
FORK_HEALTH_LAG_REMOTE_LATEST=""
FORK_HEALTH_LAG_ROWS_BEHIND=""
FORK_HEALTH_TRUNK_PENDING=""
FORK_HEALTH_DRIFT_LOST=""
FORK_HEALTH_DRIFT_PATCH_COUNT=0
FORK_HEALTH_LOCKSTEP_STATUS=""
FORK_HEALTH_LOCKSTEP_VENDORED=""
FORK_HEALTH_LOCKSTEP_FLEET=""
FORK_HEALTH_HEALTHY_SINCE=""

# fork_health_reset — the walk calls this once per fork, before the row loop.
# EXPORTING is the point: the Python step reads these through the environment
# (the house pattern — exported globals are the return channel). Setting them
# as plain shell vars would make every axis emit its default, silently.
fork_health_reset() {
  export FORK_HEALTH_LAG_IDENTITY_STATE=""
  export FORK_HEALTH_LAG_IDENTITY=""
  export FORK_HEALTH_LAG_REMOTE_LATEST=""
  export FORK_HEALTH_LAG_ROWS_BEHIND=""
  export FORK_HEALTH_TRUNK_PENDING=""
  export FORK_HEALTH_DRIFT_LOST=""
  export FORK_HEALTH_DRIFT_PATCH_COUNT=0
  export FORK_HEALTH_LOCKSTEP_STATUS=""
  export FORK_HEALTH_LOCKSTEP_VENDORED=""
  export FORK_HEALTH_LOCKSTEP_FLEET=""
  export FORK_HEALTH_HEALTHY_SINCE=""
}

# fork_health_row <ours-ref> — record the lag axes for one mapping row.
# REQUIRES the caller to have set IDENTITY / IDENTITY_STATE / REMOTE_LATEST
# for this row (derive_upstream_identity does exactly that; the walk already
# calls it in mapping_maybe_cut / mapping_release_report). A row that failed
# to derive contributes "none".
fork_health_row() {
  local ours="$1"
  local state="${IDENTITY_STATE:-none}" ident="${IDENTITY:-}" remote="${REMOTE_LATEST:-}"
  case "$state" in
    behind)
      [ -n "$FORK_HEALTH_LAG_ROWS_BEHIND" ] && FORK_HEALTH_LAG_ROWS_BEHIND="$FORK_HEALTH_LAG_ROWS_BEHIND,"
      FORK_HEALTH_LAG_ROWS_BEHIND="${FORK_HEALTH_LAG_ROWS_BEHIND}${ours}:${ident:-none}<${remote}"
      # first behind row wins: it is the one a human must map first
      [ -z "$FORK_HEALTH_LAG_IDENTITY_STATE" ] && {
        FORK_HEALTH_LAG_IDENTITY_STATE="behind"
        FORK_HEALTH_LAG_IDENTITY="$ident"
        FORK_HEALTH_LAG_REMOTE_LATEST="$remote"
      }
      ;;
    exact)
      [ -z "$FORK_HEALTH_LAG_IDENTITY_STATE" ] || [ "$FORK_HEALTH_LAG_IDENTITY_STATE" = "exact" ] && {
        FORK_HEALTH_LAG_IDENTITY_STATE="exact"
        FORK_HEALTH_LAG_IDENTITY="$ident"
      }
      ;;
    *)
      [ -z "$FORK_HEALTH_LAG_IDENTITY_STATE" ] && FORK_HEALTH_LAG_IDENTITY_STATE="none"
      ;;
  esac
}

# fork_health_trunk <trunk> <ours-ref> <count> — record delta-trunk lag. The
# walk prints this number as prose already (mapping-mode.sh "trunk: N commit(s)
# pending"); recording it is the difference between a log line nobody reads
# and a field the UI shows. The SMALLEST count across rows is what we report
# (one row already carrying the trunk means the fork is not blind to it).
fork_health_trunk() {
  local count="$1"
  if [ -z "$FORK_HEALTH_TRUNK_PENDING" ] || [ "$count" -lt "$FORK_HEALTH_TRUNK_PENDING" ]; then
    FORK_HEALTH_TRUNK_PENDING="$count"
  fi
}

# fork_health_patches <workdir> <ours-ref> — check the def's patch signatures
# against the line WITHOUT checking out anything (git grep against a ref).
# Reports per-file status into FORK_HEALTH_DRIFT_LOST; never fails. Mirrors
# checks/gate-resolved.sh gate 4 and sync-fork.sh's patch loop.
fork_health_patches() {
  local workdir="$1" ours="$2" n i file sig found
  n=$(read_yaml '.patches | length' 2>/dev/null || echo 0)
  # count once per def (the same .patches[] list is checked per row); a lost
  # file is recorded once even when several rows miss it.
  [ "$FORK_HEALTH_DRIFT_PATCH_COUNT" = "0" ] && FORK_HEALTH_DRIFT_PATCH_COUNT="$n"
  for i in $(seq 0 $((n - 1))); do
    file=$(read_yaml ".patches[$i].file")
    sig=$(read_yaml ".patches[$i].signature")
    [ -z "$file" ] && [ -z "$sig" ] && continue
    found=$( { [ -n "$sig" ] && git -C "$workdir" grep -cF -- "$sig" "origin/$ours" -- "$file" 2>/dev/null || true; } | head -1)
    if [ -z "$found" ] && ! printf '%s' "$FORK_HEALTH_DRIFT_LOST" | grep -qF -- "\"$file\""; then
      [ -n "$FORK_HEALTH_DRIFT_LOST" ] && FORK_HEALTH_DRIFT_LOST="$FORK_HEALTH_DRIFT_LOST,"
      FORK_HEALTH_DRIFT_LOST="${FORK_HEALTH_DRIFT_LOST}\"$file\""
    fi
  done
}

# fork_health_lockstep <workdir> <ours-ref> — vendored tag vs fleet OCI tag.
# The def opts in by naming the ONE fact it does not already carry:
#   lockstep:
#     fleet_channel: 17.0.Z-dev                 # tag prefix the fleet consumes
#     vendored_tag: <pattern>                   # optional, defaults per line
#     fleet_image: <registry/repo>              # OPTIONAL OVERRIDE ONLY
# fleet_image DEFAULTS to .release.image_registry — the def already states the
# image it publishes, and k8-config's check-fork-lockstep.sh derives the same
# fact from the same key, so restating it would be two declarations of one
# fact drifting the first time a fork renames its image. A def with no .lockstep
# (or missing either side) emits {"status":"not-configured"} and returns 0.
# The fleet tag is LISTED from the registry (anonymous pull token + tag
# listing); on any network/parse failure the status is "unknown", never
# "mismatch" — a registry outage is not drift.
fork_health_lockstep() {
  local workdir="$1" ours="$2" image channel tag vendored fleet
  channel=$(read_yaml '.lockstep.fleet_channel // ""')
  # ONE declaration of the fleet image, NOT two: the def ALREADY states which
  # image it publishes (.release.image_registry), and check-fork-lockstep.sh
  # (k8s-config, the MR-time guard) derives the SAME fact from the SAME key.
  # Restating it as .lockstep.fleet_image would be a second source of truth
  # for one fact — the drift class this whole emitter exists to kill, and the
  # two would disagree the first time a fork renamed its image. So the channel
  # is the ONLY thing a def must add: it is the fact the def does not otherwise
  # carry (which tag PREFIX the fleet consumes).
  # .lockstep.fleet_image remains a valid OVERRIDE for the one legitimate case:
  # a fork whose fleet image is NOT the image its release flow publishes.
  image=$(read_yaml '.lockstep.fleet_image // .release.image_registry // ""')
  if [ -z "$image" ] || [ -z "$channel" ]; then
    # NOT CONFIGURED, and NOT because of a fault: without BOTH sides the
    # comparison does not exist. An opted-out def can never produce a false
    # alarm — that polarity is the reason the axis is def-opt-in at all.
    FORK_HEALTH_LOCKSTEP_STATUS="not-configured"
    return 0
  fi

  # the vendored side: the -rezus release the line's HEAD carries. Tags are
  # upstream-mirrored + -rezus.NN (#627 contract), so the line's identity plus
  # its highest ordinal IS the vendored artifact. No tag → the line has never
  # been released, which is itself the signal.
  vendored=$(git -C "$workdir" tag --list --merged "origin/$ours" 2>/dev/null | grep -E -- '-rezus\.[0-9]+$' | sort -V | tail -1)
  export FORK_HEALTH_LOCKSTEP_VENDORED="${vendored:-none}"

  fleet=$(fork_health_registry_latest_tag "$image" "$channel" 2>/dev/null || true)
  export FORK_HEALTH_LOCKSTEP_FLEET="${fleet:-}"

  # ORDER MATTERS, AND THE EMPTY LOCAL IS NOT THE STRING "none": the exported
  # global carries the display default, the local stays empty for an untagged
  # line. An untagged line must report unreleased-pending even when the
  # registry is down — "the line was never released" is a fact we hold, while
  # "the fleet tag is unknown" must never be turned into a drift claim.
  if [ -z "$vendored" ]; then
    FORK_HEALTH_LOCKSTEP_STATUS="unreleased-pending"
    return 0
  fi
  if [ -z "$fleet" ]; then
    FORK_HEALTH_LOCKSTEP_STATUS="unknown"
    return 0
  fi
  # compare the upstream-mirrored part of both identities: the fleet consumes
  # a DEV build of the line, so equality is on the mirrored identity the dev
  # tag was built from (17.0.2-dev.000123 ↔ v17.0.2-rezus.N ⇒ same 17.0.2).
  local vf vf_id
  vf=$(printf '%s' "$fleet" | sed -E 's/^([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/')
  vf_id=$(printf '%s' "$vendored" | sed -E 's/^v?([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/')
  if [ "$vf" = "$vf_id" ]; then
    FORK_HEALTH_LOCKSTEP_STATUS="lockstep"
  else
    FORK_HEALTH_LOCKSTEP_STATUS="mismatch"
  fi
}

# fork_health_registry_latest_tag <image> <channel-prefix> — newest tag of
# <image> whose name starts with the channel prefix. GHCR: anonymous pull
# token, then the paginated tag list; DOCKER HUB: tokenless listing. Prints
# the newest matching tag (version sort) or nothing.
# Test seam (house style: HARMOSTES_SYNC_CHILD in sync-fork.sh): when set,
# the tag list comes from this command instead of the network, so the suite
# stays hermetic and deterministic. Receives image and prefix as argv.
fork_health_registry_latest_tag() {
  local image="$1" prefix="${2:-}" host repo token url tags
  if [ -n "${HARMOSTES_REGISTRY_TAGS_CMD:-}" ]; then
    tags=$(HARMOSTES_IMAGE="$image" HARMOSTES_PREFIX="$prefix" bash -c "${HARMOSTES_REGISTRY_TAGS_CMD}" 2>/dev/null || true)
    if [ -n "$prefix" ]; then
      printf '%s\n' "$tags" | grep -E "^${prefix}" | sort -V | tail -1
    else
      printf '%s\n' "$tags" | grep -vE '^sha256:' | sort -V | tail -1
    fi
    return 0
  fi
  host="${image%%/*}"; repo="${image#*/}"; page=0
  url=""
  token=""
  case "$host" in
    ghcr.io)
      url="https://ghcr.io/v2/${repo}/tags/list"
      # anonymous pull token: OUR packages are PRIVATE, so a tag listing needs
      # it — verified: an unauthenticated request 403s with "requested access
      # to the resource is denied". A fork whose listing cannot be fetched
      # therefore reports "unknown", never a comparison.
      token=$(curl -fsS -m 20 "https://ghcr.io/token?scope=repository:${repo}&service=ghcr.io" 2>/dev/null \
        | python3 -c 'import json,sys;print(json.load(sys.stdin).get("token",""))' 2>/dev/null || true)
      ;;
    docker.io) url="https://hub.docker.com/v2/repositories/${repo}/tags?page_size=100" ;;
    *) printf ''; return 0 ;;
  esac
  # PAGINATED, and this is CORRECTNESS not tidiness. Both registries cap a
  # page at ~100 tags and say whether there is another one (OCI: a Link
  # rel="next" header; Docker Hub: a "next" field in the body). The OLD code
  # took the FIRST page only, so sort -V ran over a TRUNCATED set and picked
  # the WRONG "newest" — which reports a FALSE lockstep mismatch. A false
  # alarm is worse than silence: once an operator has seen one, they are
  # entitled to discount the whole channel. The walk (weekly, ~60s budget) is
  # the reason for the 20-page BOUND: an unbounded follow would hang on a
  # registry that repeats its own link. HITTING the bound ends the scan
  # WITHOUT claiming the newest tag SEEN is the newest there IS — the caller
  # turns an empty answer into "unknown", never into a wrong "lockstep".
  tags=""
  while [ -n "$url" ] && [ "$page" -lt 20 ]; do
    hdr=$(mktemp); page=$((page + 1))
    body=$(curl -fsS -m 30 -D "$hdr" -H "Authorization: Bearer ${token:-}" "$url" 2>/dev/null)
    if [ -z "$body" ]; then rm -f "$hdr"; break; fi
    tags="$tags
$(printf '%s\n' "$body" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
items = d.get("tags") if "tags" in d else [t["name"] for t in d.get("results", [])]
print("\n".join(items or []))' 2>/dev/null)"
    # next-page link, host-specific in shape, one extraction each.
    url=$(grep -i '^link:' "$hdr" 2>/dev/null | tr ',' '\n' \
          | grep 'rel="next"' | sed -n 's/.*<\([^>]*\)>.*/\1/p' | head -1)
    if [ -z "$url" ]; then
      url=$(printf '%s' "$body" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("next") or "")
except Exception:
    print("")' 2>/dev/null)
    fi
    rm -f "$hdr"
  done
  if [ -n "$url" ]; then
    # either a next page remains past the bound, or a page FETCH FAILED leaving
    # $url pointing at the page that never arrived: both mean the set is
    # INCOMPLETE, so refuse to name a newest at all (an empty answer is the
    # caller's "unknown", and "unknown" is never rendered as drift).
    printf ''
    return 0
  fi
  if [ -n "$prefix" ]; then
    printf '%s\n' "$tags" | grep -E "^${prefix}" | sort -V | tail -1
  else
    printf '%s\n' "$tags" | grep -vE '^sha256:' | sort -V | tail -1
  fi
}

# fork_health_merge — one-shot gather for the MERGE transport (dapr, signoz,
# semaphore: whole-repo forks whose walk has no rows). It calls the SAME
# recorders mapping mode uses; a second emitter with its own numbers would be
# a second truth, and the two disagreeing silently is the failure class this
# axis exists to kill. Identity comes from whatever the tag phase derived
# (unset -> "none", honest); patches are checked against the release branch
# WITHOUT a checkout (their gate-4 mirror); lockstep opts in per def exactly
# like mapping mode. Never fails: by polarity the emitter reports, the gates
# block.
fork_health_merge() {
  local workdir="$1" ours="$2"
  fork_health_reset
  fork_health_row "$ours"
  fork_health_patches "$workdir" "$ours"
  fork_health_lockstep "$workdir" "$ours"
}

# fork_health_emit_json <fork> — the walk's LAST stdout line. The kernel keeps
# {artifact, changed, event, status}; everything structured rides "event".
#
# "changed" MUST stay true on a green walk: mapping defs have never reported
# false (the wrapper's no-op grep matches a banner mapping mode does not print
# — it prints "⊇ holds — no-op"), and changed:false marks the node SKIPPED, so
# the graph's conditional edges stop traversing and the deploy tail of the
# workflow would silently stop running. Do NOT "optimize" this to the walk's
# actual productivity without first checking the template's edge conditions.
fork_health_emit_json() {
  # changed is an ARG because the transports differ: mapping mode must keep
  # it TRUE (a false there marks the node SKIPPED and stops the graph's
  # deploy tail), while a merge-mode no-op run is genuinely unchanged and
  # already reported false through the wrapper's banner grep. Default stays
  # true so the mapping call site is untouched.
  local fork="$1" changed="${2:-true}"
  export FORK_HEALTH_CHANGED="$changed"
  python3 - "$fork" <<PY
import json, sys, os
fork = sys.argv[1]
CHANGED = os.environ.get("FORK_HEALTH_CHANGED", "true") == "true"
event = {
  "lag": {
    "identity_state": os.environ.get("FORK_HEALTH_LAG_IDENTITY_STATE", "none"),
    "identity": os.environ.get("FORK_HEALTH_LAG_IDENTITY", ""),
    "remote_latest": os.environ.get("FORK_HEALTH_LAG_REMOTE_LATEST", ""),
    "rows_behind": [r for r in os.environ.get("FORK_HEALTH_LAG_ROWS_BEHIND", "").split(",") if r],
    "trunk_commits_pending": int(os.environ.get("FORK_HEALTH_TRUNK_PENDING", "0") or 0),
  },
  "drift": {
    "patches_checked": int(os.environ.get("FORK_HEALTH_DRIFT_PATCH_COUNT", "0") or 0),
    "signatures_lost": json.loads(os.environ.get("FORK_HEALTH_DRIFT_LOST") or "[]"),
  },
  "lockstep": {
    "status": os.environ.get("FORK_HEALTH_LOCKSTEP_STATUS", "not-configured"),
    "vendored_tag": os.environ.get("FORK_HEALTH_LOCKSTEP_VENDORED", ""),
    "fleet_image_tag": os.environ.get("FORK_HEALTH_LOCKSTEP_FLEET", ""),
  },
}
print(json.dumps({"changed": CHANGED, "artifact": "fork-health-%s" % fork, "event": event}, sort_keys=False))
PY
}
