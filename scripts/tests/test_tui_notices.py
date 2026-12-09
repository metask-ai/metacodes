from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CRATE = ROOT / "apps/cli/tui-rs"


def _load_notices():
    spec = importlib.util.spec_from_file_location("tui_notices", CRATE / "scripts/notices.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


notices = _load_notices()


def _package(name: str, version: str, manifest: Path, source: str | None, licence: str = "MIT") -> dict:
    return {
        "id": f"{name} {version}",
        "name": name,
        "version": version,
        "manifest_path": str(manifest),
        "source": source,
        "license": licence,
    }


def _dep(package: dict, kind: str | None = None) -> dict:
    return {"pkg": package["id"], "dep_kinds": [{"kind": kind}]}


class TuiNoticesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.registry_dir = tempfile.TemporaryDirectory()
        registry = Path(self.registry_dir.name)
        (registry / "LICENSE-MIT").write_text("registry licence text\n", encoding="utf-8")
        registry_source = "registry+https://github.com/rust-lang/crates.io-index"
        self.root = _package("metacodes-tui", "0.1.0", CRATE / "Cargo.toml", None)
        self.sys = _package("metacodes-tui-agentcore-sys", "0.1.0", CRATE / "agentcore-sys/Cargo.toml", None)
        self.crossterm = _package("crossterm", "0.29.0", CRATE / "third_party/crossterm/Cargo.toml", None)
        self.registry = _package("mio", "1.0.0", registry / "Cargo.toml", registry_source)
        self.dev_only = _package("insta", "1.0.0", registry / "Cargo.toml", registry_source)
        packages = [self.root, self.sys, self.crossterm, self.registry, self.dev_only]
        self.metadata = {
            "packages": packages,
            "resolve": {
                "root": self.root["id"],
                "nodes": [
                    {"id": self.root["id"], "deps": [_dep(self.sys), _dep(self.crossterm), _dep(self.dev_only, "dev")]},
                    {"id": self.sys["id"], "deps": []},
                    {"id": self.crossterm["id"], "deps": [_dep(self.registry)]},
                    {"id": self.registry["id"], "deps": []},
                    {"id": self.dev_only["id"], "deps": []},
                ],
            },
        }

    def tearDown(self) -> None:
        self.registry_dir.cleanup()

    def test_a_vendored_crate_is_listed_and_our_own_crates_are_not(self) -> None:
        names = [package["name"] for package in notices.runtime_packages(self.metadata)]
        self.assertEqual(["crossterm", "mio"], names)

    def test_the_vendored_crate_carries_its_row_and_full_licence(self) -> None:
        text, unlicensed = notices.render(notices.runtime_packages(self.metadata))
        self.assertEqual([], unlicensed)
        self.assertIn(
            "| crossterm | 0.29.0 | MIT; vendored with a patch in `third_party/crossterm` (see crossterm above) |",
            text,
        )
        self.assertIn("| mio | 1.0.0 | MIT |", text)
        licence = (CRATE / "third_party/crossterm/LICENSE").read_text(encoding="utf-8").strip()
        self.assertIn("Copyright (c) 2019 Timon", licence)
        self.assertIn("### crossterm 0.29.0: LICENSE\n\n```\n" + licence + "\n```", text)
        self.assertNotIn("metacodes-tui-agentcore-sys", text.split("## Rust crates", 1)[1])


if __name__ == "__main__":
    unittest.main()
