#!/usr/bin/env bash
# Tests for cross-major delta-trunk propagation in mapping mode.
#
# THE PROBLEM: fork-side development lands on ONE release line (the default
# branch). Other majors' lines never see it — the ⊇ no-op test checks
# upstream→line reachability only, so fork-side commits are invisible to
# every other row (observed live 2026-11-30: two fork-side commits on
# rezus/forgejo-16 — PRs #166/#169 — missing from rezus/forgejo-17 while
# BOTH rows reported green no-ops).
#
# THE CONTRACT (fork.delta_trunk set):
#   1. A commit on the trunk reaches EVERY release line in the same walk
#      (propagation runs AFTER the upstream sync — the delta applies on top
#      of the line's fresh upstream state).
#   2. A trunk conflict escalates exactly like a sync conflict: rc 2,
#      stable conflict branch with markers, resolver event manifest.
#   3. ANCESTRY SELF-HEAL: a squash-flattened line (upstream + trunk
#      ancestry lost, tree identical) is RESTORED by the next walk — the
#      walk re-merges and reachability is re-established. `⊇` is
#      reachability, not content; the walk owns it.
#
# Hermetic: file:// bare repos, platform: local, stub validation delegate.
#
# Run: bash scripts/tests/mapping-propagate.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }

WORK=$(mktemp -d /var/tmp/mpr.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
git config --global user.email t@local >/dev/null 2>&1 || true
git config --global user.name test >/dev/null 2>&1 || true
git config --global init.defaultBranch master >/dev/null 2>&1 || true

# ── Fixture: two upstream lines; fork with two lines + a delta trunk ───────
UP="$WORK/up.git"; FORK="$WORK/fork.git"
git init -q --bare "$UP"
U="$WORK/u"; git init -q "$U"
( cd "$U"
  git remote add origin "$UP"
  echo r1 > f && git add f && git commit -qm r1 && git tag v16.0.0
  git push -q origin master refs/tags/v16.0.0
  git checkout -qb v16.0/line
  echo v16 > line16.txt && git add line16.txt && git commit -qm "v16 line"
  git tag v16.0.1
  git push -q origin v16.0/line refs/tags/v16.0.1
  git checkout -q master
  git checkout -qb v17.0/line
  echo v17 > line17.txt && git add line17.txt && git commit -qm "v17 line"
  git tag v17.0.1
  git push -q origin v17.0/line refs/tags/v17.0.1 )

git init -q --bare "$FORK"
F="$WORK/f"; git init -q "$F"
( cd "$F"
  git fetch -q "$UP" master
  git checkout -q -b rezus/16 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git checkout -q -b rezus/17 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git checkout -q -b rezus/dev rezus/16          # ← the delta trunk
  echo trunkfeat > trunkfile && git add trunkfile && git commit -qm "RZ/feat: trunk-only feature"
  git remote add origin "$FORK"
  git push -q origin rezus/16 rezus/17 rezus/dev )
git --git-dir="$FORK" symbolic-ref HEAD refs/heads/rezus/16

FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/"
cat > "$FM/stub-validate.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$FM/stub-validate.sh"
cat > "$FM/forks/propagate.yaml" <<EOF
name: propagate
mode: mapping
upstream:
  url: $UP
fork:
  url: $FORK
  platform: local
  delta_trunk: rezus/dev
validation_command: $FM/stub-validate.sh
mappings:
  - theirs: v16.0/line
    ours: rezus/16
    tags: derive
    line: v16
  - theirs: v17.0/line
    ours: rezus/17
    tags: derive
    line: v17
versioning:
  tag_pattern: "v*-rezus.*"
release:
  auto_cut: true
EOF

forkhead() { git --git-dir="$FORK" rev-parse "refs/heads/$1" 2>/dev/null; }
ancestor() { git --git-dir="$FORK" merge-base --is-ancestor "$1" "$2" 2>/dev/null; }
ORIG17=$(forkhead rezus/17)   # pre-walk 17 head — the squash-parent in scenario 2

# ── Scenario 1: one trunk commit reaches BOTH lines in ONE walk ────────────
echo "# propagation"
OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh propagate all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "walk rc 0"; else fail "walk rc $RC"; echo "$OUT" | tail -12; fi

if ancestor refs/heads/rezus/dev refs/heads/rezus/16; then
  ok "trunk ⊆ rezus/16 — line 16 received the fork delta"
else
  fail "rezus/16 did not receive the trunk commit"; echo "$OUT" | grep -A2 "row: v16"
fi
if ancestor refs/heads/rezus/dev refs/heads/rezus/17; then
  ok "trunk ⊆ rezus/17 — line 17 received the fork delta"
else
  fail "rezus/17 did not receive the trunk commit — the cross-major gap"; echo "$OUT" | grep -A3 "row: v17"
fi
if echo "$OUT" | grep -q "trunk: 1 commit(s) pending from rezus/dev"; then
  ok "walk reports trunk staleness before propagating"
else
  fail "trunk staleness missing from the walk"; echo "$OUT" | grep -i "trunk" | head -4
fi

# The mapping transport emits the observability contract too (the fork this
# observability is about — the forgejo self-sync — has no other record).
LAST=$(printf '%s' "$OUT" | grep -v '^[[:space:]]*$' | tail -n 1)
if printf '%s' "$LAST" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if "fork-observability" in d.get("event",{}) else 1)' 2>/dev/null; then
  ok "a mapping walk ends in a PluginResult carrying fork-observability"
  FO=$(printf '%s' "$LAST" | python3 -c 'import json,sys; print(json.dumps(json.loads(sys.stdin.read())["event"]["fork-observability"]))' 2>/dev/null)
  [ "$(printf '%s' "$FO" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d["rows"])')" = "2" ] && ok "rows counted per row (both majors visible: 2)" || fail "expected rows=2 in the block (got: $FO)"
  # Both rows owed the upstream merge in this fixture, and the walk cut
  # two releases — the block must say so rather than a default.
  printf '%s' "$LAST" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read())["event"]["fork-observability"]; sys.exit(0 if d["rows_owing_upstream"]==2 and d["releases_cut"]==2 else 1)' 2>/dev/null \
    && ok "lag + cuts reported honestly (2 rows owing upstream, 2 releases cut)" || fail "expected owing=2 cut=2, got: $FO"
else
  fail "mapping walk's last line is not the contract: $LAST"
fi
# Second walk: everything no-op, and the report must now show the trunk
# satisfied on BOTH lines (walk idempotence + post-propagation report).
OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh propagate all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "second walk rc 0 (idempotent)"; else fail "second walk rc $RC"; fi
# The lag signal, end to end: the same fork's next walk owes nothing — the
# count must FALL from 2 to 0, which is precisely what a lag view/alert reads.
LAST2=$(printf '%s' "$OUT" | grep -v '^[[:space:]]*$' | tail -n 1)
if printf '%s' "$LAST2" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read())["event"]["fork-observability"]; sys.exit(0 if d["rows_owing_upstream"]==0 and d["rows"]==2 else 1)' 2>/dev/null; then
  ok "lag falls 2 -> 0 on the next walk (the observable sync-lag signal)"
else
  fail "second walk should report rows=2 owing=0 (got: $LAST2)"
fi
if echo "$OUT" | grep -q "trunk: rezus/dev ⊆ rezus/16"; then
  ok "post-propagation report: trunk ⊆ rezus/16"
else
  fail "trunk ⊆ rezus/16 missing from no-op walk report"; echo "$OUT" | grep -i trunk | head -3
fi
if echo "$OUT" | grep -q "trunk: rezus/dev ⊆ rezus/17"; then
  ok "post-propagation report: trunk ⊆ rezus/17"
else
  fail "trunk ⊆ rezus/17 missing from no-op walk report"; echo "$OUT" | grep -i trunk | head -3
fi
# Both lines still mint THEIR OWN identities (propagation must not disturb
# the per-line release contract).
for t in v16.0.1-rezus.1 v17.0.1-rezus.1; do
  if [ -n "$(git --git-dir="$FORK" rev-parse --verify "refs/tags/$t" 2>/dev/null)" ]; then
    ok "identity mint unaffected: $t"
  else
    fail "missing identity tag $t"
  fi
done

# ── Scenario 2: ancestry self-heal after a squash-flattened line ───────────
echo "# ancestry self-heal"
# Simulate the #165 mistake: a PR merge flattened to ONE parent (the base),
# keeping the tree but destroying upstream + trunk reachability.
TREE=$(git --git-dir="$FORK" rev-parse refs/heads/rezus/17^{tree})
FLAT=$(git --git-dir="$FORK" commit-tree "$TREE" -p "$ORIG17" -m "squash: flattened 17")
git --git-dir="$FORK" update-ref refs/heads/rezus/17 "$FLAT"   # the walk clones this bare repo
if ancestor refs/heads/rezus/dev refs/heads/rezus/17; then
  fail "fixture broken: flattened 17 still reports trunk ancestry"
else
  ok "fixture: ancestry (trunk + upstream) destroyed, tree preserved"
fi

OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh propagate all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "self-heal walk rc 0"; else fail "self-heal walk rc $RC"; echo "$OUT" | tail -10; fi
if ancestor refs/heads/rezus/dev refs/heads/rezus/17; then
  ok "trunk ancestry RESTORED on rezus/17"
else
  fail "trunk ancestry not restored"
fi
# upstream ancestry: fetch the upstream ref through the fork repo
git --git-dir="$FORK" fetch -q "$UP" "v17.0/line" 2>/dev/null
if git --git-dir="$FORK" merge-base --is-ancestor FETCH_HEAD refs/heads/rezus/17 2>/dev/null; then
  ok "upstream ancestry RESTORED on rezus/17 (⊇ reachability owned by the walk)"
else
  fail "upstream ancestry not restored — the squash-flatten class persists"
fi

# ── Scenario 3: trunk conflict escalates like a sync conflict ──────────────
echo "# trunk conflict escalation"
# Line 16 and the trunk edit trunkfile divergently → next walk conflicts.
# Reset the local clones to their pushed state first (the walks moved origin).
( cd "$F"
  git fetch -q origin
  git checkout -q rezus/16 2>/dev/null
  git reset -q --hard refs/remotes/origin/rezus/16
  echo line-version > trunkfile && git commit -qam "line 16 wins on trunkfile"
  git push -q origin rezus/16
  git checkout -q rezus/dev 2>/dev/null
  git reset -q --hard refs/remotes/origin/rezus/dev
  echo trunk-version > trunkfile && git commit -qam "RZ/feat: trunk wins on trunkfile"
  git push -q origin rezus/dev )

OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh propagate all 2>&1)
RC=$?
if [ "$RC" -eq 2 ]; then
  ok "walk escalates trunk conflict with rc 2 (resolver contract)"
else
  fail "expected escalation rc 2, got $RC"; echo "$OUT" | tail -8
fi
if git --git-dir="$FORK" rev-parse --verify refs/heads/conflict/trunk-rezus-dev >/dev/null 2>&1; then
  ok "stable trunk conflict branch pushed (conflict/trunk-rezus-dev)"
else
  fail "trunk conflict branch missing"; echo "$OUT" | grep -i "conflict" | head -4
fi
if git --git-dir="$FORK" show refs/heads/conflict/trunk-rezus-dev:trunkfile 2>/dev/null | grep -q "^<<<<<<<"; then
  ok "conflict branch carries the 3-way markers for the resolver"
else
  fail "conflict branch has no markers — resolver would starve"
fi
if [ -f "$FM/manifests/propagate-needs-fix.json" ] && grep -q "trunk/rezus/dev" "$FM/manifests/propagate-needs-fix.json"; then
  ok "resolver event manifest written with the trunk row context"
else
  fail "resolver manifest missing or lacks trunk context"
fi
# The OTHER row stays healthy: 17 pulls the trunk commit cleanly while 16
# escalates (its conflict is local to line 16's trunkfile edit).
git --git-dir="$FORK" fetch -q "$FORK" rezus/17 2>/dev/null
if git --git-dir="$FORK" merge-base --is-ancestor refs/heads/rezus/dev FETCH_HEAD 2>/dev/null; then
  ok "line 17 unaffected by line 16's trunk conflict"
else
  fail "unrelated row disturbed by the escalation"
fi

echo ""
echo "mapping-propagate: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ] || exit 1
