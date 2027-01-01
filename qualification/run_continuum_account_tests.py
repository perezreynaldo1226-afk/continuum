"""Check the native account's wiring in the patched engines, then run its rules on the patched source.

Signing in from Continuum (part 1 of the native app, #98): anisette only from the owner's private server, one shared
certificate read where the sign-in saves it, nothing created or revoked without the owner's choice, never Continuum's
own certificate, and no second try by itself."""
import argparse,hashlib,json,pathlib,re,shutil,subprocess,tempfile
p=argparse.ArgumentParser()
p.add_argument("--livecontainer",type=pathlib.Path,required=True)
p.add_argument("--sidestore",type=pathlib.Path,required=True)
a=p.parse_args()
lc,ss=a.livecontainer,a.sidestore
def need(ok,what):
    if not ok:raise RuntimeError(what)
def between(text,start,end):
    need(text.count(start)==1 and text.count(end)==1 and text.index(start)<text.index(end),f"{start} isn't marked once")
    return text[text.index(start):text.index(end)]

# SideStore: anisette only from the private server, whatever an older setting says.
provider=(ss/"SideStore/Core/Anisette/AnisetteProvider.swift").read_text()
fetch=provider.split("static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {",1)[1].split("\n    }\n",1)[0]
need([l.strip() for l in fetch.splitlines() if l.strip() and not l.strip().startswith("//")]==["return try await ContinuumAnisette.fetch()"],
     "anisette can come from somewhere other than the private server")
callers=[f for f in (ss/"SideStore").rglob("*.swift") if "upstreamFetch" in f.read_text() and f.name!="AnisetteProvider.swift"]
need(not callers,f"the upstream anisette path is used by {callers}")
account=(ss/"SideStore/Continuum/ContinuumAccount.swift").read_text()
need("URLSession.shared" not in account and "OnDeviceAnisette" not in account and "fetchAnisetteDataWithFailover" not in account,
     "the private-server path can use another session or source")
need(account.count("SecTrustSetAnchorCertificatesOnly(trust, true)")==1 and "SecPolicyCreateSSL(true, host as CFString)" in account,
     "the private server isn't pinned to its own authority and name")
private_provider=account.split("struct ContinuumPrivateAnisetteProvider",1)[1].split("enum ContinuumAnisette",1)[0]
need('"/v3/get_headers"' in private_provider and "URLRequest(url: origin" not in private_provider and "URLRequest(url: server" not in private_provider,
     "the private provider asks the server's root, the v1 fallback")
delegate=(ss/"AltStore/AppDelegate.swift").read_text()
need("performDailySyncIfNeeded" not in delegate,"SideStore still fetches the public server list at launch")
defaults=(ss/"AltStore/Core/Extensions/UserDefaults+AltStore.swift").read_text()
need("isDebugModeEnabled = true" not in defaults and defaults.count("UserDefaults.standard.isDebugModeEnabled = false")==1,
     "SideStore's developer options are forced on")
verify=(ss/"SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift").read_text()
need("permissionCheckingDisabled" not in verify and "try await self.verifyPermissions(of: appBundle, match: appVersion)" in verify,
     "a source's declared permissions can go unchecked")

# SideStore: the certificate. Nothing made or revoked without the owner's choice, one revocation, checked again.
flow=(ss/"SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift").read_text()
mine=between(flow,"    // BEGIN CONTINUUM NATIVE ACCOUNT\n    // Nothing is made","    // END CONTINUUM NATIVE ACCOUNT\n\n    private func requestCertificate")
need(mine.count("revokeCertificate(")==1 and mine.count("requestCertificate(")==2 and not re.search(r"\bfor \w+ in\b|\bwhile\b|\brepeat\b",mine),
     "the Continuum path revokes or requests more than once")
r=mine.index("case .revoke")
need(r<mine.index("fetchCertificates(team: team)")<mine.index("ContinuumCertificateRules.mayRevoke")<mine.index("revokeCertificate("),
     "a revocation isn't checked again on a fresh list first")
need(flow.index("if let policy = self.handler as? ContinuumCertificatePolicy {\n            return try await self.continuumCertificate")<flow.index("if portalCertificates.isEmpty {"),
     "the upstream request or revoke path comes before Continuum's")
need("if let policy = self.handler as? ContinuumCertificatePolicy { try policy.checkTeam(team) }" in flow,"another team's certificate can be used")
handler=account.split("final class ContinuumSignInHandler",1)[1].split("// MARK: - Private anisette server",1)[0]
for name in ("resolveProvisioningError","resolveDeviceRegistrationErrors"):
    body=handler.split(f"func {name}(",1)[1].split("\n    }\n",1)[0]
    need(body.rstrip().endswith("return .cancel"),f"{name} can retry by itself")
need("throw ContinuumAccountError.message(\"Continuum does not revoke certificates this way.\")" in handler,"SideStore's own revoke prompt can be answered")
need("skipResign: true" in account and "skipDeviceRegistration: true" in account,"the sign-in re-signs SideStore or registers the device again")
need("UIViewController" not in account and "present(" not in account,"the background sign-in presents a screen")
intent=re.search(r"struct (\w+): AppIntent, ProgressReportingIntent",account).group(1)
bridge=(lc/"SideStoreSupport/ContinuumAccountBridge.swift").read_text()
need(f'"9SideStore{len(intent)}{intent}V"' in bridge and f'identifier: "{intent}"' in bridge,"the host asks for a sign-in that doesn't exist")

# LiveContainer: one certificate, read where the sign-in saves it; nothing here writes it.
shared=(lc/"LiveContainer/LCSharedUtils.m").read_text()
store=between(shared,"// BEGIN CONTINUUM NATIVE ACCOUNT","// END CONTINUUM NATIVE ACCOUNT")
need(not re.search(r"SecItem(Add|Update|Delete)",store) and "setObject" not in store and "set:" not in store,"the shared certificate is written or copied")
need('@"signingCertificate"' in store and '@"signingCertificatePassword"' in store and '@"com.kdt.livecontainer"' in store,
     "the shared certificate isn't read from the sign-in's keychain item")
need(shared.count("+ (NSString *)certificatePassword {")==1 and shared.count("+ (NSData *)certificateData {")==1,"a second certificate reader")
utils=(lc/"LiveContainerSwiftUI/Utilities/LCUtils.m").read_text()
need(re.search(r"\+ \(NSData \*\)certificateData \{\s*//[^\n]*\n\s*return LCSharedUtils\.certificateData;\s*\}",utils),"the signer reads another certificate")
boot=(lc/"LiveContainer/LCBootstrap.m").read_text()
need("Import Certificate" not in boot and boot.count("Settings › Apple Account and sign in")==2,"apps still send people to import a certificate")
need(boot.index("[LCSharedUtils certificatePassword];")<boot.index("SecItemGuestHooksInit();"),"a guest reads the certificate after its keychain is redirected")

# LiveContainer: the screen. A revocation answer only through the rule; the bridge answers nothing without a sign-in.
screen=(lc/"LiveContainerSwiftUI/Continuum/ContinuumAccount.swift").read_text()
need(screen.count('"action": "revoke"')==1 and screen.count("ContinuumCertificateAnswer.revoke(chosen, signer: signer)")==2,
     "a revocation can be sent without the rule")
need(screen.count('typed != "REVOKE"')==1,"a revocation isn't typed to confirm")
need("LCUtils.validateJITLessSetup" in screen and screen.count(".verified")==2 and "success ? .verified :" in screen,
     "ready without a test signature")
need("URLSession" not in screen and "LCCertificate" not in screen and "signingCertificate" not in screen,
     "the screen reaches the network or the certificate itself")
need("func ask(_ question: Data, reply: @escaping (Data?) -> Void) {\n        guard let asker = lock.withLock({ self.asker }) else {\n            reply(nil)" in bridge,
     "a question is answered with no sign-in open")
# The private server is saved on the engine side, whole or not at all, on this iPhone only.
saved=(lc/"LiveContainerSwiftUI/Utilities/ContinuumPrivateServerStore.swift").read_text()
need(saved.count("SecItemAdd(")==3 and saved.count("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly")==1 and "Synchronizable" not in saved,
     "the private server is saved another way")
need(saved.index("remove()")<saved.index("SecItemAdd(") and "guard identity() != nil else {\n            remove()" in saved,
     "a half-saved private server can stay")
need("ContinuumPrivateServerStore.save(try ContinuumServerFile.read(" in screen,"the private server is saved without its checks")
settings=(lc/"LiveContainerSwiftUI/Continuum/ContinuumSettings.swift").read_text()
need(settings.count("ContinuumAccountView()")==1,"Settings doesn't open the Apple Account screen")
print("Native account wiring present: private server only, one certificate, owner's choice, never Continuum's own.",flush=True)

if not shutil.which("swiftc"):p.error("Swift compiler unavailable")
if not shutil.which("openssl"):p.error("openssl unavailable")
here=pathlib.Path(__file__).resolve().parent
host_rules=between(screen,"// BEGIN CONTINUUM ACCOUNT RULES (Foundation and Security only)","// END CONTINUUM ACCOUNT RULES")
need("SwiftUI" not in host_rules and "UIKit" not in host_rules,"the host rules aren't Foundation only")
store_rules=between(account,"// BEGIN CONTINUUM CERTIFICATE RULES (Foundation only)","// END CONTINUUM CERTIFICATE RULES")
need("SideSign" not in store_rules and "ALT" not in store_rules,"the certificate rules aren't Foundation only")

def openssl(*args,cwd):
    subprocess.run(["openssl",*args],cwd=cwd,check=True,capture_output=True)

with tempfile.TemporaryDirectory() as t:
    t=pathlib.Path(t); f=t/"fixtures"; f.mkdir()
    # Made here, used once, removed with the folder: nothing real.
    openssl("ecparam","-name","prime256v1","-genkey","-noout","-out","ca.key",cwd=f)
    openssl("req","-x509","-new","-key","ca.key","-subj","/CN=Fixture CA","-days","2","-out","ca.pem",cwd=f)
    for name in ("device","other"):
        openssl("ecparam","-name","prime256v1","-genkey","-noout","-out",f"{name}.key",cwd=f)
    openssl("req","-new","-key","device.key","-subj","/CN=Fixture device","-out","device.csr",cwd=f)
    openssl("x509","-req","-in","device.csr","-CA","ca.pem","-CAkey","ca.key","-CAcreateserial","-days","2","-out","device.pem",cwd=f)
    openssl("pkcs8","-topk8","-nocrypt","-in","device.key","-out","device-pkcs8.key",cwd=f)
    ca=(f/"ca.pem").read_text()
    base={"schema":1,"origin":"https://192.168.50.10:8443","ca_sha256":hashlib.sha256(ca.encode()).hexdigest(),"ca":ca,
          "device":(f/"device.pem").read_text(),"device_key":(f/"device.key").read_text()}
    for name,change in {"good":{},"pkcs8":{"device_key":(f/"device-pkcs8.key").read_text()},"other-key":{"device_key":(f/"other.key").read_text()},
                        "http":{"origin":"http://192.168.50.10:8443"},"path":{"origin":"https://192.168.50.10:8443/v3"},
                        "pin":{"ca_sha256":"0"*64},"schema":{"schema":2}}.items():
        (f/f"{name}.json").write_text(json.dumps({**base,**change}))
    (t/"HostRules.swift").write_text("import Foundation\nimport Security\nimport CryptoKit\n"+host_rules)
    subprocess.run(["swiftc","-parse-as-library",str(t/"HostRules.swift"),str(here/"phase6"/"ContinuumAccountRulesTests.swift"),"-o",str(t/"host-rules")],check=True)
    subprocess.run([str(t/"host-rules"),str(f)],check=True)
    (t/"StoreRules.swift").write_text("import Foundation\n"+store_rules)
    subprocess.run(["swiftc","-parse-as-library",str(t/"StoreRules.swift"),str(here/"phase6"/"ContinuumCertificateRulesTests.swift"),"-o",str(t/"store-rules")],check=True)
    subprocess.run([str(t/"store-rules")],check=True)
