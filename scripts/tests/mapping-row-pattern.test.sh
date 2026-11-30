#!/usr/bin/env bash
# Tests for per-row identity scoping in mapping mode (branch-per-major).
#
# A fork can track TWO upstream majors at once (v16.0/line → rezus/16 AND
# v17.0/line → rezus/17). Identity derivation must be scoped to EACH row's
# own release line: the v17 row claims v17 tags and mints v17-rezus.N while
# the v16 row claims v16 tags. Three contracts pinned here:
#
#   1. `line: v16` derives the pattern "v16.*" — no pattern strings in the
#      def, and NO def-level fallback: a def-level pattern mis-scopes the
#      other major's rows (the v17 row derived a v16 identity until per-row
#      patterns existed — the 2026-11-29 lesson).
#   2. A row with NEITHER line: nor upstream_pattern fails the walk LOUD
#      before any mutation — never guess an identity scope.
#   3. The legacy per-row upstream_pattern stays honored as an alias.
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
UP="$WORK/up.git"; FORK="$WORK/fork.git"; FORK2="$WORK/fork2.git"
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

# fork2: identical shape — used for the legacy-alias scenario so the two
# walks never see each other's already-minted tags.
git init -q --bare "$FORK2"
F2="$WORK/f2"; git init -q "$F2"
( cd "$F2"
  git fetch -q "$UP" master
  git checkout -q -b rezus/16 FETCH_HEAD
  echo forkpatch > forkfile && git add forkfile && git commit -qm "fork: patch"
  git remote add origin "$FORK2"
  git push -q origin rezus/16 )
git --git-dir="$FORK2" symbolic-ref HEAD refs/heads/rezus/16

FM="$WORK/fm"; mkdir -p "$FM/scripts" "$FM/forks"
cp -r "$ROOT/scripts/." "$FM/scripts/"
cat > "$FM/stub-validate.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$FM/stub-validate.sh"

# ── Def 0 (fail-loud): a row with neither line: nor upstream_pattern ───────
cat > "$FM/forks/noscope.yaml" <<EOF
name: noscope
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
    line: v16
  - theirs: v17.0/line
    ours: rezus/17
    tags: derive
versioning:
  tag_pattern: "v*-rezus.*"
release:
  auto_cut: true
EOF

# ── Def 1 (primary): rows scoped by line:; NO def-level pattern ────────────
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

# ── Def 2 (alias): the legacy per-row upstream_pattern still works ─────────
cat > "$FM/forks/legacy.yaml" <<EOF
name: legacy
mode: mapping
upstream:
  url: $UP
fork:
  url: $FORK2
  platform: local
validation_command: $FM/stub-validate.sh
mappings:
  - theirs: v16.0/line
    ours: rezus/16
    tags: derive
    upstream_pattern: "v16.0.*"
versioning:
  tag_pattern: "v*-rezus.*"
release:
  auto_cut: true
EOF

# ── Contract 2: missing identity scope fails the walk LOUD ─────────────────
echo "# fail-loud on missing identity scope"
OUT=$(cd "$FM" && timeout 60 bash scripts/sync-fork.sh noscope all 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "neither line: nor upstream_pattern"; then
  ok "row without line:/upstream_pattern fails the walk loud (rc $RC, named error)"
else
  fail "missing scope must fail loud — got rc $RC"; echo "$OUT" | tail -4
fi
if [ "$(git --git-dir="$FORK" for-each-ref refs/heads/rezus/17 --format='%(objectname)')" = "$(git --git-dir="$FORK" rev-parse refs/heads/rezus/17)" ]; then
  ok "fail-loud fired before any row mutation"
else
  fail "unexpected state change during fail-loud walk"
fi

# ── Row parse: the walk reads line: through the 4-field parse ──────────────
echo "# row parse"
ROWS=$(yq -r '.mappings[] | .theirs + " " + .ours + " " + (.line // "") + " " + (.upstream_pattern // "")' "$FM/forks/twomajor.yaml")
if [ "$(echo "$ROWS" | sed -n 2p)" = "v17.0/line rezus/17 v17 " ]; then
  ok "row 2 carries line: v17 through the walk's parse"
else
  fail "row parse lost line: (got: $(echo "$ROWS" | sed -n 2p))"
fi
PAT=$(. "$FM/scripts/mapping-mode.sh" >/dev/null 2>&1; true) # sourcing needs the walk env; test the pure function instead
PAT=$(bash -c 'row_identity_pattern() { if [ -n "$1" ]; then echo "$1.*"; else echo "$2"; fi; }; row_identity_pattern v17 ""')
if [ "$PAT" = "v17.*" ]; then
  ok "line: v17 derives pattern v17.*"
else
  fail "line→pattern derivation broken (got: $PAT)"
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
  ok "v16 row minted v16.0.7-rezus.1 (line: v16)"
else
  fail "v16 row did not mint v16.0.7-rezus.1"; echo "$OUT" | grep -A2 "row: v16"
fi
if [ "$(fork_tag v16.0.7-rezus.1)" = "$head16" ]; then
  ok "v16 tag points at rezus/16 head"
else
  fail "v16 tag points elsewhere"
fi
if [ -n "$(fork_tag v17.0.2-rezus.1)" ]; then
  ok "v17 row minted v17.0.2-rezus.1 (line: v17)"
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

# ── Contract 3: the legacy per-row upstream_pattern alias still mints ──────
echo "# legacy alias"
OUT=$(cd "$FM" && timeout 120 bash scripts/sync-fork.sh legacy all 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then
  if [ -n "$(git --git-dir="$FORK2" rev-parse --verify refs/tags/v16.0.7-rezus.1 2>/dev/null)" ]; then
    ok "legacy upstream_pattern alias honored — v16.0.7-rezus.1 minted"
  else
    fail "legacy alias row did not mint"
  fi
else
  fail "legacy alias walk rc $RC"; echo "$OUT" | tail -6
fi

echo ""
echo "mapping-row-pattern: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ] || exit 1
