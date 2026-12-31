"""Signs the verified package with BariStore, and reads the result back."""

import pkgutil
import plistlib
import zipfile

from baristore import der
from baristore.sign import bundle, codesign, p12

from . import Stop, apple, phone, trust, verify

SIDESTORE = "com.SideStore.SideStore"
INTERMEDIATES = ("AppleWWDRCAG3.cer", "AppleWWDRCAG6.cer", "AppleWWDRCAG2.cer", "AppleWWDRCAG4.cer", "AppleWWDRCAG5.cer")
ROOTS = ("AppleRootCA.cer", "AppleRootCAG3.cer")


def chain(leaf):
    known = {n: pkgutil.get_data("baristore", "certs/" + n) for n in INTERMEDIATES + ROOTS}
    for name in INTERMEDIATES:
        between = der.cert_info(known[name])
        if between.subject == leaf.issuer:
            return [known[name]] + [known[r] for r in ROOTS if der.cert_info(known[r]).subject == between.issuer][:1]
    raise Stop("Apple signed your certificate in a way this version doesn't know. Get a newer version of Continuum Setup.")


def apps_of(ipa):
    bundles = ipa.bundles()
    main = ipa.main_app()
    return main, bundles, {b.dir[len(main.dir):].lstrip("/"): b for b in bundles if b.kind != bundle.FRAMEWORK}


def keychain(entitlements, team):
    """The keychain groups a program names, under this team. Continuum keeps its apps' sign-ins apart with them."""
    named = entitlements.get("keychain-access-groups")
    return {team + g[10:] for g in named if isinstance(g, str) and g[10:11] == "." and g[:10].isalnum()} if isinstance(named, list) else set()


def inspect(path, release):
    """The archive against the signed list of its parts: every one, and no other."""
    ipa = bundle.Ipa(path)
    main, bundles, parts = apps_of(ipa)
    m = release.manifest
    if {p: b.id for p, b in parts.items()} != {b["path"]: b["identifier"] for b in release.bundles} or main.version != m["version"] or \
            main.info.get("CFBundleVersion") != m["build"] or main.info.get("MinimumOSVersion") != m["minimumOS"]:
        raise Stop("The download doesn't contain what the release says. Nothing was installed.")
    with bundle.archive(path) as reader:
        for role in ("host", "liveProcess"):
            part = parts[next(b["path"] for b in release.bundles if b["role"] == role)]
            if not keychain(ipa.signed_entitlements(part.dir + "/" + part.executable, reader), ""):
                raise Stop("The download doesn't say what Continuum has to be allowed to do. Nothing was installed.")
    stores = [b for b in bundles if b.kind == bundle.FRAMEWORK and b.id == SIDESTORE]
    if len(stores) != 1:
        raise Stop("The download can't renew itself. Nothing was installed.")
    return ipa, main, parts, stores[0]


def sign(path, out, release, target, certificate, profiles, marker, status):
    """`profiles`: what apple.read_profile gives, by role."""
    ipa, main, parts, store = inspect(path, release)
    plans, edits = {}, {}
    for b in release.bundles:
        part, profile = parts[b["path"]], profiles[b["role"]]
        plans[part.dir] = bundle.Signing(target["bundles"][b["role"]], profile["data"], dict(profile["entitlements"]))
        edits[part.dir] = {"ALTAppGroups": [target["group"]]}
    edits[main.dir][phone.MARKER] = marker
    edits[store.dir] = {"ALTCertificateID": certificate["serial"]}
    # Continuum renews itself with this key. It is only ever in the copy on the user's own phone.
    secret = p12.pkcs12(certificate["der"], certificate["key"], certificate["machine"], "Continuum")
    leaf = der.cert_info(certificate["der"])
    who = codesign.Identity(certificate["der"], chain(leaf), certificate["key"], target["team"], der.name_value(leaf.subject, "2.5.4.3") or "")
    packing = bundle.sign(ipa, bundle.Plan(who, plans, edits, [(store.dir + "/ALTCertificate.p12", secret)]), out,
                          lambda done, total: status("Signing", done * 100 // max(total, 1)))
    ipa.write(packing)


def asked_by_role(path, release):
    """{role: what its program asks for}, in an unsigned package, its parts found where `release` says they are."""
    ipa, found = bundle.Ipa(path), {}
    main = ipa.main_app()
    with bundle.archive(path) as reader:
        for b in release.bundles:
            at = main.dir + ("/" + b["path"] if b["path"] else "")
            part = next((x for x in ipa.bundles() if x.dir == at), None)
            if part is None:
                raise Stop("A part of the installed version's package is missing (%s)." % b["role"])
            found[b["role"]] = ipa.signed_entitlements(part.dir + "/" + part.executable, reader) or {}
    return found


def signed_entitlements(path, source, release):
    """{role: the entitlements its program is signed with}, from the package at `path`."""
    _, _, parts, _ = inspect(source, release)
    ipa, found = bundle.Ipa(path), {}
    with bundle.archive(path) as reader:
        for b in release.bundles:
            part = parts[b["path"]]
            found[b["role"]] = ipa.signed_entitlements(part.dir + "/" + part.executable, reader) or {}
    return found


def check_signed(path, source, release, target, certificate, profiles, marker, now):
    """Reads the finished package from the file, and checks all of it (verify.py). (its size and SHA-256, {role: the cdhashes})"""
    before = trust.digest(path)
    old, main, parts, store = inspect(source, release)
    ipa = bundle.Ipa(path)
    roles = {parts[b["path"]].dir: b["role"] for b in release.bundles}
    names = {b.dir: target["bundles"][roles[b.dir]] if b.dir in roles else b.id for b in old.bundles()}
    changed = {d + "/" + f for d in roles for f in ("Info.plist", "embedded.mobileprovision")} | {
        store.dir + "/Info.plist", store.dir + "/ALTCertificate.p12"}
    found = verify.package(path, source, names, certificate, changed)
    with bundle.archive(source) as reader:
        for part, role in roles.items():
            allowed, asked = profiles[role], found[part][0].entitlements
            wanted = keychain(old.signed_entitlements(part + "/" + next(b.executable for b in parts.values() if b.dir == part), reader), target["team"])
            verify.need(ipa.files[part + "/embedded.mobileprovision"].data == allowed["data"], "another permission")
            verify.need(fits(allowed, target, names[part], certificate["fingerprint"], now) and verify.covers(allowed["entitlements"], asked) and
                        asked.get("application-identifier") == "%s.%s" % (target["team"], names[part]) and
                        target["group"] in asked[apple.GROUPS] and wanted <= set(asked.get("keychain-access-groups") or []), "missing permissions")
    for part in list(roles) + [store.dir]:
        was, now_is = (plistlib.loads(i.files[part + "/Info.plist"].data) for i in (old, ipa))
        own = {"ALTCertificateID": certificate["serial"]} if part == store.dir else {
            "CFBundleIdentifier": names[part], "ALTAppGroups": [target["group"]], **({phone.MARKER: marker} if part == main.dir else {})}
        tasks, old_id = was.get("BGTaskSchedulerPermittedIdentifiers"), was.get("CFBundleIdentifier")
        if part != store.dir and isinstance(tasks, list) and old_id != names[part]:
            # BariStore keeps the background tasks named by the old identifier, and adds them named by the new one: those alone.
            own["BGTaskSchedulerPermittedIdentifiers"] = tasks + [t.replace(old_id, names[part], 1) for t in tasks if isinstance(t, str) and old_id in t]
        verify.need(now_is == dict(was, **own), "a changed description")
    with zipfile.ZipFile(path) as z:
        verify.key_file(z.read(store.dir + "/ALTCertificate.p12"), certificate)
    verify.need(trust.digest(path) == before, "a changed file")
    return before, {role: [s.cdhash for s in found[part]] for part, role in roles.items()}


def fits(profile, target, identifier, fingerprint, now, udid=None):
    return (profile["team"] == target["team"] and profile["identifier"].lower() == identifier.lower() and fingerprint in profile["certificates"] and
            profile["until"] > now and target["group"] in profile["groups"] and
            (udid is None or apple.has(profile["devices"], udid)))
