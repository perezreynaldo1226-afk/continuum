"""Compile the actual patched bridge logic and test it with a fake transport."""
import argparse
from pathlib import Path
import subprocess
import tempfile
import uuid

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer", type=Path, required=True)
args = p.parse_args()

def extract(path, begin, end):
    source = (args.livecontainer / path).read_text()
    if source.count(begin) != 1 or source.count(end) != 1:
        p.error(f"bridge markers missing or ambiguous: {path}")
    return source.split(begin, 1)[1].split(end, 1)[0]

body = extract("SideStoreSupport/SideStore.swift",
               "// BEGIN continuum bridge primitives", "// END continuum bridge primitives")
gate_start = "    static func sideStoreRefreshIsRunning("
gate = gate_start + extract("LiveContainerSwiftUI/Utilities/LCUtilsExtensions.swift",
                            gate_start, "    static func openSideStore(")
with tempfile.TemporaryDirectory(prefix="bridge-tests-") as tmp:
    root = Path(tmp)
    module = root / "BridgePrimitives.swift"
    module.write_text("import Foundation\nimport Darwin\n" + body)
    gate_file = root / "RefreshGate.swift"
    gate_file.write_text("import Foundation\nimport Darwin\n"
                         "enum LCPath { static let docPath = URL(fileURLWithPath: \"/nonexistent\") }\n"
                         "enum RefreshGate {\n" + gate + "}\n")

    def build(test, *sources):
        runner = root / Path(test).stem
        subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(module), *map(str, sources),
                        str(Path(__file__).with_name(test)), "-o", str(runner)], check=True)
        return str(runner)

    subprocess.run([build("BridgeCompletionTests.swift")], check=True, timeout=30)
    lifecycle = build("BridgeLifecycleTests.swift", gate_file)
    subprocess.run([lifecycle], check=True, timeout=120)

    # The lock must follow a real process, including one that is killed.
    for mode, alive, dead in [("hold", "running blocked", "peerExited open"),
                              ("holdFinished", "succeeded open", "succeeded open")]:
        home = root / mode
        home.mkdir()
        request = str(uuid.uuid4()).upper()
        child = subprocess.Popen([lifecycle, mode, str(home), request], stdout=subprocess.PIPE, text=True)
        try:
            if child.stdout.readline().strip() != "READY":
                raise AssertionError("child process did not start")
            subprocess.run([lifecycle, alive, str(home), request], check=True, timeout=30)
        finally:
            child.kill()
            child.wait(timeout=10)
        subprocess.run([lifecycle, dead, str(home), request], check=True, timeout=30)
        print(f"PASS: killed process ({mode})")
