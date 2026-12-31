#!/bin/sh
# Real-tap UI tests for the five-tab prototype: iOS Simulator only, unsigned (CODE_SIGNING_ALLOWED=NO), no device.
# Generates a disposable Xcode project in OUTPUT_DIR around exactly the sources build.sh compiles, then runs
# xcodebuild test on the given simulator. Usage: sh uitest.sh OUTPUT_DIR SIMULATOR_UDID [-only-testing:...]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?output folder}; udid=${2:?simulator udid}; shift 2
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
sh "$here/build.sh" "$out/plain" >/dev/null              # The plain build first; it also fetches ChatGPT's pinned sources.
pin=$(cat "$here/CHATGPT_PIN"); theirs="${THEIRS:-$out/plain/chatgpt-$pin/design/phase5}"
proj="$out/project"; rm -rf "$proj"; mkdir -p "$proj/App" "$proj/UITests" "$proj/Continuum.xcodeproj"
cp "$here"/Sources/*.swift "$here"/../Design/ContinuumDesign.swift "$here"/../Thread/ContinuumThread.swift \
   "$here"/../LibraryLab/Sources/LibraryLab.swift "$here"/../AdvancedLab/Sources/AdvancedLab.swift \
   "$here"/../ShareLab/Sources/ShareLab.swift \
   "$theirs"/ActivityLab/Sources/ActivityStudy.swift "$theirs"/DiscoveryLab/Sources/DiscoveryStudy.swift \
   "$theirs"/EcosystemLab/Sources/EcosystemStudy.swift "$theirs"/SettingsLab/Sources/SettingsStudy.swift "$proj/App/"
[ -f "$here/../Design/ContinuumInteraction.swift" ] && cp "$here/../Design/ContinuumInteraction.swift" "$proj/App/"
cp -R "$theirs/SettingsLab/IconPreviews" "$proj/IconPreviews"
cp "$here/Info.plist" "$proj/Info.plist"
cp "$here/../LibraryLab/Resources/Library.xcstrings" "$proj/App/"   # Xcode compiles the catalog itself here.
cp "$here"/UITests/*.swift "$proj/UITests/"
cat > "$proj/Continuum.xcodeproj/project.pbxproj" <<'PBX'
// !$*UTF8*$!
{
	archiveVersion = 1;
	classes = {
	};
	objectVersion = 77;
	objects = {
		AA0000000000000000000001 = {isa = PBXProject; attributes = {BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2700; LastUpgradeCheck = 2700; TargetAttributes = {AA0000000000000000000021 = {TestTargetID = AA0000000000000000000011;};};}; buildConfigurationList = AA0000000000000000000040; compatibilityVersion = "Xcode 15.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); mainGroup = AA0000000000000000000002; minimizedProjectReferenceProxies = 1; preferredProjectObjectVersion = 77; productRefGroup = AA0000000000000000000003; projectDirPath = ""; projectRoot = ""; targets = (AA0000000000000000000011, AA0000000000000000000021); };
		AA0000000000000000000002 = {isa = PBXGroup; children = (AA0000000000000000000004, AA0000000000000000000005, AA0000000000000000000003); sourceTree = "<group>"; };
		AA0000000000000000000003 = {isa = PBXGroup; children = (AA0000000000000000000006, AA0000000000000000000007); name = Products; sourceTree = "<group>"; };
		AA0000000000000000000004 = {isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; };
		AA0000000000000000000005 = {isa = PBXFileSystemSynchronizedRootGroup; path = UITests; sourceTree = "<group>"; };
		AA0000000000000000000006 = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Continuum.app; sourceTree = BUILT_PRODUCTS_DIR; };
		AA0000000000000000000007 = {isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = ContinuumUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR; };
		AA0000000000000000000011 = {isa = PBXNativeTarget; buildConfigurationList = AA0000000000000000000041; buildPhases = (AA0000000000000000000012, AA0000000000000000000013, AA0000000000000000000014); buildRules = (); dependencies = (); fileSystemSynchronizedGroups = (AA0000000000000000000004); name = Continuum; productName = Continuum; productReference = AA0000000000000000000006; productType = "com.apple.product-type.application"; };
		AA0000000000000000000012 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
		AA0000000000000000000013 = {isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
		AA0000000000000000000014 = {isa = PBXShellScriptBuildPhase; buildActionMask = 2147483647; files = (); inputPaths = (); name = "Icon previews"; outputPaths = (); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/sh; shellScript = "mkdir -p \"$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/IconPreviews\" && cp \"$SRCROOT\"/IconPreviews/*.png \"$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/IconPreviews/\"\n"; alwaysOutOfDate = 1; };
		AA0000000000000000000021 = {isa = PBXNativeTarget; buildConfigurationList = AA0000000000000000000042; buildPhases = (AA0000000000000000000022); buildRules = (); dependencies = (AA0000000000000000000023); fileSystemSynchronizedGroups = (AA0000000000000000000005); name = ContinuumUITests; productName = ContinuumUITests; productReference = AA0000000000000000000007; productType = "com.apple.product-type.bundle.ui-testing"; };
		AA0000000000000000000022 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
		AA0000000000000000000023 = {isa = PBXTargetDependency; target = AA0000000000000000000011; targetProxy = AA0000000000000000000024; };
		AA0000000000000000000024 = {isa = PBXContainerItemProxy; containerPortal = AA0000000000000000000001; proxyType = 1; remoteGlobalIDString = AA0000000000000000000011; remoteInfo = Continuum; };
		AA0000000000000000000040 = {isa = XCConfigurationList; buildConfigurations = (AA0000000000000000000050); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
		AA0000000000000000000041 = {isa = XCConfigurationList; buildConfigurations = (AA0000000000000000000051); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
		AA0000000000000000000042 = {isa = XCConfigurationList; buildConfigurations = (AA0000000000000000000052); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
		AA0000000000000000000050 = {isa = XCBuildConfiguration; buildSettings = {SDKROOT = iphoneos; SUPPORTED_PLATFORMS = iphonesimulator; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 5.0; CODE_SIGNING_ALLOWED = NO; CODE_SIGNING_REQUIRED = NO; CODE_SIGN_IDENTITY = ""; ENABLE_USER_SCRIPT_SANDBOXING = NO; ONLY_ACTIVE_ARCH = YES; SWIFT_OPTIMIZATION_LEVEL = "-Onone"; DEBUG_INFORMATION_FORMAT = dwarf; ENABLE_TESTABILITY = YES; ALWAYS_SEARCH_USER_PATHS = NO; }; name = Debug; };
		AA0000000000000000000051 = {isa = XCBuildConfiguration; buildSettings = {INFOPLIST_FILE = Info.plist; GENERATE_INFOPLIST_FILE = NO; PRODUCT_NAME = Continuum; PRODUCT_BUNDLE_IDENTIFIER = design.continuum.prototype; OTHER_SWIFT_FLAGS = "-D CONTINUUM_INTEGRATED"; TARGETED_DEVICE_FAMILY = "1,2"; }; name = Debug; };
		AA0000000000000000000052 = {isa = XCBuildConfiguration; buildSettings = {GENERATE_INFOPLIST_FILE = YES; PRODUCT_NAME = ContinuumUITests; PRODUCT_BUNDLE_IDENTIFIER = design.continuum.prototype.uitests; TEST_TARGET_NAME = Continuum; TARGETED_DEVICE_FAMILY = "1,2"; }; name = Debug; };
	};
	rootObject = AA0000000000000000000001;
}
PBX
mkdir -p "$proj/Continuum.xcodeproj/xcshareddata/xcschemes"
cat > "$proj/Continuum.xcodeproj/xcshareddata/xcschemes/Continuum.xcscheme" <<'SCHEME'
<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2700" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "AA0000000000000000000011" BuildableName = "Continuum.app" BlueprintName = "Continuum" ReferencedContainer = "container:Continuum.xcodeproj"></BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "" selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn" shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
         <TestableReference skipped = "NO">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "AA0000000000000000000021" BuildableName = "ContinuumUITests.xctest" BlueprintName = "ContinuumUITests" ReferencedContainer = "container:Continuum.xcodeproj"></BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "" selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "AA0000000000000000000011" BuildableName = "Continuum.app" BlueprintName = "Continuum" ReferencedContainer = "container:Continuum.xcodeproj"></BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
SCHEME
cd "$proj"
rm -rf "$out/results.xcresult"
xcodebuild test -project Continuum.xcodeproj -scheme Continuum -destination "id=$udid" -derivedDataPath "$out/derived" \
    -resultBundlePath "$out/results.xcresult" CODE_SIGNING_ALLOWED=NO "$@"
