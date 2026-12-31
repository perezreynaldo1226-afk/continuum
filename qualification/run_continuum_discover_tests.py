"""Check Discover's wiring in the patched engine, then run its rules on the engine's real repository core."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
root=a.livecontainer/"LiveContainerSwiftUI"
read=lambda n:(root/n).read_text()
discover,world=read("Continuum/ContinuumDiscover.swift"),read("Continuum/DiscoverWorld.swift")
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
             "displayName()","repositoryImport ="):
    need(word not in discover,f"ContinuumDiscover.swift uses {word}")
need(discover.count("ReposNetworkClient.fetchCatalogData(")==1 and discover.count("ReposCatalogDecoder.decode(")==1,"the preview reads more than the catalog")
need(discover.count("downloader.downloadAndHandoff(")==1 and discover.count("world.open(")==1,"more than one way to download or launch")
need("sha256: \"\")" in discover,"Discover makes up a package digest")
# DiscoverWorld: Foundation only, compares only recorded origins and installation dates.
need("import SwiftUI" not in world and "import UIKit" not in world and "URLSession" not in world,"DiscoverWorld isn't Foundation only")
need(not re.search(r"\b(name|displayName|bundleIdentifier)\b\s*==",world),"DiscoverWorld matches apps by name or bundle identifier")
# The origin: carried by the package, its digest the download's, recorded or cleared by the one install.
need(imp.count("var origin: LCRepositoryOrigin? = nil")==1 and imp.count("struct LCRepositoryOrigin: Codable, Equatable, Sendable")==1,"the package has no origin")
need(repos.count("origin: LCRepositoryOrigin? = nil,")==1 and repos.count("version: $0.version, build: $0.build, sha256: package.sha256)")==1,
     "the origin's digest isn't the verified download's")
need(ops.count("origin: package.origin")==1 and len(re.findall(r"await installIpaFile\([^)]*origin:",ops))==1 and len(re.findall(r"await installIpaFile\(",ops))==4,"an origin from anywhere but a Discover import")
need(ops.count("ContinuumOrigins().record(origin, path: appRelativePath, installedAt: installedAt)")==1 and
     ops.count("ContinuumOrigins().forget(path: appRelativePath)")==1,"the install doesn't record or clear the origin")
need(ops.index("ContinuumOrigins().forget(path: appRelativePath)")>ops.index("finalNewApp.relativeBundlePath = appRelativePath"),"the origin is recorded before the install ended")
for f in (discover,world):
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
    here=pathlib.Path(__file__)
    subprocess.run(["swiftc","-parse-as-library",*(str(tmp/n) for n in ("core.swift","world.swift","import.swift")),
                    str(here.with_name("ContinuumDiscoverTests.swift")),"-o",str(tmp/"discover-tests")],check=True)
    subprocess.run([str(tmp/"discover-tests")],check=True)
