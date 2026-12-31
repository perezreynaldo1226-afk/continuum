"""python3 release_tool.py public KEY | keys ROOT_KEY ROOT_ID LISTING OUT | release KEY KEY_ID KEYS ROOT_PUBLIC ROOT_ID MANIFEST PACKAGE OUT

The publisher's side of continuum_setup/trust.py, offline, on the owner's Mac: the root key signs the list of release keys,
and one release key signs a release. Each file is checked by trust.py itself before it is written, and nothing is written
over. Private keys are PEM files encrypted with a passphrase that is asked for, never shown, sent or written anywhere else.
It makes no key: that waits for the owner's approval of who keeps the root key and where.
"""

import base64
import datetime
import getpass
import json
import pathlib
import sys

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

from continuum_setup import Stop, files, trust


def load_private(path, passphrase):
    key = serialization.load_pem_private_key(pathlib.Path(path).read_bytes(), passphrase)
    if not isinstance(key, ed25519.Ed25519PrivateKey):
        raise Stop("Not an Ed25519 key.")
    return key


def public(key):
    return key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def valid(key, signature, message):
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(key).verify(signature, message)
        return True
    except (InvalidSignature, ValueError):
        return False


def swift(day):
    """An ISO date or time, UTC unless it says otherwise, as trust.py reads dates."""
    when = datetime.datetime.fromisoformat(day)
    return files.to_swift((when if when.tzinfo else when.replace(tzinfo=datetime.timezone.utc)).timestamp())


def sign(value, key_id, key, context):
    payload = json.dumps(value, sort_keys=True).encode()
    b64 = lambda b: base64.b64encode(b).decode()
    return json.dumps({"keyID": key_id, "payload": b64(payload), "signature": b64(key.sign(context + payload))}).encode()


def key_list(root, root_id, listing, now):
    """The signed list of release keys, from `listing`: epoch, releaseFloor, expiresAt, and keys, each with its id, its
    public key (base64), channels, validFrom and validUntil (dates as ISO text). Checked as Setup checks it."""
    value = {"schema": 1, "epoch": listing["epoch"], "releaseFloor": listing["releaseFloor"], "expiresAt": swift(listing["expiresAt"]),
             "keys": [dict(k, validFrom=swift(k["validFrom"]), validUntil=swift(k["validUntil"])) for k in listing["keys"]]}
    data = sign(value, root_id, root, trust.KEYS_CONTEXT)
    trust.verify_keys(data, None, now, valid, roots={root_id: public(root)})
    return data


def release(key, key_id, keys, root_public, root_id, manifest, package, now, os_version):
    """The signed release. Its artifact has to be `package`, and it has to pass trust.py with `keys` under that root."""
    if {"size": trust.digest(package)[0], "sha256": trust.digest(package)[1]} != manifest.get("artifact"):
        raise Stop("The manifest is for another package.")
    data = sign(manifest, key_id, key, trust.RELEASE_CONTEXT)
    listed = trust.verify_keys(keys, None, now, valid, roots={root_id: root_public})
    found = trust.verify_release(data, listed, now, os_version, valid, channel=manifest.get("channel"))
    trust.check_package(package, found)
    return data


def write(path, data):
    try:
        files.publish(str(path), data)
    except FileExistsError:
        raise Stop("%s is there already. Nothing was written." % path) from None


def main(words):
    now = files.now()
    if words[:1] == ["public"] and len(words) == 2:
        return print(base64.b64encode(public(load_private(words[1], getpass.getpass("Passphrase: ").encode()))).decode())
    if words[:1] == ["keys"] and len(words) == 5:
        root = load_private(words[1], getpass.getpass("Root key passphrase: ").encode())
        return write(words[4], key_list(root, words[2], files.loads(pathlib.Path(words[3]).read_bytes()), now))
    if words[:1] == ["release"] and len(words) == 9:
        key = load_private(words[1], getpass.getpass("Release key passphrase: ").encode())
        manifest = files.loads(pathlib.Path(words[6]).read_bytes())
        data = release(key, words[2], pathlib.Path(words[3]).read_bytes(), base64.b64decode(pathlib.Path(words[4]).read_text().strip(), validate=True),
                       words[5], manifest, words[7], now, manifest.get("minimumOS"))
        return write(words[8], data)
    raise Stop(__doc__.split("\n")[0])


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (Stop, ValueError, KeyError, TypeError, OSError) as e:
        sys.exit(str(e))
