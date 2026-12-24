#!/usr/bin/env bash
# Review one dependencies.toml entry for supply-chain signals.
#
#   tools/upstream-supply.sh --dep NAME
#   tools/upstream-supply.sh --list
#
# --list prints the dependency names, one per line, in dependencies.toml
# order. --dep builds a packet (pinned version, newest, checksum or tag
# commit, compare subjects, release notes, advisories) and always runs one
# Grok review agent. A verdict of finding runs a second agent. That agent
# returns solutions as unified diffs. Each is checked with git apply --check
# from the repository root. The script opens or updates one issue,
# "Supply chain: NAME", and the body holds every solution as a git apply
# heredoc. A patch that does not apply is still in the issue and marked so.
# A patch that edits .github/workflows/ is marked refused. A clean verdict
# closes that issue when it is open and files nothing. The tree is not
# edited and nothing is pushed. The agents do not see GH_TOKEN.
#
# A checksum that does not match the lock, or a swift-syntax tag whose
# commit is not the revision in Package.resolved, is a finding even when
# the review agent says clean. When the newest version and the tag commit
# are both unreadable, the script stops before the agent.
#
# Exit 0 when the review is clean. Exit 1 when the verdict is a finding,
# when an agent or a required fetch fails, or when the issue cannot be
# written. Exit 2 on usage.
#
# Reads GH_TOKEN, GITHUB_REPOSITORY and XAI_API_KEY. GROK_MODEL (default
# grok-4.7) and GROK_EFFORT (default high) choose the model. GROK_BIN, when
# set, is the grok executable; otherwise the pinned linux-x86_64 binary is
# downloaded and checked. The pin matches tools/upstream-repair.sh.
#
# Run by .github/workflows/upstream-supply.yml. Design: ARCHITECTURE.md 16,
# RELEASING.md "The upstream job".
set -euo pipefail

GROK_VERSION=1.0.112
GROK_SHA256=ede13c7b31361b31a1151747810c4df2d3e577d55de46464863ca03c4f8df521
GROK_URL="https://x.ai/cli/grok-${GROK_VERSION}-linux-x86_64.zst"
GROK_MODEL="${GROK_MODEL:-grok-4.7}"
GROK_EFFORT="${GROK_EFFORT:-high}"
REVIEW_TURNS=20
SOLUTIONS_TURNS=15
MAVEN=https://repo1.maven.org/maven2
USER_AGENT="tabular-center-upstream-supply (https://github.com/tabula-center/tabular-center)"

usage() {
    echo "usage: tools/upstream-supply.sh --dep NAME | --list" >&2
    exit 2
}

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

dep=""
list=0
while [ $# -gt 0 ]; do
    case "$1" in
        --list) list=1; shift ;;
        --dep)
            [ $# -ge 2 ] || usage
            dep="$2"
            shift 2
            ;;
        *) usage ;;
    esac
done

field() {
    awk -v d="$1" -v k="$2" '
        /^\[/ { inside = ($0 == "[" d "]"); next }
        inside && $0 ~ "^" k "[[:space:]]*=" {
            v = $0
            sub(/^[^=]*=[[:space:]]*/, "", v)
            gsub(/^"|"[[:space:]]*$/, "", v)
            print v
            exit
        }
    ' dependencies.toml
}

toml_deps() {
    awk '
        /^\[[A-Za-z0-9_-]+\][[:space:]]*$/ {
            name = $0
            gsub(/^\[|\][[:space:]]*$/, "", name)
            print name
        }
    ' dependencies.toml
}

known() {
    case "$1" in
        kotlin|ksp|compose|jvm|rust|iced|rust-gui|swift-tools|swift-tools-examples|swift-syntax) return 0 ;;
        *) return 1 ;;
    esac
}

if [ "$list" -eq 1 ]; then
    while IFS= read -r name; do
        if ! known "$name"; then
            echo "upstream-supply: dependencies.toml has ${name}, which this script does not review" >&2
            exit 2
        fi
        printf '%s\n' "$name"
    done < <(toml_deps)
    exit 0
fi

[ -n "$dep" ] || usage
if ! known "$dep"; then
    echo "upstream-supply: unknown dependency: ${dep}" >&2
    exit 2
fi

if [ -z "${GH_TOKEN:-}" ]; then
    echo "::error::GH_TOKEN is empty: upstream-supply files issues with UPSTREAM_TOKEN (RELEASING.md, The upstream job)" >&2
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

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/grok-home"
: >"$scratch/packet.txt"

version=""
policy=""
reaches=""
follows=""
hold=""
kind=""
slug=""
meta=""
artifact=""
pin_tag=""
newest=""
newest_tag=""
tag_commit=""
lock_sha256=""
remote_sha256=""
lock_version=""
resolved_revision=""
integrity=""
osv_eco=""
osv_name=""
osv_version=""

say() {
    printf '%s\n' "$1" >>"$scratch/packet.txt"
}

fetch() {
    curl -fsSL --retry 3 -A "$USER_AGENT" "$@"
}

github_get() {
    if [ -n "${GH_TOKEN:-}" ]; then
        fetch -H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" "https://api.github.com/$1"
    else
        fetch -H "Accept: application/vnd.github+json" "https://api.github.com/$1"
    fi
}

tag_for() {
    local ver="$1"
    case "$dep" in
        kotlin|compose) printf 'v%s' "$ver" ;;
        ksp|swift-syntax|iced) printf '%s' "$ver" ;;
        rust|rust-gui)
            case "$ver" in
                *.*.*) printf '%s' "$ver" ;;
                *) printf '%s.0' "$ver" ;;
            esac
            ;;
        swift-tools|swift-tools-examples) printf 'swift-%s-RELEASE' "$ver" ;;
        jvm) printf 'jdk-%s-ga' "$ver" ;;
    esac
}

load_dep() {
    version="$(field "$dep" version)"
    policy="$(field "$dep" policy)"
    reaches="$(field "$dep" reaches-users)"
    follows="$(field "$dep" follows)"
    hold="$(field "$dep" hold)"
    [ -n "$version" ] || {
        echo "upstream-supply: dependencies.toml has no version for ${dep}" >&2
        exit 1
    }
    case "$dep" in
        kotlin)
            kind=maven
            slug=JetBrains/kotlin
            meta=org/jetbrains/kotlin/kotlin-gradle-plugin
            artifact="org/jetbrains/kotlin/kotlin-gradle-plugin/${version}/kotlin-gradle-plugin-${version}.jar"
            osv_eco=Maven
            osv_name=org.jetbrains.kotlin:kotlin-gradle-plugin
            ;;
        ksp)
            kind=maven
            slug=google/ksp
            meta=com/google/devtools/ksp/symbol-processing-api
            artifact="com/google/devtools/ksp/symbol-processing-api/${version}/symbol-processing-api-${version}.jar"
            osv_eco=Maven
            osv_name=com.google.devtools.ksp:symbol-processing-api
            ;;
        compose)
            kind=maven
            slug=JetBrains/compose-multiplatform
            meta=org/jetbrains/compose/compose-gradle-plugin
            artifact="org/jetbrains/compose/compose-gradle-plugin/${version}/compose-gradle-plugin-${version}.jar"
            osv_eco=Maven
            osv_name=org.jetbrains.compose:compose-gradle-plugin
            ;;
        iced)
            kind=crate
            slug=iced-rs/iced
            osv_eco=crates.io
            osv_name=iced
            ;;
        swift-syntax)
            kind=syntax
            slug=swiftlang/swift-syntax
            ;;
        jvm)
            kind=jdk
            slug=openjdk/jdk
            ;;
        rust|rust-gui)
            kind=git
            slug=rust-lang/rust
            ;;
        swift-tools|swift-tools-examples)
            kind=git
            slug=swiftlang/swift
            ;;
    esac
    pin_tag="$(tag_for "$version")"
    osv_version="$version"
}

ls_one() {
    local tag="$1" remote peeled plain
    remote="$(git ls-remote --tags "https://github.com/${slug}.git" "refs/tags/${tag}")" || return 1
    peeled="$(awk '/\^\{\}$/ { print $1; exit }' <<<"$remote")"
    plain="$(awk '$2 !~ /\^\{\}$/ { print $1; exit }' <<<"$remote")"
    tag_commit="${peeled:-$plain}"
    [ -n "$tag_commit" ]
}

newest_stable_xml() {
    local body="$1"
    printf '%s\n' "$body" \
        | grep -oE '<version>[^<]+</version>' \
        | sed -E 's#</?version>##g' \
        | grep -E '^[0-9]+(\.[0-9]+)*$' \
        | LC_ALL=C sort -V \
        | tail -1 || true
}

packet_maven() {
    local body
    if [ -f tabular-center-kotlin/nix/gradle-lock.json ]; then
        lock_sha256="$(jq -r --arg p "$artifact" 'first(.artifacts[] | select(.path == $p) | .sha256) // empty' tabular-center-kotlin/nix/gradle-lock.json)"
    fi
    if body="$(fetch "${MAVEN}/${artifact}.sha256")"; then
        remote_sha256="$(awk '{ print $1; exit }' <<<"$body")"
    fi
    if body="$(fetch "${MAVEN}/${meta}/maven-metadata.xml")"; then
        newest="$(newest_stable_xml "$body")"
    fi
    ls_one "$pin_tag" || true
    if [ -n "$newest" ]; then
        newest_tag="$(tag_for "$newest")"
    fi
    say "artifact: ${artifact}"
    say "lock-sha256: ${lock_sha256:-(missing)}"
    say "remote-sha256: ${remote_sha256:-(unavailable)}"
    if [ -z "$lock_sha256" ]; then
        integrity=missing-from-lock
    elif [ -z "$remote_sha256" ]; then
        integrity=unavailable
    elif [ "$lock_sha256" = "$remote_sha256" ]; then
        integrity=ok
    else
        integrity=mismatch
    fi
}

read_iced_lock() {
    awk -v prefix="$version" '
        /^\[\[package\]\]/ { inpkg = 1; name = ""; ver = ""; sum = ""; next }
        inpkg && /^name = / {
            name = $0
            sub(/^name = "/, "", name)
            sub(/".*$/, "", name)
        }
        inpkg && /^version = / {
            ver = $0
            sub(/^version = "/, "", ver)
            sub(/".*$/, "", ver)
        }
        inpkg && /^checksum = / {
            sum = $0
            sub(/^checksum = "/, "", sum)
            sub(/".*$/, "", sum)
        }
        inpkg && /^$/ {
            if (name == "iced" && (ver == prefix || index(ver, prefix ".") == 1) && sum != "") {
                print ver
                print sum
                exit
            }
            inpkg = 0
        }
    ' tabular-center-rust/examples/05-iced/Cargo.lock
}

packet_crate() {
    local body pair
    pair="$(read_iced_lock || true)"
    lock_version="$(printf '%s\n' "$pair" | awk 'NR == 1 { print; exit }')"
    lock_sha256="$(printf '%s\n' "$pair" | awk 'NR == 2 { print; exit }')"
    if [ -n "$lock_version" ]; then
        pin_tag="$lock_version"
        osv_version="$lock_version"
    fi
    if body="$(fetch "https://crates.io/api/v1/crates/iced")"; then
        newest="$(jq -r '.crate.max_stable_version // empty' <<<"$body")"
    fi
    if [ -n "$lock_version" ] && body="$(fetch "https://crates.io/api/v1/crates/iced/${lock_version}")"; then
        remote_sha256="$(jq -r '.version.checksum // empty' <<<"$body")"
    fi
    if [ -n "$pin_tag" ]; then
        ls_one "$pin_tag" || true
    fi
    if [ -n "$newest" ]; then
        newest_tag="$newest"
    fi
    say "artifact: crates.io/iced ${lock_version:-(missing)}"
    say "lock-sha256: ${lock_sha256:-(missing)}"
    say "remote-sha256: ${remote_sha256:-(unavailable)}"
    if [ -z "$lock_sha256" ]; then
        integrity=missing-from-lock
    elif [ -z "$remote_sha256" ]; then
        integrity=unavailable
    elif [ "$lock_sha256" = "$remote_sha256" ]; then
        integrity=ok
    else
        integrity=mismatch
    fi
}

packet_git() {
    local body
    if body="$(github_get "repos/${slug}/releases/latest")"; then
        newest_tag="$(jq -r '.tag_name // empty' <<<"$body")"
        newest="$newest_tag"
    fi
    ls_one "$pin_tag" || true
    say "artifact: unchecked"
    integrity=unchecked
}

packet_jdk() {
    local remote nums
    if remote="$(git ls-remote --tags --refs "https://github.com/${slug}.git" 'jdk-*-ga')"; then
        nums="$(printf '%s\n' "$remote" | sed -nE 's#.*refs/tags/jdk-([0-9]+)-ga$#\1#p' | sort -n | tail -1 || true)"
        if [ -n "$nums" ]; then
            newest="$nums"
            newest_tag="jdk-${nums}-ga"
        fi
    fi
    ls_one "$pin_tag" || true
    say "artifact: unchecked"
    integrity=unchecked
}

packet_syntax() {
    local remote tools major peeled plain
    if [ -f tabular-center-swift/macros/Package.resolved ]; then
        resolved_revision="$(jq -r '.pins[] | select(.identity == "swift-syntax") | .state.revision' tabular-center-swift/macros/Package.resolved)"
        lock_version="$(jq -r '.pins[] | select(.identity == "swift-syntax") | .state.version' tabular-center-swift/macros/Package.resolved)"
    fi
    if remote="$(git ls-remote --tags "https://github.com/${slug}.git")"; then
        tools="$(field swift-tools version)"
        major=$(( ${tools%%.*} * 100 + ${tools#*.} ))
        newest="$(printf '%s\n' "$remote" | sed -nE 's#.*refs/tags/([0-9]+\.[0-9]+\.[0-9]+).*#\1#p' | grep -E "^${major}\\." | LC_ALL=C sort -V | tail -1 || true)"
        peeled="$(awk -v t="refs/tags/${version}^{}" '$2 == t { print $1; exit }' <<<"$remote")"
        plain="$(awk -v t="refs/tags/${version}" '$2 == t { print $1; exit }' <<<"$remote")"
        tag_commit="${peeled:-$plain}"
    fi
    if [ -n "$newest" ]; then
        newest_tag="$newest"
    fi
    say "artifact: swift-syntax ${lock_version:-(missing)}"
    say "resolved-revision: ${resolved_revision:-(missing)}"
    if [ -n "$resolved_revision" ] && [ -n "$tag_commit" ]; then
        if [ "$resolved_revision" = "$tag_commit" ]; then
            integrity=ok
        else
            integrity=tag-moved
        fi
    else
        integrity=unavailable
    fi
}

write_compare() {
    local body subjects line
    if [ -z "${newest_tag}" ] || [ -z "${pin_tag}" ]; then
        say "compare: unavailable"
        return 0
    fi
    if [ "$newest_tag" = "$pin_tag" ]; then
        say "compare: pin and newest are the same tag"
        return 0
    fi
    if ! body="$(github_get "repos/${slug}/compare/${pin_tag}...${newest_tag}")"; then
        say "compare: unavailable"
        return 0
    fi
    subjects="$(jq -r '[.commits[:30][]?.commit.message // empty | split("\n")[0]] | .[]' <<<"$body" 2>/dev/null || true)"
    if [ -z "$subjects" ]; then
        say "compare: no commit subjects"
        return 0
    fi
    say "compare:"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        say "- ${line}"
    done <<<"$subjects"
}

write_release() {
    local rel="${newest_tag:-$pin_tag}" body text
    if [ -z "$rel" ]; then
        say "release-notes:"
        say "(unavailable)"
        return 0
    fi
    if ! body="$(github_get "repos/${slug}/releases/tags/${rel}")"; then
        say "release-notes:"
        say "(unavailable)"
        return 0
    fi
    text="$(jq -r '.body // empty' <<<"$body")"
    text="${text//\`\`\`/}"
    text="${text:0:8000}"
    say "release-notes:"
    if [ -n "$text" ]; then
        printf '%s\n' "$text" >>"$scratch/packet.txt"
    else
        say "(empty)"
    fi
}

write_advisories() {
    local payload body ids
    if [ -n "$osv_eco" ]; then
        payload="$(jq -n --arg e "$osv_eco" --arg n "$osv_name" --arg v "$osv_version" '{package:{ecosystem:$e,name:$n},version:$v}')"
    elif [ -n "$tag_commit" ]; then
        payload="$(jq -n --arg c "$tag_commit" '{commit:$c}')"
    else
        say "advisories: not queried"
        return 0
    fi
    if ! body="$(fetch -H "Content-Type: application/json" -d "$payload" https://api.osv.dev/v1/query)"; then
        say "advisories: unreachable"
        return 0
    fi
    ids="$(jq -r '[.vulns[]?.id] | join(", ")' <<<"$body" 2>/dev/null || true)"
    if [ -z "$ids" ]; then
        say "advisories: none"
    else
        say "advisories: ${ids}"
    fi
}

build_packet() {
    load_dep
    say "dependency: ${dep}"
    say "version: ${version}"
    say "policy: ${policy:-(none)}"
    say "reaches-users: ${reaches:-(none)}"
    say "follows: ${follows:-(none)}"
    say "hold: ${hold:-(none)}"
    case "$kind" in
        maven) packet_maven ;;
        crate) packet_crate ;;
        git) packet_git ;;
        jdk) packet_jdk ;;
        syntax) packet_syntax ;;
    esac
    if [ -z "$newest" ] && [ -z "$tag_commit" ]; then
        echo "upstream-supply: could not read ${dep}" >&2
        exit 1
    fi
    say "newest: ${newest:-(unavailable)}"
    say "git: ${slug}"
    say "pin-tag: ${pin_tag:-(none)}"
    say "pin-commit: ${tag_commit:-(unavailable)}"
    say "newest-tag: ${newest_tag:-(unavailable)}"
    say "integrity: ${integrity:-(none)}"
    write_compare
    write_release
    write_advisories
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

invoke_grok() {
    local prompt="$1" turns="$2"
    shift 2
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
        --tools read_file,grep,list_dir \
        --disallowed-tools Agent \
        "$@"
}

run_grok() {
    local role="$1" prompt="$2" stdout="$3" turns="$4"
    shift 4
    local err="$scratch/${role}.err"
    if ! invoke_grok "$prompt" "$turns" "$@" >"$stdout" 2>"$err"; then
        echo "::error::grok (${role}) failed" >&2
        cat "$err" >&2 || true
        exit 1
    fi
    if ! jq -e . >/dev/null <"$stdout"; then
        echo "::error::grok (${role}) did not return JSON" >&2
        exit 1
    fi
}

write_review_prompt() {
    cat >"$scratch/review.md" <<'EOF'
Review this dependency for supply-chain signals.

You are reviewing one upstream dependency of tabular-center. The evidence
is the packet below. You may read files in this repository. You may not
change files, reach the network, or spawn agents.

Look for suspicious changes: an unexpected install hook, an obfuscated
blob, access to credentials, a maintainer or owner change, a yanked
artifact, a checksum that does not match the lock, a tag that moved, or
a release that does something the version number does not suggest.

A newer version by itself is not a finding. policy manual means this
repository reports that newer version and keeps the pin. A hold in
dependencies.toml is a version a maintainer already rejected.

verdict is clean when nothing in the packet is suspicious.
verdict is finding when you can name a specific signal.
findings lists those signals and is empty when the verdict is clean.
summary is a few sentences.

Do not describe how to attack a dependency. Name the signal and stop.

Packet:

EOF
    cat "$scratch/packet.txt" >>"$scratch/review.md"
}

write_solutions_prompt() {
    cat >"$scratch/solutions.md" <<'EOF'
Propose solutions for the supply-chain findings.

The review found the signals listed below. Return a list of solutions.
Each solution is a title, a short summary, and a unified diff that
git apply accepts from the repository root. Prefer a hold in
dependencies.toml, under that dependency's section, keeping the current
version:

    hold = "<version>"

A hold stops the daily update from proposing that version. You may also
pin a lock line back to the checksum the packet recorded.

Do not edit the tree. The patch is a JSON field. Do not patch
.github/workflows/. Do not include exploit steps, payloads, or
instructions for carrying out an attack. The patch holds or pins around
the problem so a person can apply it.

Findings:

EOF
    if [ -s "$scratch/findings.txt" ]; then
        cat "$scratch/findings.txt" >>"$scratch/solutions.md"
    else
        echo "(none stated)" >>"$scratch/solutions.md"
    fi
    cat >>"$scratch/solutions.md" <<'EOF'

Summary:

EOF
    printf '%s\n' "$summary" >>"$scratch/solutions.md"
    cat >>"$scratch/solutions.md" <<'EOF'

Packet:

EOF
    cat "$scratch/packet.txt" >>"$scratch/solutions.md"
}

issue_meta() {
    local title="$1" raw
    raw="$(gh issue list --state all --limit 30 --search "\"${title}\" in:title" --json number,title,state)" || return 1
    printf '%s\n' "$raw" | jq -r --arg t "$title" '[.[] | select(.title == $t)] | first | if . == null then "" else "\(.number) \(.state)" end'
}

touches_workflows() {
    grep -E '^(diff --git |--- |\+\+\+ ).*\.github/workflows/' "$1" >/dev/null 2>&1
}

write_issue() {
    local title="Supply chain: ${dep}"
    local n i sol_title sol_summary mark delim meta number state
    {
        echo "Supply chain review of \`${dep}\`, checked by \`tools/upstream-supply.sh\`."
        echo
        echo "Verdict: finding."
        echo
        printf '%s\n' "$summary"
        echo
        echo "Findings:"
        if [ -s "$scratch/findings.txt" ]; then
            sed 's/^/- /' "$scratch/findings.txt"
        else
            echo "- (none stated)"
        fi
        echo
        echo "Packet:"
        echo
        echo '```text'
        cat "$scratch/packet.txt"
        echo '```'
        echo
        echo "Solutions:"
        echo
    } >"$scratch/issue.md"
    n="$(jq '.structuredOutput.solutions // [] | length' "$scratch/solutions.json")"
    case "$n" in
        ''|*[!0-9]*) n=0 ;;
    esac
    if [ "$n" -gt 8 ]; then
        echo "Kept the first 8 of ${n} solutions." >>"$scratch/issue.md"
        echo >>"$scratch/issue.md"
        n=8
    fi
    if [ "$n" -eq 0 ]; then
        echo "The solutions agent returned no patch. The findings stand, and a person decides what to do." >>"$scratch/issue.md"
        echo >>"$scratch/issue.md"
    fi
    i=0
    while [ "$i" -lt "$n" ]; do
        sol_title="$(jq -r --argjson i "$i" '.structuredOutput.solutions[$i].title // "solution"' "$scratch/solutions.json")"
        sol_summary="$(jq -r --argjson i "$i" '.structuredOutput.solutions[$i].summary // ""' "$scratch/solutions.json")"
        jq -r --argjson i "$i" '.structuredOutput.solutions[$i].patch // ""' "$scratch/solutions.json" >"$scratch/one.patch"
        if [ -n "$(tail -c 1 "$scratch/one.patch" || true)" ]; then
            echo >>"$scratch/one.patch"
        fi
        delim="END_SUPPLY_PATCH_$((i + 1))"
        if grep -qx "$delim" "$scratch/one.patch"; then
            delim="${delim}_ALT"
        fi
        mark="does not apply with git apply --check"
        if touches_workflows "$scratch/one.patch"; then
            mark="refused: it edits .github/workflows/"
        elif git apply --check "$scratch/one.patch" >/dev/null 2>&1; then
            mark="applies with git apply --check"
        fi
        {
            echo "### $((i + 1)). ${sol_title}"
            echo
            printf '%s\n' "$sol_summary"
            echo
            echo "Apply from the repository root. The block is a unified diff."
            echo
            echo '```bash'
            echo "git apply <<'${delim}'"
            cat "$scratch/one.patch"
            echo "$delim"
            echo '```'
            echo
            echo "This patch ${mark}."
            echo
        } >>"$scratch/issue.md"
        i=$((i + 1))
    done
    cat >>"$scratch/issue.md" <<'EOF'
This job does not edit the tree and does not push. A person applies a patch. The next run rewrites this issue, and closes it when the review is clean.
EOF
    if [ "$(wc -c <"$scratch/issue.md")" -gt 60000 ]; then
        head -c 60000 "$scratch/issue.md" >"$scratch/cut.md"
        printf '\n\n(truncated)\n' >>"$scratch/cut.md"
        mv "$scratch/cut.md" "$scratch/issue.md"
    fi
    meta="$(issue_meta "$title")" || {
        echo "upstream-supply: could not list issues for ${dep}" >&2
        exit 1
    }
    number="${meta%% *}"
    state="${meta#* }"
    if [ -z "$meta" ]; then
        number=""
        state=""
    fi
    if [ -n "$number" ]; then
        if [ "$state" = closed ]; then
            gh issue reopen "$number" >/dev/null
        fi
        gh issue edit "$number" --body-file "$scratch/issue.md" >/dev/null
        echo "upstream-supply: ${dep} updated issue ${number}"
    else
        gh issue create --title "$title" --body-file "$scratch/issue.md" >/dev/null
        echo "upstream-supply: ${dep} opened an issue"
    fi
}

close_if_open() {
    local title="Supply chain: ${dep}" meta number state
    meta="$(issue_meta "$title")" || {
        echo "upstream-supply: could not list issues for ${dep}" >&2
        exit 1
    }
    if [ -z "$meta" ]; then
        echo "upstream-supply: ${dep} verdict clean"
        return 0
    fi
    number="${meta%% *}"
    state="${meta#* }"
    if [ "$state" = open ]; then
        gh issue close "$number" --comment "The supply-chain review of ${dep} is clean." >/dev/null
        echo "upstream-supply: ${dep} verdict clean; closed issue ${number}"
    else
        echo "upstream-supply: ${dep} verdict clean"
    fi
}

build_packet
ensure_grok

cat >"$scratch/review.schema" <<'EOF'
{"type":"object","additionalProperties":false,"required":["verdict","summary","findings"],"properties":{"verdict":{"type":"string","enum":["clean","finding"]},"summary":{"type":"string"},"findings":{"type":"array","items":{"type":"string"}}}}
EOF
cat >"$scratch/solutions.schema" <<'EOF'
{"type":"object","additionalProperties":false,"required":["solutions"],"properties":{"solutions":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["title","summary","patch"],"properties":{"title":{"type":"string"},"summary":{"type":"string"},"patch":{"type":"string"}}}}}}
EOF

write_review_prompt
echo "== grok review ${dep} =="
run_grok review "$scratch/review.md" "$scratch/review.json" "$REVIEW_TURNS" \
    --json-schema "$(cat "$scratch/review.schema")"

verdict="$(jq -r '.structuredOutput.verdict // empty' "$scratch/review.json")"
summary="$(jq -r '.structuredOutput.summary // empty' "$scratch/review.json")"
jq -r '.structuredOutput.findings // [] | .[]' "$scratch/review.json" >"$scratch/findings.txt"
if [ "$verdict" != clean ] && [ "$verdict" != finding ]; then
    echo "::error::grok (review) returned no verdict" >&2
    exit 1
fi
if { [ "$integrity" = mismatch ] || [ "$integrity" = tag-moved ]; } && [ "$verdict" = clean ]; then
    verdict=finding
    summary="${summary} The packet records integrity ${integrity}, so this is a finding."
    echo "integrity is ${integrity}" >>"$scratch/findings.txt"
fi
echo "upstream-supply: ${dep} reviewer ${verdict}"

if [ "$verdict" = clean ]; then
    close_if_open
    exit 0
fi

write_solutions_prompt
echo "== grok solutions ${dep} =="
run_grok solutions "$scratch/solutions.md" "$scratch/solutions.json" "$SOLUTIONS_TURNS" \
    --json-schema "$(cat "$scratch/solutions.schema")"
write_issue
exit 1
