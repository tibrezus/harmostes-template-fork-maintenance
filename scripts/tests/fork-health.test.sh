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
[ "$S" = "mismatch" ] && ok "lockstep: mismatch against fleet $FT (the induced mismatch an alert must see)" || fail "lockstep status '$S' (expected mismatch, fleet '$FT')"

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

# ── scenario 5: the keys the kernel keeps, and nothing else ─────────────────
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
