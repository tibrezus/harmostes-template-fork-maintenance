#!/usr/bin/env bash
# Tests for per-row upstream_pattern in mapping mode (branch-per-major).
#
# A fork can track TWO upstream majors at once (v16.0/line → rezus/16 AND
# v17.0/line → rezus/17). Identity derivation must be scoped to EACH row's
# own release line: the v17 row claims v17 tags and mints v17-rezus.N; the
# v16 row keeps the def-level pattern. With only the def-level pattern the
# v17 row would derive a v16 identity (v16 history is reachable from the v17
# branch) and either mint the wrong major's tag or report "behind" and never
# cut — the multi-major failure this gate pins.
#
# Hermetic: file:// bare repos, platform: local, stub validation delegate.
#
# Run: bash scripts/tests/mapping-row-pattern.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $1" >&2; }

WORK=$(mktemp -d /var/tmp/mrp.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
git config --global user.email t@local >/dev/null 2>&1 || true
git config --global user.name test >/dev/null 2>&1 || true
git config --global init.defaultBranch master >/dev/null 2>&1 || true

# ── Fixture: two upstream release lines, two fork release branches ─────────
UP="$WORK/up.git"; FORK="$WORK/fork.git"
git init -q --bare "$UP"
U="$WORK/u"; git init -q "$U"
( cd "$U"
  git remote add origin "$UP"
  echo r1 > f && git add f && git commit -qm r1 && git tag v16.0.0
  git push -q origin master refs/tags/v16.0.0
  # v16 line: moves past master, tags v16.0.7
  git checkout -qb v16.0/line
  echo v16 > line16.txt && git add line16.txt && git commit -qm "v16 line"
  git tag v16.0.7
  git push -q origin v16.0/line refs/tags/v16.0.7
  # v17 line: branches OFF MASTER (carries v16.0.0, NOT v16.0.7), tags v17.0.2
  git checkout -q master
  git checkout -qb v17.0/line
  echo v17 > line17.txt && git add line17.txt && git commit -qm "v17 line"
  git tag v17.0.2
  git push -q origin v17.0/line refs/tags/v17.0.2 )

git init -q --bare "$FORK"
F="$WORK/f"; git init -q "$F"
( cd "$F"
  git fetch -q "$UP" master
  git checkout -q -b rezus/16 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git checkout -q -b rezus/17 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git remote add origin "$FORK"
  git push -q origin rezus/16 rezus/17 )
git --git-dir="$FORK" symbolic-ref HEAD refs/heads/rezus/16

# ── Engine payload: two rows, v17 row carries its own pattern ──────────────
FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/"
cat > "$FM/stub-validate.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$FM/stub-validate.sh"
cat > "$FM/forks/twomajor.yaml" <<EOF
name: twomajor
mode: mapping
upstream:
  url: $UP
fork:
  url: $FORK
  platform: local
validation_command: $FM/stub-validate.sh
mappings:
  - theirs: v16.0/line
    ours: rezus/16
    tags: derive
  - theirs: v17.0/line
    ours: rezus/17
    tags: derive
    upstream_pattern: "v17.0.*"
versioning:
  upstream_pattern: "v16.0.*"
  tag_pattern: "v*-rezus.*"
release:
  auto_cut: true
EOF

# ── Row parse: the walk must read the per-row pattern field ────────────────
echo "# row parse"
ROWS=$(yq -r '.mappings[] | .theirs + " " + .ours + " " + (.upstream_pattern // "")' "$FM/forks/twomajor.yaml")
if [ "$(echo "$ROWS" | sed -n 2p)" = "v17.0/line rezus/17 v17.0.*" ]; then
  ok "row 2 carries its own pattern through the walk's parse"
else
  fail "row parse lost the per-row pattern (got: $(echo "$ROWS" | sed -n 2p))"
fi
if [ "$(echo "$ROWS" | sed -n 1p)" = "v16.0/line rezus/16 " ]; then
  ok "row 1 pattern empty → def-level fallback"
else
  fail "row 1 should have an empty pattern field"
fi

# ── Run the walk: both rows merge, validate, push, cut ─────────────────────
echo "# walk"
OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh twomajor all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then ok "walk rc 0"; else fail "walk rc $RC"; echo "$OUT" | tail -12; fi

fork_tag() { git --git-dir="$FORK" rev-parse --verify "refs/tags/$1" 2>/dev/null; }
head16=$(git --git-dir="$FORK" rev-parse refs/heads/rezus/16)
head17=$(git --git-dir="$FORK" rev-parse refs/heads/rezus/17)

if [ -n "$(fork_tag v16.0.7-rezus.1)" ]; then
  ok "v16 row minted v16.0.7-rezus.1 (def-level fallback pattern)"
else
  fail "v16 row did not mint v16.0.7-rezus.1"; echo "$OUT" | grep -A2 "row: v16"
fi
if [ "$(fork_tag v16.0.7-rezus.1)" = "$head16" ]; then
  ok "v16 tag points at rezus/16 head"
else
  fail "v16 tag points elsewhere"
fi
if [ -n "$(fork_tag v17.0.2-rezus.1)" ]; then
  ok "v17 row minted v17.0.2-rezus.1 (per-row pattern)"
else
  fail "v17 row did not mint v17.0.2-rezus.1 — the multi-major failure"; echo "$OUT" | grep -A3 "row: v17"
fi
if [ "$(fork_tag v17.0.2-rezus.1)" = "$head17" ]; then
  ok "v17 tag points at rezus/17 head"
else
  fail "v17 tag points elsewhere"
fi
# The v17 branch must NEVER carry a v16-identity tag (the wrong-major mint).
if git --git-dir="$FORK" tag --points-at "$head17" | grep -q "^v16"; then
  fail "v17 head carries a v16-identity tag — wrong-major mint"
else
  ok "no v16-identity tag on the v17 head"
fi
if echo "$OUT" | grep -qE "identity:? v17.0.2|released: v17.0.2-rezus.1"; then
  ok "v17 row reports its own identity"
else
  fail "v17 row did not report v17.0.2 identity"; echo "$OUT" | grep -iE "identity|released" | head -4
fi

echo ""
echo "mapping-row-pattern: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ] || exit 1
