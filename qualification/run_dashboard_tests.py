"""Compare exact native advisory summary and run its Swift decoding tests."""
import argparse,pathlib,tempfile,subprocess,shutil
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
p.add_argument("--extract-only",action="store_true")
a=p.parse_args()
start="// BEGIN CONTINUUM DASHBOARD SNAPSHOT";end="// END CONTINUUM DASHBOARD SNAPSHOT"
def extract(root,rel):
    s=(root/rel).read_text()
    if s.count(start)!=1 or s.count(end)!=1:raise RuntimeError("snapshot markers missing")
    return s.split(start,1)[1].split(end,1)[0]
host=extract(a.livecontainer,"LiveContainerSwiftUI/Models/LCRenewalSummary.swift")
side=extract(a.sidestore,"SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift")
if host!=side:raise RuntimeError("snapshot contract mismatch")
print("Snapshot contracts identical.")
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);src=tmp/"Snapshot.swift";src.write_text("import Foundation\n"+host)
    binary=tmp/"snapshot-tests"
    subprocess.run(["swiftc","-parse-as-library",str(src),str(pathlib.Path(__file__).with_name("DashboardSnapshotTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary),str(tmp)],check=True)
