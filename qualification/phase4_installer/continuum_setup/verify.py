"""Reads a signed package again from the file, and checks its signatures by itself: every page, seal and signer.
Nothing here uses the code that signed it."""

import hashlib
import plistlib
import unicodedata
import struct
import zipfile

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding
from cryptography.hazmat.primitives.serialization import Encoding, pkcs12

from baristore import der

from . import Stop

INFO, RESOURCES, ENTITLEMENTS = 1, 3, 5
SHA256, DIGEST, DATA = "2.16.840.1.101.3.4.2.1", "1.2.840.113549.1.9.4", "1.2.840.113549.1.7.1"
sha = lambda data: hashlib.sha256(data).digest()


class Bad(Stop):
    def __init__(self, what):
        super().__init__("Signing went wrong (%s). Nothing was installed." % what)


def need(condition, what):
    if not condition:
        raise Bad(what)


def slices(data):
    if data[:4] != b"\xca\xfe\xba\xbe":
        return [data]
    count = struct.unpack_from(">I", data, 4)[0]
    need(0 < count <= 16, "damaged program")
    listed = sorted((struct.unpack_from(">5I", data, 8 + i * 20) for i in range(count)), key=lambda s: s[2])
    need(len({s[:2] for s in listed}) == count, "the same kind of program twice")
    at, out = 8 + count * 20, []
    for kind, sub, start, size, _ in listed:
        # Nothing between them, or after the last.
        need(at <= start and start + size <= len(data) and not any(data[at:start]) and data[start + 4:start + 12] == struct.pack("<II", kind, sub),
             "damaged program")
        out.append(data[start:start + size])
        at = start + size
    need(at == len(data), "bytes after a program")
    return out


def is_program(head):
    return head[:4] in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")


def commands(program):
    """[(kind, bytes)] of a program's load commands, and where they end."""
    out, at = [], 32
    for _ in range(struct.unpack_from("<I", program, 16)[0]):
        kind, size = struct.unpack_from("<II", program, at)
        need(8 <= size <= len(program) - at, "damaged program")
        out.append((kind, program[at:at + size]))
        at += size
    return out, at


def signature_of(program):
    return next((struct.unpack_from("<II", c, 8) for kind, c in commands(program)[0] if kind == 0x1D), None)


def same_code(new, old):
    """Signing adds or replaces the signature at the end, and the two places that tell where it is. Nothing else."""
    (a, a_end), (b, b_end) = commands(new), commands(old)

    def rest(listed):
        # The size of __LINKEDIT, which the signature is in.
        cut = lambda c: c[:32] + c[40:48] + c[56:] if c[8:24].rstrip(b"\0") == b"__LINKEDIT" else c
        return [cut(c) if kind == 0x19 else c for kind, c in listed if kind != 0x1D]
    end, start = signature_of(old), max(a_end, b_end)
    size = end[0] if end else len(old)
    return new[:16] == old[:16] and new[24:32] == old[24:32] and rest(a) == rest(b) and size <= signature_of(new)[0] and \
        new[start:size] == old[start:size] and not any(new[a_end:start]) and not any(new[size:signature_of(new)[0]])


class Signed:
    """One program whose signature holds. Its name, team, and what it may do."""

    def __init__(self, program, certificate):
        at = signature_of(program)
        need(at is not None, "a program without a signature")
        start, size = at
        need(start + size == len(program), "bytes after a signature")
        s = program[start:]
        magic, _, count = struct.unpack_from(">III", s)
        need(magic == 0xFADE0CC0 and count <= 16, "damaged signature")
        blobs = {}
        for i in range(count):
            slot, at = struct.unpack_from(">II", s, 12 + i * 8)
            need(slot not in blobs, "a signature part twice")
            blobs[slot] = s[at:at + struct.unpack_from(">I", s, at + 4)[0]]
        need(set(blobs) <= {0, 2, 5, 7, 0x10000} and 0 in blobs and 0x10000 in blobs, "unknown signature parts")
        cd = blobs[0]
        magic, length, _, _, hashes_at, name_at, special, pages, limit = struct.unpack_from(">9I", cd)
        kind, page = cd[36:38], 1 << cd[39]
        need(magic == 0xFADE0C02 and length == len(cd) and kind == b"\x20\x02" and limit == start, "damaged signature")
        need(pages == (limit + page - 1) // page and hashes_at + pages * 32 <= len(cd), "missing pages")
        for i in range(pages):
            need(sha(program[i * page:min((i + 1) * page, limit)]) == cd[hashes_at + i * 32:hashes_at + i * 32 + 32], "changed program")
        text = lambda at: cd[at:cd.index(b"\0", at)].decode()
        self.name, team_at = text(name_at), struct.unpack_from(">I", cd, 48)[0]
        self.team = text(team_at) if team_at else ""
        self.seals = {n: cd[hashes_at - n * 32:hashes_at - n * 32 + 32] for n in range(1, special + 1)}
        for slot in (2, 5, 7):
            need(self.seals.get(slot, b"\0" * 32) == (sha(blobs[slot]) if slot in blobs else b"\0" * 32), "changed permissions")
        self.cdhash = sha(cd)[:20].hex()
        self.entitlements = plistlib.loads(blobs[5][8:]) if 5 in blobs else None
        self.check_signer(blobs[0x10000][8:], cd, certificate)

    @staticmethod
    def check_signer(cms, cd, certificate):
        kind, content = der.children(der.read(cms)[0].content)
        need(kind.raw == der.oid("1.2.840.113549.1.7.2"), "damaged signature")
        parts = der.children(der.children(content.content)[0].content)
        listed = [c.raw for p in parts if p.tag == 0xA0 for c in der.children(p.content)]
        need(certificate["der"] in listed, "another certificate")
        signers = der.children(parts[-1].content)
        need(len(signers) == 1, "more than one signer")
        fields = der.children(signers[0].content)
        info = der.cert_info(certificate["der"])
        need([x.raw for x in der.children(fields[1].content)] == [info.issuer, info.serial], "another certificate")
        need(fields[3].tag == 0xA0, "damaged signature")
        digests = [der.children(a.content)[1] for a in der.children(fields[3].content) if der.children(a.content)[0].raw == der.oid(DIGEST)]
        need(len(digests) == 1 and der.children(digests[0].content)[0].content == sha(cd), "changed signature")
        try:
            certificate["key"].public_key().verify(fields[5].content, der.set_of(fields[3].content), padding.PKCS1v15(), hashes.SHA256())
        except InvalidSignature:
            raise Bad("wrong signature") from None

    def is_same(self, other):
        """Which of the slices is used depends on the phone, so they all have to say the same."""
        return (self.name, self.team, self.seals, self.entitlements) == (other.name, other.team, other.seals, other.entitlements)

    def holds(self, slot, data):
        return self.seals.get(slot) == sha(data)


def covers(allowed, actual):
    """Whether a profile's entitlements allow what a program asks for."""
    def one(value, offers):
        return any(value == o or (isinstance(value, str) and isinstance(o, str) and o.endswith("*") and value.startswith(o[:-1])) for o in offers)

    def fits(key, value):
        offer = allowed.get(key)
        offers = offer if isinstance(offer, list) else [offer]
        return all(one(v, offers) for v in value) if isinstance(value, list) else value is False or one(value, offers)
    return isinstance(allowed, dict) and isinstance(actual, dict) and all(k in allowed and fits(k, v) for k, v in actual.items())


def files_of(z):
    """{name: entry}. No name that is there twice, or that another file system could take for the same."""
    entries = [i for i in z.infolist() if not i.is_dir()]
    plain = {unicodedata.normalize("NFC", i.filename).casefold() for i in entries}
    need(len(plain) == len(entries) == len(z.namelist()) - sum(i.is_dir() for i in z.infolist()), "a file twice")
    for i in entries:
        need(i.filename.startswith("Payload/") and not {"", ".", ".."} & set(i.filename.split("/")) and "\\" not in i.filename, "unexpected files")
    return {i.filename: i for i in entries}


def key_file(data, certificate):
    """What Continuum will renew itself with: exactly this certificate and its key."""
    try:
        key, leaf, more = pkcs12.load_key_and_certificates(data, certificate["machine"].encode(), default_backend())
    except Exception as e:
        raise Bad("a key file that Continuum can't open") from e
    need(key is not None and leaf is not None and leaf.public_bytes(Encoding.DER) == certificate["der"] and not more and
         key.private_numbers() == certificate["key"].private_numbers(), "another key")


def package(*args):
    """{folder: [Signed, one for each slice]} of all bundles."""
    try:
        return check(*args)
    except Stop:
        raise
    except Exception as e:                  # It could not even be read.
        raise Bad("a damaged package") from e


def check(path, source, bundles, certificate, changed):
    """`bundles`: {folder: identifier}, all of them. `changed`: what signing had to change or add. Everything else is as in `source`."""
    out = {}
    with zipfile.ZipFile(path) as z, zipfile.ZipFile(source) as old:
        names, before = files_of(z), files_of(old)
        need(set(names) == set(before) | {n for n in names if n in changed or n.endswith("/_CodeSignature/CodeResources")}, "unexpected files")
        digests, plists = {}, {}
        programs = {}
        for name in names:
            mode = lambda info: info.external_attr >> 16
            link = mode(names[name]) & 0o170000 == 0o120000
            need(name not in before or mode(names[name]) == mode(before[name]), "another kind of file")
            data = z.read(name)
            if not link and is_program(data):
                made, was = slices(data), slices(old.read(name)) if name in before else []
                need(len(made) == len(was) and all(map(same_code, made, was)), "changed code")
                found = [Signed(s, certificate) for s in made]
                need(all(f.team == certificate["team"] and f.is_same(found[0]) for f in found), "another team")
                programs[name] = found
            elif name not in changed and not name.endswith("/_CodeSignature/CodeResources"):
                need(data == old.read(name), "a changed file")
            digests[name] = {"symlink": data.decode()} if link else {"hash2": sha(data)}
            if name.endswith(("/Info.plist", "/_CodeSignature/CodeResources")):
                plists[name] = data
        for folder, identifier in bundles.items():
            info, sealed = plists.get(folder + "/Info.plist"), plists.get(folder + "/_CodeSignature/CodeResources")
            need(info is not None and sealed is not None, "a part without a seal")
            values, own = plistlib.loads(info), folder + "/"
            program = programs.get(own + values["CFBundleExecutable"])
            need(program is not None and values["CFBundleIdentifier"] == program[0].name == identifier, "another name")
            need(program[0].holds(INFO, info) and program[0].holds(RESOURCES, sealed), "a changed part")
            skipped = {"Info.plist", "PkgInfo", values["CFBundleExecutable"]}
            wanted = {n[len(own):]: d for n, d in digests.items() if n.startswith(own) and n[len(own):] not in skipped and
                      not n[len(own):].startswith("_CodeSignature/") and not n.endswith((".DS_Store", ".lproj/locversion.plist"))}
            need(plistlib.loads(sealed)["files2"] == wanted, "a changed file")
            out[folder] = program
    return out
