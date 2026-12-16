import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SERVER = Path(__file__).with_name("server.py")
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a0u0AAAAASUVORK5CYII=")

class ProtocolTest(unittest.TestCase):
    def exchange(self, directory, requests):
        result = subprocess.run([sys.executable, str(SERVER)], input="".join(json.dumps(r) + "\n" for r in requests), text=True, capture_output=True, check=True, env={**os.environ, "NOTIE_DRAWING_DIRECTORY": directory})
        self.assertEqual(result.stderr, "")
        return [json.loads(line) for line in result.stdout.splitlines()]

    def test_lifecycle_and_missing_capture(self):
        with tempfile.TemporaryDirectory() as directory:
            responses = self.exchange(directory, [{"jsonrpc": "2.0", "id": 1, "method": "initialize"}, {"jsonrpc": "2.0", "method": "notifications/initialized"}, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "read_latest_drawing"}}])
            self.assertEqual([r["id"] for r in responses], [1, 2, 3])
            self.assertEqual(responses[1]["result"]["tools"][0]["name"], "read_latest_drawing")
            self.assertTrue(responses[2]["result"]["isError"])

    def test_image_roundtrip_and_updates(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "latest.png").write_bytes(PNG)
            for revision in (1, 2):
                (folder / "latest.json").write_text(json.dumps({"revision": revision, "strokes": revision}))
                response = self.exchange(directory, [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "read_latest_drawing"}}])[0]["result"]
                self.assertFalse(response["isError"])
                self.assertEqual(base64.b64decode(response["content"][1]["data"]), PNG)
                self.assertIn('"revision": ' + str(revision), response["content"][0]["text"])

if __name__ == "__main__":
    unittest.main()
