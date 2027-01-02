"""Compile and run Gemini's offline Phase 4 bootstrap, pairing, recovery, and secure transfer tests. Supports --extract-only on Linux."""
import argparse, pathlib, shutil, subprocess, tempfile, zipfile

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--extract-only", action="store_true")
    a = p.parse_args()

    here = pathlib.Path(__file__).resolve().parent
    shared_dir = here / "phase4"
    gemini_dir = here / "phase4_gemini"
    bootstrap_dir = here / "phase4_bootstrap"

    # Reuse Claude's exact contracts and accepted PR #27 estimator/diagnostics (no duplicate @main).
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
    estimator_sources = [
        gemini_dir / "AppIDBudgetEstimator.swift",
        gemini_dir / "SigningDiagnostics.swift",
    ]
    bootstrap_sources = [
        bootstrap_dir / "PairingAndCompatibility.swift",
        bootstrap_dir / "BootstrapCoordinator.swift",
        bootstrap_dir / "SecureTransferProtocol.swift",
        bootstrap_dir / "BootstrapTransferTests.swift",
    ]
    all_sources = shared_sources + estimator_sources + bootstrap_sources
    for f in all_sources:
        if not f.exists():
            raise RuntimeError(f"missing source file: {f}")

    # Static guardrails: strictly offline prototype with no network, signing, device, or raw secret transport.
    forbidden_tokens = (
        "URLSession",
        "SecItemAdd",
        "codesign",
        "ldid",
        "removeItem(",
        "NWConnection",
        "MultipeerConnectivity",
        "Process(",
    )
    for f in bootstrap_sources[:3]:
        text = f.read_text()
        for token in forbidden_tokens:
            if token in text:
                raise RuntimeError(f"{f.name} must remain strictly offline (found {token})")

    if a.extract_only:
        print("Verified Phase 4 bootstrap/pairing/recovery/transfer source files and offline guardrails (no swiftc run).")
        return

    if not shutil.which("swiftc"):
        p.error("Swift compiler unavailable; use --extract-only on Linux")

    app = pathlib.PurePosixPath("Payload/LiveContainer.app")
    paths = [
        "Info.plist",
        "Frameworks/SideStoreApp.framework/Info.plist",
        "PlugIns/LiveProcess.appex/Info.plist",
        "PlugIns/ShareExtension.appex/Info.plist",
        "Extensions/LaunchAppExtension.appex/Info.plist",
        "PlugIns/LiveWidgetExtension.appex/Info.plist",
    ]

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = pathlib.Path(tmp)
        work_dir = tmp_path / "work"
        work_dir.mkdir()
        ipa_path = tmp_path / "fixture.ipa"
        with zipfile.ZipFile(ipa_path, "w", zipfile.ZIP_DEFLATED) as z:
            for rel in paths:
                z.writestr(str(app / rel), "fixture " * 100)
        binary = tmp_path / "bootstrap-transfer-tests"
        subprocess.run(
            ["swiftc", "-parse-as-library", *map(str, all_sources), "-o", str(binary)],
            check=True,
        )
        subprocess.run([str(binary), str(work_dir), str(ipa_path)], check=True, timeout=120)

    print("Offline Phase 4 bootstrap, pairing, recovery, and secure transfer tests passed; nothing was signed, installed, or sent.")

if __name__ == "__main__":
    main()
