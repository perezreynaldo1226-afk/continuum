# Continuum Next

An independently designed Continuum: not a LiveContainer or SideStore fork, and no bridge between them. It is one Swift
package shared by the iOS and macOS hosts.

| Target | Lead | What it owns |
|---|---|---|
| `ContinuumCore` | shared | Versioned contracts (`AppRecord`, `DeviceRecord`, `SigningIdentityRef`, `ProfileMetadata`, `InstallPlan`, `InstallReceipt`, `RenewalJob`, `ReleaseManifest`, `EngineError`, `EngineCapability`) and the four engine interfaces |
| `ContinuumPackage` | shared | Portable readers: `ZipArchive`, `PackageInspection`, `CodeSignatureReader` (claims), `ProfileClaims`, `EntitlementPlist`, from the Mac app at 418dacb; plus Next's `CodeSignature` (hash check) and `ProgramFacts` |
| `ContainerEngine` | Claude | Importing and inspecting packages; hosted execution later |
| `SigningEngine` | Claude | Identifier plans, then full bundle signing |
| ConnectEngine | ChatGPT/Codex | Not in this package yet: implements `ConnectEngineAPI` |
| RenewalEngine | ChatGPT/Codex | Not in this package yet: implements `RenewalEngineAPI` |

Contracts hold references to secrets, never secrets. Each engine reports `EngineCapability` as `unavailable`,
`simulated`, `macOnly` or `deviceTested`, and nothing is reported as more than it is.

## What works now

- **Inspect:** the Mac app's `PackageInspection` and `ZipArchive`, now reading a file in bounded pieces
  (`FileSource`). The SHA-256 is taken before and after, and must agree. The Container engine adds frameworks,
  architectures, App Store encryption and the native/hosted assessment.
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

Reused from our own earlier work: the `ContinuumPackage` readers and their tests come from ChatGPT's
`mac/Sources/ContinuumMacCore` at 418dacb9c9dec6667afd6308ca5df4262f7fd30e. Each file says so, and whether it was
adapted. The Mac app keeps its copies as the working reference. Its tests that ad hoc sign with `codesign` run only
with `CONTINUUM_ALLOW_ADHOC_FIXTURES=1`.
