# UI review — October 26, 2026

This pass covered shared UI, the Mac menu-bar popover and windows, account setup, and localized wording. It is a focused HIG review, not a certification of every
accessibility or interaction requirement. It also covered the iPhone app, which is now shelved (decision 35); its part of this review is on the `ios-shelved` branch.

## Conventions (macOS)

| Area | Convention |
|---|---|
| Navigation | Compact popover; separate History and Settings windows |
| Track rows | Compact text and single-line titles |
| Accounts | Inline labels, fields, and buttons |
| History filters | Toolbar segmented control |
| Onboarding | Fixed desktop window with bottom action bar |

Supporting text uses one semantic color to avoid compounded dimming inside form footers. Button labels and section headings use consistent capitalization;
descriptions use short sentences.

Wording retains the essential distinctions: unmatched songs use basic track details, estimated times never read as exact, and HTTP sends data without encryption.

## HIG basis

- [Writing](https://developer.apple.com/design/human-interface-guidelines/writing): Best practices — clear settings labels, consistent language, device-appropriate wording.
- [Typography](https://developer.apple.com/design/human-interface-guidelines/typography): adapt layouts and minimize truncation.
- [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos): comfortable information density, windows, and keyboard conventions.

Reviewed with the installed HIG Foundations, Platforms, and Patterns skills and their reference indexes.

## Verification (at the time of the review)

- `swift test` passed; a Debug macOS build succeeded.
- Mac preview renders in light/dark appearance; real Settings and History window captures for sizing and chrome.
- Screenshots stayed under ignored `ui-snapshots/`; real-window images may contain personal listening data and are not committed.

Not exercised: new MusicKit/Keychain permission flows, VoiceOver/Switch Control navigation, or manual opening/keyboard shortcuts of the Mac menu-bar popover.
The popover was inspected in the render harness, not opened by hand. No release or account configuration changes were made.
