import pathlib
import json
import os
import subprocess
import sys
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILDER = ROOT / "Files" / "GoodybeZapretConfigBuilder" / "builder.py"
CONFIG_DIR = ROOT / "Project" / "tools" / "config_builder"


class BuilderOutputErrorTest(unittest.TestCase):
    def test_unknown_strategy_does_not_replace_preset(self):
        with tempfile.TemporaryDirectory() as directory:
            target = pathlib.Path(directory) / "existing.txt"
            target.write_bytes(b"existing preset")
            for builder in ([sys.executable, str(BUILDER)], [str(CONFIG_DIR / "builder.exe")]):
                result = subprocess.run(
                    [*builder, "--youtube", "999999", "--output", str(target), "--no-save"],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("YouTube: unknown strategy ID '999999'", result.stderr)
                self.assertEqual(target.read_bytes(), b"existing preset")

    def test_overlap_reports_first_profile_and_respects_host_exclusions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            script = root / "builder.py"
            script.write_bytes(BUILDER.read_bytes())
            config = root / "strategiesZ2.json"
            strategies = {
                "YouTube": {"1": [["--filter-tcp=443", "--hostlist-domains=example.org", "--lua-desync=pass"]]},
                "Discord": {"1": [["--filter-tcp=443", "--hostlist-domains=cdn.example.org", "--lua-desync=drop"]]},
            }
            for port, excluded in ((443, False), (8443, False), (443, True)):
                strategies["Discord"]["1"][0][0] = f"--filter-tcp={port}"
                if excluded:
                    strategies["YouTube"]["1"][0].append("--hostlist-exclude-domains=cdn.example.org")
                config.write_text(json.dumps({"services": strategies}), encoding="utf-8")
                result = subprocess.run(
                    [sys.executable, str(script), "--youtube=1", "--discord=1", "--no-save",
                     "--output", str(root / "preset.txt")],
                    capture_output=True,
                    text=True,
                    check=True,
                )
                expected = port == 443 and not excluded
                self.assertEqual("Potential profile overlap" in result.stderr, expected)
                if expected:
                    self.assertIn("#1 -> #2: TCP/443 cdn.example.org", result.stderr)

    def test_write_failure_returns_nonzero_exit_code(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, str(BUILDER), "--no-save", "--output", directory],
                cwd=CONFIG_DIR,
                capture_output=True,
                text=True,
            )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not write preset file", result.stderr)

    def test_build_preserves_active_config_selection(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            app_dir = root / "GoodbyeZapret"
            app_dir.mkdir()
            active = app_dir / "config.txt"
            original = 'GoodbyeZapret_Config="ExistingPreset"\nOtherSetting="keep"\n'
            active.write_text(original, encoding="utf-8")
            environment = os.environ.copy()
            environment["APPDATA"] = str(root)

            result = subprocess.run(
                [sys.executable, str(BUILDER), "--output", str(root / "preset.txt")],
                cwd=CONFIG_DIR,
                env=environment,
                capture_output=True,
                text=True,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(active.read_text(encoding="utf-8"), original)
            self.assertTrue((app_dir / "configurator.txt").is_file())
            self.assertTrue((app_dir / "ports.bat").is_file())


if __name__ == "__main__":
    unittest.main()
