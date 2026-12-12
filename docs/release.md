# Downloadable macOS releases

The macOS version is **0.5.3**, recorded once in the repository root `VERSION`
file; every build script, the Makefile and the release workflow read it, so
there is no second default to keep in step. The Android candidate is **0.4.5,
version code 11** (`android/app/build.gradle.kts`), and the separate Windows
preview is **0.1.1** (`windows/Directory.Build.props`). These are candidates,
not public releases.

The most recent candidate with a recorded validation run is **macOS 0.5.0,
build 2026102011**; see [that validation record](validation/2026-10-20-hall-e-0.5.0.md)
for verified checks, the active Android internal track, and outstanding store
gates. `docs/validation/` holds records for 0.4.0 and 0.5.0 only, there is no
`v0.5.x` tag, and the only sighting of an intermediate version anywhere in the
repository is `docs/agenda-privada.md`, which notes an installed Mac app
reporting 0.5.1. The 0.4.x and 0.5.x history between them is in `git log`, not
in a changelog entry.

Imba-Context ships as a native drag-to-Applications DMG plus a ZIP alternative. It
targets macOS 14.0 and later; system audio capture requires 14.2+. Choose `arm64`
for Apple silicon or `x86_64` for Intel. For the normal installation, open the
DMG, drag Imba-Context to Applications, eject the disk image, and launch Imba-Context from
Applications. The customer app asks the user to sign in to Imba-Context with Google or
a verified email. The same Imba-Context account opens their meetings and recordings on
Android. Connecting a Google calendar is a separate consent step. Imba-Context also
remains available in the menu bar. Microphone and other access prompts require
user consent. Supported local transcription runs on the Mac. Setup checks the
language model and offers an optional audio test.

`make release` builds both executables sequentially, bundles English
and Spanish strings, the Chrome extension, reminder sound, and dependency resource
bundles, signs the app ad-hoc, and creates versioned DMG and ZIP packages plus a
SHA-256 checksum for each in `dist/`. The DMG contains
`Imba-Context.app`, an Applications drag target, and bilingual installation instructions. Use
`shasum -a 256 -c <package>.sha256` from `dist/` to verify a download. A checksum
detects corruption; it does not authenticate the publisher.

## Where the version comes from

The repository root `VERSION` file holds the macOS version as plain `X.Y.Z`.
`scripts/version.sh` resolves it: a non-empty `VERSION` in the environment wins,
otherwise the file decides, and the result is validated as `X.Y.Z` before any
build starts. `scripts/build.sh`, `scripts/release.sh`,
`scripts/package-mac-app-store.sh`, the `Makefile` and
`.github/workflows/release.yml` all call that one resolver, so a release bumps
one file. `VERSION=0.6.0 make release` and a `workflow_dispatch` version input
still override it for a one-off build, and a `v*` tag push keeps taking its
version from the tag name. `make version` prints the resolved value without
building anything. `scripts/package-dmg.sh` and `scripts/verify-release.sh` are
unchanged: they read the version back out of the built bundle, which is what
makes them a check rather than a second source.

## Customer account service

Both regular apps must point at the same approved production account service. Set `HALLE_ACCOUNT_ORIGIN` and `ALLOW_PACKAGED_ACCOUNT_ORIGIN=1` in the packaging environment. For macOS, set `HALLE_GOOGLE_DESKTOP_CLIENT_ID` to the verified public installed-app client ID. The Google web client secret and all account-service credentials belong only on the service. Use the production Android application ID and the Play App Signing certificate when registering the Google Android client. The release workflow reads the public settings from repository variables.

Before packaging, check the production service's public `GET /account/v1/auth/methods`. The customer rollout expects `{"google":true,"email":true}`. This read-only request requires no identity and sends no email. If Google is unavailable, verify the production Worker's `ACCOUNT_GOOGLE_CLIENT_ID` and `ACCOUNT_GOOGLE_CLIENT_SECRET` belong to the same Google **web application**, `ACCOUNT_PUBLIC_ORIGIN` is its canonical HTTPS origin, and the exact origin plus `/account/v1/auth/browser/callback` is registered as an authorized redirect URI. The public mobile or Desktop calendar client ID serves a different purpose. Check the D1 binding, signing key, enrollment and email delivery configuration if both methods are unavailable. Complete a real sign-in with the designated release tester before updating regular installations.

Apply the repeatable `coordinator/account-*.sql` migrations in sorted order, including `account-calendar-accounts.sql` and `account-scheduling.sql`. Keep the roster for private testing. To enable customer registration after the existing production rollout checks, the operator explicitly chooses `ACCOUNT_ENROLLMENT=verified-public` and removes the tester roster. A configured roster always takes precedence. Email and Google verification and rate limits continue to apply. Enable account deletion and verify its public request route. Run a two-device check with a designated test account, a second linked calendar, an overlapping slot, and a synthetic phone recording before approving a customer package. The checked-in production Worker descriptor contains placeholders. Never use the staging mailbox in a customer build.

### Owner-only transcript library on Workers Free

Use `coordinator/wrangler.account.library.jsonc` for the private rollout of already-created transcripts. The service stores text, speaker/timing data and meeting metadata in D1. The phone keeps its original audio. The hourly job removes up to four expired upload drafts and their chunks. Native clients receive `audioStorage: false` and `recordingDelete: false`. Individual text imports and archives can still be removed. General customer registration and cloud-audio releases follow the full account-service procedure above and ADR 0010.

1. In the operator’s Cloudflare dashboard, select or create a separate **Free** account for Imba-Context. Confirm Workers Free and create the production D1 database named `halle-account`. Use the permanent production Worker name `halle-account` and origin. Any future approved audio upgrade deploys in place on this same Worker and retains its D1 database ID, signing secret, identities and existing sessions. This preserves the origin already installed on both clients. Use only Workers Free and D1 Free for storage and compute for this rollout. Cloudflare stops Free requests and queries at their respective limits. [Free account setup](https://developers.cloudflare.com/fundamentals/account/create-account/) · [Workers limits](https://developers.cloudflare.com/workers/platform/limits/) · [D1 limits](https://developers.cloudflare.com/d1/platform/limits/)
2. Make a private operator copy of the template alongside the `coordinator` source and fill in the new account ID and D1 ID. Apply the checked-in `coordinator/account-*.sql` files in alphabetical order to that database. Enter the sole intended owner in `ACCOUNT_ALLOWED_EMAILS`, the service’s exact HTTPS origin in `ACCOUNT_PUBLIC_ORIGIN`, and a fresh signing secret of at least 32 random bytes through Cloudflare’s secret input for `ACCOUNT_AUTH_SECRET`. The template defaults to a 128 MiB per-owner archive quota. A rejected upload leaves the original on the device.
3. Set up at least one production proof of identity. For email codes, authenticate a sender domain **in the new Free account**, configure `ACCOUNT_MAIL_FROM`, verify the owner’s email as a destination in the same account, and add the `ACCOUNT_CODE_EMAIL` binding with `destination_address` fixed to that person. For Google, create a **Web application** client in the Imba-Context Google Auth Platform project, register the canonical HTTPS origin followed by `/account/v1/auth/browser/callback`, and set the service-side client ID and secret. Identity uses `openid email`. Calendar access is granted independently by each connected account. If the same email will sign in by both methods, explicitly link the second identity while signed in to the first. [Cloudflare verified sends](https://developers.cloudflare.com/changelog/post/2026-11-24-email-sending-workers-free/) · [Google web clients](https://developers.google.com/identity/protocols/oauth2/web-server)
4. Have the operator publish the reviewed library configuration. Call `GET /account/v1/auth/methods` and confirm the enabled methods, then complete sign-in through the application. Each device should show the same Imba-Context account. With the owner’s authorization, use synthetic content first. Confirm a desktop archive appears on the phone, a phone transcript appears on the Mac, and the downloaded text and structure match their local digests. Include a word-level fixture representative of the largest local transcript, interrupt and repeat the transfer, and check the actual Free service for CPU limit errors (1102). Free Workers have a 10 ms CPU limit per invocation. Local timing alone cannot establish that a real transfer fits.
5. Supply the same verified production origin to both native packages using the customer packaging settings above. Check the regular Mac and Android apps from their installed launchers, including offline access. Back up the local library and use the app’s explicit migration action for the verified owner. Record only counts and receipt digests when reconciling both clients. Keep originals until each requested item is accounted for. Sign-in and calendar access require separate user consent. The owner-only rollout does not approve general distribution or cloud-audio processing.

## Installing over an existing app

`make install` and `make run` compare the built bundle with the app already in
`/Applications` before replacing it, through
`scripts/check-install-version.sh`. It compares `CFBundleShortVersionString`
first and falls back to `CFBundleVersion` only when the marketing versions are
equal, and it refuses, with both version/build pairs in the message, when the
new bundle is older. `FORCE=1 make install` overrides the refusal.
`scripts/tests/check-install-version-test.sh` exercises the older, equal, newer,
`FORCE=1`, missing-app and unreadable-plist cases against fake bundles in a
temporary directory; it installs nothing. `make test` and the release workflow
run it through `make script-tests`, so it is no longer only run on request.

Note that the two build-number schemes in circulation do not sort together. The
default is a commit timestamp (around 1.79e9), while the packaged builds this
repository records carry date-style numbers such as `2026102011`, and the
no-`.git` fallback `date -u +%Y%m%d%H%M` is larger still. Neither direction of
that comparison means anything, so at the same marketing version the guard
classifies each build number — commit timestamp, date-style, or an explicit
`BUILD_NUM` belonging to neither — and refuses when the two come from different
schemes, in either direction, naming both schemes in the message. Pass `FORCE=1`,
or set `BUILD_NUM` explicitly, until the two schemes are reconciled.

Release verification also opens each package independently and checks the exact
filename/version/status tuple, bundle build number, both executable architectures,
code signature, and the DMG Applications link. Notarized builds additionally
validate the stapled tickets and Gatekeeper assessment. The default build number
is the source commit timestamp, so rerunning the same commit for Apple silicon and
Intel produces the same meaningful bundle build number; CI uses the same rule.

Ad-hoc signing requires no personal certificate or Apple account. It is **not
Developer ID signing or notarization**. Downloaded ad-hoc apps may be blocked by
Gatekeeper. After checking the source and download, try to open Imba-Context once from
Applications. If macOS blocks it, close that message, open System Settings →
Privacy & Security, scroll to Security, and choose Open Anyway beside Imba-Context.
Authenticate with Touch ID or the Mac login password, then choose Open in the
final confirmation. This exception applies to Imba-Context; do not disable Gatekeeper
globally. Managed Macs may prohibit this. Ad-hoc updates may require renewed
privacy or Keychain approval. For the smoothest public installation, maintainers
should use Developer ID signing and notarization.

## Build options

Use a clean Xcode installation with Swift 6 (CI selects Xcode 26.2). `make build`,
`make test`, and `make app` no longer require local certificate/toolchain setup.
Only opt into the legacy local CLT repair when needed:
`TOOLCHAIN_WORKAROUND=1 make app` (also supported by build.sh/release.sh).
That existing repair script can report a necessary manual toolchain repair.

Environment options: `VERSION=X.Y.Z`, numeric `BUILD_NUM`, `ARCH=arm64|x86_64`,
`CONFIG=release|debug`, `BUILD_DIR`, and `JOBS` (default 4). Release archives use
release configuration by default. Do not run simultaneous builds sharing a build
or output directory. macOS 14 compatibility is a deployment target; test on a
clean macOS 14 machine before announcing a release, including permissions,
recording, localization, reminders, and Chrome extension installation.

## Signing modes

`SIGNING_MODE` selects how `scripts/build.sh` signs the bundle. `adhoc` is the
default and is unchanged.

| Mode | Identity | Use |
| --- | --- | --- |
| `adhoc` (default) | none (`-`) | Everyday builds and packaging without a certificate. |
| `local-cert` | `Hall-e Dev`, self-signed | Local development when macOS permission grants must survive rebuilds. |
| `developer-id` | `SIGN_ID='Developer ID Application: …'` | Public packages and notarization. |

`local-cert` signs with the self-signed identity `scripts/make-cert.sh` (or
`make cert`) creates. Build with:

```sh
SIGNING_MODE=local-cert ./scripts/build.sh
```

The identity must already be in your keychain; `build.sh` never creates or
imports one, and stops with instructions when it is missing. Set
`LOCAL_CERT_NAME` to use a differently named local identity.

Why it exists: macOS ties Screen Recording, Microphone and other TCC grants, and
the ACL on Keychain items, to the app's code signature. Ad-hoc signing produces
a different designated requirement on every build, so each rebuild looks like a
new app and macOS asks for those permissions again — and a Keychain
authorization dialog raised that way is what used to freeze Imba-Context while it
waited for an answer. A stable local identity keeps one signature across
rebuilds.

**Switching identity resets those grants once.** The first build under a
different signature (ad-hoc → `local-cert`, or back) asks again for Screen
Recording, Microphone and Keychain access, because macOS sees a different app.
Answer once; later rebuilds under the same identity do not ask.

`scripts/release.sh` refuses `local-cert`: nothing outside this machine trusts
that certificate, so packages stay `adhoc`, `developer-id` or `notarized`.

`scripts/tests/build-signing-mode-test.sh` covers the validation paths with a
shimmed `security` command; it compiles nothing, reads no keychain and creates
no identity. The positive path — that a build signed with a real `Hall-e Dev`
identity keeps its grants — is a manual check: run `make cert`, then
`SIGNING_MODE=local-cert make app` twice and confirm macOS asks for permission
only the first time.

## Optional Developer ID and notarization

With the certificate in your keychain:

```sh
SIGNING_MODE=developer-id SIGN_ID='Developer ID Application: Your Name (TEAMID)' \
  ./scripts/release.sh
```

Both executables receive hardened runtime and secure timestamps; the main app
receives the audio-input and calendar entitlements from
`BundleResources/Release.entitlements`. Hardened Runtime gates those resources
on its own, so both keys have to be declared there for a notarized build to be
able to ask for calendar access at all; granting still depends on the user's
answer to the system prompt, which no build check can stand in for. The DMG
itself is also Developer ID signed.

Keep comments out of the entitlements plists, and explain them here instead.
`codesign` hands those files to AMFI's strict XML parser, not to the lenient
one behind `plutil -lint`, and a `--` sequence — easy to write when a comment
names a command-line flag — is illegal inside an XML comment. AMFI then refuses
the whole file, and because `scripts/build.sh` runs under `set -e` the build
stops at the signing step with every entitlement lost, including the ones that
were already working. `scripts/tests/entitlements-test.sh`, run by
`make script-tests`, signs a throwaway binary with each plist and checks the
expected keys actually embed, so this cannot reach a release unnoticed.
This produces `developer-id` packages, which are still **not notarized**. To
notarize, also set `NOTARIZE=1`, `APPLE_ID`,
`APPLE_TEAM_ID`, and `APPLE_APP_PASSWORD` (an app-specific password) in the
environment. Do not commit credentials. Packaging requires an Accepted response,
staples and validates the app ticket, creates and Developer ID signs the DMG,
notarizes and staples that DMG, and checks Gatekeeper for both. The final ZIP
contains the already-stapled app. Any failure stops packaging; there is no ad-hoc
fallback.

## CI and release tags

Routine pull requests and pushes to `main` do not start hosted validation. The
macOS workflow runs for a `vX.Y.Z` tag or an explicit `workflow_dispatch`; the
Windows workflow runs for a `win-vX.Y.Z` tag or an explicit manual dispatch. Local
checks remain part of routine development. A macOS manual run accepts a version
and a notarization choice; it uploads versioned DMGs, ZIPs, and checksums as
downloadable Actions artifacts but does not publish a GitHub Release. Both
macOS architecture jobs run on macOS 15 with a macOS 14 deployment target. They
are separate architecture builds, not universal binaries.

The macOS workflow covers direct-download packages only; it does not build or
validate the separate Mac App Store package or Android candidate. The owner has
instructed that no hosted Actions be dispatched until the included allowance
renews. Preserve the existing tag/manual workflow triggers and release checks;
the current candidate validation record states which hosted checks have not run.

Runs for the same commit share a concurrency group. A version-tag run can
supersede an in-progress same-commit manual macOS packaging run; it does not
cancel a release for another commit. Staging Actions artifacts expire after
seven days; tagged GitHub Release assets do not depend on that retention period.

By default all jobs use ad-hoc signing without secrets. To opt into notarized tag
builds set repository variable `RELEASE_NOTARIZE=1`; manual runs have a notarize
checkbox. Configure these repository secrets:

- `DEVELOPER_ID_SIGN_ID`: full Developer ID Application identity name.
- `DEVELOPER_ID_P12_BASE64`: base64-encoded certificate and private key export.
- `DEVELOPER_ID_P12_PASSWORD`: export password.
- `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`: notarization credentials.

The CI helper imports the certificate into a temporary keychain and removes it
on exit. Signing secrets are only passed to explicitly opted-in release steps,
never PR builds. Protect release tags and restrict who can manually run workflows.

The published notes are generated, not stored in the workflow: the publish job
checks out the tag and runs `scripts/release-notes.sh <tag> <adhoc|notarized>`,
which keeps the evergreen download and first-meeting guidance, picks the trust
note matching how the packages were signed, and takes "What changed" from this
tag's own `CHANGELOG.md` entry — the heading that names the macOS version, so a
tag with no entry links to the changelog instead of describing another release.
`scripts/tests/release-notes-test.sh`, part of `make script-tests`, covers the
matching, the missing-entry fallback and both trust notes.

After both architecture jobs pass tests, package verification, and fresh-profile
startup, a tag build creates a draft, uploads the verified DMGs, ZIPs, and checksums,
then **publishes the GitHub Release**. The DMG is the recommended download for
nontechnical users. A public repository and a published release are required for
anonymous downloads; Actions artifacts are staging outputs that generally require
sign-in and expire. Only the tag-triggered publish-release job has repository write
permission. It refuses to modify an already published release. Fixes use a new
version/tag. The workflow never changes repository visibility.

References: [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution),
[GitHub runner images](https://github.com/actions/runner-images).

## Automated installation check

Each GitHub-hosted disposable macOS CI runner installs and launches both the ZIP and DMG through
the same fresh-profile check. For the DMG it verifies the Applications drag target,
copies the app out of the mounted image, and ejects it before launch. The check
then verifies the installed signature, launches through LaunchServices, and
confirms that the app remains running with a valid database, empty project
directory, and no recordings. Preferences and test data are reset before each
archive and restored after its process has stopped. This verifies first launch on both architectures.
Interactive microphone/system-audio permission prompts and a real call still
require a human check; CI does not grant those permissions.

## Updating and sharing

### Cloud connection checks (v0.3.1 and later)

For cloud setup, paste a provider key, select a Speechmatics region when applicable,
and choose **Save & test**. The key is saved only after a successful read-only
authentication check. Failed or cancelled replacement checks preserve the existing
key, and a concurrent change from another settings window is not overwritten.
Allow the provider to process audio separately, then make a short recording to
check end-to-end transcription. Authentication does not prove available credit or
model entitlement. Existing keys can be retested without replacing them.

The checks use [Deepgram's authentication endpoint](https://developers.deepgram.com/guides/fundamentals/authenticating)
and [Speechmatics' regional job-list authentication](https://docs.speechmatics.com/get-started/authentication).
They send no audio and do not create paid transcription jobs. The selected region
is part of Speechmatics verification and audio consent.

Pushing `main` does not start a hosted release workflow. A `vX.Y.Z` tag starts
the macOS release workflow, and a matching `win-vX.Y.Z` tag starts the Windows
release workflow. The macOS tag publishes installers only after both
architecture jobs pass; the Windows tag publishes its installer after its
verification job passes. Manual dispatches provide staging artifacts without
publishing a release. Redeploy the landing page with new versioned links
only after the public downloads are available. Existing release assets are
preserved; v0.3.0 installers do not contain the connection-check flow.

### Installing an update

Use **Settings → About & support → Check for updates / share Imba-Context** to open the
latest release. Share that public release link with colleagues. There is no
automatic background update installer. Quit Imba-Context, replace the app in Applications,
and reopen it. Audio, transcripts, built-in notes, and provider settings remain in
the user's Library/Keychain; they are never bundled into a release.

For the first meeting, join the call before choosing **Start recording →
Microphone + your meeting app**. If app audio fails, Imba-Context displays a microphone-only
warning and a retry action. The eight-second setup test checks your microphone
and, when enabled and supported, local recognition; it does not prove that remote
meeting audio is being captured. Permission prompts and live audio need checking
on the receiving Mac. On-device speech does not provide individual speaker labels
or automatic AI meeting summaries; those are optional integrations.

## Windows edition

The separate Windows preview is published under `win-v0.1.1`, preserving the macOS `v*` release series and latest-release links. Download the [Windows installer and portable ZIP](https://github.com/galdea/Hall-e/releases/tag/win-v0.1.1). It supports Windows 11 Intel/AMD x64 and bundles its runtime. See [Windows setup, limitations, packaging, and verification](../windows/README.md). The installer is currently unsigned; Windows security policy can still block installation.

The Windows version comes from `windows/Directory.Build.props`. A matching `win-vX.Y.Z` tag runs Core/service tests, packages a fresh payload, checks both downloadable checksums, installs/updates/uninstalls the app, and launches the extracted portable ZIP. Only a passing tag run publishes the Windows preview, without changing the macOS latest release. Tag and manual validation of the same commit share a concurrency group to avoid duplicate packaging.

### Landing-page download updates

After both platform releases are public, run `npm run update:downloads -- <mac-version> <windows-version>` from `website/`, substituting the versions that are actually published. It verifies both macOS installers, the Windows installer, and their checksum assets before atomically updating all native links, version labels, accessible labels, and Windows guide links. A failed check leaves the existing downloads untouched. `npm run deploy` repeats public availability checks before uploading the landing page.
