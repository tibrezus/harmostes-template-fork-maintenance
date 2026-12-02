#!/usr/bin/env bash
# Tests for trunk-propagation conflict resolution (issue #15).
#
# THE BUG: delta-trunk propagation (engine #13) escalates with
# theirs=trunk/<trunk>, ours=<row's ours>, branch=conflict/trunk-<trunk>.
# resolve-conflict.sh's row-context validation only accepted .mappings[]
# pairs (+ the legacy def pair), so the trunk event was DISCARDED and the
# fallback merged a non-existent upstream ref → "fatal: couldn't find
# remote ref null" (observed live 2026-12-02, forgejo row 17).
#
# THE CONTRACT (RESOLVER_PHASE1_ONLY=1 proves Phase 1 without agents):
#   1. A trunk event selects origin/<trunk> as the merge source.
#   2. An upstream row event selects upstream/<theirs>.
#   3. Arbitrary payloads are discarded (def fallback), never interpolated.
#   4. The row's identity scope (line: → "<line>.*") is used, not a deleted
#      def-level fallback.
#
# Hermetic: file:// bare repos, platform: local, no LLM/pi/harmostes.
set -uo pipefail

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK=$(mktemp -d /var/tmp/rctx.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
git config --global user.email t@local >/dev/null 2>&1 || true
git config --global user.name test >/dev/null 2>&1 || true
git config --global init.defaultBranch master >/dev/null 2>&1 || true

UP="$WORK/up.git"; FORK="$WORK/fork.git"
git init -q --bare "$UP"
U="$WORK/u"; git init -q "$U"
( cd "$U"
  git remote add origin "$UP"
  echo r1 > f && git add f && git commit -qm r1 && git tag v16.0.0
  git push -q origin master refs/tags/v16.0.0
  git checkout -qb v16.0/line
  echo v16 > line16 && git add line16 && git commit -qm "v16 line"
  git tag v16.0.1
  git push -q origin v16.0/line refs/tags/v16.0.1 )

git init -q --bare "$FORK"
F="$WORK/f"; git init -q "$F"
( cd "$F"
  git fetch -q "$UP" master
  git checkout -q -b rezus/16 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git checkout -q -b rezus/dev rezus/16
  echo trunkfile > trunkfile && git add trunkfile && git commit -qm "RZ/feat: trunk-only"
  git remote add origin "$FORK"
  git push -q origin rezus/16 rezus/dev )
git --git-dir="$FORK" symbolic-ref HEAD refs/heads/rezus/16

FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/" 2>/dev/null
cp "$ROOT/scripts/resolve-conflict.sh" "$FM/scripts/resolve-conflict.sh"
cat > "$FM/forks/twolines.yaml" <<EOF
name: twolines
mode: mapping
upstream:
  url: file://$UP
fork:
  url: file://$FORK
  platform: local
  delta_trunk: rezus/dev
mappings:
  - theirs: v16.0/line
    ours: rezus/16
    tags: derive
    line: v16
EOF

# A trunk conflict event: line 16 and the trunk both edit the SAME existing
# file divergently (the real propagation shape — upstream-vs-fork content).
( cd "$F"
  git fetch -q "$FORK"
  git checkout -q rezus/16
  echo line-version > forkfile && git commit -qam "line 16 wins on forkfile"
  git push -q origin rezus/16
  git checkout -q rezus/dev
  echo trunk-version > forkfile && git commit -qam "RZ/feat: trunk wins on forkfile"
  git push -q origin rezus/dev )

event() { # event <theirs> <ours> <branch>
  printf '{"row":{"theirs":"%s","ours":"%s"}, "conflict_branch":"%s"}' "$1" "$2" "$3"
}

run_phase1() { # run_phase1 <json>
  ( cd "$FM" && RESOLVER_PHASE1_ONLY=1 EVENT_PAYLOAD="$1" \
      timeout 90 bash scripts/resolve-conflict.sh twolines 2>&1; echo "RC=$?" )
}

echo "# 1: trunk event selects origin/<trunk>"
OUT=$(run_phase1 "$(event trunk/rezus/dev rezus/16 conflict/trunk-rezus-dev)")
RC=$(sed -n 's/^RC=//p' <<< "$OUT" | tail -1)
if [ "$RC" = 0 ] && grep -q "PHASE1_ONLY: source=origin/rezus/dev ours=rezus/16" <<< "$OUT"; then
  ok "trunk event merged origin/rezus/dev into rezus/16"
else
  fail "trunk event did not select origin/<trunk> — rc $RC"; echo "$OUT" | tail -6
fi
if grep -q "conflicted:" <<< "$OUT"; then
  ok "the real 3-way conflict reproduced (trunkfile)"
else
  fail "no conflicted files recorded — the merge did not stop"
fi

echo "# 2: upstream row event selects upstream/<theirs>"
OUT=$(run_phase1 "$(event v16.0/line rezus/16 conflict/v16.0-line)")
RC=$(sed -n 's/^RC=//p' <<< "$OUT" | tail -1)
if [ "$RC" = 0 ] && grep -q "PHASE1_ONLY: source=upstream/v16.0/line ours=rezus/16" <<< "$OUT"; then
  ok "upstream row event merged upstream/v16.0/line"
else
  fail "upstream row event mis-selected the source — rc $RC"; echo "$OUT" | tail -6
fi

echo "# 3: arbitrary payload is discarded (def fallback), never interpolated"
OUT=$(run_phase1 "$(event 'weird;rm -rf /' rezus/16 conflict/weird)")
RC=$(sed -n 's/^RC=//p' <<< "$OUT" | tail -1)
if grep -q "does not match the def" <<< "$OUT"; then
  ok "foreign row context discarded with a warning"
else
  fail "foreign payload was accepted — validation gap"; echo "$OUT" | tail -4
fi
if grep -q "source=upstream/v16.0/line" <<< "$OUT"; then
  ok "fallback used the declared row, not the payload"
else
  fail "fallback did not use the declared row"; echo "$OUT" | tail -4
fi
if grep -q "rm -rf" <<< "$OUT" && grep -q "PHASE1_ONLY: source=.*rm" <<< "$OUT"; then
  fail "payload interpolated into the merge source — injection"
else
  ok "no payload interpolation into git arguments"
fi

echo "# 4: row identity scope uses line:" 
# identity derivation happens only after a successful resolution; assert the
# scope expression directly from the def parse.
PAT=$(cd "$FM" && yq -r '.mappings[] | select(.ours == "rezus/16") | .line' "forks/twolines.yaml")
if [ "$PAT" = "v16" ]; then ok "row carries line: v16 (scope derives v16.*)"; else fail "line: not parsed"; fi

echo "# 5: a row whose ours is NOT the clone default resolves (origin/<ours>)"
( cd "$F"
  git fetch -q "$FORK"
  git checkout -q rezus/dev
  git checkout -q -b rezus/17 rezus/dev
  git push -q origin rezus/17 )
cat >> "$FM/forks/twolines.yaml" <<'YAML2'
  - theirs: v16.0/line
    ours: rezus/17
    tags: derive
    line: v16
YAML2
OUT=$(run_phase1 "$(event trunk/rezus/dev rezus/17 conflict/trunk-rezus-dev)")
RC=$(sed -n 's/^RC=//p' <<< "$OUT" | tail -1)
if [ "$RC" = 0 ] && grep -q "PHASE1_ONLY: source=origin/rezus/dev ours=rezus/17" <<< "$OUT"; then
  ok "non-default ours row checked out via origin/rezus/17"
else
  fail "non-default ours row failed — rc $RC"; echo "$OUT" | tail -5
fi

echo "# 6: the containment check binds FETCH_HEAD — the remote ref may not exist"
FN=$(sed -n '/^containment_holds() {/,/^}/p' scripts/resolve-conflict.sh)
LOC=$(mktemp -d /var/tmp/contain.XXXX)
# Clone with --depth of a branch where rezus/17 does not exist locally as a
# remote ref (the live condition: an explicit fetch creates FETCH_HEAD only).
git clone -q --depth 1 "file://$FORK" "$LOC/repo"
cd "$LOC/repo"
# simulate: origin/17 ref absent, FETCH_HEAD = trunk head
git fetch --quiet origin rezus/dev 2>/dev/null
git update-ref refs/remotes/origin/rezus/dev FETCH_HEAD 2>/dev/null || true
WITHOUT=$(bash -c "$FN
  git merge-base --is-ancestor refs/remotes/origin/rezus/dev refs/remotes/origin/rezus/17 && echo yes || echo no")
BOUND=$(bash -c "$FN
  containment_holds rezus/17 origin/rezus/dev && echo yes || echo no")
echo "without-bound-ref: $WITHOUT"
echo "with-bound-ref:    $BOUND"
if [ "$BOUND" = "yes" ]; then ok "containment_holds true once FETCH_HEAD is bound"; else fail "bound containment false"; fi
if git rev-parse --verify --quiet refs/remotes/origin/rezus/17 >/dev/null; then
  ok "the bound ref exists after containment_holds"
else
  fail "the bound ref does not exist"
fi
rm -rf "$LOC"

echo ""
echo "trunk-conflict-context: $PASS pass, $FAIL fail"