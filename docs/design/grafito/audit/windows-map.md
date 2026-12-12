# Windows desktop UI map for Grafito (`windows`)

Read-only; nothing was edited, built or run. Paths are under `` unless absolute.

## 1. Framework and status

- **Framework:** WPF on .NET 10. `windows/HallE.Windows/HallE.Windows.csproj:3-6` sets `WinExe`, `net10.0-windows`, `UseWPF`, `EnableWindowsTargeting`. Not WinUI 3, not WinForms.
- **Packages:** NAudio 2.4.0, System.Speech 10.0.9, ProtectedData 10.0.9 (csproj:18-20). No UI toolkit or theme library.
- **Chrome:** standard system title bar; no `WindowChrome` or `WindowStyle` in any XAML.
- **Shipped but dormant:** prereleases `win-v0.1.0` and `win-v0.1.1` are published on GitHub (2026-09-10 and 09-11). All three commits touching `windows/` are dated 2026-09-10 (`a7a59b5`, `ff3000f`, `ebb4f46`); main HEAD is `db0b5cd`, 2026-12-09.
- **Docs:** version 0.1.1 in `windows/Directory.Build.props:7`; `CHANGELOG.md:48-56`; `docs/release.md:317-321`.
- **Tree state:** `windows/` is clean on main, and the rejected `design/imba-context-mobile` branch has no diff under `windows/`.
- **Contract conflict:** `windows/IMPLEMENTATION-CONTRACT.md:19` specifies "Imba-Context dark green/mint style", so Grafito contradicts it as written.

## 2. Windows, controls and templates

| Surface | File | Notes |
|---|---|---|
| App resources | `windows/HallE.Windows/App.xaml` (278 lines) | The only resource dictionary, inline in `Application.Resources`; no merged dictionaries. |
| Main window | `windows/HallE.Windows/MainWindow.xaml` (356) + `.xaml.cs` (1286) | 1280x820, min 1020x680. |
| Settings | `windows/HallE.Windows/SettingsWindow.xaml` (166) + `.xaml.cs` (356) | 760x790. |
| New-project dialog | `windows/HallE.Windows/UI/ProjectNameDialog.cs` (105) | Built in code, no XAML. |
| View models | `windows/HallE.Windows/UI/UiModels.cs` | Status label strings at lines 22-30. |
| System dialogs | about 20 `MessageBox.Show` calls | e.g. `MainWindow.xaml.cs:413-1284`, `SettingsWindow.xaml.cs:127, 216, 337`, `App.xaml.cs:27, 39, 191, 205, 209`. Native and unthemeable. |

**Main window layout**
- Header bar, lines 23-50: logo PNG, "Imba-Context", "Windows Preview" badge, tagline, two buttons.
- Left Library card, 59-105: search, project filter, `ListBox` with the only `DataTemplate` (80-102).
- Right column: "New recording" card (109-197) and `MeetingDetailBorder` card (199-308) holding a nested player box (233), transcription row and a `TabControl` Notes/Transcript (270-291).
- Status bar, 313-322.
- `OnboardingOverlay`, 324-354: scrim plus card with two nested boxes.

**Settings layout**
- Header (20-26), four `CardBorder` cards (30, 62, 91, 132), one nested box (53), a scope box (146), footer (153-164).

**Custom `ControlTemplate`s (all in `App.xaml`)**
- `Button`, 42-68, with part name `Border`.
- `ComboBox`, 110-160, plus its inner `ToggleButton`, 118-125.
- `ComboBoxItem`, 168-184.
- `TabItem`, 229-261, with part name `TabBorder`.

**Setter-only controls (default Aero2 template, square corners)**
- `TextBox` 83-92, `PasswordBox` 94-101, `ListBox`/`ListBoxItem` 187-206, `CheckBox`/`RadioButton` 208-216, `TabControl` 218-221, `ProgressBar` 264-268.
- `ScrollBar`/`ScrollViewer` and `ToolTip` are unstyled.

## 3. Where style values live

**Brushes** (`App.xaml:5-16`, 12 keys)
- `BackgroundBrush` #071A15, `PanelBrush` #0D251E, `PanelRaisedBrush` #123228, `PanelHoverBrush` #194236.
- `MintBrush` #9AF7D5, `MintDarkBrush` #123C31, `TextBrush` #F3FFF9, `MutedTextBrush` #A8BDB5.
- `BorderBrush` #28483E, `DangerBrush` #FFB2B2, `DangerBackgroundBrush` #522525, `WarningBrush` #F4D58D.

**Named styles**
- `SecondaryButton` (71), `DangerButton` (77), `CardBorder` (270-276: 1px border, radius 12, padding 18).
- I cross-checked every `StaticResource`, `FindResource` and `Resources[...]` use against the 15 defined keys: all resolve today.

**Keys looked up from code**
- `ProjectNameDialog.cs:23, 24, 45, 68`.
- `SettingsWindow.xaml.cs:83, 88, 330`.
- `MainWindow.xaml.cs:1277`.

**Inline hex that bypasses the brushes**
- `App.xaml:34` (#06231A button text), `:60` (White focus border), `:80` (#7B3939), `:88` (#4E8D78 selection).
- `MainWindow.xaml:23, 313` (#091F18 bars), `:174, 340` (#3A301A / #715F2F warning box), `:233` (#0A1E18), `:324` (#E6071A15 scrim).
- `SettingsWindow.xaml:20, 153` (#091F18), `:53, 146` (#0A1E18).

**Corner radii (no tokens)**
- `App.xaml:49` (8, buttons), `:115, 138` (5, combo), `:236` (6,6,0,0 tabs), `:274` (12, cards).
- `MainWindow.xaml:38` (6), `:82` (8), `:175` (8), `:233, 332, 340` (9).
- `SettingsWindow.xaml:53` (8), `:146` (9).

**Fonts**
- `Segoe UI`, set once at `App.xaml:21` on the implicit `Window` style. No bundled fonts and no mono font.
- Implicit `Window` styles do not reach derived types, which is why both XAML windows set `Style="{StaticResource {x:Type Window}}"` (`MainWindow.xaml:7`, `SettingsWindow.xaml:2`).
- `ProjectNameDialog` does not get that style; it sets background and foreground by hand (`:23-24`) and uses the system default font.
- Font sizes are all inline: 11 (22 uses), 12 (12), 13, 18 (4), 19 (2), 21, 22, 24, 27.

## 4. Icons

- **Tray icon:** none. There is no `NotifyIcon` or `TaskbarIcon` anywhere.
- **`windows/HallE.Windows/Assets/imba-context.ico`:** 7 PNG-compressed sizes. Used as the exe/window/taskbar icon (csproj:10) and the installer icon (`windows/installer/Imba-Context.iss:28`).
- **`windows/HallE.Windows/Assets/imba-context.png`:** 512x512, a WPF `Resource` (csproj:21). Shown in the header (`MainWindow.xaml:33`) and onboarding (`:327`).
- **How they are produced: unknown.** Both were committed once in `a7a59b5`. `scripts/generate-icons.py` covers only the Mac `.icns` and the Play icon. The PNG's SHA-1 differs from `docs/assets/imba-context.png`.
- Replacing the robot with the IMBA wordmark means hand-making a new multi-size `.ico`, or adding a generator.

## 5. Tests that assert on UI

- **`windows/HallE.Windows.Tests/Program.cs`** has no UI assertions. It covers DPAPI, recorder stop and recovery, and transcription guards, and line 7 throws off Windows.
- **`windows/HallE.Core.Tests`** covers storage only.
- **The UI assertions are in `windows/HallE.Windows/MainWindow.SmokeChecks.cs`**, called from `App.xaml.cs:141-142` under `--smoke-test`.
- They run only via `windows/scripts/smoke-install.ps1`, which line 4 restricts to GitHub-hosted Windows runners.
- That means `.github/workflows/windows.yml:47` only, triggered by a `win-v*` tag or `workflow_dispatch` (`windows.yml:3-6`).

**What a restyle can break in the smoke gate**
1. **Part names.** `button.Template.FindName("Border", …)` (`SmokeChecks.cs:52`) and `tab.Template.FindName("TabBorder", …)` (`:66`). Renaming or removing them fails the gate.
2. **The "Imba-Context" text.** A rendered `TextBlock` with text exactly `"Imba-Context"` must exist (`:49`, from `MainWindow.xaml:37`). A drawn wordmark in its place fails.
3. **String content.** `(string)button.Content` (`:54`) and `(string)tab.Header` (`:68`) throw if `TranscribeButton`, `OpenLibraryButton`, `DeleteAudioButton` or a tab header becomes icon plus text. The matching `TextBlock.Text` must also equal that string.
4. **Opaque solid brushes.** Label foreground and template background must be `SolidColorBrush` with alpha 255 (`:83-85`). Gradients, translucent tones or a transparent pill background fail.
5. **Contrast of at least 4.5:1** (`:90`) for those three buttons and for each tab in both selected and unselected states.
6. **Element names used by the checks:** `PlayPauseButton`, `TranscribeButton`, `NotesTextBox`, `TranscriptTextBox`, `MeetingDetailsTabControl` (`:19-38, 57-76`). Code-behind references many more `x:Name`s, but removing one of those is a compile error rather than a runtime one.
7. **Screenshot.** `App.xaml.cs:152-157` renders `window.Content` to PNG, and `smoke-install.ps1:42` requires the file.

**Grafito contrast against that gate (computed here)**

| Text | on #313338 | on #3d4046 | on #484b52 | Verdict |
|---|---|---|---|---|
| #eef0f3 | 11.07 | 9.10 | 7.65 | passes everywhere |
| #bfc3ca | 7.15 | 5.88 | 4.94 | passes everywhere |
| blue #60a5fa | 4.97 | 4.09 | 3.44 | passes only on the base background |
| red #ff4d4d | 3.87 | 3.18 | 2.67 | fails everywhere |

- Ink #1d1a17 on paper #f6f4f0 is 15.77; ink on red is 5.30; paper on red is 2.98 (fails).
- A selected tab with blue text on a raised surface would fail the release gate.
- `DeleteAudioButton` passes only as neutral text on a surface, or ink on red.
- Red error text would fall below 4.5 and no smoke check covers it: `MainWindow.xaml:268`, `MainWindow.xaml.cs:1277`, `SettingsWindow.xaml.cs:88, 330`.

## 6. What can be verified from this Mac

- **dotnet is present:** `/usr/local/bin/dotnet`, SDK 10.0.105, osx-x64, no workloads.
- **Run or smoke-test the app:** impossible. WPF has no macOS runtime.
- **`HallE.Windows.Tests`:** impossible; it throws `PlatformNotSupportedException` at `Program.cs:7`.
- **`HallE.Core` and `HallE.Core.Tests`:** target plain `net10.0`, so they should run here, but I did not run them and they cover no UI.
- **Compiling the WPF project:** unknown, not attempted. `EnableWindowsTargeting` is set, but there is no WindowsDesktop reference pack in the SDK or the NuGet cache, so it needs a network restore and would write `obj/` into the repo.
- Even a successful compile would not catch a missing `StaticResource` key or a bad template; those are runtime `XamlParseException`s, to my understanding.

**Checks that do work here**
- XML well-formedness: `xmllint` passes on all three XAML files today.
- A script cross-checking resource keys against their uses.
- Contrast arithmetic, as above.

**The only render evidence available**
- The smoke PNG and JSON, uploaded as the `windows-validation` artifact (`windows.yml:49-54`, 7 days) from one hosted `windows-2025` run. A dispatch falls under the owner's hosted-run spending policy.
- That run still never shows the onboarding overlay (hidden in smoke mode, `MainWindow.xaml.cs:106`), `SettingsWindow`, `ProjectNameDialog`, hover/focus/disabled states, the combo popup or the warning box.
- Those surfaces can only be checked by hand on a Windows 11 machine.

## 7. Smell candidates against the guide

- **Smell 3, perpetual badge:** "Windows Preview" pill at `MainWindow.xaml:38-40`, repeated in the title (`:8`) and status bar (`:320`).
- **Smell 2, context leakage and disclaimers:**
  - `MainWindow.xaml:42` (tagline), `:126` ("never starts capture on launch"), `:320`, `:280` ("Notes autosave locally"), `:329, 335, 345` (onboarding essay).
  - `SettingsWindow.xaml:23, 33, 65, 94` ("preserves a saved remote job ID…"), `:147` ("does not claim complete macOS feature parity"), `:160` ("never stored in Imba-Context settings.json").
  - `MainWindow.xaml.cs:117` ("Smoke-test window loaded…" is smoke-only; "Ready. Nothing records until you start a recording." is user-facing).
- **Smell 5, card-in-card and borders everywhere:**
  - Every `CardBorder` has a 1px border (`App.xaml:272-273`).
  - Nested bordered boxes at `MainWindow.xaml:174, 233, 332, 340` and `SettingsWindow.xaml:53`.
  - Four identical stacked cards in Settings, and bordered header and footer bars.
- **Smell 7, hints and labels:**
  - `MainWindow.xaml:257` "Transcribe / retry", `:350` "Continue with microphone default", `:150` "+ Project".
  - Always-visible state text "Ready" (`:131, 319`) and "No transcription running" (`:260`).
- **Not present:** emoji, gradients, purple, pulsing animation, monospace eyebrows.
- The 11px muted field labels are plain form labels, not tactical furniture.
- The consent and all-computer-audio warnings are required by `IMPLEMENTATION-CONTRACT.md:19` and `windows/README.md:16`. Cutting or shortening them is an owner decision, not a cleanup.

## 8. Smallest seam for Grafito tokens

1. **Swap the 12 colour values at `App.xaml:5-16` and keep the keys.** All 15 keys are referenced about 130 times, including from code, so keeping them means no call site changes.
2. **Add one new key.** `MintBrush` is both the primary button fill (`App.xaml:35`) and the accent for text, caret, focus and progress (`App.xaml:87, 98, 153, 248, 250, 265`; `MainWindow.xaml:39, 90, 210, 334`). Grafito needs paper for the fill and blue for the accent. Button text at `App.xaml:34` becomes ink #1d1a17.
3. **Replace the inline hex values** listed in section 3 with keys.
4. **Depth by tone:** set `CardBorder` `BorderThickness` to 0 (`App.xaml:273`) and drop the bar borders (`MainWindow.xaml:23, 313`; `SettingsWindow.xaml:20, 153`).
5. **Radii:** edit the values listed in section 3. WPF has no percentage radius; a pill is a fixed `CornerRadius` of half the control height (`MinHeight` is 38).
6. **Keep the smoke gate green:** keep part names `Border` and `TabBorder`, string `Content`/`Header`, the "Imba-Context" `TextBlock`, opaque solid brushes, a selected tab that is not blue on a raised surface, and a danger button that is not red text.

**Not defined by anything I read (owner decisions)**
- The prototype has no tokens for warning, error text, hover or border colours.
- `--red` is marked recording-only at prototype line 22.
- The prototype is a single phone screen (record pill, chips, bottom sheet, bottom nav). Nothing defines Grafito for a two-pane desktop window.
- Whether the Windows app keeps the "Imba-Context" name and robot icon or takes the IMBA wordmark.
- I read prototype lines 1-200 plus the element outline, and only the header of `imba-wordmark.js`.

**Higher-risk items beyond the seam**
- **Fonts.** The assets are variable WOFF2 (`ibm-plex-sans-latin-wght-normal.woff2`, `martian-mono-latin-wdth-normal.woff2`). I believe WPF loads neither WOFF2 nor variable axes (unverified here). Static TTF/OTF files would be needed, added as `Resource` in the csproj with a `./Assets/#Family Name` URI. A wrong family name falls back silently to the default font.
- **Soft radii on inputs.** `TextBox`, `PasswordBox`, `CheckBox`, `RadioButton`, `ProgressBar`, `ScrollBar` and `TabControl` need new `ControlTemplate`s. Missing template parts such as `PART_ContentHost`, `PART_Track` or `PART_Indicator` break typing or progress at runtime with no compile error. This is the largest blind-edit risk.
- **Wordmark animation.** It is JS/SVG, so a WPF version is a port to `Path` plus `Storyboard`, and it collides with smoke coupling 2.
- **Bottom sheets** have no WPF primitive; they would be custom overlays like `OnboardingOverlay`.
- **`MessageBox` dialogs and the title bar** stay system-styled.

**Risk of changing XAML blind**
- **Colour and radius value swaps:** low risk. Checkable here by `xmllint`, key cross-check and contrast maths, then confirmed by one hosted smoke run.
- **Template, font or layout changes:** high risk. A bad key or template passes any local check and fails at startup or on first use. The last theme change (`ebb4f46`) had to fix unreadable button and tab labels after shipping 0.1.0 and added this gate for that reason.
- **Release mechanics:** shipping needs a new version, because published assets are never overwritten (`windows/README.md:39`). `windows.yml:86-94` hard-codes the 0.1.1 release-note text and would need editing, which makes a new release candidate.