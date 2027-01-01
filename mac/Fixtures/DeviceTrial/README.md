# Disposable physical-device qualification fixture

This is an original, separate app with identifier `org.continuum.fixture.device-trial`. It is **not Continuum**, not a guest app, and never changes the installed Continuum release. Build with full Xcode on a Mac:

```sh
folder="$(mktemp -d)"
bash mac/Fixtures/DeviceTrial/build.sh "$folder"
```

The build creates an ad-hoc-only bundle with a synthetic profile. It is **not installable on a physical iPhone**. The script never signs with an Apple account or key, pairs, installs, launches, or uploads anything. Do not install it as-is.

## Future, separately approved physical trial

1. Qualify Apple profile trust, authoritative DER claims and leaf/private-key correspondence. Owner must separately approve any app ID, profile or certificate mutation and exact fixture signing identity. Use an unused test app ID and an authorized disposable device; do not remove existing apps or revoke certificates to make room. Hold if the test ID/slot is unavailable.
2. Prepare and verify an exact signed fixture IPA with actual profile and unchanged identifier. Preserve its original and signed hashes, verified signer and entitlement policy. Independently qualify the exact authenticated device and selected USB route; approve the single install and journaled dispatch separately.
3. After installation, generate a fresh challenge using the Mac report checker. Launch Device Trial, enter challenge, write report. Retrieve only `trial-report.json` and `trial-executable.bin` from the selected app's Documents through a separately authorized read or owner export. Keep local/private; the executable includes public signature material and may identify the signing identity. Do not upload reports to GitHub.
4. Verify the returned program bytes and profile digest against the exact signed candidate, and save the sentinel digest. The app reads its own installed files and persistent Application Support datum; it never exports the raw profile, data sentinel, device ID or private key. This is controlled fixture corroboration, **not** an authenticated OS inventory of arbitrary apps.
5. Qualify explicitly selected wireless route with USB removed and no fallback, exact independent device identity, authenticated channel, upload digest readback, session receipt and one-shot request. Use a separate reviewed install/update plan. Do not count accepted requests as proof; repeat a new challenge/report only, not install after unknown response.
6. For refresh: prove same app ID, version, build, identity/artifact/entitlements, old/current profiles and expiry, separate verified backup and enough expiry extension. Sign renewed candidate separately and review its exact plan; update in-place, no uninstall. After launch, use a new challenge and check new code/profile plus original sentinel digest. A changed/missing sentinel fails the test. This does not prove all app data or keychain contents are preserved.
7. Test wrong device, offline/locked phone, loss before/after dispatch, corrupt/stale report, and app-data mismatch on disposable fixtures only. No live write until all prerequisite checks and owner's distinct approvals are present.

## Current limitations

No physical run, USB/wireless channel adapter, actual Apple profile trust/DER verification or real-key signing qualification yet. The report checker does not alone identify the device, attest origin, prove full-data preservation or convert a report into a general iOS installation verdict. The existing Setup backend can upload/read back bytes but its independent certificate/code inventory is unimplemented. A physical controlled fixture trial may close a narrow evidence gap, but it cannot establish readback for uninstrumented apps; general install/refresh remains disabled.
