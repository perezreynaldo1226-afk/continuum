"""Builds the two versions of the update test app unsigned, the same way every time: python3 build_update.py OUT

Only swiftc and build.py's packaging, no Xcode project. Each package has one part: the app. A and B differ only in their
version and in what update_main.swift does with the check value. Their sizes and SHA-256 are printed; update_trial.py accepts
only the packages that a reviewed run printed. An unsigned package can't be installed on an iPhone."""

import argparse
import hashlib
import pathlib
import subprocess
import tempfile

try:
    import build
except ImportError:           # As run_installer_tests.py copies it beside the tests.
    import trial_build as build

NAME = "UpdateTest"
# Changed at signing to this name and the team (update_trial.py). Shared with no app that exists, also not the first trial's.
IDENTIFIER = "continuum.qualification.update2"
VERSIONS = {"a": ("1.0", "1", []), "b": ("1.1", "2", ["-D", "CONTINUUM_UPDATE_B"])}


def info(version, number):
    return dict(build.INFO, CFBundleDisplayName="Continuum Update Test", CFBundleExecutable=NAME, CFBundleIdentifier=IDENTIFIER,
                CFBundleName=NAME, CFBundleShortVersionString=version, CFBundleVersion=number, UIApplicationSceneManifest={
                    "UIApplicationSupportsMultipleScenes": False,
                    "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [
                        {"UISceneConfigurationName": "Default", "UISceneDelegateClassName": NAME + ".SceneDelegate"}]}})


def compile(out, flags):
    subprocess.run(["xcrun", "--sdk", "iphoneos", "swiftc", "-target", build.TARGET, "-Osize", "-module-name", NAME, "-wmo", *flags,
                    "-file-prefix-map", "%s=." % build.HERE, str(build.HERE / "update_main.swift"), "-o", str(out)], check=True, cwd=build.HERE)


def make(out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    made = {}
    for key, (version, number, flags) in VERSIONS.items():
        with tempfile.TemporaryDirectory() as t:
            binary = pathlib.Path(t) / NAME
            compile(binary, flags)
            path = out_dir / ("UpdateTest-%s-unsigned.ipa" % key.upper())
            build.package(binary.read_bytes(), path, info(version, number), NAME)
        data = path.read_bytes()
        made[key] = (path, len(data), hashlib.sha256(data).hexdigest())
    return made


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=pathlib.Path)
    for key, (path, size, sha) in make(p.parse_args().out).items():
        print("%s: %s %d %s" % (key.upper(), path.name, size, sha))
