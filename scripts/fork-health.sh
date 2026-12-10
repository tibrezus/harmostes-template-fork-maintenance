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
  # .lockstep.fleet_channel is NOT a literal PREFIX TO BE MAINTAINED BY HAND.
  # Written literally (the original shape: "16.0.5-dev", "17.0.Z-dev") it goes
  # SILENTLY WRONG the moment the line's identity moves — dapr's fleet at
  # v1.19.0-rezus.2 with a declared channel "v1.19.0-rezus" lists NOTHING
  # once the line cuts v1.20.0, and the axis reports "unknown" forever with
  # no def edit and no warning: a config value that must be re-edited every
  # release is a second source of truth for a fact the engine computes.
  # So the IDENTITY part of the channel is DERIVED from the row's own identity
  # (IDENTITY / the line the caller just derived), and the def states ONLY
  # WHICH BUILD OF that identity the fleet consumes:
  #    lockstep: { consumes: dev }    → prefix "<identity>-dev"
  #    lockstep: { consumes: rezus }  → prefix "<identity>-rezus"
  # One short value per fork, and it cannot go stale. A literal channel is
  # still honoured when given (an override for a fork whose fleet is on an
  # identity OTHER than the line's — which is itself a finding the axis
  # should be able to express).
  consumes=$(read_yaml '.lockstep.consumes // ""')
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
  # the channel, derived when the def only said WHICH build it consumes.
  # IDENTITY is the row's own mirrored upstream identity, derived moments
  # earlier by the same walk that calls this — re-reading it, not re-deriving
  # it. No identity yet (a line that has never resolved one) means no channel
  # can be composed: not-configured, honest about which half is missing.
  if [ -z "$channel" ] && [ -n "$consumes" ] && [ -n "${IDENTITY:-}" ]; then
    channel=$(printf '%s' "$IDENTITY" | sed -E 's/^v?([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/')-"$consumes"
  fi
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
  # The upstream-mirrored IDENTITY of each side, PARSED THE SAME WAY ON BOTH.
  # This was not symmetric: the fleet side was anchored to a DIGIT while the
  # vendored side allowed an optional "v". The pins the fleet ACTUALLY runs
  # for dapr and signoz are "v1.19.0-rezus.2" / "v0.145.0-rezus.5" — leading
  # v — so the fleet regex left the WHOLE tag while the vendored side reduced
  # to "1.19.0": one identity, two parses, answer MISMATCH on EVERY run of an
  # opted-in fork. A permanent false alarm is worse than silence — an
  # operator who has seen one is entitled to discount the channel.
  # (Latent, not live: no fork has opted in yet, which is the point of the
  # k8s-config opt-in this enables. Checked against the real pins, not the
  # dev-channel tags the fixture happens to use.)
  #
  # An identity that DID NOT parse is "unknown", never "mismatch": the
  # comparison does not exist for a tag shape this code does not know, and
  # claiming drift from an unparseable tag is the same false-alarm class.
  #
  # DIRECTION IS DELIBERATELY NOT SPLIT YET. "the fleet runs an identity the
  # line does not ship" and "the line moved and the fleet has not followed"
  # are different facts with different remedies — only the first is an alarm
  # — but neither the UI projection nor the alert vocabulary can act on a
  # split today, and a status no consumer reads is a word, not a signal.
  # Filed as the follow-up rather than minted half-supported.
  local vf vi vo
  # see fork_health_identity_key / fork_health_compare below: the IDENTITY of
  # each side is parsed by ONE function, and the -rezus ORDINAL is compared
  # only when BOTH sides carry one. Rationale (the shapes the fleet actually
  # pins, not the dev tags the fixture happens to use) is on those functions.
  # An unparseable shape answers "unknown", never drift; DIRECTION is split
  # because in every live pin shape the line can sit legitimately ahead of
  # the fleet while the Flux ImagePolicy catches up, and crying wolf on a
  # NORMAL transient is how a channel gets ignored.
  fork_health_compare "$fleet" "$vendored"
}

# fork_health_identity_key <tag> — splits one tag into its MIRRORED IDENTITY
# and its -rezus ORDINAL, into the two globals below (a delimited return would
# be parsed by the caller; house pattern here is exported globals, as the rest
# of this file already uses).
#   X.Y.Z-dev.NNNNNN → identity X.Y.Z,          ordinal ""  (a dev build is
#                                                      the line plus OUR build
#                                                      counter, which the
#                                                      fleet does not track)
#   vX.Y.Z-rezus.N   → identity X.Y.Z, ordinal N   (OUR release: the ordinal
#                                                      IS the fact — a fleet
#                                                      on -rezus.2 while the
#                                                      line ships -rezus.3
#                                                      is on a SUPERSEDED
#                                                      BUILD, and reducing
#                                                      both to X.Y.Z made that
#                                                      read "lockstep": a
#                                                      silent miss, the inverse
#                                                      of a false alarm and
#                                                      just as bad, because
#                                                      nothing would ever look)
#   anything else    → empty identity: no comparison exists.
# THE "did it parse" TEST is each shape's OWN anchored regex, never "key ≠
# input": for a release tag the key legitimately IS the tag, and that
# comparison called a good release unparseable.
fork_health_identity_key() {
  local tag="${1#v}" ident ord
  FORK_HEALTH_IDENTITY_PART=""; FORK_HEALTH_ORDINAL_PART=""
  if printf '%s' "$tag" | grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?-dev\.[0-9]+$'; then
    ident=$(printf '%s' "$tag" | sed -E 's/^([0-9]+\.[0-9]+(\.[0-9]+)?)-dev\.[0-9]+$/\1/')
    ord=""
  elif printf '%s' "$tag" | grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?-rezus\.[0-9]+$'; then
    ident=$(printf '%s' "$tag" | sed -E 's/^([0-9]+\.[0-9]+(\.[0-9]+)?)-rezus\.[0-9]+$/\1/')
    ord=$(printf '%s' "$tag"  | sed -E 's/^[0-9]+\.[0-9]+(\.[0-9]+)?-rezus\.([0-9]+)$/\2/')
  else
    return 0
  fi
  FORK_HEALTH_IDENTITY_PART="$ident"; FORK_HEALTH_ORDINAL_PART="$ord"
}

# fork_health_compare <fleet-tag> <vendored-tag> — the axis, in the order the
# facts actually branch on: IDENTITY first, then the ORDINAL only when BOTH
# sides carry one. The ordinal comparison is skipped when only one side has
# it: that is the DEV-consumption case (the fleet runs a build of the line,
# the ordinals count OUR addon builds), and comparing across that asymmetry
# would invent a difference that does not exist.
fork_health_compare() {
  local fi oi vi vo
  fork_health_identity_key "$1"; fi="$FORK_HEALTH_IDENTITY_PART"; oi="$FORK_HEALTH_ORDINAL_PART"
  fork_health_identity_key "$2"; vi="$FORK_HEALTH_IDENTITY_PART"; vo="$FORK_HEALTH_ORDINAL_PART"
  if [ -z "$fi" ] || [ -z "$vi" ]; then
    FORK_HEALTH_LOCKSTEP_STATUS="unknown"; return 0
  fi
  if [ "$fi" != "$vi" ]; then
    # not even the same upstream identity, and WHICH WAY ROUND is the whole
    # diagnosis. sort|head gives the MINIMUM: fleet lower means the LINE moved
    # and the policy has not followed (transient); fleet higher means the
    # pin runs an identity this fork never released (or the line was reset
    # under it) — that one is the alarm.
    if [ "$(printf '%s\n%s\n' "$vi" "$fi" | sort -V | head -1)" = "$fi" ]; then
      FORK_HEALTH_LOCKSTEP_STATUS="fleet-behind"
    else
      FORK_HEALTH_LOCKSTEP_STATUS="fleet-ahead"
    fi
    return 0
  fi
  if [ -n "$oi" ] && [ -n "$vo" ] && [ "$oi" != "$vo" ]; then
    # same line, different BUILD of it: the ordinal is the whole fact. fleet
    # ordinal LOWER = the pin is a SUPERSEDED build (the silent miss this
    # fix exists for); HIGHER = the pin runs a release the line does not
    # carry. Same direction rule as the identity case: MINIMUM first.
    if [ "$(printf '%s\n%s\n' "$vo" "$oi" | sort -n | head -1)" = "$oi" ]; then
      FORK_HEALTH_LOCKSTEP_STATUS="fleet-behind"
    else
      FORK_HEALTH_LOCKSTEP_STATUS="fleet-ahead"
    fi
    return 0
  fi
  FORK_HEALTH_LOCKSTEP_STATUS="lockstep"
}

# lockstep STATUS VOCABULARY — the wall projection and fork_alert_conditions
# switch on EXACTLY these; a status neither consumer reads is a word, not a
# signal, so a new one must land in BOTH at once:
#   lockstep | fleet-ahead | fleet-behind | unreleased-pending
#   | unknown | not-configured.
# "mismatch" is the pre-split spelling: STILL RENDERED (records already stored
# on live attempts must keep painting) and NO LONGER EMITTED.

# lockstep STATUS VOCABULARY — the wall projection and fork_alert_conditions
# switch on EXACTLY these; a status neither consumer reads is a word, not a
# signal, so a new one must land in BOTH at once:
#   lockstep | fleet-ahead | fleet-behind | unreleased-pending
#   | unknown | not-configured.
# "mismatch" is the pre-split spelling: STILL RENDERED (records already stored
# on live attempts must keep painting) and NO LONGER EMITTED.

# fork_health_registry_latest_tag <image> <channel-prefix> — newest tag of
# <image> whose name starts with the channel prefix. GHCR: anonymous pull
# token, then the paginated tag list; DOCKER HUB: tokenless listing. Prints
# the newest matching tag (version sort) or nothing.
# Test seam (house style: HARMOSTES_SYNC_CHILD in sync-fork.sh): when set,
# the tag list comes from this command instead of the network, so the suite
# stays hermetic and deterministic. Receives image and prefix as argv.
fork_health_registry_latest_tag() {
  local image="$1" prefix="${2:-}" host repo token url tags url_scheme page
  if [ -n "${HARMOSTES_REGISTRY_TAGS_CMD:-}" ]; then
    tags=$(HARMOSTES_IMAGE="$image" HARMOSTES_PREFIX="$prefix" bash -c "${HARMOSTES_REGISTRY_TAGS_CMD}" 2>/dev/null || true)
    fork_health_pick_newest "$tags" "$prefix"
    return 0
  fi
  # page COUNTER is part of the caller's local list, NOT a global: a global
  # counter would carry over to the next fork's row in the same walk and that
  # row would hit the 20-page bound before fetching a single page — i.e. every
  # fork after the first permanently answering "unknown".
  host="${image%%/*}"; repo="${image#*/}"; page=0; url_scheme=""
  # HARMOSTES_REGISTRY_URL is the TEST-ONLY seam for the FETCH LOOP ITSELF
  # (the tag-list command seam above bypasses the loop entirely, which is
  # exactly why a pagination bug could ship green: no fixture ever asked for
  # a second page). When set, it IS the first page URL and the origin the
  # relative Link resolves against; the loop below is otherwise unchanged,
  # so what the test exercises is the production walk.
  if [ -n "${HARMOSTES_REGISTRY_URL:-}" ]; then
    url="$HARMOSTES_REGISTRY_URL"
    url_scheme="${HARMOSTES_REGISTRY_URL%%/v2/*}"; url_scheme="${url_scheme%%/api/*}"
    token="${HARMOSTES_REGISTRY_TOKEN:-}"
    fork_health_fetch_pages "$url" "$url_scheme" "$token"
    fork_health_pick_newest "$FORK_HEALTH_REGISTRY_TAGS" "$prefix"
    return 0
  fi
  url=""
  token=""   # the exchange result; the Basic credential below is FORK_TOKEN,
             # never this variable — do not confuse the two.
  case "$host" in
    ghcr.io)
      url="https://ghcr.io/v2/${repo}/tags/list"; url_scheme="https://ghcr.io"
      # THE TOKEN EXCHANGE IS CREDENTIALED, NOT ANONYMOUS — and the
      # credential is a token the job ALREADY HAS, not a new secret.
      # Verified from this sandbox (no cluster access) against the live
      # registry: the anonymous exchange mints a token, but that token 403s
      # on EVERY manifest of our four published images, because ghcr grants
      # an anonymous pull token only for PUBLIC packages. So the OLD code
      # reached a PRIVATE image, got nothing, and reported "unknown" —
      # forever, silently, for any fork that opted in: observability that
      # only ever says "I cannot see" is noise with a label.
      # The fork def declares the PAT the job runs with (fork.token_env →
      # FORK_TOKEN here, already forwarded by the worker's jobEnvAllowlist),
      # and GHCR accepts "<any-username>:<that token>" as Basic auth on the
      # token exchange; the registry then mints a real pull token scoped
      # to the package the org already owns. NO new secret, NO new permission
      # — one already-authenticated fact reused.
      # Without FORK_TOKEN the anonymous path is still tried: public packages
      # (upstream images a fork mirrors) work with it, and an unreachable
      # private listing still degrades to "unknown", never to a comparison.
      if [ -n "${FORK_TOKEN:-}" ]; then
        token=$(curl -fsS -m 20 -u "rezuscloud:${FORK_TOKEN}" \
          "https://ghcr.io/token?scope=repository:${repo}&service=ghcr.io" 2>/dev/null \
          | python3 -c 'import json,sys;print(json.load(sys.stdin).get("token",""))' 2>/dev/null || true)
      else
        token=$(curl -fsS -m 20 "https://ghcr.io/token?scope=repository:${repo}&service=ghcr.io" 2>/dev/null \
          | python3 -c 'import json,sys;print(json.load(sys.stdin).get("token",""))' 2>/dev/null || true)
      fi
      ;;
    docker.io) url="https://hub.docker.com/v2/repositories/${repo}/tags?page_size=100"; url_scheme="https://hub.docker.com" ;;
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
  fork_health_fetch_pages "$url" "$url_scheme" "$token"
  fork_health_pick_newest "$FORK_HEALTH_REGISTRY_TAGS" "$prefix"
}

# the page walk, shared VERBATIM by the host-derived path and the test seam:
# one implementation of "follow the registry until the set is complete",
# so a fixture cannot pass where production fails.
fork_health_fetch_pages() {
  local u="$1" origin="${2:-}" auth="${3:-}" hdr body
  tags=""
  while [ -n "$u" ] && [ "$page" -lt 20 ]; do
    hdr=$(mktemp); page=$((page + 1))
    body=$(curl -fsS -m 30 -D "$hdr" -H "Authorization: Bearer ${auth:-}" "$u" 2>/dev/null)
    if [ -z "$body" ]; then rm -f "$hdr"; break; fi
    tags="$tags
$(printf '%s\n' "$body" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
items = d.get("tags") if "tags" in d else [t["name"] for t in d.get("results", [])]
print("\n".join(items or []))' 2>/dev/null)"
    # next-page link, host-specific in shape, one extraction each — and it
    # may be a RELATIVE PATH: the Link GHCR actually returns is
    # </v2/rezuscloud/forgejo/tags/list?last=...>; rel="next", a path with
    # no scheme or host. Curling that verbatim fails on the SECOND page,
    # which (see the bound below) means an INCOMPLETE set, which means the
    # axis refuses to answer — so a multi-page package was permanently
    # "unknown" while a single-page one (fewer than 100 tags) worked, and
    # the hermetic fixtures, whose stubs never paginate, could not see it.
    # Resolve against the host we started from; a value that IS absolute
    # passes through unchanged.
    u=$(grep -i '^link:' "$hdr" 2>/dev/null | tr ',' '\n' \
          | grep 'rel="next"' | sed -n 's/.*<\([^>]*\)>.*/\1/p' | head -1)
    case "$u" in /*) u="${origin}${u}" ;; esac
    if [ -z "$u" ]; then
      u=$(printf '%s' "$body" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("next") or "")
except Exception:
    print("")' 2>/dev/null)
    fi
    rm -f "$hdr"
  done
  # INCOMPLETE SET => refuse to answer. Either a next page remained past the
  # 20-page bound, or a page FETCH FAILED and $u names the page that never
  # arrived. Both mean the newest tag seen may not be the newest that EXISTS,
  # and a wrong newest is a wrong lockstep — worse than no lockstep. The
  # empty set is the caller's "unknown", which no consumer renders as drift.
  if [ -n "$u" ]; then
    FORK_HEALTH_REGISTRY_TAGS=""
    return 0
  fi
  FORK_HEALTH_REGISTRY_TAGS="$tags"
}

# fork_health_pick_newest <tags> <prefix> — the newest tag of a shape this
# axis can COMPARE, and the ONE place that rule lives (both the stubbed and
# the live listing go through it, so a fixture cannot pass where production
# fails).
#
# WHY FILTERING IS REQUIRED AT ALL — verified against the LIVE registry,
# which no fixture can reach: ghcr publishes one release as SEVERAL tags
# (v1.19.0-rezus.2 plus its per-arch children -amd64 / -arm64), and forgejo
# additionally carries per-commit and variant tags (16.0.2-rezus.1-61784439aa29
# …-rootless, dev-11951c39). sort -V ranks the SUFFIXED tag ABOVE the
# canonical one, so the code named "v1.19.0-rezus.2-arm64" as the fleet tag,
# fork_health_identity_key found NO shape match, and the axis answered
# "unknown" on a package it had just read perfectly. A tag the comparison
# cannot parse must never win the "newest" slot; the filter also drops sha256
# manifest entries and floating tags (latest, dev, next).
fork_health_pick_newest() {
  local tags="$1" prefix="${2:-}" cand
  cand=$(printf '%s\n' "$tags" \
    | grep -E '^v?([0-9]+\.[0-9]+(\.[0-9]+)?-(dev\.[0-9]+|rezus\.[0-9]+))$')
  [ -n "$cand" ] && [ -n "$prefix" ] && cand=$(printf '%s\n' "$cand" | grep -E "^v?${prefix}")
  [ -z "$cand" ] && return 0
  printf '%s\n' "$cand" | sort -V | tail -1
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
