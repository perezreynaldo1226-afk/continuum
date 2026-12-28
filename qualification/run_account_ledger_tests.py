"""Compile and run offline unified account ledger coordinator tests. Supports --extract-only on Linux."""
import argparse, pathlib, shutil, subprocess, tempfile

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--extract-only", action="store_true")
    a = p.parse_args()

    here = pathlib.Path(__file__).resolve().parent
    shared_dir = here / "phase4"
    prep_dir = here / "phase4_ledger_crypto_prep"

    shared_sources = [
        shared_dir / "UpdateRelease.swift",
        shared_dir / "UpdateKeys.swift",
        shared_dir / "UpdatePlan.swift",
        shared_dir / "UpdateFile.swift",
        shared_dir / "UpdateBackup.swift",
        shared_dir / "UpdateJournal.swift",
    ]
    prep_sources = [
        prep_dir / "AccountLedgerCoordinator.swift",
        prep_dir / "AccountLedgerCoordinatorTests.swift",
    ]
    all_sources = shared_sources + prep_sources
    for f in all_sources:
        if not f.exists():
            raise RuntimeError(f"missing source file: {f}")

    forbidden = ("URLSession", "SecItemAdd", "codesign", "ldid", "removeItem(", "NWConnection", "MultipeerConnectivity", "Process(")
    text = prep_sources[0].read_text()
    for token in forbidden:
        if token in text:
            raise RuntimeError(f"{prep_sources[0].name} must remain strictly offline (found {token})")

    if a.extract_only:
        print("Verified unified account ledger source files and offline guardrails (no swiftc run).")
        return

    if not shutil.which("swiftc"):
        p.error("Swift compiler unavailable; use --extract-only on Linux")

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = pathlib.Path(tmp)
        work_dir = tmp_path / "work"
        work_dir.mkdir()
        binary = tmp_path / "account-ledger-tests"
        subprocess.run(
            ["swiftc", "-parse-as-library", *map(str, all_sources), "-o", str(binary)],
            check=True,
        )
        subprocess.run([str(binary), str(work_dir)], check=True, timeout=120)

    print("Offline unified account ledger tests passed; nothing was signed, installed, or sent.")

if __name__ == "__main__":
    main()
