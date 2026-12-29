#!/usr/bin/env python3
"""Self-hosted iPhone photo/video backup server.

Run with Python 3.10+:

    python photo_backup_server.py --archive D:\\iPhoneArchive

The server stores uploaded files under <archive>/library/YYYY/MM and keeps
metadata in <archive>/_server/photo_backup.sqlite3. It never deletes local
archive files.

If <archive>/_server/minio.json exists, every file is also copied to an
S3-compatible bucket (tested with MinIO) and /api/v1/verify requires the
object to exist in both stores. The S3 credentials must belong to a bucket
scoped MinIO user. Install boto3 when S3 mirroring is enabled:

    pip install -r requirements.txt

The iOS client is responsible for deleting a phone copy only after the server
acknowledges and verifies the upload.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import sqlite3
import sys
import threading
import time
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

VERSION = "0.2.0"
DEFAULT_ARCHIVE = r"D:\iPhoneArchive"
CHUNK_SIZE = 1024 * 1024
MAX_JSON_BODY = 16 * 1024 * 1024
MAX_META_HEADER = 16 * 1024
MAX_UPLOAD_KEY_LENGTH = 256
MAX_FILENAME_LENGTH = 512

INVALID_FILENAME_CHARS = re.compile(r'[<>:"/\\|?*\x00-\x1f]')
SAFE_EXT_CHARS = re.compile(r"[^A-Za-z0-9.]")


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def unlink_quiet(path: Path) -> None:
    try:
        path.unlink()
    except OSError:
        pass


def sanitize_filename(filename: str, sha256: str) -> str:
    """Return a Windows-safe basename while keeping unicode and extension."""
    base = os.path.basename(filename.replace("\\", "/")).strip()
    base = INVALID_FILENAME_CHARS.sub("_", base).strip(" .")
    if not base:
        return f"{sha256[:16]}.bin"

    stem, ext = os.path.splitext(base)
    stem = stem.strip(" .")[:80] or sha256[:16]
    ext = SAFE_EXT_CHARS.sub("", ext)[:16]
    # Windows reserved device names are harmless here because every archived
    # name gets a date/sha prefix, but strip trailing dots/spaces anyway.
    return f"{stem}{ext}"


def local_ipv4_addresses() -> list[str]:
    ips: set[str] = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ips.add(info[4][0])
    except OSError:
        pass

    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("8.8.8.8", 80))
            ips.add(sock.getsockname()[0])
        finally:
            sock.close()
    except OSError:
        pass

    return sorted(ip for ip in ips if not ip.startswith("127."))


class S3SyncError(RuntimeError):
    """Raised when the S3 mirror cannot confirm an upload."""


class S3Mirror:
    """Minimal S3-compatible mirror used as the second copy of every upload."""

    def __init__(
        self,
        endpoint: str,
        access_key: str,
        secret_key: str,
        bucket: str,
        prefix: str = "",
        region: str = "us-east-1",
    ):
        try:
            import boto3
            from botocore.config import Config
            from botocore.exceptions import ClientError
        except ImportError as exc:
            raise RuntimeError(
                "boto3 is required for S3 mirroring; run: pip install -r server/requirements.txt"
            ) from exc

        self._client_error = ClientError
        self.endpoint = endpoint.rstrip("/")
        self.bucket = bucket
        self.prefix = prefix.strip("/")
        self.region = region
        self.client = boto3.client(
            "s3",
            endpoint_url=self.endpoint,
            aws_access_key_id=access_key,
            aws_secret_access_key=secret_key,
            region_name=region,
            config=Config(
                signature_version="s3v4",
                s3={"addressing_style": "path"},
                connect_timeout=5,
                read_timeout=120,
                retries={"max_attempts": 3, "mode": "standard"},
            ),
        )

    def key_for(self, relative_path: str) -> str:
        relative = relative_path.replace("\\", "/").lstrip("/")
        if relative.startswith("library/"):
            relative = relative[len("library/"):]
        return f"{self.prefix}/{relative}" if self.prefix else relative

    def ensure_ready(self) -> None:
        try:
            self.client.head_bucket(Bucket=self.bucket)
        except Exception as exc:
            raise S3SyncError(f"S3 bucket check failed ({self.bucket}): {exc}") from exc

    def object_matches(self, key: str, size: int) -> bool:
        try:
            response = self.client.head_object(Bucket=self.bucket, Key=key)
        except self._client_error as exc:
            status = exc.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
            code = str(exc.response.get("Error", {}).get("Code", ""))
            if status == 404 or code in ("404", "NoSuchKey", "NotFound", "NoSuchBucket"):
                return False
            raise S3SyncError(f"S3 head_object failed for {key}: {exc}") from exc
        except Exception as exc:
            raise S3SyncError(f"S3 head_object failed for {key}: {exc}") from exc
        return int(response.get("ContentLength", -1)) == int(size)

    def mirror_file(self, local_path: Path, relative_path: str, size: int, sha256: str) -> str:
        key = self.key_for(relative_path)
        try:
            if self.object_matches(key, size):
                return key
            self.client.upload_file(
                str(local_path),
                self.bucket,
                key,
                ExtraArgs={"Metadata": {"sha256": sha256, "source": "photobackup"}},
            )
            if not self.object_matches(key, size):
                raise S3SyncError(f"S3 size check failed after upload: {key}")
            return key
        except S3SyncError:
            raise
        except Exception as exc:
            raise S3SyncError(f"S3 upload failed for {key}: {exc}") from exc


def load_s3_mirror(path: Path) -> S3Mirror | None:
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"could not read S3 config {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise RuntimeError(f"S3 config {path} must contain a JSON object")

    endpoint = str(data.get("endpoint", "")).strip()
    bucket = str(data.get("bucket", "")).strip()
    access_key = str(data.get("access_key", "")).strip()
    secret_key = str(data.get("secret_key", "")).strip()
    prefix = str(data.get("prefix", "")).strip()
    region = str(data.get("region", "us-east-1")).strip() or "us-east-1"
    if not endpoint or not bucket or not access_key or not secret_key:
        raise RuntimeError(
            "S3 config needs endpoint, bucket, access_key and secret_key"
        )
    return S3Mirror(
        endpoint=endpoint,
        access_key=access_key,
        secret_key=secret_key,
        bucket=bucket,
        prefix=prefix,
        region=region,
    )


class ServerConfig:
    def __init__(self, archive: Path, token: str, s3: S3Mirror | None = None):
        self.archive = archive.expanduser().resolve()
        self.library = self.archive / "library"
        self.state_dir = self.archive / "_server"
        self.incoming = self.state_dir / "incoming"
        self.db_path = self.state_dir / "photo_backup.sqlite3"
        self.token = token
        self.s3 = s3
        self.write_lock = threading.Lock()

    def prepare(self) -> None:
        self.library.mkdir(parents=True, exist_ok=True)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.incoming.mkdir(parents=True, exist_ok=True)
        conn = self.connect()
        try:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS uploads (
                    upload_key TEXT PRIMARY KEY,
                    device_id TEXT NOT NULL DEFAULT '',
                    asset_id TEXT NOT NULL DEFAULT '',
                    filename TEXT NOT NULL,
                    resource_kind TEXT NOT NULL DEFAULT '',
                    created_at REAL,
                    sha256 TEXT NOT NULL,
                    stored_path TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    received_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_uploads_sha256 ON uploads (sha256)"
            )
            conn.commit()
        finally:
            conn.close()

        if self.s3 is not None:
            self.s3.ensure_ready()
            self.pull_from_s3()
            self.backfill_s3()

    def connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=30.0)
        conn.row_factory = sqlite3.Row
        return conn

    def pull_from_s3(self, quiet_if_unchanged: bool = False) -> None:
        """Restore objects that exist in MinIO but are missing or different locally."""
        if self.s3 is None:
            return

        prefix = f"{self.s3.prefix}/" if self.s3.prefix else ""
        checked = 0
        downloaded = 0
        failed = 0
        try:
            paginator = self.s3.client.get_paginator("list_objects_v2")
            pages = paginator.paginate(Bucket=self.s3.bucket, Prefix=prefix)
            for page in pages:
                for obj in page.get("Contents", []):
                    key = str(obj.get("Key", ""))
                    size = int(obj.get("Size", 0))
                    if not key or key.endswith("/") or (prefix and not key.startswith(prefix)):
                        continue
                    relative = key[len(prefix):] if prefix else key
                    if not relative:
                        continue
                    local = self.safe_archive_path("library/" + relative)
                    if local is None:
                        print(f"S3 pull skipped unsafe object key: {key}", file=sys.stderr)
                        failed += 1
                        continue
                    checked += 1
                    try:
                        if local.is_file() and local.stat().st_size == size:
                            continue
                    except OSError:
                        pass
                    local.parent.mkdir(parents=True, exist_ok=True)
                    temp_path = self.incoming / f"s3pull-{uuid.uuid4().hex}.part"
                    try:
                        self.s3.client.download_file(self.s3.bucket, key, str(temp_path))
                        if temp_path.stat().st_size != size:
                            raise S3SyncError(f"size mismatch after download: {key}")
                        os.replace(temp_path, local)
                        downloaded += 1
                    except Exception as exc:
                        unlink_quiet(temp_path)
                        failed += 1
                        print(f"S3 pull failed for {key}: {exc}", file=sys.stderr)
        except S3SyncError:
            raise
        except Exception as exc:
            raise S3SyncError(f"S3 pull failed while listing {prefix}: {exc}") from exc

        if checked and (downloaded or failed or not quiet_if_unchanged):
            print(
                f"S3 pull checked {checked} object(s), restored {downloaded}, failed {failed}."
            )

    def backfill_s3(self) -> None:
        """Mirror every local archive row that is missing or partial in S3.

        Reconcile all rows on startup instead of trusting a completion marker:
        objects can disappear from S3 while the local archive stays intact, and
        local-only uploads can accumulate while MinIO is unavailable.
        """
        if self.s3 is None:
            return

        prefix = f"{self.s3.prefix}/" if self.s3.prefix else ""
        remote_sizes: dict[str, int] = {}
        try:
            paginator = self.s3.client.get_paginator("list_objects_v2")
            for page in paginator.paginate(Bucket=self.s3.bucket, Prefix=prefix):
                for obj in page.get("Contents", []):
                    key = str(obj.get("Key", ""))
                    if not key or key.endswith("/"):
                        continue
                    remote_sizes[key] = int(obj.get("Size", 0))
        except Exception as exc:
            raise S3SyncError(f"S3 backfill failed while listing {prefix}: {exc}") from exc

        with self.write_lock:
            conn = self.connect()
            try:
                rows = conn.execute(
                    "SELECT sha256, stored_path, size FROM uploads ORDER BY received_at"
                ).fetchall()
            finally:
                conn.close()

        seen: set[str] = set()
        checked = 0
        uploaded = 0
        failed = 0
        for row in rows:
            relative_path = str(row["stored_path"])
            if relative_path in seen:
                continue
            seen.add(relative_path)
            size = int(row["size"])
            local = self.safe_archive_path(relative_path)
            if local is None or not local.is_file():
                print(f"S3 backfill missing local file: {relative_path}", file=sys.stderr)
                continue
            key = self.s3.key_for(relative_path)
            if remote_sizes.get(key) == size:
                continue
            checked += 1
            try:
                self.s3.mirror_file(local, relative_path, size, str(row["sha256"]))
                uploaded += 1
            except S3SyncError as exc:
                failed += 1
                print(f"S3 backfill failed for {relative_path}: {exc}", file=sys.stderr)

        print(
            f"S3 backfill checked {checked} missing object(s), "
            f"uploaded {uploaded}, failed {failed}."
        )

    def safe_archive_path(self, relative_path: str) -> Path | None:
        """Resolve a DB-stored path and refuse anything outside the archive."""
        try:
            candidate = (self.archive / relative_path).resolve()
            candidate.relative_to(self.archive)
        except (OSError, ValueError):
            return None
        return candidate

    def new_stored_path(self, created_at: float | None, filename: str, sha256: str) -> tuple[Path, Path]:
        try:
            timestamp = float(created_at or 0)
            if timestamp <= 0:
                raise ValueError
            moment = datetime.fromtimestamp(timestamp)
        except (TypeError, ValueError, OSError, OverflowError):
            moment = datetime.now()

        folder = self.library / f"{moment:%Y}" / f"{moment:%m}"
        safe_name = sanitize_filename(filename, sha256)
        # The full content hash makes the filename unique for practical purposes.
        archive_name = f"{moment:%Y%m%d-%H%M%S}_{sha256}_{safe_name}"
        relative = folder.relative_to(self.archive) / archive_name
        return relative, self.archive / relative

    def store_upload(
        self,
        meta: dict[str, Any],
        temp_path: Path,
        sha256: str,
        size: int,
    ) -> dict[str, Any]:
        """Deduplicate, move the temp file into the library, and record metadata."""
        with self.write_lock:
            conn = self.connect()
            try:
                existing = conn.execute(
                    """
                    SELECT stored_path, size
                    FROM uploads
                    WHERE sha256 = ?
                    ORDER BY received_at
                    LIMIT 1
                    """,
                    (sha256,),
                ).fetchone()

                duplicate = False
                relative_path: str | None = None
                local_path: Path | None = None

                if existing is not None:
                    existing_abs = self.safe_archive_path(str(existing["stored_path"]))
                    if (
                        existing_abs is not None
                        and existing_abs.is_file()
                        and existing_abs.stat().st_size == int(existing["size"])
                    ):
                        relative_path = str(existing["stored_path"])
                        local_path = existing_abs
                        duplicate = True
                        unlink_quiet(temp_path)

                if relative_path is None:
                    relative, final_path = self.new_stored_path(
                        meta.get("createdAt"), meta["filename"], sha256
                    )
                    final_path.parent.mkdir(parents=True, exist_ok=True)
                    os.replace(temp_path, final_path)
                    relative_path = relative.as_posix()
                    local_path = final_path

                conn.execute(
                    """
                    INSERT INTO uploads (
                        upload_key, device_id, asset_id, filename, resource_kind,
                        created_at, sha256, stored_path, size, received_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(upload_key) DO UPDATE SET
                        device_id = excluded.device_id,
                        asset_id = excluded.asset_id,
                        filename = excluded.filename,
                        resource_kind = excluded.resource_kind,
                        created_at = excluded.created_at,
                        sha256 = excluded.sha256,
                        stored_path = excluded.stored_path,
                        size = excluded.size,
                        received_at = excluded.received_at
                    """,
                    (
                        meta["uploadKey"],
                        meta["deviceId"],
                        meta["assetId"],
                        meta["filename"],
                        meta["resourceKind"],
                        meta.get("createdAt"),
                        sha256,
                        relative_path,
                        size,
                        now_iso(),
                    ),
                )
                conn.commit()

                s3_key: str | None = None
                if self.s3 is not None:
                    if local_path is None or relative_path is None:
                        raise S3SyncError("local archive path missing after store")
                    s3_key = self.s3.mirror_file(local_path, relative_path, size, sha256)

                result = {
                    "status": "ok",
                    "sha256": sha256,
                    "duplicate": duplicate,
                    "uploadKey": meta["uploadKey"],
                    "storedPath": relative_path,
                    "size": size,
                }
                if s3_key is not None:
                    result["s3Key"] = s3_key
                return result
            except Exception:
                conn.rollback()
                raise
            finally:
                conn.close()

    def verify_keys(self, keys: list[str]) -> list[str]:
        missing: list[str] = []
        seen: set[str] = set()
        s3_cache: dict[tuple[str, int], bool] = {}
        with self.write_lock:
            conn = self.connect()
            try:
                for key in keys:
                    if key in seen:
                        continue
                    seen.add(key)
                    row = conn.execute(
                        "SELECT stored_path, size FROM uploads WHERE upload_key = ?",
                        (key,),
                    ).fetchone()
                    if row is None:
                        missing.append(key)
                        continue
                    path = self.safe_archive_path(str(row["stored_path"]))
                    if path is None or not path.is_file():
                        missing.append(key)
                        continue
                    try:
                        actual_size = path.stat().st_size
                    except OSError:
                        missing.append(key)
                        continue
                    if actual_size != int(row["size"]):
                        missing.append(key)
                        continue
                    if self.s3 is not None:
                        s3_key = self.s3.key_for(str(row["stored_path"]))
                        cache_key = (s3_key, actual_size)
                        if cache_key not in s3_cache:
                            s3_cache[cache_key] = self.s3.object_matches(s3_key, actual_size)
                        if not s3_cache[cache_key]:
                            missing.append(key)
            finally:
                conn.close()
        return missing


class PhotoBackupServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], config: ServerConfig):
        self.config = config
        super().__init__(server_address, PhotoBackupHandler)


class PhotoBackupHandler(BaseHTTPRequestHandler):
    server: PhotoBackupServer
    protocol_version = "HTTP/1.1"
    server_version = f"PhotoBackup/{VERSION}"
    sys_version = ""

    # ----------------------------- infrastructure -----------------------------

    def log_message(self, fmt: str, *args: Any) -> None:
        timestamp = datetime.now().strftime("%H:%M:%S")
        sys.stderr.write(f"[{timestamp}] {self.address_string()} {fmt % args}\n")

    def send_json(self, status: int, payload: dict[str, Any], close: bool = False) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def require_auth(self) -> bool:
        header = self.headers.get("Authorization", "")
        prefix = "Bearer "
        provided = header[len(prefix):].strip() if header.startswith(prefix) else ""
        if provided and hmac.compare_digest(provided, self.server.config.token):
            return True
        self.send_json(401, {"error": "unauthorized"}, close=True)
        return False

    def path_only(self) -> str:
        path = urlsplit(self.path).path
        if len(path) > 1 and path.endswith("/"):
            path = path[:-1]
        return path

    def read_json_body(self) -> dict[str, Any] | None:
        length_header = self.headers.get("Content-Length")
        if length_header is None:
            self.send_json(411, {"error": "Content-Length required"}, close=True)
            return None
        try:
            length = int(length_header)
        except ValueError:
            self.send_json(400, {"error": "invalid Content-Length"}, close=True)
            return None
        if length <= 0:
            self.send_json(400, {"error": "empty JSON body"}, close=True)
            return None
        if length > MAX_JSON_BODY:
            self.send_json(413, {"error": "JSON body too large"}, close=True)
            return None
        raw = self.rfile.read(length)
        if len(raw) != length:
            self.send_json(400, {"error": "incomplete request body"}, close=True)
            return None
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.send_json(400, {"error": "invalid JSON"}, close=True)
            return None
        if not isinstance(data, dict):
            self.send_json(400, {"error": "JSON object expected"}, close=True)
            return None
        return data

    def parse_upload_meta(self) -> dict[str, Any] | None:
        raw_header = self.headers.get("X-Photo-Meta")
        if not raw_header:
            self.send_json(400, {"error": "X-Photo-Meta header required"}, close=True)
            return None
        if len(raw_header) > MAX_META_HEADER:
            self.send_json(400, {"error": "X-Photo-Meta header too large"}, close=True)
            return None
        try:
            decoded = base64.b64decode(raw_header.encode("ascii"), validate=True)
            meta = json.loads(decoded.decode("utf-8"))
        except (UnicodeEncodeError, UnicodeDecodeError, binascii.Error, json.JSONDecodeError):
            self.send_json(400, {"error": "invalid X-Photo-Meta header"}, close=True)
            return None
        if not isinstance(meta, dict):
            self.send_json(400, {"error": "X-Photo-Meta must contain a JSON object"}, close=True)
            return None

        upload_key = meta.get("uploadKey")
        asset_id = meta.get("assetId", "")
        device_id = meta.get("deviceId", "")
        filename = meta.get("filename")
        resource_kind = meta.get("resourceKind", "")
        created_at = meta.get("createdAt")

        if not isinstance(upload_key, str) or not upload_key.strip():
            self.send_json(400, {"error": "uploadKey is required"}, close=True)
            return None
        if len(upload_key) > MAX_UPLOAD_KEY_LENGTH:
            self.send_json(400, {"error": "uploadKey is too long"}, close=True)
            return None
        if not isinstance(filename, str) or not filename.strip():
            self.send_json(400, {"error": "filename is required"}, close=True)
            return None
        if len(filename) > MAX_FILENAME_LENGTH:
            self.send_json(400, {"error": "filename is too long"}, close=True)
            return None
        if not isinstance(asset_id, str) or not isinstance(device_id, str):
            self.send_json(400, {"error": "assetId and deviceId must be strings"}, close=True)
            return None
        if not isinstance(resource_kind, str):
            resource_kind = str(resource_kind)
        if not isinstance(created_at, (int, float)):
            created_at = None

        return {
            "uploadKey": upload_key.strip(),
            "assetId": asset_id[:512],
            "deviceId": device_id[:128],
            "filename": filename,
            "resourceKind": resource_kind[:32],
            "createdAt": created_at,
        }

    # ----------------------------------- GET -----------------------------------

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path_only()
        if path == "/api/v1/health":
            self.send_json(
                200,
                {
                    "ok": True,
                    "version": VERSION,
                    "s3": self.server.config.s3 is not None,
                },
            )
            return
        if path == "/":
            self.send_json(
                200,
                {
                    "service": "photo-backup-server",
                    "version": VERSION,
                    "s3": self.server.config.s3 is not None,
                },
            )
            return
        self.send_json(404, {"error": "not found"})

    # ----------------------------------- POST ----------------------------------

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path_only()
        if path == "/api/v1/upload":
            if not self.require_auth():
                return
            self.handle_upload()
            return
        if path == "/api/v1/verify":
            if not self.require_auth():
                return
            self.handle_verify()
            return
        self.send_json(404, {"error": "not found"}, close=True)

    def handle_upload(self) -> None:
        config = self.server.config
        meta = self.parse_upload_meta()
        if meta is None:
            return

        length_header = self.headers.get("Content-Length")
        if length_header is None:
            self.send_json(411, {"error": "Content-Length required"}, close=True)
            return
        try:
            content_length = int(length_header)
        except ValueError:
            self.send_json(400, {"error": "invalid Content-Length"}, close=True)
            return
        if content_length < 0:
            self.send_json(400, {"error": "invalid Content-Length"}, close=True)
            return

        temp_path = config.incoming / f"{uuid.uuid4().hex}.part"
        digest = hashlib.sha256()
        received = 0

        try:
            with temp_path.open("wb") as output:
                remaining = content_length
                while remaining > 0:
                    chunk = self.rfile.read(min(CHUNK_SIZE, remaining))
                    if not chunk:
                        raise ConnectionError("client closed the connection before the body finished")
                    output.write(chunk)
                    digest.update(chunk)
                    received += len(chunk)
                    remaining -= len(chunk)
                output.flush()
                os.fsync(output.fileno())
        except (OSError, ConnectionError) as exc:
            unlink_quiet(temp_path)
            self.close_connection = True
            try:
                self.send_json(500, {"error": f"upload failed: {exc}"}, close=True)
            except OSError:
                pass
            return

        sha256 = digest.hexdigest()
        try:
            result = config.store_upload(meta, temp_path, sha256, received)
        except S3SyncError as exc:
            unlink_quiet(temp_path)
            self.log_error("S3 mirror failed: %s", exc)
            self.send_json(503, {"error": "S3 mirror failed"}, close=True)
            return
        except Exception as exc:  # keep the server alive and report the failure
            unlink_quiet(temp_path)
            self.log_error("could not store upload: %s", exc)
            self.send_json(500, {"error": "could not store upload"}, close=True)
            return

        self.send_json(201 if not result["duplicate"] else 200, result)

    def handle_verify(self) -> None:
        payload = self.read_json_body()
        if payload is None:
            return
        keys = payload.get("keys")
        if not isinstance(keys, list) or not all(isinstance(key, str) for key in keys):
            self.send_json(400, {"error": "keys must be an array of strings"}, close=True)
            return
        if len(keys) > 50000:
            self.send_json(413, {"error": "too many keys"}, close=True)
            return
        try:
            missing = self.server.config.verify_keys(keys)
        except Exception as exc:
            self.log_error("verification failed: %s", exc)
            self.send_json(503, {"error": "storage verification failed"}, close=True)
            return
        self.send_json(200, {"missing": missing})


def s3_pull_loop(config: ServerConfig, interval: float, stop_event: threading.Event) -> None:
    """Keep pulling MinIO direct uploads into the local archive while running."""
    while not stop_event.wait(interval):
        try:
            config.pull_from_s3(quiet_if_unchanged=True)
        except Exception as exc:
            print(f"Periodic S3 pull failed: {exc}", file=sys.stderr)


def load_token(token_file: Path, explicit: str | None) -> tuple[str, bool]:
    if explicit and explicit.strip():
        return explicit.strip(), False
    token_file.parent.mkdir(parents=True, exist_ok=True)
    if token_file.exists():
        token = token_file.read_text(encoding="utf-8").strip()
        if token:
            return token, False
    token = secrets.token_urlsafe(32)
    token_file.write_text(token + "\n", encoding="utf-8")
    return token, True


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Self-hosted iPhone photo backup server")
    parser.add_argument(
        "--archive",
        default=os.environ.get("PHOTO_BACKUP_ARCHIVE", DEFAULT_ARCHIVE),
        help="archive root (default: D:\\iPhoneArchive)",
    )
    parser.add_argument("--host", default="0.0.0.0", help="bind address (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8787, help="TCP port (default: 8787)")
    parser.add_argument(
        "--token",
        default=os.environ.get("PHOTO_BACKUP_TOKEN"),
        help="API token; defaults to PHOTO_BACKUP_TOKEN or <archive>/_server/token.txt",
    )
    parser.add_argument(
        "--token-file",
        help="token file path (default: <archive>/_server/token.txt)",
    )
    parser.add_argument(
        "--s3-config",
        help="MinIO/S3 JSON config (default: <archive>/_server/minio.json)",
    )
    parser.add_argument(
        "--sync-interval",
        type=int,
        default=300,
        help="seconds between MinIO-to-local pulls; 0 disables (default: 300)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    archive = Path(args.archive).expanduser()
    token_file = (
        Path(args.token_file).expanduser()
        if args.token_file
        else archive / "_server" / "token.txt"
    )
    token, created = load_token(token_file, args.token)
    if len(token) < 16:
        print("The API token is too short; use at least 16 characters.", file=sys.stderr)
        return 2

    s3_config_path = (
        Path(args.s3_config).expanduser()
        if args.s3_config
        else archive / "_server" / "minio.json"
    )
    try:
        s3 = load_s3_mirror(s3_config_path)
        config = ServerConfig(archive, token, s3=s3)
        config.prepare()
    except Exception as exc:
        print(f"Server initialization failed: {exc}", file=sys.stderr)
        return 1

    try:
        server = PhotoBackupServer((args.host, args.port), config)
    except OSError as exc:
        print(f"Could not listen on {args.host}:{args.port}: {exc}", file=sys.stderr)
        return 1

    print(f"Photo backup server v{VERSION}")
    print(f"Archive: {config.archive}")
    print(f"Token file: {token_file}")
    if config.s3 is not None:
        print(
            f"S3 mirror: {config.s3.endpoint} bucket={config.s3.bucket} "
            f"prefix={config.s3.prefix or '(root)'}"
        )
    else:
        print("S3 mirror: disabled")
    if created:
        print(f"New API token: {token}")
    elif args.token:
        print("API token: supplied on the command line / environment")
    else:
        print("API token: read from the token file above")

    if args.host in ("0.0.0.0", "::"):
        ips = local_ipv4_addresses()
        if ips:
            for ip in ips:
                print(f"Server URL: http://{ip}:{args.port}")
        else:
            print(f"Server URL: http://<PC-IP>:{args.port}")
    else:
        print(f"Server URL: http://{args.host}:{args.port}")

    sync_stop = threading.Event()
    if config.s3 is not None and args.sync_interval > 0:
        print(f"S3 periodic pull: every {args.sync_interval}s")
        threading.Thread(
            target=s3_pull_loop,
            args=(config, float(args.sync_interval), sync_stop),
            name="s3-pull",
            daemon=True,
        ).start()

    print("Press Ctrl+C to stop.")
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        print("\nStopping server...")
    finally:
        sync_stop.set()
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
