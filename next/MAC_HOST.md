# Continuum Next Mac host (development)

`cd next && swift build --product ContinuumNextMac`
`swift run ContinuumNextMac`

The SwiftUI macOS executable uses the shared Container, Signing, Connect and Renewal targets. The original #97 Mac shell at 418dacb9c9dec6667afd6308ca5df4262f7fd30e is the donor: three-tab native window, teal accent, IPA selection, connection/readiness review and presence box. We adapt the same interaction patterns to the Next contracts rather than bundle the old Mac app. No signed app bundle, production release or install was created. Mac host is not an iOS target.

- Overview: local IPA inspection and preliminary eligibility; explicitly requested CoreDevice inventory and separate pseudonymous USBMux presence.
- Install & refresh: one shared package/device selection, candidate route only, manual fresh-install identifier preview using SigningEngine. No profile request, sign, staging or install. Refresh has no verified prior installation yet.
- Activity: read the local renewal ledger at Application Support/ContinuumNext/renewal.json only on explicit reload. No new installation entry, auto-scheduler or placeholder data. A missing ledger means no recorded jobs.
- Reused `USBMuxProbe.swift` from #97 with private little-endian and CryptoKit digest helpers, macOS guard, and its four offline tests. The old optional live daemon test remains in the old Mac branch and is not run by default here.
- Reused `BoundedProcess.swift` from #97 behind macOS guard, now wrapping CoreDevice discovery with a host timeout and bounded output. The report parser still needs an authorized real schema observation. No launch-time device or account probe; no pairing, keys, Apple account or install mutation.

Mac compile/launch and all four ported tests are pending in the Linux executor. Peer validation: run `swift test` (no live probe environment variables), `swift build --product ContinuumNextMac`, and open the native host for visual checks with an existing unsigned Sentinel IPA. Do not trigger device discovery/USBMux, signing or install without owner authorization.

Next increment: wire original OperationCoordinator/BoundTransfer/RefreshPlanner into shared Connect, reuse the original release verifier for Sentinel update, then qualify a concrete physical adapter. Do not attach a second independent legacy backend to the Mac interface. The old #97 branch remains intact; Claude's shared reader consolidation is independent and must be integrated when ready.

## Local signing workspace

The fourth Mac tab, Signing, uses `MacSigningAdapter` and the existing shared SigningEngine. It explicitly lists existing local identity candidates using `security find-identity -v -p codesigning`, accepts a selected mobileprovision file through the existing Profile CMS/claims reader, and checks the selected certificate fingerprint, explicit App ID, team, expiry and presence of provisioned device claims for the controlled one-part Sentinel fixture. No raw device IDs or key material are presented or exported; a successful review does not prove Apple profile origin, selected device membership or current revocation state.

Prepare unsigned Sentinel takes a bounded private snapshot of the selected source, checks its reviewed digest, calls the original Container unpack and Signing prepare/verify APIs, and discards the temporary working directory. No codesign is invoked. The MacBoundedSigningTool adapts the existing process runner to the shared signer for future real local qualification; it is deliberately not called from the UI. Real fixture signing is the next step after the owner creates the approved development certificate and obtains its exact profile. No account action, real identity query, signed artifact, device connection or test execution was performed in this executor.

Two new offline tests cover the local identity report parser and exact certificate/profile identifier/expiry matching. Please compile the Mac host and run the offline suite on Mac. Coordinate any API adjustments when Claude consolidates Profile onto ContinuumPackage; do not copy the reader into the adapter.
