"""Compile the exact patched admission, fence and recovery cores and test them."""
import argparse,pathlib,shutil,subprocess,tempfile
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--extract-only",action="store_true")
a=p.parse_args()
source=(a.livecontainer/"LiveContainerSwiftUI/MultitaskSupport/MultitaskManager.swift").read_text()
core="import Foundation\nimport Darwin\n"
for name in ("WARM ADMISSION","COORDINATION FENCE","GUEST RECOVERY"):
    start="// BEGIN CONTINUUM "+name;end="// END CONTINUUM "+name
    if source.count(start)!=1 or source.count(end)!=1:raise RuntimeError("markers missing: "+name)
    core+=source.split(start,1)[1].split(end,1)[0]
# Only the Renewal tab may open the store while a change is pending, for one
# start and with nothing to install. Every other way in stays closed.
def text(path): return (a.livecontainer/path).read_text()
UI="LiveContainerSwiftUI/"
apps=text(UI+"Views/AppList/LCAppListOperations.swift")
assert sum(p.read_text().count("recovery: true") for p in a.livecontainer.glob("**/*.swift"))==2
assert apps.split("case .manageSigning:",1)[1].split("func ",1)[0].count("recovery: true")==2
assert "let recovery = recovery && urlStr == nil" in text(UI+"Utilities/LCUtilsExtensions.swift")
share=text("ShareExtension/ShareExtensionViewModel.swift")
assert "continuumDirectLaunchDenial(forSigningManager: true)" in share and "ecoveryLaunchDenial" not in share
shared=text("LiveContainer/LCSharedUtils.m")
rule=shared.split("+ (BOOL)continuumOpensForRecovery:",1)[1].split("\n}",1)[0]
for part in ('boolForKey:@"ContinuumOpenForRecovery"','isEqualToString:@"builtinSideStore"','![defaults objectForKey:@"launchAppUrlScheme"]'):assert part in rule
links=shared.split("+ (BOOL)launchToGuestAppWithURL:",1)[1].split("\n}",1)[0]
assert "continuumDirectLaunchDenialForSigningManager:" in links and "ecovery" not in links
boot=text("LiveContainer/LCBootstrap.m")
asked=boot.index("continuumOpensForRecovery:lcUserDefaults");used=boot.index("continuumRecoveryLaunchDenial")
assert asked<boot.index('removeObjectForKey:@"ContinuumOpenForRecovery"')<used
print("PASS: recovery opening is limited to the Renewal tab")
# Files of an installed app change only inside changeApp, and every way to open
# an app registers it under the same lock.
def body(source,name): return source.split(name,1)[1].split("\n    }\n",1)[0]
actions=text(UI+"Views/AppList/LCAppActions.swift")
assert "try changeApp(model) { try LCAppFileChange.remove(" in body(actions,"private func uninstall(")
assert "removeItem(atPath: bundlePath)" not in actions
install=body(apps,"private func installIpaFile(")
assert install.count("LCAppFileChange.replace(")==1 and "LCAppFileChange.replace(" in install.split("try changeApp(appToReplace) {",1)[1].split("} else {",1)[0]
assert install.index("patchExecAndSignIfNeed")<install.index("appToReplace != nil && !signSuccess")<install.index("try changeApp(appToReplace)")
assert "removeItem(at: outputFolder)" not in install and "temporaryDirectory" not in install
assert apps.count("installing = true")==1 and apps.count("= beginInstall()")==3
settings=text(UI+"Views/AppList/AppSettings/LCAppSettingsView.swift")
assert settings.count("moveFilesAtomicallyAfterPreflight(moves)")==settings.count("changeApp(containers: changeKeys) {\n                try LCUtils.moveFiles")==2
assert settings.count("ContinuumTweakKeys.moveKeys(from: src.path, to: dst.path)")==2
wrapper=source.split("class func changeApp<T>",1)[1].split("\n    }\n",1)[0]
assert "guard let coordinator else { throw" in wrapper and "mayBeOpenElsewhere(containers)" in wrapper
locks=boot.index("continuumAppChangeLock = [LCSharedUtils continuumLockAppChanges]",boot.index("continuumDirectLaunchDenialForSigningManager:NO"))
assert locks<boot.index("getContainerUsingLCSchemeWithFolderName:selectedContainer")<boot.index("= invokeAppMain(")
prepared=boot.index("continuumMayBePreparingKeys:launchKeys")
assert locks<prepared<boot.index("continuumReleaseAppChangeLock();",prepared)<boot.index("= invokeAppMain(")
owner=shared.split("+ (BOOL)continuumMayBePreparingKeys:(NSArray<NSString *> *)keys inRoot:",1)[1].split("\n}\n",1)[0]
for part in ("ContinuumPreparing-v1",'@"apps"','@"hostPID"','@"schema"','@"token"','@"boot"',"O_NOFOLLOW","O_NONBLOCK","S_ISREG","continuumAnyKey:"):assert part in owner
register=boot.index("[LCSharedUtils setContainerUsingByLC:")
assert boot.index("continuumLockAppChanges]")<register<boot.index("continuumReleaseAppChangeLock();",register)
# Installed apps are patched and signed only by an owner other copies can see.
model=text(UI+"Models/LCAppModel.swift")
assert model.count("patchExecAndSignIfNeed(")==1 and "patchExecAndSignIfNeed(" in body(model,"private func signAppFiles(")
sign=body(model,"func signApp(")
assert model.count("signAppFiles(")==3 and sign.count("signAppFiles(")==2
assert "onlyIfClosed: force" not in sign and "onlyIfClosed: true" in sign
assert "assertNotPreparing(apps: changeKeys + guestTweakKeys)" in sign
assert sign.index("appInfo is BuiltInSideStoreAppInfo")<sign.index("MultitaskManager.preparing(apps: tweakKeys, onlyIfClosed: true)")<sign.index("signAppFiles(")<sign.index("MultitaskManager.preparing(apps: keys, onlyIfClosed: true)")
assert sum(p.read_text().count("patchExecAndSignIfNeed(") for p in a.livecontainer.glob("**/*.swift"))==2
print("PASS: app files change only while the app is closed")
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);(tmp/"Recovery.swift").write_text(core)
    # The Objective-C launch path and Swift share this one lock.
    lock=shared.split("// BEGIN CONTINUUM APP CHANGE LOCK",1)[1].split("// END CONTINUUM APP CHANGE LOCK",1)[0]
    (tmp/"lock.c").write_text("#define _GNU_SOURCE\n#include <errno.h>\n#include <fcntl.h>\n#include <sys/file.h>\n#include <sys/stat.h>\n#include <unistd.h>\n"+lock+"int TestLockAppChanges(const char *path) { return ContinuumLockAppChanges(path); }\n")
    (tmp/"lock.h").write_text("int TestLockAppChanges(const char *path);\n")
    subprocess.run(["cc","-Wall","-Werror","-c",str(tmp/"lock.c"),"-o",str(tmp/"lock.o")],check=True)
    binary=tmp/"recovery-tests"
    subprocess.run(["swiftc","-parse-as-library","-import-objc-header",str(tmp/"lock.h"),str(tmp/"lock.o"),str(tmp/"Recovery.swift"),str(pathlib.Path(__file__).with_name("GuestRecoveryTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
