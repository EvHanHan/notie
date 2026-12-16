import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/connect-codex.sh"


class ConnectionScriptTest(unittest.TestCase):
    def test_registers_bundled_server_with_space_in_app_path(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            server = root / "Example Apps/Notie.app/Contents/Resources/codex/server.py"
            server.parent.mkdir(parents=True)
            server.write_text("# bundled server\n")
            binary_dir = root / "bin"
            binary_dir.mkdir()
            fake_codex = binary_dir / "codex"
            fake_codex.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$NOTIE_TEST_ARGUMENTS"\n')
            fake_codex.chmod(0o755)
            arguments = root / "arguments.txt"
            result = subprocess.run(["/bin/zsh", str(SCRIPT), str(server.parents[3])], env={**os.environ, "PATH": str(binary_dir) + ":/usr/bin:/bin", "NOTIE_TEST_ARGUMENTS": str(arguments)}, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            values = arguments.read_text().splitlines()
            self.assertEqual(values[:4], ["mcp", "add", "screen-ink", "--"])
            self.assertEqual(values[-1], str(server))
            self.assertTrue(Path(values[-2]).is_absolute())

    def test_missing_install_does_not_register_anything(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(["/bin/zsh", str(SCRIPT), str(Path(directory) / "Notie.app")], text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Build/install this version first", result.stderr)


if __name__ == "__main__":
    unittest.main()
