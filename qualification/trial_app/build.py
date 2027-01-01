"""Builds the test app unsigned, the same way every time: python3 build.py OUT

Only swiftc and this script, no Xcode project. The package has one part: the app. Its size and SHA-256 are printed; the trial
accepts only the package that the reviewed CI run printed. An unsigned package can't be installed on an iPhone."""

import argparse
import hashlib
import os
import pathlib
import plistlib
import subprocess
import tempfile
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
NAME = "Trial"
# Changed at signing to this name and the team (trial.py). Shared with no app that exists.
IDENTIFIER = "continuum.qualification.trial1"
TARGET = "arm64-apple-ios17.0"
# A key that is in the package before signing: whether iOS tells such keys at all, beside the marker that signing adds.
CONTROL = "ContinuumTrialControl"
INFO = {
    "CFBundleDevelopmentRegion": "en", "CFBundleDisplayName": "Continuum Test", "CFBundleExecutable": NAME, "CFBundleIdentifier": IDENTIFIER,
    "CFBundleInfoDictionaryVersion": "6.0", "CFBundleName": NAME, "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0",
    "CFBundleSupportedPlatforms": ["iPhoneOS"], "CFBundleVersion": "1", "DTPlatformName": "iphoneos", "LSRequiresIPhoneOS": True,
    "MinimumOSVersion": "17.0", "UIDeviceFamily": [1, 2], "UILaunchScreen": {}, "UIRequiredDeviceCapabilities": ["arm64"], CONTROL: "present",
}
DATE = (1980, 1, 1, 0, 0, 0)


def compile(out):
    subprocess.run(["xcrun", "--sdk", "iphoneos", "swiftc", "-target", TARGET, "-Osize", "-module-name", NAME, "-wmo",
                    "-file-prefix-map", "%s=." % HERE, str(HERE / "main.swift"), "-o", str(out)], check=True, cwd=HERE)


def package(program, path, info=INFO, name=NAME):
    """The archive with fixed dates, modes and order: the same input gives the same bytes."""
    root = "Payload/%s.app/" % name
    entries = [(root + "Info.plist", plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=True), 0o644),
               (root + "PkgInfo", b"APPL????", 0o644), (root + name, program, 0o755)]
    with zipfile.ZipFile(path, "w") as z:
        for folder in ("Payload/", root):
            info = zipfile.ZipInfo(folder, DATE)
            info.external_attr = (0o40755 << 16) | 0x10
            z.writestr(info, b"")
        for name, data, mode in sorted(entries):
            info = zipfile.ZipInfo(name, DATE)
            info.external_attr, info.compress_type, info.create_system = (0o100000 | mode) << 16, zipfile.ZIP_DEFLATED, 3
            z.writestr(info, data, compresslevel=9)


def build(out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as t:
        binary = pathlib.Path(t) / NAME
        compile(binary)
        path = out_dir / "Trial-unsigned.ipa"
        package(binary.read_bytes(), path)
    data = path.read_bytes()
    return path, len(data), hashlib.sha256(data).hexdigest()


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=pathlib.Path)
    path, size, digest = build(p.parse_args().out)
    print("%s size=%d sha256=%s" % (path.name, size, digest))
