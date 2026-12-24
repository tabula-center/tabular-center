# What we publish

Not one artifact per language. The pieces have different audiences and
different lifetimes, and shipping them together forces every consumer to take
all of them.

## The rule

**A dependency that reaches a user's production binary is a dependency they
cannot remove.** So the runtime is published alone, with nothing else in it,
and everything that exists only at build time or test time is a separate
artifact they can scope accordingly.

That is why `tabular-center-core` compiles against an *empty* classpath in
`tools/verify` — the zero-runtime-dependency rule enforced by construction
rather than asserted in a README.

## The artifacts

| Language | Artifact | Scope | Contents |
|---|---|---|---|
| Rust | `tabular-center` | runtime | `Step`, `Cell`, `Table`, `Driver`, lints, export, **and `transition_matrix!`** |
| | `tabular-center-conformance` | not published | the fixture harness; internal |
| | `tabular-center-examples` | not published | worked examples; internal |
| Kotlin | `tabular-center-core` | `implementation` | `Step`, `Cell`, `Table`, `Driver`, `Export`, `Lint` |
| | `tabular-center-annotations` | `compileOnly` | `@Machine`, `@Row`, `CellSpec` |
| | `tabular-center-codegen` | transitive of `ksp` | `MachineDesc`, validation, the emitter |
| | `tabular-center-ksp` | `ksp` | the processor |
| | `tabular-center-testing` | `testImplementation` | `.tbl`/`.trace` parser, `checkTable` |
| Swift | `TabularCenter` | runtime | the core |
| | `TabularCenterCodegen` | transitive of the plugin | `MachineDesc`, validation, the emitter |
| | `TabularCenterMacros` | build-time plugin | the macro implementation |
| | `TabularCenterTesting` | test target | the fixture harness |

### Why Rust is one crate and Kotlin is five

`transition_matrix!` is `macro_rules!`, which ships *inside* the library it is
declared in — there is nothing to separate. A Rust user gets the macro and the
runtime together because the language gives no way to take one without the
other, and no reason to want to.

Kotlin's generator is a compiler plugin, so it is genuinely a different
artifact with a different scope (`ksp` rather than `implementation`). The
annotations are `compileOnly` because they are `SOURCE`-retention: they exist
for the processor to read and are gone by the time anything runs. Publishing
them as `implementation` would put dead weight in every consumer's runtime
classpath.

This asymmetry is not a wart. It is the same shape as ARCHITECTURE §11.0:
where the languages differ, follow the language rather than forcing a uniform
answer nobody reads side by side.

### Why `tabular-center-testing` is separate

A machine in production has no use for a fixture parser. A test dependency
that ships to users is a test dependency nobody removes later.

## The boundaries are checked, not documented

`tools/verify kotlin` compiles each artifact against **only** its declared
dependencies:

```
core          empty classpath          proves it needs nothing
annotations   empty classpath          proves compile-time only
testing       core                     proves it needs neither of the others
```

A layering violation fails there rather than being discovered by a user with a
dependency graph.

## What counts as a breaking change

One `VERSION` for all three languages, so a major bump in one is a major bump
in all: the conformance suite holds them to one behaviour, and a user reading
"tabular-center 2.0" should not have to ask *which* tabular-center.

The public API is larger than the runtime. **Generated code is API**: a
developer implements the members the generator demands, so what the generator
emits is a contract with every implementation of every machine.

The test for any change: **does an unchanged declaration, with an unchanged
implementation, still compile and still behave the same?** If not, it is
breaking.

| Change | Bump | Why |
|---|---|---|
| A generated member renamed, removed, or re-signatured (`idleStart`, `retryChildState`, a narrowed type, where a color is placed) | major | every implementation stops compiling |
| A new required member for a declaration that did not require it | major | the guarantee turned on an existing machine -- the one change that is breaking *because the library works* |
| A diagnostic that refuses a declaration which used to compile | major | the declaration is unchanged and no longer builds |
| A diagnostic that refuses what was already refused, now in tabular-center's words instead of the compiler's | patch | nothing that built stops building |
| A diagnostic **code** renamed or removed | major | codes are normative (`spec/diagnostics.md`); tooling matches on them |
| A diagnostic **message** reworded, code unchanged | patch | match on codes, not prose |
| New grammar that old declarations do not use (`paths`, `prototype`, `Emit`) | minor | additive: an old declaration generates the same code. `happy-paths.md`'s additive test is this rule, checked |
| A new runtime lint | minor | advisory; it never fails a build |
| A rendering's format (`.grid`, `.mmd`, `.lint`, `.cov`) | minor | not a build contract, but tooling may parse it; say so in the notes |
| A runtime type or function (`Step`, `Table`, `Driver`) | ordinary semver | the runtime is a library like any other |
| A toolchain floor raised: the Rust MSRV, the JVM bytecode target, the Swift tools version | minor | a consumer on an older toolchain stops building, though nothing in their code changed; when to raise is the rule below |

Two consequences worth stating.

- **Rust's `macro_rules!` internals are not API.** `__tabula_*` helpers are
  `#[doc(hidden)]` and may change in any release; only `transition_matrix!`'s
  grammar and what it generates are.
- **A bug fix can be breaking.** If generated code was wrong in a way
  implementations had to work around -- a member that should not have been
  required -- removing it is still a signature change. It goes out as a major
  with a note, not as a patch that breaks a build nobody expected to break.

### When the Rust MSRV is raised

The MSRV is **the newest stable release at least six months old** on the day
it is raised, and it is raised in a minor release, when there is a reason: a
language or standard-library feature the code wants, a check's tooling that
needs it, or the floor falling more than a year behind stable. Stable's
number alone is not a reason -- the daily upstream report shows it every
morning, and a floor that chased it would drop users for nothing. One number
pins both the promise and the checks (`rust` in `dependencies.toml`), so the
library is always built and linted with exactly the oldest toolchain it
claims.

October 2026: 1.75 to **1.94**. The floor had fallen nearly three years
behind (stable was 1.99.0); 1.94.0 (2026-03-05) was the newest release at
least six months old, and present in the pinned rust-overlay, which 1.99.0
was not yet.

December 2026: 1.94 to **1.96**. The daily report said stable was 1.100.1
(1.101.0 shipped the same day). 1.96.0 (2026-05-28) is the newest stable at
least six months old on 2026-12-24; 1.97.0 (2026-07-09) is under six months,
and the floor was about nine months behind stable, short of the year-behind
trigger. The raise is the owner's direction on that report, the same kind of
decision as October, and it ships in the next minor (0.7.0; 0.6.2 is out).
The pinned rust-overlay already has `1.96.0`. The GUI example stays on
`rust-gui` 1.88.

## Releasing

```sh
nix run .#release -- 0.1.0   # VERSION, manifests, lockfiles, verify, tag
nix run .#publish            # dry run
nix run .#publish -- --execute
```

`release` writes the version and pushes nothing. `publish` is a dry run unless
told otherwise — because a bad release is a corrected commit, while a bad
publish is a version burned forever on crates.io, which does not allow
deletion.

Swift has no registry: SwiftPM and the Swift Package Index resolve from a git
repository with `Package.swift` at its root, and this repository's is in
`tabular-center-swift/`. Being listed on the Swift Package Index is discovery,
not publication: the mirror's tags are what users resolve. So Swift is published through a **mirror**,
`tabula-center/tabular-center-swift`: pushing the release tag runs
`.github/workflows/swift-mirror.yml`, which splits `tabular-center-swift/` out
with `git subtree split` -- that directory and its history, nothing else -- and
pushes it to the mirror's `main`, tagged with the bare version (`0.1.0`, not
`v0.1.0`: SwiftPM wants semver). A Swift user depends on the mirror and clones
only Swift:

```swift
.package(url: "https://github.com/tabula-center/tabular-center-swift", from: "0.1.0")
```

Before the first release, once: create the empty mirror repository, add a
fine-grained token with `contents: write` on it (and nothing else) as this
repository's `SWIFT_MIRROR_TOKEN` secret, and register the mirror -- not this
repository -- with the Swift Package Index: on swiftpackageindex.com, "Add a
Package", submit `https://github.com/tabula-center/tabular-center-swift.git`.
That opens a pull request adding it to the index's package list; once merged,
the index finds new tags by itself. The workflow refuses a tag that
disagrees with `VERSION`.

That the mirror would build is checked on every push, not discovered at
release: `swift-standalone` copies `tabular-center-swift/` somewhere with
nothing beside it -- what a mirror clone holds -- and builds it. Rust's
equivalent is `rust-package`: `cargo package` builds the crate from the archive
crates.io would receive, which likewise holds the crate directory and nothing
above it. Kotlin publishes compiled jars and needs neither.

## Publishing from CI

`.github/workflows/publish.yml` runs on the release tag and does what
`nix run .#publish -- --execute` does, one registry per job, each holding only
its own credentials. The order of work is still: `nix run .#release -- X.Y.Z`
by hand, review, then push only that release:

```sh
git push origin HEAD
git push origin vX.Y.Z
```

`--follow-tags` is not used: it also pushes every other unpushed annotated
tag reachable from the branch, so a forgotten earlier tag can go out with a
newer one. The tag starts `publish` (crates.io, and Maven Central once
enabled) and `swift-mirror` (Swift).

### The upstream job

`.github/workflows/upstream.yml` checks upstream versions every day and opens
one pull request per group (PLAN.md, "Upstream dependencies"). It needs one
token and one API key, made once:

1. **Token.** GitHub -> Settings -> Developer settings -> Fine-grained
   personal access tokens -> Generate new token.
   - *Resource owner:* `tabula-center` (the organization may have to approve
     fine-grained tokens first: organization Settings -> Personal access
     tokens).
   - *Repository access:* **Only select repositories** ->
     `tabula-center/tabular-center`. Not the Swift mirror; not "All".
   - *Permissions*, repository: **Contents** read and write (push the
     `upstream/*` branches), **Pull requests** read and write, **Issues**
     read and write (the report issue, the action-pin issue, and the
     supply-chain issues). Metadata
     read-only is added by GitHub. Nothing else. Not **Workflows**: that
     permission can rewrite `ci.yml` and `publish.yml`, and the actions
     group does not edit those files. It opens an issue whose body is the
     patch. The supply-chain review does not edit the tree either.
   - *Expiration:* the shortest you will renew; the job fails with an
     authentication error, by name, when it lapses.
2. **Environment.** This repository -> Settings -> Environments -> New
   environment `upstream`; *Deployment branches*: selected, `main` only.
   Add the token as the environment **secret** `UPSTREAM_TOKEN`. Add an xAI
   API key as the environment **secret** `XAI_API_KEY` (console.x.ai). The
   repair graph's coder and reviewer are Grok, and the job stops before any
   update if either secret is missing.
3. **Try it.** Actions -> upstream -> Run workflow. Each group either says
   "nothing newer" or opens a pull request whose checks are ci.yml's. A group
   with an update runs the repair graph before that pull request is current,
   and the job waits for ci.yml, so a run can take hours. Action pins open
   or update one issue, "Upstream: action pins", or close it when every pin
   matches its newest release. That job does not need `XAI_API_KEY`.
   `upstream-supply.yml` reviews each `dependencies.toml` entry. A finding
   opens or updates one issue, "Supply chain: <dep>", whose body is a
   `git apply` diff per solution, and a clean review closes that issue.
   Those jobs use `XAI_API_KEY` and do not push. A finding or a crashed
   agent leaves that job red and the workflow green.

Renewing: generate a new token with the same settings and replace the secret;
nothing else changes. Replacing `XAI_API_KEY` is the same: the secret only.

**A red update** is the new version breaking something here. The repair graph
(`tools/upstream-repair.sh`) tries first: a Grok coder, a Grok reviewer against
`spec/`, a push, then a watch of ci.yml. A check that is not green starts
that graph again, up to three times. If it stops short of green, fix it on
the update's own branch (`upstream/<group>`) and push; from your first commit
the job leaves that branch alone -- it never overwrites a branch with a
commit from anyone but itself -- so merge the pull request once it is green.
Closing it instead drops the update until the next upstream release. The
`grok` binary the agents run is pinned by version and sha256 in
`tools/upstream-repair.sh`.

Each job first checks the token and stops with one of three errors. *Empty*:
the secret is missing from the `upstream` environment. *Not accepted at
all* ("Bad credentials"): mistyped, expired or revoked. *Cannot write*: the
organization has not approved it yet -- a pending fine-grained token can still
read this public repository, so a fetch succeeds while every write and API
call fails -- or its repository access or permissions are wrong. The update
job also stops when `XAI_API_KEY` is empty. The report job and the
action-pins job do not use that key. The supply-chain review jobs do:
each one runs a Grok review, and a second Grok agent when the review
finds something. They file issues and do not push. *Cannot update workflows*:
a push that
changes `.github/workflows/` against `main` is refused. The token is not
given that permission, on purpose. Action pins are the issue "Upstream:
action pins", and a person applies the patch. The repair graph stops before
the agents when the group's own diff against `main` touches those files. A
branch that only lacks workflow commits already on `main` is not that case:
the same path and contents exist on `main`, and GitHub accepts the push
without Workflows write. The repository is public, so the
token can read ci.yml's check runs without an Actions permission; a private
repository would need that permission too.

### Turning a registry on

Each registry job is skipped until its switch is set, so a release tag pushed
before the registry is configured publishes nothing there:

| Job | Switch |
|---|---|
| `crates-io` | `CRATES_IO_ENABLED` = `true` |
| `maven-central` | `MAVEN_CENTRAL_ENABLED` = `true` |

Set each as a **repository variable**: Settings -> Secrets and variables ->
Actions -> *Variables* tab -> *Repository variables*. **Not** as a variable of
the `crates-io` or `maven-central` environment. The switch is read in the
job's `if:`, and GitHub evaluates a job-level `if:` *before* the job enters
its environment, so the `vars` context there holds only repository and
organization variables. An environment variable named in it reads as empty,
the comparison with `'true'` fails, and the job is skipped -- silently, with
no error. Environment variables are for the job's steps (`SIGNING_KEY_ID`
is one, and is read by a step, so it belongs in the environment).

### crates.io: no stored secret

crates.io supports **trusted publishing**: the `crates-io` job's GitHub OIDC
identity is exchanged, by `rust-lang/crates-io-auth-action`, for a token
crates.io revokes when the job ends. Nothing long-lived exists to leak.
Once, by hand:

1. The **first** release of a crate cannot use trusted publishing -- the crate
   must exist first, and crates.io has no "create crate" button: a crate comes
   into being with its first `cargo publish`. crates.io also refuses to publish
   from an account without a **verified email** (Account Settings), which a
   GitHub sign-in does not verify for you. Create a crates.io API token scoped to `publish-new`, for
   the crate name `tabular-center` only, with the shortest expiry offered;
   then `CARGO_REGISTRY_TOKEN=... nix run .#publish -- --execute --only rust`
   from a clean checkout of the tag, and revoke the token.
2. On crates.io, the crate's Settings -> Trusted Publishing: repository
   `tabula-center/tabular-center`, workflow `publish.yml`, environment
   `crates-io`.
3. In this repository, create the `crates-io` environment, allowing only `v*`
   tags to deploy to it.
4. Set the **repository** variable `CRATES_IO_ENABLED` to `true` ("Turning a
   registry on", above).

**Signing:** crates.io has no artifact signatures to upload. Integrity is the
registry's checksum -- the index records each `.crate`'s SHA-256, cargo
verifies every download against it, and `Cargo.lock` pins it. Provenance is the
trusted-publishing record: crates.io knows which repository, workflow and
environment published each version.

### Maven Central: stored secrets, so the strongest guard

Central has **no** OIDC publishing, and requires every artifact to carry a
detached PGP signature. So this is the one place with long-lived secrets, and
they live only in the `maven-central` environment:

1. **Namespace.** Central requires proof of the group's namespace, which is a
   domain reversed. The project owns `tabula.center`, so the namespace is
   **`center.tabula`**: register it in the Central Portal, which hands back a
   verification key to publish as a DNS TXT record on `tabula.center`. The
   Kotlin group and package are `center.tabula` to match (they were
   `dev.tabularcenter`, a domain the project never owned); published
   coordinates never change.
2. **POM metadata.** Central rejects a POM without a name, description, url,
   licenses, developers and scm. The url is the project site,
   `https://tabula.center`; scm points at
   `https://github.com/tabula-center/tabular-center`.
3. **User token.** Generate a Central Portal *user token* (not the portal
   login) -> secrets `MAVEN_CENTRAL_USERNAME`, `MAVEN_CENTRAL_PASSWORD`.
4. **Signing key.** Keep the primary key offline, used only to certify; give CI
   a **signing subkey** with an expiry, passphrase-protected:
   `gpg --armor --export-secret-subkeys <SUBKEY-ID>!` -> secret `SIGNING_KEY`,
   its passphrase -> `SIGNING_KEY_PASSWORD`, and the **signing subkey's** ID ->
   the environment **variable** `SIGNING_KEY_ID` (it is not secret): the `ssb`
   line marked `[S]` in `gpg --list-secret-keys --keyid-format long`, not the
   `sec` line. Any spelling works -- `0x` + 16 digits as gpg prints it, the 8
   digit short ID, or the 40 digit fingerprint -- because the build reduces it
   to the last 8 digits, the only form Gradle's `useInMemoryPgpKeys` accepts
   (anything longer fails as `Could not read PGP secret key`). The ID is
   required, and must be the subkey's: that export holds only the subkey's
   secret, and the primary in it is a stub with nothing to sign with. Publish the public key to
   `keys.openpgp.org` and `keyserver.ubuntu.com`, where Central looks; keep a
   revocation certificate offline. A leaked subkey is revoked and replaced
   without touching the identity the primary key carries.
5. **Environment.** `maven-central`: required reviewers, only `v*` tags.
6. **Switch.** Set the **repository** variable `MAVEN_CENTRAL_ENABLED` to
   `true` ("Turning a registry on", above). The job runs on every release tag
   from then on.

**What is uploaded.** `tabular-center-kotlin/tools/central-bundle` builds one
bundle for all five artifacts: the root Gradle build in `tabular-center-kotlin/`
(core, annotations, codegen, testing, each compiled from its own directory) and
the KSP processor's build in `ksp/`, which stays separate because three
example builds include it. Both apply `gradle/publication.gradle.kts`, which
holds the coordinates (group `center.tabula`, the version from `VERSION`), the
POM, the sources and (empty) javadoc jars, and the in-memory signing -- with
Gradle's own plugins only, so the pinned artifact set does not change.
`publish --execute --only kotlin` uploads the bundle to the Central Portal's
publisher API and waits until Central has validated it. The
`kotlin-publication` check builds the same bundle on every push, signed with a
key it generates for that run and destroys after -- shaped like the release
key, signing by subkey ID -- and checks what Central would: every file signed and checksummed, every POM complete.
The POM's `<developers>` is `hadilq` (`gradle/publication.gradle.kts`).

### Swift: tags only

There is nothing to sign or upload: SwiftPM resolves a tag and records the
commit it found in `Package.resolved`, so a moved tag is caught on the next
resolve rather than trusted. Protect the mirror's tags with a ruleset, so only
the mirror token can create them and nothing can move or delete them.

## The site

`https://tabula.center` is built from every push to `main` by
`.github/workflows/pages.yml`: `tools/docs` generates `doc/` (build output,
never committed), GitHub's Jekyll action renders it, and the result is
deployed as a Pages artifact. The generated `doc/` is the site, so
`doc/index.md` is the front page. Once, in Settings -> Pages:

- **Source: GitHub Actions.** This is the setting an earlier version of the
  workflow failed on: left on "Deploy from a branch", Pages ignores the
  workflow and renders `README.md`, and every other page is a 404. The deploy
  step now fails, visibly, if it is wrong.
- **Custom domain: `tabula.center`**, then **Enforce HTTPS** once the
  certificate is issued. No `CNAME` file: an Actions deployment takes the
  domain from this setting.
