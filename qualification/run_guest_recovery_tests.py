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
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);(tmp/"Recovery.swift").write_text(core)
    binary=tmp/"recovery-tests"
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Recovery.swift"),str(pathlib.Path(__file__).with_name("GuestRecoveryTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
