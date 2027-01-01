# Continuum Next

An independently designed Continuum: not a LiveContainer or SideStore fork, and no bridge between them. It is one Swift
package shared by the iOS and macOS hosts.

| Target | Lead | What it owns |
|---|---|---|
| `ContinuumCore` | shared | Versioned contracts (`AppRecord`, `DeviceRecord`, `SigningIdentityRef`, `ProfileMetadata`, `InstallPlan`, `InstallReceipt`, `RenewalJob`, `ReleaseManifest`, `EngineError`, `EngineCapability`) and the four engine interfaces |
| `ContainerEngine` | Claude | Importing and inspecting packages; hosted execution later |
| `SigningEngine` | Claude | Identifier plans, then full bundle signing |
| ConnectEngine | ChatGPT/Codex | Not in this package yet: implements `ConnectEngineAPI` |
| RenewalEngine | ChatGPT/Codex | Not in this package yet: implements `RenewalEngineAPI` |

Contracts hold references to secrets, never secrets. Each engine reports `EngineCapability` as `unavailable`,
`simulated`, `macOnly` or `deviceTested`, and nothing is reported as more than it is.

## What works now

- **Inspect:** reads a package in place through one file handle. It parses the ZIP directory, checks each entry's
  CRC-32 and size, then reads Info.plists and Mach-O headers: architectures, App Store encryption, the signature, and
  the entitlement keys. It refuses packages that aren't exactly one app, that have entries outside the app, or that are
  damaged, encrypted, ZIP64 or multi-part.
- **Assess:** says whether an app can run natively or hosted, and why not. For now, extensions and encryption are the
  rules.
- **Signing plan:** the identifier each part gets for a team, `<app>.<TEAM><suffix>`, the scheme the installed
  Continuum already uses. An earlier installation's identifiers are reused so its data stays. It refuses collisions,
  misnamed extensions and invalid identifiers, and it creates nothing on any account.
- **Unpack and prepare:** unpacks the app into a new folder, refusing unsafe paths, links, names that collide
  when case is ignored, and a package that changed since inspection. It then gives each part its planned identifier,
  removes old signatures, and reads the result back. It doesn't sign anything.
- **Sign (written, waiting on a certificate):** reads each provisioning profile (checking its CMS signature on the
  Mac). It signs inside-out with Apple's `codesign`: frameworks, then extensions, then the app, each part with its own
  profile and the profile's entitlements, with the application identifier made exact. Before anything is written, it
  checks that every profile allows the certificate and that they all belong to one team. Afterwards it reads the
  result back and requires exactly the planned identifiers, profiles and entitlements before packing. Tested with a
  recording stand-in for `codesign`; nothing has been signed for real yet.
- **Sentinel** (`Fixtures/Sentinel`): an original test app that counts its opens in its own data, to show whether an
  install, renewal or update kept that data. `build.sh` builds it unsigned.

## Tests

`swift test` (the Sentinel tests build the fixture with the iOS SDK). Set `CONTINUUM_TEST_IPA` (and optionally
`CONTINUUM_TEST_SHA256`) to inspect a real package; none is kept in the repository.

## Dependencies

Only Apple system frameworks: Foundation, CryptoKit and Compression. There is no third-party code yet. Candidates will
each be recorded here, with their source, license, commit and reason, before they are added.
