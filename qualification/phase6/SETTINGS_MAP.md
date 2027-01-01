# Settings map: every LiveContainer and SideStore setting, and where it goes in native Continuum

Owner decision, 2026-12-31: Continuum is one native app. LiveContainer and SideStore are engines underneath, and none of
their own screens or sheets are shown. This map lists every setting both upstream apps have, what it does, and where it
goes in Continuum. It was read from the pinned sources (LiveContainer 9f1b58f and SideStore 6c257ac with the Phase 6
patches, SideSign 752d1ef): `LCSettingsView.swift`, `AltStore/Settings/SettingsViewController.swift`,
`SideStore/Views/Settings/**`, and `UserDefaults+AltStore.swift` (the defaults at its `register(defaults:)`).

**Where each setting goes:**
- **Native:** a Continuum screen shows it, under the tab and section named.
- **Fixed:** Continuum sets the engine value itself, and the owner doesn't see it. The reason is given.
- **Diagnostics:** in Settings › Advanced › Diagnostics, off by default, worded in Continuum's terms.
- **Dropped:** not shown, and the engine keeps a safe default.

Today, Continuum's Settings has a few native rows plus two rows that open the upstream screens: "Advanced" opens
LiveContainer's settings, and "SideStore" opens SideStore's. Part 6 of the plan (#90) removes both rows once everything
below is native.

## Found while mapping, to fix in part 1

| Setting | Upstream default | Problem | Continuum |
|---|---|---|---|
| `useOnDeviceAnisette` | **true** | Downloads an ADI library from a third-party server list at runtime (`AnisetteDataManager.downloadAndCacheLibs`). That is a moving binary, and Apple refuses such identities for the Xcode token. | **Fixed: false.** Anisette comes only from the owner's private server (mTLS). |
| `isDebugModeEnabled` | forced **true** ("temporarily … in nightlies") | Unlocks SideStore's developer options. | **Fixed: false.** |
| `permissionCheckingDisabled` | **true** | `VerifyAppOperation` skips checking an app's permissions against what its (v2) source declares. | **Fixed: false:** the check runs. |
| `disableAnisetteRotation` | false | Rotates across public servers. | **Fixed:** only the private server, with no list and no rotation. |
| `CertificateProvisioningFlow.replaceCertificate` | (code) | With no key for the portal's certificates, it offers to revoke *every* iOS development certificate, including the one Continuum is signed with. | **Fixed in code:** never offered for the running bundle's certificate; see part 1. |

## Account and certificate (part 1)

| Upstream | What it does | Continuum |
|---|---|---|
| SideStore › Sign in / Account (`signIn`, `account`, `AccountVerificationRow`) | Apple ID sign-in (SRP, 2FA), team, account check | **Native:** Settings › Apple Account. Sign in, 2FA, team, status. Only through the private server. |
| SideStore › Sign out (`SignOutAlertViewController`, `keep*AfterLogout`, all default true) | Sign out; keep certificates, anisette data and headers | **Native:** Settings › Apple Account › Sign Out. Keeps the certificate (fixed), with one plain sentence about what stays. |
| SideStore › Import/Export account (`ImportAccountAlertController`, `ExportAccountAlertViewController`) | Moves a signed-in session between devices | **Dropped:** a session with tokens leaving the phone; no replay. |
| SideStore › Reset ADI (`ResetAdiAlertViewController`) | Throws away the anisette identity | **Diagnostics:** "Forget this iPhone's Apple identity", typed confirmation. |
| SideStore › Certificate Management (`CertificatesView`, `CertificateExporter`, `PrivateKeyTextInputView`, `SetCertificateAlert`, `SignableCertificatesList`) | Lists, imports, exports and chooses signing certificates, pastes private keys | **Native, reduced:** Settings › Certificate. *One* certificate, the shared one: ready or missing, expiry, team. No export, no pasted keys. |
| SideStore › Revoke certificates (`RevokeCertificatesAlertViewController`, `RevokeAlertViewController`) | Revokes portal certificates | **Native, guarded:** only when a new certificate needs room. Never lists the running bundle's certificate, and the owner confirms each one. |
| LiveContainer › Import Certificate / Import from SideStore / Remove certificate (`importCertificate*`, `removeCertificate`) | Copies a certificate into `LCCertificateData` / `LCCertificatePassword` | **Gone:** LiveContainer reads the shared certificate itself (`LCUtils.certificateData`, `LCSharedUtils.certificatePassword`, changed in part 1). Nothing to import or copy. |
| LiveContainer › JIT-less mode, JIT-less diagnose (`jitLess`, `LCJITLessDiagnoseView`) | Signs apps without JIT; checks the certificate and team | **Native:** always on (required since iOS 26). "Check signing" under Settings › Certificate, in plain words. |

## Signing and installing apps (parts 2 and 3)

| Upstream | What it does | Continuum |
|---|---|---|
| `isInstallConfirmationEnabled` (true) | Asks before installing | **Native:** Library › app sheet; the confirmation is the native review sheet. |
| `isAutoLaunchAppAfterInstallEnabled` (false) | Opens an app when it's installed | **Native:** Settings › Library › "Open apps after adding". |
| `isClearCustomizationsOnUninstallEnabled` (true) | Removes per-app changes with the app | **Fixed: true.** |
| `customizeInfoPlist`, `customizeEntitlements`, `customizeAppId`, `customizeAppIcon`, `customizeProvisioningProfile`, `customizeAppExtensions` (prompt), `preferSheetFor*` | Per-install changes to an app's plist, entitlements, id, icon, profile and extensions | **Native, per app:** Library › app › Advanced. Off by default, and each change is shown before signing. |
| `appImportSourceMode` (prompt) | Where an imported IPA comes from | **Native:** the import sheet. |
| `autoFixAppGroupIDs` | Rewrites an app's group to `group.<bundle id>` without asking | **Fixed: ask.** The question is a native sheet. |
| `preferResignedIPA` (true), `isExportResignedAppEnabled` (false) | Keeps or exports the re-signed IPA | **Fixed:** keep; export **dropped** (a signed artifact leaving the app). |
| `isBundleIDVerificationEnabled`, `isiOSVersionVerificationEnabled`, `isAppVersionVerificationEnabled`, `isChecksumVerificationEnabled` (true), `isFileSizeVerificationEnabled` (false), `appVerificationDisabled` (false) | Checks a downloaded app against its source | **Fixed: all on, size included.** Not switchable. |
| LiveContainer › Don't sign (`dontSign`) | Runs an app without signing it | **Dropped:** JIT-less needs signing. |
| LiveContainer › Inject LiveContainer itself (`injectLCItself`) | Loads LiveContainer's code into a guest app | **Diagnostics.** |
| LiveContainer › Strict hiding, switch without asking, open web pages without asking | Hiding and opening behaviour | **Native already:** Settings › Hiding, opening and switching apps. |
| LiveContainer › Multitasking (`multitaskDesc`), `isIdleTimeoutDisableEnabled` (true) | Apps in windows; keep the screen awake | **Native:** Activity › Open apps already shows them; the switches go under Settings › Library. |
| LiveContainer › Tweaks (`LCTweaksView`) | Add-ons injected into apps | **Native:** Library › app › Add-ons (already admitted in Phase 3), signed with the shared certificate. |
| LiveContainer › Multiple LiveContainers (`multiLC`, `LCMultiLCManagementView`) | A second LiveContainer copy | **Native already:** "An extra Continuum" (Settings). |
| SideStore › `isAppLimitDisabled`, `isCowExploitSupported`, MacDirtyCow | The 3-app limit bypass through an exploit | **Dropped.** |
| `activeAppLimitIncludesExtensions`, `legacySideloadedApps`, `isLegacyDeactivationSupported` | App-limit bookkeeping | **Fixed:** engine values. |

## Sources (part 3)

| Upstream | What it does | Continuum |
|---|---|---|
| SideStore › Sources tab, `defaultSourceIDs` | Adds and removes sources | **Native already:** Discover. Defaults: none added without the owner. |
| `responseCachingDisabled` (false) | Network cache for sources | **Fixed: false.** |
| `isBetaUpdatesEnabled`, `betaUdpatesTrack`, Beta Testing section | SideStore's own beta channel | **Dropped:** Continuum updates only through its signed releases. |
| `preferredAppSorting` | Sort order | **Native:** Library and Discover sort. |

## Renewal (part 4)

| Upstream | What it does | Continuum |
|---|---|---|
| `isBackgroundRefreshEnabled` (true), `isBackgroundServiceEnabled`, `backgroundServiceMode` | Renews apps in the background | **Native:** Activity › Renewal, "Renew automatically". The mode is fixed. |
| `isCellularRefreshEnabled` (false), `turnOn/OffDataShortcutName` | Renews on cellular, with Shortcuts that switch data | **Native:** Activity › Renewal, "Also on cellular". Shortcut names fixed. |
| Add to Siri (`addToSiri`) | A Shortcut that renews | **Native:** Activity › Renewal › "Add to Shortcuts". |
| View Refresh Attempts (`RefreshAttemptsViewController`) | History of renewals | **Native already:** Activity › Recent renewals. |

## Device, pairing and connection (part 5)

| Upstream | What it does | Continuum |
|---|---|---|
| Pairing File Management (`PairingFileManagementView`, `PairingFileDetailView`, `PairingFileEditAlert`, `pairingFileEditSuppressedSHAs`, `isPairingReset`) | Shows, replaces and edits the pairing file | **Native:** Ecosystem › This iPhone › Pairing: valid or missing; replace from Files. No editing. |
| Wireless pairing (`WirelessPairView`, `WirelessPairTargetDialog`) | Pairs over the network | **Diagnostics** until qualified. |
| Connection Configuration (`ConnectionConfigView`, `useLocalVPN` (true), `acceptIPv6ConnectionConfig`, `enableEMPforWireguard`, `alwaysShowWireGuardConfig`) | How the app reaches its own iPhone (LocalDevVPN or WireGuard) | **Native:** Ecosystem › This iPhone › Connection: "LocalDevVPN: connected / off". Fixed: LocalDevVPN, IPv4. |
| Network Discovery (`BonjourDiscoveryView`) | Finds devices on the network | **Diagnostics.** |
| `minimuxerGatewayBackend`, `isMinimuxerBackendHotswapEnabled`, `remotePairingPortOverride`, `lastDiscoveredRemotePairingPort`, `isAutoRetryRemotePairingPortEnabled` (true), `deviceProbeTimeoutOverride`, `activePairingProtocol`, `preferredPairingProtocol` | Transport internals | **Fixed:** engine values, no retries beyond the engine's. |
| `isDeviceRegistered` | Whether Apple knows this iPhone | **Native:** read-only, Ecosystem › This iPhone. |
| SideJITServer (`isSideJITServerEnabled`, `textInputSideJITServerurl`, `SideJITServerConfigView`); LiveContainer › JIT enabler, address, UDID | JIT through a helper server | **Diagnostics:** JIT-less is the way on iOS 26 and later. |

## Apple developer account details

| Upstream | What it does | Continuum |
|---|---|---|
| Developer Portal Services (`DeveloperServicesView`: App IDs, app groups, certificates, devices, profiles, `CreateManualProfileView`; `DeveloperPortalProxy.deleteAppID`) | Lists the account's App IDs, groups, certificates, devices and profiles; creates profiles by hand; deletes App IDs | **Native, read-only:** Settings › Apple Account › "What Apple has": the counts and lists. Deleting and creating by hand are **dropped**: they change the account. |
| Profile Management (`ProfileManagementView`, `SelectProfile`, `SetProfileAlert`) | Chooses the profile an app is signed with | **Fixed:** the engine chooses (`SideStore_Primary_Profile_Selection`). |

## Anisette

| Upstream | What it does | Continuum |
|---|---|---|
| Anisette Servers (`AnisetteServerList`, `menuAnisette*`, `customAnisetteURL`, `textInputAnisetteURL`, `defaultServerURL`, `isAnisetteOfflineMode`, remote server lists) | Chooses public anisette servers | **Replaced:** Settings › Apple Account › "Private server": set up once from the Mac's file, with status. No public servers. |
| `customAnisette*` headers (client info, user agent, device id, serial, routing, locale, time zone, Xcode version) | Overrides identity headers by hand | **Dropped.** |
| Anisette data view (`AnisetteDataView`) | Shows the headers | **Diagnostics**, with the one-time password and machine id masked. |

## Storage, backup, diagnostics and about

| Upstream | What it does | Continuum |
|---|---|---|
| LiveContainer › Data management, Storage management | App data, containers, space | **Native already:** Settings › "Space used, app data and containers". |
| SideStore › Clear Cache (`CacheManagementView`) | Removes cached downloads | **Native:** the same screen, "Clear downloads". |
| SideStore › Storage Explorer (`StorageExplorerView`) | Browses the app's files | **Diagnostics.** |
| SideStore › Backup & Restore (`BackupAndRestoreView`, `skipNonCopyableBackupFiles`) | SideStore's own app backups | **Native, part 2 or later:** Library › app › Backup, once restore is tested. Until then **diagnostics**. |
| SideStore › Health Check (`HealthCheckView`) | Checks the setup | **Native:** Settings › "Check Continuum", one list of plain results. |
| SideStore › Error Log, Console (`ErrorLogViewController`, `ConsoleLogView`), `isRotateLogsOnStartupEnabled` (true), verbose logging switches | Logs | **Diagnostics**, with private values masked. |
| SideStore › Developer Options, Experimental Features, `recreateDatabaseOnNextStart` | Developer switches | **Dropped**, with debug mode fixed off. |
| SideStore › Display (`AltAppIconsViewController`), User Customizations › theme (`ThemePickerView`); LiveContainer › dark mode icon, frame icon | Icons and themes | **Native:** Settings › Interface, Continuum's own design. Upstream themes dropped. |
| SideStore › Instructions, `hasCompletedOnboarding`, `firstLaunch` | First-run help | **Native already:** Settings › Getting started. |
| SideStore › Credits, Software Licenses; LiveContainer › About | Credits and licenses | **Native already:** About Continuum › "Built on", licenses kept. |
| SideStore › Patreon, Send Feedback | Upstream donations and feedback | **Dropped.** |
| LiveContainer › Clear notifications | Removes its notifications | **Native:** Settings › Notifications. |

## Limits of this map
- It comes from reading the code, not from running each setting on the iPhone.
- The "Fixed" values are proposals for review, and each one lands in the part that uses it, with a test.
- Some screens read more settings internally than their names show. Each part confirms its screens before removing the
  upstream one.
