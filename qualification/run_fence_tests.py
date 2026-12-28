"""Compare exact patched Swift copies and exercise process-death recovery on Mac."""
import argparse,pathlib,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
p.add_argument("--extract-only",action="store_true")
args=p.parse_args()
start="// BEGIN CONTINUUM COORDINATION FENCE";end="// END CONTINUUM COORDINATION FENCE"
def extract(root,rel):
    s=(root/rel).read_text();assert s.count(start)==s.count(end)==1
    return s.split(start,1)[1].split(end,1)[0]
host=extract(args.livecontainer,"LiveContainerSwiftUI/MultitaskSupport/MultitaskManager.swift")
side=extract(args.sidestore,"SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift")
assert host==side,"protocol implementations differ"
print("Host and store fence source identical.")
if args.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);(tmp/"Fence.swift").write_text("import Foundation\nimport Darwin\n"+host)
    binary=tmp/"fence-tests"
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Fence.swift"),str(pathlib.Path(__file__).with_name("FenceTests.swift")),"-o",str(binary)],check=True)
    def run(mode,root):
        subprocess.run([str(binary),mode,str(root)],check=True)
        print("PASS:",mode)
    def storage(name):
        r=tmp/name;r.mkdir();run("host",r);return r
    def hold(mode,root):
        child=subprocess.Popen([str(binary),mode,str(root)],stdout=subprocess.PIPE,text=True)
        if child.stdout.readline().strip()!="READY":
            child.kill();child.wait();raise AssertionError("writer did not start")
        return child
    def stop(child):
        child.kill();child.wait(timeout=10)
    fresh=tmp/"fresh";fresh.mkdir()
    for mode in ("beforeHost","host","guest","blockMaintenance","release","normal"):
        run(mode,fresh)
    child=hold("holdReserved",fresh)
    try:run("active",fresh)
    finally:stop(child)
    run("recover",fresh);run("normal",fresh)
    dispatched=storage("dispatched");child=hold("holdDispatched",dispatched);stop(child)
    run("unknown",dispatched)
    missing=storage("missing");child=hold("holdReserved",missing);stop(child)
    run("missingOwner",missing)
    legacy=storage("legacy");run("legacyFixture",legacy);run("unknown",legacy)
    invalid=storage("invalidBoot");run("invalidBootStamp",invalid)
    corrupt=storage("corruptBoot");run("corruptBootStamp",corrupt)
    complete=storage("completeBoot");child=hold("holdDispatched",complete);stop(child)
    run("completeClearsBoot",complete)
    sym=storage("symlinkState");run("symlinkState",sym)
    big=storage("oversizedState");run("oversizedState",big)
    run("missingState",fresh)
    for i in range(20):
        r=storage(f"race-{i}")
        contenders=[subprocess.Popen([str(binary),mode,str(r)],stdout=subprocess.PIPE,text=True) for mode in ("raceGuest","raceMaintenance")]
        results=[c.communicate()[0].strip() for c in contenders]
        assert all(c.returncode==0 for c in contenders)
        assert sorted(results)==["ADMITTED","REJECTED"],results
        run("inspectRace",r)
    print("All process-exit and race tests passed.")
