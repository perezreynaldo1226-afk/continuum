"""Extract the exact patched native policy and test it in temporary storage."""
import argparse, pathlib, shutil, subprocess, tempfile
p=argparse.ArgumentParser()
p.add_argument("--sidestore", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
args=p.parse_args()
source=(args.sidestore/"SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift").read_text()
start="// BEGIN CONTINUUM RENEWAL POLICY"
end="// END CONTINUUM RENEWAL POLICY"
assert source.count(start)==source.count(end)==1
core="import Foundation\nimport CryptoKit\n"+source.split(start,1)[1].split(end,1)[0]
if args.extract_only:
    print("Extraction PASS; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"): p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp)
    (tmp/"Policy.swift").write_text(core)
    target=tmp/"policy-tests"
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Policy.swift"),str(pathlib.Path(__file__).with_name("RenewalPolicyTests.swift")),"-o",str(target)],check=True)
    for scenario in ("pause","reopen","resume"):
        subprocess.run([str(target),scenario,str(tmp/"policy-data")],check=True)
