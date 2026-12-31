"""Extract the actual review state from LCSettingsView; no device/account calls."""
import argparse
import pathlib
import shutil
import subprocess
import tempfile

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
a = p.parse_args()
root = a.livecontainer / "LiveContainerSwiftUI"
engine = (root / "Views/Settings/LCSettingsView.swift").read_text()
wrapper = (root / "Continuum/ContinuumSettingsHome.swift").read_text()
begin = "// BEGIN CONTINUUM CERTIFICATE HANDOFF REVIEW"
end = "// END CONTINUUM CERTIFICATE HANDOFF REVIEW"
if engine.count(begin) != 1 or engine.count(end) != 1:
    raise RuntimeError("missing review state")
if 'Button("Review request…") { showEngine = true }' not in wrapper:
    raise RuntimeError("pending link is not accessible")
if "certificateReview.take(link, allowed: allowed)" not in engine:
    raise RuntimeError("confirmation does not take reviewed link")
if 'if showCertificateReview { return }' not in engine:
    raise RuntimeError("second request can replace the visible request")
if "certificateReview.cancel()" not in engine:
    raise RuntimeError("cancel missing")
print("Review state extraction and route checks passed.")
if a.extract_only:
    print("No Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):
    p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(tmp)
    source = root / "Review.swift"
    source.write_text("import Foundation\n" + engine.split(begin,1)[1].split(end,1)[0])
    binary = root / "review"
    subprocess.run(["swiftc", "-parse-as-library", str(source),
                    str(pathlib.Path(__file__).with_name("CertificateHandoffReviewTests.swift")),
                    "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
