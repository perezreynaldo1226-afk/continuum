"""Check the Continuum shell's wiring in the patched engine and run its profile-reading tests."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
root=a.livecontainer/"LiveContainerSwiftUI"
start="// BEGIN CONTINUUM ENGINE SIGNATURE";end="// END CONTINUUM ENGINE SIGNATURE"
world=(root/"Continuum/EngineWorld.swift").read_text()
if world.count(start)!=1 or world.count(end)!=1:raise RuntimeError("engine signature markers missing")
tabs=(root/"Views/LCTabView.swift").read_text()
if tabs.count("// BEGIN CONTINUUM SHELL")!=1 or "ContinuumShell(selection: $sharedModel.selectedTab" not in tabs:
    raise RuntimeError("shell wiring missing")
# The new files only read and launch through the engine: no network, signing, installing or account calls of their own.
for f in sorted((root/"Continuum").glob("*.swift")):
    s=f.read_text()
    for word in ("URLSession","signApp","installApp","removeApp","SecItem","Process(","FileManager.default.removeItem"):
        if word in s:raise RuntimeError(f"{f.name} uses {word}")
    if f.name!="EngineWorld.swift" and "runApp" in s:raise RuntimeError(f"{f.name} launches on its own")
print("Shell wiring present; the Continuum files only read and launch through the engine.")
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);src=tmp/"Signature.swift"
    src.write_text("import Foundation\nenum ThreadReadiness { case ready, expired, unknown }\n"+world.split(start,1)[1].split(end,1)[0])
    binary=tmp/"shell-tests"
    subprocess.run(["swiftc","-parse-as-library",str(src),str(pathlib.Path(__file__).with_name("ContinuumShellTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
print("All Continuum shell tests passed.")
