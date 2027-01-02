# Guided Mac first setup — unsigned and read-only slice

Stacked on #116 f1067fa1059414a254ef37246f018ec02cc90d20.
Integrates the existing #111 1cf212d87d337a03d4acea7aeb0aeada98d41a12 packager,
pin, artifact verifier and tests without editing them. The Mac app verifies
its bundled unsigned Continuum at launch. Ordinary swift run has no payload.

Setup tab: inspect the included app, explicitly discover USB candidate devices,
select an already available local Apple Development identity and team; prepare
the exact included Continuum in a disposable private directory. Reverify the
compiled pin at preparation, copy and re-inspect the package, verify actual
CFBundleVersion, use the existing shared SigningEngine to rename and check
every signable part; discard the prepared directory. This is genuine unsigned
preparation, not a signed archive or installation plan.

In the separately flagged #116 Account trial, the user can check App IDs for
the exact prepared bundle and chosen team, via the shared AccountEngine's
fresh portal snapshot and unsettled request ledger. Capacity is advisory:
unknown free capacity blocks missing IDs, existing IDs can be identified
without registering replacements. No active application-slot count is guessed.
No registration, profile issuance, signing, installation, pairing or credential
transfer. Sign-in remains locked on ordinary builds; no account access occurred
in development. Account check is not an install readiness verdict.

Important blocker from Claude's #99 c66a4e1 / 4509c34 entitlements: latest
Continuum requires its explicit own keychain group and sixteen hosted groups.
The #107 Mac signer emits profile-derived entitlements; a wildcard in a
development profile authorizes concrete groups but is not proof those groups
were emitted correctly. Coordinate the explicit entitlement plan and strict
signed readback with Claude before enabling Continuum signing. Hooks are also
not an independent process security boundary. Do not use production keys with
untrusted hosted apps in this trial. Need authenticated profile/device/identity
binding and first-install identifier/slot reconciliation (do not replace old
Continuum), one-time server/pairing and certificate provisioning/handoff flows.
No new account mutations implemented in this slice.

Mac qualification (use clean pinned worktrees; no physical signing):
- swift test --filter BundledPhoneArtifactTests
- swift test --filter MacBootstrapWorkflowTests
- full swift test with fixture paths, swift build --product ContinuumNextMac
- run ordinary app: Setup should report no included app; compile flagged variant without live sign-in.
- build-mac-bundle.sh with a separately reviewed iOS revision as documented;
  validate included payload. Test Setup offline (synthetic input tests first).
  Do not enumerate a physical device or identity until owner separately approves.
- Corrupt disposable resource copies and verify the pin fails; actual build
  mismatch must fail during preparation. Inspect resulting plan in offline
  tests; no real device install. Use discard-only mock account snapshot fixtures.
