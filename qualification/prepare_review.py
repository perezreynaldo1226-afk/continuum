"""Verify pinned full checkouts; replay patches privately; optionally apply to fresh review branches.

No fetch, signing, build, device communication, remote changes, or rollback.
"""
import argparse,hashlib,json,pathlib,stat,subprocess,tempfile
from verify_baseline import absent_paths,check_absent,check_repo,extra_files,unsafe_path
HERE=pathlib.Path(__file__).resolve().parent
def git(root,*args):return subprocess.check_output(["git","--no-optional-locks","-C",str(root),*args])
def run(root,*args):subprocess.run(["git","-C",str(root),*args],check=True)
def touched(patches):
    files=set()
    for patch in patches:
        # Inside a repository's subfolder Git would silently skip other paths.
        out=subprocess.check_output(["git","apply","--numstat","-z",str(HERE/patch)],cwd=HERE.anchor)
        for entry in out.split(b"\0"):
            if not entry:continue
            name=entry.decode().split("\t",2)[2]
            if unsafe_path(name): raise ValueError("unsafe patch path")
            files.add(name)
    return sorted(files)
def reviewed(files,spec):
    """Return which of these paths the patches create; reject unreviewed ones."""
    absent=absent_paths(spec)
    unknown=set(files)-set(spec["files"])-absent
    if unknown:raise RuntimeError(f"source paths need separate baseline review: {sorted(unknown)}")
    return set(files)&absent
def digest(root,name,*,new=False):
    path=root/name
    try:mode=path.lstat().st_mode
    except (FileNotFoundError,NotADirectoryError):raise RuntimeError("patched file missing: "+name) from None
    if not stat.S_ISREG(mode):raise RuntimeError("patched path is not a regular file: "+name)
    if new and mode&0o111:raise RuntimeError("new file must not be executable: "+name)
    return hashlib.sha256(path.read_bytes()).hexdigest()
def check_applied(root,spec,expected):
    """Require exactly the reviewed changes, new files and bytes on a pinned checkout."""
    created=reviewed(expected,spec)
    names=lambda *args:{n.decode() for n in git(root,*args).split(b"\0") if n}
    if names("diff","--name-only","-z","HEAD")!=set(expected)-created:
        raise RuntimeError("modified tracked files differ from reviewed patch set")
    # Xcode builds whatever is in a synchronized folder, ignored by Git or not.
    if extra_files(root)!=created:
        raise RuntimeError("new files differ from reviewed patch set")
    for name,sha in expected.items():
        if digest(root,name,new=name in created)!=sha:raise RuntimeError("unexpected bytes: "+name)
def replay(source,spec,patches,*,fixture=False):
    files=touched(patches)
    created=reviewed(files,spec)
    if created:
        # Blobs alone cannot show that a path is new.
        if fixture:raise RuntimeError("new files need the complete pinned checkout")
        errors=check_absent(source,spec)
        if errors:raise RuntimeError(f"absence not proven: {errors}")
    with tempfile.TemporaryDirectory() as tmp:
        root=pathlib.Path(tmp);run(root,"init","-q")
        for name in files:
            if name in created:continue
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
            # Record new files so the whitespace check covers them.
            run(root,"add","--intent-to-add",".")
            run(root,"diff","--check")
            print("PASS:",patch)
        return {name:digest(root,name,new=name in created) for name in files}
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
        try:check_applied(root,spec,expected[key])
        except RuntimeError as e:parser.error(f"{key}: {e}")
    print("Local review branches prepared. No commit, push, signing, or build performed.")
if __name__=="__main__":main()
