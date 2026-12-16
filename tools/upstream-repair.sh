#!/usr/bin/env bash
# After tools/upstream --update has edited the tree, take that group's branch
# to a pull request whose checks are green.
#
# One attempt of the graph: a Grok coder fixes what the update broke, a Grok
# reviewer accepts or rejects the tree against spec/, this job pushes
# upstream/<group> and opens or updates the pull request, then watches ci.yml
# until every job has finished. A check that is not green starts another
# attempt at the coder, and the rest of the graph with it. A review that does
# not approve starts the coder again before the push, up to
# UPSTREAM_REVIEW_ROUNDS times in the attempt (default 2).
# UPSTREAM_REPAIR_ATTEMPTS bounds the attempts (default 3). Nothing is merged.
# A coder that stops at its turn limit is resumed once. The edits it already
# made stay in the tree, and that stop does not end the job. When the update
# changes .github/workflows/, the job checks that UPSTREAM_TOKEN has the
# Workflows permission before the agents run. GitHub refuses that push
# without it.
#
# A branch with any commit since main by an author other than
# upstream@tabula.center is left alone. The next morning rebuilds the
# mechanical update from main; when that update is already on the branch and
# ci.yml is green, the branch is not pushed again. A commit the agents add is
# unsigned and authored by upstream@tabula.center, so the morning run can
# still tell a person's commit from its own.
#
#   tools/upstream-repair.sh --group G --report FILE
#
# Reads GH_TOKEN, GITHUB_REPOSITORY and XAI_API_KEY. GROK_MODEL (default
# grok-4.7) and GROK_EFFORT (default high) choose the model. GROK_BIN, when
# set, is the grok executable; otherwise the pinned linux-x86_64 binary is
# downloaded and checked. UPSTREAM_REMOTE, when set, is where the branch is
# pushed; otherwise the push uses GH_TOKEN. UPSTREAM_CI_WAIT (default 5400
# seconds) is how long one watch waits. A commit that still has no check runs
# after UPSTREAM_CI_GRACE seconds (default 180) is an error, not a failed
# check, and does not start another attempt.
#
# Run by .github/workflows/upstream.yml. Design: ARCHITECTURE.md 16,
# RELEASING.md "The upstream job".
set -euo pipefail

GROK_VERSION=1.0.112
GROK_SHA256=ede13c7b31361b31a1151747810c4df2d3e577d55de46464863ca03c4f8df521
GROK_URL="https://x.ai/cli/grok-${GROK_VERSION}-linux-x86_64.zst"
GROK_MODEL="${GROK_MODEL:-grok-4.7}"
GROK_EFFORT="${GROK_EFFORT:-high}"
MAX_ATTEMPTS="${UPSTREAM_REPAIR_ATTEMPTS:-3}"
MAX_REVIEW="${UPSTREAM_REVIEW_ROUNDS:-2}"
CI_WAIT="${UPSTREAM_CI_WAIT:-5400}"
CI_GRACE="${UPSTREAM_CI_GRACE:-180}"
CI_POLL="${UPSTREAM_CI_POLL:-20}"
bot_email=upstream@tabula.center
bot_name="tabular-center upstream"

frozen=(
    dependencies.toml
    tools/upstream
    tools/upstream-repair.sh
    tools/deps
    tools/verify
    nix/apps.nix
    ARCHITECTURE.md
    PLAN.md
    RELEASING.md
    README.md
    CONTRIBUTING.md
    spec/diagnostics.md
    spec/diagnostics-coverage.md
    spec/cells.md
    spec/happy-paths.md
    spec/matrix-files.md
    spec/tabular-center-fmt.md
)

usage() {
    echo "usage: tools/upstream-repair.sh --group kotlin|swift|rust-examples|nix-inputs|actions --report FILE" >&2
    exit 2
}

integer() {
    case "$2" in
        ''|*[!0-9]*) echo "upstream-repair: $1 must be a non-negative integer" >&2; exit 2 ;;
    esac
}

group=""
report=""
while [ $# -gt 0 ]; do
    case "$1" in
        --group) group="${2:-}"; shift 2 ;;
        --report) report="${2:-}"; shift 2 ;;
        *) usage ;;
    esac
done
case "$group" in
    kotlin|swift|rust-examples|nix-inputs|actions) ;;
    *) usage ;;
esac
[ -n "$report" ] && [ -f "$report" ] || usage
case "$report" in
    /*) ;;
    *) report="$(pwd)/$report" ;;
esac

integer UPSTREAM_REPAIR_ATTEMPTS "$MAX_ATTEMPTS"
integer UPSTREAM_REVIEW_ROUNDS "$MAX_REVIEW"
integer UPSTREAM_CI_WAIT "$CI_WAIT"
integer UPSTREAM_CI_GRACE "$CI_GRACE"
integer UPSTREAM_CI_POLL "$CI_POLL"
[ "$MAX_ATTEMPTS" -ge 1 ] && [ "$MAX_REVIEW" -ge 1 ] || {
    echo "upstream-repair: attempts and review rounds must be >= 1" >&2
    exit 2
}

if [ -z "${GH_TOKEN:-}" ]; then
    echo "::error::GH_TOKEN is empty: upstream-repair pushes with UPSTREAM_TOKEN (RELEASING.md, The upstream job)" >&2
    exit 1
fi
if [ -z "${XAI_API_KEY:-}" ]; then
    echo "::error::XAI_API_KEY is empty: add it as a secret of the upstream environment (RELEASING.md, The upstream job)" >&2
    exit 1
fi
if [ -z "${GITHUB_REPOSITORY:-}" ]; then
    echo "::error::GITHUB_REPOSITORY is empty" >&2
    exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/grok-home"

if [ -n "${UPSTREAM_REMOTE:-}" ]; then
    remote_url="$UPSTREAM_REMOTE"
else
    remote_url="https://x-access-token:${GH_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
fi

branch="upstream/${group}"
main_ref="origin/main"
ci_result=""
ci_log=""
ci_detail=""

checks_for() {
    case "$group" in
        kotlin)
            echo "nix run .#verify -- kotlin kotlin-compile-fail kotlin-conformance kotlin-codegen kotlin-ksp kotlin-ksp-compile-fail kotlin-examples kotlin-compose"
            ;;
        swift)
            echo "nix run .#verify -- swift swift-compile-fail swift-conformance swift-codegen swift-examples swift-macros"
            ;;
        rust-examples)
            echo "nix run .#verify -- rust-gui"
            ;;
        nix-inputs)
            echo "nix run .#verify"
            ;;
        actions)
            echo "nix run .#verify -- no-comments"
            ;;
    esac
}

ensure_grok() {
    if [ -n "${GROK_BIN:-}" ]; then
        if [ ! -x "$GROK_BIN" ]; then
            echo "::error::GROK_BIN is not executable: ${GROK_BIN}" >&2
            exit 1
        fi
        grok_bin="$GROK_BIN"
        return 0
    fi
    if [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != x86_64 ]; then
        echo "::error::pinned grok ${GROK_VERSION} is linux-x86_64; set GROK_BIN to a grok executable" >&2
        exit 1
    fi
    local archive="$scratch/grok.zst" bin="$scratch/grok" got
    echo "downloading grok ${GROK_VERSION}"
    curl -fsSL --retry 3 -o "$archive" "$GROK_URL"
    got="$(sha256sum "$archive" | awk '{print $1}')"
    if [ "$got" != "$GROK_SHA256" ]; then
        echo "::error::grok ${GROK_VERSION} sha256 is ${got}, wanted ${GROK_SHA256}" >&2
        exit 1
    fi
    zstd -q -d -c "$archive" >"$bin"
    chmod +x "$bin"
    if ! "$bin" --version >/dev/null 2>&1; then
        echo "::error::pinned grok binary did not run" >&2
        exit 1
    fi
    grok_bin="$bin"
}

ci_job_names() {
    if [ ! -f .github/workflows/ci.yml ]; then
        echo "::error::.github/workflows/ci.yml is missing; upstream-repair watches its jobs" >&2
        exit 1
    fi
    awk '
        /^jobs:/ { jobs = 1; next }
        jobs && /^[^ \t]/ { jobs = 0 }
        jobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
            name = $1
            sub(/:$/, "", name)
            print name
        }
    ' .github/workflows/ci.yml
}

people_on_branch() {
    git log --format=%ae "${main_ref}..origin/${branch}" | grep -vx "$bot_email" || true
}

ensure_grok

git config user.name "$bot_name"
git config user.email "$bot_email"
git config commit.gpgsign false
export GIT_AUTHOR_NAME="$bot_name"
export GIT_AUTHOR_EMAIL="$bot_email"
export GIT_COMMITTER_NAME="$bot_name"
export GIT_COMMITTER_EMAIL="$bot_email"
export GIT_TERMINAL_PROMPT=0

if ! git rev-parse --verify --quiet "$main_ref" >/dev/null; then
    echo "::error::${main_ref} is not in this checkout" >&2
    exit 1
fi

ci_jobs=""
while IFS= read -r name; do
    [ -n "$name" ] || continue
    ci_jobs="${ci_jobs} ${name}"
done < <(ci_job_names)
ci_jobs="${ci_jobs# }"
if [ -z "$ci_jobs" ]; then
    echo "::error::ci.yml has no jobs to watch" >&2
    exit 1
fi

cat >"$scratch/reviewer.schema" <<'EOF'
{"type":"object","additionalProperties":false,"required":["verdict","summary"],"properties":{"verdict":{"type":"string","enum":["approve","changes"]},"summary":{"type":"string"}}}
EOF

if [ -z "$(git status --porcelain)" ]; then
    echo "nothing newer for ${group}"
    exit 0
fi

have_remote=0
if git fetch -q "$remote_url" "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>/dev/null; then
    have_remote=1
fi

if [ "$have_remote" -eq 1 ]; then
    people="$(people_on_branch)"
    if [ -n "$people" ]; then
        echo "::notice::${branch} has commits from $(printf '%s\n' "$people" | sort -u | tr '\n' ' ')- a person is finishing it, so it is left alone; merge or close its pull request"
        exit 0
    fi
fi

git switch -q -C "$branch" "$main_ref"
git add -A
git commit -q -m "upstream: update ${group}" -m "$(cat "$report")"
mode=new
if [ "$have_remote" -eq 1 ]; then
    if git diff --quiet "origin/${branch}" HEAD; then
        mode=same
    else
        same_pins=1
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            if ! git diff --quiet "origin/${branch}" HEAD -- "$path"; then
                same_pins=0
                break
            fi
        done < <(git diff --name-only "$main_ref" HEAD)
        if [ "$same_pins" -eq 1 ]; then
            mode=same-pins
        else
            mode=moved
        fi
    fi
fi
echo "repair: ${group} mode ${mode}"

write_diff() {
    local full="$scratch/diff.full" dest="$scratch/diff.txt"
    {
        echo "Diff stat against ${main_ref}:"
        git diff --stat "$main_ref"
        echo
        echo "Diff against ${main_ref}, lockfiles omitted:"
    } >"$dest"
    git diff -U3 "$main_ref" -- . \
        ':(exclude,glob)**/flake.lock' \
        ':(exclude,glob)**/Cargo.lock' \
        ':(exclude,glob)**/gradle-lock.json' \
        ':(exclude,glob)**/Package.resolved' \
        ':(exclude,glob)**/swift-lock.json' >"$full"
    head -c 80000 "$full" >>"$dest"
    if [ "$(wc -c <"$full" | tr -d ' ')" -gt 80000 ]; then
        printf '\n\n[diff truncated; read the changed files]\n' >>"$dest"
    fi
}

write_coder_prompt() {
    local dest="$1"
    {
        echo "You are the coder for one upstream update of tabular-center, group ${group}."
        echo
        echo "The version bump is already applied. Fix what it broke. Do not retune the bump."
        echo
        echo "Run these checks, the ones this group can break:"
        echo
        echo "    $(checks_for)"
        echo
        cat <<'EOF'
CI on the pull request runs the whole of ci.yml, on Linux and on macOS. This
job watches that after you stop. The turn budget is short: run the group's
check once, as one command, and fix the first failure it reports. Do not
open flake.lock, Cargo.lock, gradle-lock.json, Package.resolved, or
swift-lock.json. They are omitted from the diff because a lockfile is not a
source change, and the report names every version that moved. Prefer the one
failing step over the whole suite. For the actions group, the pull request's
ci.yml is what runs the new pins; no-comments is only the local check.

Rules:
- spec/ prose is normative. Do not edit it. spec/conformance fixtures and
  //~ EXPECT lines may change only when an upstream reworded or reordered
  output the fixture asserts and the normative rule still holds.
  spec/diagnostics.md forbids normalising diagnostic text: update the
  expected text, not the rule.
- Do not edit the paths listed below. The job restores them if you do.
- Cleanness: no comments except a file's header and a type's own comment.
  tools/no-comments is that check.
- Do not commit, push, switch branches, change git config, or call gh.
  Do not print or write tokens.
- Do not revert the update to make a check pass. If a normative rule would
  have to break for the update to pass, stop editing and say so.
- If nothing is broken, leave the tree unchanged.

Do not edit:
EOF
        printf -- '- %s\n' "${frozen[@]}"
        echo
        echo "Report of the update:"
        echo
        cat "$report"
        echo
        echo "What to do this round:"
        echo
        cat "$scratch/feedback"
        echo
        cat "$scratch/diff.txt"
    } >"$dest"
}

write_reviewer_prompt() {
    local dest="$1"
    {
        cat <<'EOF'
You are the reviewer for one upstream update of tabular-center. Read spec/ and
the diff. verdict is approve only when this tree is fit to push: the change
does what the update says, it stays inside that update, and it is compatible
with spec/.

spec/ prose is the contract. An upstream rewording a fixture's expected
diagnostic is compatible when the rule in spec/diagnostics.md is unchanged.
A conformance fixture may move only to follow the spec, not to hide a break.
Reverting a version, or editing the frozen paths below, is not a fix. If the
update is acceptable only by editing a frozen path, verdict is changes and
summary says a person has to do that. Do not ask for a refactor the update
does not need. summary is the whole review: the spec pages you read, whether
the diff is compatible with them, and the concrete changes you still require.

Frozen paths:
EOF
        printf -- '- %s\n' "${frozen[@]}"
        echo
        echo "Group: ${group}"
        echo
        echo "Report of the update:"
        echo
        cat "$report"
        echo
        cat "$scratch/diff.txt"
    } >"$dest"
}

turn_limit() {
    local err="$1" i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -f "$err" ] && grep -q 'max turns reached' "$err"; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

show_agent_text() {
    local role="$1" stdout="$2"
    if [ -s "$stdout" ] && jq -e . >/dev/null <"$stdout" 2>/dev/null; then
        jq -r '.text // empty' "$stdout" >"$scratch/${role}.text" || true
    else
        echo '{}' >"$stdout"
        : >"$scratch/${role}.text"
    fi
    head -c 2000 "$scratch/${role}.text" || true
    echo
}

invoke_grok() {
    local prompt="$1" stdout="$2" stderr="$3"
    shift 3
    grok_code=0
    : >"$stderr"
    env -u GH_TOKEN -u GITHUB_TOKEN \
        GROK_HOME="$scratch/grok-home" \
        GROK_DISABLE_AUTOUPDATER=1 \
        XAI_API_KEY="$XAI_API_KEY" \
        "$grok_bin" \
        --prompt-file "$prompt" \
        --verbatim \
        --model "$GROK_MODEL" \
        --effort "$GROK_EFFORT" \
        --always-approve \
        --no-auto-update \
        --no-subagents \
        --disable-web-search \
        --max-turns "$turns" \
        --output-format json \
        --cwd "$root" \
        "$@" \
        >"$stdout" 2> >(tee "$stderr" >&2) && grok_code=0 || grok_code=$?
}

run_agent() {
    local role="$1" prompt="$2" stdout="$3" turns
    local stderr="$scratch/${role}.err"
    local -a extra=()
    case "$role" in
        coder) turns=40 ;;
        reviewer) turns=25 ;;
    esac
    if [ "$role" = reviewer ]; then
        extra+=(--tools read_file,grep,list_dir --json-schema "$(cat "$scratch/reviewer.schema")")
    else
        extra+=(
            --disallowed-tools Agent
            --deny 'Bash(git push*)'
            --deny 'Bash(git commit*)'
            --deny 'Bash(git config*)'
            --deny 'Bash(git reset*)'
            --deny 'Bash(git switch*)'
            --deny 'Bash(git checkout*)'
            --deny 'Bash(gh *)'
        )
    fi
    echo "== grok ${role} =="
    invoke_grok "$prompt" "$stdout" "$stderr" "${extra[@]}"
    if [ "$grok_code" -ne 0 ] && turn_limit "$stderr" && [ "$role" = coder ]; then
        echo "grok (coder) stopped at the turn limit; resuming once"
        show_agent_text coder "$stdout"
        cat >"$scratch/coder-continue.md" <<'EOF'
You stopped at the turn limit. Finish the fix from the tree as it is.
Do not re-read the repository. Do not open lockfiles. If you cannot name
a failing check, stop now and leave the tree unchanged from here.
EOF
        echo "== grok coder (resume) =="
        invoke_grok "$scratch/coder-continue.md" "$stdout" "$stderr" --continue "${extra[@]}"
        if [ "$grok_code" -ne 0 ]; then
            coder_limited=1
            if turn_limit "$stderr"; then
                echo "grok (coder) stopped at the turn limit again; keeping the tree"
            else
                echo "grok (coder) resume exited ${grok_code}; keeping the tree" >&2
            fi
            show_agent_text coder "$stdout"
            return 0
        fi
    elif [ "$grok_code" -ne 0 ] && turn_limit "$stderr"; then
        echo "grok (${role}) stopped at the turn limit; keeping the tree"
        show_agent_text "$role" "$stdout"
        return 0
    elif [ "$grok_code" -ne 0 ]; then
        echo "::error::grok (${role}) exited ${grok_code}" >&2
        return 1
    fi
    if ! jq -e . >/dev/null <"$stdout"; then
        echo "::error::grok (${role}) did not return JSON" >&2
        return 1
    fi
    show_agent_text "$role" "$stdout"
}

fold_coder_commits() {
    if [ "$(git branch --show-current)" != "$branch" ]; then
        echo "::error::coder left ${branch}; not keeping that" >&2
        exit 1
    fi
    if [ "$(git rev-parse HEAD)" != "$agent_base" ]; then
        git reset --soft "$agent_base"
    fi
}

freeze() {
    local path
    for path in "${frozen[@]}"; do
        git cat-file -e "HEAD:${path}" 2>/dev/null || continue
        if ! git diff --quiet HEAD -- "$path"; then
            echo "repair restored ${path}"
            git checkout -q HEAD -- "$path"
        fi
    done
}

stage_and_scan() {
    git add -A
    if git diff --cached --quiet; then
        return 0
    fi
    git diff --cached -U0 >"$scratch/staged"
    if grep -q -E '^\+.*(xai-[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|ghp_[A-Za-z0-9]{20,})' "$scratch/staged"; then
        echo "::error::repair refused to commit a token" >&2
        git reset -q
        exit 1
    fi
    return 1
}

commit_repair() {
    if [ -z "$(git status --porcelain)" ]; then
        return 0
    fi
    if stage_and_scan; then
        return 0
    fi
    git commit -q -m "upstream: repair ${group}"
}

observe_ci() {
    local sha="$1" page="$scratch/checks.json" start deadline grace now
    local name status conclusion url pending bad missing none_yet seen
    start="$(date +%s)"
    deadline="$((start + CI_WAIT))"
    grace="$((start + CI_GRACE))"
    ci_log=""
    ci_detail=""
    while :; do
        if ! gh api "repos/${GITHUB_REPOSITORY}/commits/${sha}/check-runs?per_page=100" >"$page"; then
            echo "::error::cannot read check runs for ${sha}" >&2
            exit 1
        fi
        jq -r --arg wanted "$ci_jobs" '
            ($wanted | split(" ")) as $want
            | [ .check_runs[]? | select(.name as $n | $want | index($n)) ]
            | group_by(.name)
            | map(sort_by(.started_at // "") | last)
            | .[]
            | [ .name, .status, (.conclusion // ""), (.html_url // "") ]
            | @tsv
        ' "$page" >"$scratch/checks.tsv"
        pending=0
        bad=0
        missing=0
        none_yet=0
        seen=" "
        ci_detail=""
        if [ ! -s "$scratch/checks.tsv" ]; then
            none_yet=1
        else
            while IFS=$'\t' read -r name status conclusion url; do
                [ -n "$name" ] || continue
                seen="${seen}${name} "
                if [ "$status" != completed ]; then
                    pending=1
                    continue
                fi
                case "$conclusion" in
                    success|neutral|skipped) ;;
                    *)
                        bad=1
                        ci_detail="${ci_detail}${name} ${conclusion} ${url}"$'\n'
                        ;;
                esac
            done <"$scratch/checks.tsv"
            for name in $ci_jobs; do
                case "$seen" in
                    *" ${name} "*) ;;
                    *) missing=1 ;;
                esac
            done
        fi
        now="$(date +%s)"
        if [ "$none_yet" -eq 0 ] && [ "$missing" -eq 0 ] && [ "$pending" -eq 0 ]; then
            if [ "$bad" -eq 1 ]; then
                ci_result=red
            else
                ci_result=green
            fi
            break
        fi
        if [ "$now" -ge "$deadline" ] || { [ "$none_yet" -eq 1 ] && [ "$now" -ge "$grace" ]; }; then
            if [ "$bad" -eq 1 ]; then
                ci_result=red
            elif [ "$none_yet" -eq 1 ]; then
                ci_result=missing
            else
                ci_result=timeout
            fi
            break
        fi
        sleep "$CI_POLL"
    done
    if [ "$ci_result" = red ]; then
        local run_id="" logf="$scratch/ci.log"
        if gh run list --commit "$sha" --workflow ci.yml --json databaseId >"$scratch/runs.json"; then
            run_id="$(jq -r '.[0].databaseId // empty' "$scratch/runs.json")"
        fi
        : >"$logf"
        if [ -n "$run_id" ]; then
            gh run view "$run_id" --log-failed >"$logf" 2>&1 || true
        fi
        {
            printf '%s' "$ci_detail"
            echo
            head -c 60000 "$logf" || true
        } >"$scratch/ci-feedback"
        ci_log="$(cat "$scratch/ci-feedback")"
    fi
    echo "watch: ${sha} ${ci_result}"
}

write_body() {
    local verdict="$1" note="$2" attempt="$3"
    {
        cat "$report"
        echo
        echo "## Repair"
        echo
        if [ "$attempt" -eq 0 ]; then
            echo "The repair graph did not run."
        else
            echo "Attempt ${attempt} of ${MAX_ATTEMPTS}. Reviewer: ${verdict}."
        fi
        echo
        printf '%s\n' "$note"
    } >"$scratch/body.md"
}

update_pr() {
    local state=""
    if gh pr view "$branch" --json state >"$scratch/pr.json" 2>/dev/null; then
        state="$(jq -r '.state // empty' "$scratch/pr.json")"
    fi
    if [ "$state" = OPEN ]; then
        gh pr edit "$branch" --body-file "$scratch/body.md"
    else
        gh pr create --base main --head "$branch" \
            --title "upstream: update ${group}" --body-file "$scratch/body.md"
    fi
}

workflow_grant_error() {
    echo "::error::UPSTREAM_TOKEN cannot update .github/workflows. Set the token's repository permission Workflows to read and write, then approve that change for the organization (RELEASING.md, The upstream job)." >&2
    exit 1
}

git_push() {
    if git push -q "$@" >"$scratch/push.out" 2>"$scratch/push.err"; then
        return 0
    fi
    cat "$scratch/push.err" >&2
    if grep -q -E 'without `workflow` scope|without `workflows` permission' "$scratch/push.err"; then
        workflow_grant_error
    fi
    exit 1
}

push_branch() {
    local people
    if git fetch -q "$remote_url" "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>/dev/null; then
        people="$(people_on_branch)"
        if [ -n "$people" ]; then
            echo "::error::${branch} gained a commit from someone else during repair; not pushing" >&2
            exit 1
        fi
        if git merge-base --is-ancestor "origin/${branch}" HEAD; then
            git_push "$remote_url" "HEAD:refs/heads/${branch}"
        else
            git_push --force "$remote_url" "HEAD:refs/heads/${branch}"
        fi
    else
        git_push "$remote_url" "HEAD:refs/heads/${branch}"
    fi
    git fetch -q "$remote_url" "+refs/heads/${branch}:refs/remotes/origin/${branch}"
    echo "pushed ${branch} $(git rev-parse --short HEAD)"
}

assert_workflow_grant() {
    local base code=0
    if git rev-parse --verify --quiet "origin/${branch}" >/dev/null; then
        base="origin/${branch}"
    else
        base="$main_ref"
    fi
    if ! git diff --name-only "$base" HEAD -- .github/workflows | grep -q .; then
        return 0
    fi
    gh api --method PUT "repos/${GITHUB_REPOSITORY}/contents/.github/workflows/ci.yml" \
        -f message="workflow grant probe" \
        -f content="Cg==" \
        -f sha="0000000000000000000000000000000000000000" \
        >"$scratch/grant.out" 2>"$scratch/grant.err" || code=$?
    cat "$scratch/grant.out" "$scratch/grant.err" >"$scratch/grant.all"
    if [ "$code" -eq 0 ]; then
        echo "::error::workflow grant probe wrote .github/workflows/ci.yml; refusing to continue" >&2
        exit 1
    fi
    if grep -q -E 'but expected|does not match' "$scratch/grant.all"; then
        return 0
    fi
    if grep -q -E 'workflow|Resource not accessible|HTTP 403' "$scratch/grant.all"; then
        workflow_grant_error
    fi
    echo "workflow grant probe was inconclusive; the push will decide"
}

review_tree() {
    local snapshot
    write_diff
    snapshot="$(git status --porcelain)"
    write_reviewer_prompt "$scratch/reviewer.md"
    run_agent reviewer "$scratch/reviewer.md" "$scratch/reviewer.json" || exit 1
    if [ "$(git status --porcelain)" != "$snapshot" ]; then
        echo "::error::reviewer modified the tree" >&2
        exit 1
    fi
}

last_result=""
if [ "$mode" = same ] || [ "$mode" = same-pins ]; then
    observe_ci "$(git rev-parse "origin/${branch}")"
    last_result="$ci_result"
    if [ "$ci_result" = green ]; then
        write_body "approve" "The branch already holds this update and ci.yml is green." 0
        update_pr
        echo "${branch} already holds this update and its checks are green"
        exit 0
    fi
    if [ "$ci_result" = timeout ]; then
        echo "::error::ci.yml is still running on ${branch}; leaving it until this watch can finish" >&2
        exit 1
    fi
    git switch -q -C "$branch" "origin/${branch}"
fi

assert_workflow_grant

{
    echo "The mechanical update is on this branch."
    if [ -n "$ci_log" ]; then
        echo
        echo "ci.yml is not green on the current commit:"
        echo
        printf '%s\n' "$ci_log"
    else
        echo
        echo "No check has failed yet. Run the group's check once. If it passes and the diff needs no source change, leave the tree unchanged. Do not open lockfiles."
    fi
} >"$scratch/feedback"

attempt=1
last_pushed=""
verdict=""
summary=""
coder_limited=0
while [ "$attempt" -le "$MAX_ATTEMPTS" ]; do
    coder_limited=0
    echo "== attempt ${attempt}: coder, reviewer, push, watch =="
    round=1
    verdict=""
    summary=""
    while [ "$round" -le "$MAX_REVIEW" ]; do
        echo "== attempt ${attempt}: coder (review round ${round}) =="
        agent_base="$(git rev-parse HEAD)"
        write_diff
        write_coder_prompt "$scratch/coder.md"
        run_agent coder "$scratch/coder.md" "$scratch/coder.json" || exit 1
        fold_coder_commits
        freeze
        git add -A
        echo "== attempt ${attempt}: reviewer (round ${round}) =="
        review_tree
        verdict="$(jq -r '.structuredOutput.verdict // empty' "$scratch/reviewer.json")"
        summary="$(jq -r '.structuredOutput.summary // empty' "$scratch/reviewer.json")"
        if [ "$verdict" != approve ] && [ "$verdict" != changes ]; then
            echo "reviewer returned no verdict; asking once more"
            snapshot="$(git status --porcelain)"
            write_reviewer_prompt "$scratch/reviewer.md"
            run_agent reviewer "$scratch/reviewer.md" "$scratch/reviewer.json" || exit 1
            if [ "$(git status --porcelain)" != "$snapshot" ]; then
                echo "::error::reviewer modified the tree" >&2
                exit 1
            fi
            verdict="$(jq -r '.structuredOutput.verdict // empty' "$scratch/reviewer.json")"
            summary="$(jq -r '.structuredOutput.summary // empty' "$scratch/reviewer.json")"
        fi
        if [ "$verdict" != approve ] && [ "$verdict" != changes ]; then
            verdict=changes
            summary="$(jq -r '.text // "reviewer returned no verdict"' "$scratch/reviewer.json")"
        fi
        if [ "$verdict" = changes ] && [ "${#summary}" -lt 10 ]; then
            summary="${summary} The reviewer rejected the tree without saying why. Read spec/ and the diff, and fix the incompatibility."
        fi
        echo "reviewer: ${verdict}"
        if [ "$verdict" = approve ]; then
            break
        fi
        if [ "$round" -eq "$MAX_REVIEW" ]; then
            break
        fi
        {
            echo "The reviewer rejected this tree. Fix that, and only that:"
            echo
            printf '%s\n' "$summary"
            if [ "$coder_limited" -eq 1 ]; then
                echo
                echo "The coder stopped at its turn limit. Continue from this tree. Do not re-read the repository or open lockfiles."
            fi
        } >"$scratch/feedback"
        round="$((round + 1))"
    done

    commit_repair
    head_sha="$(git rev-parse HEAD)"
    if [ -n "$last_pushed" ] && [ "$head_sha" = "$last_pushed" ]; then
        echo "::error::coder made no change after a result that was not green and approved; stopping" >&2
        exit 1
    fi
    if git rev-parse --verify --quiet "origin/${branch}" >/dev/null \
        && [ "$head_sha" = "$(git rev-parse "origin/${branch}")" ] \
        && [ "$last_result" = red ]; then
        echo "::error::coder made no change and ci.yml is already red on this commit" >&2
        exit 1
    fi

    echo "== attempt ${attempt}: push =="
    push_branch
    last_pushed="$head_sha"
    write_body "$verdict" "$summary" "$attempt"
    update_pr

    echo "== attempt ${attempt}: watch ci.yml =="
    observe_ci "$head_sha"
    last_result="$ci_result"
    if [ "$ci_result" = green ] && [ "$verdict" = approve ]; then
        echo "repair: ${branch} is green"
        exit 0
    fi
    if [ "$ci_result" = missing ] || [ "$ci_result" = timeout ]; then
        echo "::error::ci.yml on ${head_sha} is ${ci_result}; not starting another attempt from an unfinished watch" >&2
        exit 1
    fi
    if [ "$attempt" -eq "$MAX_ATTEMPTS" ]; then
        break
    fi
    {
        if [ "$ci_result" = green ]; then
            echo "ci.yml is green. The reviewer did not approve. Fix the review, and do not weaken spec/."
        else
            echo "ci.yml is not green. Fix the failures. Do not weaken spec/ and do not revert the update."
        fi
        echo
        echo "Reviewer (${verdict}):"
        echo
        printf '%s\n' "$summary"
        if [ -n "$ci_log" ]; then
            echo
            echo "Checks:"
            echo
            printf '%s\n' "$ci_log"
        fi
        if [ "$coder_limited" -eq 1 ]; then
            echo
            echo "The coder stopped at its turn limit. Continue from this tree. Do not re-read the repository or open lockfiles."
        fi
    } >"$scratch/feedback"
    attempt="$((attempt + 1))"
done

echo "::error::${branch} is not green and approved after ${MAX_ATTEMPTS} attempts; the pull request is open and the branch is still the job's until a person commits to it" >&2
exit 1
