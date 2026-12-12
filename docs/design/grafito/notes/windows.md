# Grafito on Windows (WPF) — implementation notes

Worktree `.claude/worktrees/design-grafito`, branch `design/grafito`.
Scope: the low-risk seam of `audit/windows-map.md` §8 items 1–6, plus the Windows copy fixes in
`audit/desktop-smells.md` (W1–W4, W6, W8, W9, W10, W11, W15 done; **W5 and the W14 autosave /
progress cuts are PARTIAL** — the XAML initial strings are gone, but `MainWindow.xaml.cs`, outside my
paths, writes them back on first use; see §4 and §7).

> **THE VISUAL RESULT IS UNVERIFIED.** WPF has no macOS runtime: the app was never built, run or seen.
> Nothing below is evidence that the window renders correctly — a bad resource key or template is a
> runtime `XamlParseException` that no local check here can catch. It needs the hosted `windows.yml`
> smoke job (`windows-2025`, `win-v*` tag or `workflow_dispatch`) or a Windows 11 machine.
> **No build, no test run, no CI dispatch, no git state change.**

## 1. Files changed

| File | Change |
|---|---|
| `windows/HallE.Windows/App.xaml` | Token values, two fill keys + a scrim key, radii, borders off |
| `windows/HallE.Windows/MainWindow.xaml` | Keys instead of inline hex, radii, borders off, copy cuts |
| `windows/HallE.Windows/SettingsWindow.xaml` | Same, plus the leakage paragraphs |
| `windows/HallE.Windows/UI/ProjectNameDialog.cs` | Deleted the help line and its grid row (W15) |
| `windows/IMPLEMENTATION-CONTRACT.md` | The one style sentence now points at `docs/design/grafito/GRAFITO.md` |

`windows/HallE.Windows/UI/UiModels.cs` was **not** changed: `desktop-smells.md:230` says its
`StatusLabel` is already right per Smell 3 (duration by default, a label only for exceptional states).

## 2. Palette — keys kept, values swapped

All 15 original keys survive (diffed against `git show HEAD:`, §5c), so no call site changed. Three
keys were added. Derived tones are marked: GRAFITO.md defines three surfaces and this window needs
five steps (window, card, raised, hover, selected).

| Key | Was | Now | Grafito role |
|---|---|---|---|
| `BackgroundBrush` | `#071A15` | `#33353A` | Fondo — window, bars, inset wells, **fields** |
| `PanelBrush` | `#0D251E` | `#43464D` | Superficie 1 — cards |
| `PanelRaisedBrush` | `#123228` | `#4A4D55` | **derived** — secondary buttons, dropdown popup |
| `PanelHoverBrush` | `#194236` | `#50545C` | Superficie 2 — hover |
| `MintBrush` | `#9AF7D5` | `#60A5FA` | Acento IMBA — caret, focus, selection, progress only |
| `MintDarkBrush` | `#123C31` | `#50545C` | Superficie 2 — activo / seleccionado |
| `PaperBrush` | *new* | `#F6F4F0` | Papel — primary button fill |
| `InkBrush` | *new* | `#1D1A17` | Tinta — primary button text |
| `TextBrush` | `#F3FFF9` | `#EEF0F3` | Texto |
| `MutedTextBrush` | `#A8BDB5` | `#C3C7CE` | Texto secundario |
| `BorderBrush` | `#28483E` | `#50545C` | near-tonal: the surviving 1px input outlines read as tone, not filet |
| `DangerBrush` | `#FFB2B2` | `#FF9B92` | Error sobre grafito |
| `DangerBackgroundBrush` | `#522525` | `#33353A` | no danger-surface token exists; Fondo gives 6.05:1 |
| `WarningBrush` | `#F4D58D` | `#EEF0F3` | "Aviso: texto `#eef0f3`… sin amarillo" |
| `ScrimBrush` | *new* | `#E633353A` | onboarding scrim (was inline `#E6071A15`, same 90% alpha) |

**Deviation from the map's "add one new key":** three were added (`PaperBrush`, `InkBrush`,
`ScrimBrush`), because item 3 of the same list asks for every inline hex to become a key, and the
primary button needs both a fill and a text colour.

**One mapping judgement:** `TextBox`, `PasswordBox` and `ComboBox` fills moved to `BackgroundBrush`
rather than `PanelRaisedBrush`. Raised-on-card is 1.12:1 — a field you cannot see. Recessed is 1.30:1,
still weak (see §6) but the conventional and more legible direction. Secondary buttons keep the raised
tone.

## 3. Depth by tone, radii

- `CardBorder`: `BorderThickness` 1 → **0**, `CornerRadius` 12 → **28**, `BorderBrush` setter removed.
- Header and status bars (`MainWindow.xaml`), header and footer bars (`SettingsWindow.xaml`): 1px rules
  gone, bars are `BackgroundBrush`, flush with the window.
- Nested bordered boxes became borderless tonal fichas at radius **16**: the all-computer-audio warning
  (`PanelHoverBrush`), the player well and the speech-models well (`BackgroundBrush`, inset).
- Radii: Button `8` → **19** (pill = half of `MinHeight` 38); ComboBox field and popup `5` → **14**;
  `TabItem` `6,6,0,0` → **14,14,0,0**; library row `8` → **16**; `ComboBoxItem` gained **10**.
- Tabs: selected is now tone + SemiBold instead of blue text on a mint ring — blue on a raised surface
  would have failed the gate. The accent is now only the keyboard-focus ring. `TabControl`
  `BorderThickness` 0; `ProgressBar` `BorderThickness` 0.
- ComboBox popup `Padding="5"` and `PART_EditableTextBox` `Background="Transparent"`, so a square child
  fill cannot poke out of the 14px corners (a WPF `Border` does not clip children to its radius).

## 4. Strings changed or removed (old → new)

`MainWindow.xaml`
1. `"Windows Preview"` badge (pill + text) → **removed** (W1). The window `Title`
   `"Imba-Context — Windows Preview"` was **kept** deliberately: `IMPLEMENTATION-CONTRACT.md:19` still
   requires the preview status to be stated.
2. `"Local-first meeting capture and library"` → **removed** (W2).
3. `"Microphone only is the default. Imba-Context never starts capture on launch."` → **removed** (W4).
4. `RecordingStateTextBlock` initial `"Ready"` → `""` (W5 — **partial**: only the XAML initial value;
   the code-behind "Ready…" family at `MainWindow.xaml.cs:118, 140, 579, 1115` is outside my paths).
5. `"+ Project"` → `"New project"` (W14).
6. `"Selected meeting"` eyebrow → **removed**; the date line grew 13 → 16 (W6).
7. `"Transcribe / retry"` → `"Transcribe"` (W14).
8. `TranscriptionProgressTextBlock` initial `"No transcription running"` → `""` (**partial**:
   `MainWindow.xaml.cs:977` writes the sentence back after a run).
9. `NotesAutosaveTextBlock` initial `"Notes autosave locally"` → `""` (W14 — **partial**:
   `MainWindow.xaml.cs:273` writes it back on the first keystroke).
10. `StatusTextBlock` initial `"Ready"` → `""` (W5 — **partial**, same code-behind re-sets).
11. `"Windows 0.1 preview · Local recording and notes work without cloud APIs"` → **removed** (W3).
12. Onboarding (W9): `"Welcome to Imba-Context for Windows"` → `"Imba-Context for Windows"`; the scope paragraph →
    `"Record meetings, keep them in a local library and transcribe them when you ask."`; the
    `"Private by default"` box and its paragraph → **removed**; the duplicated all-computer-audio
    warning → **removed** (the real one stays where the option is chosen); the Deepgram/Speechmatics
    paragraph → **removed**; `"Continue with microphone default"` → `"Continue"` (not "Start", which in
    a recorder reads as "start recording"). Card width 610 → 520.

`SettingsWindow.xaml`
13. `"Local speech is optional. Cloud providers are used only after a validated key and explicit provider consent."` → **removed** (W10).
14. `"Recording and notes do not depend on transcription and work without API keys."` → **removed** (W10).
15. `"Installed Windows local speech models"` → `"Installed Windows speech models"`.
16. `"Save & test checks authentication only. It does not upload meeting audio. The key is saved with Windows user-level protected storage only after validation succeeds."` → `"Checks the key without uploading audio."` (W10).
17. `"Choose the processing region before validation. Imba-Context preserves a saved remote job ID so retry can resume polling instead of duplicating an upload."` → `"Choose the processing region before validation."` (W10).
18. `"Windows preview scope: meeting capture, projects, local search, notes, playback and optional transcription. Imba-Context does not claim complete macOS feature parity in this edition."` →
    `"This Windows preview covers meeting capture, projects, local search, notes, playback and optional transcription. Advanced macOS integrations are not included."`, and its bordered box became plain text.
    **Deviation:** W10 says delete this line. It was kept (shortened) because the contract requires the
    preview-status and missing-Mac-integrations statement, and after W1/W2/W3/W9 this is the only
    durable in-app place left for it.
19. `SettingsStatusTextBlock` initial `"Keys are never stored in Imba-Context settings.json."` → `""` (W10).

`UI/ProjectNameDialog.cs`
20. `"Projects keep related meetings together in your local library."` → **removed** (W15); the grid
    lost the row that held it. The window height stays 220 (the star row absorbs the slack; shrinking
    it blind risks clipping the Create button).

**Kept deliberately** (contract / privacy, not cleanup): the all-computer-audio warning text at the
capture option, both consent checkboxes, the Speechmatics training-disabled confirmation, the
recording-permissions paragraph, and every `AutomationProperties.Name`.

**No test or doc pins any of these strings.** `grep -rnF` over the worktree found each one only in the
source file it lives in, plus the two code-behind copies in §7. `windows/README.md` describes the
all-computer-audio behaviour in its "First meeting" section, but no doc requires a *first-run in-app*
disclosure; `grep -rniE "first run|first-run|welcome|onboarding|mint"` over `PRIVACY.md`, `windows/`
and `docs/` (excluding `docs/design/grafito`) returned only macOS and Android hits.
`windows/README.md:1,16` still says "preview 0.1.1" and describes the old copy in places — it was not
edited (outside my paths); the Grafito change does not contradict it.

## 5. Checks run (all local, on this Mac)

**Tree state**
```
$ git rev-parse --short HEAD
c2b262a
$ git status --short -- windows docs/design/grafito/notes
 M windows/HallE.Windows/App.xaml
 M windows/HallE.Windows/MainWindow.xaml
 M windows/HallE.Windows/SettingsWindow.xaml
 M windows/HallE.Windows/UI/ProjectNameDialog.cs
 M windows/IMPLEMENTATION-CONTRACT.md
?? docs/design/grafito/notes/
```
The worktree also carries another agent's Android changes, which I did not touch.

**a. XAML well-formedness**
```
$ cd .../windows/HallE.Windows && for f in App.xaml MainWindow.xaml SettingsWindow.xaml; do xmllint --noout "$f" && echo "OK $f"; done
OK App.xaml
OK MainWindow.xaml
OK SettingsWindow.xaml
```

**b. Resource keys** — `check_resources.py` (source in the appendix). It parses `x:Key` out of
`App.xaml`, then collects every `{StaticResource …}` / `{DynamicResource …}` in all `*.xaml` and every
string literal on a line containing `FindResource` or `Resources[` in all `*.cs` (so the
`FindResource(x ? "A" : "B")` ternaries at `SettingsWindow.xaml.cs:83,330` and `MainWindow.xaml.cs:1277`
are covered); `{x:Type …}` is skipped. It also fails a reference that appears *before* its definition
line inside `App.xaml`, which `StaticResource` cannot resolve.
```
$ python3 -I check_resources.py .../windows/HallE.Windows
Defined keys in App.xaml (18):
  line   7  BackgroundBrush        line  16  MutedTextBrush
  line   8  PanelBrush             line  17  BorderBrush
  line   9  PanelRaisedBrush       line  18  DangerBrush
  line  10  PanelHoverBrush        line  19  DangerBackgroundBrush
  line  11  MintBrush              line  20  WarningBrush
  line  12  MintDarkBrush          line  21  ScrimBrush
  line  13  PaperBrush             line  76  SecondaryButton
  line  14  InkBrush               line  82  DangerButton
  line  15  TextBrush              line 279  CardBorder

Referenced keys (18 distinct):
  BackgroundBrush          11 use(s)  first App.xaml:24
  BorderBrush               5 use(s)  first App.xaml:79
  CardBorder                8 use(s)  first MainWindow.xaml:52
  DangerBackgroundBrush     1 use(s)  first App.xaml:84
  DangerBrush               5 use(s)  first App.xaml:83
  DangerButton              4 use(s)  first MainWindow.xaml:182
  InkBrush                  1 use(s)  first App.xaml:39
  MintBrush                 7 use(s)  first App.xaml:65
  MintDarkBrush             3 use(s)  first App.xaml:187
  MutedTextBrush           31 use(s)  first MainWindow.xaml:83
  PanelBrush                2 use(s)  first App.xaml:234
  PanelHoverBrush           4 use(s)  first App.xaml:184
  PanelRaisedBrush          4 use(s)  first App.xaml:78
  PaperBrush                1 use(s)  first App.xaml:40
  ScrimBrush                1 use(s)  first MainWindow.xaml:306
  SecondaryButton          15 use(s)  first MainWindow.xaml:38
  TextBrush                13 use(s)  first App.xaml:25
  WarningBrush              2 use(s)  first MainWindow.xaml:165

Defined but unreferenced: none

Problems: none          (exit 0 — nothing missing, nothing forward-referenced)
```

**c. Nothing the code-behind or the gate binds to was renamed**
```
$ diff <(git show HEAD:windows/HallE.Windows/App.xaml | grep -oE 'x:Key="[^"]+"' | sort) \
       <(grep -oE 'x:Key="[^"]+"' windows/HallE.Windows/App.xaml | sort)
6a7
> x:Key="InkBrush"
12a14,15
> x:Key="PaperBrush"
> x:Key="ScrimBrush"
          (exactly three additions, zero removals, zero renames)

$ for f in App.xaml MainWindow.xaml SettingsWindow.xaml; do
    diff <(git show HEAD:windows/HallE.Windows/$f | grep -oE 'x:Name="[^"]+"' | sort) <(grep -oE 'x:Name="[^"]+"' $f | sort)
    diff <(git show HEAD:... | grep -oE '(Click|Checked|Unchecked|SelectionChanged|TextChanged|Loaded|Closing)="[^"]+"' | sort) <(grep -oE ... | sort)
  done
App.xaml:            x:Name identical, handlers identical
MainWindow.xaml:     x:Name identical, handlers identical
SettingsWindow.xaml: x:Name identical, handlers identical
```
Template part names `Border` (`App.xaml:50`) and `TabBorder` (`App.xaml:241`) are intact and still
match `MainWindow.SmokeChecks.cs:52,66`. The literal `"Imba-Context"` `TextBlock` is still in the header.
Every smoke-checked `Content` / `Header` is still a plain string.

**d. No inline hex left**
```
$ grep -nE '"#[0-9A-Fa-f]{3,8}"' App.xaml MainWindow.xaml SettingsWindow.xaml | grep -v 'x:Key='
(no output)
```

**e. Contrast** — `check_contrast.py` (source in the appendix) uses the *same* formula as
`MainWindow.SmokeChecks.cs` (sRGB linearisation, `0.2126/0.7152/0.0722`, `(L1+.05)/(L2+.05)`), with the
hex parsed out of the edited `App.xaml` rather than retyped. Text pairs are held to 4.5 (WCAG 1.4.3),
non-text pairs to 3.0 (WCAG 1.4.11). Verbatim:
```
== GATED BY MainWindow.SmokeChecks.cs (needs 4.5) ==
  PASS  10.75:1 (needs 4.5)  #EEF0F3  on #33353A   label 'Imba-Context' vs Window.Background
  PASS  15.77:1 (needs 4.5)  #1D1A17  on #F6F4F0   TranscribeButton (default Button)
  PASS   7.41:1 (needs 4.5)  #EEF0F3  on #4A4D55   OpenLibraryButton (SecondaryButton)
  PASS   6.05:1 (needs 4.5)  #FF9B92  on #33353A   DeleteAudioButton (DangerButton)
  PASS   8.28:1 (needs 4.5)  #EEF0F3  on #43464D   tab header, unselected
  PASS   6.66:1 (needs 4.5)  #EEF0F3  on #50545C   tab header, selected
  PASS   6.66:1 (needs 4.5)  #EEF0F3  on #50545C   tab header, hover (not gated state, same brushes)

== NOT GATED ==
  PASS   7.24:1 (needs 4.5)  #C3C7CE  on #33353A   muted text on window/bars/wells
  PASS   5.57:1 (needs 4.5)  #C3C7CE  on #43464D   muted text on a card
  PASS   4.98:1 (needs 4.5)  #C3C7CE  on #4A4D55   muted text on a secondary button / popup
  PASS  10.75:1 (needs 4.5)  #EEF0F3  on #33353A   text typed in a field (field = window tone)
  FAIL   4.48:1 (needs 4.5)  #C3C7CE  on #50545C   muted text on a selected or hovered list row
  PASS   8.28:1 (needs 4.5)  #EEF0F3  on #43464D   body text on a card
  PASS   7.41:1 (needs 4.5)  #EEF0F3  on #4A4D55   body text on an input
  PASS   6.66:1 (needs 4.5)  #EEF0F3  on #50545C   warning text in the all-audio box (surface 2)
  PASS   4.66:1 (needs 4.5)  #FF9B92  on #43464D   danger text on a card (transcription error)
  PASS   6.05:1 (needs 4.5)  #FF9B92  on #33353A   danger text on the status bar / wells
  PASS   3.33:1 (needs 3.0)  #60A5FA  on #4A4D55   accent focus ring on a dark button (non-text)
  FAIL   2.31:1 (needs 3.0)  #60A5FA  on #F6F4F0   accent focus ring on the paper button (non-text)
  PASS   3.33:1 (needs 3.0)  #60A5FA  on #4A4D55   accent progress fill on its track (non-text)
  FAIL   1.30:1 (needs 3.0)  #33353A  on #43464D   field fill against a card (non-text)
  FAIL   1.62:1 (needs 3.0)  #50545C  on #33353A   field outline against the field (non-text)
  FAIL   1.12:1 (needs 3.0)  #4A4D55  on #43464D   secondary-button fill against a card (non-text)

== opacity (smoke check requires alpha 255 on gated brushes) ==
  BackgroundBrush #33353A opaque    MintDarkBrush   #50545C opaque
  DangerBackgroundBrush #33353A opaque    PanelBrush #43464D opaque
  DangerBrush     #FF9B92 opaque    PanelHoverBrush #50545C opaque
  InkBrush        #1D1A17 opaque    PanelRaisedBrush #4A4D55 opaque
  PaperBrush      #F6F4F0 opaque    TextBrush       #EEF0F3 opaque

gated failures: 0
```
The contrast table in `audit/windows-map.md` §5 was **not** reused: it was computed on
`#313338/#3d4046/#484b52/#bfc3ca`, which are not the GRAFITO.md tokens.

**f. Not run, on purpose:** `dotnet build`, `HallE.Core.Tests`, `HallE.Windows.Tests`, `package.ps1`,
`smoke-install.ps1`, any hosted dispatch. No Core or service code changed, and a build would write
`obj/` and `bin/` into a worktree other agents are using. `HallE.Windows.Tests` throws
`PlatformNotSupportedException` off Windows anyway (`Program.cs:7`).

## 6. Known shortfalls (none of them gated)

1. **`#C3C7CE` on `#50545C` = 4.48:1** — secondary text (project, date, status) on a selected or
   hovered library row, 0.02 under AA. This is GRAFITO's own "texto secundario on Superficie 2"
   pairing, so I did not invent a lighter grey. **UNVERIFIED whether this colour even renders:**
   `ListBoxItem` has no custom `ControlTemplate` here, and the default WPF theme template may set its
   inner border by `TargetName`, which would override the style trigger with the system highlight. Must
   be looked at on Windows; if the system highlight wins, the row selection colour is not Grafito at all.
2. **Focus ring `#60A5FA` on the paper button = 2.31:1**, under the 3:1 of WCAG 1.4.11. One
   `ControlTemplate` serves all three button styles, so one ring colour cannot clear 3:1 on both paper
   and grafito; fixing it properly means per-style templates, which this seam forbids. It is still
   better than `main`, where the ring was `White` on mint — **1.26:1**, computed with the same formula.
3. **Surface separation is inherently low in Grafito**: field on card 1.30:1, its outline 1.62:1,
   secondary button on card 1.12:1 — all under the 3:1 that WCAG 1.4.11 asks of component boundaries.
   This follows from "profundidad por tono" with three close greys; it is a system-level owner
   decision, not something to patch per control. **First thing to judge on a real screen:** whether
   fields and secondary buttons are discernible on a card.

## 7. Left undone / outside my paths

- **Code-behind re-sets three of the strings I emptied** — they reappear after first use:
  `MainWindow.xaml.cs:273` `"Notes autosave locally"`, `:977` `"No transcription running"`, and the
  `"Ready…"` family at `:579`, `:118`, `:140`, `:1115` (W5, W14).
- **W13 "safely" tic** — `MainWindow.xaml.cs:470, 533, 895, 965, 1160, 1189`.
- **W14 retry label** — switching `TranscribeButton` to `"Retry"` after a failure is code-behind.
- **W12 jargon** — `SettingsWindow.xaml.cs:81` (`"SAPI"`), `:158`, `:279-280`. The consent checkbox
  wording (`SettingsWindow.xaml:69, 98, 101`) was left exactly as it is: it is consent copy mandated by
  `IMPLEMENTATION-CONTRACT.md:19`, so rewording it is an owner decision, not a cleanup.
- **W7 micro-labels** ("Title", "Project", "Microphone", "Capture", "Input level", …) kept: placeholders
  or chips need new `ControlTemplate`s.
- **W8/W11 remaining structure**: Settings still stacks four card surfaces, now borderless.
- **Square corners remain** on `TextBox`, `PasswordBox`, `CheckBox`, `RadioButton`, `ProgressBar`,
  `ScrollBar`, and on the library-row selection (`ListBoxItem` uses the default template, so the
  radius 16 on the row's own `Border` is currently inert). These need `ControlTemplate`s with parts
  such as `PART_ContentHost`, `PART_Track`, `PART_Indicator` — the highest blind-edit risk, and
  explicitly out of this seam.
- **Fonts** not added: `App.xaml:26` is still `Segoe UI`. WPF needs static TTF/OTF, not the prototype's
  variable WOFF2, plus an OFL notice path in the Windows package (`package.ps1` ships `LICENSE` only).
- **IMBA wordmark and its draw/undraw loop** not ported: the gate requires a literal `"Imba-Context"`
  `TextBlock`, and the mark is a `Path` + `Storyboard` port. `Assets/imba-context.png` / `.ico` untouched.
- **`MessageBox` dialogs and the title bar** stay system-styled (out of scope per GRAFITO.md).
- No product rename, no bundle id, no legal or store file touched.

## 8. What a reviewer should check on Windows

That the window parses at all; the pill buttons at the real 38px height; whether fields and secondary
buttons are visible on a card (§6.3); the library-row selection colour (§6.1); the 14px ComboBox
corners against its popup and the editable language combo; the tab strip against the now borderless
`TabControl`; the `ProgressBar` with `BorderThickness` 0; the warning ficha; the onboarding overlay
(hidden in smoke mode, `MainWindow.xaml.cs:106`); `SettingsWindow`; `ProjectNameDialog`; and hover,
focus and disabled states — none of which the smoke screenshot shows.

## Appendix — the two check scripts

Both were run from `<scratch>` (ephemeral session scratchpad,
so they are reproduced here in full).

### `check_resources.py`
```python
#!/usr/bin/env python3
"""Cross-check every resource key referenced in the Windows WPF app against the
keys defined in App.xaml: existence, and definition before first use."""
import re
import sys
import pathlib

root = pathlib.Path(sys.argv[1])
app = root / "App.xaml"
app_lines = app.read_text().splitlines()

# Definitions: x:Key="..." in App.xaml (brushes and named styles).
defs = {}
for i, line in enumerate(app_lines, 1):
    for m in re.finditer(r'x:Key="([^"]+)"', line):
        defs[m.group(1)] = i

print("Defined keys in App.xaml (%d):" % len(defs))
for k, v in sorted(defs.items(), key=lambda kv: kv[1]):
    print("  line %3d  %s" % (v, k))

files = sorted(list(root.glob("*.xaml")) + list(root.glob("**/*.cs")))
problems = []
uses = {}
for f in files:
    for i, line in enumerate(f.read_text().splitlines(), 1):
        refs = []
        # {StaticResource Key} / {DynamicResource Key}, skipping {x:Type ...}
        for m in re.finditer(r'\{(?:Static|Dynamic)Resource\s+([^{}\s]+)\s*\}', line):
            refs.append(m.group(1))
        # FindResource("Key") / Resources["Key"] - every string literal on the line
        if "FindResource" in line or "Resources[" in line:
            refs.extend(re.findall(r'"([^"]+)"', line))
        for key in refs:
            uses.setdefault(key, []).append((f.relative_to(root), i))
            if key not in defs:
                problems.append("MISSING  %s:%d -> %s" % (f.relative_to(root), i, key))
            elif f.name == "App.xaml" and defs[key] >= i:
                problems.append("FORWARD  %s:%d -> %s (defined line %d)"
                                % (f.relative_to(root), i, key, defs[key]))

print("\nReferenced keys (%d distinct):" % len(uses))
for k in sorted(uses):
    print("  %-24s %2d use(s)  first %s:%d" % (k, len(uses[k]), uses[k][0][0], uses[k][0][1]))

unused = sorted(set(defs) - set(uses))
print("\nDefined but unreferenced: %s" % (", ".join(unused) if unused else "none"))
print("\nProblems: %s" % (len(problems) or "none"))
for p in problems:
    print("  " + p)
sys.exit(1 if problems else 0)
```

### `check_contrast.py`
```python
#!/usr/bin/env python3
"""WCAG contrast for the Windows Grafito palette, using the same formula as
MainWindow.SmokeChecks.cs (SmokeLuminance + (L1+.05)/(L2+.05)).
Values are parsed out of App.xaml, not retyped."""
import re
import sys
import pathlib

app = pathlib.Path(sys.argv[1])
brushes = dict(re.findall(r'<SolidColorBrush x:Key="([^"]+)" Color="(#[0-9A-Fa-f]+)" />',
                          app.read_text()))


def lin(c):
    v = c / 255.0
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def lum(h):
    h = h.lstrip("#")
    if len(h) == 8:          # AARRGGBB
        h = h[2:]
    r, g, b = (int(h[i:i + 2], 16) for i in (0, 2, 4))
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)


def ratio(fg, bg):
    a, b = lum(brushes[fg]), lum(brushes[bg])
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)


def opaque(key):
    h = brushes[key].lstrip("#")
    return len(h) == 6 or (len(h) == 8 and h[:2].upper() == "FF")


# (what the smoke check measures, foreground key, surface key)
gated = [
    ("label 'Imba-Context' vs Window.Background", "TextBrush", "BackgroundBrush"),
    ("TranscribeButton (default Button)", "InkBrush", "PaperBrush"),
    ("OpenLibraryButton (SecondaryButton)", "TextBrush", "PanelRaisedBrush"),
    ("DeleteAudioButton (DangerButton)", "DangerBrush", "DangerBackgroundBrush"),
    ("tab header, unselected", "TextBrush", "PanelBrush"),
    ("tab header, selected", "TextBrush", "MintDarkBrush"),
    ("tab header, hover (not gated state, same brushes)", "TextBrush", "PanelHoverBrush"),
]

# text pairs need 4.5 (WCAG 1.4.3); non-text UI parts need 3.0 (WCAG 1.4.11)
other = [
    ("muted text on window/bars/wells", "MutedTextBrush", "BackgroundBrush", 4.5),
    ("muted text on a card", "MutedTextBrush", "PanelBrush", 4.5),
    ("muted text on a secondary button / popup", "MutedTextBrush", "PanelRaisedBrush", 4.5),
    ("text typed in a field (field = window tone)", "TextBrush", "BackgroundBrush", 4.5),
    ("muted text on a selected or hovered list row", "MutedTextBrush", "PanelHoverBrush", 4.5),
    ("body text on a card", "TextBrush", "PanelBrush", 4.5),
    ("body text on an input", "TextBrush", "PanelRaisedBrush", 4.5),
    ("warning text in the all-audio box (surface 2)", "WarningBrush", "PanelHoverBrush", 4.5),
    ("danger text on a card (transcription error)", "DangerBrush", "PanelBrush", 4.5),
    ("danger text on the status bar / wells", "DangerBrush", "BackgroundBrush", 4.5),
    ("accent focus ring on a dark button (non-text)", "MintBrush", "PanelRaisedBrush", 3.0),
    ("accent focus ring on the paper button (non-text)", "MintBrush", "PaperBrush", 3.0),
    ("accent progress fill on its track (non-text)", "MintBrush", "PanelRaisedBrush", 3.0),
    ("field fill against a card (non-text)", "BackgroundBrush", "PanelBrush", 3.0),
    ("field outline against the field (non-text)", "BorderBrush", "BackgroundBrush", 3.0),
    ("secondary-button fill against a card (non-text)", "PanelRaisedBrush", "PanelBrush", 3.0),
]

fail = 0
for title, rows in (("GATED BY MainWindow.SmokeChecks.cs (needs 4.5)", [r + (4.5,) for r in gated]),
                    ("NOT GATED", other)):
    print("\n== %s ==" % title)
    for label, fg, bg, need in rows:
        r = ratio(fg, bg)
        ok = r >= need
        if not ok and "GATED BY" in title:
            fail += 1
        print("  %-5s %5.2f:1 (needs %.1f)  %-8s on %-8s  %s"
              % ("PASS" if ok else "FAIL", r, need, brushes[fg], brushes[bg], label))

print("\n== opacity (smoke check requires alpha 255 on gated brushes) ==")
for key in sorted({k for _, f, b in gated for k in (f, b)}):
    state = "opaque" if opaque(key) else "TRANSLUCENT"
    print("  %-22s %-10s %s" % (key, brushes[key], state))
    if state != "opaque":
        fail += 1

print("\ngated failures: %d" % fail)
sys.exit(1 if fail else 0)
```

---

## 9. Second pass — independent re-verification of the finished edits

Re-ran every local check against the edited tree, from scratch, and re-read the diff hunk by hunk.
Tree state unchanged: `HEAD c2b262a`, the same five modified files, nothing staged, no git command
that writes. **The visual result is still UNVERIFIED** — nothing below renders a pixel of WPF.

**a. Well-formedness** — `xmllint --noout App.xaml MainWindow.xaml SettingsWindow.xaml`: all three OK.

**b. Resource keys** — `check_resources.py` (appendix, unmodified) re-run verbatim: 18 keys defined,
18 distinct keys referenced, **"Defined but unreferenced: none"**, **"Problems: none"**, exit 0. The
forward-reference arm matters here and is clean: `InkBrush`/`PaperBrush` are defined at lines 13–14 and
first used at 39–40; `SecondaryButton` (76) and `DangerButton` (82) reference brushes defined above them.
(A quick throwaway regex that omitted the `FindResource(cond ? "A" : "B")` ternaries under-counted
`MutedTextBrush` 28, `DangerBrush` 3, `WarningBrush` 1; the appendix script's line-literal arm is the
one to trust — 31 / 5 / 2. No key was missing under either.)

**c. Smoke-gate contrast, recomputed from the edited `App.xaml`** with the formula transcribed from
`MainWindow.SmokeChecks.cs:87-101`:

| gated pair | ratio | source |
|---|---|---|
| `#EEF0F3` on `#33353A` — "Imba-Context" label vs `Window.Background` | 10.75:1 | `MainWindow.xaml:35`, implicit `Window` style |
| `#1D1A17` on `#F6F4F0` — `TranscribeButton` (default `Button`) | 15.77:1 | `App.xaml:39-40` |
| `#EEF0F3` on `#4A4D55` — `OpenLibraryButton` (`SecondaryButton`) | 7.41:1 | `App.xaml:77-78` |
| `#FF9B92` on `#33353A` — `DeleteAudioButton` (`DangerButton`) | 6.05:1 | `App.xaml:83-84` |
| `#EEF0F3` on `#43464D` — tab header, unselected | 8.28:1 | `App.xaml:233-234` |
| `#EEF0F3` on `#50545C` — tab header, selected | 6.66:1 | `App.xaml:257` |
| `#EEF0F3` on `#50545C` — tab header, hovered (not gated) | 6.66:1 | `App.xaml:254` |

Minimum of the gated set **6.05:1** against the gate's 4.5. Every gated brush is an opaque
`SolidColorBrush` (no `#AA……` value among them; the only alpha value in the dictionary is `ScrimBrush`
`#E633353A`, used solely on the onboarding scrim, which the gate never reads — the overlay is hidden in
smoke mode, `MainWindow.xaml.cs:106`). Matches §5e exactly.

**d. Nothing the gate or the code-behind binds to moved** (re-diffed against `HEAD`):
`x:Name` sets identical in all three XAML files; event-handler attributes identical; `x:Key` set differs
by exactly three additions and zero removals/renames; template part names `Border` (`App.xaml:50`) and
`TabBorder` (`App.xaml:241`) present; `<ControlTemplate` count unchanged at **9** in `App.xaml`
(so no template was added — the seam forbids it); `Content`/`Header` of `TranscribeButton`,
`OpenLibraryButton`, `DeleteAudioButton` and both `TabItem`s are still plain strings; the literal
`"Imba-Context"` `TextBlock` is still in the header.

**e. No string the edits removed is pinned anywhere.** `grep -rn` over `windows/` and `.github/` for
"Transcribe / retry", "+ Project", "Notes autosave locally", "No transcription running",
"Windows Preview", "Local-first meeting capture…", "Projects keep related…", "Welcome to Imba-Context",
"Continue with microphone default", "never stored in Imba-Context settings.json",
"Installed Windows local speech models" returns only: `MainWindow.xaml.cs:273` and `:977` (the two
code-behind re-sets already listed in §7) and the window `Title` at `MainWindow.xaml:8`. No test,
workflow, installer script or doc pins any of them.

Then I grepped the five emptied `TextBlock` names across the code-behind and read every hit that is
not a `.Text =` / `.Foreground =` assignment. There are exactly four, and none of them changes
behaviour from an empty initial value:
- `MainWindow.xaml.cs:838` `ShowStatus(TranscriptionProgressTextBlock.Text)` — reads back the value
  assigned on the line directly above it.
- `MainWindow.xaml.cs:976` `…Text.Contains("Cancelling", OrdinalIgnoreCase)` — `""` and the old
  `"No transcription running"` both fail the test identically.
- `SettingsWindow.xaml.cs:168` and `:203` `SetCloudOperationState(false, SettingsStatusTextBlock.Text)`
  — a restore of whatever message the handler just put there; only the string displayed differs, and by
  then it is an operation result, not the deleted sentence.
No `.Text`/`.Content`/`.Header` is ever compared against a literal anywhere in the code-behind, so no
control flow depends on the copy I cut. **Reasoned from reading, not from running.**

**f. `ProjectNameDialog.cs` re-read in full** (not just the hunk): no orphaned `help` variable, the
grid is three rows with children at 0 / 1 / 2, and `using System.Windows.Media;` is still needed for the
`(Brush)` casts at lines 23–24. It should still compile; **not compiled** (see §5f).

**g. Accent discipline** — `grep -rn MintBrush`: the blue is used only as caret, selection, the three
keyboard-focus rings and the `ProgressBar` fill. It is never paragraph or label text, per GRAFITO.md.

**h. Layout touches that go with the copy cuts** (not listed in §3, listed here for completeness, all
in `MainWindow.xaml` / `SettingsWindow.xaml`): where a two-line `StackPanel` lost its second line, the
surviving `TextBlock` took `VerticalAlignment="Center"` so it stays centred in the row it shares —
the `"Imba-Context"` header label, `OpenLibraryButton` and `SettingsButton` (both now centred in the 68px
header strip instead of stretching), `"New recording"`, and `SelectedMeetingDateTextBlock`. The status
bar lost its two `ColumnDefinitions` with the right-hand build label. The two tonal fichas went from
`Padding="11"` to `14` (radius 16 needs more inset), the onboarding card from `Width="610"` to `520`,
and the Settings scope sentence lost its box and took `Margin="18,4,18,0"` to line up with the cards.
Each is a single attribute on an element that already existed; none adds or removes a control.

### Deviation that a reviewer should rule on

**`PanelRaisedBrush #4A4D55` is not a Grafito token.** The prototype
(`prototype/index.html:13-24`) defines `--bg #33353a`, `--bg-2 #3b3e44`, `--sur-1 #43464d`,
`--sur-2 #50545c` and no step between sur-1 and sur-2, because it is one phone screen with chips on the
background. This window nests secondary buttons, the combo popup and the progress track **on top of a
sur-1 card**, which needs a fifth step. I checked the alternative and did not take it: setting
`PanelRaisedBrush` to `--sur-2 #50545C` collapses `ComboBoxItem` default, highlighted
(`PanelHoverBrush`) and selected (`MintDarkBrush`) into one colour, so the dropdown loses both its
hover and its selection feedback, and the accent on the progress track falls from 3.33:1 to **2.99:1**
against its own track, i.e. under the 3:1 of WCAG 1.4.11 (computed here with the gate's formula:
`#60A5FA` on `#4A4D55` = 3.33, on `#50545C` = 2.99). Keeping the derived tone preserves state
feedback and the one non-text ratio that currently clears 3:1; it is the single
invented value in the palette and the first thing to confirm or overrule on a real screen.

### Also still true

- Nothing under `Sources/` (the macOS Swift app) was touched: GRAFITO.md:53 keeps macOS out of scope,
  and the owner restated it — the Mac app stays native Swift. `git status` shows no `Sources/` entry.
- `windows/Directory.Build.props` is still 0.1.1 and `windows/README.md` is untouched: a Grafito build
  cannot ship under an already-published tag (`windows/README.md:39`), so the version bump and the
  hard-coded release text in `windows.yml:86-94` are the coordinator's, not this seam's.
- No build, no test run, no CI dispatch, no `git` state change, no network call.

## Después de la revisión (9 dic 2026)

La revisión revirtió los cambios de disposición que este documento describe más arriba: padding del popup del
ComboBox, `FontWeight` del tab seleccionado (vuelve el anillo de acento), alineación vertical de los botones del
encabezado, ancho 520 de la tarjeta de bienvenida, `FontSize` 16 de la fecha y padding 14. `ProjectNameDialog`
usa `PanelBrush` de fondo. La bienvenida recupera dos líneas: captura solo de micrófono al abrir y la advertencia
de audio de todo el computador (las exige `IMPLEMENTATION-CONTRACT.md`). El botón vuelve a decir
«Transcribe / retry», igual que su nombre accesible.

Sigue pendiente y sin verificar: todo el resultado visual (WPF no corre en macOS), los textos que
`MainWindow.xaml.cs` vuelve a escribir en tiempo de ejecución, y fuentes, logotipo y plantillas de Grafito.
