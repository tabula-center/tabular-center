#!/usr/bin/env bash
# The repair graph, without Grok or GitHub. A local bare repository stands in
# for the push remote, and stand-in grok and gh stand in for the agents and
# the check-runs API. Covers a clean tree, an approved repair whose frozen
# paths are restored, a green branch left unpushed, a moved pin force-push,
# a person's commit left alone, a review that sends the coder back, a red
# check that later goes green, attempts running out, checks that never start,
# and a token refused before commit. A coder that stops at its turn limit is
# resumed once and the edit from both calls is kept. An update that changes
# .github/workflows/ against main is refused before the agents. A branch that
# is only behind workflow files already on main is repaired. The token is not
# given Workflows write.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
SCRIPT_SRC="${SCRIPT_SRC:-$repo/tools/upstream-repair.sh}"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
MOCK="$ROOT/mock"
mkdir -p "$MOCK"
export MOCK
: >"$MOCK/calls"
bash_bin="$(command -v bash)"

cat >"$MOCK/grok" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
prompt=""
continued=0
while [ $# -gt 0 ]; do
    case "$1" in
        --prompt-file) prompt="$2"; shift 2 ;;
        --continue) continued=1; shift ;;
        *) shift ;;
    esac
done
if grep -q "You are the reviewer" "$prompt"; then
    echo reviewer >>"$MOCK/calls"
    verdict=approve
    summary="The diff matches the update and stays compatible with spec/."
    if [ "${MOCK_REVIEW:-approve}" = changes ] && ! grep -q '^ok$' src.txt; then
        verdict=changes
        summary="add ok to src.txt"
    fi
    jq -n --arg v "$verdict" --arg s "$summary" \
        '{text:$s, stopReason:"end_turn", structuredOutput:{verdict:$v, summary:$s}}'
else
    echo coder >>"$MOCK/calls"
    if [ "${MOCK_MAX_TURNS:-}" = 1 ] && [ "$continued" -eq 0 ]; then
        echo partial >>src.txt
        echo "Error: max turns reached" >&2
        jq -n '{text:"stopped early", stopReason:"cancelled", sessionId:"test-session"}'
        exit 1
    fi
    if grep -q "add ok" "$prompt"; then
        echo ok >>src.txt
    elif [ "${MOCK_SECRET:-}" = 1 ]; then
        echo "xai-abcdefghijklmnopqrstuvwxyz" >>src.txt
    else
        echo "fixed-$(wc -l <"$MOCK/calls" | tr -d ' ')" >>src.txt
    fi
    if [ "${MOCK_TOUCH_DEPS:-}" = 1 ]; then
        echo "coder-touched" >>dependencies.toml
    fi
    jq -n '{text:"edited", stopReason:"end_turn", structuredOutput:null}'
fi
EOF

cat >"$MOCK/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="$1"
shift
case "$cmd" in
    api)
        url=""
        for arg in "$@"; do
            case "$arg" in
                repos/*|http*) url="$arg" ;;
            esac
        done
        if printf '%s' "$url" | grep -q 'contents/.github/workflows'; then
            if [ "${MOCK_WORKFLOW_GRANT:-allow}" = deny ]; then
                echo '{"message":"Resource not accessible by personal access token"}' >&2
                exit 1
            fi
            echo '{"message":".github/workflows/ci.yml is at abcdef but expected 0000000000000000000000000000000000000000"}' >&2
            exit 1
        fi
        sha="$(printf '%s' "$url" | sed -n 's#.*commits/\([0-9a-f]*\)/check-runs.*#\1#p')"
        printf '%s\n' "$sha" >>"$MOCK/shas"
        mode="${MOCK_CI:-green}"
        result=success
        case "$mode" in
            missing)
                echo '{"total_count":0,"check_runs":[]}'
                exit 0
                ;;
            red) result=failure ;;
            red-then-green)
                first="$(head -1 "$MOCK/shas")"
                if [ "$sha" = "$first" ]; then result=failure; fi
                ;;
        esac
        jq -n --arg c "$result" '{total_count:2, check_runs:[
            {name:"check", status:"completed", conclusion:$c, started_at:"2026-01-01T00:00:00Z", html_url:"https://example.test/check"},
            {name:"check-darwin", status:"completed", conclusion:"success", started_at:"2026-01-01T00:00:01Z", html_url:"https://example.test/darwin"}
        ]}'
        ;;
    pr)
        sub="$1"
        shift
        case "$sub" in
            view)
                if [ ! -f "$MOCK/pr-state" ]; then
                    echo "no pull request" >&2
                    exit 1
                fi
                jq -n --arg s "$(cat "$MOCK/pr-state")" '{state:$s}'
                ;;
            create|edit)
                echo OPEN >"$MOCK/pr-state"
                while [ $# -gt 0 ]; do
                    case "$1" in
                        --body-file) cp "$2" "$MOCK/body"; shift 2 ;;
                        *) shift ;;
                    esac
                done
                ;;
            *) echo "mock gh pr $sub" >&2; exit 1 ;;
        esac
        ;;
    run)
        sub="$1"
        shift
        case "$sub" in
            list) echo '[{"databaseId":7}]' ;;
            view) echo "FAIL check expected diagnostic was reworded" ;;
            *) echo "mock gh run $sub" >&2; exit 1 ;;
        esac
        ;;
    *) echo "mock gh $cmd" >&2; exit 1 ;;
esac
EOF

for mock in "$MOCK/grok" "$MOCK/gh"; do
    body="$(mktemp)"
    tail -n +2 "$mock" >"$body"
    {
        printf '#!%s\n' "$bash_bin"
        cat "$body"
    } >"$mock"
    rm -f "$body"
    chmod +x "$mock"
done

fail() { echo "FAIL: $*" >&2; exit 1; }

new_repo() {
    local name="$1"
    local base="$ROOT/$name"
    rm -rf "$base"
    mkdir -p "$base/work/.github/workflows" "$base/work/tools"
    git init -q -b main "$base/work"
    git -C "$base/work" config user.name "Test"
    git -C "$base/work" config user.email "test@example.com"
    git -C "$base/work" config commit.gpgsign false
    cat >"$base/work/.github/workflows/ci.yml" <<'YAML'
name: ci
on:
  pull_request:
jobs:
  check:
    runs-on: ubuntu-latest
  check-darwin:
    runs-on: macos-26
YAML
    printf 'version = "1"\n' >"$base/work/dependencies.toml"
    printf 'base\n' >"$base/work/src.txt"
    cp "$SCRIPT_SRC" "$base/work/tools/upstream-repair.sh"
    chmod +x "$base/work/tools/upstream-repair.sh"
    git -C "$base/work" add -A
    git -C "$base/work" commit -q -m init
    git init -q --bare -b main "$base/bare"
    git -C "$base/work" remote add origin "$base/bare"
    git -C "$base/work" push -q -u origin main
    printf '%s\n' "$base/work"
}

run_repair() {
    local work="$1"
    shift
    (
        cd "$work"
        export PATH="$MOCK:$PATH"
        export GH_TOKEN=test XAI_API_KEY=test
        export GITHUB_REPOSITORY=tabula-center/tabular-center
        export GROK_BIN="$MOCK/grok"
        export UPSTREAM_REMOTE="$work/../bare"
        export UPSTREAM_CI_POLL=0
        export UPSTREAM_CI_GRACE="${UPSTREAM_CI_GRACE:-0}"
        export UPSTREAM_CI_WAIT="${UPSTREAM_CI_WAIT:-30}"
        export UPSTREAM_REPAIR_ATTEMPTS="${UPSTREAM_REPAIR_ATTEMPTS:-3}"
        export UPSTREAM_REVIEW_ROUNDS="${UPSTREAM_REVIEW_ROUNDS:-2}"
        ./tools/upstream-repair.sh --group kotlin --report "$ROOT/report.md" "$@"
    )
}

cat >"$ROOT/report.md" <<'EOF'
Upstream versions, group `kotlin`.

| dependency | current | upstream | reaches users | |
|---|---|---|---|---|
| kotlin | 1 | 2 | yes | the published jars are compiled with it |
EOF

echo "== nothing newer =="
work="$(new_repo clean)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
if out="$(run_repair "$work" 2>&1)"; then
    printf '%s\n' "$out" | grep -q "nothing newer" || fail "clean run did not say nothing newer"
else
    fail "clean run exited $?"
fi
[ ! -s "$MOCK/calls" ] || fail "clean run called grok"

echo "== approve, freeze, green =="
work="$(new_repo green)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state" "$MOCK/body"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_REVIEW=approve MOCK_TOUCH_DEPS=1 MOCK_SECRET=
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/green.out"
grep -q '^pushed ' "$ROOT/green.out" || fail "green run did not push"
grep -q "repair: upstream/kotlin is green" "$ROOT/green.out" || fail "green run did not finish"
[ "$(grep -c coder "$MOCK/calls")" -eq 1 ] || fail "expected one coder, got $(cat "$MOCK/calls")"
[ "$(grep -c reviewer "$MOCK/calls")" -eq 1 ] || fail "expected one reviewer"
git -C "$work" show HEAD:dependencies.toml | grep -q "coder-touched" && fail "freeze did not restore dependencies.toml"
git -C "$work" show HEAD:dependencies.toml | grep -q 'version = "2"' || fail "mechanical version was lost"
git -C "$work" show HEAD:src.txt | grep -q '^fixed-' || fail "coder edit was not committed"
[ "$(git -C "$work" log -1 --format=%ae)" = "upstream@tabula.center" ] || fail "repair commit author"
grep -q "Reviewer: approve" "$MOCK/body" || fail "pull request body has no review"
tip1="$(git -C "$work" rev-parse HEAD)"

echo "== already green, no second grok =="
calls_before="$(wc -l <"$MOCK/calls" | tr -d ' ')"
git -C "$work" checkout -q main
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/again.out"
grep -q "already holds this update" "$ROOT/again.out" || fail "second run did not leave a green branch: $(cat "$ROOT/again.out")"
calls_after="$(wc -l <"$MOCK/calls" | tr -d ' ')"
[ "$calls_before" = "$calls_after" ] || fail "second run called grok"
[ "$(git -C "$work/../bare" rev-parse refs/heads/upstream/kotlin)" = "$tip1" ] || fail "second run moved the branch"

echo "== moved pins force-push =="
old="$(git -C "$work/../bare" rev-parse refs/heads/upstream/kotlin)"
git -C "$work" checkout -q main
printf 'version = "3"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/moved.out"
new="$(git -C "$work/../bare" rev-parse refs/heads/upstream/kotlin)"
if git -C "$work" merge-base --is-ancestor "$old" "$new"; then
    fail "moved update kept the old history"
fi
git -C "$work" show "$new":dependencies.toml | grep -q 'version = "3"' || fail "moved update did not take version 3"
git -C "$work" show "$new":dependencies.toml | grep -q "coder-touched" && fail "moved update kept a restored line"
grep -q "mode moved" "$ROOT/moved.out" || fail "mode was not moved: $(cat "$ROOT/moved.out")"

echo "== a person's commit is left alone =="
git -C "$work" checkout -q upstream/kotlin
git -C "$work" pull -q origin upstream/kotlin
echo human >>"$work/src.txt"
git -C "$work" add src.txt
env -u GIT_AUTHOR_NAME -u GIT_AUTHOR_EMAIL -u GIT_COMMITTER_NAME -u GIT_COMMITTER_EMAIL \
    git -C "$work" -c user.email=human@example.com -c user.name='A Person' commit -q -m human
git -C "$work" push -q origin HEAD:upstream/kotlin
human_tip="$(git -C "$work" rev-parse HEAD)"
git -C "$work" checkout -q main
printf 'version = "3"\n' >"$work/dependencies.toml"
calls_before="$(wc -l <"$MOCK/calls" | tr -d ' ')"
run_repair "$work" >"$ROOT/human.out"
grep -q "a person is finishing it" "$ROOT/human.out" || fail "human branch was not left alone: $(cat "$ROOT/human.out")"
[ "$(wc -l <"$MOCK/calls" | tr -d ' ')" = "$calls_before" ] || fail "human branch called grok"
[ "$(git -C "$work/../bare" rev-parse refs/heads/upstream/kotlin)" = "$human_tip" ] || fail "human branch was pushed over"

echo "== reviewer sends the coder back =="
work="$(new_repo review)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_REVIEW=changes MOCK_TOUCH_DEPS= MOCK_SECRET=
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/review.out"
[ "$(grep -c coder "$MOCK/calls")" -eq 2 ] || fail "review loop coder count: $(cat "$MOCK/calls")"
[ "$(grep -c reviewer "$MOCK/calls")" -eq 2 ] || fail "review loop reviewer count: $(cat "$MOCK/calls")"
git -C "$work" show HEAD:src.txt | grep -q '^ok$' || fail "coder did not apply the review"
grep -c '^pushed ' "$ROOT/review.out" | grep -q '^1$' || fail "review loop pushed more than once"

echo "== red check, then green =="
work="$(new_repo redden)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=red-then-green MOCK_REVIEW=approve
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/red.out"
grep -q "repair: upstream/kotlin is green" "$ROOT/red.out" || fail "red-then-green did not finish: $(cat "$ROOT/red.out")"
[ "$(grep -c '^pushed ' "$ROOT/red.out")" -eq 2 ] || fail "expected two pushes"
[ "$(grep -c coder "$MOCK/calls")" -eq 2 ] || fail "expected a second coder after the red check"

echo "== red until the attempts are spent =="
work="$(new_repo alwaysred)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=red UPSTREAM_REPAIR_ATTEMPTS=2
printf 'version = "2"\n' >"$work/dependencies.toml"
if run_repair "$work" >"$ROOT/spent.out" 2>"$ROOT/spent.err"; then
    fail "spent attempts should fail"
fi
grep -q "not green and approved after 2 attempts" "$ROOT/spent.err" || fail "spent message: $(cat "$ROOT/spent.err")"
[ "$(grep -c '^pushed ' "$ROOT/spent.out")" -eq 2 ] || fail "spent run push count"
[ -f "$MOCK/pr-state" ] && [ "$(cat "$MOCK/pr-state")" = OPEN ] || fail "pull request was not left open"

echo "== checks never start =="
work="$(new_repo missing)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=missing UPSTREAM_CI_GRACE=0 UPSTREAM_CI_WAIT=5 UPSTREAM_REPAIR_ATTEMPTS=3
printf 'version = "2"\n' >"$work/dependencies.toml"
if run_repair "$work" >"$ROOT/missing.out" 2>"$ROOT/missing.err"; then
    fail "missing checks should fail"
fi
grep -q "is missing" "$ROOT/missing.err" || fail "missing message: $(cat "$ROOT/missing.err")"
[ "$(grep -c coder "$MOCK/calls")" -eq 1 ] || fail "missing checks started another attempt: $(cat "$MOCK/calls")"

echo "== coder turn limit is resumed =="
work="$(new_repo turns)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_REVIEW=approve MOCK_TOUCH_DEPS= MOCK_SECRET= MOCK_MAX_TURNS=1
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/turns.out"
grep -q "stopped at the turn limit" "$ROOT/turns.out" || fail "turn limit was fatal: $(cat "$ROOT/turns.out")"
grep -q "repair: upstream/kotlin is green" "$ROOT/turns.out" || fail "turn limit did not finish: $(cat "$ROOT/turns.out")"
git -C "$work" show HEAD:src.txt | grep -q '^partial$' || fail "edit from the stopped coder was dropped"
git -C "$work" show HEAD:src.txt | grep -q '^fixed-' || fail "resume did not finish the edit"
[ "$(grep -c coder "$MOCK/calls")" -eq 2 ] || fail "coder was not resumed: $(cat "$MOCK/calls")"

echo "== workflow grant allows the repair =="
work="$(new_repo workflows-ok)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_REVIEW=approve MOCK_TOUCH_DEPS= MOCK_SECRET= MOCK_MAX_TURNS= MOCK_WORKFLOW_GRANT=allow
printf 'name: publish\n' >"$work/.github/workflows/publish.yml"
run_repair "$work" >"$ROOT/wf-ok.out"
grep -q "repair: upstream/kotlin is green" "$ROOT/wf-ok.out" || fail "workflow grant blocked a permitted push: $(cat "$ROOT/wf-ok.out")"
[ "$(grep -c coder "$MOCK/calls")" -eq 1 ] || fail "permitted workflow update skipped the coder: $(cat "$MOCK/calls")"

echo "== workflow files need the Workflows permission =="
work="$(new_repo workflows)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_REVIEW=approve MOCK_TOUCH_DEPS= MOCK_SECRET= MOCK_MAX_TURNS= MOCK_WORKFLOW_GRANT=deny
printf 'name: publish\n' >"$work/.github/workflows/publish.yml"
if run_repair "$work" >"$ROOT/wf.out" 2>"$ROOT/wf.err"; then
    fail "missing Workflows permission should fail"
fi
grep -q "cannot update .github/workflows" "$ROOT/wf.err" || fail "workflow message: $(cat "$ROOT/wf.err")"
[ ! -s "$MOCK/calls" ] || fail "missing Workflows permission called grok: $(cat "$MOCK/calls")"
if git -C "$work/../bare" rev-parse --verify --quiet refs/heads/upstream/kotlin >/dev/null; then
    fail "missing Workflows permission pushed a branch"
fi

echo "== a branch behind main is not a workflow edit =="
work="$(new_repo behind)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
git -C "$work" push -q origin HEAD:upstream/kotlin
sed -i 's/pull_request:/push:/' "$work/.github/workflows/ci.yml"
git -C "$work" add .github/workflows/ci.yml
git -C "$work" commit -q -m "workflow on main"
git -C "$work" push -q origin main
export MOCK_CI=green MOCK_REVIEW=approve MOCK_TOUCH_DEPS= MOCK_SECRET= MOCK_MAX_TURNS= MOCK_WORKFLOW_GRANT=deny
printf 'version = "2"\n' >"$work/dependencies.toml"
run_repair "$work" >"$ROOT/behind.out"
grep -q "mode moved" "$ROOT/behind.out" || fail "behind branch mode: $(cat "$ROOT/behind.out")"
grep -q "repair: upstream/kotlin is green" "$ROOT/behind.out" || fail "behind branch was treated as a workflow edit: $(cat "$ROOT/behind.out")"
git -C "$work" diff --quiet origin/main HEAD -- .github/workflows || fail "repair changed workflow files against main"

echo "== token in the diff is not pushed =="
work="$(new_repo secret)"
rm -f "$MOCK/calls" "$MOCK/shas" "$MOCK/pr-state"
: >"$MOCK/calls"
export MOCK_CI=green MOCK_SECRET=1 MOCK_TOUCH_DEPS= MOCK_MAX_TURNS= MOCK_WORKFLOW_GRANT=allow UPSTREAM_CI_GRACE=0
printf 'version = "2"\n' >"$work/dependencies.toml"
if run_repair "$work" >"$ROOT/secret.out" 2>"$ROOT/secret.err"; then
    fail "secret should fail"
fi
grep -q "refused to commit a token" "$ROOT/secret.err" || fail "secret message: $(cat "$ROOT/secret.err")"
if git -C "$work/../bare" rev-parse --verify --quiet refs/heads/upstream/kotlin >/dev/null; then
    fail "secret run pushed a branch"
fi

echo "ok"
