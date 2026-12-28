"""Test that every new App ID of the store goes through the shared account ledger."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
a=p.parse_args()
here=pathlib.Path(__file__).parent
text=(a.sidestore/"SideStore/Core/Auth/ContinuumAccountLedger.swift").read_text()
def block(name):
    start,end="// BEGIN CONTINUUM "+name+"\n","// END CONTINUUM "+name+"\n"
    if text.count(start)!=1 or text.count(end)!=1:raise RuntimeError(name+" markers missing")
    return text.split(start,1)[1].split(end,1)[0]
contracts=("UpdateFile","UpdateKeys","UpdateRelease","UpdatePlan","AccountLedger")
for name in contracts:
    if block("CONTRACT "+name)!=(here/"phase4"/(name+".swift")).read_text():raise RuntimeError(name+" differs from the reviewed contract")
# Off, and then exactly as before.
if text.count("static let isEnabled = false\n")!=1 or text.count("isEnabled")!=1+text.count("guard isEnabled else { return")!=3:raise RuntimeError("the ledger is not switched off")
proxy=(a.sidestore/"SideStore/Core/Auth/DeveloperPortalProxy.swift").read_text()
add=re.sub(r"\s+"," ",proxy.split("func addAppID(",1)[1].split("\n    }\n",1)[0])
send="ALTAppleAPI.shared.addAppID(withName: name, bundleIdentifier: bundleIdentifier, team: team, session: session)"
if "guard ContinuumAccount.isEnabled else { return try await "+send+" }" not in add or add.count(send)!=2:raise RuntimeError("addAppID does not go through the ledger")
if add.index("ContinuumPortalGuard.shared.check(.appID)")>add.index("isEnabled"):raise RuntimeError("a renewal by itself could ask for an App ID")
# There is no other way to ask for one.
calls=[f for f in a.sidestore.glob("**/*.swift") if "Dependencies" not in f.relative_to(a.sidestore).parts and re.search(r"ALTAppleAPI\.shared\s*\.addAppID",f.read_text())]
if [f.name for f in calls]!=["DeveloperPortalProxy.swift"]:raise RuntimeError("App IDs are asked for elsewhere: "+str(calls))
# "Check Again" has no way to send a request, and the user can reach it.
again=proxy.split("func checkAppIDsAgain(",1)[1].split("\n    }\n",1)[0]
if "addAppID" in again or "fetchAppIDs" not in again:raise RuntimeError("Check Again does more than look")
if "ask: { throw ContinuumAppIDError.busy }).checkAgain(" not in text:raise RuntimeError("Check Again could send a request")
view=(a.sidestore/"SideStore/Views/Settings/Advanced/DeveloperServices/AppIDs/AppIDsListView.swift").read_text()
if "viewModel.checkAppIDsAgain(" not in view or "viewModel.openAppIDRequests" not in view:raise RuntimeError("Check Again cannot be reached")
if "notSent" in text.split("// END CONTINUUM CONTRACT AccountLedger",1)[1]:raise RuntimeError("an error could reopen a request")
print("Contracts, switch and the only way to ask for an App ID checked.")
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);work=tmp/"work";work.mkdir()
    (tmp/"Core.swift").write_text("import CryptoKit\nimport Foundation\n"+"".join(block("CONTRACT "+name) for name in contracts)+block("APP ID REQUESTS"))
    subprocess.run(["swiftc","-parse-as-library",str(tmp/"Core.swift"),str(here/"AppIDRequestTests.swift"),"-o",str(tmp/"tests")],check=True)
    subprocess.run([str(tmp/"tests"),str(work)],check=True,timeout=120)
