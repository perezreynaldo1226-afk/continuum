"""Extract and run Objective-C tests for LCSharedUtils continuumMayBePreparingContainer. Supports --extract-only on Linux."""
import argparse, pathlib, platform, shutil, subprocess, tempfile

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--livecontainer", type=pathlib.Path, required=True)
    p.add_argument("--extract-only", action="store_true")
    a = p.parse_args()

    src_path = a.livecontainer / "LiveContainer/LCSharedUtils.m"
    text = src_path.read_text()
    start = "// BEGIN CONTINUUM PREP READER"
    end = "// END CONTINUUM PREP READER"
    if text.count(start) != 1 or text.count(end) != 1:
        raise RuntimeError("PREP READER markers missing or duplicated in LCSharedUtils.m")
    extracted = text.split(start, 1)[1].split(end, 1)[0]

    for needle in [
        "O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC",
        "S_ISDIR(dirStat.st_mode)",
        "S_ISREG(st.st_mode)",
        "kMaxRecordBytes",
        "CFBooleanGetTypeID()",
        "predatesRestart",
    ]:
        if needle not in extracted:
            raise RuntimeError(f"missing required guard in prep reader: {needle}")

    import re
    app_model = (a.livecontainer / "LiveContainerSwiftUI/Models/LCAppModel.swift").read_text()
    if "onlyIfClosed: true" not in app_model or "onlyIfClosed: force" in app_model:
        raise RuntimeError("LCAppModel.signApp must always pass onlyIfClosed: true for mutating preparations")
    if "assertNotPreparing" not in app_model:
        raise RuntimeError("LCAppModel.signApp must use read-only assertNotPreparing on already-prepared path")
    if "changeKeys + guestTweakKeys" not in app_model:
        raise RuntimeError("LCAppModel.signApp read-only path must check guestTweakKeys")
    if "continuumMayUseTweakKeys" not in text:
        raise RuntimeError("LCSharedUtils.m must implement continuumMayUseTweakKeys")

    app_info_m = (a.livecontainer / "LiveContainerSwiftUI/Models/LCAppInfo.m").read_text()
    m_obj = re.search(r"int\s+currentPatchRev\s*=\s*(\d+)\s*;", app_info_m)
    m_sw = re.search(r"let\s+currentPatchRev\s*=\s*(\d+)\b", app_model)
    if not m_obj or not m_sw or m_obj.group(1) != m_sw.group(1):
        raise RuntimeError(f"currentPatchRev mismatch: LCAppInfo.m={m_obj.group(1) if m_obj else None} vs LCAppModel.swift={m_sw.group(1) if m_sw else None}")

    dmv = (a.livecontainer / "LiveContainerSwiftUI/Views/Settings/DataManagement/LCDataManagementView.swift").read_text()
    if "shouldSkipDanglingSharedTweakItem" not in dmv or "MultitaskManager.changeApp(containers: tweakKeys)" not in dmv:
        raise RuntimeError("LCDataManagementView.moveDanglingFolders must skip global and guard each move with MultitaskManager.changeApp")

    loader = (a.livecontainer / "TweakLoader/TweakLoader.m").read_text()
    loading = ""
    for name in ("FILES", "LOADING"):
        first, last = f"// BEGIN CONTINUUM TWEAK {name}", f"// END CONTINUUM TWEAK {name}"
        if loader.count(first) != 1 or loader.count(last) != 1:
            raise RuntimeError(f"TWEAK {name} markers missing or duplicated in TweakLoader.m")
        loading += loader.split(first, 1)[1].split(last, 1)[0]

    if a.extract_only:
        print("Extracted ObjC prep reader, verified currentPatchRev parity, and checked LCAppModel/tweak admission invariants (no clang run).")
        return

    if platform.system() != "Darwin" or not shutil.which("clang"):
        p.error("macOS with clang required; use --extract-only on Linux")

    template = pathlib.Path(__file__).with_name("PrepReaderTests.m").read_text()
    combined = template.replace("/* EXTRACTED_PREP_READER */", extracted).replace("/* EXTRACTED_TWEAK_LOADING */", loading)
    with tempfile.TemporaryDirectory() as tmp:
        t = pathlib.Path(tmp)
        m_file = t / "PrepReaderTests.m"
        m_file.write_text(combined)
        bin_file = t / "prep-reader-tests"
        subprocess.run(
            ["clang", "-fobjc-arc", "-Wall", "-Wextra", "-framework", "Foundation", str(m_file), "-o", str(bin_file)],
            check=True,
        )
        work = t / "work"
        work.mkdir()
        subprocess.run([str(bin_file), str(work)], check=True)

if __name__ == "__main__":
    main()
