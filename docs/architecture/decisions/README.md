# Architecture decision records

Index of the ADRs in this repository. Each status below is copied from the ADR's
own status line; where an ADR has none, this index says so rather than guessing.
The ADRs themselves are the record — this file only lists them.

| # | Title | Status (as the ADR states it) |
|---|-------|-------------------------------|
| [0001](0001-deepgram-cloud-transcription.md) | Deepgram cloud transcription | Active since 2026-08-18; the dry run was performed against the live API. Keyterms remain untested and unused. |
| [0002](0002-openclaw-gemini-briefing.md) | OpenClaw Gemini meeting briefings | Historical decision — accepted and implemented locally, user-approved 2026-08-09; retired from Imba-Context on 2026-10-20. |
| [0003](0003-brief-rendering-and-design.md) | Corporate brief rendering and persistent project design | Accepted and implemented locally — user-approved 2026-08-09; historical execution remains gated by ADR 0004. |
| [0004](0004-backfill-and-whisper-removal.md) | Historical backfill and final Whisper removal | Executed 2026-08-18 — backfill reconciled 28/28 and Whisper fully removed. |
| [0005](0005-speechmatics-transcription-fallback.md) | Explicit Speechmatics transcription fallback | Accepted 2026-09-01 after independent review; implementation and live dry run pending. Marked a historical migration document in its own header. |
| [0006](0006-public-app-and-authorized-fallback.md) | Public app and authorized provider fallback | **No status line in the ADR**; it is dated 2026-09-08 and states that it supersedes ADR 0005's routing decision. |
| [0007](0007-private-account-deletion-and-agenda-paging.md) | Private account deletion and agenda paging | Accepted 2026-11-22 by the owner (deletion option B; agenda option B, extended to store large transcripts separately). Independent cross-provider review of the implementation is still due. |
| 0008 | Orbita as the Android interface | **Not on `main`** — on branch `feat/orbita-on-main` (`8d8ca3c`, PR #8), as `docs/architecture/decisions/0008-orbita-android-interface.md`. There: accepted by the owner with conditions; a cross-provider review of the implementation is still due. |
| 0009 | Cross-device projects and transcripts through the account service | **Not on `main`** — on branch `docs/adr-0009-0010` (`0fce48d`, PR #11). There: proposed, owner decisions recorded 2026-12-02; different-provider review still owed. |
| 0010 | Production account service | **Not on `main`** — on branch `docs/adr-0009-0010` (`0fce48d`, PR #11). There: proposed, owner decisions recorded 2026-12-02; its own open decisions are unanswered and stay at their recommended defaults. |
| [0011](0011-meeting-screen-recording.md) | Screen recording during a meeting, and telling an AI the video exists | **Not on `main`** — on branch `docs/adr-0011-meeting-screen-recording`. There: **Proposed**, revision 2, applying the owner's decisions of 2026-12-02 and the findings of the independent review of the same date; the different-provider review required by `AGENTS.md` is still owed. |

The PR numbers for 0008, 0009 and 0010 were supplied with the task that created
this index; they were not read from the repository. The branch SHAs were.

## Relationships the ADRs already state

- ADR 0006 supersedes the explicit-only routing decision in ADR 0005; ADR 0005's
  own header says automatic cross-provider fallback now follows ADR 0006.
- ADR 0002 records the OpenClaw/Gemini integration as retired from Imba-Context on
  2026-10-20, and ADR 0004 carries the same retirement notice for the reports it
  references. Neither is superseded by another ADR.
- ADR 0003 states that its historical execution remains gated by ADR 0004.
- ADR 0009 states that its Android part depends on ADR 0008 and PR #8 landing on
  `main` first. That is a dependency, not a supersession.

No other ADR listed above declares itself superseded or declares that it
supersedes another. ADRs 0001–0007 were read on `main`; 0008 was read at
`8d8ca3c` and 0009–0010 at `0fce48d`, and none of those three carries
supersession wording either.
