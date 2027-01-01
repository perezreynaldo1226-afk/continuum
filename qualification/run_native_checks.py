"""Mac-only native review tests; optional unsigned compile, never installs or signs."""
import argparse,json,pathlib,platform,shutil,subprocess,sys,tempfile
from prepare_review import HERE,check_applied
from build_provenance import verify_project_lock, verify_checkouts, verify_artifacts
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
p.add_argument("--build",action="store_true",help="also build both targets without code signing")
p.add_argument("--host-scheme")
p.add_argument("--store-scheme")
a=p.parse_args()
if platform.system()!="Darwin" or not shutil.which("swiftc") or not shutil.which("xcodebuild"):
    p.error("Mac with Swift and Xcode required; no native tests run")
if a.build and not (a.host_scheme and a.store_scheme):
    p.error("specify both reviewed schemes from xcodebuild -list")
roots={"livecontainer":a.livecontainer.resolve(),"sidestore":a.sidestore.resolve()}
expected=json.loads((HERE/"patched_blob_manifest.json").read_text())
baseline=json.loads((HERE/"baseline.json").read_text())
specs=baseline["repositories"]
def check_sources(key,spec):
    try:check_applied(roots[key],spec,expected[key])
    except (RuntimeError,ValueError) as e:p.error(f"{key}: {e}; use clean dedicated review checkout")
for key,spec in zip(roots,specs):
    root=roots[key]
    head=subprocess.check_output(["git","-C",str(root),"rev-parse","HEAD"]).decode().strip()
    if head!=spec["commit"]:p.error(f"{key} HEAD differs from reviewed base; use uncommitted review branch")
    check_sources(key,spec)
    submods=subprocess.check_output(["git","-C",str(root),"submodule","status","--recursive"]).decode().splitlines()
    if any(not line.startswith(" ") for line in submods):p.error(f"{key} submodules not at pinned revisions")
def run(*args):subprocess.run(args,check=True)
run(sys.executable,str(HERE/"test_build_provenance.py"))
run(sys.executable,str(HERE/"test_source_coverage.py"))
host=str(roots["livecontainer"]);store=str(roots["sidestore"])
failed=[]
for script,opts in [
    ("run_journal_tests.py",["--sidestore",store]),
    ("run_renewal_policy_tests.py",["--sidestore",store]),
    ("run_warm_admission_tests.py",["--livecontainer",host]),
    ("run_guest_recovery_tests.py",["--livecontainer",host]),
    ("run_fence_tests.py",["--livecontainer",host,"--sidestore",store]),
    ("run_device_transaction_tests.py",["--sidestore",store]),
    ("run_dashboard_tests.py",["--livecontainer",host,"--sidestore",store]),
    ("run_scheduled_renewal_tests.py",["--livecontainer",host,"--sidestore",store]),
    ("run_account_ledger_tests.py",["--sidestore",store]),
    ("run_bridge_tests.py",["--livecontainer",host]),
    ("run_interface_tests.py",["--livecontainer",host]),
    ("run_prep_reader_tests.py",["--livecontainer",host]),
    ("run_repos_tweaks_tests.py",["--livecontainer",host]),
    ("run_integration_tests.py",["--livecontainer",host]),
    ("run_continuum_shell_tests.py",["--livecontainer",host]),
    ("run_continuum_discover_tests.py",["--livecontainer",host]),
    ("run_continuum_settings_tests.py",["--livecontainer",host]),
    ("run_continuum_integrated_tests.py",["--livecontainer",host]),
    ("run_continuum_account_tests.py",["--livecontainer",host,"--sidestore",store])
]:
    # A failure still fails the whole check, but only after the builds, so that
    # one run shows both.
    try:run(sys.executable,str(HERE/script),*opts)
    except subprocess.CalledProcessError as e:
        failed.append(script);print(f"FAILED: {script}: {e.returncode}",flush=True)
run("sh",str(HERE/"run_profile_tests.sh"))
run(sys.executable,str(HERE/"run_update_contract_tests.py"))
run(sys.executable,str(HERE/"run_appid_diagnostics_tests.py"))
run(sys.executable,str(HERE/"run_phase4_flow_tests.py"))
run(sys.executable,str(HERE/"run_bootstrap_tests.py"))
run(sys.executable,str(HERE/"run_installer_tests.py"))
print("FAILED: "+", ".join(failed) if failed else "Native core tests passed; not full app compilation.",flush=True)
for key,spec in zip(roots,specs):check_sources(key,spec)
projects=[("sidestore",roots["sidestore"]/"AltStore.xcodeproj",a.store_scheme),
          ("livecontainer",roots["livecontainer"]/"LiveContainer.xcodeproj",a.host_scheme)]
# Use fresh, per-project package directories and the exact recorded lockfiles.
# Apple's CI guidance recommends -disableAutomaticPackageResolution:
# https://developer.apple.com/documentation/xcode/building-swift-packages-or-apps-that-use-them-in-continuous-integration-workflows
with tempfile.TemporaryDirectory(prefix="continuum-build-") as tmp:
    for key,project,scheme in projects:
        pins=verify_project_lock(key,roots[key],baseline)
        packages=pathlib.Path(tmp)/key/"SourcePackages"
        args=["-project",str(project),"-clonedSourcePackagesDirPath",str(packages),
              "-disableAutomaticPackageResolution"]
        run("xcodebuild","-resolvePackageDependencies",*args)
        verify_project_lock(key,roots[key],baseline)
        resolved=verify_checkouts(packages/"checkouts",pins)
        print(f"Verified {key} source packages: {json.dumps(resolved,sort_keys=True)}",flush=True)
        # Local packages are pinned submodules, already checked above.
        manifests=[p.parent for p in roots[key].glob("Dependencies/**/Package.swift")]+list((packages/"checkouts").iterdir())
        binaries=verify_artifacts(packages,manifests)
        print(f"Verified {key} binary artifacts: {json.dumps(binaries,sort_keys=True)}",flush=True)
        run("xcodebuild","-list",*args)
        verify_project_lock(key,roots[key],baseline)
        verify_checkouts(packages/"checkouts",pins)
        if a.build:
            run("xcodebuild",*args,"-scheme",scheme,"-destination","generic/platform=iOS",
                "-configuration","Debug","-derivedDataPath",str(pathlib.Path(tmp)/key/"DerivedData"),
                "CODE_SIGNING_ALLOWED=NO","build")
            verify_project_lock(key,roots[key],baseline)
            verify_checkouts(packages/"checkouts",pins)
            if verify_artifacts(packages,manifests)!=binaries:p.error(f"{key}: binary artifacts changed during the build")
            print(f"Verified {key} package revisions and binary artifacts after unsigned compilation.",flush=True)
if a.build:
    print("Unsigned compile and package pin checks passed; no IPA or device installation.")
else:
    print("Scheme listing and package pin checks only; run --build with reviewed schemes to compile.")
if failed:raise SystemExit("Native core tests failed: "+", ".join(failed))
