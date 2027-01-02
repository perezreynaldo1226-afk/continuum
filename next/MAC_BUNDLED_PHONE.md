# Included Continuum iPhone payload (development Mac app)

This slice connects Claude's #99 build script (first qualified at 210c80ea8ef36047d821d0ae52cdbbc7f8d0ada2)
to the #107 Mac companion. No Apple account, device, transfer, signing or install is performed.

From a clean committed Mac checkout for this draft and a separate clean iOS checkout at that exact revision:

    bash next/build-mac-bundle.sh /absolute/ios-checkout 210c80ea8ef36047d821d0ae52cdbbc7f8d0ada2 /absolute/new-output

The caller may choose a later reviewed iOS full commit, but it must equal the checkout HEAD. The script
makes a disposable detached worktree at that revision, invokes Claude's unsigned IPA build script, and
checks its build.json against the actual streamed SHA-256 and size; no moving downloads or account.
It archives the exact Mac source commit and writes one generated Swift pin in that disposable copy.
The release-configuration SwiftPM executable is packaged under Continuum.app/Contents/MacOS with an
unsigned iPhone payload and manifest in Resources/PhonePayload. The source revisions are recorded
beside the development Mac app. Neither app is released or explicitly codesigned by this script.

Launch the development Mac app (after both builds pass). Overview should show the included iPhone
app as verified and display version/build. Inspection uses the shared strict ContainerEngine and checks
the digest again. It is not an installation button: general signing/provisioning and pairing/identity
setup are still being integrated. The SwiftPM development executable produced without this script
has no payload and reports that fact.

The compiled executable pin is independent of the adjacent mutable manifest, but this is only local
development integrity. Production requires a trusted signed Mac distribution and authenticated
release manifest. The iPhone ZIP bytes are not reproducible across builds (timestamp differences);
use only the pin generated for this specific Mac build, not a previously published fixture digest.

Qualification: cd next && swift test --filter BundledPhoneArtifactTests, full swift test,
then run the bundling script on macOS with Xcode 27.3. Launch the produced Mac app and confirm the
real included artifact verifies. In a disposable copy only, corrupt the IPA and then the manifest:
each must report a failed verification; no setup action should appear. Run the same with a matching
manifest and modified IPA, which still must fail the compiled pin. Also confirm no bundled payload
in ordinary swift run. No device or account action is needed to qualify these steps.
