# UI review — October 26, 2026

This pass covers shared UI, the Mac menu-bar popover and windows, iPhone tabs, account setup, and localized wording. It is a focused HIG review, not a certification of every accessibility or interaction requirement.

## Conventions

| Area | macOS | iPhone |
|---|---|---|
| Navigation | Compact popover; separate History and Settings windows | Tabs with navigation titles and grouped lists/forms |
| Track rows | Compact text and single-line titles | Body/subheadline text; wrapping titles and stacked actions at accessibility sizes |
| Accounts | Inline labels, fields, and buttons | Overview links to dedicated Apple Music and Scrobble Server pages |
| History filters | Toolbar segmented control | Labeled menu picker that accommodates large text |
| Onboarding | Fixed desktop window with bottom action bar | Centered message, setup card, and actions; scrolls when content exceeds the available height |

Supporting text uses one semantic color to avoid compounded dimming inside form footers. Status symbols scale with Dynamic Type, and progress animation respects Reduce Motion. Button labels and section headings use consistent capitalization; descriptions use short sentences.

Wording retains the essential distinctions: unmatched songs use basic track details, catch-up times are estimated, iPhone live tracking needs the app onscreen, catch-up belongs on only one device, and HTTP sends data without encryption. The iPhone completion screen no longer refers to a Mac menu bar.

## HIG basis

- [Writing](https://developer.apple.com/design/human-interface-guidelines/writing): Best practices — clear settings labels, consistent language, device-appropriate wording.
- [Typography](https://developer.apple.com/design/human-interface-guidelines/typography): Supporting Dynamic Type — adapt layouts and minimize truncation.
- [Designing for iOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-ios): platform controls, touch interaction, appearance and text-size adaptation.
- [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos): comfortable information density, windows, and keyboard conventions.

Reviewed with the installed HIG Foundations, Platforms, and Patterns skills and their reference indexes.

## Verification

- `swift test`: 223 tests passed. The phone-specific onboarding regression test was first observed failing for both connected and disconnected account states.
- Debug macOS build and iOS Simulator build.
- Mac preview renders in light/dark appearance; real Settings and History window captures for sizing and chrome.
- iPhone 17 Pro Max, iOS 27.0: Now Playing, History, Settings, account onboarding, completion, and denied-access screens; light/dark appearance and the largest accessibility text size on track/history/onboarding layouts.
- Screenshots remain under ignored `ui-snapshots/before` and `ui-snapshots/after`; real-window images may contain personal listening data and are not committed.

Not exercised: live playback on iPhone, new MusicKit/Keychain permission flows, VoiceOver/Switch Control navigation, keyboard-up and landscape layouts, or manual opening/keyboard shortcuts of the Mac menu-bar popover. The popover was inspected in the render harness, not opened by hand. No release or account configuration changes were made. The revised development build was subsequently installed and launched on the owner’s iPhone, preserving its data.

## iPhone refinement after device review

The first pass still put too many unrelated controls and descriptions on the Settings tab. The revised overview has Accounts and Scrobbling sections. Apple Music, Scrobble Server, Catch-up, and its Advanced options have focused navigation pages. All iPhone setting labels use body text; descriptions and status summaries use subheadline text with one supporting color. Descriptions remain inside their relevant group instead of floating between account sections.

The server page separates URL, User Token, and connection testing. “Save Token” and “Test Connection” name the action explicitly. The token’s stored state is separate from the editable replacement field, and asynchronous actions disable themselves while running.

Onboarding content and actions now form one centered group, using a scroll view for overflow. The completion message is a brief confirmation. Foreground tracking and catch-up limitations are explained only on the Catch-up settings page. The Mac’s layout is retained.

Additional simulator evidence is in ignored `ui-snapshots/ios-refinement/`. Settings detail pages can be previewed with `-previewScreens YES -previewSettingsPage apple|server|catchup`. These use the same view components as the production destinations and mock accounts; they do not verify live credentials or networking.

Refinement validation: all 223 package tests pass; the iOS Simulator build and signed iPhone build succeed. The revised build was installed and launched successfully on the connected iPhone. No onboarding reset or credential changes were performed. Live playback and credential flows were not retested.
