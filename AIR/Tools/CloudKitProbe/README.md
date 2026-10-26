# CloudKit probe (throwaway)

Answered one question: does CloudKit work for a **Developer ID-signed, non-sandboxed** build launched outside Xcode? **Yes** (2026-10-07, `docs/CROSS_DEVICE.md` §8). Kept for re-checks.
It is a separate tiny app that reuses the real App ID (bundle ID and team from `App/Local.xcconfig`) and container.
Run with `scripts/probe-cloudkit.sh dev|devid`. The container ID is set in `project.yml` and `Sources/main.swift`; it must match the portal.
