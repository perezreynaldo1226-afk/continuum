# SettingsLab — Phase 5 visual study

Standalone SwiftUI simulator study. Search, seven sections, in-memory preference controls, grid/list/shelf visual previews, 3-page information guide. Renewal controls record a requested preference only, not scheduling or OS permission. Account, certificate, backup, restore and delete routes end at an unavailable review explanation, with no destructive confirmation or real actions. Advanced belongs to Claude's separate lab. No network, account, signing, persistent settings, disk inspection, backup or permission requests. Exact upstream license notices/version metadata must be integrated later from the actual pinned dependencies.

Build on Apple Silicon Mac:
```sh
sh build.sh /tmp/continuum-settings-study
xcrun simctl install <TEST-SIMULATOR-UDID> /tmp/continuum-settings-study/SettingsLab.app
xcrun simctl launch <TEST-SIMULATOR-UDID> org.continuum.mock.settingslab
```

Native compilation and visual validation pending. First review: Settings overview + Appearance (or Renewal) only. Phase 4 and production code unchanged.
