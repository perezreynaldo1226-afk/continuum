"""Test the patched tab ordering, renewal wording and repository import. No SwiftUI view is compiled here."""
import argparse,hashlib,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
app=a.livecontainer/"LiveContainerSwiftUI"
def block(rel,name):
    text=(app/rel).read_text();start="// BEGIN CONTINUUM "+name;end="// END CONTINUUM "+name
    if text.count(start)!=1 or text.count(end)!=1:raise RuntimeError(name+" markers missing")
    return text.split(start,1)[1].split(end,1)[0]
tabs=block("Models/LCTab.swift","TAB ORDER")
model=block("Models/LCRenewalSummary.swift","DASHBOARD SNAPSHOT")+block("Models/LCRenewalSummary.swift","RENEWAL PRESENTATION")
repos=block("Models/LCRepositoryImport.swift","REPOSITORY IMPORT")+block("Models/LCAppFileChange.swift","APP FILE CHANGE")+block("Models/LCSetup.swift","SETUP STEPS")
def tags(text,pattern):
    found=re.findall(pattern,text)
    if len(found)!=1:raise RuntimeError("expected one tag list")
    return re.findall(r'"([^"]+)"',found[0])
builtin=tags(tabs,r"static let builtIn = \[([^\]]*)\]")
reserved=tags((app/"Utilities/LCUITweakHelper.m").read_text(),r"\[@\[([^\]]*)\] containsObject:tag\]")
# Repos and the Sources AddOn change over in one step: never both, never neither.
switch=re.findall(r"static let reposReplacesSources = (true|false)\n",tabs)
if len(switch)!=1:raise RuntimeError("Repos switch missing")
on=switch[0]=="true"
loads="LCSourceManagerAddOn.dylib" in (a.livecontainer/"LiveContainer/LCBootstrap.m").read_text()
shows='case "repos":' in (app/"Views/LCTabView.swift").read_text()
if loads==on or shows!=on:raise RuntimeError("Repos and Sources are not switched together")
if reserved!=builtin+(["sources"] if on else []) or len(set(builtin))!=5:raise RuntimeError("built-in tabs and reserved tags differ")
print("Repository screen:","Repos" if on else "Sources AddOn")
print("Built-in tabs are reserved:",", ".join(builtin))
# Settings moved options to their own page. Every option is still there once.
settings=(app/"Views/Settings/LCSettingsView.swift").read_text()
page=settings.split("private var advancedSections",1)[1].split("\n    }\n",1)[0]
assert settings.count("Form { advancedSections }")==1
for option in ("LCMultiLCManagementView()","$JITEnabler","$selected32BitEmulator","LCAddOnsView()","$frameShortIcon","$silentSwitchApp","$silentOpenWebPage","$strictHiding","$dontSignApp","clearNotifications()"):
    assert page.count(option)==1,option
for option in ("importCertificate()","removeCertificate()","LCMultitaskSettingView()","LCTabManagementView()","$iconColumns","$darkModeIcon","LCStorageManagementView()","LCDataManagementView()","LCSetupView()"):
    assert option in settings.replace(page,""),option
# The welcome sheet never covers a link or an import, and says only what is known.
view=(app/"Views/LCTabView.swift").read_text()
busy=view.split("let isBusy = ",1)[1].split("guard LCSetup",1)[0]
for reason in ("openedByLink","sharedModel.pendingRepositoryAddress != nil","sharedModel.repositoryImport != nil","!sharedModel.appRequests.isEmpty","sharedModel.settingsDeepLink != nil"):
    assert reason in busy,reason
assert "openedByLink = true" in view.split("func dispatchURL(url: URL) {",1)[1].split("switch",1)[0]
assert "linkBehindWelcome = url" in view.split(".onOpenURL",1)[1].split("dispatchURL",1)[0]
assert '"Try opening it"' in (app/"Views/Settings/LCSetupView.swift").read_text()
print("PASS: every setting is still available")
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);src=tmp/"Interface.swift";src.write_text("import CryptoKit\nimport Darwin\nimport Foundation\n"+tabs+model+repos)
    binary=tmp/"interface-tests"
    subprocess.run(["swiftc","-parse-as-library",str(src),str(pathlib.Path(__file__).with_name("InterfaceTests.swift")),"-o",str(binary)],check=True)
    work=tmp/"work";work.mkdir()
    subprocess.run([str(binary),str(work),hashlib.sha256(b"a"*(3<<20)).hexdigest()],check=True)
