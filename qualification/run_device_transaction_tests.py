"""Compile the exact patched fence, journal and device transaction; test them in temporary storage."""
import argparse, pathlib, re, shutil, subprocess, tempfile
p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--sidestore", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
args = p.parse_args()
OPS = args.sidestore / "SideStore/Core/Operations"
source = (OPS / "StandaloneOperations/BackgroundRefreshAppsOperation.swift").read_text()
def block(name):
    start, end = "// BEGIN CONTINUUM " + name, "// END CONTINUUM " + name.split(" (")[0]
    assert source.count(start) == source.count(end) == 1, name
    return "//" + source.split(start, 1)[1].split(end, 1)[0]
core = "\n".join(["import Foundation\nimport Darwin"] + [block(n) for n in
    ("REFRESH JOURNAL (Foundation-only core)", "COORDINATION FENCE", "DEVICE TRANSACTION")])

# Every request that changes the device is sent once, from inside a transaction.
wrapper = (args.sidestore / "SideStore/Core/DeviceApi/MinimuxerWrapper.swift").read_text()
for body in re.findall(r"withRemotePairingRetry \{(.*?)\n    \}", wrapper, re.S):
    assert not re.search(r"core\.(install|remove|send|wipe)", body), "a mutating request is replayed: " + body.strip()
calls = re.compile(r"await (installProvisioningProfiles|removeProvisioningProfile|removeApp|sendIpaAfc|sendAppBundleAfc|installIPA|installAppBundle)\(")
found = set()
for folder in ("AltStore", "SideStore"):
    for path in sorted((args.sidestore / folder).rglob("*.swift")):
        text = path.read_text(errors="replace")
        for name in calls.findall(text):
            found.add(name)
            if path.name in ("SendAppOperation.swift", "InstallAppOperation.swift", "UninstallAppOperation.swift"):
                assert "transaction: ContinuumDeviceTransaction" in text, f"{path.name}: missing transaction parameter"
                executor = (OPS / "PipelineExecutor.swift").read_text()
                assert "ContinuumDeviceTransaction.perform" in executor
                assert "transaction: transaction" in executor
            else:
                assert "ContinuumDeviceTransaction.perform" in text, f"{path.name}: {name} outside a device transaction"
assert len(found) == 7, f"expected seven mutating calls, found {sorted(found)}"
print("PASS: mutating requests are fenced and never replayed")
# An upload is staged under its own reservation's name and stays unsent; the
# install dispatches first and reads only that folder.
steps = OPS / "PipelineOperations"
send = (steps / "SendAppOperation.swift").read_text()
assert ".dispatch()" not in send and send.count("transaction.stagingName") == 1
assert re.findall(r"await send(?:Ipa|AppBundle)Afc\((\w+),", send) == ["stagingName"] * 2
install = (steps / "InstallAppOperation.swift").read_text()
assert install.count("transaction.dispatch()") == 1
assert install.index("transaction.dispatch()") < install.index("await installIPA(transaction.stagingName)") < install.index("await installAppBundle(transaction.stagingName,")
# That relies on the pinned gateways using the name for nothing but the path.
gateways = args.sidestore / "Dependencies/minimuxer/DeviceGateway"
bodies = 0
for path in gateways.glob("*/*Gateway.swift"):
    for body in re.findall(r"func sync(?:sendIpaAfc|sendAppBundleAfc|InstallIpa|InstallAppBundle)\(bundleId: String.*?\n    \}\n", path.read_text(), re.S):
        bodies += 1
        rest = "\n".join(l for l in body.split("\n")[1:] if "debugLog(" not in l)
        assert re.search(r"/\\\(bundleId\)[/.\"]", rest), f"{path.name}: staging path not found"
        assert "bundleId" not in re.sub(r"/\\\(bundleId\)", "", rest), f"{path.name}: staging name used as an app identity"
assert bodies == 8, f"expected eight staging functions in two gateways, found {bodies}"
# Both gateways must install exactly the path they uploaded. libimobiledevice
# stages an IPA as one uniquely named file; every other upload has a folder.
def staged(name, function):
    text = (gateways / name).read_text()
    body = re.search(rf"func sync{function}\(bundleId: String.*?\n    \}}\n", text, re.S)[0]
    values = {"stagingDir": "PublicStaging", "MinimuxerConstants.pkgPath": "PublicStaging", "appURL.lastPathComponent": "APP", "appName": "APP", "bundleId": "KEY"}
    values.update(re.findall(r'let (\w+) = "([^"\n]*)"', body))
    def expand(value):
        while True:
            new = re.sub(r"\\\(([\w.]+)\)", lambda m: values.get(m[1], m[1]), value)
            if new == value: return value
            value = new
    return {p for p in (expand(v) for v in re.findall(r'"([^"\n]*\\\(\w[^"\n]*)"', body)) if re.fullmatch(r"PublicStaging/KEY(\.ipa|/app\.ipa|/APP)", p)}
assert re.search(r'pkgPath\s*(?::\s*String\s*)?=\s*"PublicStaging"', "".join(p.read_text() for p in (args.sidestore / "Dependencies/minimuxer").glob("**/*.swift")))
for name, ipa in (("idevice/IdeviceGateway.swift", "PublicStaging/KEY/app.ipa"), ("libimobiledevice/LibimobiledeviceGateway.swift", "PublicStaging/KEY.ipa")):
    assert staged(name, "sendIpaAfc") == staged(name, "InstallIpa") == {ipa}, (name, staged(name, "sendIpaAfc"), staged(name, "InstallIpa"))
    assert staged(name, "sendAppBundleAfc") == staged(name, "InstallAppBundle") == {"PublicStaging/KEY/APP"}, (name, staged(name, "sendAppBundleAfc"), staged(name, "InstallAppBundle"))
print("PASS: isolated upload staging")
# Backup cleanup cannot leave a completed uninstall unresolved.
executor = (OPS / "PipelineExecutor.swift").read_text()
assert "catch { backupError = error }" in executor
assert re.search(r"transaction\.confirm\(\)\s+if let backupError \{ throw ContinuumBackupNotRemoved", executor)
delegate = (args.sidestore / "AltStore/AppDelegate.swift").read_text()
owner = [l for l in delegate.split("static func reconcileSelfReinstallationIfNeeded()")[0].split("\n") if re.match(r"(private )?extension AppDelegate", l)][-1]
assert not owner.startswith("private"), "the refresh intent cannot call the reconciler"
# Verify that the actual intent and installer use the recovered/pending result
# before entering the refresh pipeline or returning an InstalledApp.
intent = (args.sidestore / "AltStore/Intents/App Intents/RefreshAllAppsIntent.swift").read_text().split("func refreshAllApps() async throws", 1)[1]
assert intent.index("reconcileSelfReinstallationIfNeeded()") < intent.index("guard try fence.snapshot().maintenance == nil") < intent.index("AppManager.shared.backgroundRefresh(")
assert re.search(r"transaction\.awaitReplacement\(\).*?throw ContinuumReplacementPending\(\)", install, re.S)
manager = (args.sidestore / "AltStore/Managing Apps/AppManager.swift").read_text()
assert "where error is ContinuumUnresolvedWrite: return .missingResult" in manager
print("PASS: replacement recovery and unresolved-result wiring")
if args.extract_only:
    print("PASS: exact source extraction only; no Swift tests run")
    raise SystemExit(0)
if not shutil.which("swiftc"): p.error("Swift compiler unavailable; no native tests run")
with tempfile.TemporaryDirectory(prefix="continuum-device-test-") as tmp:
    tmp = pathlib.Path(tmp)
    (tmp / "Core.swift").write_text(core)
    binary = tmp / "device-tests"
    subprocess.run(["swiftc", "-parse-as-library", str(tmp / "Core.swift"),
                    str(pathlib.Path(__file__).with_name("DeviceTransactionTests.swift")), "-o", str(binary)], check=True)
    def run(mode, root):
        subprocess.run([str(binary), mode, str(root)], check=True, timeout=60)
        print("PASS:", mode)
    def storage(name):
        root = tmp / name; root.mkdir(); run("settle", root); return root
    main = storage("main")
    for mode in ("contention", "gate", "evidence", "journal", "completeUnsent"): run(mode, main)
    for mode in ("batch", "explicit", "cancelledAfter", "unconfirmed", "uploadRetry", "metadataFailure"): run(mode, storage(mode))
    replaced = storage("replaced"); run("replace", replaced); run("completeAfterExit", replaced); run("settle", replaced)
    upload = storage("upload")
    child = subprocess.Popen([str(binary), "holdUpload", str(upload)], stdout=subprocess.PIPE, text=True)
    try: assert child.stdout.readline().strip() == "READY"
    finally: child.kill(); child.wait(timeout=10)
    run("recoverUpload", upload); run("settle", upload)
    live = storage("live")
    child = subprocess.Popen([str(binary), "holdReplacement", str(live)], stdout=subprocess.PIPE, text=True)
    try:
        assert child.stdout.readline().strip() == "READY"
        run("completeRefused", live)
    finally:
        child.kill(); child.wait(timeout=10)
    run("completeAfterExit", live)
print("All device transaction tests passed.")
