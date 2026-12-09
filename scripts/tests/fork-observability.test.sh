#!/usr/bin/env bash
# Tests for fork-observability.sh — the three facts #98 observability is built
# on, derived from state the sync flow already computes. Hermetic: no git,
# no hosts, no network — the lib reads shell globals and prints JSON, so the
# fixtures set the globals the flow would have set.
#
# Covers:
#   - fork_observability_state: the lag tri-state (number / "?" / empty),
#     owed release lines, the gates' integrity verdicts read (never re-run),
#     and release_pending's tri-state (true / false / null) including the
#     tag phase's skip path (HEAD already tagged) and the never-ran path
#   - fork_observability_json: valid JSON, the UNKNOWN lag stays null rather
#     than collapsing to 0 (0 downstream means "in sync"), tri-state preserved
#   - fork_observability_summary: human line carries the same numbers
#   - end-to-end: a REAL sync-fork.sh run (bootstrap + up-to-date path, git
#     only, no host) ends in a parseable PluginResult carrying the block, and
#     the up-to-date no-op run is where release_pending surfaces.
#
# Run: bash scripts/tests/fork-observability.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/fork-observability.sh
source "$ROOT/scripts/fork-observability.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }
assert_eq() { [ "$1" = "$2" ] && ok "$3" || { fail "$3 (got '$1', want '$2')"; }; }

# reset: every fixture starts from a clean slate — a leftover global from a
# previous case is exactly the class of bug this lib can introduce.
reset() {
  NEW_COMMITS=""; MERGE_BASE=""; UPSTREAM_HEAD=""; REFS_PENDING=""
  DIVERGENCE_FAILED="false"; PATCH_STATUS=""
  IDENTITY=""; IDENTITY_STATE=""; RELEASE_TAG=""; HEAD_TAG=""
}

json_of() { fork_observability_state; fork_observability_json; }
# jval <json> <key> — prints the value's JSON form (so null/true/false/0/"str"
# are all distinguishable in assertions; a bare `and` would eat falsy values).
jval() { python3 -c "import json,sys; d=json.loads(sys.argv[1]); v=d.get(sys.argv[2]); print(json.dumps(v) if isinstance(v,str) else json.dumps(v))" "$1" "$2"; }

# ── lag: the tri-state that must not collapse ───────────────────────────────
echo "# upstream_lag"
reset; NEW_COMMITS=37
assert_eq "$(jval "$(json_of)" upstream_lag)" "37" "lag is the count the merge phase counted"

reset; NEW_COMMITS='?'
assert_eq "$(jval "$(json_of)" upstream_lag)" "null" "unresolvable range stays null, NOT 0"

reset
assert_eq "$(jval "$(json_of)" upstream_lag)" "null" "no merge phase at all -> unknown"

reset; NEW_COMMITS=0
assert_eq "$(jval "$(json_of)" upstream_lag)" "0" "a real 0 (in sync) is distinguishable from unknown"

# ── release lines owed (#627) ───────────────────────────────────────────────
echo "# release_lines_pending"
reset; REFS_PENDING=""
assert_eq "$(jval "$(json_of)" release_lines_pending)" "[]" "no owed release line"
reset; REFS_PENDING="release-1.18 release-1.19"
assert_eq "$(jval "$(json_of)" release_lines_pending)" '["release-1.18", "release-1.19"]' "every pending line listed"
reset; REFS_PENDING=" "
assert_eq "$(jval "$(json_of)" release_lines_pending)" "[]" "whitespace-only REFS_PENDING is not a line"

# ── integrity read from the gates, never re-run ─────────────────────────────
echo "# feature_lost / patch_review"
reset; DIVERGENCE_FAILED="true"; PATCH_STATUS="needs-review"
assert_eq "$(jval "$(json_of)" feature_lost)" "true" "a lost feature is reported as the gate decided"
assert_eq "$(jval "$(json_of)" patch_review)" "\"needs-review\"" "the patch verdict rides along"
reset; PATCH_STATUS=""
assert_eq "$(jval "$(json_of)" patch_review)" "\"unknown\"" "no gate run is not silently 'ok'"

# ── release_pending: the tri-state #98's acceptance depends on ──────────────
echo "# release_pending"
reset; IDENTITY="v1.19.0"; RELEASE_TAG="v1.19.0-rezus.3"
assert_eq "$(jval "$(json_of)" release_pending)" "false" "a cut release is not pending"
assert_eq "$(jval "$(json_of)" released_tag)" "\"v1.19.0-rezus.3\"" "and names the tag"
assert_eq "$(jval "$(json_of)" release_identity)" "\"v1.19.0\"" "and the identity it was cut at"

reset; IDENTITY="v1.19.0"; RELEASE_TAG=""; HEAD_TAG=""
assert_eq "$(jval "$(json_of)" release_pending)" "true" "mapped identity, no cut -> owed (#98 unreleased-pending)"

reset; IDENTITY="v1.19.0"; RELEASE_TAG=""; HEAD_TAG="v1.19.0-rezus.2"
assert_eq "$(jval "$(json_of)" release_pending)" "false" "HEAD already tagged clears it (the tag phase's skip path)"

reset
assert_eq "$(jval "$(json_of)" release_pending)" "null" "tag phase never ran -> NOT KNOWN, never false"
assert_eq "$(jval "$(json_of)" release_identity)" "null" "no identity invented when unknown"

# ── the JSON is JSON, always ────────────────────────────────────────────────
echo "# contract shape"
reset; NEW_COMMITS=12; REFS_PENDING='release-1.18'; DIVERGENCE_FAILED="true"
IDENTITY='v1.18.4'; IDENTITY_STATE='behind'; RELEASE_TAG=''; HEAD_TAG=''
J="$(json_of)"
python3 -c 'import json,sys; json.loads(sys.argv[1])' "$J" && ok "parses as JSON" || fail "JSON parse"
for k in upstream_lag release_lines_pending feature_lost patch_review release_pending release_identity released_tag; do
  python3 -c "import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if '$k' in d else 1)" "$J" && ok "key $k present" || fail "key $k missing"
done

# ── the human summary agrees with the JSON ─────────────────────────────────
echo "# summary"
reset; NEW_COMMITS=12; REFS_PENDING="release-1.18"; IDENTITY="v1.18.4"; IDENTITY_STATE="behind"; RELEASE_TAG=""; HEAD_TAG=""
fork_observability_state
S="$(fork_observability_summary)"
for want in "lag=12 commits" "lines-pending=[release-1.18]" "v1.18.4 owed (no -rezus cut yet)"; do
  grep -qF -- "$want" <<<"$S" && ok "summary carries '$want'" || fail "summary missing '$want' (got: $S)"
done
reset; NEW_COMMITS='?'
fork_observability_state
grep -qF "lag=unknown" <<<"$(fork_observability_summary)" && ok "summary says lag=unknown, not lag=0" || fail "summary must not report unknown lag as 0"

# ── end-to-end: a real run ends in the contract line ───────────────────────
# file:// fixtures and a dummy token, the release-refs.test.sh shape: real
# git, no host, no network. The up-to-date path is the case that matters most
# — it is what the weekly dead-man's-switch run takes, and where an owed
# release cut (release_pending) is only visible.
echo "# the flow's last line is the PluginResult"
WORK=$(mktemp -d /var/tmp/fok.XXXXXX); trap 'rm -rf "$WORK"' EXIT
git config --global user.email t@local >/dev/null 2>&1 || true
git config --global user.name test >/dev/null 2>&1 || true

UP="$WORK/up.git"; FORK="$WORK/fork.git"
git init -q --bare "$UP"
U="$WORK/u"; git init -q "$U"; cd "$U"
git remote add origin "$UP"
echo shared > f && git add f && git commit -qm r1
git push -q origin master

# fork converged on upstream master + one fork feature; mirror == upstream head
git init -q --bare "$FORK"
F="$WORK/f"; git init -q "$F"; cd "$F"
git fetch -q "$UP" master && git checkout -q -b rezus/master FETCH_HEAD
echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: feature"
git remote add origin "$FORK"
git push -q origin rezus/master
git push -q origin rezus/master:master
git --git-dir="$FORK" symbolic-ref HEAD refs/heads/rezus/master

FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/"
cat > "$FM/forks/testfork.yaml" <<EOF
name: testfork
mode: merge
upstream:
  url: $UP
  branch: master
fork:
  url: $FORK
  default_branch: rezus/master
  mirror_branch: master
  platform: github
  token_env: GITHUB_TOKEN
auto:
  merge: false
  release: false
EOF

cd "$FM"
export GITHUB_TOKEN=dummy-dummy
OUT=$(timeout 240 bash scripts/sync-fork.sh testfork all 2>&1)
LAST=$(printf '%s' "$OUT" | grep -v '^[[:space:]]*$' | tail -n 1)
if printf '%s' "$LAST" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d,dict) and "changed" in d and "fork-observability" in d.get("event",{}) else 1)' 2>/dev/null; then
  ok "an up-to-date run ends in a PluginResult carrying event.fork-observability"
else
  fail "last line is not the contract: $LAST"
fi
grep -q "Already up to date" <<<"$OUT" && ok "the no-op banner still prints (the group/wrapper banner contract keeps working)" || fail "banner must still appear"
if printf '%s' "$LAST" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if d["event"]["fork-observability"]["upstream_lag"]==0 else 1)' 2>/dev/null; then
  ok "a converged fork reports a RESOLVED lag of 0 (not null — the merge phase answered)"
else
  fail "lag should be a resolved 0 on a contained mirror (got: $LAST)"
fi
if printf '%s' "$LAST" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if d["event"]["fork-observability"]["release_pending"] is None else 1)' 2>/dev/null; then
  ok "auto.release=false: release_pending is null (NOT KNOWN), never a false 'released'"
else
  fail "auto.release=false must not claim a release state (got: $LAST)"
fi

# ── a real lag is counted, end to end ───────────────────────────────────────
cd "$U" && git checkout -q master && echo new > upnew.txt && git add upnew.txt && git commit -qm "upstream advances" && git push -q origin master
git fetch -q "$UP" master && git merge -q --ff-only FETCH_HEAD && git push -q origin master:master
cd "$FM"
OUT2=$(timeout 240 bash scripts/sync-fork.sh testfork all 2>&1)
LAST2=$(printf '%s' "$OUT2" | grep -v '^[[:space:]]*$' | tail -n 1)
if printf '%s' "$LAST2" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null; then
  ok "a productive run also ends in the contract line"
  L=$(printf '%s' "$LAST2" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["event"]["fork-observability"]["upstream_lag"])' 2>/dev/null)
  [ "$L" = "1" ] && ok "the one owed upstream commit is counted (lag=1)" || fail "expected lag=1 from one upstream commit ahead, got '$L' (line: $LAST2)"
  C=$(printf '%s' "$LAST2" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["changed"])' 2>/dev/null)
  [ "$C" = "True" ] && ok "a productive sync reports changed:true" || fail "changed should be true on a productive sync (got '$C')"
else
  fail "productive run's last line is not JSON: $LAST2"
fi

echo ""
echo "fork-observability: $PASS ok, $FAIL fail"
[ "$FAIL" -eq 0 ] || exit 1
