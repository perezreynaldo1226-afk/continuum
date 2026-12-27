"""Extract native admission core and compile/test with a Swift compiler."""
import argparse, pathlib, shutil, subprocess, tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
args=p.parse_args()
source=(args.livecontainer/"LiveContainerSwiftUI/MultitaskSupport/MultitaskManager.swift").read_text()
start="// BEGIN CONTINUUM WARM ADMISSION"
end="// END CONTINUUM WARM ADMISSION"
assert source.count(start)==source.count(end)==1
core="import Foundation\n"+source.split(start,1)[1].split(end,1)[0]
if args.extract_only:
    print("Extraction PASS; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"): p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp)
    (tmp/"Warm.swift").write_text(core)
    target=tmp/"warm-tests"
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Warm.swift"),str(pathlib.Path(__file__).with_name("WarmAdmissionTests.swift")),"-o",str(target)],check=True)
    subprocess.run([str(target)],check=True)
