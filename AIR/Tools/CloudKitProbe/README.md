# CloudKit probe (throwaway)

Answers one question from `docs/CROSS_DEVICE.md`: does CloudKit work for a **Developer ID-signed, non-sandboxed** build launched outside Xcode?
It is a separate tiny app that reuses the real App ID (bundle ID and team from `App/Local.xcconfig`) and container.
Run with `scripts/probe-cloudkit.sh dev|devid`. The container ID is set in `project.yml` and `Sources/main.swift`; it must match the portal.
