> Historical migration document. Current public-release behavior is documented in [Current architecture](CURRENT_ARCHITECTURE.md). Automatic cross-provider fallback now follows ADR 0006.

# Imba-Context Project Profile

Status: Historical architecture snapshot through 2026-09-01; superseded as an
active implementation profile on 2026-10-20.

> **Retirement notice — 2026-10-20:** The previously approved and locally
> implemented OpenClaw/Gemini structured-report integration was retired from
> Imba-Context because it was unavailable and unreliable. Current Imba-Context releases
> have no automatic report or retry path and no OpenClaw activation/settings
> flow. This profile preserves the earlier approval and design history; do not
> use its OpenClaw implementation requirements as current work instructions.
> Historical briefing schemas and existing artifacts remain preserved. Generic
> configured AI-provider features and their separate consent remain independent.

## Verified facts

- Existing single-user macOS 14+ menu-bar/workspace application written in Swift and AppKit/SwiftUI.
- Swift Package Manager application with GRDB persistence and local session folders under Application Support.
- Primary workflows: calendar sync, meeting/call recording, durable transcription, Obsidian notes, project classification, and AI-assisted project context.
- Recordings, session state, transcripts, and retry checkpoints are locally persisted. The current product is local-first.
- The staged implementation adds Deepgram Nova-3 multilingual while retaining Whisper CLI, WhisperKit, and explicit Apple Speech until migration acceptance. Automatic selection uses Deepgram only when consent and a rotated Keychain credential are ready.
- Deepgram remains the automatic/default cloud transcription provider. Speechmatics Batch Melia 1 is approved as an explicit fallback engine the operator can select while Deepgram is unavailable, subject to an independently stored Keychain credential and provider-specific consent.
- Live historical inventory: 27 sessions, 27 actual transcription input M4As, 67,950 seconds (18.88 hours); all 27 active transcripts report `whisper-large-v3-turbo-cli`.
- The new durable briefing pipeline invokes a dedicated OpenClaw/Gemini agent, validates evidence-backed canonical JSON, and produces Markdown/PDF/Obsidian artifacts independently of transcription success.
- The configured OpenClaw model catalog exposes `github-copilot/gemini-3.1-pro`, `github-copilot/gemini-3-flash`, and `github-copilot/gemini-2.5-pro`.
- Projects can persist a validated, self-contained visual briefing profile copied from a repository or use the built-in profile.
- The working tree is extensively dirty and all existing changes are user-owned.

## Approved requirements

- Replace Whisper with Deepgram for historical and future recordings.
- Upload historical and future audio to Deepgram with a separate explicit cloud-audio consent and Model Improvement Program opt-out.
- Use Deepgram speaker diarization; preserve anonymous speaker IDs and identify people only from evidence.
- Re-transcribe and regenerate corporate briefings for all 27 historical sessions.
- After each future meeting ends: transcribe, analyze, produce Markdown and a one-page PDF (two pages only when necessary), update Obsidian, and surface status/failure.
- Briefings prioritize general objectives, individual tasks, owners, dates, decisions, risks, and next milestones.
- Uncertain ownership is `Unassigned`; owners and dates are never invented.
- Run report analysis through OpenClaw using Gemini models, not the full federation workflow.
- Import a small project-specific Imba-Context design profile from each project repository and persist a self-contained copy so repository deletion does not break rendering.
- Retain raw Deepgram responses, prior transcripts, canonical briefing JSON, Markdown, and PDF until manual deletion.
- Remove Imba-Context Whisper code, dependencies, app-owned models, and the global Homebrew `openai-whisper` and `whisper-cpp` installations after the migration gate passes.
- Keep Deepgram as the automatic/default engine and expose Speechmatics as an explicit fallback selection. Postpone automatic failover until the current Deepgram failure and its accepted/billable error semantics are verified.

## Classification

- Purpose/users: Gabriel's private meeting and project operating assistant; single primary user.
- Application type: application-first native desktop app; no web rendering boundary except local HTML used for deterministic PDF output.
- Authentication/roles/tenants: local single-user application; external provider credentials in macOS Keychain; no multi-tenancy.
- Data ownership: local audio and canonical artifacts owned by Gabriel; cloud processors receive scoped copies for transcription/analysis.
- Read/write/concurrency: low concurrency, mostly sequential writes; recording must never overlap heavy backfill work.
- Transactions: atomic per-session artifact promotion; no cross-session transaction required.
- Offline: recording and local artifact access remain available; transcription/report generation become network-dependent after final Whisper removal.
- Privacy/security: third-party meeting audio and transcript text are sensitive; separate audio/text consent, provider-specific audio consent, local subprocess-only OpenClaw invocation, least-privilege agent, and secret redaction are required. Gabriel is responsible for ensuring recording and cloud processing are lawful and that participants receive any notice or consent the meeting context requires; Imba-Context surfaces that responsibility at opt-in.
- Integrations: Deepgram prerecorded REST (primary), Speechmatics Batch REST (fallback), local OpenClaw Gateway/CLI, GitHub Copilot Gemini model through OpenClaw, Obsidian vault, Google Calendar.
- Deployment: locally signed macOS app installed under `/Applications`.
- Expected scale: low-volume single-user workload; 27 historical sessions and future meeting-by-meeting processing.
- Maintenance capacity: one developer/operator; architecture must remain single-process and inspectable.
- Project lifespan: ongoing personal work system.
- Likely twelve-month changes: additional projects/design profiles, more recordings, stronger speaker attribution, report template iteration, possible provider/model changes.

## Assumptions

- Nova-3 multilingual is appropriate for Spanish/English code-switching, subject to the A/B gate.
- Automatically generated PDF plus Markdown is the desired final artifact pair.
- `github-copilot/gemini-3.1-pro` remains available to OpenClaw; the model is an operational configuration, not a permanent content contract.
- Project repositories are available during initial design import but may later be deleted.
- US1 is the suggested Speechmatics region for the Chile-based operator, but the operator must explicitly select/confirm US1, EU1, or AU1 before consent is granted.

## Unknowns and reconsideration triggers

- Exact Deepgram accuracy relative to Whisper on this corpus remains unmeasured.
- Named voice recognition is not included; future biometric voice enrollment requires a separate privacy and security decision.
- Deepgram account credit/concurrency limits and first-invoice pricing must be confirmed during dry run.
- Speechmatics fallback accuracy, latency, account-level Model Training setting, US1 entitlement, and live error payloads remain unverified until a rotated key and representative dry run are available.
- The exact Deepgram failure currently affecting the operator is unknown; fallback eligibility remains deliberately narrower than “any error.”
- Reconsider if cloud terms, model pricing, accuracy, OpenClaw model availability, or privacy obligations materially change.

## Addendum 2026-12-11 — project invitations (ADR 0013, Proposed)

The profile above is historical and single-user. For ADR 0013 only, the following applies; the
full multi-user profile is ADR 0012's.

**Verified:** the account service (one Cloudflare Worker on D1) already stores project memberships
and email-bound, single-use invitations behind a flag; sign-in is gated by an operator-kept email
roster; the service sends only sign-in codes; Mac handles `halle://pair` only; Android has one
verified App Link on the account host; Windows has no accounts; there is no web session.

**Assumed:** small teams (≤ ~20), a handful of invitations per owner per week; the owner's intended
mail connection is Resend; a sending domain can be verified.

**Unknown:** sending domain and provider limits; the production host for invitation links; when
Android leaves the owner-only Play track and whether Mac builds get notarized; whether Windows
invitees matter in the first release; the product name shown to invitees; the owner's legal basis
for emailing non-users.

Classification delta: authentication changes (who may obtain a session); no new persistence,
service, queue or dependency; workflows add invite → email → link → join.
