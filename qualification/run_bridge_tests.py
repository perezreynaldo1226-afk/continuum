"""Compile the actual patched bridge primitives and test them on macOS."""
import argparse
from pathlib import Path
import subprocess
import tempfile

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer", type=Path, required=True)
args = p.parse_args()
source = (args.livecontainer / "SideStoreSupport/SideStore.swift").read_text()
begin = "// BEGIN continuum bridge primitives"
end = "// END continuum bridge primitives"
if source.count(begin) != 1 or source.count(end) != 1:
    p.error("bridge primitive markers missing or ambiguous")
body = source.split(begin, 1)[1].split(end, 1)[0]
with tempfile.TemporaryDirectory(prefix="bridge-tests-") as tmp:
    root = Path(tmp)
    module = root / "BridgePrimitives.swift"
    module.write_text("import Foundation\n" + body)
    runner = root / "bridge-tests"
    subprocess.run(["swiftc", "-parse-as-library", str(module),
                    str(Path(__file__).with_name("BridgeCompletionTests.swift")),
                    "-o", str(runner)], check=True)
    subprocess.run([str(runner)], check=True, timeout=30)
