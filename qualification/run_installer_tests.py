"""Test Continuum Setup against a pretend Apple account and iPhone. Nothing is signed for a real phone, sent or installed."""
import argparse,ast,importlib.metadata,os,pathlib,platform,re,shutil,subprocess,sys,tempfile
sys.dont_write_bytecode=True
p=argparse.ArgumentParser(description=__doc__)
p.add_argument("--baristore",type=pathlib.Path,help="a repository that has the pinned commit; fetched if missing")
a=p.parse_args()
here=pathlib.Path(__file__).resolve().parent;home=here/"phase4_installer"
sys.path.insert(0,str(home))
import materialize
source={f.name:f.read_text() for f in sorted((home/"continuum_setup").glob("*.py"))}
text="".join(source.values())
# Off, and nothing can be trusted yet.
if source["__init__.py"].count("LIVE = True\n")!=1 or re.search(r"LIVE\s*=[^=]",text.replace("LIVE = True\n","",1)):raise RuntimeError("Continuum Setup is not switched off")
if source["__init__.py"].count("PROBE = False\n")!=1 or text.count("PROBE = ")!=1:raise RuntimeError("the look at a phone is not switched off")
# It has no way to an account, to signing, or to change a phone.
for word in ("sign_in","package","setup","Afc","AFC","HOUSE_ARREST","LOCKDOWN","urllib","requests","portal","http","app_container","install_profile","phone.Phone","upload","link.pair","pair_with_file","flow"):
    if re.search(r"\b"+re.escape(word)+r"\b",source["probe.py"].split('"""',2)[2]):raise RuntimeError("probe.py uses "+word)
if source["setup.py"].count("REPAIR_IS_DESIGNED = False\n")!=1 or source["setup.py"].count("SIGNER_CAN_BE_PROVEN = False\n")!=1 or source["setup.py"].count('QUALIFIED = frozenset({("27.3.1", "24C101")})\n')!=1 or \
        source["setup.py"].count("FIRST_INSTALL_EVIDENCE = False\n")!=1 or text.count("FIRST_INSTALL_EVIDENCE = ")!=1 or \
        source["setup.py"].count("RENEWAL_EVIDENCE = False\n")!=1 or text.count("RENEWAL_EVIDENCE = ")!=1 or \
        source["setup.py"].count("UPDATE_EVIDENCE = True\n")!=1 or text.count("UPDATE_EVIDENCE = ")!=1:raise RuntimeError("a way was opened without review")
if source["trust.py"].count('ROOT_KEYS = {"root-1": bytes.fromhex("b77c3888b342c57955bc3285fbbff813e87d77e19b376a4a4164c23bc1d6d8d3")}\n')!=1:raise RuntimeError("a root key was added without review")
# The trial of a test app: its own switch, off; no reviewed package yet; and only the two changes it was designed for.
trial=source["trial.py"].split('"""',2)[2]
if source["__init__.py"].count("\nTRIAL = False\n")!=1 or len(re.findall(r"(?<![A-Z_])TRIAL = ",text))!=1 or source["__init__.py"].count("TRIAL_INVENTORY = False\n")!=1 or \
        text.count("TRIAL_INVENTORY = ")!=1 or trial.count("PACKAGE = None\n")!=1 or "check_live" in trial or \
        trial.count('CHANGES = frozenset({"addAppId", "downloadTeamProvisioningProfile"})\n')!=1 or "TRIAL" in source["setup.py"]+source["phone.py"]+source["apple.py"]:
    raise RuntimeError("the trial is not switched off by itself")
for word in ("submitDevelopmentCSR","addDevice","addApplicationGroup","assignApplicationGroup","install_profile",".add_profile(",".give_pairing(",".take_back_pairing(","app_container",
             "HOUSE_ARREST","pair_with_file","link.pair","updateAppId","account.certificate(","account.device(","account.group(","p12"):
    if word in trial:raise RuntimeError("trial.py uses "+word)
# The update trial: its own switch, off; no reviewed packages; no request beyond the first trial's two, which only A makes.
upd=source["update_trial.py"].split('"""',2)[2]
if source["__init__.py"].count("UPDATE_TRIAL = False\n")!=1 or text.count("UPDATE_TRIAL = ")!=1 or upd.count("PACKAGES = None\n")!=1 or \
        "check_live" in upd or "UPDATE_TRIAL" in source["setup.py"]+source["phone.py"]+source["apple.py"]+source["trial.py"] or \
        upd.count("trial.Trial.app_id(")!=1 or upd.count("trial.Trial.profile(")!=1 or upd.count(".allow(")!=0:
    raise RuntimeError("the update trial is not switched off by itself")
for word in ("submitDevelopmentCSR","addDevice","addApplicationGroup","assignApplicationGroup","updateAppId","revoke","install_profile",".add_profile(",
             ".give_pairing(",".take_back_pairing(","write_file","pair_with_file","link.pair","p12","account.certificate(","account.device(",
             "account.group(","account.profile(","ask_app_id(","SIGNER_CAN_BE_PROVEN","import_certificate"):
    if word in upd:raise RuntimeError("update_trial.py uses "+word)
# The backup: its own switch, off; Continuum's Documents only, read only, through a reader that has no way to write.
bak=source["backup.py"].split('"""',2)[2]
if source["__init__.py"].count("BACKUP = False\n")!=1 or text.count("BACKUP = ")!=1 or "check_live" in bak or \
        "BACKUP" in source["setup.py"]+source["phone.py"]+source["apple.py"]+source["trial.py"]+source["update_trial.py"] or \
        bak.count("services.app_container(")!=2 or bak.count("services.app_container(self.session, name, True)")!=1 or "services.Afc" in bak or \
        bak.count("services.app_container(self.session, name, False)")!=1 or bak.count('path = "/Library/Preferences/%s.plist" % name\n')!=1 or \
        bak.count("afc.read_file(path, size + 1)")!=1 or bak.count("return chosen(afc.read_file(path, size + 1))")!=1 or \
        any(w in bak.split("SETTINGS_KEYS = frozenset(",1)[1].split(")",1)[0] for w in ("Certificate","Password","UDID","Address","Bookmark","Scheme")) or \
        len(re.findall(r"\._op\(",bak))!=1 or bak.count("self._afc._op(GET_FILE_INFO,")!=1 or bak.count("GET_FILE_INFO = 0x0A\n")!=1:
    raise RuntimeError("the backup is not switched off by itself, or reads more than it may")
for word in ("write_file",".install(","install_","upload","sign_in","sign(","Account","portal","apple.","give_pairing","take_back_pairing","add_profile",
             "pair_with_file","link.pair","p12","VendContainer","os.remove","shutil.rmtree","os.unlink","ledger.keep","journal.update"):
    if word in bak:raise RuntimeError("backup.py uses "+word)
# The prerequisites: their own switch, off; only the two requests they were designed for, through Continuum's one way to each.
pre=source["prerequisites.py"].split('"""',2)[2]
if any(source["__init__.py"].count(s+" = False\n")!=1 or text.count(s+" = ")!=1 for s in ("PREREQUISITE_DEVICE","PREREQUISITE_CERTIFICATE","PREREQUISITE_REVOKE")) or "check_live" in pre or \
        pre.count('CHANGES = {"device": "addDevice", "certificate": apple.CERTIFICATE_REQUEST}\n')!=1 or "PREREQUISITE_" in source["trial.py"]+source["phone.py"]+source["apple.py"]+source["setup.py"]+source["journal.py"].replace("PREREQUISITE_STATES","").replace("PREREQUISITES_FOLDER",""):
    raise RuntimeError("the prerequisites are not switched off by themselves")
for word in ("addAppId","downloadTeamProvisioningProfile","addApplicationGroup","assignApplicationGroup","updateAppId","install_profile",".add_profile(",
             ".give_pairing(",".take_back_pairing(",".upload(",".install(","app_container","HOUSE_ARREST","pair_with_file","link.pair","p12","import_certificate",
             "account.profile(","ask_app_id","sign(","PACKAGE",".change("):
    if word in pre.replace("account.change(REVOKE","",1):raise RuntimeError("prerequisites.py uses "+word)
# The one revocation: one constant and one request, both in prerequisites.py, behind PREREQUISITE_REVOKE; no other way anywhere.
if pre.count('REVOKE = "revokeDevelopmentCert"')!=1 or pre.count("account.change(REVOKE")!=1 or text.count("account.change(REVOKE")!=1 or \
        "REVOKE" in text.replace(pre,"").replace("PREREQUISITE_REVOKE","") or pre.count("check(\"revoke\")")<3:
    raise RuntimeError("the revocation is not in one reviewed place")
for name,call in {"phone.py":"check_live()\n        self.record","apple.py":"check_live()\n    restrict()"}.items():
    if source[name].count(call)!=1:raise RuntimeError(name+" does not check the switch first")
# What it must never ask for, by itself or through BariStore.
for word in (".revoke(","revokedevelopment",".uninstall(","remove_profile(","portal.certificate(","service.certificate(","ensure_device(",".group_id(","services.install(","deleteappid"):
    if word in text.lower().replace('revoke = "revokedevelopmentcert"',"",1):raise RuntimeError("not allowed here: "+word)
if text.count('"Command": "Install"')!=1 or text.count('self.change("addAppId"')!=1 or ".add_app_id(" in text or text.count("services.install_profile(")!=1 or text.count('"submitDevelopmentCSR"')!=1 or text.count("self.change(CERTIFICATE_REQUEST")!=1 or \
        "CERTIFICATE_REQUEST" in text.replace('CERTIFICATE_REQUEST = "submitDevelopmentCSR"',"").replace("self.change(CERTIFICATE_REQUEST","").replace("apple.CERTIFICATE_REQUEST}","",1):raise RuntimeError("more than one place asks")
# The owner's own anisette server: its own switch, off; read only by apple.choose_servers and its own command; no way to an account or a phone.
pa=source["private_anisette.py"].split('"""',2)[2]
if source["__init__.py"].count("PRIVATE_ANISETTE = True\n")!=1 or text.count("PRIVATE_ANISETTE = ")!=1 or text.count("PRIVATE_ANISETTE")!=7 or \
        source["apple.py"].count("PRIVATE_ANISETTE")!=3 or "check_live" in pa:
    raise RuntimeError("the private anisette server is not switched off by itself")
for word in ("srp_login","login_on","gsa.login","second_factor","app_token","portal","Portal","Account","account.","ask_app_id",".change(","revoke","phone","pair","install","upload","sign(","p12","LIVE","TRIAL","PREREQUISITE","ledger","journal"):
    if word in pa:raise RuntimeError("private_anisette.py uses "+word)
wanted=(home/"requirements.txt").read_text().split()[0].split("==")[1]
try:python=sys.executable if importlib.metadata.version("cryptography")==wanted else None
except importlib.metadata.PackageNotFoundError:python=None
if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
with tempfile.TemporaryDirectory() as t:
    t=pathlib.Path(t);root=t/"setup"
    contracts=[here/"phase4"/(n+".swift") for n in ("UpdateFile","UpdateKeys","UpdateRelease","UpdatePlan","AccountLedger")]
    swift=subprocess.Popen(["swiftc","-parse-as-library",*map(str,contracts),str(home/"tests/Exchange.swift"),"-o",str(t/"exchange")])
    try:
        if python is None:
            # The pinned version, for these tests only.
            subprocess.run([sys.executable,"-m","venv",str(t/"venv")],check=True)
            python=str(t/"venv/bin/python3")
            subprocess.run([python,"-m","pip","install","-q","--disable-pip-version-check","--only-binary=:all:","--require-hashes","-r",str(home/"requirements.txt")],check=True)
        materialize.materialize(root,a.baristore,tests=True)
        # Only pinned files, and none that needs one that is not there.
        for f in (root/"baristore").rglob("*.py"):
            for n in ast.walk(ast.parse(f.read_text())):
                if isinstance(n,(ast.Import,ast.ImportFrom)) and not getattr(n,"level",0):
                    for m in [x.name for x in n.names] if isinstance(n,ast.Import) else [n.module]:
                        if m.split(".")[0] not in sys.stdlib_module_names|{"cryptography","certifi"}:raise RuntimeError(f"{f.name} needs {m}")
        shutil.copytree(home/"tests",root/"tests",dirs_exist_ok=True)
        shutil.copy(here/"trial_app/build.py",root/"tests/trial_build.py")
        shutil.copy(here/"trial_app/build_update.py",root/"tests/update_build.py")
        # The real test app, where swiftc has the iOS SDK: twice, in two folders, and the same bytes both times.
        real,updates=None,{}
        if platform.system()=="Darwin" and subprocess.run(["xcrun","--sdk","iphoneos","--show-sdk-path"],capture_output=True).returncode==0:
            sys.path.insert(0,str(here/"trial_app"))
            import build as trial_app
            built=[trial_app.build(t/("trial-%d"%n)) for n in (1,2)]
            if built[0][1:]!=built[1][1:]:sys.exit("the test app is not the same twice")
            real=str(built[0][0])
            print("Test app, unsigned: size=%d sha256=%s"%built[0][1:],flush=True)
            import build_update
            made=[build_update.make(t/("update-%d"%n)) for n in (1,2)]
            if any(made[0][k][1:]!=made[1][k][1:] for k in ("a","b")):sys.exit("the update test app is not the same twice")
            updates={"UPDATE_IPA_A":str(made[0]["a"][0]),"UPDATE_IPA_B":str(made[0]["b"][0])}
            for k in ("a","b"):print("Update test app %s, unsigned: size=%d sha256=%s"%((k.upper(),)+made[0][k][1:]),flush=True)
        else:
            print("Test app not built here: no iOS SDK. test_trial uses a pretend package.",flush=True)
    finally:
        failed=swift.wait()
    if failed:sys.exit("the Swift side did not compile")
    for f in ("test_installer","test_exchange","test_trial","test_update_trial","test_backup","test_prompt","test_signin","test_attempts","test_prerequisites","test_private_anisette"):
        print(f"Running {f} ({platform.system()}, Python {platform.python_version()})",flush=True)
        subprocess.run([python,"-B","-m","unittest",f],cwd=root/"tests",env={**os.environ,"PYTHONPATH":str(root),"EXCHANGE":str(t/"exchange"),
                       **({"TRIAL_IPA":real} if real else {}),**updates},check=True,timeout=300)
    # The owner's release keys and signed files, against Setup's own trust.py: with the same pinned cryptography.
    print(f"Running test_continuum_release ({platform.system()}, Python {platform.python_version()})",flush=True)
    subprocess.run([python,"-B","-m","unittest","test_continuum_release"],cwd=here,env={**os.environ,"PYTHONPATH":str(root)+os.pathsep+str(here)},
                   check=True,timeout=300)
# The Mac side of the owner's own anisette server: offline, with the Mac's own openssl and Caddy where they are.
print(f"Running test_private_anisette_mac ({platform.system()}, Python {platform.python_version()})",flush=True)
subprocess.run([sys.executable,"-B","-m","unittest","test_private_anisette_mac"],cwd=here,check=True,timeout=300)
# The disposable one-command launcher for the owner's iPhone, offline.
print(f"Running test_continuum_go ({platform.system()}, Python {platform.python_version()})",flush=True)
subprocess.run([sys.executable,"-B","-W","ignore::ResourceWarning","-m","unittest","test_continuum_go"],cwd=here,check=True,timeout=300)
print("All Continuum Setup tests passed.")
