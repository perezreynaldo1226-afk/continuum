"""Compile and run Gemini's offline Phase 4 App ID, extension inventory, and signing diagnostic tests. Supports --extract-only on Linux."""
import argparse, pathlib, shutil, subprocess, tempfile

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--extract-only", action="store_true")
    a = p.parse_args()

    here = pathlib.Path(__file__).resolve().parent
    shared_dir = here / "phase4"
    gemini_dir = here / "phase4_gemini"

    # Reuse Claude's exact contract definitions (excluding Claude's @main test files).
    shared_sources = [
        shared_dir / "UpdateRelease.swift",
        shared_dir / "UpdateKeys.swift",
        shared_dir / "UpdatePlan.swift",
        shared_dir / "UpdateFile.swift",
        shared_dir / "UpdateBackup.swift",
        shared_dir / "UpdateCertificate.swift",
        shared_dir / "UpdateExport.swift",
        shared_dir / "AccountLedger.swift",
        shared_dir / "UpdateJournal.swift",
    ]
    gemini_sources = [
        gemini_dir / "AppIDBudgetEstimator.swift",
        gemini_dir / "SigningDiagnostics.swift",
        gemini_dir / "AppIDDiagnosticsTests.swift",
    ]
    for f in shared_sources + gemini_sources:
        if not f.exists():
            raise RuntimeError(f"missing source file: {f}")

    # Static guardrails: no network/account/signing calls, no extension stripping, no secret logging.
    for f in gemini_sources[:2]:
        text = f.read_text()
        for forbidden in ("URLSession", "SecItemAdd", "codesign", "ldid", "removeItem("):
            if forbidden in text:
                raise RuntimeError(f"{f.name} must remain purely offline and read-only (found {forbidden})")

    if a.extract_only:
        print("Verified Phase 4 Gemini source files and offline guardrails (no swiftc run).")
        return

    if not shutil.which("swiftc"):
        p.error("Swift compiler unavailable; use --extract-only on Linux")

    with tempfile.TemporaryDirectory() as tmp:
        binary = pathlib.Path(tmp) / "appid-diagnostics-tests"
        subprocess.run(
            ["swiftc", "-parse-as-library", *map(str, shared_sources + gemini_sources), "-o", str(binary)],
            check=True,
        )
        subprocess.run([str(binary)], check=True, timeout=120)

if __name__ == "__main__":
    main()
