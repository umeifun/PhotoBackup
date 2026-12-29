"""HTTP-level tests for photo_backup_server.py (standard library only)."""

from __future__ import annotations

import base64
import json
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

import photo_backup_server as backup_server

TOKEN = "test-token-1234567890"


class PhotoBackupServerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)

        self.config = backup_server.ServerConfig(Path(self.temp_dir.name), TOKEN)
        self.config.prepare()
        self.httpd = backup_server.PhotoBackupServer(("127.0.0.1", 0), self.config)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self._stop_server)
        self.base_url = f"http://127.0.0.1:{self.httpd.server_address[1]}"

    def _stop_server(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)

    def request(
        self,
        method: str,
        path: str,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, bytes]:
        request = urllib.request.Request(
            self.base_url + path,
            data=body,
            method=method,
            headers=headers or {},
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read()

    def upload(
        self,
        upload_key: str,
        content: bytes,
        filename: str = "IMG_0001.HEIC",
        created_at: float = 1700000000.0,
    ) -> tuple[int, dict]:
        meta = {
            "deviceId": "test-device",
            "assetId": "asset-1",
            "uploadKey": upload_key,
            "filename": filename,
            "resourceKind": "1",
            "createdAt": created_at,
        }
        headers = {
            "Authorization": f"Bearer {TOKEN}",
            "Content-Type": "application/octet-stream",
            "X-Photo-Meta": base64.b64encode(json.dumps(meta).encode("utf-8")).decode("ascii"),
        }
        status, body = self.request("POST", "/api/v1/upload", content, headers)
        return status, json.loads(body)

    def verify(self, keys: list[str]) -> tuple[int, dict]:
        headers = {
            "Authorization": f"Bearer {TOKEN}",
            "Content-Type": "application/json",
        }
        body = json.dumps({"keys": keys}).encode("utf-8")
        status, raw = self.request("POST", "/api/v1/verify", body, headers)
        return status, json.loads(raw)

    def test_health_needs_no_auth(self) -> None:
        status, raw = self.request("GET", "/api/v1/health")
        self.assertEqual(status, 200)
        payload = json.loads(raw)
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["version"], backup_server.VERSION)

    def test_upload_requires_auth(self) -> None:
        status, _ = self.request("POST", "/api/v1/upload", b"data", {"X-Photo-Meta": "bad"})
        self.assertEqual(status, 401)

    def test_upload_duplicate_and_verify(self) -> None:
        status, first = self.upload("key-1", b"hello photo")
        self.assertEqual(status, 201)
        self.assertFalse(first["duplicate"])
        stored = self.config.archive / first["storedPath"]
        self.assertEqual(stored.read_bytes(), b"hello photo")

        status, second = self.upload("key-2", b"hello photo")
        self.assertEqual(status, 200)
        self.assertTrue(second["duplicate"])
        self.assertEqual(second["storedPath"], first["storedPath"])
        files = [path for path in self.config.library.rglob("*") if path.is_file()]
        self.assertEqual(len(files), 1)

        status, payload = self.verify(["key-1", "key-2", "missing"])
        self.assertEqual(status, 200)
        self.assertEqual(payload["missing"], ["missing"])

        # Verify checks the file on disk, not just the database row.
        stored.unlink()
        status, payload = self.verify(["key-1"])
        self.assertEqual(status, 200)
        self.assertEqual(payload["missing"], ["key-1"])

    def test_filename_cannot_escape_archive(self) -> None:
        status, payload = self.upload(
            "key-evil",
            b"0123456789abcdef" * 1000,
            filename=r"..\..\evil.txt",
        )
        self.assertEqual(status, 201)
        stored = (self.config.archive / payload["storedPath"]).resolve()
        self.assertTrue(stored.is_file())
        self.assertIn(self.config.archive, stored.parents)
        self.assertEqual(stored.name.rsplit("_", 1)[-1], "evil.txt")

    def test_bad_metadata_returns_400(self) -> None:
        headers = {"Authorization": f"Bearer {TOKEN}", "X-Photo-Meta": "not-base64"}
        status, _ = self.request("POST", "/api/v1/upload", b"data", headers)
        self.assertEqual(status, 400)

    def test_default_sync_interval(self) -> None:
        args = backup_server.build_parser().parse_args([])
        self.assertEqual(args.sync_interval, 300)
        self.assertEqual(
            backup_server.build_parser().parse_args(["--sync-interval", "0"]).sync_interval,
            0,
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
