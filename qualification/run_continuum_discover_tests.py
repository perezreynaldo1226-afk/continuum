"""Check Discover's wiring in the patched engine, then run its rules on the engine's real repository core."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
root=a.livecontainer/"LiveContainerSwiftUI"
read=lambda n:(root/n).read_text()
discover,world,recheck,selection=(read("Continuum/ContinuumDiscover.swift"),read("Continuum/DiscoverWorld.swift"),
                                  read("Continuum/DiscoverRecheck.swift"),read("Continuum/DiscoverCatalogSelection.swift"))
repos,imp,ops,tabs,shell=read("Views/Repos/LCReposView.swift"),read("Models/LCRepositoryImport.swift"),read("Views/AppList/LCAppListOperations.swift"),read("Views/LCTabView.swift"),read("Continuum/ContinuumShell.swift")
def need(ok,what):
    if not ok:raise RuntimeError(what)
# Wiring: Discover in the iOS 17 shell, on the engine's own Repos objects; the engine's Repos screen stays for iOS 15-16.
need(tabs.count("ContinuumDiscover()")==1 and tabs.index("ContinuumDiscover()")>tabs.index("// BEGIN CONTINUUM SHELL") and
     tabs.index("ContinuumDiscover()")<tabs.index("// END CONTINUUM SHELL") and 'case "repos":\n            LCReposView()' in tabs,"Discover wiring")
need("discover.environmentObject(world)" in shell,"Discover doesn't share the Library's world")
need("@StateObject private var repos = LCReposViewModel()" in discover and "@StateObject private var downloader = ReposPackageDownloader()" in discover,
     "Discover doesn't use the engine's Repos model and downloader")
# Discover never fetches, downloads, installs, launches, writes or deletes on its own: only through the engine's objects.
for word in ("URLSession","downloadAndVerifyPackage","installIpaFile","importPackage","runApp","removeItem","FileManager","SecItem",
             "UserDefaults","signApp","hiddenApps","isHiddenAppUnlocked",".save()",".info()","appInfo.bundleIdentifier","bundleIdentifier()",
             "displayName()","repositoryImport =","installationDate","ContinuumOrigins().record","ContinuumOrigins().forget"):
    need(word not in discover,f"ContinuumDiscover.swift uses {word}")
for word in ("URLSession","FileManager","UserDefaults","import SwiftUI","import UIKit","installationDate","bundleIdentifier()"):
    need(word not in recheck and word not in selection,f"the recheck uses {word}")
need(discover.count("ReposNetworkClient.fetchCatalogData(")==1 and discover.count("ReposCatalogDecoder.decode(")==1,"the preview reads more than the catalog")
need(discover.count("downloader.downloadAndHandoff(")==1 and discover.count("world.open(")==1,"more than one way to download or launch")
need(recheck.count("sha256: \"\")")==1 and "sha256:" not in discover,"Discover makes up a package digest")
# At the tap: download, open and add each go through the recheck, once, and download only the reviewed version.
need(discover.count("DiscoverRecheck.download(")==1 and discover.count("DiscoverRecheck.openTarget(")==1 and
     discover.count("DiscoverRecheck.relation(")==1,"an action without its recheck")
need(discover.count("downloader.downloadAndHandoff(version: reviewed.version,")==1 and
     discover.index("guard !downloader.isDownloading, let origin = recheck(reviewed) else")<discover.index("downloader.downloadAndHandoff("),
     "the download isn't of the reviewed version, rechecked first")
need(discover.index("let target = DiscoverRecheck.openTarget(")<discover.index("world.open(") and "guard target != nil, copies.count == 1 else" in discover,
     "Open isn't of the one rechecked copy")
need(recheck.count("DiscoverCatalogSelection.resolve(")==1 and "app.latestVersion == version" in recheck,"the recheck doesn't resolve the exact version")
need(discover.count("guard reads == mine, address == entered else { return }")==2 and "shown.address == address" in discover,
     "a source preview isn't bound to its address")
# Adding stores exactly the previewed catalog, in the engine, in one step: no second fetch, nothing to take back.
need(discover.count("repos.addSource(previewed: shown.data, catalog: shown.catalog, from: shown.address)")==1 and
     "repos.addSource(from:" not in discover and discover.count("repos.removeSource(")==1 and
     "guard let shown = previewed, shown.address == address, shown.catalog == preview, !reading else { return }" in discover,
     "a source is added other than as previewed")
a_begin,a_end="    // BEGIN CONTINUUM DISCOVER ADMISSION","    // END CONTINUUM DISCOVER ADMISSION"
need(repos.count(a_begin)==1 and repos.count(a_end)==1,"the engine's previewed admission is missing")
admit=repos.split(a_begin,1)[1].split(a_end,1)[0]
need("await" not in admit and "fetchCatalogData" not in admit and "refreshSource" not in admit,"the admission fetches again")
need(admit.index("duplicateSource")<admit.index("ReposCatalogDecoder.decode(from: data, baseURL: normalizedURL)) == catalog")<
     admit.index("sources.append(item)")<admit.index("persistSources()"),"the admission stores before its checks")
need(repos.count("sourceIdentifier: $0.sourceIdentifier, sourceName: $0.sourceName,")==1,"the download's origin drops the source's name")
need(recheck.count("item.source?.name == r.sourceName")==1 and "sourceName: item.source?.name" in recheck,"the source's name isn't rechecked")
need("record.origin.sourceName == nil || record.origin.sourceName != sourceName" in world,"a renamed source isn't paused")
need("Replacing keeps the app's data" not in discover and "keeps the app's data" not in discover,"Discover promises data survives")
# DiscoverWorld: Foundation only, compares only recorded origins and installation dates.
need("import SwiftUI" not in world and "import UIKit" not in world and "URLSession" not in world,"DiscoverWorld isn't Foundation only")
need(not re.search(r"\b(name|displayName|bundleIdentifier)\b\s*==",world),"DiscoverWorld matches apps by name or bundle identifier")
need("installedAt" not in world and "Date()" not in world.split("static func isNew")[0],"DiscoverWorld relates installations by time")
# The origin: carried by the package, its digest the download's, recorded or cleared by the one install.
need(imp.count("var origin: LCRepositoryOrigin? = nil")==1 and imp.count("struct LCRepositoryOrigin: Codable, Equatable, Sendable")==1,"the package has no origin")
need(repos.count("origin: LCRepositoryOrigin? = nil,")==1 and repos.count("version: $0.version, build: $0.build, sha256: package.sha256)")==1,
     "the origin's digest isn't the verified download's")
need(ops.count("origin: package.origin")==1 and len(re.findall(r"await installIpaFile\([^)]*origin:",ops))==1 and len(re.findall(r"await installIpaFile\(",ops))==4,"an origin from anywhere but a Discover import")
# Every install: the folder's origin cleared before it changes, a new generation written into both kinds of install,
# and an origin recorded only after it finished, only for the generation read back.
need(ops.count("ContinuumOrigins().forget(key: originKey)")==1 and ops.count("ContinuumOrigins().record(origin, key: originKey, generation: generation)")==1,
     "the install doesn't clear or record the origin")
need(ops.count("let generation = UUID().uuidString")==1 and ops.count("preparedApp.continuumInstallGeneration = generation")==2,
     "not every install writes a new generation")
forget,changes=ops.index("ContinuumOrigins().forget(key: originKey)"),ops.index("try changeApp(appToReplace) {")
need(forget<changes and forget<ops.index("try fm.moveItem(at: preparedFolder, to: outputFolder)"),"the origin is cleared after the folder changed")
for at in [m.start() for m in re.finditer(r"preparedApp\.continuumInstallGeneration = generation",ops)]:
    tail=ops[at:at+400]
    need(tail.index("preparedApp.installationDate = Date.now")<min(i for i in (tail.find("LCAppFileChange.replace"),tail.find("fm.moveItem")) if i>=0),
         "the generation is written after the folder changed")
need(ops.index("ContinuumOrigins().record(")>ops.index("finalNewApp.relativeBundlePath = appRelativePath") and
     "if let origin, finalNewApp.continuumInstallGeneration == generation {" in ops,"the origin is recorded before the install ended")
need('ContinuumOrigins.key(path: appRelativePath, shared: appToReplace?.appInfo.isShared ?? false)' in ops,"the origin isn't keyed by namespace")
for f in (discover,world,recheck):
    need("Certificate" not in f and "Password" not in f,"Discover touches the certificate")
print("Discover wiring present; it reads and installs only through the engine's Repos and install code.",flush=True)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp)
    begin,end="// BEGIN CONTINUUM REPOS CORE","// END CONTINUUM REPOS CORE"
    need(repos.count(begin)==1 and repos.count(end)==1,"repos core markers")
    (tmp/"core.swift").write_text("import Foundation\nimport CryptoKit\n"+repos[repos.index(begin):repos.index(end)])
    (tmp/"world.swift").write_text(world)
    (tmp/"import.swift").write_text(imp)
    (tmp/"recheck.swift").write_text(recheck)
    (tmp/"selection.swift").write_text(selection)
    # The engine's own source item, cut whole from the patched LCReposView.swift (as #89's runner does).
    start,stop="    struct SourceItem: Identifiable, Hashable {","    @Published private(set) var sources: [SourceItem] = []"
    need(repos.count(start)==1 and repos.count(stop)==1,"SourceItem boundaries changed")
    item=repos.split(start,1)[1].split(stop,1)[0]
    need(item.rstrip().endswith("}"),"SourceItem cut incomplete")
    (tmp/"item.swift").write_text("import Foundation\nstruct LCReposViewModel {\n"+start+item+"\n}\n")
    here=pathlib.Path(__file__)
    subprocess.run(["swiftc","-parse-as-library",*(str(tmp/n) for n in ("core.swift","item.swift","world.swift","import.swift","recheck.swift","selection.swift")),
                    str(here.with_name("ContinuumDiscoverTests.swift")),"-o",str(tmp/"discover-tests")],check=True)
    subprocess.run([str(tmp/"discover-tests")],check=True)
