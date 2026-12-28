"""Test the exact scheduled renewal code of both apps with a simulated store and host.

No account, device, signing or background task is used."""
import argparse, pathlib, plistlib, re, shutil, subprocess, tempfile

here = pathlib.Path(__file__).resolve().parent
p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer", type=pathlib.Path, required=True)
p.add_argument("--sidestore", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
a = p.parse_args()

STORE = a.sidestore / "SideStore/Core/Operations/StandaloneOperations/ContinuumScheduledRenewal.swift"
PORTAL = a.sidestore / "SideStore/Core/Auth/DeveloperPortalProxy.swift"
REFRESH = a.sidestore / "SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift"
HOST = a.livecontainer / "LiveContainerSwiftUI/Utilities/LCRenewalScheduler.swift"
BRIDGE = a.livecontainer / "SideStoreSupport/SideStore.swift"

def part(path, name, end=None):
    text = path.read_text()
    begin, end = f"// BEGIN CONTINUUM {name}", end or f"// END CONTINUUM {name}"
    if text.count(begin) != 1 or text.count(end) != 1:
        raise RuntimeError(f"markers missing or ambiguous in {path.name}: {name}")
    return text.split(begin, 1)[1].split("\n", 1)[1].split(end, 1)[0]

def check(condition, message):
    if not condition: raise RuntimeError(message)

schedule = part(STORE, "RENEWAL SCHEDULE")
contract = part(STORE, "RENEWAL CONTRACT")
check("import Foundation\n\n" + schedule == (here / "phase4/RenewalSchedule.swift").read_text(), "the store's schedule differs from the reviewed one")
check(contract == part(HOST, "RENEWAL CONTRACT"), "host and store disagree about the files between them")

# Off by default, and set up so that iOS can accept it once it is on.
info = plistlib.loads((a.livecontainer / "LiveContainer/Info.plist").read_bytes())
check(info.get("ContinuumScheduledRenewalAvailable") is False, "scheduled renewal must be off in this build")
check(info["CFBundleIdentifier"] == "$(PRODUCT_BUNDLE_IDENTIFIER)", "unexpected bundle identifier")
check({"fetch", "processing"} <= set(info["UIBackgroundModes"]), "background modes missing")
for kind in ("refresh", "processing"):
    name = f"com.kdt.livecontainer.continuum.renewal.{kind}"
    check(info["BGTaskSchedulerPermittedIdentifiers"].count(name) == 1, f"task identifier missing: {name}")
    check(HOST.read_text().count(f'".continuum.renewal.{kind}"') == 1, f"the host does not look for {kind}")
check("Bundle.main" not in HOST.read_text(), "the host must read its own Info.plist, not a guest's")
host = HOST.read_text()
check("guard isAvailable, !isStarted" in host and host.count(".register(forTaskWithIdentifier") == 1, "tasks must be registered in one place, behind the switch")
delegate = (a.livecontainer / "LiveContainerSwiftUI/App/AppDelegate.swift").read_text()
check(delegate.index("didFinishLaunchingWithOptions") < delegate.index("ContinuumRenewalCenter.shared.start()") < delegate.index("return true"), "tasks must be registered before launching ends")

# The bridge finds the intent by its mangled name.
intent = "ContinuumScheduledRefreshIntent"
check(f"struct {intent}: AppIntent" in STORE.read_text(), "intent missing")
check(f'mangledName: "9SideStore{len(intent)}{intent}V"' in BRIDGE.read_text(), "wrong mangled name")

# Every call that adds, replaces or removes something in the account is guarded.
# These only read, or bring what exists for an app up to date.
harmless = {"updateAppID", "assignAppID", "assign"}
portal = PORTAL.read_text()
for name, body in re.findall(r"public func (\w+)\([^{]*\{\n(.*?)\n    \}", portal, re.S):
    guarded = "ContinuumPortalGuard.shared.check(" in body
    if re.match(r"fetch|list|download", name) or name in harmless: check(not guarded, f"{name} must stay usable")
    elif name == "deleteAppID" and "self.deleteAppID" in body: pass
    else: check(guarded and body.index("check(") < body.index("getSession"), f"{name} is not guarded")
print("Contracts, switch, task identifiers and account guard checked.")
if a.extract_only: raise SystemExit("Extraction only; no Swift tests run.")
if not shutil.which("swiftc"): p.error("Swift compiler unavailable; no native tests run")

with tempfile.TemporaryDirectory(prefix="scheduled-renewal-") as tmp:
    tmp = pathlib.Path(tmp)
    (tmp / "Store.swift").write_text("import Foundation\nimport CryptoKit\n" + schedule + contract + part(STORE, "RENEWAL RUN")
                                     + part(PORTAL, "PORTAL GUARD") + part(REFRESH, "REFRESH JOURNAL (Foundation-only core)", "// END CONTINUUM REFRESH JOURNAL"))
    (tmp / "Host.swift").write_text("import Foundation\n" + part(HOST, "RENEWAL WAKE"))
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(tmp / "Store.swift"), str(tmp / "Host.swift"),
                    str(here / "ScheduledRenewalTests.swift"), "-o", str(tmp / "tests")], check=True)
    subprocess.run([str(tmp / "tests"), str(tmp / "root")], check=True, timeout=120)
