#!/usr/bin/env python3
"""Exercise dependency preparation with real Git work trees and stub builds."""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parent
HEADERS = {
    "cleat": ("cleat_provider.h",),
    "jackstay": (
        "capture_transfer.h", "jackstay_input.h", "jackstay_affordances.h",
        "jackstay_audio.h", "jackstay_handshake.h",
    ),
}


def git(cwd, *args):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


class PrepareDependenciesTest(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.tree = Path(workspace.name)
        self.root = self.tree / "katzensteg"
        self.scripts = self.root / "scripts/katzensteg"
        self.scripts.mkdir(parents=True)
        self.prefix = self.tree / "prepared"
        (self.root / "profiles").mkdir()
        for name, headers in HEADERS.items():
            shutil.copy2(SCRIPTS / f"prepare_{name}.py", self.scripts)
            profile = f"profiles/{name}-dependency.json"
            shutil.copy2(SCRIPTS.parents[1] / profile, self.root / profile)
            for header in headers:
                self.write(self.tree / name / f"crates/{name}/include" / header)
        git(self.tree, "init", "--quiet")
        git(self.tree, "add", ".")
        git(self.tree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "commit", "--quiet", "-m", "Create dependency fixture")

    def write(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("fixture\n")

    def prepare(self, name, *args):
        script = self.scripts / f"prepare_{name}.py"
        spec = importlib.util.spec_from_file_location(script.stem, script)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        commands = []
        run = subprocess.run

        # Stub only the build process boundary. Git and prefix installation run normally.
        def run_command(command, *args, **kwargs):
            if command[0] == "bash":
                source = kwargs["cwd"]
                self.write(source / ".tools/ghostty-install/include/ghostty.h")
                self.write(source / ".tools/ghostty-install/lib/libghostty-vt.a")
            elif command[0] == "cargo":
                commands.append(command)
                release = kwargs["cwd"] / "target/release"
                if command[1] == "build":
                    self.write(release / name)
                else:
                    extension = "dylib" if sys.platform == "darwin" else "so"
                    self.write(release / f"lib{name}.{extension}")
            elif command[0] != "install_name_tool":
                return run(command, *args, **kwargs)

        with patch.object(sys, "argv", [str(script), "--prefix", str(self.prefix), *args]):
            with patch.object(subprocess, "run", side_effect=run_command):
                module.main()
        return commands

    def test_clean_in_tree_source_records_actual_revision(self):
        # A shared Git root supplies the revision even when the standalone pin differs.
        head = git(self.tree, "rev-parse", "HEAD")
        for name in HEADERS:
            with self.subTest(name=name):
                pin = json.loads((self.root / f"profiles/{name}-dependency.json").read_text())
                self.assertNotEqual(head, pin.pop("revision"))
                del pin["repository"]
                self.prepare(name, "--in-tree")
                metadata = json.loads((self.prefix / f"{name}.json").read_text())
                self.assertEqual(metadata, dict(pin, source="in-tree", revision=head))

    def test_in_tree_ignores_edits_elsewhere(self):
        # Tracked edits outside the selected dependency do not affect preparation.
        for name in HEADERS:
            with self.subTest(name=name):
                script = self.scripts / f"prepare_{name}.py"
                script.write_text(script.read_text() + "\n# Local edit\n")
                self.prepare(name, "--in-tree")

    def test_in_tree_refuses_dependency_edits(self):
        # Tracked edits inside the selected dependency invalidate the source.
        for name, headers in HEADERS.items():
            with self.subTest(name=name):
                header = self.tree / name / f"crates/{name}/include" / headers[0]
                header.write_text("local edit\n")
                with self.assertRaisesRegex(SystemExit, "tracked modifications"):
                    self.prepare(name, "--in-tree")

    def test_in_tree_refuses_missing_sibling(self):
        # The sibling must exist even when the surrounding Git tree is valid.
        for name in HEADERS:
            with self.subTest(name=name):
                shutil.rmtree(self.tree / name)
                with self.assertRaisesRegex(SystemExit, "Missing in-tree"):
                    self.prepare(name, "--in-tree")

    def test_in_tree_refuses_different_git_root(self):
        # A sibling directory with its own Git work tree is not an in-tree source.
        for name in HEADERS:
            with self.subTest(name=name):
                git(self.tree / name, "init", "--quiet")
                with self.assertRaisesRegex(SystemExit, "share Katzensteg's Git work tree"):
                    self.prepare(name, "--in-tree")

    def test_explicit_source_still_requires_pinned_revision(self):
        # Passing a checkout explicitly preserves the standalone revision check.
        for name in HEADERS:
            with self.subTest(name=name):
                with self.assertRaisesRegex(SystemExit, "pinned revision"):
                    self.prepare(name, "--source", str(self.tree / name))

    def test_explicit_source_accepts_clean_pinned_checkout(self):
        # A clean checkout at the pin installs the original pinned metadata.
        head = git(self.tree, "rev-parse", "HEAD")
        pins = {}
        for name in HEADERS:
            profile = self.root / f"profiles/{name}-dependency.json"
            pins[name] = dict(json.loads(profile.read_text()), revision=head)
            profile.write_text(json.dumps(pins[name]))
        git(self.tree, "add", "katzensteg/profiles")
        git(self.tree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "commit", "--quiet", "-m", "Pin the dependency fixture")
        checkout = self.tree.parent / f"{self.tree.name}-pinned"
        self.addCleanup(shutil.rmtree, checkout, ignore_errors=True)
        git(self.tree, "worktree", "add", "--quiet", "--detach", str(checkout), head)
        for name in HEADERS:
            with self.subTest(name=name):
                self.prepare(name, "--source", str(checkout / name))
                metadata = json.loads((self.prefix / f"{name}.json").read_text())
                self.assertEqual(metadata, pins[name])

    def test_jackstay_does_not_enable_ghostty_vt(self):
        # Jackstay's Cargo command does not request the Cleat-specific feature.
        commands = self.prepare("jackstay", "--in-tree")
        self.assertEqual([command[1] for command in commands], ["rustc"])
        self.assertNotIn("ghostty-vt", commands[0])

    def test_source_flags_are_mutually_exclusive(self):
        # The CLI refuses to choose between conflicting source modes.
        for name in HEADERS:
            with self.subTest(name=name), patch("sys.stderr"):
                with self.assertRaises(SystemExit) as error:
                    self.prepare(name, "--in-tree", "--source", str(self.tree / name))
                self.assertEqual(error.exception.code, 2)

    def test_cleat_builds_both_targets_with_ghostty_vt(self):
        # The library and binary both need Ghostty VT even if Cleat changes its defaults.
        commands = self.prepare("cleat", "--in-tree")
        self.assertEqual([command[1] for command in commands], ["rustc", "build"])
        for command in commands:
            self.assertIn("--features", command)
            self.assertEqual(command[command.index("--features") + 1], "ghostty-vt")


if __name__ == "__main__":
    unittest.main()
