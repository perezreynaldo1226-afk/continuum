"""Check the native account's wiring in the patched engines, then run its rules on the patched source.

Signing in from Continuum (part 1 of the native app, #98): anisette only from the owner's private server, reached
only at its own origin and never through a redirect; a new server setup switched to only once it checks out; one
shared certificate, handed over as one item and switched to only after a test signature; nothing created or revoked
without the owner's choice for that one sign-in; never a certificate in use; and no second try by itself."""
import argparse,base64,hashlib,json,pathlib,re,shutil,socket,ssl,subprocess,tempfile,threading
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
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
def body(text,head):
    need(text.count(head)==1,f"{head.strip()} isn't there once")
    return text.split(head,1)[1].split("\n    }\n",1)[0]
def in_order(text,*parts,what):
    """Each part appears after the one before it."""
    at=0
    for x in parts:
        at=text.find(x,at)
        need(at>=0,what)
        at+=len(x)

# SideStore: anisette only from the private server, whatever an older setting says; the old paths are gone.
provider=(ss/"SideStore/Core/Anisette/AnisetteProvider.swift").read_text()
fetch=provider.split("static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {",1)[1].split("\n    }\n",1)[0]
need([l.strip() for l in fetch.splitlines() if l.strip() and not l.strip().startswith("//")]==["return try await ContinuumAnisette.fetch()"],
     "anisette can come from somewhere other than the private server")
need(not re.search(r"upstreamFetch|fetchRemote|OnDeviceAnisette|AnisetteServersManager|menuAnisetteURL",provider),
     "the old anisette paths are still in the provider")
account=(ss/"SideStore/Continuum/ContinuumAccount.swift").read_text()
need("URLSession.shared" not in account and "OnDeviceAnisette" not in account and "fetchAnisetteDataWithFailover" not in account,
     "the private-server path can use another session or source")
pinned=between(account,"// BEGIN CONTINUUM PINNED SESSION (Foundation and Security only)","// END CONTINUUM PINNED SESSION")
need(account.count("URLSession(")==1 and pinned.count("URLSession(")==1,"a session is made outside the pinned one")
need(account.count("ContinuumPinnedSession.make(")==1 and "ContinuumPinnedSession.make(authority: authority, identity: try identity(), origin: origin)" in account,
     "the private server's session isn't the pinned one, with this iPhone's identity")
redirect=body(pinned,"newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {")
need([l.strip() for l in redirect.splitlines() if l.strip()]==["completionHandler(nil)"],"a redirect can be followed")
for call in ("SecTrustSetPolicies(","SecTrustSetAnchorCertificates(","SecTrustSetAnchorCertificatesOnly("):
    need(pinned.count(call)==1 and re.search(re.escape(call)+r"[^\n]*\) == errSecSuccess",pinned),f"{call} isn't checked")
need("SecTrustSetAnchorCertificatesOnly(trust, true)" in pinned and "SecPolicyCreateSSL(true, host as CFString)" in pinned,
     "the private server isn't pinned to its own authority and name")
private_provider=account.split("struct ContinuumPrivateAnisetteProvider",1)[1].split("enum ContinuumAnisette",1)[0]
need(len(re.findall(r"URLRequest\(url:",private_provider))==1 and "URLRequest(url: try endpoint(\"/v3/get_headers\"))" in private_provider
     and "webSocketTask(with: try endpoint(\"/v3/provisioning_session\", socket: true))" in private_provider,
     "the provider reaches something other than the fixed /v3/ endpoints")
need("try? ContinuumPinnedSession.endpoint(path, origin: origin, socket: socket)" in private_provider,"the provider builds its own URLs")
anisette=account.split("enum ContinuumAnisette {",1)[1]
in_order(anisette,'let through = server.origin.absoluteString + " " + server.authoritySHA256',"!= through {","anisetteAdiBlob = nil",
         "anisetteIdentifier = nil","client.getAnisetteData(","UserDefaults.standard.set(through, forKey: provisionedWith)",
         what="the anisette identity isn't tied to the server it was provisioned through")
delegate=(ss/"AltStore/AppDelegate.swift").read_text()
need("performDailySyncIfNeeded" not in delegate,"SideStore still fetches the public server list at launch")
defaults=(ss/"AltStore/Core/Extensions/UserDefaults+AltStore.swift").read_text()
need("isDebugModeEnabled = true" not in defaults and defaults.count("UserDefaults.standard.isDebugModeEnabled = false")==1,
     "SideStore's developer options are forced on")
verify=(ss/"SideStore/Core/Operations/PipelineOperations/VerifyAppOperation.swift").read_text()
need("permissionCheckingDisabled" not in verify and "try await self.verifyPermissions(of: appBundle, match: appVersion)" in verify,
     "a source's declared permissions can go unchecked")

# SideStore: the certificate. Every revocation, from any flow, needs the one consent Continuum's path grants.
sources={f:f.read_text() for f in (ss/"SideStore").rglob("*.swift")}|{f:f.read_text() for f in (ss/"AltStore").rglob("*.swift")}
need(sum(t.count("ALTAppleAPI.shared.revokeCertificate(") for t in sources.values())==1,"a revocation can bypass DeveloperPortalProxy")
need(sum(t.count("ContinuumRevocationConsent.shared.grant(") for t in sources.values())==1,"consent is granted in more than one place")
portal=(ss/"SideStore/Core/Auth/DeveloperPortalProxy.swift").read_text()
revoke=body(portal,"public func revokeCertificate(_ certificate: ALTX509Certificate, team: ALTTeam? = nil) async throws -> Bool {")
in_order(revoke,"let team = try await self.getTeam(team)","guard ContinuumRevocationConsent.shared.take(team: team.identifier, serial: certificate.serialNumber) else {",
         "throw ContinuumCertificateRefusal.noConsent","ALTAppleAPI.shared.revokeCertificate(",what="a revocation doesn't need the owner's consent first")
flow=(ss/"SideStore/Core/Auth/Flows/CertificateProvisioningFlow.swift").read_text()
mine=between(flow,"    // BEGIN CONTINUUM NATIVE ACCOUNT\n    // Nothing is made","    // END CONTINUUM NATIVE ACCOUNT\n\n    private func requestCertificate")
need(mine.count("revokeCertificate(")==1 and mine.count("requestCertificate(")==1 and not re.search(r"\bfor \w+ in\b|\bwhile\b|\brepeat\b",mine),
     "the Continuum path revokes or requests more than once")
in_order(mine,"case .revoke","fetchCertificates(team: team)","policy.identifiedSerials(current)","ContinuumCertificateRules.mayRevoke(",
         "protected: policy.protectedSerials, identified: identified","ContinuumRevocationConsent.shared.grant(team: team.identifier, serial: serial)",
         "defer { ContinuumRevocationConsent.shared.clear() }","revokeCertificate(","was revoked, but requesting a new one failed",
         what="a revocation isn't checked again on a fresh list, granted once, and its follow-up reported on its own")
need("            do {\n                return try await self.continuumRequest(for: team)\n            } catch {\n                throw ContinuumAccountError.message(\"The certificate ending" in mine,
     "a failed request after a revocation isn't reported as such")
need(flow.index("if let policy = self.handler as? ContinuumCertificatePolicy {\n            return try await self.continuumCertificate")<flow.index("if portalCertificates.isEmpty {"),
     "the upstream request or revoke path comes before Continuum's")
need("if let policy = self.handler as? ContinuumCertificatePolicy { try policy.checkTeam(team) }" in flow,"another team's certificate can be used")
need(sum(t.count("ContinuumCertificateRules.recordRequested(") for t in sources.values())==1,"a certificate is recorded as Continuum's own elsewhere")
request=body(flow,"private func continuumRequest(for team: ALTTeam) async throws -> ALTCertificate {")
in_order(request,"let certificate = try await self.requestCertificate(for: team)","if !certificate.privateKey.isEmpty, listed.count == 1,",
         "ContinuumCertificateRules.madeHere(machineName: listed[0].machineName","ContinuumCertificateRules.recordRequested(serial, team: team.identifier)",
         "return certificate",what="a certificate is recorded as Continuum's own before Apple lists it with its name and its key is here")
need(mine.count("self.continuumRequest(for: team)")==2 and "self.requestCertificate(for: team)" not in mine.replace(request,""),
     "Continuum's path requests a certificate without recording it")
identify=body(account,"func identifiedSerials(_ certificates: [ALTX509Certificate]) async -> Set<String> {")
need("ContinuumCertificateRules.requested(team: hostTeam)" in identify and "ContinuumCertificateRules.identified(serial: $0.serialNumber, machineName: $0.machineName" in identify,
     "a certificate is identified by something other than Continuum's own record and name")
handler=account.split("final class ContinuumSignInHandler",1)[1].split("// MARK: - Private anisette server",1)[0]
for name in ("resolveProvisioningError","resolveDeviceRegistrationErrors"):
    need(body(handler,f"func {name}(").rstrip().endswith("return .cancel"),f"{name} can retry by itself")
need("throw ContinuumAccountError.message(\"Continuum does not revoke certificates this way.\")" in handler,"SideStore's own revoke prompt can be answered")
choose=body(handler,"func chooseCertificate(_ certificates: [ALTX509Certificate]) async throws -> ContinuumCertificateChoice {")
need("let identified = await identifiedSerials(certificates)" in choose and "protected: protectedSerials, identified: identified)" in choose and "return try ContinuumCertificateRules.choice(answer, question: question, team: hostTeam, offered: offered)" in choose
     and '"question": question, "team": hostTeam' in choose,"a certificate answer isn't bound to this question, team and offer")
run=account.split("enum ContinuumSignIn {",1)[1].split("enum ContinuumAccountError",1)[0]
in_order(run,'case "signIn":','begin["protected"]',"InstalledApp.fetchRequest()","\\.certificateSerialNumber","loadActiveCertificate()",
         "protected: protected)","defer { ContinuumRevocationConsent.shared.clear() }","operation.execute()",
         "guard result.team.identifier == team","ContinuumSigningHandoff.stage(",'asker.ask("done", ["serial": serial])',
         what="the sign-in doesn't protect certificates in use, or hands over before checking its team")
for mode in ("checkServer","testConnection"):
    part=run.split(f'case "{mode}":',1)[1].split("case ",1)[0]
    need("SignInOperation" not in part and "DeveloperPortalProxy" not in part and "return" in part,f"{mode} can reach Apple")
handoff=account.split("enum ContinuumSigningHandoff {",1)[1].split("\n}\n",1)[0]
need('kSecAttrAccount as String: "staged"' in handoff and '"active"' not in handoff and "SecItemUpdate" not in handoff
     and "kSecAttrAccessGroup as String: ContinuumSigningPair.group(team: pair.team)" in handoff,
     "SideStore can write the certificate in use, or outside its group")
need("skipResign: true" in account and "skipDeviceRegistration: true" in account,"the sign-in re-signs SideStore or registers the device again")
need("UIViewController" not in account and "present(" not in account,"the background sign-in presents a screen")
intent=re.search(r"struct (\w+): AppIntent, ProgressReportingIntent",account).group(1)
bridge=(lc/"SideStoreSupport/ContinuumAccountBridge.swift").read_text()
need(f'"9SideStore{len(intent)}{intent}V"' in bridge and f'identifier: "{intent}"' in bridge,"the host asks for a sign-in that doesn't exist")
need("func ask(_ question: Data, reply: @escaping (Data?) -> Void) {\n        guard let asker = lock.withLock({ self.asker }) else {\n            reply(nil)" in bridge,
     "a question is answered with no sign-in open")

# LiveContainer: one certificate, read as one item in one group for this team; nothing there writes it.
shared=(lc/"LiveContainer/LCSharedUtils.m").read_text()
store=between(shared,"// BEGIN CONTINUUM NATIVE ACCOUNT","// END CONTINUUM NATIVE ACCOUNT")
need(not re.search(r"SecItem(Add|Update|Delete)",store) and "setObject" not in store and "set:" not in store,"the shared certificate is written or copied")
need(store.count("SecItemCopyMatching(")==1 and '@"com.continuum.signing"' in store and 'continuumSigningItem(@"active")' in store
     and '[team stringByAppendingString:@".com.kdt.livecontainer.shared"]' in store and "kSecMatchLimitOne" in store
     and "Synchronizable" not in store and "signingCertificate" not in store and "![json[@\"team\"] isEqual:team]" in store,
     "the certificate in use isn't read as one item, in one group, for this team")
need(shared.count("+ (NSString *)certificatePassword {")==1 and shared.count("+ (NSData *)certificateData {")==1,"a second certificate reader")
utils=(lc/"LiveContainerSwiftUI/Utilities/LCUtils.m").read_text()
need(re.search(r"\+ \(NSData \*\)certificateData \{\s*//[^\n]*\n\s*return LCSharedUtils\.certificateData;\s*\}",utils),"the signer reads another certificate")
boot=(lc/"LiveContainer/LCBootstrap.m").read_text()
need("Import Certificate" not in boot and boot.count("Settings › Apple Account and sign in")==2,"apps still send people to import a certificate")
need(boot.index("[LCSharedUtils certificatePassword];")<boot.index("SecItemGuestHooksInit();"),"a guest reads the certificate after its keychain is redirected")
signing=(lc/"LiveContainerSwiftUI/Utilities/ContinuumSigningStore.swift").read_text()
switch=signing.split("static func switchTo(",1)[1].split("\n    }\n",1)[0]
in_order(switch,'SecItemUpdate(base("active"','SecItemAdd(add','guard status == errSecSuccess','discardStaged(team: team)',
         what="switching certificates isn't one item's update, with the staged one removed only after")
# The certificate's group: the same one everywhere, and one both Continuum and its background process are signed for.
need('kSecAttrAccessGroup as String: team + ".com.kdt.livecontainer.shared"' in signing
     and 'static func group(team: String) -> String { team + ".com.kdt.livecontainer.shared" }' in account,
     "Continuum and SideStore don't use the same keychain group for the certificate")
for entitlements in ("entitlements.xml","LiveProcess/LiveProcess.entitlements"):
    need("<string>$(AppIdentifierPrefix)com.kdt.livecontainer.shared</string>" in (lc/entitlements).read_text()
         or re.search(r"<string>[A-Z0-9]{10}\.com\.kdt\.livecontainer\.shared</string>",(lc/entitlements).read_text()),
         f"{entitlements} isn't signed for the certificate's keychain group")
need(signing.count("SecItemDelete(")==1 and 'SecItemDelete(base("staged", team: team)' in signing and "kSecAttrSynchronizable as String: false" in signing,
     "the certificate in use can be removed, or synchronized")

# LiveContainer: the screen. Everything it changes goes through the checked paths, in order.
screen=(lc/"LiveContainerSwiftUI/Continuum/ContinuumAccount.swift").read_text()
need(screen.count('"action": "revoke"')==1 and screen.count("ContinuumCertificateAnswer.revoke(")==1 and "if let answer = answer(chosen) { question.reply(answer) }" in screen
     and ".disabled(answer(chosen) == nil)" in screen and screen.count("question.reply(answer)")==1,
     "a revocation can be sent without the rule")
need(not re.search(r"SecItem|URLSession|LCCertificate|signingCertificate",screen),"the screen reaches the keychain, the network or a certificate itself")
ended=screen.split("private func signInEnded(_ error: NSError?) {",1)[1].split("\n    }\n\n",1)[0]
in_order(ended,"if let error {","ContinuumSigningStore.discardStaged(team: team)","status.signInFailed(","return","ContinuumSigningStore.read(\"staged\"",
         "ContinuumSigningPair.decode(","status.handedOver(","LCSharedUtils.continuumTryCertificate(","LCUtils.validateJITLessSetup","if success {",
         "ContinuumSigningStore.switchTo(staged, team: team)","} else {","ContinuumSigningStore.discardStaged(team: team)","self.refreshCertificate()",
         "self.status.trialEnded(passed: switched",what="a certificate is used before its own test signature passes, or after a failed sign-in")
need(ended.count("validateJITLessSetup")==1 and screen.count("LCUtils.validateJITLessSetup")==2,"a test signature runs where it shouldn't")
start=screen.split("    func signIn() {",1)[1].split("\n    }\n",1)[0]
need("guard !busy, status.start() else { return }" in start,"two sign-ins or checks can run at once")
need("guard !engineBusy, status.beginCheck() else { return }" in screen,"a check can run during a sign-in or another check")
imp=screen.split("func importServer(_ result: Result<URL, Error>) {",1)[1].split("\n    }\n\n",1)[0]
in_order(imp,"ContinuumPrivateServerStore.stage(try ContinuumServerFile.read(","run(.checkServer(staged.generation))","if let error {",
         "return","try ContinuumPrivateServerStore.commit(staged)",
         what="a private server setup is switched to before both sides have read it")
need('.confirmationDialog("Replace the private server?"' in screen and "if model.server == nil { importing = true } else { confirmingReplace = true }" in screen,
     "the private server can be replaced without asking")
saved=(lc/"LiveContainerSwiftUI/Utilities/ContinuumPrivateServerStore.swift").read_text()
store_section=between(saved,"// BEGIN CONTINUUM PRIVATE SERVER STORE (Foundation and Security only)","// END CONTINUUM PRIVATE SERVER STORE")
need(not re.search(r"\bSecItem\w+\(",saved.split("// BEGIN CONTINUUM PRIVATE SERVER STORE",1)[0]+saved.split("// END CONTINUUM PRIVATE SERVER STORE",1)[1]),
     "the store reaches the keychain outside its tested section")
system=store_section.split("static let system = ContinuumKeychain(",1)[1].split("\n\n",1)[0]
need(len(re.findall(r"SecItem\w+\(",store_section))==len(re.findall(r"SecItem\w+\(",system))==4,
     "the store reaches the keychain other than through its one replaceable seam")
# In this release nothing saved is removed: the one delete is of the pointer this switch is confirmed to have written.
need(store_section.count("keychain.delete(")==1 and "if now == .found(setup.generation) { _ = keychain.delete(base(\"active\")) }" in store_section
     and not re.search(r"func (discard|removeAll|removeItems)\b",store_section) and "discard(" not in screen.split("func importServer",1)[1].split("\n    }\n\n",1)[0],
     "a private server setup can be removed")
stage=saved.split("static func stage(",1)[1].split("\n    }\n",1)[0]
need("commit" not in stage and '"active"' not in stage and "keychain.update" not in stage and "keychain.delete" not in stage,
     "staging touches the setup in use")
need(stage.count("keychain.add(")==3 and stage.count("guard status == errSecSuccess else { throw Failure.keychain(")==3
     and "delete" not in stage,"a failed write is not reported, or staging removes something")
in_order(stage,"throw Failure.keychain(\"record\"","guard setup(generation: generation) == .found(staged) else { throw Failure.readBack(\"record\") }",
         "SecIdentityCopyCertificate(identity, &certificate)","throw Failure.readBack(\"identity\")",what="a new setup isn't read back whole")
# Every save: on this iPhone only, after first unlock, never synchronized.
values=re.findall(r"kSecAttrAccessible as String\] = (\w+)|kSecAttrAccessible as String: (\w+)",saved)
need("Synchronizable" not in saved and saved.count("keychain.add(")==len(values)==4
     and all(v in ("accessible","kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly") for pair in values for v in pair if v)
     and "let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly" in saved,
     "the private server is saved another way")
# Keychain group 0 (TEAM.com.kdt.livecontainer.shared) is Continuum's own: no guest app is given it, and a guest with
# no group, group 0 or one out of range gets no keychain at all. No call is repeated outside the guest's group.
shared_model=(lc/"LiveContainerSwiftUI/Utilities/Shared.swift").read_text()
need("public static let guestKeychainGroups = 1..<keychainAccessGroupCount" in shared_model,"guest apps can be given keychain group 0")
assigning={f:f.read_text() for f in (lc/"LiveContainerSwiftUI").rglob("*.swift")}
for f,t in assigning.items():
    for m in re.finditer(r"makeLCContainerInfoPlist\(appIdentifier: [^)]*\)!?, keychainGroupId: ([^\n]+)\)",t):
        need(m.group(1) in ("Int.random(in: SharedModel.guestKeychainGroups)","freeKeyChainGroup","container.keychainGroupId","SharedModel.continuumLegacyKeychainGroup"),f"{f.name} gives a guest keychain group {m.group(1)}")
    need("0..<SharedModel.keychainAccessGroupCount" not in t,f"{f.name} chooses guest keychain groups from 0")
settings_view=assigning[lc/"LiveContainerSwiftUI/Views/AppList/AppSettings/LCAppSettingsView.swift"]
need(settings_view.count("for i in SharedModel.guestKeychainGroups {")==2,"a guest's free keychain group can be group 0")
# An old container that used group 0 keeps it, recorded, and is blocked; it is never moved to a new group without its data.
need("public static let continuumLegacyKeychainGroup = 0" in shared_model and "Int.random" not in
     (lc/"LiveContainerSwiftUI/Models/LCContainer.swift").read_text(),"an old group-0 container is silently moved to a new group")
boot=(lc/"LiveContainer/LCBootstrap.m").read_text()
in_order(boot,"guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];",
         "if(!isSideStore && ![LCSharedUtils continuumGuestKeychainGroupIsOwn:guestContainerInfo]) {","Nothing was changed.\";",
         "[LCSharedUtils setContainerUsingByLC:","SecItemGuestHooksInit();","dlopen(",what="a guest in group 0, or with no group, starts")
utils=(lc/"LiveContainer/LCSharedUtils.m").read_text()
own=utils.split("+ (BOOL)continuumGuestKeychainGroupIsOwn:(NSDictionary *)containerInfo {",1)[1].split("\n}\n",1)[0]
need("isKindOfClass:NSNumber.class" in own and "value >= 1 && value <= 127 && value == floor(value)" in own,"the launch check accepts group 0 or a missing group")
hooks=(lc/"LiveContainer/Tweaks/SecItem.m").read_text()
init=hooks.split("void SecItemGuestHooksInit(void)  {",1)[1]
need("if([LCSharedUtils continuumGuestKeychainGroupIsOwn:infoDict] && groupId.length) {" in init and 'accessGroup = @"continuum.no-keychain-group";' in init
     and '@"%@.com.kdt.livecontainer.shared", groupId' not in hooks,"a guest can be put in Continuum's keychain group")
need("errSecMissingEntitlement" in init and "return;" not in init.split("errSecMissingEntitlement",1)[1].split("litehook_rebind_symbol",1)[0],
     "a guest whose group isn't there goes unredirected")
calls=re.findall(r"orig_(SecItem\w+|SecKey\w+)\(([^;]*)\);",hooks.split("NSString* accessGroup = nil;",1)[1].split("void SecItemGuestHooksInit",1)[0])
need(len(calls)==7 and all("Copy" in args for _,args in calls),"a guest's keychain call is repeated outside its own group")
settings=(lc/"LiveContainerSwiftUI/Continuum/ContinuumSettings.swift").read_text()
need(settings.count("ContinuumAccountView()")==1,"Settings doesn't open the Apple Account screen")
print("Native account wiring present: private server only, switched to whole; one certificate, switched to after its test signature; one consent per revocation.",flush=True)

for tool in ("swiftc","openssl","clang"):
    if not shutil.which(tool):p.error(f"{tool} unavailable")
here=pathlib.Path(__file__).resolve().parent
host_rules=between(screen,"// BEGIN CONTINUUM ACCOUNT RULES (Foundation and Security only)","// END CONTINUUM ACCOUNT RULES")
need("SwiftUI" not in host_rules and "UIKit" not in host_rules and "SecItem" not in host_rules,"the host rules aren't Foundation and Security only")
store_rules=between(account,"// BEGIN CONTINUUM CERTIFICATE RULES (Foundation only)","// END CONTINUUM CERTIFICATE RULES")
need("SideSign" not in store_rules and "ALT" not in store_rules and "Sec" not in store_rules,"the certificate rules aren't Foundation only")

def openssl(*args,cwd):
    subprocess.run(["openssl",*args],cwd=cwd,check=True,capture_output=True)

class Counter:
    def __init__(self):self.n=0;self.lock=threading.Lock()
    def add(self):
        with self.lock:self.n+=1

def sink(counter):
    """A port that only counts connections: where a followed redirect would arrive."""
    s=socket.socket();s.bind(("127.0.0.1",0));s.listen(8)
    def loop():
        while True:
            try:c,_=s.accept()
            except OSError:return
            counter.add();c.close()
    threading.Thread(target=loop,daemon=True).start()
    return s

def tls_server(cert,key,routes,counter=None):
    class Handler(BaseHTTPRequestHandler):
        protocol_version="HTTP/1.1"
        def log_message(self,*_):pass
        def answer(self):
            if counter:counter.add()
            status,headers,data=routes(self.command,self.path)
            length=int(self.headers.get("Content-Length") or 0)
            if length:self.rfile.read(length)
            self.send_response(status)
            for k,v in headers.items():self.send_header(k,v)
            self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
        do_GET=do_POST=answer
    class Server(ThreadingHTTPServer):
        daemon_threads=True
        def handle_error(self,*_):pass
    server=Server(("127.0.0.1",0),Handler)
    context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.load_cert_chain(cert,key)
    server.socket=context.wrap_socket(server.socket,server_side=True)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    return server

with tempfile.TemporaryDirectory() as t:
    t=pathlib.Path(t); f=t/"fixtures"; f.mkdir()
    # Made here, used once, removed with the folder: nothing real.
    for ca in ("ca","ca2"):
        openssl("ecparam","-name","prime256v1","-genkey","-noout","-out",f"{ca}.key",cwd=f)
        (f/f"{ca}.ext").write_text("basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n")
        openssl("req","-new","-key",f"{ca}.key","-subj",f"/CN=Fixture {ca}","-out",f"{ca}.csr",cwd=f)
        openssl("x509","-req","-in",f"{ca}.csr","-signkey",f"{ca}.key","-sha256","-days","2","-extfile",f"{ca}.ext","-out",f"{ca}.pem",cwd=f)
    def leaf(name,subject,ca,ext):
        openssl("ecparam","-name","prime256v1","-genkey","-noout","-out",f"{name}.key",cwd=f)
        openssl("req","-new","-key",f"{name}.key","-subj",subject,"-out",f"{name}.csr",cwd=f)
        (f/f"{name}.ext").write_text(ext)
        openssl("x509","-req","-in",f"{name}.csr","-CA",f"{ca}.pem","-CAkey",f"{ca}.key","-CAcreateserial","-sha256","-days","2",
                "-extfile",f"{name}.ext","-out",f"{name}.pem",cwd=f)
    server_ext="basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName={}\n"
    leaf("device","/CN=Fixture device","ca","basicConstraints=critical,CA:FALSE\nextendedKeyUsage=clientAuth\n")
    leaf("good","/CN=127.0.0.1","ca",server_ext.format("IP:127.0.0.1"))
    leaf("wrong-name","/CN=other.example","ca",server_ext.format("DNS:other.example"))
    leaf("other-authority","/CN=127.0.0.1","ca2",server_ext.format("IP:127.0.0.1"))
    openssl("ecparam","-name","prime256v1","-genkey","-noout","-out","other.key",cwd=f)
    openssl("pkcs8","-topk8","-nocrypt","-in","device.key","-out","device-pkcs8.key",cwd=f)
    ca=(f/"ca.pem").read_text()
    base={"schema":1,"origin":"https://192.168.50.10:8443","ca_sha256":hashlib.sha256(ca.encode()).hexdigest(),"ca":ca,
          "device":(f/"device.pem").read_text(),"device_key":(f/"device.key").read_text()}
    for name,change in {"good":{},"pkcs8":{"device_key":(f/"device-pkcs8.key").read_text()},"other-key":{"device_key":(f/"other.key").read_text()},
                        "http":{"origin":"http://192.168.50.10:8443"},"path":{"origin":"https://192.168.50.10:8443/v3"},
                        "pin":{"ca_sha256":"0"*64},"schema":{"schema":2}}.items():
        (f/f"{name}.json").write_text(json.dumps({**base,**change}))

    # A signing certificate as a sign-in would hand it over: a PKCS #12 with its key, its password the serial.
    serial="0012ABCDEF99"
    openssl("req","-x509","-new","-key","device.key","-subj","/CN=Fixture signing","-days","2","-set_serial","0x"+serial,"-out","signing.pem",cwd=f)
    openssl("pkcs12","-export","-inkey","device.key","-in","signing.pem","-passout","pass:"+serial,"-out","signing.p12",cwd=f)
    openssl("pkcs12","-export","-nokeys","-in","signing.pem","-passout","pass:"+serial,"-out","no-key.p12",cwd=f)
    (f/"serial.txt").write_text(serial)

    (t/"StoreRules.swift").write_text("import Foundation\n"+store_rules)
    subprocess.run(["swiftc","-parse-as-library",str(t/"StoreRules.swift"),str(here/"phase6"/"ContinuumCertificateRulesTests.swift"),"-o",str(t/"store-rules")],check=True)
    subprocess.run([str(t/"store-rules"),str(f/"signing.p12"),serial,serial,str(f/"staged.json")],check=True)
    staged=json.loads((f/"staged.json").read_text())
    p12=base64.b64decode(staged["p12"])
    for name,change in {"wrong-password":{"password":"not-it"},"wrong-serial":{"serial":"1"},
                        "no-key":{"p12":base64.b64encode((f/"no-key.p12").read_bytes()).decode()},
                        "truncated":{"p12":base64.b64encode(p12[:len(p12)//2]).decode()}}.items():
        (f/f"{name}.json").write_text(json.dumps({**staged,**change}))
    (t/"HostRules.swift").write_text("import Foundation\nimport Security\nimport CryptoKit\n"+host_rules)
    subprocess.run(["swiftc","-parse-as-library",str(t/"HostRules.swift"),str(here/"phase6"/"ContinuumAccountRulesTests.swift"),"-o",str(t/"host-rules")],check=True)
    subprocess.run([str(t/"host-rules"),str(f)],check=True)

    # Which keychain group lets a guest open: the launch rule itself, as patched, on every kind of recorded value.
    (t/"GroupRule.m").write_text("""#import <Foundation/Foundation.h>
#include <math.h>
@interface LCSharedUtils : NSObject @end
@implementation LCSharedUtils
+ (BOOL)continuumGuestKeychainGroupIsOwn:(NSDictionary *)containerInfo {"""+own+"""
}
@end
int main(void) {
    @autoreleasepool {
        for (int g = 1; g <= 127; g++) if (![LCSharedUtils continuumGuestKeychainGroupIsOwn:@{@"keychainGroupId": @(g)}]) return 1;
        NSArray *refused = @[@{@"keychainGroupId": @0}, @{}, @{@"keychainGroupId": @128}, @{@"keychainGroupId": @-1},
                             @{@"keychainGroupId": @1.5}, @{@"keychainGroupId": @"5"}, @{@"keychainGroupId": NSNull.null},
                             @{@"keychainGroupId": @(NAN)}, @{@"keychainGroupId": @(1e300)}, @{@"keychainGroupId": @YES},
                             @{@"keychainGroupId": (__bridge id)kCFBooleanTrue}, @{@"keychainGroupId": @NO}];
        for (NSDictionary *info in refused) if ([LCSharedUtils continuumGuestKeychainGroupIsOwn:info]) { NSLog(@"accepted %@", info); return 1; }
        if ([LCSharedUtils continuumGuestKeychainGroupIsOwn:nil] || [LCSharedUtils continuumGuestKeychainGroupIsOwn:(id)@"x"]) return 1;
    }
    puts("Keychain group rule: 1 to 127 open; 0, missing, out of range, fractional, a boolean, or not a number don't.");
    return 0;
}
""")
    subprocess.run(["clang","-fobjc-arc","-framework","Foundation",str(t/"GroupRule.m"),"-o",str(t/"group-rule")],check=True)
    subprocess.run([str(t/"group-rule")],check=True)

    # The guest keychain hooks as patched, with the system calls replaced by recorders.
    (t/"Routing.inc").write_text(between(hooks,"// BEGIN CONTINUUM GUEST KEYCHAIN ROUTING","// END CONTINUUM GUEST KEYCHAIN ROUTING"))
    subprocess.run(["clang","-fobjc-arc","-I",str(t),"-framework","Foundation","-framework","Security",
                    str(here/"phase6"/"ContinuumGuestKeychainRoutingTests.m"),"-o",str(t/"routing")],check=True)
    subprocess.run([str(t/"routing")],check=True)

    # The private server store as patched, against a keychain in memory where any call can fail.
    (t/"Store.swift").write_text("import Foundation\nimport Security\nimport CryptoKit\n"+host_rules+"\n"+store_section)
    subprocess.run(["swiftc","-parse-as-library",str(t/"Store.swift"),str(here/"phase6"/"ContinuumPrivateServerStoreTests.swift"),"-o",str(t/"store")],check=True)
    subprocess.run([str(t/"store")],check=True)

    # The pinned session, against local servers. Where the redirects point only counts connections.
    reached_http,reached_tls,direct_requests=Counter(),Counter(),Counter()
    sink_http,sink_tls=sink(reached_http),sink(reached_tls)
    hp,tp=sink_http.getsockname()[1],sink_tls.getsockname()[1]
    def routes(method,path):
        if method=="GET" and path=="/v3/client_info":return 200,{"Content-Type":"application/json"},b'{"client_info":"fixture"}'
        if method=="POST" and path=="/v3/get_headers":return 302,{"Location":f"http://127.0.0.1:{hp}/steal"},b""
        if path=="/v3/to-other-port":return 302,{"Location":f"https://127.0.0.1:{tp}/v3/client_info"},b""
        if path=="/v3/to-same-server":return 302,{"Location":"/v3/client_info"},b""
        if path=="/v3/provisioning_session":return 302,{"Location":f"wss://127.0.0.1:{tp}/v3/provisioning_session"},b""
        return 404,{},b""
    servers=[tls_server(str(f/"good.pem"),str(f/"good.key"),routes),
             tls_server(str(f/"wrong-name.pem"),str(f/"wrong-name.key"),routes),
             tls_server(str(f/"other-authority.pem"),str(f/"other-authority.key"),routes),
             tls_server(str(f/"good.pem"),str(f/"good.key"),routes,direct_requests)]
    closed=socket.socket();closed.bind(("127.0.0.1",0));closed_port=closed.getsockname()[1];closed.close()
    (t/"Pinned.swift").write_text("import Foundation\nimport Security\n"+pinned)
    subprocess.run(["swiftc","-parse-as-library",str(t/"Pinned.swift"),str(here/"phase6"/"ContinuumPinnedSessionTests.swift"),"-o",str(t/"pinned")],check=True)
    subprocess.run([str(t/"pinned"),str(f/"ca.pem"),*[str(s.server_address[1]) for s in servers],str(closed_port)],check=True,timeout=300)
    for s in servers:s.shutdown()
    sink_http.close();sink_tls.close()
    need(reached_http.n==0 and reached_tls.n==0,f"a redirect target was reached ({reached_http.n} http, {reached_tls.n} https)")
    need(direct_requests.n==0,f"another origin got {direct_requests.n} request(s) through the private server's session")
    print("Redirect targets never reached; another origin got no request.")
