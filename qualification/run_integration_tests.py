"""Check how the Phase 3 parts are joined, and test tweak changes against apps in other processes."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--extract-only",action="store_true")
a=p.parse_args()
app=a.livecontainer/"LiveContainerSwiftUI"
def block(rel,name):
    text=(app/rel).read_text();start="// BEGIN CONTINUUM "+name;end="// END CONTINUUM "+name
    if text.count(start)!=1 or text.count(end)!=1:raise RuntimeError(name+" markers missing")
    return text.split(start,1)[1].split(end,1)[0]
tabs=(app/"Views/LCTabView.swift").read_text()
# Tweak changes are refused until this runs. The model that does it is made by
# the first line of the app, before any screen or link.
shared_model=(app/"Utilities/Shared.swift").read_text()
joined=re.sub(r"\s+"," ",shared_model.split("class SharedModel: ObservableObject {",1)[1].split(" init() {",1)[1].split("updateMultiLCStatus()",1)[0])
assert "LCTweakAdmission.configure( prepare: { try await MultitaskManager.preparing(apps: $0, onlyIfClosed: true, $1) }, change: { try MultitaskManager.changeApp(containers: $0, $1) } )" in joined
start=(app/"App/LiveContainerSwiftUIApp.swift").read_text()
assert re.search(r"\n    init\(\) \{\s*DataManager\.shared\.model\.",start)
assert sum(f.read_text().count("LCTweakAdmission.configure(") for f in a.livecontainer.glob("**/*.swift"))==1
# One screen, one link handler and one way to install from a repository.
assert tabs.count("LCReposView()")==1 and tabs.count('case "repos":')==1
model=(app/"Models/LCTab.swift").read_text()
assert model.count('LCTab(id: "repos"')==1 and re.search(r'if multiLCStatus == 0 \{\s*items\.append\(LCTab\(id: "repos"',model)
sources=[f for f in app.glob("**/*.swift")]
assert not any("InstallAppNotification" in f.read_text() for f in sources)
assert sum(f.read_text().count("sharedModel.repositoryImport = LCRepositoryPackage(") for f in sources)==1
assert "LCSourceManagerAddOn" not in (a.livecontainer/"LiveContainer/LCBootstrap.m").read_text()
# No switch is left for an AddOn that is never loaded.
assert "builtIns" not in (app/"Views/Settings/LCAddOnsView.swift").read_text()
# The only move that takes whatever is in the shared tweak folder.
data=(app/"Views/Settings/DataManagement/LCDataManagementView.swift").read_text()
move=re.sub(r"\s+"," ",data.split("for tweakFolderInUse in sharedTweakFolders {",1)[1].split("fm.moveItem",1)[0])
assert "if LCTweakCompatibility.isStagingDirectoryName(tweakFolderInUse) || ContinuumTweakKeys.shouldSkipDanglingSharedTweakItem(tweakFolderInUse, inUse: tweakFoldersInUse) { continue }" in move
# Nothing below a tweak folder is loaded or signed through a link.
loader=(a.livecontainer/"TweakLoader/TweakLoader.m").read_text()
load=loader.split("static NSString *loadTweakAtURL(",1)[1].split("\n}\n",1)[0].split("dlopen(",1)[0]
assert load.count("if (!ContinuumIsReal(")==2 and loader.count("getResourceValue")==0
assert loader.count("dlopen(tweakPath.UTF8String")==1
signing=(app/"Utilities/LCUtilsExtensions.swift").read_text()
assert signing.count("LCTweakCompatibility.isInside(executableURL, ")==signing.count(".executableURL")==2
tweak_files=loader.split("// BEGIN CONTINUUM TWEAK FILES",1)[1].split("// END CONTINUUM TWEAK FILES",1)[0]
print("PASS: Repos replaces Sources everywhere, and tweak changes ask the app admission")
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
manager="MultitaskSupport/MultitaskManager.swift"
core="".join(block(manager,name) for name in ("WARM ADMISSION","COORDINATION FENCE","GUEST RECOVERY"))
shared=(a.livecontainer/"LiveContainer/LCSharedUtils.m").read_text()
lock=shared.split("// BEGIN CONTINUUM APP CHANGE LOCK",1)[1].split("// END CONTINUUM APP CHANGE LOCK",1)[0]
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);work=tmp/"work";work.mkdir()
    (tmp/"Host.swift").write_text("import Foundation\nimport Darwin\n"+core)
    (tmp/"Tweaks.swift").write_text("import CryptoKit\nimport Darwin\nimport Foundation\n"+block("Models/LCTweakCompatibility.swift","TWEAK COMPAT CORE"))
    (tmp/"lock.c").write_text("#define _GNU_SOURCE\n#include <errno.h>\n#include <fcntl.h>\n#include <sys/file.h>\n#include <sys/stat.h>\n#include <unistd.h>\n"+lock+"int TestLockAppChanges(const char *path) { return ContinuumLockAppChanges(path); }\n"
        "#include <limits.h>\n#include <stdbool.h>\n#include <stdio.h>\n#include <string.h>\n"+tweak_files+"int TestIsReal(const char *folder, const char *name, int isFolder) { return ContinuumIsReal(folder, name, isFolder ? S_IFDIR : S_IFREG); }\n")
    (tmp/"lock.h").write_text("int TestLockAppChanges(const char *path);\nint TestIsReal(const char *folder, const char *name, int isFolder);\n")
    subprocess.run(["cc","-Wall","-Werror","-c",str(tmp/"lock.c"),"-o",str(tmp/"lock.o")],check=True)
    binary=tmp/"integration-tests"
    subprocess.run(["swiftc","-parse-as-library","-import-objc-header",str(tmp/"lock.h"),str(tmp/"lock.o"),str(tmp/"Host.swift"),str(tmp/"Tweaks.swift"),str(pathlib.Path(__file__).with_name("IntegrationTests.swift")),"-o",str(binary)],check=True)
    # It takes seconds. If it stops, the log has to show where.
    test=subprocess.Popen([str(binary),str(work)])
    try:code=test.wait(timeout=120)
    except subprocess.TimeoutExpired:
        if shutil.which("sample"):subprocess.run(["sample",str(test.pid),"1","-mayDie"],timeout=60)
        rows=subprocess.run(["ps","-axo","pid,ppid,stat,command"],capture_output=True,text=True,timeout=20).stdout.splitlines()
        print("\n".join(row for row in rows if str(binary) in row),flush=True)
        test.kill();test.wait()
        raise
    if code:raise SystemExit(f"Integration tests failed: {code}")
