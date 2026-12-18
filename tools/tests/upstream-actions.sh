#!/usr/bin/env bash
# The actions group, without GitHub. A stand-in curl answers the release and
# commit queries. The worktree stays clean, including under --update, and the
# report's patch applies with git apply. A pin that already matches writes
# no patch. A run that never creates the pin scratch still exits 0, and an
# unknown group still exits 2.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
SCRIPT_SRC="${SCRIPT_SRC:-$repo/tools/upstream}"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
work="$ROOT/work"
mkdir -p "$work/tools" "$work/.github/workflows"
cp "$SCRIPT_SRC" "$work/tools/upstream"
chmod +x "$work/tools/upstream"

old_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
new_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
cat >"$work/.github/workflows/ci.yml" <<EOF
name: ci
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@${old_sha} # v1.0.0
      - uses: actions/setup-java@v4
EOF
cat >"$work/.github/workflows/publish.yml" <<EOF
name: publish
on: push
jobs:
  crates:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@${old_sha} # v1.0.0
EOF

git -C "$work" init -q -b main
git -C "$work" config commit.gpgsign false
git -C "$work" config user.email "test@example.com"
git -C "$work" config user.name "test"
git -C "$work" add .github tools
git -C "$work" commit -q -m init

bash_bin="$(command -v bash)"
cat >"$ROOT/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url=""
for arg in "$@"; do url="$arg"; done
case "$url" in
    */releases/latest)
        printf '%s\n' "{\"tag_name\":\"${MOCK_TAG:-v9.9.9}\"}"
        ;;
    */commits/*)
        printf '%s\n' "{\"sha\":\"${MOCK_SHA}\"}"
        ;;
    *)
        echo "unexpected $url" >&2
        exit 1
        ;;
esac
EOF
printf '%s\n' "#!${bash_bin}" | cat - <(tail -n +2 "$ROOT/curl") >"$ROOT/curl.new"
mv "$ROOT/curl.new" "$ROOT/curl"
chmod +x "$ROOT/curl"

fail() {
    echo "FAIL $*" >&2
    exit 1
}

export PATH="$ROOT:$PATH"
export GH_TOKEN=test
export MOCK_SHA="$new_sha"
export MOCK_TAG=v9.9.9

(
    cd "$work"
    bash ./tools/upstream --group actions --update --report "$ROOT/report.md"
) >"$ROOT/out" 2>"$ROOT/err" || fail "update run: $(cat "$ROOT/err" "$ROOT/out")"

[ -z "$(git -C "$work" status --porcelain)" ] || fail "worktree dirty: $(git -C "$work" status --porcelain)"
grep -q "$old_sha" "$work/.github/workflows/ci.yml" || fail "pin was edited in the tree"
grep -q "actions/checkout: v1.0.0 -> v9.9.9" "$ROOT/out" || fail "stdout: $(cat "$ROOT/out")"
grep -q "changes: 1" "$ROOT/out" || fail "change count: $(cat "$ROOT/out")"
grep -q "actions/setup-java@v4 is not pinned" "$ROOT/out" || fail "unpinned note: $(cat "$ROOT/out")"
grep -q "does not edit .github/workflows/" "$ROOT/report.md" || fail "report never says the tree stays"
grep -c '^diff --git ' "$ROOT/report.md" | grep -qx 2 || fail "expected two files in the patch"

awk '
    $0 == "END_ACTION_PIN_PATCH" && seen { exit }
    seen { print }
    index($0, "git apply <<") { seen = 1 }
' "$ROOT/report.md" >"$ROOT/pin.patch"
[ -s "$ROOT/pin.patch" ] || fail "empty patch"
git -C "$work" apply --check "$ROOT/pin.patch" || fail "patch does not apply"
git -C "$work" apply "$ROOT/pin.patch"
grep -q "${new_sha} # v9.9.9" "$work/.github/workflows/ci.yml" || fail "ci.yml pin"
grep -q "${new_sha} # v9.9.9" "$work/.github/workflows/publish.yml" || fail "publish.yml pin"
git -C "$work" checkout -q -- .github

export MOCK_TAG=v1.0.0
(
    cd "$work"
    bash ./tools/upstream --group actions --report "$ROOT/current.md"
) >"$ROOT/out2"
grep -q "Nothing newer." "$ROOT/current.md" || fail "current report: $(cat "$ROOT/current.md")"
grep -q "There is no patch." "$ROOT/current.md" || fail "current report has a patch section"
if grep -q '^diff --git ' "$ROOT/current.md"; then
    fail "current pins produced a diff"
fi
grep -q "changes: 0" "$ROOT/out2" || fail "current count: $(cat "$ROOT/out2")"

set +e
bash "$work/tools/upstream" --group nix-inputs >"$ROOT/nix-out" 2>"$ROOT/nix-err"
nix_status=$?
set -e
[ "$nix_status" -eq 0 ] || fail "nix-inputs without --update exited $nix_status: $(cat "$ROOT/nix-err" "$ROOT/nix-out")"
grep -q "run with --update" "$ROOT/nix-out" || fail "nix-inputs stdout: $(cat "$ROOT/nix-out")"
grep -q "changes: 0" "$ROOT/nix-out" || fail "nix-inputs count: $(cat "$ROOT/nix-out")"

set +e
bash "$work/tools/upstream" >"$ROOT/none-out" 2>"$ROOT/none-err"
none_status=$?
set -e
[ "$none_status" -eq 2 ] || fail "missing group exited $none_status: $(cat "$ROOT/none-err" "$ROOT/none-out")"
grep -q "unknown group: ''" "$ROOT/none-err" || fail "missing group stderr: $(cat "$ROOT/none-err")"

echo ok
