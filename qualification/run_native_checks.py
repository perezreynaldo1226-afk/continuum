"""Mac-only native review tests; optional unsigned compile, never installs or signs."""
import argparse,hashlib,json,pathlib,platform,shutil,subprocess,sys,tempfile
from prepare_review import HERE
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
p.add_argument("--build",action="store_true",help="also build both targets without code signing")
p.add_argument("--host-scheme")
p.add_argument("--store-scheme")
a=p.parse_args()
if platform.system()!="Darwin" or not shutil.which("swiftc") or not shutil.which("xcodebuild"):
    p.error("Mac with Swift and Xcode required; no native tests run")
if a.build and not (a.host_scheme and a.store_scheme):
    p.error("specify both reviewed schemes from xcodebuild -list")
roots={"livecontainer":a.livecontainer.resolve(),"sidestore":a.sidestore.resolve()}
expected=json.loads((HERE/"patched_blob_manifest.json").read_text())
specs=json.loads((HERE/"baseline.json").read_text())["repositories"]
for key,spec in zip(roots,specs):
    root=roots[key]
    head=subprocess.check_output(["git","-C",str(root),"rev-parse","HEAD"]).decode().strip()
    if head!=spec["commit"]:p.error(f"{key} HEAD differs from reviewed base; use uncommitted review branch")
    changes=set(subprocess.check_output(["git","-C",str(root),"diff","--name-only","-z","HEAD"]).decode().strip("\0").split("\0"))
    if changes!=set(expected[key]):p.error(f"{key} modified tracked files differ from reviewed patch set")
    for path,sha in expected[key].items():
        if hashlib.sha256((root/path).read_bytes()).hexdigest()!=sha:p.error(f"{key}: unexpected bytes {path}")
    untracked=subprocess.check_output(["git","-C",str(root),"ls-files","--others","--exclude-standard"])
    if untracked.strip():p.error(f"{key} has untracked files; use clean dedicated review checkout")
    submods=subprocess.check_output(["git","-C",str(root),"submodule","status","--recursive"]).decode().splitlines()
    if any(not line.startswith(" ") for line in submods):p.error(f"{key} submodules not at pinned revisions")
def run(*args):subprocess.run(args,check=True)
host=str(roots["livecontainer"]);store=str(roots["sidestore"])
for script,opts in [
    ("run_journal_tests.py",["--sidestore",store]),
    ("run_renewal_policy_tests.py",["--sidestore",store]),
    ("run_warm_admission_tests.py",["--livecontainer",host]),
    ("run_guest_recovery_tests.py",["--livecontainer",host]),
    ("run_fence_tests.py",["--livecontainer",host,"--sidestore",store]),
    ("run_dashboard_tests.py",["--livecontainer",host,"--sidestore",store])
]:
    run(sys.executable,str(HERE/script),*opts)
run("sh",str(HERE/"run_profile_tests.sh"))
print("Native core tests passed; not full app compilation.")
projects=[(roots["sidestore"]/"AltStore.xcodeproj",a.store_scheme),(roots["livecontainer"]/"LiveContainer.xcodeproj",a.host_scheme)]
for project,scheme in projects:
    run("xcodebuild","-list","-project",str(project))
if a.build:
    with tempfile.TemporaryDirectory(prefix="continuum-build-") as tmp:
        for i,(project,scheme) in enumerate(projects):
            run("xcodebuild","-project",str(project),"-scheme",scheme,"-destination","generic/platform=iOS",
                "-configuration","Debug","-derivedDataPath",str(pathlib.Path(tmp)/str(i)),"CODE_SIGNING_ALLOWED=NO","build")
    print("Unsigned compile passed; no IPA or device installation.")
else:
    print("Scheme listing only; run --build with reviewed schemes to compile.")
