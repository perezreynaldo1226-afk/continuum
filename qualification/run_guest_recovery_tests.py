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
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);(tmp/"Recovery.swift").write_text(core)
    binary=tmp/"recovery-tests"
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Recovery.swift"),str(pathlib.Path(__file__).with_name("GuestRecoveryTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
