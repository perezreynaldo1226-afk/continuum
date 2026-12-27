"""Extract the actual patched Foundation journal and compile a process-boundary test.
Requires a Swift compiler. Never accesses a real app group or signing credentials.
"""
import argparse
import pathlib
import shutil
import subprocess
import tempfile

START = "// BEGIN CONTINUUM REFRESH JOURNAL (Foundation-only core)"
END = "// END CONTINUUM REFRESH JOURNAL"
REL = "SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift"

def extract(root):
    source = (root / REL).read_text()
    if source.count(START) != 1 or source.count(END) != 1:
        raise RuntimeError("expected unique journal markers in patched file")
    return "import Foundation\n" + source.split(START, 1)[1].split(END, 1)[0]

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--sidestore", type=pathlib.Path, required=True)
    p.add_argument("--extract-only", action="store_true")
    args = p.parse_args()
    core = extract(args.sidestore)
    if args.extract_only:
        print(f"Extraction check passed: {len(core)} characters; NO Swift tests run")
        return
    if not shutil.which("swiftc"):
        p.error("Swift compiler unavailable; no native tests run")
    with tempfile.TemporaryDirectory(prefix="continuum-journal-test-") as tmp:
        tmp = pathlib.Path(tmp)
        (tmp / "Journal.swift").write_text(core)
        binary = tmp / "JournalTests"
        subprocess.run(["swiftc", "-parse-as-library", str(tmp / "Journal.swift"),
                        str(pathlib.Path(__file__).with_name("JournalTests.swift")), "-o", str(binary)], check=True)
        storage = tmp / "records"
        for scenario in ("begin", "recover", "report", "check"):
            subprocess.run([str(binary), scenario, str(storage)], check=True)
        print("All four separate-process journal scenarios passed.")
if __name__ == "__main__":
    main()
