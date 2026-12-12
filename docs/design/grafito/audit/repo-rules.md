# Working rules for a cross-platform Grafito restyle in `.`

Read-only investigation; nothing was edited, stashed, checked out or committed. Three things will block or shape the restyle: Android will refuse the font files as wired today, Windows carries a written "dark green/mint" UI contract plus a contrast gate, and no owner decision on the product name is recorded on main. I did not read the smell guide, and I only grepped the prototype for its font declarations.

## 1. Rule sources

- **`AGENTS.md`** (17 lines): the Actions spending block is lines 1-7, release verification 9-13, model routing 15-17.
- **`CLAUDE.md`** (7 lines) and `GEMINI.md`: both only point to `AGENTS.md`, `docs/ci-policy.md` and `docs/release-verification-policy.md`.
- **`.agents/rules/release-verification.md`**: always-on, same pointer.
- **Imba-Context has no rule file about UI copy tone, CHANGELOG editing or worktrees.** The imba-console `CLAUDE.md` in this session's context is a different repo; its rules (Chilean tuteo, "don't edit CHANGELOG") do not apply here.
- **`AGENTS.md:17`**: UI polish goes primarily to Claude Code. Independent technical review must come from a different provider than the author.
- **`docs/operations/2026-12-04-codex-handoff.md:3`**: Codex does deploys, secrets and store packaging; Claude Code implements UX/UI and backend. Line 13: "Claude-on-Claude review does not count". Line 48: never raise the Actions budget, use paid runners, deploy production without the owner's go, or ship a build pointing at staging.

## 2. Branch, commit and PR conventions

- **Default branch:** `main`, not protected (`gh api …/branches/main/protection` returns 404). The repo `galdea/Hall-e` is PUBLIC.
- **`CONTRIBUTING.md:5-8`:** issue, then branch, then a small focused PR; explain what changed and how it was checked.
- **`.github/PULL_REQUEST_TEMPLATE.md`:** three questions (user problem, what changed, how checked) plus fictional fixtures only.
- **Actual practice has shifted.** PRs #15-#29 were merged from `feat/`, `fix/`, `chore/`, `docs/` and `integration/` branches up to 2026-12-04. Since then everything on main (2026-12-07 to 12-09) is direct commits and `Merge swarm/...` merges with no PR.
- **Open PRs:** #11 (`docs/adr-0009-0010`) and #12 (`fix/android-agenda-states`).
- **Commit subjects:** no enforced format. Styles in use are plain imperative sentences, `Mac:` / `Android:` / `imba:` prefixes, and occasional `feat(mac):` / `fix(mac):`.
- **Co-author trailers:** `Co-Authored-By: Claude …` appears in 5 of the last 40 main commits, and on the design branch.
- **`[skip ci]` is forbidden** (`docs/ci-policy.md:23`), although `5d2be2d` on `origin/fix/synthetic-agent-token-fixture` used it.

## 3. Required local checks per area

Policy (`docs/ci-policy.md:8-11`): choose checks from the diff. For styling, "inspect the affected UI and run relevant checks". Record the commit or tree state, command and result; a matching HEAD is not enough in a dirty tree. One batch owner coordinates, with no duplicate full suites.

**Android WebView UI (`android/mobile-ui`)** — `docs/android.md:18`, ADR 0008 conditions:
- From `android/mobile-ui`, with the Node version in `.nvmrc` (22.22.1): `npm ci`, `npm test`, `npm run build`.
- Commit the source and the rebuilt `android/app/src/main/assets/orbita/` together.
- `npm run verify-assets` rebuilds and fails if the result differs from the committed bundle or if Node does not match `.nvmrc` (`verify-assets.mjs:6-18`). It uses `git status`, so it only passes after the bundle is committed.
- The design branch adds `npm run icons` and `npm run icons:check`; main's `package.json` has only `build`, `test` and `verify-assets`.

**Android native (`android/`)** — `docs/android.md:15-30`:
- `./gradlew test` or `./gradlew assembleDebug`.
- For a device APK, build from a clean tree: `./gradlew clean :app:assembleDebug` (prefix `HALLE_STAGING=1 HALLE_ACCOUNT_ORIGIN=https://…` for staging).
- Before installing, prove the APK is not stale: `unzip -p app/build/outputs/apk/debug/app-debug.apk 'classes*.dex' | strings | grep -F '<new string>'`.
- Docs require JDK 17; this Mac has only Temurin 24.0.2. The design README says Gradle 9.1 built and tested fine on it.
- `OrbitaStyleTest.kt:22-42` requires at least 4.5:1 contrast for 15 named `OrbitaColors` pairs (TEXT, MUTED, MINT, ON_MINT, DANGER_TEXT and RECORDING against BG, PANEL, MESSAGE, PRESSED, MINT_PRESSED and DANGER_BG). Changing palette values must keep this green.
- ADR 0008 conditions: the WebView respects the system font size, and manual TalkBack, large-font and large-screen checks are recorded before a public release.

**Swift / macOS** — `CONTRIBUTING.md:7`, `Makefile:32-41`:
- `make test` (runs `make script-tests`, then `swift test`) and `make app` (`./scripts/build.sh`), on macOS with Swift 6.
- For UI changes, "launch the packaged app and try the affected workflow".
- `make install` refuses to replace a running or newer app (`Makefile:51-61`).
- Copy is pinned in both languages by `SpanishParityTests.swift` and the `*CopyTests.swift` suites in `Tests/HallETests`.
- `scripts/build.sh:108-110` fails the build if a listed bundled resource is missing.

**Windows** — `windows/README.md:27-37`:
- `dotnet run --project windows/HallE.Core.Tests/HallE.Core.Tests.csproj -c Release`
- `dotnet run --project windows/HallE.Windows.Tests/HallE.Windows.Tests.csproj -c Release`
- `./windows/scripts/package.ps1`
- `./windows/scripts/smoke-install.ps1 -Installer …` is the hosted step (`windows.yml:47-48`).
- The smoke check requires `themeContrastVerified` (`smoke-install.ps1:39`). `MainWindow.SmokeChecks.cs:42-91` looks up a literal "Imba-Context" label, and requires opaque foreground and surface colours with at least 4.5:1 on that label, every button and every tab.
- `dotnet` exists at `/usr/local/bin/dotnet`, but I did not test whether the WPF projects build or run on this Mac. Windows UI verification is realistically the hosted `windows-2025` job or a Windows machine.

**Account service and website:** not UI. `website/` deploys manually with `npm run deploy` (`website/README.md:29-38`). Whether Cloudflare Pages also auto-deploys on push to main is unknown.

## 4. Fonts: licence obligations and technical blockers

- **Font files in the repo today:** none (`git ls-files` finds no ttf, otf or woff).
- **Prototype assets:** `…/scratchpad/proto/assets/` holds `ibm-plex-sans-latin-wght-normal.woff2` and `martian-mono-latin-wdth-normal.woff2`. No OFL text ships alongside them, so the licence texts must be obtained from upstream.
- **Where notices live today** (three separate packaging paths):
  1. Root `THIRD_PARTY_NOTICES.md` (GRDB, fast-sha256, "Imba-Context assets"), copied into the Mac app with `LICENSE` by `scripts/build.sh:111`.
  2. `android/mobile-ui/THIRD_PARTY_NOTICES.txt` (Imba MIT), copied into the APK bundle by `build.mjs:18`.
  3. Windows ships `LICENSE` only (`package.ps1:24`, `Imba-Context.iss:33`). If fonts are bundled there, a notice path has to be added.
- **Automated notice check:** none found in my greps of `scripts`, `Tests`, `android`, `windows`, `.github` and the `Makefile`. The only incidental guard is `verify-assets`, which catches a bundle that differs from source.
- **Android will not load a bundled font as wired today.** All three of these must change, and the last is native code:
  - `android/mobile-ui/src/index.html:2`: the CSP is `default-src 'none'` with no `font-src`.
  - `android/mobile-ui/build.mjs:15-18`: copies a hardcoded file list.
  - `MainActivity.kt:191-193`: a hardcoded path-to-MIME allow-list answers 403 for anything else. No test pins that list (`OrbitaBridgePolicyTest` has no asset assertions).
- **Mac:** new resources must be declared in `Package.swift` `resources:` (lines 21-26) and, if required, added to the presence check at `scripts/build.sh:108`.
- **Windows:** `App.xaml:21` sets `Segoe UI`.

## 5. Product name

- **Shipping name is "Imba-Context" everywhere on main:**
  - `Makefile:1`
  - `BundleResources/Info.plist:8,16`
  - `android/app/build.gradle.kts:53` (`appLabel` "Imba-Context" / "Imba-Context Staging")
  - `README.md`
  - the store listings (`docs/store/listing-en-US.md:7`, `listing-es-CL.md`, `android/listing-*.md`)
  - the Windows smoke check
  - the package ids `app.halle.companion`
- **"Imba-Context" on main is internal only:** code comments (`LocalSourceDiscovery.swift:14`, `coordinator/src/account-context-routes.mjs:1`), `scripts/imba-e2e/*`, the `ImbaDurablePipelineFlag` identifiers, and commit subjects from 2026-12-08/09. I found no user-visible "IMBA" string in the Mac resources, Android res, `mobile-ui/src` or the Windows XAML.
- **Owner decision on a rename: unknown.** No ADR or doc on main records one. ADR 0012 (2026-12-04) still says "Imba-Context". The only rename is commit `d9d75f1` on the rejected, local-only design branch.
- **The design branch itself calls the rest an open product decision** (`docs/design/imba-context-mobile/README.md` item 5): about 99 "Imba-Context" literals in 16 Kotlin files and three `res/values*` XML files, several naming the account or the Google OAuth client.
- `docs/store/android/play-content-checklist.md:44`: do not use or claim `hall-e.com`.

## 6. Robot mascot and assets

- **No rule protects or mandates the robot.** `THIRD_PARTY_NOTICES.md:20-22` only disclaims affiliation with HAL and WALL-E and says the reminder sound is generated.
- **Dependencies to respect if it is retired:**
  - `scripts/generate-icons.py:11-13` builds the Mac `BundleResources/AppIcon.icns` and `docs/store/android/imba-context-play-icon-512.png` from `android/app/src/main/res/drawable-nodpi/hall_e_launcher_full.webp`.
  - `build.mjs:17` and `MainActivity.kt:191` hardcode `imba-context.webp`, `hall-e-heart.webp`, `hal.webp` and `wall-e.webp`.
  - `README.md:3` uses `docs/assets/imba-context.png`.
  - Windows has `Assets/imba-context.ico` and `imba-context.png`.
- **Store records:** the Play icon and feature graphic are declared "AI-generated" in Play Console; screenshots are real QA captures (`docs/store/android/screenshots/provenance.md`). A restyle makes those screenshots stale, and store packaging is Codex's lane.
- **Existing UI decisions a restyle would override:**
  - ADR 0008 (accepted by the owner 2026-11-27): Orbita WebView shell, Spanish-first, account calendar native "restyled with Orbita's tokens".
  - `windows/IMPLEMENTATION-CONTRACT.md:19`: "Imba-Context dark green/mint style".
  - Grafito replacing these is a new owner decision that is not yet recorded in the repo.

## 7. Who may touch what

- **Windows:** `IMPLEMENTATION-CONTRACT.md:17` says the UI worker owns `App.xaml`, `MainWindow.xaml`, `SettingsWindow.xaml` and their `.cs` files.
- **Antigravity ownership of the Android core** (`MainActivity.kt`, `AccountCalendarActivity.kt`) is asserted only in the rejected branch's README (lines 5-6) and its hand-off list. Nothing on main records it. Note that the font allow-list sits in `MainActivity.kt`.
- **`coordinator/`** is the Cloudflare account and pairing service, not an agent-coordination directory. `coordinator/README.md`: a protocol change must be coordinated with both clients. A restyle has no reason to touch it.
- **`.claude/`** is locally excluded (`.git/info/exclude:9`). No repo rule mentions `.claude/worktrees`.
- **Concurrency rules:** `docs/release-verification-policy.md:8` says "Preserve concurrent work" and to prepare changes separately while a release candidate is being verified. `docs/release.md` (CI section) says the owner has instructed that no hosted Actions be dispatched until the allowance renews.

## 8. Language of UI copy

- **Android WebView:** Spanish only. Literals are inline in `android/mobile-ui/src/app.imba` and `model.mjs`; `index.html` is `lang="es"`. There is no string table.
- **Android native:** mostly Kotlin literals in Spanish (for example `AgendaCopy`, pinned by `OrbitaStyleTest.kt:45-51`). Resource files exist only for `google_event_strings`, `linked_google_accounts` and `schedule_booking` under `res/values`, `values-es` and `values-en`. `res/xml/locales_config.xml` declares es and en.
- **Mac:** bilingual EN/ES, switchable live (QA matrix US-B7, `docs/user-stories-qa-matrix.md:60`).
  - `Sources/HallE/Resources/{en,es}.lproj/Localizable.strings` (46 lines each)
  - `BundleResources/{en,es}.lproj/InfoPlist.strings`
  - `Sources/HallE/Support/Localization.swift`, `MenuBar/MenuCopy.swift`, `Notifications/NotificationCopy.swift`, `Recording/RecordingNoticeCopy.swift`
  - `Package.swift:6`: `defaultLocalization: "en"`
- **Windows:** English literals in XAML (`MainWindow.xaml:45-229`).
- **Spanish variant:** no doc mandates Chilean Spanish or tuteo. Store listings exist as es-CL (App Store) and es-419 (Play). `CONTRIBUTING.md:12`: English and Spanish are both welcome.

## 9. CHANGELOG and versions

- **No "don't edit" rule.** `CHANGELOG.md:3-5` names the version sources: root `VERSION` (0.5.3), `windows/Directory.Build.props` (0.1.1) and `android/app/build.gradle.kts`.
- **Release notes come from the tag's own CHANGELOG entry** via `scripts/release-notes.sh`, tested by `scripts/tests/release-notes-test.sh` (`docs/release.md`, CI section). A release needs a heading naming the macOS version.
- **Stale line:** `CHANGELOG.md:5` says Android 0.2.0 code 3, but `build.gradle.kts:58-59` is 0.4.5 code 11.
- No changelog entries exist for the Android or Mac work after 0.5.3.

## 10. Hosted CI on push

- **A branch push or PR spends nothing.**
  - `release.yml:3-6` triggers on tags `v*` and `workflow_dispatch`, with macos-15 and macos-15-intel jobs.
  - `windows.yml:3-6` triggers on tags `win-v*` and `workflow_dispatch`, on windows-2025.
  - I read the triggers on every local and remote branch: all match, including `design/imba-context-mobile`.
- **One exception:** `origin/codex/platform-reliability` (2026-09-10) still has `pull_request` and `push: branches: [main]`. Do not base on it or merge it.
- **Pushing a `v*` or `win-v*` tag does start hosted runs, and a tag run publishes a release.**
- **Allowance:** unknown. Policy is $0 overage with Stop usage, and no dispatch until the allowance renews.

## 11. Working tree on main

`db0b5cd`, equal to `origin/main` (confirmed with `ls-remote`):
- **Android native, modified by another agent:** `PhoneFileSpeech.kt` and `PhoneFileSpeechTest.kt` (+235/-3).
- **Docs, untracked:** `docs/audits/2026-12-02-app-audit.md`.
- **Android WebView UI, Swift, Windows:** clean.
- No stashes.
- The design worktree is clean at `d0e8853`.

## 12. Branches

**Local** (last commit date; ahead/behind main):

| Branch | Date | SHA | Ahead / behind main | Note |
|---|---|---|---|---|
| `main` | 2026-12-09 | `db0b5cd` | — | |
| `design/imba-context-mobile` | 2026-12-09 | `d0e8853` | 3 / 4 | Local only, never pushed. The brief said 3 behind; it is now 4. |
| `release/prod-ready-2026-12` | 2026-12-07 | `156c1cc` | 0 / 20 | 4 ahead of its remote (`ca3c30d`). |
| `docs/adr-0009-0010` | 2026-12-01 | `0fce48d` | 6 / 277 | |

**Remote** (set verified identical to `ls-remote`), by last commit date:
- **2026-12-09:** `main`
- **2026-12-07:** `release/prod-ready-2026-12`
- **2026-12-04:** `fix/synthetic-agent-token-fixture`
- **2026-12-02:** `chore/mac-quiet-noise`, `feat/mac-project-four-tabs`, `feat/mac-quiet-launch`, `feat/mac-settings-four-groups`, `integration/mac-wave-b`, `integration/mac-wave-c`
- **2026-12-01:**
  - `chore/mac-remove-dead-code`, `chore/mac-version-single-source`, `docs/adr-0009-0010`
  - `feat/mac-adhoc-meeting`, `feat/mac-import-audio`, `feat/mac-project-sync`, `feat/mac-spanish-parity`, `feat/mac-text-only-sessions`
  - `feat/server-delivery-retention`, `feat/server-prod-hardening`, `feat/server-project-registry`
  - `fix/android-agenda-states`, `fix/flaky-account-agenda-test`, `fix/mac-record-buttons`
- **2026-11-27:** `feat/orbita-on-main`, `fix/android-delete-unrecorded-meetings`
- **2026-11-22:** `chore/staging-limit-measurement`, `feat/account-deletion-lazy-transcripts`, `fix/android-device-qa-20261122`, `fix/private-account-sync-audit-20261120`
- **2026-10-28:** `codex/safe-release-verification-20261028`
- **2026-10-20:** `codex/hall-e-orbita`
- **2026-10-02:** `codex/calendario-connected-events`, `codex/preserved-local-fixes-2026-10-03`
- **2026-09-10:** `codex/platform-reliability`
- **2026-08-18:** `initial-implementation`

**Tags on the remote:** up to `v0.3.2` and `win-v0.1.1`.

## Architecture docs

- **`docs/architecture/`:** `CURRENT_ARCHITECTURE.md`, `HALLE_9_OF_10_PLAN_2026-09-08.md`, `PROJECT_PROFILE.md` (historical), `REVIEW_2026-08-09.md`, `STACK_SCORECARD.md`.
- **`decisions/`:** 0001 Deepgram, 0002 OpenClaw briefing (retired), 0003 brief rendering and design (PDF briefs, not app UI), 0004 backfill, 0005 Speechmatics, 0006 public app, 0007 account deletion, 0008 Orbita Android interface (the UI one), 0011 screen recording, 0012 multi-user context.
- **`decisions/README.md` is stale:** it says 0008 and 0011 are "not on main" though both files are there, and it does not list 0012.