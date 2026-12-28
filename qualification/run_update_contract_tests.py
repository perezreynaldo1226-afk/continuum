"""Run the offline update contract tests. No signing, account, network or device."""
import io,pathlib,shutil,subprocess,tempfile,zipfile
here=pathlib.Path(__file__).parent/"phase4"
if not shutil.which("swiftc"):raise SystemExit("Swift compiler unavailable")
app=pathlib.PurePosixPath("Payload/LiveContainer.app")
paths=["Info.plist","Frameworks/SideStoreApp.framework/Info.plist","PlugIns/LiveProcess.appex/Info.plist","PlugIns/ShareExtension.appex/Info.plist","Extensions/LaunchAppExtension.appex/Info.plist","PlugIns/LiveWidgetExtension.appex/Info.plist"]
class Stream(io.BytesIO):
    def seekable(self):return False
    def tell(self):raise OSError
with tempfile.TemporaryDirectory() as tmp:
    tmp=pathlib.Path(tmp);tree=tmp/"tree";work=tmp/"work";work.mkdir()
    for path in paths:
        f=tree/app/path;f.parent.mkdir(parents=True,exist_ok=True);f.write_text("fixture "*200)
    # Archives from real tools must be accepted, with and without data trailers.
    archives=[]
    for name,out in (("zipfile",io.BytesIO()),("streamed-zipfile",Stream())):
        with zipfile.ZipFile(out,"w",zipfile.ZIP_DEFLATED) as z:
            for f in sorted(tree.rglob("*")):z.write(f,f.relative_to(tree))
        archives.append(tmp/(name+".ipa"));archives[-1].write_bytes(out.getvalue())
    # The pinned release script packs with `zip -r`.
    if shutil.which("zip"):
        archives.append(tmp/"zip.ipa")
        subprocess.run(["zip","-qr",str(archives[-1]),"Payload"],cwd=tree,check=True)
    else:print("Archive made by zip not tested: tool unavailable.")
    binary=tmp/"update-tests"
    subprocess.run(["swiftc","-parse-as-library",*map(str,sorted(here.glob("*.swift"))),"-o",str(binary)],check=True)
    subprocess.run([str(binary),str(work),*map(str,archives)],check=True,timeout=300)
print("Offline update contract tests passed; nothing was signed, installed or sent.")
