"""Test the patched tab ordering and renewal wording. No SwiftUI view is compiled here."""
import argparse,pathlib,re,shutil,subprocess,tempfile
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
def tags(text,pattern):
    found=re.findall(pattern,text)
    if len(found)!=1:raise RuntimeError("expected one tag list")
    return re.findall(r'"([^"]+)"',found[0])
builtin=tags(tabs,r"static let builtIn = \[([^\]]*)\]")
reserved=tags((app/"Utilities/LCUITweakHelper.m").read_text(),r"\[@\[([^\]]*)\] containsObject:tag\]")
if builtin!=reserved or len(set(builtin))!=5:raise RuntimeError("built-in tabs and reserved tags differ")
print("Built-in tabs are reserved:",", ".join(builtin))
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);src=tmp/"Interface.swift";src.write_text("import Foundation\n"+tabs+model)
    binary=tmp/"interface-tests"
    subprocess.run(["swiftc","-parse-as-library",str(src),str(pathlib.Path(__file__).with_name("InterfaceTests.swift")),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
