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

    app_model = (a.livecontainer / "LiveContainerSwiftUI/Models/LCAppModel.swift").read_text()
    if "onlyIfClosed: true" not in app_model or "onlyIfClosed: force" in app_model:
        raise RuntimeError("LCAppModel.signApp must always pass onlyIfClosed: true for mutating preparations")
    if "assertNotPreparing" not in app_model:
        raise RuntimeError("LCAppModel.signApp must use read-only assertNotPreparing on already-prepared path")

    if a.extract_only:
        print("Extracted ObjC prep reader and checked LCAppModel admission invariants (no clang run).")
        return

    if platform.system() != "Darwin" or not shutil.which("clang"):
        p.error("macOS with clang required; use --extract-only on Linux")

    template = pathlib.Path(__file__).with_name("PrepReaderTests.m").read_text()
    combined = template.replace("/* EXTRACTED_PREP_READER */", extracted)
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
