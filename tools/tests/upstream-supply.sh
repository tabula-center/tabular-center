#!/usr/bin/env bash
# tools/upstream-supply.sh without Grok, GitHub, or Maven. Stand-in curl, git,
# gh and grok answer the packet and the agents. --list matches dependencies.toml
# and the workflow matrix. A clean verdict calls grok once and files nothing.
# A finding calls grok twice, and the issue holds one git apply patch per
# solution. A patch that does not apply is still filed and marked. An agent
# that exits non-zero files nothing. The grok pin matches tools/upstream-repair.sh.
# nix flake check copies the tree without .git. When this directory is not
# already a worktree, the test initializes one so git status and git apply
# see the same tree a checkout does. An existing checkout is left alone.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
MOCK_DIR="$ROOT/mock"
mkdir -p "$MOCK_DIR"
bash_bin="$(command -v bash)"
REAL_GIT="$(command -v git)"

fail() {
    echo "FAIL $*" >&2
    exit 1
}

install_stub() {
    local name="$1" body="$2"
    printf '%s\n' "$body" >"$ROOT/$name"
    printf '%s\n' "#!${bash_bin}" | cat - <(tail -n +2 "$ROOT/$name") >"$ROOT/$name.new"
    mv "$ROOT/$name.new" "$ROOT/$name"
    chmod +x "$ROOT/$name"
}

install_stub curl "$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${MOCK_FETCH_FAIL:-0}" = 1 ]; then
    echo "fetch failed" >&2
    exit 1
fi
url=""
for arg in "$@"; do
    case "$arg" in
        http*) url="$arg" ;;
    esac
done
printf '%s\n' "$url" >>"${MOCK_DIR}/curl-urls"
case "$url" in
    *supply-test-token*)
        echo "token in url $url" >&2
        exit 1
        ;;
    *.sha256)
        printf '%s\n' "$MOCK_SHA256"
        ;;
    *maven-metadata.xml)
        printf '<metadata><version>%s</version></metadata>\n' "$MOCK_VERSION"
        ;;
    *api.osv.dev*)
        printf '%s\n' '{"vulns":[]}'
        ;;
    *api.github.com*/releases/latest*)
        printf '{"tag_name":"%s","body":"notes"}\n' "${MOCK_LATEST:-1.94.0}"
        ;;
    *api.github.com*)
        printf '%s\n' '{"tag_name":"v9","body":"notes","commits":[]}'
        ;;
    *crates.io/api/v1/crates/iced/*)
        printf '{"version":{"checksum":"%s","rust_version":"1.88"}}\n' "$MOCK_ICED_SHA"
        ;;
    *crates.io/api/v1/crates/iced)
        printf '{"crate":{"max_stable_version":"%s"}}\n' "${MOCK_ICED_NEWEST:-0.14.0}"
        ;;
    *)
        echo "unexpected $url" >&2
        exit 1
        ;;
esac
EOF
)"

install_stub git "$(cat <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = ls-remote ]; then
    if [ "\${MOCK_FETCH_FAIL:-0}" = 1 ]; then
        echo "ls-remote failed" >&2
        exit 1
    fi
    pattern=""
    for arg in "\$@"; do
        case "\$arg" in
            refs/*|jdk-*) pattern="\$arg" ;;
        esac
    done
    if [ "\$pattern" = "jdk-*-ga" ]; then
        printf '%s\trefs/tags/jdk-21-ga\n' "\$MOCK_PEEL"
        printf '%s\trefs/tags/jdk-25-ga\n' "\$MOCK_PEEL"
        exit 0
    fi
    if [ -z "\$pattern" ]; then
        printf '%s\trefs/tags/509.1.1\n' "\$MOCK_PEEL"
        printf '%s\trefs/tags/509.1.1^{}\n' "\$MOCK_PEEL"
        exit 0
    fi
    tag="\${pattern#refs/tags/}"
    printf '%s\trefs/tags/%s\n' "\$MOCK_PEEL" "\$tag"
    printf '%s\trefs/tags/%s^{}\n' "\$MOCK_PEEL" "\$tag"
    exit 0
fi
exec ${REAL_GIT} "\$@"
EOF
)"

install_stub gh "$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${MOCK_DIR}/gh-log"
cmd="${1:-}"
sub="${2:-}"
if [ "$cmd" = issue ] && [ "$sub" = list ]; then
    if [ "${MOCK_OPEN_ISSUE:-0}" = 1 ]; then
        jq -n --arg t "Supply chain: ${MOCK_DEP:-kotlin}" '[{number:7, title:$t, state:"open"}]'
    else
        printf '%s\n' '[]'
    fi
    exit 0
fi
body=""
prev=""
for arg in "$@"; do
    if [ "$prev" = --body-file ]; then
        body="$arg"
    fi
    prev="$arg"
done
if [ "$cmd" = issue ] && [ "$sub" = create ]; then
    cp "$body" "${MOCK_DIR}/issue.md"
    printf '%s\n' "https://example.test/issues/1"
    exit 0
fi
if [ "$cmd" = issue ] && [ "$sub" = edit ]; then
    cp "$body" "${MOCK_DIR}/issue.md"
    exit 0
fi
if [ "$cmd" = issue ] && { [ "$sub" = close ] || [ "$sub" = reopen ]; }; then
    printf '%s\n' "$sub" >>"${MOCK_DIR}/gh-closed"
    exit 0
fi
echo "unexpected gh $*" >&2
exit 1
EOF
)"

install_stub grok "$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${GH_TOKEN:-}" ] || [ -n "${GITHUB_TOKEN:-}" ]; then
    echo "token leaked to grok" >&2
    exit 1
fi
prompt=""
prev=""
for arg in "$@"; do
    if [ "$prev" = --prompt-file ]; then
        prompt="$arg"
    fi
    prev="$arg"
done
[ -n "$prompt" ] || { echo "grok: no prompt" >&2; exit 1; }
if grep -q supply-test-token "$prompt"; then
    echo "token in prompt" >&2
    exit 1
fi
printf 'x\n' >>"${MOCK_DIR}/grok-calls"
n="$(wc -l <"${MOCK_DIR}/grok-calls" | tr -d ' ')"
cp "$prompt" "${MOCK_DIR}/prompt-${n}.md"
if grep -q '^Propose solutions' "$prompt"; then
    cat "${MOCK_SOLUTIONS}"
    exit 0
fi
if [ "${MOCK_GROK_FAIL:-0}" = 1 ]; then
    echo "grok failed" >&2
    exit 1
fi
if [ "${MOCK_VERDICT:-clean}" = finding ]; then
    cat "${MOCK_FINDING}"
else
    cat "${MOCK_CLEAN}"
fi
EOF
)"

kotlin_ver="$(awk '
    /^\[kotlin\]/ { inside = 1; next }
    /^\[/ { inside = 0 }
    inside && /^version[[:space:]]*=/ {
        v = $0
        sub(/^[^=]*=[[:space:]]*"/, "", v)
        sub(/".*$/, "", v)
        print v
        exit
    }
' "$repo/dependencies.toml")"
kotlin_sha="$(jq -r --arg p "org/jetbrains/kotlin/kotlin-gradle-plugin/${kotlin_ver}/kotlin-gradle-plugin-${kotlin_ver}.jar" 'first(.artifacts[] | select(.path == $p) | .sha256) // empty' "$repo/tabular-center-kotlin/nix/gradle-lock.json")"
[ -n "$kotlin_sha" ] || fail "kotlin jar is not in the lock"
iced_sha="$(awk '
    /^name = "iced"$/ { hit = 1 }
    hit && /^checksum = / {
        v = $0
        sub(/^checksum = "/, "", v)
        sub(/".*$/, "", v)
        print v
        exit
    }
' "$repo/tabular-center-rust/examples/05-iced/Cargo.lock")"
[ -n "$iced_sha" ] || fail "iced checksum is not in the lock"
peel="$(jq -r '.pins[] | select(.identity == "swift-syntax") | .state.revision' "$repo/tabular-center-swift/macros/Package.resolved")"
[ -n "$peel" ] || fail "swift-syntax revision is missing"

rust_ver="$(awk '
    /^\[rust\]/ { inside = 1; next }
    /^\[/ { inside = 0 }
    inside && /^version[[:space:]]*=/ {
        v = $0
        sub(/^[^=]*=[[:space:]]*"/, "", v)
        sub(/".*$/, "", v)
        print v
        exit
    }
' "$repo/dependencies.toml")"
[ -n "$rust_ver" ] || fail "rust version is missing"
case "$rust_ver" in
    *.*.*) rust_tag="$rust_ver" ;;
    *) rust_tag="${rust_ver}.0" ;;
esac

export PATH="$ROOT:$PATH"
export MOCK_DIR MOCK_SHA256="$kotlin_sha" MOCK_VERSION="$kotlin_ver"
export MOCK_ICED_SHA="$iced_sha" MOCK_ICED_NEWEST=0.14.0
export MOCK_PEEL="$peel" MOCK_LATEST="$rust_tag"
export MOCK_VERDICT=clean MOCK_DEP=kotlin
export GH_TOKEN=supply-test-token XAI_API_KEY=supply-test-xai
export GITHUB_REPOSITORY=tabula-center/tabular-center
export GROK_BIN="$ROOT/grok"
export MOCK_CLEAN="$ROOT/clean.json" MOCK_FINDING="$ROOT/finding.json" MOCK_SOLUTIONS="$ROOT/solutions.json"

jq -n '{structuredOutput:{verdict:"clean",summary:"Nothing in the packet is suspicious.",findings:[]},text:"clean"}' >"$MOCK_CLEAN"
jq -n '{structuredOutput:{verdict:"finding",summary:"The release does something the version does not suggest.",findings:["unexpected install hook in the kotlin release"]},text:"finding"}' >"$MOCK_FINDING"

cd "$repo"
if ! repo_err="$(git rev-parse --is-inside-work-tree 2>&1)"; then
    [ ! -e .git ] || fail "git refuses this checkout: ${repo_err}"
    git init -q -b main
    git config commit.gpgsign false
    git config user.email "test@example.com"
    git config user.name "test"
    git add -A
    git commit -q -m init
fi
before="$(git status --porcelain)"

awk '
    /^\[kotlin\]/ { inside = 1 }
    /^\[/ && $0 !~ /^\[kotlin\]/ { inside = 0 }
    { print }
    inside && /^reaches-users[[:space:]]*=/ { print "hold = \"9.9.9\"" }
' dependencies.toml >"$ROOT/new.toml"
cp dependencies.toml "$ROOT/old.toml"
git diff --no-index -- "$ROOT/old.toml" "$ROOT/new.toml" >"$ROOT/raw.diff" || true
awk '
    NR == 1 { print "diff --git a/dependencies.toml b/dependencies.toml"; next }
    /^index / { print; next }
    /^--- / { print "--- a/dependencies.toml"; next }
    /^\+\+\+ / { print "+++ b/dependencies.toml"; next }
    { print }
' "$ROOT/raw.diff" >"$ROOT/good.patch"
git apply --check "$ROOT/good.patch" || fail "generated patch does not apply"
jq -n --rawfile p "$ROOT/good.patch" '{structuredOutput:{solutions:[{title:"Hold Kotlin",summary:"Record a hold so the daily job leaves this version.",patch:$p}]},text:"solutions"}' >"$ROOT/solutions.json"

cat >"$ROOT/bad.patch" <<'EOF'
diff --git a/dependencies.toml b/dependencies.toml
--- a/dependencies.toml
+++ b/dependencies.toml
@@ -1,3 +1,4 @@
-not the first lines of dependencies.toml
+still not those lines
 # Every upstream version this repository pins, written once.
 #
EOF
if git apply --check "$ROOT/bad.patch" >/dev/null 2>&1; then
    fail "bad patch applied"
fi

reset_mock() {
    : >"$MOCK_DIR/gh-log"
    : >"$MOCK_DIR/curl-urls"
    rm -f "$MOCK_DIR/issue.md" "$MOCK_DIR/grok-calls" "$MOCK_DIR/gh-closed" "$MOCK_DIR"/prompt-*.md
    export MOCK_VERDICT=clean MOCK_DEP=kotlin MOCK_SHA256="$kotlin_sha" MOCK_VERSION="$kotlin_ver"
    export MOCK_SOLUTIONS="$ROOT/solutions.json"
    unset MOCK_OPEN_ISSUE MOCK_GROK_FAIL MOCK_FETCH_FAIL
}

run_dep() {
    local dep="$1"
    set +e
    bash "$repo/tools/upstream-supply.sh" --dep "$dep" >"$ROOT/out" 2>"$ROOT/err"
    run_status=$?
    set -e
}

unchanged() {
    [ "$before" = "$(git status --porcelain)" ] || fail "worktree changed: $(git status --porcelain)"
}

calls() {
    if [ -f "$MOCK_DIR/grok-calls" ]; then
        wc -l <"$MOCK_DIR/grok-calls" | tr -d ' '
    else
        echo 0
    fi
}

no_write() {
    if grep -E 'issue (create|edit|close|reopen)' "$MOCK_DIR/gh-log"; then
        fail "issue write during $1: $(cat "$MOCK_DIR/gh-log")"
    fi
}

diff -u \
    <(grep -E '^GROK_(VERSION|SHA256|URL)=' "$repo/tools/upstream-repair.sh") \
    <(grep -E '^GROK_(VERSION|SHA256|URL)=' "$repo/tools/upstream-supply.sh") \
    || fail "grok pin drifted from tools/upstream-repair.sh"

bash "$repo/tools/upstream-supply.sh" --list >"$ROOT/list.txt"
awk '
    /^\[[A-Za-z0-9_-]+\][[:space:]]*$/ {
        name = $0
        gsub(/^\[|\][[:space:]]*$/, "", name)
        print name
    }
' "$repo/dependencies.toml" >"$ROOT/toml.txt"
diff -u "$ROOT/toml.txt" "$ROOT/list.txt" || fail "--list drifted from dependencies.toml"
sed -n 's/.*dep: \[\(.*\)\]/\1/p' "$repo/.github/workflows/upstream-supply.yml" \
    | tr ',' '\n' | sed 's/^ *//;s/ *$//' >"$ROOT/matrix.txt"
diff -u "$ROOT/list.txt" "$ROOT/matrix.txt" || fail "workflow matrix drifted from --list"
grep -q 'continue-on-error: true' "$repo/.github/workflows/upstream-supply.yml" || fail "jobs are not allowed to fail"
grep -q 'fail-fast: false' "$repo/.github/workflows/upstream-supply.yml" || fail "matrix fail-fast is on"

set +e
bash "$repo/tools/upstream-supply.sh" >"$ROOT/none-out" 2>"$ROOT/none-err"
none_status=$?
bash "$repo/tools/upstream-supply.sh" --dep >"$ROOT/nodep-out" 2>"$ROOT/nodep-err"
nodep_status=$?
bash "$repo/tools/upstream-supply.sh" --dep missing >"$ROOT/bad-out" 2>"$ROOT/bad-err"
bad_status=$?
set -e
[ "$none_status" -eq 2 ] || fail "missing --dep exited $none_status"
[ "$nodep_status" -eq 2 ] || fail "--dep without a name exited $nodep_status"
[ "$bad_status" -eq 2 ] || fail "unknown dep exited $bad_status"
grep -q "unknown dependency: missing" "$ROOT/bad-err" || fail "unknown dep stderr: $(cat "$ROOT/bad-err")"

reset_mock
export MOCK_FETCH_FAIL=1
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "unreadable dep exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
grep -q "could not read kotlin" "$ROOT/err" || fail "unreadable stderr: $(cat "$ROOT/err")"
[ "$(calls)" -eq 0 ] || fail "unreadable dep called grok"
[ ! -f "$MOCK_DIR/issue.md" ] || fail "unreadable dep filed an issue"
unchanged

reset_mock
run_dep kotlin
[ "$run_status" -eq 0 ] || fail "clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
[ "$(calls)" -eq 1 ] || fail "clean grok calls: $(calls)"
grep -q '^Review this dependency' "$MOCK_DIR/prompt-1.md" || fail "review prompt"
grep -q 'dependency: kotlin' "$MOCK_DIR/prompt-1.md" || fail "packet missing from the prompt"
no_write clean
[ ! -f "$MOCK_DIR/issue.md" ] || fail "clean filed an issue"
unchanged

reset_mock
export MOCK_OPEN_ISSUE=1
run_dep kotlin
[ "$run_status" -eq 0 ] || fail "clean close exited $run_status: $(cat "$ROOT/err")"
[ "$(calls)" -eq 1 ] || fail "clean close called grok $(calls) times"
grep -q 'issue close' "$MOCK_DIR/gh-log" || fail "open issue was not closed: $(cat "$MOCK_DIR/gh-log")"
grep -q 'issue create' "$MOCK_DIR/gh-log" && fail "clean close created an issue"
unchanged

reset_mock
export MOCK_VERDICT=finding
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "finding exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
[ "$(calls)" -eq 2 ] || fail "finding grok calls: $(calls)"
grep -q '^Propose solutions' "$MOCK_DIR/prompt-2.md" || fail "solutions prompt"
[ -f "$MOCK_DIR/issue.md" ] || fail "finding filed no issue"
grep -q "Supply chain review of \`kotlin\`" "$MOCK_DIR/issue.md" || fail "issue body"
grep -q "unexpected install hook" "$MOCK_DIR/issue.md" || fail "finding missing from the issue"
awk -v root="$ROOT" '
    index($0, "git apply <<") { n++; out = root "/got-" n ".patch"; next }
    index($0, "END_SUPPLY_PATCH_") == 1 { out = ""; next }
    out != "" { print >> out }
    END { print n + 0 }
' "$MOCK_DIR/issue.md" >"$ROOT/patch-count"
[ "$(cat "$ROOT/patch-count")" -eq 1 ] || fail "patch count $(cat "$ROOT/patch-count")"
git apply --check "$ROOT/got-1.patch" || fail "issue patch does not apply"
grep -q "applies with git apply --check" "$MOCK_DIR/issue.md" || fail "issue did not mark the patch"
unchanged

reset_mock
export MOCK_VERDICT=finding
jq -n --rawfile p "$ROOT/bad.patch" '{structuredOutput:{solutions:[{title:"Broken hold",summary:"This diff does not match the tree.",patch:$p}]},text:"solutions"}' >"$ROOT/bad-solutions.json"
export MOCK_SOLUTIONS="$ROOT/bad-solutions.json"
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "bad patch exited $run_status: $(cat "$ROOT/err")"
[ -f "$MOCK_DIR/issue.md" ] || fail "bad patch was not filed"
grep -q "does not apply with git apply --check" "$MOCK_DIR/issue.md" || fail "bad patch was not marked"
grep -q "not the first lines" "$MOCK_DIR/issue.md" || fail "bad patch diff missing"
unchanged

reset_mock
export MOCK_VERDICT=finding
jq -n '{structuredOutput:{solutions:[]},text:"none"}' >"$ROOT/empty-solutions.json"
export MOCK_SOLUTIONS="$ROOT/empty-solutions.json"
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "empty solutions exited $run_status: $(cat "$ROOT/err")"
grep -q "returned no patch" "$MOCK_DIR/issue.md" || fail "empty solutions body: $(cat "$MOCK_DIR/issue.md")"
if grep -q 'git apply <<' "$MOCK_DIR/issue.md"; then
    fail "empty solutions included a patch"
fi
unchanged

reset_mock
export MOCK_GROK_FAIL=1
run_dep kotlin
[ "$run_status" -ne 0 ] || fail "grok failure exited 0"
[ "$(calls)" -eq 1 ] || fail "grok failure calls: $(calls)"
[ ! -f "$MOCK_DIR/issue.md" ] || fail "grok failure filed an issue"
no_write "grok failure"
unchanged

reset_mock
export MOCK_SHA256=0000000000000000000000000000000000000000000000000000000000000000
export MOCK_VERDICT=clean
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "mismatch exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
[ "$(calls)" -eq 2 ] || fail "mismatch grok calls: $(calls)"
grep -q "integrity is mismatch" "$MOCK_DIR/issue.md" || fail "mismatch was not upgraded"
unchanged

reset_mock
run_dep iced
[ "$run_status" -eq 0 ] || fail "iced clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
[ "$(calls)" -eq 1 ] || fail "iced grok calls: $(calls)"
grep -q 'integrity: ok' "$MOCK_DIR/prompt-1.md" || fail "iced packet: $(cat "$MOCK_DIR/prompt-1.md")"
no_write iced
unchanged

reset_mock
run_dep swift-syntax
[ "$run_status" -eq 0 ] || fail "swift-syntax clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
grep -q 'integrity: ok' "$MOCK_DIR/prompt-1.md" || fail "swift-syntax packet: $(cat "$MOCK_DIR/prompt-1.md")"
grep -q "pin-commit: ${peel}" "$MOCK_DIR/prompt-1.md" || fail "swift-syntax commit: $(grep pin-commit "$MOCK_DIR/prompt-1.md")"
no_write swift-syntax
unchanged

reset_mock
run_dep jvm
[ "$run_status" -eq 0 ] || fail "jvm clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
grep -q 'integrity: unchecked' "$MOCK_DIR/prompt-1.md" || fail "jvm packet: $(grep integrity "$MOCK_DIR/prompt-1.md")"
grep -q 'newest: 25' "$MOCK_DIR/prompt-1.md" || fail "jvm newest: $(grep newest: "$MOCK_DIR/prompt-1.md")"
no_write jvm
unchanged

reset_mock
run_dep rust
[ "$run_status" -eq 0 ] || fail "rust clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
grep -q "pin-tag: ${rust_tag}" "$MOCK_DIR/prompt-1.md" || fail "rust tag: $(grep pin-tag "$MOCK_DIR/prompt-1.md")"
grep -q 'compare: pin and newest are the same tag' "$MOCK_DIR/prompt-1.md" || fail "rust compare: $(grep compare "$MOCK_DIR/prompt-1.md")"
no_write rust
unchanged

lock_sha() {
    jq -r --arg p "$1" 'first(.artifacts[] | select(.path == $p) | .sha256) // empty' "$repo/tabular-center-kotlin/nix/gradle-lock.json"
}

toml_ver() {
    awk -v d="$1" '
        /^\[/ { inside = ($0 == "[" d "]"); next }
        inside && /^version[[:space:]]*=/ {
            v = $0
            sub(/^[^=]*=[[:space:]]*"/, "", v)
            sub(/".*$/, "", v)
            print v
            exit
        }
    ' "$repo/dependencies.toml"
}

ksp_ver="$(toml_ver ksp)"
compose_ver="$(toml_ver compose)"
ksp_sha="$(lock_sha "com/google/devtools/ksp/symbol-processing-api/${ksp_ver}/symbol-processing-api-${ksp_ver}.jar")"
compose_sha="$(lock_sha "org/jetbrains/compose/compose-gradle-plugin/${compose_ver}/compose-gradle-plugin-${compose_ver}.jar")"
[ -n "$ksp_sha" ] || fail "ksp jar is not in the lock"
[ -n "$compose_sha" ] || fail "compose jar is not in the lock"

for extra in ksp compose swift-tools swift-tools-examples rust-gui; do
    reset_mock
    case "$extra" in
        ksp) export MOCK_VERSION="$ksp_ver" MOCK_SHA256="$ksp_sha" ;;
        compose) export MOCK_VERSION="$compose_ver" MOCK_SHA256="$compose_sha" ;;
    esac
    run_dep "$extra"
    [ "$run_status" -eq 0 ] || fail "$extra clean exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
    [ "$(calls)" -eq 1 ] || fail "$extra grok calls: $(calls)"
    grep -q 'integrity: ok\|integrity: unchecked' "$MOCK_DIR/prompt-1.md" || fail "$extra packet: $(grep integrity "$MOCK_DIR/prompt-1.md")"
    no_write "$extra"
    unchanged
done

reset_mock
export MOCK_PEEL=0000000000000000000000000000000000000000
export MOCK_VERDICT=clean
run_dep swift-syntax
[ "$run_status" -eq 1 ] || fail "tag move exited $run_status: $(cat "$ROOT/err" "$ROOT/out")"
[ "$(calls)" -eq 2 ] || fail "tag move grok calls: $(calls)"
grep -q "integrity is tag-moved" "$MOCK_DIR/issue.md" || fail "tag move was not upgraded"
unchanged

reset_mock
export MOCK_VERDICT=finding
cat >"$ROOT/workflow.patch" <<'EOF'
diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
--- a/.github/workflows/ci.yml
+++ b/.github/workflows/ci.yml
@@ -1,3 +1,4 @@
+held
 name: ci
 on:
EOF
jq -n --rawfile p "$ROOT/workflow.patch" '{structuredOutput:{solutions:[{title:"Edit the workflow",summary:"This patch touches a workflow file.",patch:$p}]},text:"solutions"}' >"$ROOT/workflow-solutions.json"
export MOCK_SOLUTIONS="$ROOT/workflow-solutions.json"
run_dep kotlin
[ "$run_status" -eq 1 ] || fail "workflow patch exited $run_status: $(cat "$ROOT/err")"
grep -q "refused: it edits .github/workflows/" "$MOCK_DIR/issue.md" || fail "workflow patch was not refused: $(cat "$MOCK_DIR/issue.md")"
unchanged

echo ok
