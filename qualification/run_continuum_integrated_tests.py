"""Phase 6 combined UI contract tests. No device, account, or network operations.

From #89 (d2847f9), reconciled with Claude's Discover and Settings (#90): Settings and Discover wiring are checked
here as they are now; their own rules are in run_continuum_discover_tests.py and run_continuum_settings_tests.py."""
import argparse
import pathlib
import shutil
import subprocess
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer", type=pathlib.Path, required=True)
p.add_argument("--extract-only", action="store_true")
a = p.parse_args()
root = a.livecontainer / "LiveContainerSwiftUI"
continuum = root / "Continuum"

def part(text, title):
    begin, end = "// BEGIN CONTINUUM " + title, "// END CONTINUUM " + title
    if text.count(begin) != 1 or text.count(end) != 1:
        raise RuntimeError("missing or ambiguous markers: " + title)
    return text.split(begin, 1)[1].split(end, 1)[0]

def require(condition, message):
    if not condition:
        raise RuntimeError(message)

shell = (continuum / "ContinuumShell.swift").read_text()
for tag in ("library", "repos", "renewal", "ecosystem", "settings"):
    require(shell.count('.tag("' + tag + '")') == 1, "missing/duplicate tab: " + tag)
require("ContinuumEcosystemPending" not in shell, "placeholder remains")
require("settings.environmentObject(world)" in shell and "ContinuumSettings()" in (root / "Views/LCTabView.swift").read_text(), "Settings not wired")
require("ContinuumEcosystem(openDiscover:" in shell, "Ecosystem not wired")
require("ContinuumLibrary().environmentObject(world)" in shell, "Library world not wired")
require("discover.environmentObject(world)" in shell, "Discover world not wired")
require('selection = "repos"' in shell and 'selection = "renewal"' in shell, "cross-tab routes missing")
activity = (root / "Views/Renewal/LCRenewalView.swift").read_text()
require("ContinuumActivityOverview(readout: continuumActivity)" in activity, "Activity not wired")
repos = (root / "Views/Repos/LCReposView.swift").read_text()
require("DiscoverCatalogSelection.resolve" in (continuum / "DiscoverRecheck.swift").read_text(), "Discover selection not wired")
require("sharedModel.pendingRepositoryAddress" in (continuum / "ContinuumDiscover.swift").read_text(), "existing source handoff missing")
ecosystem = (continuum / "ContinuumEcosystem.swift").read_text()
require("ShareLink(item: selected.absoluteString)" in ecosystem, "share must use chosen link")
require("UIPasteboard.general.setItems" in ecosystem and ".localOnly: true" in ecosystem,
        "explicit local copy missing")
require("pendingRepositoryAddress" not in ecosystem and "repositoryImport" not in ecosystem,
        "Ecosystem must delegate actual repository admission to Discover")

contract = part((root / "Utilities/LCRenewalScheduler.swift").read_text(), "RENEWAL CONTRACT")
require("struct ContinuumRenewalReport" in contract and "enum ContinuumRenewalFile" in contract,
        "actual engine renewal definitions missing")
repo_core = part(repos, "REPOS CORE")
import_core = part((root / "Models/LCRepositoryImport.swift").read_text(), "REPOSITORY IMPORT")
# Extract the actual nested model from the real engine, not a handwritten clone.
start = "    struct SourceItem: Identifiable, Hashable {"
end = "    @Published private(set) var sources: [SourceItem] = []"
require(repos.count(start) == 1 and repos.count(end) == 1, "SourceItem boundaries changed")
source_item = repos.split(start, 1)[1].split(end, 1)[0]
require(source_item.rstrip().endswith("}"), "SourceItem extraction incomplete")
source_item = "struct LCReposViewModel {\n" + start + source_item + "\n}\n"
world = (continuum / "EngineWorld.swift").read_text().replace("import SwiftUI\n", "import Foundation\n").replace("@available(iOS 17.0, *)\n", "")
print("Combined UI routes and real engine fixture source extraction passed.", flush=True)
if a.extract_only:
    print("Extraction only; no Swift tests run.")
    raise SystemExit(0)
if not shutil.which("swiftc"):
    p.error("Swift compiler unavailable; no native tests run")
with tempfile.TemporaryDirectory(prefix="continuum-integrated-tests-") as tmp:
    tmp = pathlib.Path(tmp)
    def write(name, content):
        file = tmp / name
        file.write_text(content)
        return file
    def run(name, sources):
        binary = tmp / name
        subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", *map(str, sources),
                        "-o", str(binary)], check=True, timeout=180)
        subprocess.run([str(binary)], check=True, timeout=60)
    renewals = write("RenewalContract.swift", "import Foundation\n" + contract)
    repo = write("ReposCore.swift", "import Foundation\nimport CryptoKit\nimport Darwin\n" + import_core + "\n" + repo_core + "\n" + source_item)
    engine = write("EngineWorld.swift", world)
    evidence = continuum / "ActivityEvidence.swift"
    tests = HERE / "phase6"
    run("activity-evidence", [evidence, tests / "ActivityEvidenceTests.swift"])
    run("activity-readout", [renewals, evidence, continuum / "ActivityEngineReadout.swift", tests / "ActivityEngineReadoutTests.swift"])
    run("discover-selection", [repo, continuum / "DiscoverCatalogSelection.swift", tests / "DiscoverCatalogSelectionTests.swift"])
    run("repository-link", [repo, continuum / "ContinuumRepositoryLink.swift", tests / "RepositoryLinkChecks.swift"])
    run("settings-preferences", [engine, HERE / "ContinuumShellStubs.swift", tests / "SettingsPreferencesTests.swift"])
print("All five Phase 6 fixture executables passed.")
