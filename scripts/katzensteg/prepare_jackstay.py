#!/usr/bin/env python3
"""Prepare the optional Jackstay header/shared library for a native build."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def prepare(source, prefix, pin, *, in_tree=False):
    if in_tree:
        if not source.is_dir():
            raise SystemExit(f"Missing in-tree Jackstay source: {source}")
        git_root = ["git", "rev-parse", "--show-toplevel"]
        source_root = subprocess.check_output(git_root, cwd=source, text=True).strip()
        katzensteg_root = subprocess.check_output(git_root, cwd=ROOT, text=True).strip()
        if not Path(source_root).samefile(katzensteg_root):
            raise SystemExit("Jackstay source must share Katzensteg's Git work tree")
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=source, text=True).strip()
    if not in_tree and revision != pin["revision"]:
        raise SystemExit(f"Expected Jackstay {pin['revision']}, got {revision}; use a checkout at the pinned revision")
    status = ["git", "status", "--porcelain", "--untracked-files=no"]
    if in_tree:
        status += ["--", "."]
    if subprocess.check_output(status, cwd=source):
        raise SystemExit("Jackstay source has tracked modifications")
    command = ["cargo", "rustc", "--locked", "--release", "--target-dir", str(source / "target"), "-p", "jackstay", "--lib"]
    if sys.platform == "linux":
        # Without a SONAME Zig records the prepared prefix's absolute library
        # path in DT_NEEDED, bypassing the installed package's relative rpath.
        command += ["--", "-C", "link-arg=-Wl,-soname,libjackstay.so"]
    subprocess.run(command, cwd=source, check=True)
    (prefix / "include").mkdir(parents=True, exist_ok=True)
    (prefix / "lib").mkdir(exist_ok=True)
    for name in ("capture_transfer.h", "jackstay_input.h", "jackstay_affordances.h", "jackstay_audio.h", "jackstay_handshake.h"):
        shutil.copy2(source / "crates/jackstay/include" / name, prefix / "include" / name)
    library = "libjackstay.dylib" if sys.platform == "darwin" else "libjackstay.so"
    shutil.copy2(source / "target/release" / library, prefix / "lib" / library)
    if sys.platform == "darwin":
        subprocess.run(["install_name_tool", "-id", "@rpath/libjackstay.dylib", str(prefix / "lib" / library)], check=True)
    metadata = dict(pin)
    if in_tree:
        metadata.pop("repository", None)
        metadata.update(source="in-tree", revision=revision)
    (prefix / "jackstay.json").write_text(json.dumps(metadata, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", required=True, type=Path)
    sources = parser.add_mutually_exclusive_group()
    sources.add_argument("--in-tree", action="store_true", help="Use the sibling in the same Git work tree")
    sources.add_argument("--source", type=Path, help="Explicit checkout at the pinned revision; otherwise clone it")
    args = parser.parse_args()
    if sys.platform not in ("darwin", "linux"):
        parser.error("CPU connectors currently support macOS and Linux")
    pin = json.loads((ROOT / "profiles/jackstay-dependency.json").read_text())
    if args.in_tree:
        prepare(ROOT.parent / "jackstay", args.prefix.resolve(), pin, in_tree=True)
    elif args.source:
        prepare(args.source.resolve(), args.prefix.resolve(), pin)
    else:
        with tempfile.TemporaryDirectory(prefix="katzensteg-jackstay-") as tmp:
            source = Path(tmp) / "source"
            subprocess.run(["git", "clone", "--no-checkout", pin["repository"], str(source)], check=True)
            subprocess.run(["git", "checkout", "--detach", pin["revision"]], cwd=source, check=True)
            prepare(source, args.prefix.resolve(), pin)


if __name__ == "__main__":
    main()
