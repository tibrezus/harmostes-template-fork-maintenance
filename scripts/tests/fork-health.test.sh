#!/usr/bin/env bash
# Tests for the fork-health emitter (rezusforks/forgejo-monorepo#98, phase 3):
# lag, drift and lockstep must leave the walk as MACHINE-READABLE data, not
# prose only.
#
# WHY THIS IS A CONTRACT AND NOT A CONVENIENCE: the kernel parses ONLY the
# LAST stdout line as JSON and keeps exactly {artifact, changed, event, status}
# (kernel internal/worker/plugin.go:36-41) — a top-level "message" is dropped.
# So an emitter that is not the last line, or that nests under a non-"event"
# key, contributes NOTHING to the attempt timeline no matter how correct its
# numbers are. Scenario 3 fails that case DELIBERATELY (the walk's prose ends
# with a ::notice:: line) to pin the ordering requirement rather than assume it.
#
# THE THREE AXES:
#   1. lag — a row whose upstream release is not in the tree reports
#      identity_state "behind" + the remote release, plus trunk lag. That state
#      is exactly what every consumer REFUSES to MINT on, i.e. UNRELEASED-PENDING.
#   2. drift — a def patch signature lost on the line is listed in
#      drift.signatures_lost while the walk stays GREEN (by polarity: declared
#      regressions block via the gates; the emitter only reports).
#   3. lockstep — def opts in (.lockstep). Fleet tag (registry, stubbed here
#      by HARMOSTES_REGISTRY_TAGS_CMD) vs the line's -rezus identity:
#      same upstream-mirrored part -> "lockstep"; different -> "mismatch";
#      line never released -> "unreleased-pending"; registry unreachable ->
#      "unknown" (a network fault is NEVER drift).
#
# Hermetic: file:// bare repos, platform: local, stub validation delegate,
# stubbed registry tag list.
#
# Run: bash scripts/tests/fork-health.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }

WORK=$(mktemp -d /var/tmp/fh.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
git config --global user.email t@local >/dev/null 2>&1 || true
git config --global user.name test >/dev/null 2>&1 || true
git config --global init.defaultBranch master >/dev/null 2>&1 || true

command -v python3 >/dev/null 2>&1 || { echo "python3 required (the emitter's JSON step)"; exit 1; }

# jq-free field reader for the assertions (python is already a dependency)
field() { printf '%s' "$1" | python3 -c 'import json,sys;print(json.loads(sys.stdin.read())["event"]'$2')' 2>/dev/null; }
lastjson() { printf '%s\n' "$1" | tail -1; }
lastline() { printf '%s\n' "$1" | sed '/^[[:space:]]*$/d' | tail -1; }

# ── fixture (house style, copied from mapping-propagate.test.sh) ───────────
# THE UPSTREAM IS A BARE REPO: the walk's validation delegate runs INSIDE a
# clone of $UP, so $UP's HEAD must exist — an init'ed bare repo with an
# unborn HEAD makes the clone itself fail. Seeding it with master (a base
# commit every line shares) is what makes the upstream cloneable.
UP="$WORK/up.git"; FORK="$WORK/fork.git"
git init -q --bare "$UP"
U="$WORK/u"; git init -q "$U"
( cd "$U"
  git remote add origin "$UP"
  echo r1 > f && git add f && git commit -qm r1 && git tag v16.0.0
  git push -q origin master refs/tags/v16.0.0
  git checkout -qb v16.0/line
  echo line > line.txt && git add line.txt && git commit -qm "line commit"
  git push -q origin v16.0/line
  git checkout -q master
  echo newer > newer.txt && git add newer.txt && git commit -qm "newer upstream release"
  git tag v16.0.5
  git push -q origin master refs/tags/v16.0.5 )

git init -q --bare "$FORK"
F="$WORK/f"; git init -q "$F"
( cd "$F"
  git fetch -q "$UP" v16.0/line
  git checkout -q -b rezus/16 FETCH_HEAD
  # the patched file the def's signature must find
  printf 'RZ_MARKER_KEEP\n' > patched.txt && git add patched.txt && git commit -qm "fork: patch"
  git checkout -qb rezus/dev rezus/16
  git commit -q --allow-empty -m "RZ/feat: trunk only"
  git remote add origin "$FORK"
  git push -q origin rezus/16 rezus/dev )
git --git-dir="$FORK" symbolic-ref HEAD refs/heads/rezus/16

FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/"
cat > "$FM/stub-validate.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$FM/stub-validate.sh"

write_def() {
  local file="$1" lockstep="$2" sig="$3"
  cat > "$FM/forks/health.yaml" <<EOF
name: health
mode: mapping
upstream:
  url: $UP
fork:
  url: $FORK
  platform: local
  delta_trunk: rezus/dev
validation_command: $FM/stub-validate.sh
patches:
  - file: patched.txt
    description: "the fork patch"
    signature: "$sig"
mappings:
  - theirs: v16.0/line
    ours: rezus/16
    tags: derive
    line: v16
versioning:
  tag_pattern: "v*-rezus.*"
release:
  auto_cut: true
$lockstep
EOF
}

run_walk() {
  ( cd "$FM" && HARMOSTES_REGISTRY_TAGS_CMD="$REGISTRY_STUB" timeout 180 bash scripts/sync-fork.sh health all 2>&1 )
}

# ── scenario 1: behind identity + trunk lag, and the last line is the data ──
echo "# lag + emission contract"
write_def "RZ_MARKER_KEEP" "" "RZ_MARKER_KEEP"
REGISTRY_STUB=""
OUT=$(run_walk); RC=$?
[ "$RC" -eq 0 ] || { fail "walk rc $RC"; printf '%s\n' "$OUT" | tail -12; }
if [ "${FH_DEBUG:-0}" = "1" ]; then printf '%s\n' "$OUT" | grep -E "identity:|trunk:|row:" >&2; fi
JSON=$(lastline "$OUT")
if printf '%s' "$JSON" | python3 -c 'import json,sys;json.loads(sys.stdin.read())' 2>/dev/null; then
  ok "the walk's LAST stdout line IS a JSON PluginResult (kernel parses only that line)"
else
  fail "last line is not JSON — the emitter would be invisible to the kernel"; printf '%s\n' "$OUT" | tail -3
fi
if printf '%s' "$JSON" | python3 -c 'import json,sys;d=json.loads(sys.stdin.read());sys.exit(0 if d.get("artifact","").startswith("fork-health-") else 1)'; then
  ok "artifact names the record: $(printf '%s' "$JSON" | python3 -c 'import json,sys;print(json.loads(sys.stdin.read())["artifact"])')"
else
  fail "artifact missing/prefixed wrong (kernel drops the payload from the timeline without it)"
fi
STATE=$(field "$JSON" '["lag"]["identity_state"]')
if [ "$STATE" = "behind" ]; then ok "lag.identity_state: behind — upstream v16.0.5 not in the tree"; else fail "lag.identity_state '$STATE' (expected behind)"; fi
RL=$(field "$JSON" '["lag"]["remote_latest"]')
[ "$RL" = "v16.0.5" ] && ok "lag.remote_latest: v16.0.5 (the unreleased-pending target)" || fail "lag.remote_latest '$RL'"
RB=$(field "$JSON" '["lag"]["rows_behind"]')
case "$RB" in *"rezus/16"*"v16.0.5"*) ok "lag.rows_behind names the row and the gap";; *) fail "lag.rows_behind '$RB'";; esac
TP=$(field "$JSON" '["lag"]["trunk_commits_pending"]')
[ "$TP" = "1" ] && ok "lag.trunk_commits_pending: 1" || fail "lag.trunk_commits_pending '$TP'"
[ "$(field "$JSON" '["lockstep"]["status"]')" = "not-configured" ] && ok "lockstep not-configured without a def opt-in (no false alarm)" || fail "lockstep default: $(field "$JSON" '["lockstep"]["status"]')"
if printf '%s' "$JSON" | python3 -c 'import json,sys;d=json.loads(sys.stdin.read());sys.exit(0 if d.get("changed") is True else 1)'; then
  ok "changed stays true — a green mapping walk never SKIPS its node (conditional edges stop on false)"
else
  fail "changed is not true — the graph would skip the deploy tail of the workflow"
fi

# ── scenario 2: a lost patch signature reports, walk stays green ───────────
echo "# drift (report, do not block)"
# a fresh fork whose line LACKS the signature, while still ⊇ upstream
F2="$WORK/f2"; git clone -q "$FORK" "$F2"
( cd "$F2"
  git checkout -q rezus/16
  git rm -q -f patched.txt && git commit -qm "drop the patched file"
  git push -q origin rezus/16 )
write_def "SIGNATURE_THAT_NO_LONGER_EXISTS" "" "SIGNATURE_THAT_NO_LONGER_EXISTS"
OUT=$(run_walk); RC=$?
[ "$RC" -eq 0 ] && ok "walk rc 0 with a lost signature — the emitter does NOT block (gates do)" || fail "walk rc $RC (the emitter must not change control flow)"
LOST=$(field "$(lastline "$OUT")" '["drift"]["signatures_lost"]')
case "$LOST" in *"patched.txt"*) ok "drift.signatures_lost lists patched.txt";; *) fail "drift.signatures_lost '$LOST'";; esac
PC=$(field "$(lastline "$OUT")" '["drift"]["patches_checked"]')
[ "$PC" = "1" ] && ok "drift.patches_checked: 1" || fail "drift.patches_checked '$PC'"

# ── scenario 3: a CONFLICTED walk emits no JSON (wrapper owns that record) ──
# On exit 2 the builtin wrapper mints {"changed":false,"artifact":"conflict",…}
# and passes any JSON line through VERBATIM instead — so an emitter on the
# conflict path would LOSE the conflict signal from the run. Pinned here.
echo "# conflict path stays the wrapper's record"
F3="$WORK/f3"; git clone -q "$FORK" "$F3"
( cd "$F3"
  git checkout -q -B conflictline rezus/16
  printf 'OURS-SIDE\n' > contested.txt && git add contested.txt && git commit -qm "fork side"
  git push -q origin conflictline )
# an upstream commit that edits the same file differently => clean merge impossible
( cd "$U"
  git checkout -q v16.0/line
  printf 'THEIRS-SIDE\n' > contested.txt && git add contested.txt && git commit -qm "upstream side"
  git push -q origin v16.0/line )
# point the row at the diverged line so the walk must conflict (AFTER
# write_def — that call rewrites the whole def)
write_def "RZ_MARKER_KEEP" "" "RZ_MARKER_KEEP"
sed -i "s|ours: rezus/16|ours: conflictline|" "$FM/forks/health.yaml"
OUT=$(run_walk); RC=$?
[ "$RC" -eq 2 ] && ok "walk rc 2 on conflict" || fail "expected rc 2, got $RC"
if printf '%s' "$OUT" | tail -1 | grep -q 'artifact.*conflict\|^::notice::'; then
  ok "conflict walk's last line is prose/notice — the wrapper's conflict record survives"
else
  fail "conflict walk ended with: $(printf '%s\n' "$OUT" | tail -1)"
fi
if printf '%s\n' "$OUT" | grep -q 'fork-health-'; then
  fail "health JSON emitted on the conflict path (shadows the conflict record)"
else
  ok "no health JSON on the conflict path"
fi
# (the next scenarios call write_def, which restores the row)

# ── scenario 4: lockstep truth table ────────────────────────────────────────
echo "# lockstep"
# the vendored side in these cases is v16.0.5-rezus.1 (scenario 3 minted it)
LS_MATCH='lockstep:
  fleet_image: ghcr.io/rezuscloud/forgejo
  fleet_channel: 16.0.5-dev'
LS_MISS='lockstep:
  fleet_image: ghcr.io/rezuscloud/forgejo
  fleet_channel: 16.4.1-dev'
# registry stub: a fixed tag list, no network — the fleet consumes a DEV
# build of the line, so both channels exist in one listing
REGISTRY_STUB='printf "%s\n" 16.0.5-dev.000120 16.0.5-dev.000123 16.4.1-dev.000002 sha256:deadbeef'
# the vendored side: a -rezus tag ON the line (the emitter reads tags; minting
# is the release contract's business, asserted in its own suite). Tag the
# line, not just the clone, so the walk's view of origin/<ours> sees it.
( cd "$F" && git fetch -q origin && git tag v16.0.5-rezus.1 rezus/16 && git push -q origin refs/tags/v16.0.5-rezus.1 ) >/dev/null 2>&1 || fail "fixture: could not tag the line"
git --git-dir="$FORK" tag -l 'v*-rezus.*' | grep -q 'v16.0.5-rezus.1' || fail "fixture: tag not on the bare fork"
write_def "RZ_MARKER_KEEP" "$LS_MATCH" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); V=$(field "$JSON" '["lockstep"]["vendored_tag"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
[ "$S" = "lockstep" ] && ok "lockstep: vendored $V ↔ fleet $FT agree on the mirrored identity" || fail "lockstep status '$S' (vendored '$V', fleet '$FT')"

write_def "RZ_MARKER_KEEP" "$LS_MISS" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
[ "$S" = "fleet-ahead" ] && ok "lockstep: fleet-ahead vs fleet $FT (the induced drift an alert must see)" || fail "lockstep status '$S' (want fleet-ahead, fleet '$FT')"

# a line with NO release tag at all => unreleased-pending
( cd "$F" && git tag -d v16.0.5-rezus.1 && git push -q origin :refs/tags/v16.0.5-rezus.1 ) >/dev/null 2>&1 || true
git --git-dir="$FORK" tag -d v16.0.5-rezus.1 >/dev/null 2>&1 || true
git --git-dir="$FORK" tag -l 'v*-rezus.*' | grep -q . && fail "fixture: a -rezus tag survived the delete" || ok "fixture: no -rezus tag remains"
write_def "RZ_MARKER_KEEP" "$LS_MATCH" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); V=$(field "$JSON" '["lockstep"]["vendored_tag"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
[ "$S" = "unreleased-pending" ] && ok "lockstep: unreleased-pending when the line has never been released" || fail "unreleased-pending: got '$S' vendored='$V' fleet='$FT' bare-tags=[$(git --git-dir="$FORK" tag -l 'v*-rezus.*' | tr "\n" " ")]"

# registry unreachable => unknown, NEVER mismatch. The line must be RELEASED
# for this case: an untagged line outranks a registry failure by design
# (unreleased-pending is a fact we hold; "unknown fleet tag" must not become
# a drift claim). Re-tag, then break the registry.
( cd "$F" && git tag v16.0.5-rezus.1 rezus/16 && git push -q origin refs/tags/v16.0.5-rezus.1 ) >/dev/null 2>&1 || fail "fixture: re-tag failed"
REGISTRY_STUB='exit 1'
write_def "RZ_MARKER_KEEP" "$LS_MATCH" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]')
[ "$S" = "unknown" ] && ok "lockstep: unknown when the tag list fails (a network fault is not drift)" || fail "lockstep on registry failure: '$S'"

# ONE declaration, not two (k8s-config#65): the def ALREADY states the image
# it publishes (.release.image_registry), and k8-config's check-fork-lockstep.sh
# derives the same fact from the same key. So a def opts in with ONLY the
# channel — the single fact the def does not otherwise carry. A second declaration
# would disagree the first time a fork renames its image, which is the drift
# class this emitter exists to kill.
REGISTRY_STUB='printf "%s\\n" 16.0.5-dev.000120 16.0.5-dev.000123 16.4.1-dev.000002 sha256:deadbeef'
( cd "$F" && git tag v16.0.5-rezus.1 rezus/16 && git push -q origin refs/tags/v16.0.5-rezus.1 ) >/dev/null 2>&1 || true
write_def "RZ_MARKER_KEEP" "lockstep:
  fleet_channel: 16.0.5-dev" "RZ_MARKER_KEEP"
sed -i 's|^  auto_cut: true|  auto_cut: true\n  image_registry: ghcr.io/rezuscloud/forgejo|' "$FM/forks/health.yaml"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
[ "$S" = "lockstep" ] && [ -n "$FT" ] && ok "lockstep opts in with the channel ALONE: fleet image defaults from release.image_registry ($FT)" || fail "channel-only opt-in broke the axis: status='$S' fleet='$FT' (default from .release.image_registry failed)"

# the other half of the polarity: an image with NO channel is NOT CONFIGURED,
# and must read as not-configured, NOT unknown — "unknown" is reserved for a
# registry that was reached and FAILED; conflating them would make an unfinished
# def look like an outage and hide the def's own gap.
write_def "RZ_MARKER_KEEP" "lockstep:
  fleet_image: ghcr.io/rezuscloud/forgejo" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]')
[ "$S" = "not-configured" ] && ok "lockstep: an image without a channel is not-configured, never unknown" || fail "image-without-channel gave '$S' (want not-configured)"

# ── identity parsing is the SAME on both sides (false-alarm fix) ────────────
# The pins the fleet ACTUALLY runs for dapr and signoz carry a leading "v"
# ("v1.19.0-rezus.2", "v0.145.0-rezus.5"); the OLD fleet regex was anchored
# to a digit, so it left the whole tag while the vendored side reduced to
# "1.19.0" — one identity parsed two ways, answering MISMATCH on EVERY run
# of an opted-in fork. A permanent false alarm, latent until a fork opts in.
echo "# identity symmetry"
LS_VPREF='lockstep:
  fleet_image: ghcr.io/rezuscloud/forgejo
  fleet_channel: v16.0.5-rezus'
REGISTRY_STUB='printf "%s\n" v16.0.5-rezus.1 v16.0.5-rezus.3 sha256:deadbeef'
write_def "RZ_MARKER_KEEP" "$LS_VPREF" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); V=$(field "$JSON" '["lockstep"]["vendored_tag"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
# THIS row's point is only that a leading "v" now PARSES: the OLD fleet
# regex was digit-anchored, left "v16.0.5-rezus.1" whole, and answered MISMATCH
# on EVERY run of an opted-in fork. The exact status is the truth table's
# business, so this row accepts any of the three COMPARED states.
{ [ "$S" = "lockstep" ] || [ "$S" = "fleet-behind" ] || [ "$S" = "fleet-ahead" ]; } && ok "a v-prefixed fleet pin PARSES (status $S)" || fail "v-prefixed fleet pin gave '$S' — the v is still unparseable"

# an unparseable tag shape is NOT drift: the comparison does not exist.
REGISTRY_STUB='printf "%s\n" latest-rolling sha256:deadbeef'
write_def "RZ_MARKER_KEEP" "lockstep:
  fleet_image: ghcr.io/rezuscloud/forgejo
  fleet_channel: latest" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
[ "$S" = "unknown" ] && ok "an unparseable fleet tag is unknown, never mismatch ($FT)" || fail "unparseable fleet tag '$FT' gave '$S' (want unknown)"

 ───────────────────────
# The stub above exercises the CALLER; the bug lived in the FETCH. A tag
# listing returns ~100 tags per page plus a pointer to the next one (OCI: a
# Link rel="next" header; Docker Hub: a "next" body field). Taking the FIRST
# PAGE ONLY made sort -V pick the WRONG "newest" -> a FALSE mismatch, which
# is worse than silence. A curl SHIM with two pages pins all four live rules.
# ── the lockstep truth table: the vocabulary, defined in ONE place ────────
# fork_health_compare is a PURE function of two tags, so these rows need no
# git fixture and no walk. The emitter, the alert predicate and the UI
# projection are each checked against THESE rows rather than each inventing
# its own expectation. The shapes are the pins the fleet ACTUALLY RUNS: forge
# a dev build, dapr/signoz their own -rezus releases.
echo "# lockstep truth table"
source "$ROOT/scripts/fork-health.sh"
cmp_probe() { fork_health_compare "$1" "$2"; printf '%s\n' "$FORK_HEALTH_LOCKSTEP_STATUS"; }
while IFS='|' read -r fleet vend want why; do
  [ -z "$fleet" ] && continue
  got=$(cmp_probe "$fleet" "$vend")
  [ "$got" = "$want" ] && ok "$want — $why" || fail "want '$want' ($why), got '$got' [fleet=$fleet vendored=$vend]"
done <<'ROWS'
17.0.2-dev.000123|v17.0.2-rezus.1|lockstep|fleet consumes a DEV build of the line
v1.19.0-rezus.2|v1.19.0-rezus.2|lockstep|dapr's pin IS its own release, ordinal equal
v1.19.0-rezus.2|v1.19.0-rezus.3|fleet-behind|fleet sits on a SUPERSEDED build: the ordinal IS the fact
v0.145.0-rezus.6|v0.145.0-rezus.5|fleet-ahead|pin runs a release the line does not carry
v16.9.0-dev.000010|v16.9.1-rezus.1|fleet-behind|the line moved, the policy has not caught up (transient)
latest-rolling|v17.0.2-rezus.1|unknown|an unparseable fleet tag is never drift
ROWS

echo "# registry pagination (live fetch path)"
PS="$WORK/ps"; mkdir -p "$PS"
cat > "$PS/curl" <<'SHIM'
#!/usr/bin/env bash
# $1..: flags; the URL is the last non-flag arg. -D writes headers.
hdr="" url=""
for ((i=1;i<=$#;i++)); do
  case "${!i}" in
    -D) j=$((i+1)); hdr="${!j}";;
    -H) i=$((i+1));;
    http*) url="${!i}";;
  esac
done
# ORDER IS THE TEST'S POINT: the token endpoint and the PAGED links must
# match BEFORE the plain first-page default, or page one falls through to an
# empty listing and the assertion proves nothing about pagination.
case "$url" in
  *page=3*) printf '{"tags": []}\n';;          # page three: nothing more
  *page2*)
    # NO further page: the set is COMPLETE once this page arrives.
    printf '{"tags": ["16.4.9-dev.000001", "16.0.5-dev.000004", "16.4.9-dev.000001-amd64", "16.4.9-dev.000001-arm64"]}\n';;
  */token*)
    # THE Link IS A RELATIVE PATH, exactly as GHCR actually sends it:
    #   </v2/rezuscloud/forgejo/tags/list?last=...>; rel="next"
    # no scheme, no host. The OLD shim emitted an ABSOLUTE link, which is
    # why a Link-resolution bug could ship green: the fixture never asked
    # the code to do the thing the registry makes it do. Curling the path
    # verbatim fails, the set is INCOMPLETE, and the axis refuses to answer.
    [ -n "$hdr" ] && printf 'Link: </tags/list?page2>; rel="next"\n' > "$hdr"
    printf '{"token":"tok"}\n';;
  *tags/list*)
    # TAG VARIANTS, also from the LIVE registry: ghcr publishes ONE release
    # as SEVERAL tags — v1.19.0-rezus.2 plus per-arch children -amd64 /
    # -arm64, and (forgejo) per-commit and -rootless suffixed tags. sort -V
    # ranks the SUFFIXED tag ABOVE the canonical one, so an unfiltered pick
    # names a tag fork_health_identity_key cannot parse, and the axis
    # answers "unknown" about a package it had just read perfectly.
    [ -n "$hdr" ] && printf 'Link: </tags/list?page2>; rel="next"\n' > "$hdr"
    printf '{"tags": ["16.0.5-dev.000123", "16.0.5-dev.000120", "sha256:deadbeef", "latest", "dev-11951c39"]}\n';;
  *) printf '{"tags": []}\n';;
esac
exit 0
SHIM
printf '#!/bin/sh\nexit 0\n' > "$PS/sleep"; chmod +x "$PS/curl" "$PS/sleep"
# the newest tag matching the channel is on PAGE TWO: a first-page-only read
# would name 16.0.5-dev.000123 for the 16.4.9-dev channel and call it no
# match; with the channel of page 1 it would still be right, so BOTH the
# "newest lives past page 1" and the "truncated set" defects show up here.
# the recorder uses `local`, so it must be called INSIDE a function, the way
# the walk calls it. The probe is a written script: nested bash -c quoting
# would be the test's own bug, not the code's.
# HARMOSTES_REGISTRY_TAGS_CMD leaks in from the scenario above: it short-
circuits the FETCH path entirely, so the probe must clear it — the live
# path is exactly what is under test.
# $(probe) MUST NOT be expanded by the test shell at write time: an unquoted
# heredoc would run it where `probe` does not exist and write an empty
# answer, which fails the assertion for a reason that has nothing to do with
# the code (the trap that cost this harness three detours).
cat > "$WORK/probe.sh" <<EOF
unset HARMOSTES_REGISTRY_TAGS_CMD
source "$ROOT/scripts/fork-health.sh"
probe() { fork_health_registry_latest_tag ghcr.io/rezuscloud/forgejo 16.4.9-dev; }
printf 'latest=[%s]\n' "\$(probe)"
EOF
( cd "$WORK" && PATH="$PS:$PATH" bash "$WORK/probe.sh" ) > "$WORK/pg.out" 2>&1
grep -q 'latest=\[16.4.9-dev.000001\]' "$WORK/pg.out" \
  && ok "the newest tag is found PAST PAGE ONE over a RELATIVE Link (a truncated listing would have missed it)" \
  || fail "pagination: $(cat "$WORK/pg.out") (want 16.4.9-dev.000001 — an unresolved relative Link leaves the set INCOMPLETE, and an incomplete set must answer nothing)"
# the bracketed form is the assertion: sort -V ranks 16.4.9-dev.000001-ARM64
# ABOVE the canonical tag, so a variant winning the "newest" slot is visible
# here rather than arriving later as an unexplained "unknown".
# NEGATIVE, NOT VACUOUS: the exact answer is asserted — a variant would
# print latest=[16.4.9-dev.000001-arm64], which differs from the required
# string, so removing the filter turns THIS case red. (Grepping for a
# suffix that can never match would have passed for the wrong reason.)
grep -q "^latest=\[16.4.9-dev.000001\]$" "$WORK/pg.out" \
  && ok "a tag variant never wins the newest slot (answer is the canonical tag exactly)" \
  || fail "the newest slot was taken by something other than the canonical tag: $(cat "$WORK/pg.out")"

# ── the token exchange IS CREDENTIALED for a PRIVATE package ───────────────
# The anonymous exchange mints a token that 403s on every manifest of our
# published images, so the old code could never SEE a private package and
# reported "unknown" forever — silently, for every fork that opted in.
# Verified from a sandbox: ghcr grants an anonymous pull token only for
# PUBLIC packages. The fix reuses the token the def already declares
# (FORK_TOKEN) as Basic auth on the exchange: no new secret, no new
# permission. Asserted on the ARGUMENT the shim RECEIVED, not on the
# result — a green "unknown" would look like a correct answer.
# ── the channel is DERIVED, so an opt-in cannot go stale ──────────────────
# A literal prefix in the def is a second source of truth for a fact the
# walk computes: dapr's fleet at v1.19.0-rezus.2 declared "v1.19.0-rezus"
# lists NOTHING once the line cuts v1.20.0 — the axis reports "unknown"
# forever, with no def edit and no warning. `consumes:` states only WHICH
# build of the line the fleet runs, and the identity part comes from the
# row's own IDENTITY, so it moves WITH the line.
add_registry() { sed -i "s|^  auto_cut: true|  auto_cut: true\n  image_registry: ghcr.io/rezuscloud/forgejo|" "$FM/forks/health.yaml"; }
# ── the SHAPE of the registry's answer (what the LIVE registry taught us) ─
# HARMOSTES_REGISTRY_URL drives the REAL fetch loop (the command stub above
# bypasses it, which is exactly why both of these shipped green: no stub
# paginated, and no stub carried the variants a registry emits for one
# release). A local server stands in for ghcr; nothing leaves the sandbox.
echo "# derived channel (the opt-in cannot go stale)"
# v-TOLERANCE on the listing prefix is the same asymmetry that made the
# comparison answer MISMATCH forever: a "^1.19.0-rezus" grep against a tag
# reading "v1.19.0-rezus.2" returns EMPTY, and the axis says "unknown" with
# NOTHING to explain why. The fixture's line identity is 16.0.5 (no v),
# the tags carry it: BOTH sides must be tolerant.
REGISTRY_STUB='printf "%s\n" v16.0.5-rezus.1 v16.0.5-rezus.4 v16.0.6-rezus.1'
write_def "RZ_MARKER_KEEP" "lockstep:
  consumes: rezus" "RZ_MARKER_KEEP"
add_registry   # the def ALREADY publishes this image; the opt-in does not restate it
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
{ [ "$S" = "lockstep" ] || [ "$S" = "fleet-behind" ] || [ "$S" = "fleet-ahead" ]; } && [ -n "$FT" ] && ok "consumes: rezus derives the channel from the row's identity ($FT) — no per-fork prefix to maintain" || fail "derived channel: status='$S' fleet='$FT' (the def declared no prefix; the walk supplies the identity)"
# the DEV side of the same def: the ONLY difference is which build.
REGISTRY_STUB='printf "%s\n" 16.0.5-dev.000120 16.0.6-dev.000002 v16.0.5-rezus.1'
write_def "RZ_MARKER_KEEP" "lockstep:
  consumes: dev" "RZ_MARKER_KEEP"
add_registry
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]'); FT=$(field "$JSON" '["lockstep"]["fleet_image_tag"]')
{ [ "$S" = "lockstep" ] || [ "$S" = "fleet-ahead" ]; } && [ -n "$FT" ] && ok "consumes: dev resolves the dev channel off the same identity ($FT)" || fail "consumes:dev gave status='$S' fleet='$FT'"
# an unknown `consumes:` value must NOT become a guess: no channel composed
# means not-configured, the same polarity as a missing one.
write_def "RZ_MARKER_KEEP" "lockstep:
  consumes: sometimes" "RZ_MARKER_KEEP"
add_registry
OUT=$(run_walk); JSON=$(lastline "$OUT")
S=$(field "$JSON" '["lockstep"]["status"]')
[ "$S" = "not-configured" ] || [ "$S" = "unknown" ] && ok "an unrecognised consumes: does not invent a channel" || fail "unrecognised consumes gave '$S' (must not guess)"

echo "# private registry credential"
cat > "$PS/curl" <<'SHIM'
#!/usr/bin/env bash
hdr="" url=""
# the WHOLE argv is logged: picking out -u by hand is the test's own bug
# waiting to happen, and the assertion is just "the credential is HERE".
printf 'ARGS %s\n' "$*" >> "$CALLS2"
case "$url" in
  */token*) printf '{"token":"priv"}\n';;
  *) printf '{"tags": ["v1.19.0-rezus.7", "v1.19.0-rezus.2"]}\n';;
esac
exit 0
SHIM
chmod +x "$PS/curl"; export CALLS2="$WORK/calls2.log"; : > "$CALLS2"
cat > "$WORK/cred.sh" <<EOF
source "$ROOT/scripts/fork-health.sh"
FORK_TOKEN="def-declared-pat"
probe() { fork_health_registry_latest_tag ghcr.io/rezuscloud/daprd v1.19.0-rezus; }
printf 'tag=[%s]\n' "\$(probe)"
EOF
( cd "$WORK" && PATH="$PS:$PATH" bash "$WORK/cred.sh" ) > "$WORK/cred.out" 2>&1
grep -q 'tag=\[v1.19.0-rezus.7\]' "$WORK/cred.out" && ok "a PRIVATE package's newest tag is found WITH the def's own token" || fail "credential path: $(cat "$WORK/cred.out")"
grep -q -- '-u rezuscloud:def-declared-pat .*token' "$CALLS2" && ok "the TOKEN EXCHANGE carried the def's own PAT (not an anonymous call)" || { fail "no credential on the token exchange: $(cat "$CALLS2")"; }
# and the axis must NOT silently compare against an empty list: an unreadable
# private package is "unknown", the polarity the emitter was built on.
cat > "$WORK/anon.sh" <<EOF
source "$ROOT/scripts/fork-health.sh"
unset FORK_TOKEN
probe() { fork_health_registry_latest_tag ghcr.io/rezuscloud/daprd v1.19.0-rezus; }
printf 'anon=[%s]\n' "\$(probe)"
EOF
( cd "$WORK" && PATH="$PS:$PATH" bash "$WORK/anon.sh" ) > "$WORK/anon.out" 2>&1
grep -q 'anon=\[v1.19.0-rezus.7\]' "$WORK/anon.out" && ok "the anonymous path still works for a PUBLIC listing (no regression)" || fail "anonymous path regressed: $(cat "$WORK/anon.out")"

# the bound: a registry that keeps handing back a next link must NOT produce
# an answer, because the set is incomplete — answering with a partial newest
# is the false alarm this fix exists to prevent.
cat > "$PS/curl" <<'SHIM'
#!/usr/bin/env bash
hdr="" url=""
for ((i=1;i<=$#;i++)); do
  case "${!i}" in
    -D) j=$((i+1)); hdr="${!j}";;
    -H) i=$((i+1));;
    http*) url="${!i}";;
  esac
done
case "$url" in
  *"/token"*) printf '{"token":"tok"}\n';;
  *) [ -n "$hdr" ] && printf 'Link: <https://x/tags/list?page=next>; rel="next"\n' > "$hdr"
     printf '{"tags": ["1.0.0"]}\n';;
esac
exit 0
SHIM
chmod +x "$PS/curl"
cat > "$WORK/bound-probe.sh" <<EOF
unset HARMOSTES_REGISTRY_TAGS_CMD
source "$ROOT/scripts/fork-health.sh"
probe() { fork_health_registry_latest_tag ghcr.io/rezuscloud/forgejo 1; }
printf 'empty=[%s]\n' "\$(probe)"
EOF
( cd "$WORK" && PATH="$PS:$PATH" bash "$WORK/bound-probe.sh" ) > "$WORK/bound.out" 2>&1
# 1.0.0 DOES match the channel: WITHOUT the incomplete-set guard the function
# would answer "1.0.0" — a partial newest, and the FALSE mismatch this fix
# exists to prevent. The assertion only bites because the channel matches.
grep -q 'empty=\[\]' "$WORK/bound.out" && ok "a never-ending listing yields NOTHING, even when the partial page WOULD have matched the channel" || { fail "bound: answered with a partial newest: $(cat "$WORK/bound.out")"; }

 ─────────────────
echo "# kernel-visible surface"
write_def "RZ_MARKER_KEEP" "" "RZ_MARKER_KEEP"
OUT=$(run_walk); JSON=$(lastline "$OUT")
printf '%s' "$JSON" | python3 -c '
import json,sys
d=json.loads(sys.stdin.read())
kept={"artifact","changed","event","status"}
extra=set(d)-kept
sys.exit(0 if extra==set() else 1)
' && ok "top-level keys are inside the kernel's kept set (extra keys are silently dropped)" || fail "unknown top-level keys emitted"
printf '%s' "$JSON" | python3 -c '
import json,sys
e=json.loads(sys.stdin.read())["event"]
sys.exit(0 if {"lag","drift","lockstep"} <= set(e) else 1)
' && ok "event carries all three axes (event keys are what the graph exposes as node outputs)" || fail "an axis is not under event"

# ── scenario 4: the MERGE transport (dapr, signoz, semaphore) ───────────────
# Those forks are whole-repo (mode: merge): the walk has NO rows, so the mapping
# emitter never ran for them and they had NO health record at all — the wrapper
# could only grep banners. Same recorder, same axis names: a second emitter with
# its own numbers would be a second truth.
echo "# the merge transport records health too"
MU="$WORK/mu.git"; MF="$WORK/mfork.git"
git init -q --bare "$MU"
git init -q --initial-branch=master "$WORK/mu"
( cd "$WORK/mu" && git remote add origin "$MU"
  echo base > f && git add f && git commit -qm up-base
  git push -q origin master )
git init -q --bare "$MF"
# A clone carries origin already -> re-point it at the FORK. A bare
# `git remote add origin` fails and every later push then lands on the
# upstream, which is the fixture bug class this line records.
git clone -q "file://$MU" "$WORK/mf"
( cd "$WORK/mf"
  git remote set-url origin "$MF"
  git checkout -q -b rezus/master master
  printf 'RZ_MERGE_PATCH\n' > patched.txt && git add patched.txt && git commit -qm "fork: merge patch"
  git push -q origin rezus/master
  git push -q origin rezus/master:master )
git --git-dir="$MF" symbolic-ref HEAD refs/heads/rezus/master

cat > "$FM/forks/mergefork.yaml" <<EOF
name: mergefork
mode: merge
upstream:
  url: $MU
  branch: master
fork:
  url: $MF
  default_branch: rezus/master
  mirror_branch: master
  platform: local
patches:
  - file: patched.txt
    description: "the merge fork patch"
    signature: RZ_MERGE_PATCH
validation_command: $FM/stub-validate.sh
versioning:
  tag_pattern: "v*-rezus.*"
auto:
  merge: false
  release: false
EOF

MOUT=$( cd "$FM" && timeout 180 bash scripts/sync-fork.sh mergefork all 2>&1 )
MJSON=$(printf '%s\n' "$MOUT" | sed '/^[[:space:]]*$/d' | tail -1)
if printf '%s' "$MJSON" | python3 -c 'import json,sys;json.loads(sys.stdin.read())' 2>/dev/null; then
  ok "a merge-mode run's LAST stdout line is the PluginResult (not the prose block)"
  printf '%s' "$MJSON" | python3 -c 'import json,sys; e=json.loads(sys.stdin.read())["event"]; sys.exit(0 if {"lag","drift","lockstep"} <= set(e) else 1)' && ok "the merge record carries the same three axes" || fail "merge record is missing an axis: $MJSON"
  printf '%s' "$MJSON" | python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.stdin.read())["event"]["drift"]["patches_checked"]==1 else 1)' && ok "the def patch was checked (patches_checked=1)" || fail "merge drift axis did not read the def patches: $MJSON"
  printf '%s' "$MJSON" | python3 -c 'import json,sys; e=json.loads(sys.stdin.read())["event"]["drift"]; sys.exit(0 if e["signatures_lost"]==[] else 1)' && ok "an intact patch signature reports no loss" || fail "intact patch reported as lost: $MJSON"
  printf '%s' "$MJSON" | python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.stdin.read())["event"]["lockstep"]["status"]=="not-configured" else 1)' && ok "a def without .lockstep says not-configured (never a false alarm)" || fail "unconfigured lockstep reported a status: $MJSON"
  # changed stays FALSE on a no-op merge: that is this path's verdict TODAY
  # (the wrapper grepped the banner and got false), and changed:false marks
  # the node SKIPPED, so the graph's deploy tail must not start running
  # because an emitter landed. Do NOT "optimize" this to the run's productivity.
  printf '%s' "$MJSON" | python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.stdin.read())["changed"] is False else 1)' && ok "a no-op merge keeps changed:false (the graph's edge behavior is unchanged)" || fail "no-op merge flipped changed to true: $MJSON"
else
  fail "merge run's last line is not the record: $MJSON"
fi

# A productive merge run reports the record too, and lag is a REAL number there
echo "# a productive merge run"
( cd "$WORK/mu" && echo newer > upnew.txt && git add upnew.txt && git commit -qm "upstream advances" && git push -q origin master )
( cd "$WORK/mf" && git fetch -q "$MU" master && git checkout -q -B master FETCH_HEAD && git push -q origin master:master )
MOUT2=$( cd "$FM" && timeout 180 bash scripts/sync-fork.sh mergefork all 2>&1 )
MJSON2=$(printf '%s\n' "$MOUT2" | sed '/^[[:space:]]*$/d' | tail -1)
if printf '%s' "$MJSON2" | python3 -c 'import json,sys;json.loads(sys.stdin.read())' 2>/dev/null; then
  ok "the productive merge run also ends in the record"
  printf '%s' "$MJSON2" | python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.stdin.read())["changed"] is True else 1)' && ok "a productive merge run reports changed:true (its existing verdict)" || fail "productive merge changed is not true: $MJSON2"
else
  fail "productive merge run's last line is not the record: $MJSON2"
fi

echo ""
echo "=== fork-health: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
