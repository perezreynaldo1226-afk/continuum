"""Check Continuum Settings' wiring in the patched engine, then run its topic search on the patched source."""
import argparse,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
a=p.parse_args()
root=a.livecontainer/"LiveContainerSwiftUI"
read=lambda n:(root/n).read_text()
cs,engine,tabs,shell=read("Continuum/ContinuumSettings.swift"),read("Views/Settings/LCSettingsView.swift"),read("Views/LCTabView.swift"),read("Continuum/ContinuumShell.swift")
def need(ok,what):
    if not ok:raise RuntimeError(what)
# Wiring: Continuum Settings in the iOS 17 shell; the engine's Settings stays for iOS 15-16 and one tap away.
b,e=tabs.index("// BEGIN CONTINUUM SHELL"),tabs.index("// END CONTINUUM SHELL")
need(tabs.count("ContinuumSettings()")==1 and b<tabs.index("ContinuumSettings()")<e,"Settings wiring")
need('case "settings":\n            LCSettingsView()' in tabs,"the engine's Settings is gone for iOS 15-16")
need("settings.environmentObject(world)" in shell,"Settings doesn't share the Library's world")
need(cs.count("LCSettingsView()")==1,"the engine's whole Settings isn't one tap away, once")
# The certificate and engine links go to the engine's Settings, which handles them itself.
need("sharedModel.settingsDeepLink = nil" not in cs and cs.count("sharedModel.settingsDeepLink")==2,"Continuum Settings consumes the engine's link")
# Every switch is the engine's own preference: same key, store and default as in LCSettingsView.
mine=re.findall(r'@AppStorage\("([^"]+)"(, store: [\w.]+)?\) private var \w+ = (\w+)',cs)
need(len(mine)==len(re.findall(r"@AppStorage",cs))==3,"a preference Continuum Settings doesn't declare plainly")
for key,store,default in mine:
    need(re.search(r'@AppStorage\("'+re.escape(key)+r'"'+re.escape(store)+r'\) (?:private )?var \w+(?: ?: ?\w+)? = '+re.escape(default)+r'\b',engine),
         f"{key} isn't the engine's own preference")
# Strict hiding only while hidden apps are unlocked, as in the engine.
need(cs.count("Toggle(isOn: $strictHiding)")==1 and re.search(r"if sharedModel\.isHiddenAppUnlocked \{\s*Section \{\s*Toggle\(isOn: \$strictHiding\)",cs),
     "strict hiding is shown while hidden apps are locked")
# Continuum Settings itself never signs, imports, removes, exports or writes: the engine's screens do, and ask first.
for word in ("importCertificate","removeCertificate","certificatePassword","LCCertificate","Password","SecItem","FileManager","removeItem",
             "URLSession","signApp","LCDontSignApp","dontSign","hiddenApps","isHiddenAppUnlocked =","nukeSideStore","export(","UserDefaults",
             "clearNotifications","LCSideJITServerAddress","LCDeviceUDID","LCJITEnablerType","LCWaitForDebugger","BKNoWatchdogs",".removeAll"):
    need(word not in cs,f"ContinuumSettings.swift uses {word}")
need(set(re.findall(r'URL\(string: "([^"]+)"\)',cs))=={"https://github.com/LiveContainer/LiveContainer","https://github.com/SideStore/SideStore"},
     "Settings links somewhere unexpected")
need(cs.count('sharedModel.selectedTab = "renewal"')==1 and "selectedTab = " not in cs.replace('sharedModel.selectedTab = "renewal"',""),"Settings switches tabs unexpectedly")
print("Settings wiring present; its switches are the engine's own, and everything else opens the engine's screens.",flush=True)
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
start,end="// BEGIN CONTINUUM SETTINGS TOPICS (Foundation only)","// END CONTINUUM SETTINGS TOPICS"
need(cs.count(start)==1 and cs.count(end)==1,"the topics aren't marked")
cut=cs[cs.index(start):cs.index(end)]
need("SwiftUI" not in cut and "UIKit" not in cut,"the topics aren't Foundation only")
here=pathlib.Path(__file__).resolve().parent
with tempfile.TemporaryDirectory() as t:
    t=pathlib.Path(t); (t/"Topics.swift").write_text("import Foundation\n"+cut)
    subprocess.run(["swiftc","-parse-as-library",str(t/"Topics.swift"),str(here/"ContinuumSettingsTests.swift"),"-o",str(t/"settings-tests")],check=True)
    subprocess.run([str(t/"settings-tests")],check=True)
