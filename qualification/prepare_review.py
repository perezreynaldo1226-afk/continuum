"""Verify pinned full checkouts; replay patches privately; optionally apply to fresh review branches.

No fetch, signing, build, device communication, remote changes, or rollback.
"""
import argparse,hashlib,json,pathlib,subprocess,tempfile
from verify_baseline import check_repo
HERE=pathlib.Path(__file__).resolve().parent
def git(root,*args):return subprocess.check_output(["git","--no-optional-locks","-C",str(root),*args])
def run(root,*args):subprocess.run(["git","-C",str(root),*args],check=True)
def touched(patches):
    files=set()
    for patch in patches:
        out=subprocess.check_output(["git","apply","--numstat","-z",str(HERE/patch)])
        for entry in out.split(b"\0"):
            if not entry:continue
            name=entry.decode().split("\t",2)[2]
            p=pathlib.PurePosixPath(name)
            if p.is_absolute() or ".." in p.parts: raise ValueError("unsafe patch path")
            files.add(name)
    return sorted(files)
def replay(source,spec,patches,*,fixture=False):
    files=touched(patches)
    with tempfile.TemporaryDirectory() as tmp:
        root=pathlib.Path(tmp);run(root,"init","-q")
        for name in files:
            sha=spec["files"][name]
            if fixture:
                data=git(source,"cat-file","blob",sha)
            else:
                data=git(source,"show","HEAD:"+name)
            if hashlib.sha1(b"blob "+str(len(data)).encode()+b"\0"+data).hexdigest()!=sha:
                raise RuntimeError("baseline blob mismatch: "+name)
            dest=root/name;dest.parent.mkdir(parents=True,exist_ok=True);dest.write_bytes(data)
        run(root,"add",".")
        for patch in patches:
            run(root,"apply","--check",str(HERE/patch))
            run(root,"apply",str(HERE/patch))
            run(root,"diff","--check")
            print("PASS:",patch)
        return {name:hashlib.sha256((root/name).read_bytes()).hexdigest() for name in files}
def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--livecontainer",type=pathlib.Path,required=True)
    parser.add_argument("--sidestore",type=pathlib.Path,required=True)
    parser.add_argument("--apply",action="store_true",help="create local continuum/review-0.12 branches and apply patches after verifying both baselines")
    args=parser.parse_args()
    specs=json.loads((HERE/"baseline.json").read_text())["repositories"]
    order=json.loads((HERE/"patch_order.json").read_text())
    expected=json.loads((HERE/"patched_blob_manifest.json").read_text())
    pairs=list(zip(("livecontainer","sidestore"),(args.livecontainer.resolve(),args.sidestore.resolve()),specs))
    if pairs[0][1]==pairs[1][1]:parser.error("different checkouts required")
    for key,root,spec in pairs:
        errors=check_repo(root,spec)
        if errors:parser.error(f"{key} baseline failed: {errors}")
    for key,root,spec in pairs:
        result=replay(root,spec,order[key])
        if result!=expected[key]:parser.error(f"{key} patched bytes differ from reviewed manifest")
    if not args.apply:
        print("Clean pinned full repositories and temporary patch replay passed. No checkout modified.")
        return
    for key,root,spec in pairs:
        errors=check_repo(root,spec)
        if errors:parser.error(f"{key} changed after preflight: {errors}")
        branch=subprocess.run(["git","-C",str(root),"show-ref","--verify","--quiet","refs/heads/continuum/review-0.12"])
        if branch.returncode==0:parser.error(f"{key} review branch already exists")
    for key,root,spec in pairs:
        run(root,"switch","-c","continuum/review-0.12")
        for patch in order[key]:
            run(root,"apply","--check",str(HERE/patch));run(root,"apply",str(HERE/patch))
        run(root,"diff","--check")
        for name,sha in expected[key].items():
            if hashlib.sha256((root/name).read_bytes()).hexdigest()!=sha:
                parser.error(f"{key} applied bytes differ: {name}")
    print("Local review branches prepared. No commit, push, signing, or build performed.")
if __name__=="__main__":main()
