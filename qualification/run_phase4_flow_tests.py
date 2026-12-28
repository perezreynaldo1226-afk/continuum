"""Run all offline Phase 4 parts together, stopped at every point. No signing, account, network or device."""
import pathlib,shutil,subprocess,tempfile
here=pathlib.Path(__file__).parent
if not shutil.which("swiftc"):raise SystemExit("Swift compiler unavailable")
sources=[*sorted((here/"phase4").glob("*.swift")),here/"phase4_gemini/AppIDBudgetEstimator.swift",here/"phase4_integration/CombinedFlowTests.swift"]
with tempfile.TemporaryDirectory() as tmp:
    binary=pathlib.Path(tmp)/"flow-tests";work=pathlib.Path(tmp)/"work";work.mkdir()
    subprocess.run(["swiftc","-parse-as-library","-D","COMBINED",*map(str,sources),"-o",str(binary)],check=True)
    subprocess.run([str(binary),str(work)],check=True,timeout=300)
print("Combined Phase 4 flow tests passed; nothing was signed, installed or sent.")
