# Imba-Context

People should be able to record a meeting once, find its transcript on their devices and share only the project context they intended. Protect the original audio, private notes and access boundaries.

## Working together

- Start from the latest owner request. Check relevant original prompts, decisions and evidence before treating an older plan as current. Keep private meeting data and credentials out of logs and fixtures.
- Before editing, check Git status, linked worktrees, recent commits and relevant diffs across Codex, Claude Code and Antigravity. Preserve concurrent work. Check whether a fix already exists and test it before reimplementing it. A branch or a successful local test does not establish what's deployed.
- Leave the UI alone unless explicitly requested or clearly necessary for the requested behavior. If necessary, explain the blocker, isolate the smallest change, verify the affected flow and call it out. Report unrelated visual issues separately.
- When Claude and Codex supply competing versions of the same UI, compare them at the intended size. Implement the better-looking, clearer version, preserve working behavior and access controls from both, and verify the result. Keep the comparison limited to the overlap.
- For requested setup UI, design for people who use a computer without knowing technical terms. Lead with one concrete question and an example. Reuse authorized connections, explain suggestions and keep optional settings out of the main path. Keep recipient review, access scope and the final confirmation visible. Never invite, grant access or send audio to a provider merely because it was detected. Support mixed Spanish and English without requiring a language choice where the engine permits it.
- Reproduce the problem, simplify at the source and verify the smallest complete flow with realistic inputs and failure cases. Record what changed, what passed and what remains unverified. Keep unrelated fixes separate.
- On this Mac, start in `~/Documents/Imba-Context`. For local branch history and recovery, check `recovery-20261212/README.md` under the Git common directory (`git rev-parse --git-common-dir`) if present.

## iPhone verification

For changes that affect the iOS app or behavior shared with it, Codex, Gemini and Claude must run the relevant smoke checks on the owner's authorized physical iPhone whenever it is connected. Use the [iPhone QA checklist](ios/README.md#qa-en-un-iphone-físico) and coordinate one device-testing lane at a time. Verify the exact installed candidate before counting a result. Local Swift tests, simulator checks and an app launch are separate evidence; an unavailable phone, signing problem or unfinished interaction must be reported as not run, never as a pass. Keep Xcode installed on the development Mac; do not download a simulator just to substitute for device testing.

Prefer the already-paired iPhone over Wi-Fi; verify the real transport and readiness, and fall back to USB with the same authorized iPhone if needed. Use the Pixel 7 as the default Android test device, not the owner's primary personal Android. For web changes that affect iOS, test in Safari on the physical iPhone. Use both when the change affects both platforms. The Dec 16 device-test round belongs to Gemini in Antigravity, not Codex. Keep device identifiers and pairing details local and out of version control.

<!-- BEGIN MANAGED: github-actions-budget -->
## Verification and Actions spending

Owner decision 2026-09-30: read `docs/ci-policy.md` for the shared Codex, Claude Code and Antigravity policy. For routine task completion, select local checks from the changed behavior and affected dependencies, broaden when risk or failures require it, and reuse valid passing evidence for unchanged inputs. This replaces any blanket instruction to run a full suite after every small task. Full release/security/migration gates remain mandatory for the release candidate.

Routine main pushes and PRs do not require a hosted test run. One batch owner requests explicit hosted verification only when it serves a documented purpose within the owner-authorized budget. Leave all Actions budgets and limits as configured by the owner, preserve required release/security gates and protections, and inspect actual branch triggers before pushing older branches.
<!-- END MANAGED: github-actions-budget -->

<!-- BEGIN MANAGED: release-verification -->
## Faster, safe release verification

Owner adoption 2026-10-28: read `docs/release-verification-policy.md` with this repository's CI policy and release runbook before changing verification or requesting a release. One batch owner coordinates local evidence across coding agents. Preflight the exact clean candidate and complete batch baseline; preserve every release/security/browser/migration/backup gate, isolate parallel lanes, and require complete exact-revision evidence. Measure runner minutes as well as elapsed time. Routine work uses diff-appropriate local checks; hosted spending and deployment need their existing authorization. Use Actions only for necessary authorized work. Leave budgets, limits and Stop usage settings as configured by the owner.
<!-- END MANAGED: release-verification -->

## Model routing and independent review

Owner preference (2026-11-20): keep Dot on OpenAI. Assign repository implementation, multi-file fixes and explicitly requested UI work primarily to Claude Code (Opus 5.5, or Fable 5.2 when eligible), and long-context investigation or cross-file evidence to Gemini 4 Neon (or Hydrogen for bounded extraction/tests; earlier Gemini routes are retired). For independent technical review, use an eligible provider distinct from the author/candidate rather than two models from the same provider, and follow the quota-handoff rules without silently substituting a required separate-provider gate.
