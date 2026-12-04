<!-- Modified for WSurf by wsagency in 2026; based on Linen by Kavoye. -->
# Contributing to WSurf

Keep changes focused, explain the user benefit, and keep the code testable.
See [Code of Conduct](CODE_OF_CONDUCT.md) for community expectations,
[Support](SUPPORT.md) for help channels, and [Security](SECURITY.md) for
reporting vulnerabilities privately.

## Development workflow

All changes, including fixes and documentation, must use a dedicated Git
worktree and a unique `feature/<short-name>` branch based on the latest
`origin/main`. Keep one task per worktree and branch. Do not develop in the
`main` checkout, switch branches in a shared checkout, or stash, discard, move,
or commit another task's uncommitted changes.

Store task worktrees under `.wt/` in the project folder; this directory
is gitignored. An agent harness (such as OMP or T3 Code) may create the isolated
worktree automatically. Reuse its `feature/<short-name>` branch and worktree
rather than creating a second one. [AGENTS.md](AGENTS.md) holds the rules every
agent harness follows.

Keep build output and DerivedData inside your worktree; do not reuse another
worktree's build directory. Local development builds, tests, and PR validation
builds are allowed before merge. Builds on the Pro follow the
[Pro Disk Hygiene Rules](AGENTS.md#pro-disk-hygiene-rules-mandatory--pro-runs-out-of-disk-otherwise):
the native scripts source `Tools/disk-hygiene.sh`, and `Tools/clean-pro-disk.sh`
reports leftovers (dry run by default) and removes them with `--apply`. Remove
a merged task's worktree with `git worktree remove` and `git worktree prune`.

Submit changes through a pull request targeting `main`. Resolve review
feedback and pass the required CI checks before merging. Do not commit or push
changes directly to `main`.

Release builds and deployments, including signed previews, must use a commit
merged into `main` through a PR and wait for CI to pass on that commit. Never
deploy a feature branch or an uncommitted working tree. Release tags must point
to commits on `main`. See [Releasing](RELEASING.md) for the existing release and
preview gates.
Every candidate increments `CURRENT_PROJECT_VERSION`. Starting with 0.2.0,
a minor version starts at patch zero and the build number continues across
versions. For example, 0.2.0 is build 32, following 0.1.31 build 31.
Add a `## <version> (build <n>) — <date>` section at the top of `CHANGELOG.md`.
`Tools/check-changelog.sh` verifies that the section matches the Xcode settings
and the build number increased. Every candidate also
passes `WSURF_CANDIDATE=<label>` (for now the version, for example `0.1.4`) and
`WSURF_COMMIT=$(git rev-parse --short=8 HEAD)` to `xcodebuild`, so its About panel
and Settings › About show which candidate it is. Without them the build is a `dev`
build and shows no candidate line.

## Set up the project

You need macOS 26 or later, Apple silicon, and Xcode 27.0 or later. CI uses the
Xcode version pinned in `.github/workflows/ci.yml`.

```bash
git clone https://github.com/wsagency/wsurf.git
cd wsurf
git fetch origin main
git worktree add -b feature/my-change .wt/my-change origin/main
cd .wt/my-change
xcodebuild -downloadComponent MetalToolchain
xcodebuild -resolvePackageDependencies \
  -project WSurf.xcodeproj -scheme WSurf \
  -derivedDataPath build/DD -onlyUsePackageVersionsFromResolvedFile
xcodebuild test \
  -project WSurf.xcodeproj \
  -scheme WSurf \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/DD \
  -disableAutomaticPackageResolution \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_ENTITLEMENTS=
```

The worktree creation commands above are for manual setup. When an agent harness
has already supplied a worktree, skip them. Replace `my-change` with a unique
name for your task and run development commands from that worktree, not from
the original `main` checkout.

The `WSurf` scheme runs the `WSurfTests` target from `WSurf.xctestplan`.

Hosted native workflows use GitHub's documented `xcode-27` ARM64 runner
([currently public preview](https://github.com/actions/runner-images/issues/14404))
and use the Xcode version pinned in `ci.yml`. Preflight fails when that exact
version is unavailable. The `macos-26` image contains only Xcode 26.x. Native Pro builds use
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` without changing the
machine's selected developer directory. Keep the resolved package graph frozen
for build/test runs; dependency updates must explicitly update the lockfile and
regenerate `WSurf/Support/Acknowledgements.json`.

The test command disables code signing and clears all entitlements; it is not a
Developer ID release configuration. A normally signed app profile must
authorize its `keychain-access-groups` and associated-domains
(`webcredentials:wsurf.app` for WSurf's own passkey RP). The credential-provider
entitlement needs a profile for both the app and the exchange extension. WSurf
deliberately does not request the managed browser public-key-credential
entitlement. CI runs the same unsigned test command. To build the app in Xcode,
set **Team** in **Signing & Capabilities** to your own Apple developer team
first. See [Building](README.md#building).

The project uses Swift 6, Swift Testing, and Main Actor isolation by default.
Do not weaken concurrency checks to make a change compile.

## Make changes

- Separate UI, state, persistence, and external-service code.
- Give each type one main responsibility. Split a file when it contains
  independent features or changes for unrelated reasons.
- Make each distinct SwiftUI section a separate `View` with narrow inputs.
  Computed `some View` properties do not create invalidation boundaries.
- Prefer `@Observable` models. Keep view-local `@State` private.
- Use the existing design primitives in `WSurf/UI/Chrome` and
  `WSurf/Settings/SettingsPrimitives.swift` before adding another style.
- Keep user-facing strings localizable. Prefer `LocalizedStringResource` in
  models and string literals in SwiftUI controls.

## Write useful comments

ASD-STE100 is not a project requirement. It is intended for controlled
technical procedures, while this repository also contains product copy and
framework terminology. Use the parts that help: common words, active voice,
short sentences, and one idea per sentence.

Add a comment when it explains:

- an invariant or a non-obvious reason;
- a security, privacy, concurrency, or performance constraint;
- a framework limitation or private API fallback;
- an interoperability format that the code must match.

Do not narrate the code, preserve edit history, or justify a design by saying
that another product does the same thing. Product names belong only where they
identify a real format, service, import source, or compatibility contract.

## Test behavior

- Add tests for new behavior and for every fixed regression.
- Assert observable outcomes, not merely that code executed.
- Cover success, failure, boundary, cancellation, and persistence paths where
  they apply.
- Prefer deterministic fakes and injected dependencies to sleeps or live
  network calls. Wait for a condition with `waitUntil`, which returns as soon as
  it holds. Fixed sleeps delay every run and can still fail on a slow machine.
- Do not assert on a timer you cannot control. Inject the clock or the interval
  instead, as `DownloadFlights` and the extension update sweep do.
- Protect process-wide dependencies, such as static stubs and shared stores,
  with an exclusive-access trait such as `.exclusiveExternalApp`. Serializing
  one suite does not prevent other suites from accessing shared state.
- Do not hide a persistent failure with `withKnownIssue`. Either make the test
  deterministic or keep the unsupported check out of the automated suite.

Some checks need more than the default run:

- **Both engines.** A test that takes `(engine:)` runs once on WebKit and once on the
  embedded Chromium. The CEF framework is part of the normal test host, so
  `-only-testing:WSurfTests/MCPDevelopmentOwnershipTests` covers both. A Chromium
  page loads only after it is attached to a window, so host it before you wait for it.
- **Repeated runs.** Prove a fix for a timing race by running its test many times:
  add `-test-iterations 20 -run-tests-until-failure` to the `test-without-building`
  command. Also make the race deterministic: hold the slow step open from the test, as
  `goBackOnAFreshChromiumTabNeverReachesTheStartupPage` does, so the test fails
  without the fix on every run.
- **Foreground input.** `Tools/run-foreground-tests.sh` runs the three native hover tests in
  `PageComputerInputTests` and the Chromium cases that resize a page (the development viewport and
  the phone profile in `MCPDevelopmentOwnershipTests`). Hover moves the real pointer, and a
  Chromium page in a window behind another app keeps its old size, so the suites skip these
  unless `WSURF_COMPUTER_FOREGROUND_TEST=1` reaches the test host (the script sets it as
  `TEST_RUNNER_WSURF_COMPUTER_FOREGROUND_TEST`). Run it from a logged-in, unlocked desktop
  session with the display awake and nothing else in front; the test windows take focus. The
  script needs the `build-for-testing` output and the `WSURF_BUNDLE_ID_SUFFIX` of that build.
- **A real MCP client.** MCP.md, "Verify with a real client", lists the steps a person
  runs against a Stage app. No automated gate covers that path.

Run `Tools/ci-local.sh --base origin/main` on the committed feature branch before
opening a pull request. The quick plan combines logic tests and browser smoke
tests with the suites for changed source and test files. Add a connected suite
with `--suite SuiteName` or an individual test with `--suite 'SuiteName/case()'`.
If a source path has no rule, add one in `Tools/validation-tests.json` so GitHub
can select it too. The log directory `build/ci-local/<stamp>/` includes the
source commit, comparison base, selected tests and result bundles. After a
local PASS it keeps the plan, case lists and checksums but deletes the result
bundles; set `WSURF_KEEP_XCRESULT=1` to keep them. Failed bundles stay for
triage and are pruned after 48 hours.

For a timing fix, run the deterministic regression and any repetitions needed
to prove it. Changes to data, migration, privacy and engine code call for their
own regression tests. Native validation adds CefKit tests for package changes
and an isolated service build for selected out-of-process suites. Add a related
service suite with `--suite`, or use `Tools/run-chromium-oop-tests.sh` under the
Pro lock when developing that service. Foreground, live account and manual UI
checks apply to the features that need them.

`Tools/ci-local.sh --tier minor` runs the complete automated plans, enforces a
24% line coverage floor, checks speed and memory budgets, and runs additional
resource benchmarks, the out-of-process test matrix, CefKit and an optimized
smoke build. Xcode sometimes omits static package coverage.
`Tools/check-coverage.sh` names omitted packages in a warning and requires app
coverage. Both tiers run
`Tools/check-format.sh`, which fails on SwiftLint violations. CI pins SwiftLint
**0.65.1**; use the same version locally. The configuration is `.swiftlint.yml`. Put a
switch case’s body on the line after the label. Do not write a declaration or
control-flow body inside single-line braces; short closures, `guard … else
{ return }` and accessor lists (`{ get set }`) stay inline. Coverage thresholds
do not replace meaningful assertions. CI also checks the
blank-tab, tab-switching, command-palette, Start Page, Ask surface and
crowded-sidebar budgets in `Tools/check-performance.sh`. Each budget is about
twice the measured baseline to allow for roughly 50% variation on shared
runners. These checks detect large regressions rather than small percentage
changes. Change a budget only with measurements that justify it.

Debug builds take their bundle identifier from `WSURF_BUNDLE_ID_SUFFIX`, empty by
default, so a Debug app is `io.wsagency.wsurf` and its extension
`io.wsagency.wsurf.CredentialExchange`; Release identifiers never change. CI
builds with `WSURF_BUNDLE_ID_SUFFIX=.ci-<run_id>-<run_attempt>` on the
`xcodebuild` command line (an environment variable loses to the project setting),
runs `Tools/check-built-identity.py` on the built artifact, and launches the test
host only if it passes: the app, extension, five helpers and test bundle must carry
that identity, the deep strict signature must verify, the one generated
`.xctestrun` must name this app and its test bundle, and no `WSURF_STAGE*`
variable may be set. The tests then run with `test-without-building -xctestrun` on
that exact file. Do the same from your own `build-for-testing` output: export
`WSURF_BUNDLE_ID_SUFFIX`, pass the DerivedData path and the `.xctestrun` path to the
check, and launch only that file. The tests then use that identifier's
standard preferences and default WebKit data instead of the installed app's. A
one-off check on a build made with a unique suffix confirmed this for a preferences
key and a `localStorage` key. The favicon cache and every preference suite a test
creates (named profiles, stage homes, and each test's own suite) move under the
per-process test directory: pass every suite name through
`AppDatabase.defaultsSuite(_:)`, which turns it into an absolute path there.
`Tools/list-leaked-test-prefs.sh` lists, without deleting, the files older runs
left in `~/Library/Preferences`. The Pro machine's Gitea runners are distinct from this GitHub
Actions job, and the job's own account and OS isolation are not verified, so this is namespacing, not OS isolation. The last CI step
removes only that exact identifier's preferences, WebKit, Caches, HTTPStorages and
Saved Application State, and unregisters its app and extension when present. It
does not clean everything: macOS creates `~/Library/Containers/<id>.CredentialExchange`
for the extension and protects it from `rm`, and a hard-killed runner skips the
step. Do not delete those by glob or prefix. The one-off checks were narrow: a full
native run later found tests writing the production `SitePermissions.json` through
an implicit default, now removed (`SitePermissions` requires an explicit URL, so a
test must own its file). A targeted native run of the changed callers and their
neighbours passed with known production metadata unchanged. A later full native run
(3244 tests) also left known production metadata unchanged but failed one test, a
separate, not yet diagnosed failure, so the full suite has not passed under this change. The file's
earlier content was not recorded, so nothing here says all production data is
unchanged.

A case that builds a live WebKit view takes `.boundedWebViews`, which holds one
of a small number of slots — half the machine’s cores. Starting every case
together exhausts WebContent processes and turns resource pressure into
unrelated navigation failures. Put the trait on the tests that build a view, not
on the suite around them, so pure cases do not queue for a resource they never
use. Add `.serialized` as well when the cases in a suite share state.

Apply the bounded trait exactly once. Pair it with `.requiresBackForwardCache`
only for cases that genuinely need strict back/forward cache behavior, so those
cases reserve all bounded WebView slots; ordinary tests stay parallel and this is not
whole-suite serialization. `makeConfiguration` already installs the bridge and
registry, so do not install those handlers again. For registration timing,
delay the genuine nonce reply rather than depending on cross-world script
ordering, and keep the strict persisted and nonce checks. If a test replaces
installed scripts, reuse the `BrowserPage.replaceScript` retained-array
mutation pattern, not a dangling remove and re-add.

Lint runs with the pinned SwiftLint on the Pro machine with full Xcode. Do not
relax rules to work around failures on a Command Line Tools-only machine.

The CI watchdog gives `xcodebuild build-for-testing` 30 minutes for a cold build.
Set `WSURF_CI_BUILD_LIMIT_SECONDS` to override that deadline without changing test execution limits.

`WSurf.xctestplan` runs with per-test timeouts: 120 seconds by default, 300 at
most. A stalled test times out and reports its name without blocking the full run.
Both frameworks run from this plan, and a new test needs no entry in it — the
plan lists the target, not its tests.

Tests get their own support directory, so a test can create profiles, write
permissions or fill the download list without reaching the files of an installed
copy.

### Parallel and serial tests

Three more plans at the repository root split the full suite so that part of it
can run in parallel test-host clones:

- `WSurf-Parallel.xctestplan` selects the Swift Testing suites that are safe in
  parallel clones. It runs with `-parallel-testing-enabled YES` and six workers.
- `WSurf-Performance.xctestplan` selects the budgeted suites: the classes that
  `Tools/check-performance.sh` reads and every `*PerformanceTests` suite. It runs
  alone, after the others, so the measurements see a quiet machine.
- `WSurf-Serial.xctestplan` skips exactly the suites of the other two plans, so
  it runs everything else serially, as the full suite ran before.

The plans are not in the `WSurf` scheme, because more plans there would make
`build-for-testing` write more than the one `.xctestrun` that CI and
`Tools/check-built-identity.py` accept. Run a plan against that `.xctestrun` with
the arguments that `python3 -I Tools/check-test-partition.py --args <plan>`
prints, one per line. They include the four OCR exclusions. CI keeps each
selected host serial and preserves the three serial partitions. The quick plan
uses the same partition assignments for its subset.

**A new suite is serial by default.** Do not list it anywhere: the serial plan
runs every suite that the other plans do not select. Move a suite to the parallel
plan only when it is a Swift Testing suite (XCTest classes stay serial) and none
of its tests, or the helpers they call:

- opens a window, hosts a view, or uses the pasteboard, the screen or other
  system UI;
- creates a `WKWebView`, a Chromium page, a `BrowserTab`, `BrowserPage` or
  `BrowserModel`, or starts an `HTTPFixtureServer`;
- reaches the MCP socket, the network or the real Keychain;
- writes the standard defaults domain (use `AppDatabase.defaultsSuite(_:)`) or a
  fixed path (use a directory named with a UUID);
- changes a process-wide singleton, a static stub or another shared value;
- asserts a wall-clock upper bound or waits for another task with a sleep.

Then add the name, in sorted order, to `selectedTests` in
`WSurf-Parallel.xctestplan` and to `skippedTests` in `WSurf-Serial.xctestplan`,
and run `python3 -I Tools/check-test-partition.py`. It fails when a plan names
something that is not a suite, when the serial plan's list differs from the
other two, when the performance plan misses a budgeted suite, and when a parallel
suite's own source names a window, engine, socket, Keychain, shared-defaults,
singleton or timing marker. It does not follow helpers in other files, so review
those yourself. The cases of a parallel suite also run at the same time as each
other: add `.serialized` when they share state.

## Keep copy and design consistent

- The [design system](wsurf.app/design-system/README.md) lives alongside the website and is served at `/design-system/`. Update its affected tokens, artwork, examples and usage notes in the same change as the design. The [maintainer workflow](wsurf.app/design-system/Adoption.md) includes regeneration and local preview. The [AI guide](wsurf.app/design-system/AI.md) applies to assisted changes too.
- Use the shortest familiar label that is unambiguous.
- Never use forced metaphors, poetic phrasing, or marketing filler in product
  copy. State the action or result directly: “Import your bookmarks,” “Choose
  a Tab for Lyrics,” and “Change the model or reasoning level.” Keep necessary
  instructions, accessibility information, and permission consequences.
- Use Title Case for menu items, window titles, settings page names, and
  buttons that name a command. Use sentence case for options, captions, and
  row titles. One command keeps one capitalization on every surface of the
  same kind.
- Use US English in user-facing strings, a typographic apostrophe, and an em
  dash. Code comments stay ASCII.
- Name the feature “assistant” in copy the user reads. Use “agent” only for
  the machinery it runs on: tools, activity, the trace. Use “AI” only in
  disclosure contexts.
- Do not explain standard controls unless the consequence is unusual.
- Put consequences before implementation details in alerts and permission
  prompts.
- Support keyboard use, VoiceOver labels, reduced motion, and increased
  contrast when the surrounding component does.

## Stage the app for screenshots and video

Stage mode loads sample browsing data for screenshots and recordings.

Set the session in `WSurf/Stage/StageSet.swift`: pinned tabs, folders, loose
tabs, history and downloads.

Build an owned Debug app with `PRODUCT_BUNDLE_IDENTIFIER` set to
`io.wsagency.wsurf.stage.<12-hex-home-suffix>`, copy the complete bundle away
from the installed app, and launch only the required environment:

```bash
stage_home="$PWD/build/stage-home"
mkdir -p "$stage_home"
env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$stage_home" \
  WSURF_STAGE=1 WSURF_STAGE_HOME="$stage_home" \
  /path/to/owned/WSurf.app/Contents/MacOS/WSurf
```

The 12-hex bundle suffix is the start of `StageMode.identity(for:)`, which
hashes the standardized stage-home path. `env -i` matters because stage mode
alone does not clear provider-key environment variables. Staged tabs load real
websites, which may show cookie banners and region prompts on first use.

1. Launch with `WSURF_STAGE=1` and an owned `WSURF_STAGE_HOME`.
2. Dismiss every banner on every staged tab.
3. Quit. Stage state remains in that home.
4. Relaunch with `WSURF_STAGE_SEED=0` to retain the existing session instead
   of replacing tabs, history and downloads with sample data.

The standardized stage-home path supplies a stable per-home identity for the
preference suite, WebKit data store, CredentialStore service and MCP socket.
Release builds ignore stage mode. The stage app's MCP install action still
targets real client configuration files, so do not use it here. Credential
saving is not verified by this isolation check; do not use production keys.

For migration and rollback checks, keep `WSURF_STAGE=1`, set an owned
`WSURF_STAGE_HOME`, and set `WSURF_STAGE_SEED=0` before launching. Disabling
sample seeding does not disable stage isolation. Restore a consistent
pre-upgrade backup into a separate owned home for the old app; never open an
upgraded database with the old version.

## Write commit messages

WSurf uses [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/).
Start the subject with a type, add a scope in parentheses when the change
belongs to one area, then a colon and a summary. Write the summary as an
instruction: one imperative sentence, capitalized, with no final period. Keep
the whole subject to 72 characters or less.

```
fix(sidebar): Keep the selection after a drag
feat(downloads): Keep the list after a quit
test(agent): Stop a wedged suite from holding the run
```

Use one of these types:

- `feat`: a new capability a person can use.
- `fix`: a correction to behavior.
- `perf`: a change that makes existing behavior faster.
- `refactor`: a change that keeps behavior the same.
- `test`: a change to tests only.
- `docs`: a change to documentation only.
- `build`: a change to the Xcode project or to a package dependency.
- `ci`: a change to a workflow in `.github/workflows`.
- `chore`: a change that no other type describes.

Put an exclamation mark after the type for a change that breaks an existing
setup, such as `feat!:`.

Give the reason for the change in the body. Say what the code did before, and
why that was wrong:

```
ci: Stop re-running tests in the release workflow

CI tests every push to main, and a tag must point at a commit on main, so
the release job ran the same suite a second time.
```

Do not add `Co-Authored-By:` trailers for AI assistants or agents (such as
Claude, Anthropic, Codex, or Antigravity). Commits must carry only the
contributor's Git author identity.

## Pull request checklist

- The change uses a dedicated worktree and feature branch; the PR targets `main`.
- The app builds without new warnings.
- The quick plan and any additional tests needed by the change pass locally.
- New behavior has meaningful tests.
- User-facing strings remain localizable.
- The change uses existing visual and interaction patterns.
- Comments explain constraints, not syntax or product comparisons.
- Each commit subject follows Conventional Commits and reads as an instruction.
- Commit messages contain no AI or agent `Co-Authored-By:` trailers.

## License of your contribution

WSurf's own code is under the Business Source License 1.1 in
[LICENSE](LICENSE); portions derived from Linen stay under the Apache License
2.0 in [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt), as described in
[NOTICE](NOTICE). By opening a pull request you agree that your contribution
is licensed under the Business Source License 1.1, on the same terms and with
the same Change Date and Change License as the version it lands in, and that
WSurf Agency, as Licensor, may distribute it under those terms. Where your
change touches a Linen-derived file, the Linen portions keep their Apache 2.0
license. There is currently no separate agreement to sign.

Keep the existing SPDX header of a file you change. A new file starts with
`SPDX-FileCopyrightText: 2026 WSurf Agency` and
`SPDX-License-Identifier: BUSL-1.1`. Do not submit code that you cannot
license this way.
