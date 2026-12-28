"""Signs the verified package with BariStore, and reads the result back."""

import pkgutil

from baristore import der
from baristore.sign import bundle, codesign, p12

from . import Stop, apple, phone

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


def inspect(path, release):
    """The archive against the signed list of its parts: every one, and no other."""
    ipa = bundle.Ipa(path)
    main, bundles, parts = apps_of(ipa)
    m = release.manifest
    if {p: b.id for p, b in parts.items()} != {b["path"]: b["identifier"] for b in release.bundles} or main.version != m["version"] or \
            main.info.get("CFBundleVersion") != m["build"] or main.info.get("MinimumOSVersion") != m["minimumOS"]:
        raise Stop("The download doesn't contain what the release says. Nothing was installed.")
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


def check_signed(path, release, target, certificate, marker, now):
    """The finished package, read again from the file."""
    ipa = bundle.Ipa(path)
    main, bundles, parts = apps_of(ipa)
    wanted = {b["path"]: target["bundles"][b["role"]] for b in release.bundles}
    good = {p: b.id for p, b in parts.items()} == wanted and main.info.get(phone.MARKER) == marker
    with bundle.archive(path) as reader:
        for p, b in parts.items():
            entry = ipa.files.get(b.dir + "/embedded.mobileprovision")
            if entry is None:
                raise Stop("Signing failed. Nothing was installed.")
            allowed = apple.read_profile(entry.data)
            asked = ipa.signed_entitlements(b.dir + "/" + b.executable, reader)
            name = "%s.%s" % (target["team"], b.id)
            good = good and fits(allowed, target, b.id, certificate["fingerprint"], now) and \
                asked.get("application-identifier") == name and target["group"] in (asked.get(apple.GROUPS) or [])
    if not good:
        raise Stop("Signing failed. Nothing was installed.")


def fits(profile, target, identifier, fingerprint, now, udid=None):
    return (profile["team"] == target["team"] and profile["identifier"].lower() == identifier.lower() and fingerprint in profile["certificates"] and
            profile["until"] > now and target["group"] in profile["groups"] and
            (udid is None or udid.replace("-", "").lower() in [d.replace("-", "").lower() for d in profile["devices"]]))
