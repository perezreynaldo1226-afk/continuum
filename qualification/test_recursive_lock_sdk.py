"""Compile-only candidate check. Fixtures are not Apple SDKs or runtime tests."""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

PIN = "9f1b58f4fdba7618a0878f3bd956b2c5c3b92d7c"
BLOB = "665eeeb6fc55928e276fd64b224f3041aba6ec54"
PATCH = Path(__file__).with_name("LiveContainer_SDK_Recursive_Lock_Candidate.patch")
PATH = "LiveContainer/utils.h"


def declarations(data):
    lines = data.decode().splitlines()
    start = lines.index("void os_unfair_recursive_lock_lock_with_options(void* lock, uint32_t options);")
    end = lines.index("bool os_unfair_recursive_lock_tryunlock4objc(void* lock);")
    return "\n".join(lines[start:end + 1])


def compile_source(compiler, source):
    return subprocess.run(
        [*compiler, "-x", "c", "-std=c11", "-Wall", "-Wextra",
         "-Werror", "-fsyntax-only", "-"],
        input=source, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    src = p.add_mutually_exclusive_group(required=True)
    src.add_argument("--livecontainer", type=Path, help="exact pinned upstream checkout")
    src.add_argument("--header", type=Path, help="exact pinned header blob only; not full checkout qualification")
    p.add_argument("--cc", default="cc")
    p.add_argument("--sdk", action="store_true", help="also check actual installed iPhoneOS SDK via xcrun")
    a = p.parse_args()
    if a.livecontainer:
        head = subprocess.check_output(["git", "-C", str(a.livecontainer), "rev-parse", "HEAD"], text=True).strip()
        if head != PIN:
            p.error("wrong upstream HEAD")
        original = subprocess.check_output(["git", "-C", str(a.livecontainer), "show", "HEAD:" + PATH])
    else:
        original = a.header.read_bytes()
    if hashlib.sha1(b"blob " + str(len(original)).encode() + b"\0" + original).hexdigest() != BLOB:
        p.error("wrong pinned header blob")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        target = root / PATH
        target.parent.mkdir()
        target.write_bytes(original)
        subprocess.run(["git", "apply", "--check", str(PATCH)], cwd=root, check=True)
        subprocess.run(["git", "apply", str(PATCH)], cwd=root, check=True)
        changed = target.read_bytes()
    old, new = declarations(original), declarations(changed)
    common = "#include <stdint.h>\n#include <stdbool.h>\n"
    # Model only the conflicting signatures, not SDK layout or availability.
    typed = """
typedef struct os_unfair_recursive_lock_s *os_unfair_recursive_lock_t;
void os_unfair_recursive_lock_unlock(os_unfair_recursive_lock_t);
bool os_unfair_recursive_lock_trylock(os_unfair_recursive_lock_t);
"""
    calls = """
bool check(void *lock, uint32_t options) {
    os_unfair_recursive_lock_lock_with_options(lock, options);
    os_unfair_recursive_lock_unlock(lock);
    bool tried = os_unfair_recursive_lock_trylock(lock);
    bool released = os_unfair_recursive_lock_tryunlock4objc(lock);
    return tried && released;
}
"""
    for name, prefix, block, expected in [
        ("legacy original", "", old, True),
        ("legacy candidate", "", new, True),
        ("typed original (negative control)", typed, old, False),
        ("typed candidate", typed, new, True),
    ]:
        result = compile_source([a.cc], common + prefix + block + calls)
        if (result.returncode == 0) != expected:
            raise RuntimeError(name + "\n" + result.stderr)
        if not expected and ("conflicting types" not in result.stderr or
                             not all(f in result.stderr for f in ("os_unfair_recursive_lock_unlock", "os_unfair_recursive_lock_trylock"))):
            raise RuntimeError("negative control failed for another reason\n" + result.stderr)
        print("PASS:", name)
    if a.sdk:
        sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
        version = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], text=True).strip()
        print(subprocess.check_output(["xcodebuild", "-version"], text=True).strip())
        print("SDK:", sdk, version)
        has_recursive_header = (Path(sdk) / "usr/include/os/recursive_lock.h").is_file()
        expect_conflict = tuple(map(int, version.split(".")[:2])) >= (27, 3)
        if expect_conflict and not has_recursive_header:
            raise SystemExit("Expected recursive_lock.h is absent; inspect this SDK.")
        compiler = ["xcrun", "--sdk", "iphoneos", "clang", "-isysroot", sdk,
                    "-target", "arm64-apple-ios15.0", "-Werror=unguarded-availability"]
        includes = "#include <os/lock.h>\n"
        if has_recursive_header:
            includes += "#include <os/recursive_lock.h>\n"
        symbols = ("os_unfair_recursive_lock_unlock", "os_unfair_recursive_lock_trylock")

        def check_sdk(label, original_result, candidate_result):
            for name, result in [("original", original_result), ("candidate", candidate_result)]:
                print(label, name, "exit", result.returncode, flush=True)
                if result.stderr:
                    print(result.stderr)
            if candidate_result.returncode:
                raise SystemExit("Candidate rejected by actual SDK. Do not integrate.")
            if expect_conflict or original_result.returncode:
                if (not original_result.returncode or
                    not all("conflicting types for '" + symbol + "'" in original_result.stderr
                            for symbol in symbols)):
                    raise SystemExit("Actual SDK negative control did not reproduce the known conflict.")
            print("PASS:", label)

        check_sdk("Actual SDK declarations",
                  compile_source(compiler, common + includes + old + calls),
                  compile_source(compiler, common + includes + new + calls))

        # Test the actual full header and Clang module import that exposed the
        # declarations in BackgroundTasks.m, not just a synthetic C header.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            results = []
            for name, data in [("original", original), ("candidate", changed)]:
                (root / "utils.h").write_bytes(data)
                result = subprocess.run(
                    [*compiler, "-x", "objective-c", "-fobjc-arc", "-fmodules",
                     "-fmodules-cache-path=" + str(root / ("modules-" + name)),
                     "-I", str(root), "-fsyntax-only", "-"],
                    input='#import "utils.h"\n', text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                results.append(result)
            check_sdk("Actual SDK full header with modules", *results)
    else:
        print("Fixture checks only; actual SDK header/build not tested.")


if __name__ == "__main__":
    main()
