# Phase 6 combined candidate (unsigned)

The package proposed for the sequence-2 release. **Not a release and not approved**: no release.json exists for it.
Signing its release metadata, and any install, each need the owner's separate approval.

## Artifact

| | |
| --- | --- |
| File | `Continuum-unsigned.ipa` (kept on the build Mac, not in this repository) |
| Size | 34084815 bytes |
| SHA-256 | `b7bac27dda2ee4b307d6475d1995c0cc479a03015ee2bdbadd16c0efbc4a2d03` |
| Signature | ad hoc only (Xcode's local signing and ldid); no identity, no team |
| Version | 3.8.18 (3.8.18), MinimumOSVersion 15.0, display name Continuum, LCVersionInfo `continuum/review-0.12/9f1b58f` |

## Inputs

- LiveContainer `9f1b58f4fdba7618a0878f3bd956b2c5c3b92d7c` and SideStore `6c257acf15ef95a47759aaf4ff73819d5305d03a`, fresh clones with
  submodules, then `prepare_review.py --apply` at `b6f3681` (this record adds no source change): every patch in `patch_order.json` PASS, including
  `LiveContainer_Local_SDK_27_3_Compat.patch` (the `utils.h` correction that every local build has used). The build ran
  in that replayed tree; no other change.
- Packaging inputs, each checked by SHA-256 by the patched `.github/build_github.sh`:
  - SideStore.ipa `ddd6a80af5003fbb67dba98a4b4c05d682e9f218902826a2197bb431468f2a00` (the installed build's; SideStore unchanged)
  - dylibify `6d23f6a2fc4d8442f87caa1161aebe6ecaafd0e8c41ce205da007efb04fc82c7`
  - ldid `99b8c3052c188184e259b9c512f8ceb7c40ca89e44c99bb96b38c4bd635ff4df`
- Xcode 27.3, iPhoneOS SDK 27.3.

## Commands

```
xcodebuild archive -archivePath <out>/archive -derivedDataPath <fresh> -scheme LiveContainer \
    -project LiveContainer.xcodeproj -sdk iphoneos -arch arm64 -configuration Release
# in an empty folder holding only a copy of the replayed tree's .github:
archive_path=<out>/archive scheme=LiveContainer CONTINUUM_SIDESTORE_IPA=... CONTINUUM_SIDESTORE_SHA256=ddd6a80a... \
CONTINUUM_DYLIBIFY=... CONTINUUM_DYLIBIFY_SHA256=6d23f6a2... CONTINUUM_LDID=... CONTINUUM_LDID_SHA256=99b8c305... \
    bash .github/build_github.sh          # → LiveContainer+SideStore.ipa, renamed Continuum-unsigned.ipa
```

## Checked on the Mac

- `package.inspect` (Setup's own check) accepts it against the installed sequence-1 record held in memory as
  sequence 2: 5 parts, the same identifiers and roles, and the bundled store.
- Each part's entitlements are identical to the Batch 1 candidate's, which matched installed sequence 1.
- File by file against the Batch 1 candidate: 267 files, 256 byte-identical, 11 differ, each explained:

| File (in LiveContainer.app) | Batch 1 → this | Why |
| --- | --- | --- |
| Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI | `361212348304c36a` → `29f93abe601fcc04` | the Batch 2 code (4858896 → 5720240 bytes) |
| LiveContainer | `348a51bb7b99c518` → `129e758a9b11819f` | build UUID only |
| Frameworks/LiveContainerShared.framework/LiveContainerShared | `4580999f36fed707` → `6b3c2bd49aa30986` | build UUID only |
| Frameworks/SideStoreSupport.framework/SideStoreSupport | `0ef76ed59a23685c` → `ef656f771517513f` | build UUID only |
| Frameworks/LCSourceManagerAddOn.dylib | `77b431846f5b4e9a` → `55a1fd0bb463f2c4` | build UUID only |
| Frameworks/TestJITLess.dylib | `562389aa6e851465` → `865aad1c88a1f214` | build UUID only |
| Frameworks/TweakLoader.dylib | `6dc74274d716f5c9` → `27c4049b9387cf41` | build UUID only |
| PlugIns/LaunchAppExtension.appex/LaunchAppExtension | `590200ad5df286bd` → `1933301042bfbb52` | build UUID only |
| PlugIns/LiveProcess.appex/LiveProcess | `8b1d76309185b309` → `735bde946c2d9e85` | build UUID only |
| PlugIns/ShareExtension.appex/ShareExtension | `1b59f2b853822d08` → `96e029f07cbb6a35` | build UUID only |
| Assets.car | `f208ddaf18f6c9b4` → `d77ac06266fcd2a5` | compile timestamp only (same 30 renditions) |

  (First 16 hex digits of SHA-256.) "Build UUID only": with the signatures removed, the two files are equal once the
  16-byte LC_UUID of one is replaced by the other's. The full per-file SHA-256 list is kept beside the package.

## Not established

The engine running; any iPhone; a real source, import, launch, pairing or certificate; whether data survives an
in-place update (the update trial is for that); restoring a backup (not qualified). Xcode archives are not
byte-reproducible, so this exact file, not a rebuild, is what a release would name.
