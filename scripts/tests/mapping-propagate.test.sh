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
# Second walk: everything no-op, and the report must now show the trunk
# satisfied on BOTH lines (walk idempotence + post-propagation report).
OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh propagate all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "second walk rc 0 (idempotent)"; else fail "second walk rc $RC"; fi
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

# ── Scenario 4: the stale-output deadlock (#210 aftermath, 2026-12-08) ─────
# A line whose committed generated layer went stale fails the validation
# delegate on the UPSTREAM-ONLY tree; the trunk carried the regen fix. The
# old order validated+pushed upstream first and RETURNED on failure — the
# trunk could never land on the line that needed it most (rezus/forgejo-17
# replayed the identical failure Dec 6→8). Contract: the trunk rides INTO
# the row's validation — one combined validate+push heals the line.
echo "# stale-output deadlock regression"
U2="$WORK/u2.git"; git init -q --bare "$U2"
( cd "$WORK/u"
  git remote add u2 "$U2"
  git push -q u2 master refs/tags/v16.0.0
  git checkout -qb v16.0/line2 v16.0/line
  echo upstream-move > up2.txt && git add up2.txt && git commit -qm "v16 upstream move"
  git push -q u2 v16.0/line2 )
FORK2="$WORK/fork2.git"; git init -q --bare "$FORK2"
F2="$WORK/f2"; git init -q "$F2"
( cd "$F2"
  git fetch -q "$U2" refs/tags/v16.0.0
  # the line is cut from the PRE-MOVE upstream — the upstream move is
  # genuinely pending, so the walk exercises the upstream-merge + trunk
  # + combined-validation path, not the ⊇ no-op.
  git checkout -q -b rezus/16 FETCH_HEAD
  # the STALE OUTPUT: committed before the generator fix; only the trunk's
  # regeneration lets the delegate pass.
  echo stale > generated.txt && git add generated.txt && git commit -qm "stale generated layer"
  git checkout -q -b rezus/dev rezus/16
  echo regenerated > generated.txt && git add generated.txt && git commit -qm "RZ/fix: regenerate the generated layer"
  git remote add origin "$FORK2"
  git push -q origin rezus/16 rezus/dev )
FM2="$WORK/fm2"; mkdir -p "$FM2/scripts" "$FM2/forks"
cp -r "$ROOT/scripts/." "$FM2/scripts/"
# The delegate FAILS unless the tree carries the trunk's regeneration —
# the exact shape: line+upstream alone cannot pass; line+upstream+trunk can.
printf '#!/usr/bin/env bash\n[ "$(cat generated.txt 2>/dev/null)" = "regenerated" ] || exit 1\nexit 0\n' > "$FM2/stub-validate.sh"
chmod +x "$FM2/stub-validate.sh"
cat > "$FM2/forks/deadlock.yaml" <<YAML
name: deadlock
mode: mapping
upstream:
  url: $U2
fork:
  url: $FORK2
  platform: local
  delta_trunk: rezus/dev
validation_command: $FM2/stub-validate.sh
mappings:
  - theirs: v16.0/line2
    ours: rezus/16
    line: v16
versioning:
  tag_pattern: "v*-rezus.*"
YAML
OUT=$(cd "$FM2" && timeout 120 bash scripts/sync-fork.sh deadlock all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "deadlock walk rc 0 (trunk healed the validation)"; else fail "deadlock walk rc $RC"; echo "$OUT" | tail -8; fi
if git --git-dir="$FORK2" merge-base --is-ancestor refs/heads/rezus/dev refs/heads/rezus/16; then
  ok "trunk landed on the stale line (rezus/dev subset rezus/16)"
else
  fail "the trunk never reached the stale line — the deadlock class"
fi
if git --git-dir="$FORK2" log --format=%s refs/heads/rezus/16 | grep -q "v16 upstream move"; then
  ok "upstream move landed in the same combined push"
else
  fail "upstream move missing from the line"
fi
if git --git-dir="$FORK2" cat-file -p refs/heads/rezus/16:generated.txt 2>/dev/null | grep -q regenerated; then
  ok "pushed tree carries the REGENERATED output, not the stale one"
else
  fail "the stale output reached the line"
fi
