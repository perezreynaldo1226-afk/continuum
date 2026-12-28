"""Extract and run pure Swift tests for Repos core and Tweak compatibility. Supports --extract-only on Linux."""
import argparse, pathlib, shutil, subprocess, tempfile

def block(path, name):
    text = path.read_text()
    start = "// BEGIN CONTINUUM " + name
    end = "// END CONTINUUM " + name
    if text.count(start) != 1 or text.count(end) != 1:
        raise RuntimeError(f"{name} markers missing or duplicated in {path.name}")
    return text.split(start, 1)[1].split(end, 1)[0]

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--livecontainer", type=pathlib.Path, required=True)
    p.add_argument("--extract-only", action="store_true")
    a = p.parse_args()

    app = a.livecontainer / "LiveContainerSwiftUI"
    repos_file = app / "Views/Repos/LCReposView.swift"
    import_file = app / "Models/LCRepositoryImport.swift"
    tweak_model = app / "Models/LCTweakCompatibility.swift"
    tweak_view = app / "Views/LCTweaksView.swift"
    loader_file = a.livecontainer / "TweakLoader/TweakLoader.m"

    repos_core = block(repos_file, "REPOS CORE")
    import_core = block(import_file, "REPOSITORY IMPORT")
    tweak_core = block(tweak_model, "TWEAK COMPAT CORE")

    repos_text = repos_file.read_text()
    if "struct LCReposView: View" not in repos_text:
        raise RuntimeError("LCReposView missing")
    if "sharedModel.repositoryImport = LCRepositoryPackage(" not in repos_text:
        raise RuntimeError("LCReposView must hand off via sharedModel.repositoryImport")
    if "sharedModel.pendingRepositoryAddress" not in repos_text:
        raise RuntimeError("LCReposView must observe sharedModel.pendingRepositoryAddress")
    if "ReposSyncCloser.syncAndClose" not in repos_text:
        raise RuntimeError("LCReposView must use single-owner ReposSyncCloser.syncAndClose")
    if "state.isCurrent(token)" not in repos_text or "state.finish(token: token)" not in repos_text:
        raise RuntimeError("LCReposView downloader callbacks must be token-scoped")
    if "InstallAppNotification" in repos_text:
        raise RuntimeError("LCReposView must not use legacy InstallAppNotification")
    if "URLSession.shared.data(" in repos_text:
        raise RuntimeError("LCReposView must not use unbounded URLSession.shared.data")

    tweak_view_text = tweak_view.read_text()
    if "stageAndInstallTweak" not in tweak_view_text:
        raise RuntimeError("LCTweaksView must use stageAndInstallTweak")
    if "signBinary:" not in tweak_view_text or "checkCodeSignature(" not in tweak_view_text:
        raise RuntimeError("LCTweaksView must sign inside staging and verify code signature")
    if ".intentionallyUnsigned" not in tweak_view_text:
        raise RuntimeError("LCTweaksView must distinguish intentional unsigned mode")
    if "isFolder: result.isFolder" not in tweak_view_text:
        raise RuntimeError("LCTweaksView must preserve framework isFolder flag")
    if "newFolderInput.open()" not in tweak_view_text:
        raise RuntimeError("LCTweaksView createNewFolder must use newFolderInput")
    if "LCTweakAdmission.prepare(" not in tweak_view_text or "LCTweakAdmission.change(" not in tweak_view_text:
        raise RuntimeError("LCTweaksView must guard live-tree mutations with LCTweakAdmission")
    if "minOrphanAgeSeconds" in tweak_core:
        raise RuntimeError("sweepStaleStagingDirectories must not delete lockless dirs based on age")

    loader_text = loader_file.read_text()
    if "if (!tweakFolderC || tweakFolderC[0] == '\\0')" not in loader_text:
        raise RuntimeError("TweakLoader.m missing NULL/empty getenv guard")

    if a.extract_only:
        print("Extracted Repos core, repository import contract, and Tweak compatibility core; static checks passed (no swiftc run).")
        return

    if not shutil.which("swiftc"):
        p.error("Swift compiler unavailable; use --extract-only on Linux")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        src = tmp / "ReposTweaksCore.swift"
        src.write_text("import CryptoKit\nimport Darwin\nimport Foundation\n" + import_core + "\n" + repos_core + "\n" + tweak_core)
        binary = tmp / "repos-tweaks-tests"
        test_src = pathlib.Path(__file__).with_name("ReposTweaksTests.swift")
        subprocess.run(["swiftc", "-parse-as-library", str(src), str(test_src), "-o", str(binary)], check=True)
        work = tmp / "work"
        work.mkdir()
        subprocess.run([str(binary), str(work)], check=True)

if __name__ == "__main__":
    main()
