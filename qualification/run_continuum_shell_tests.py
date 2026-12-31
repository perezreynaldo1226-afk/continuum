"""Check the Continuum shell's wiring in the patched engine and run its signature, pin and launch tests."""
import argparse,pathlib,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
root=a.livecontainer/"LiveContainerSwiftUI"
world=(root/"Continuum/EngineWorld.swift").read_text()
if world.count("// BEGIN CONTINUUM ENGINE SIGNATURE")!=1 or world.count("// END CONTINUUM ENGINE SIGNATURE")!=1:
    raise RuntimeError("engine signature markers missing")
tabs=(root/"Views/LCTabView.swift").read_text()
if tabs.count("// BEGIN CONTINUUM SHELL")!=1 or "ContinuumShell(selection: $sharedModel.selectedTab" not in tabs:
    raise RuntimeError("shell wiring missing")
# The new files only read and launch through the engine: no network, signing, installing or account calls of their own.
for f in sorted((root/"Continuum").glob("*.swift")):
    s=f.read_text()
    for word in ("URLSession","signApp","installApp","removeApp","SecItem","Process(","removeItem"):
        if word in s:raise RuntimeError(f"{f.name} uses {word}")
    if f.name!="EngineWorld.swift" and "runApp" in s:raise RuntimeError(f"{f.name} launches on its own")
# Nothing may refuse an app on a date, or call a signature expired.
library=(root/"Continuum/ContinuumLibrary.swift").read_text()
for word in (".expired",".ready","Needs renewal","blocked","signature valid"):
    if word in library or word in world:raise RuntimeError(f"a date-based claim is back: {word}")
print("Shell wiring present; the Continuum files only read and launch through the engine.",flush=True)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    # EngineWorld.swift as patched (the iOS 17 marks don't apply on the Mac), over stand-in engine types.
    tmp=pathlib.Path(tmp);src=tmp/"EngineWorld.swift"
    src.write_text(world.replace("import SwiftUI\n","import Foundation\n").replace("@available(iOS 17.0, *)\n",""))
    binary=tmp/"shell-tests";here=pathlib.Path(__file__)
    subprocess.run(["swiftc","-parse-as-library",str(src),str(here.with_name("ContinuumShellStubs.swift")),
                    str(here.with_name("ContinuumShellTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
print("All Continuum shell tests passed.")
