#!/usr/bin/env python3
"""Local web gallery for the MinIO photo backup bucket.

Run on the Windows PC when you want to browse the bucket. It never deletes
objects. Selected items can be copied into the local archive or downloaded as
a ZIP through the browser.

    python minio_gallery.py --config D:\\iPhoneArchive\\_server\\minio.json

Dependencies: boto3, Pillow, pillow-heif, imageio-ffmpeg.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
import webbrowser
import zipfile
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qs, urlsplit

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError
from PIL import Image, ImageOps

try:
    import pillow_heif

    pillow_heif.register_heif_opener()
except Exception:
    pillow_heif = None

try:
    import imageio_ffmpeg
except Exception:
    imageio_ffmpeg = None

APP_VERSION = "1.0.0"
DEFAULT_CONFIG = r"D:\iPhoneArchive\_server\minio.json"
DEFAULT_LOCAL_DIR = r"D:\iPhoneArchive\library"
DEFAULT_CACHE_DIR = "cache"
CHUNK_SIZE = 1024 * 1024

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".webp", ".bmp", ".tif", ".tiff"}
VIDEO_EXTS = {".mov", ".mp4", ".m4v", ".avi", ".mkv", ".3gp", ".webm"}
WRITE_FLAGS = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def iso_now() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def unlink_quiet(path: Path | None) -> None:
    if path is None:
        return
    try:
        path.unlink()
    except OSError:
        pass


class GalleryConfig:
    def __init__(
        self,
        config_path: Path,
        local_dir: Path,
        cache_dir: Path,
        web_dir: Path,
        allow_refresh: bool = True,
    ):
        self.allow_refresh = allow_refresh
        config = json.loads(config_path.read_text(encoding="utf-8"))
        self.endpoint = str(config["endpoint"]).rstrip("/")
        self.bucket = str(config["bucket"])
        self.prefix = str(config.get("prefix", "")).strip("/")
        self.region = str(config.get("region", "us-east-1"))
        self.access_key = str(config["access_key"])
        self.secret_key = str(config["secret_key"])
        self.local_dir = local_dir.expanduser().resolve()
        self.cache_dir = cache_dir.expanduser().resolve()
        self.web_dir = web_dir.expanduser().resolve()
        self.thumbs_dir = self.cache_dir / "thumbs"
        self.previews_dir = self.cache_dir / "previews"
        self.videos_dir = self.cache_dir / "videos"
        self.zips_dir = self.cache_dir / "zips"
        for directory in (self.local_dir, self.thumbs_dir, self.previews_dir, self.videos_dir, self.zips_dir):
            directory.mkdir(parents=True, exist_ok=True)
        self.client = boto3.client(
            "s3",
            endpoint_url=self.endpoint,
            aws_access_key_id=self.access_key,
            aws_secret_access_key=self.secret_key,
            region_name=self.region,
            config=Config(
                signature_version="s3v4",
                s3={"addressing_style": "path"},
                connect_timeout=5,
                read_timeout=120,
                retries={"max_attempts": 3, "mode": "standard"},
            ),
        )
        self.list_client = boto3.client(
            "s3",
            endpoint_url=self.endpoint,
            aws_access_key_id=self.access_key,
            aws_secret_access_key=self.secret_key,
            region_name=self.region,
            config=Config(
                signature_version="s3v4",
                s3={"addressing_style": "path"},
                connect_timeout=5,
                read_timeout=240,
                retries={"max_attempts": 1, "mode": "standard"},
            ),
        )
        self.ffmpeg = imageio_ffmpeg.get_ffmpeg_exe() if imageio_ffmpeg else None

        self.items_cache_path = self.cache_dir / "items.json"
        self.media_semaphore = threading.BoundedSemaphore(4)
        self._items_lock = threading.RLock()
        self._items_loaded = False
        self._items_memory: list[dict[str, Any]] = []
        self._items_complete = False
        self._items_source = "none"
        self._items_updated = 0.0
        self._items_refreshing = False
        self._items_refresh_error = ""

    @property
    def s3_prefix(self) -> str:
        return f"{self.prefix}/" if self.prefix else ""

    def key_to_relative(self, key: str) -> str | None:
        key = key.lstrip("/")
        if self.prefix:
            base = self.prefix + "/"
            if not key.startswith(base):
                return None
            relative = key[len(base):]
        else:
            relative = key
        if not relative:
            return None
        parts = relative.split("/")
        if any(part in ("", ".", "..") for part in parts):
            return None
        return relative

    def object_key(self, key: str) -> bool:
        return self.key_to_relative(key) is not None

    def local_target(self, relative: str) -> Path | None:
        try:
            target = (self.local_dir / relative).resolve()
            target.relative_to(self.local_dir)
        except (OSError, ValueError):
            return None
        return target

    def _local_source(self, key: str) -> Path | None:
        relative = self.key_to_relative(key)
        if relative is None:
            return None
        target = self.local_target(relative)
        if target is not None and target.is_file():
            return target
        return None

    def cache_file(self, directory: Path, key: str, suffix: str) -> Path:
        name = hashlib.sha1(key.encode("utf-8")).hexdigest() + suffix
        return directory / name

    @staticmethod
    def media_kind(key: str) -> str | None:
        suffix = Path(key).suffix.lower()
        if suffix in IMAGE_EXTS:
            return "image"
        if suffix in VIDEO_EXTS:
            return "video"
        return None

    def presigned_url(self, key: str, expires: int = 3600) -> str:
        return self.client.generate_presigned_url(
            "get_object",
            Params={"Bucket": self.bucket, "Key": key},
            ExpiresIn=expires,
        )

    # ------------------------------ object listing ------------------------------

    @staticmethod
    def _date_label(relative: str, last_modified: Any = None) -> str:
        match = re.match(r"^(\d{4})/(\d{2})/", relative)
        if match:
            return f"{match.group(1)}-{match.group(2)}"
        if isinstance(last_modified, datetime):
            return last_modified.strftime("%Y-%m")
        if isinstance(last_modified, str) and len(last_modified) >= 7:
            return last_modified[:7]
        return ""

    def _item_from_object(self, obj: dict[str, Any]) -> dict[str, Any] | None:
        key = str(obj.get("Key", ""))
        if key.endswith("/"):
            return None
        relative = self.key_to_relative(key)
        if relative is None:
            return None
        kind = self.media_kind(relative)
        if kind is None:
            return None
        last_modified = obj.get("LastModified")
        return {
            "key": key,
            "relative": relative,
            "name": relative.rsplit("/", 1)[-1],
            "kind": kind,
            "size": int(obj.get("Size", 0)),
            "date": self._date_label(relative, last_modified),
            "lastModified": last_modified.isoformat() if isinstance(last_modified, datetime) else str(last_modified or ""),
        }

    def list_items(self) -> list[dict[str, Any]]:
        """List the bucket directly. Slow on large/HDD-backed buckets; prefer cache."""
        items: list[dict[str, Any]] = []
        paginator = self.list_client.get_paginator("list_objects_v2")
        for page in paginator.paginate(Bucket=self.bucket, Prefix=self.s3_prefix):
            for obj in page.get("Contents", []):
                item = self._item_from_object(obj)
                if item is not None:
                    items.append(item)
        items.sort(key=lambda item: item["key"], reverse=True)
        return items

    def list_local_items(self) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        for path in self.local_dir.rglob("*"):
            if not path.is_file():
                continue
            try:
                relative = path.relative_to(self.local_dir).as_posix()
            except ValueError:
                continue
            kind = self.media_kind(relative)
            if kind is None:
                continue
            key = f"{self.prefix}/{relative}" if self.prefix else relative
            try:
                stat = path.stat()
            except OSError:
                continue
            modified = datetime.fromtimestamp(stat.st_mtime).astimezone()
            items.append(
                {
                    "key": key,
                    "relative": relative,
                    "name": path.name,
                    "kind": kind,
                    "size": int(stat.st_size),
                    "date": self._date_label(relative, modified),
                    "lastModified": modified.isoformat(timespec="seconds"),
                }
            )
        items.sort(key=lambda item: item["key"], reverse=True)
        return items

    def _load_items_cache_locked(self) -> None:
        if self._items_loaded:
            return
        self._items_loaded = True
        if not self.items_cache_path.is_file():
            return
        try:
            payload = json.loads(self.items_cache_path.read_text(encoding="utf-8"))
            if isinstance(payload, dict):
                items = payload.get("items", [])
                if isinstance(items, list):
                    self._items_memory = [
                        item for item in items if isinstance(item, dict) and item.get("key")
                    ]
                self._items_complete = bool(payload.get("complete", False))
                self._items_source = str(payload.get("source", "cache"))
                self._items_updated = float(payload.get("updatedAtTs", 0.0) or 0.0)
        except Exception:
            self._items_memory = []
            self._items_complete = False

    def _save_items_cache_locked(
        self,
        items: list[dict[str, Any]],
        complete: bool,
        source: str,
    ) -> None:
        self._items_memory = items
        self._items_complete = complete
        self._items_source = source
        self._items_updated = time.time()
        directory = self.items_cache_path.parent
        directory.mkdir(parents=True, exist_ok=True)
        temp_path = self.items_cache_path.with_name(
            self.items_cache_path.name + f".{uuid.uuid4().hex}.tmp"
        )
        payload = {
            "items": items,
            "complete": complete,
            "source": source,
            "updatedAt": iso_now(),
            "updatedAtTs": self._items_updated,
        }
        try:
            temp_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            os.replace(temp_path, self.items_cache_path)
        finally:
            unlink_quiet(temp_path)

    @staticmethod
    def _merge_item_maps(*groups: list[dict[str, Any]]) -> list[dict[str, Any]]:
        merged: dict[str, dict[str, Any]] = {}
        for group in groups:
            for item in group:
                key = item.get("key")
                if isinstance(key, str) and key:
                    merged[key] = item
        return sorted(merged.values(), key=lambda item: item["key"], reverse=True)

    def _snapshot_state_locked(self) -> dict[str, Any]:
        updated = (
            datetime.fromtimestamp(self._items_updated).astimezone().isoformat(timespec="seconds")
            if self._items_updated
            else ""
        )
        return {
            "complete": self._items_complete,
            "source": self._items_source,
            "refreshing": self._items_refreshing,
            "error": self._items_refresh_error,
            "updatedAt": updated,
        }

    def get_items_snapshot(self, refresh: bool = False) -> tuple[list[dict[str, Any]], dict[str, Any]]:
        with self._items_lock:
            self._load_items_cache_locked()
            items = self._items_memory
            if not items:
                local_items = self.list_local_items()
                if local_items:
                    self._save_items_cache_locked(local_items, complete=False, source="local")
                    items = self._items_memory
            should_refresh = (
                refresh
                or not self._items_complete
                or (self._items_updated > 0 and time.time() - self._items_updated > 600)
            )
            if should_refresh and self.allow_refresh and not self._items_refreshing:
                self._items_refreshing = True
                self._items_refresh_error = ""
                threading.Thread(target=self._refresh_items_worker, daemon=True).start()
            return list(items), self._snapshot_state_locked()

    def _refresh_items_worker(self) -> None:
        error = ""
        local_items: list[dict[str, Any]] = []
        try:
            local_items = self.list_local_items()
            progress_state = {"last_write": 0.0}

            def on_page(partial: list[dict[str, Any]]) -> None:
                now = time.time()
                if now - progress_state["last_write"] < 15:
                    return
                progress_state["last_write"] = now
                merged = self._merge_item_maps(local_items, partial)
                with self._items_lock:
                    self._save_items_cache_locked(merged, complete=False, source="local+minio")

            items = self._crawl_items(on_page)
            with self._items_lock:
                self._save_items_cache_locked(items, complete=True, source="minio")
                self._items_refresh_error = ""
        except Exception as exc:
            error = str(exc)
            with self._items_lock:
                if local_items and not self._items_memory:
                    self._save_items_cache_locked(local_items, complete=False, source="local")
                self._items_refresh_error = error
        finally:
            with self._items_lock:
                self._items_refreshing = False
                if error:
                    self._items_refresh_error = error
                    self._items_updated = time.time()

    def _crawl_items(
        self,
        on_page: Callable[[list[dict[str, Any]]], None] | None = None,
    ) -> list[dict[str, Any]]:
        token: str | None = None
        items: list[dict[str, Any]] = []
        pages = 0
        while True:
            kwargs: dict[str, Any] = {
                "Bucket": self.bucket,
                "Prefix": self.s3_prefix,
                "MaxKeys": 1000,
            }
            if token:
                kwargs["ContinuationToken"] = token
            response = None
            last_error: Exception | None = None
            for attempt in range(3):
                try:
                    response = self.list_client.list_objects_v2(**kwargs)
                    break
                except Exception as exc:
                    last_error = exc
                    time.sleep(2 + attempt * 3)
            if response is None:
                raise RuntimeError(f"MinIO list failed after retries: {last_error}")
            for obj in response.get("Contents", []):
                item = self._item_from_object(obj)
                if item is not None:
                    items.append(item)
            pages += 1
            if on_page is not None:
                on_page(items)
            if not response.get("IsTruncated"):
                break
            next_token = response.get("NextContinuationToken")
            if not next_token:
                break
            token = str(next_token)
            if pages >= 200:
                break
        items.sort(key=lambda item: item["key"], reverse=True)
        return items

    # ------------------------------- image caching ------------------------------

    def ensure_image(self, key: str, target: Path, max_side: int, quality: int = 86) -> None:
        if target.is_file():
            return
        local_source = self._local_source(key)
        if local_source is not None:
            payload = local_source.read_bytes()
        else:
            response = self.client.get_object(Bucket=self.bucket, Key=key)
            payload = response["Body"].read()
        target.parent.mkdir(parents=True, exist_ok=True)
        temp_path = target.with_name(target.name + f".{uuid.uuid4().hex}.tmp")
        try:
            with Image.open(io.BytesIO(payload)) as image:
                try:
                    image = ImageOps.exif_transpose(image)
                except Exception:
                    pass
                image.thumbnail((max_side, max_side))
                if image.mode not in ("RGB", "L"):
                    image = image.convert("RGB")
                image.save(temp_path, format="JPEG", quality=quality, optimize=True)
            os.replace(temp_path, target)
        finally:
            unlink_quiet(temp_path)

    # ------------------------------- video caching ------------------------------

    def _run_ffmpeg(self, args: list[str], timeout: int) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes] | None:
        if not self.ffmpeg:
            return None
        command = [self.ffmpeg, "-hide_banner", "-loglevel", "error"] + args
        try:
            return subprocess.run(
                command,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
                creationflags=WRITE_FLAGS,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None

    def ensure_video_thumb(self, key: str, target: Path) -> None:
        if target.is_file():
            return
        if not self.ffmpeg:
            raise RuntimeError("未找到 ffmpeg（imageio-ffmpeg 未安装）")
        target.parent.mkdir(parents=True, exist_ok=True)

        local_source = self._local_source(key)
        source = str(local_source) if local_source is not None else self.presigned_url(key, expires=1800)
        for seek in ("1", "0"):
            completed = self._run_ffmpeg(
                [
                    "-ss", seek,
                    "-i", source,
                    "-frames:v", "1",
                    "-vf", "scale=480:-2:force_original_aspect_ratio=decrease",
                    "-q:v", "4",
                    "-f", "image2pipe",
                    "-vcodec", "mjpeg",
                    "pipe:1",
                ],
                timeout=60,
            )
            if completed is not None and completed.returncode == 0 and completed.stdout:
                temp_path = target.with_name(target.name + f".{uuid.uuid4().hex}.tmp")
                try:
                    temp_path.write_bytes(completed.stdout)
                    os.replace(temp_path, target)
                finally:
                    unlink_quiet(temp_path)
                return

        if local_source is not None:
            raise RuntimeError("ffmpeg could not extract a video thumbnail from the local file")

        # Fallback: some builds cannot read HTTP URLs. Download then extract a frame.
        temp_video = self.cache_dir / f"video-src-{uuid.uuid4().hex}.bin"
        temp_image = target.with_name(target.name + f".{uuid.uuid4().hex}.tmp")
        try:
            self.client.download_file(self.bucket, key, str(temp_video))
            for seek in ("1", "0"):
                if temp_image.exists():
                    temp_image.unlink()
                completed = self._run_ffmpeg(
                    [
                        "-ss", seek,
                        "-i", str(temp_video),
                        "-frames:v", "1",
                        "-vf", "scale=480:-2:force_original_aspect_ratio=decrease",
                        "-q:v", "4",
                        "-f", "image2pipe",
                        "-vcodec", "mjpeg",
                        "pipe:1",
                    ],
                    timeout=90,
                )
                if completed is not None and completed.returncode == 0 and completed.stdout:
                    temp_image.write_bytes(completed.stdout)
                    os.replace(temp_image, target)
                    return
            raise RuntimeError("ffmpeg could not extract a video thumbnail")
        finally:
            unlink_quiet(temp_video)
            unlink_quiet(temp_image)

    def ensure_video_preview(self, key: str, target: Path) -> None:
        if target.is_file():
            return
        if not self.ffmpeg:
            raise RuntimeError("未找到 ffmpeg（imageio-ffmpeg 未安装）")
        target.parent.mkdir(parents=True, exist_ok=True)
        temp_path = target.with_name(target.name + f".{uuid.uuid4().hex}.tmp")
        local_source = self._local_source(key)
        source = str(local_source) if local_source is not None else self.presigned_url(key, expires=7200)
        completed = self._run_ffmpeg(
            [
                "-y",
                "-i", source,
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "26",
                "-vf", "scale=1280:-2:force_original_aspect_ratio=decrease",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac",
                "-b:a", "128k",
                "-movflags", "+faststart",
                "-f", "mp4",
                str(temp_path),
            ],
            timeout=900,
        )
        try:
            if completed is None or completed.returncode != 0 or not temp_path.is_file():
                raise RuntimeError("ffmpeg video preview conversion failed")
            os.replace(temp_path, target)
        finally:
            unlink_quiet(temp_path)

    # ------------------------------ local sync / zip -----------------------------

    def sync_keys(self, keys: list[str]) -> dict[str, Any]:
        synced = 0
        skipped = 0
        errors: list[str] = []
        for key in keys:
            relative = self.key_to_relative(key)
            target = self.local_target(relative) if relative else None
            if relative is None or target is None:
                errors.append(f"{key}: key 不在允许的前缀内")
                continue
            temp_path: Path | None = None
            try:
                head = self.client.head_object(Bucket=self.bucket, Key=key)
                size = int(head.get("ContentLength", 0))
                if target.is_file() and target.stat().st_size == size:
                    skipped += 1
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                temp_path = target.with_name(target.name + f".{uuid.uuid4().hex}.part")
                self.client.download_file(self.bucket, key, str(temp_path))
                if temp_path.stat().st_size != size:
                    raise RuntimeError("size mismatch after download")
                os.replace(temp_path, target)
                synced += 1
            except Exception as exc:
                errors.append(f"{key}: {exc}")
                unlink_quiet(temp_path)
        return {"synced": synced, "skipped": skipped, "failed": len(errors), "errors": errors}

    def build_zip(self, keys: list[str]) -> Path | None:
        zips_dir = self.zips_dir
        zips_dir.mkdir(parents=True, exist_ok=True)
        target = zips_dir / f"minio-selection-{datetime.now():%Y%m%d-%H%M%S}-{uuid.uuid4().hex[:6]}.zip"
        count = 0
        with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_STORED) as archive:
            for key in keys:
                relative = self.key_to_relative(key)
                if relative is None:
                    continue
                try:
                    response = self.client.get_object(Bucket=self.bucket, Key=key)
                    with archive.open(relative, "w") as destination:
                        while True:
                            chunk = response["Body"].read(CHUNK_SIZE)
                            if not chunk:
                                break
                            destination.write(chunk)
                    count += 1
                except Exception:
                    continue
        if count == 0:
            unlink_quiet(target)
            return None
        return target


class GalleryServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], config: GalleryConfig):
        self.config = config
        super().__init__(server_address, GalleryHandler)


class GalleryHandler(BaseHTTPRequestHandler):
    server: GalleryServer
    protocol_version = "HTTP/1.1"
    server_version = f"PhotoBackupGallery/{APP_VERSION}"
    sys_version = ""

    def log_message(self, fmt: str, *args: Any) -> None:
        timestamp = datetime.now().strftime("%H:%M:%S")
        sys.stderr.write(f"[{timestamp}] {self.address_string()} {fmt % args}\n")

    # --------------------------------- responses --------------------------------

    def send_json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def send_file(
        self,
        path: Path,
        content_type: str,
        cache_control: str | None = None,
        attachment_name: str | None = None,
    ) -> None:
        if not path.is_file():
            self.send_json(404, {"error": "file not found"})
            return
        size = path.stat().st_size
        start = 0
        end = size - 1
        partial = False
        range_header = self.headers.get("Range")
        if range_header and range_header.startswith("bytes=") and size > 0:
            match = re.match(r"bytes=(\d*)-(\d*)", range_header)
            if match:
                first, last = match.groups()
                if first:
                    start = int(first)
                    end = int(last) if last else size - 1
                elif last:
                    length = int(last)
                    start = max(0, size - length)
                    end = size - 1
                if start > end or start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                end = min(end, size - 1)
                partial = True

        length = end - start + 1
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        if partial:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        if cache_control:
            self.send_header("Cache-Control", cache_control)
        if attachment_name:
            quoted = attachment_name.replace('"', "_")
            self.send_header("Content-Disposition", f'attachment; filename="{quoted}"')
        self.end_headers()
        try:
            with path.open("rb") as handle:
                handle.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = handle.read(min(CHUNK_SIZE, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def read_body(self, limit: int = 4 * 1024 * 1024) -> bytes:
        raw_length = self.headers.get("Content-Length")
        if raw_length is None:
            return b""
        try:
            length = int(raw_length)
        except ValueError:
            return b""
        if length < 0 or length > limit:
            raise ValueError("request body too large")
        return self.rfile.read(length)

    # ---------------------------------- routing ---------------------------------

    def do_GET(self) -> None:  # noqa: N802
        path = urlsplit(self.path).path
        try:
            if path == "/":
                self.send_static("index.html", "text/html; charset=utf-8")
            elif path in ("/app.js", "/style.css"):
                content_type = "application/javascript; charset=utf-8" if path.endswith(".js") else "text/css; charset=utf-8"
                self.send_static(path.lstrip("/"), content_type)
            elif path == "/api/items":
                query = parse_qs(urlsplit(self.path).query)
                refresh = (query.get("refresh") or ["0"])[0].lower() in ("1", "true", "yes")
                items, index_state = self.server.config.get_items_snapshot(refresh=refresh)
                payload = {
                    "items": items,
                    "total": len(items),
                    "generatedAt": iso_now(),
                }
                payload.update(index_state)
                self.send_json(200, payload)
            elif path == "/api/health":
                self.send_json(
                    200,
                    {
                        "ok": True,
                        "version": APP_VERSION,
                        "bucket": self.server.config.bucket,
                        "prefix": self.server.config.prefix,
                        "localDir": str(self.server.config.local_dir),
                    },
                )
            elif path == "/api/thumb":
                self.handle_thumb()
            elif path == "/api/preview":
                self.handle_preview()
            elif path == "/api/video":
                self.handle_video()
            elif path == "/api/raw":
                self.handle_raw()
            elif path == "/favicon.ico":
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()
            else:
                self.send_json(404, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            self.send_json(500, {"error": str(exc)})

    def do_POST(self) -> None:  # noqa: N802
        path = urlsplit(self.path).path
        try:
            if path == "/api/sync":
                self.handle_sync()
            elif path == "/api/download":
                self.handle_download()
            else:
                self.send_json(404, {"error": "not found"})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            self.send_json(500, {"error": str(exc)})

    def send_static(self, name: str, content_type: str) -> None:
        target = (self.server.config.web_dir / name).resolve()
        try:
            target.relative_to(self.server.config.web_dir)
        except ValueError:
            self.send_json(404, {"error": "not found"})
            return
        self.send_file(target, content_type, cache_control="no-cache")

    def claim_key(self) -> tuple[str | None, str | None]:
        query = parse_qs(urlsplit(self.path).query)
        key = (query.get("key") or [""])[0]
        if not key:
            self.send_json(400, {"error": "key is required"})
            return None, None
        if self.server.config.key_to_relative(key) is None:
            self.send_json(400, {"error": "key is outside the configured prefix"})
            return None, None
        return key, self.server.config.media_kind(key)

    def handle_thumb(self) -> None:
        key, kind = self.claim_key()
        if key is None:
            return
        config = self.server.config
        if kind not in ("image", "video"):
            self.send_json(415, {"error": "unsupported media type"})
            return
        target = config.cache_file(config.thumbs_dir, key, ".jpg")
        try:
            if not target.is_file():
                with config.media_semaphore:
                    if not target.is_file():
                        if kind == "image":
                            config.ensure_image(key, target, max_side=480)
                        else:
                            config.ensure_video_thumb(key, target)
        except Exception:
            self.send_json(404, {"error": "thumbnail unavailable"})
            return
        self.send_file(target, "image/jpeg", cache_control="public, max-age=86400")

    def handle_preview(self) -> None:
        key, kind = self.claim_key()
        if key is None:
            return
        if kind != "image":
            self.send_json(415, {"error": "preview is only available for images"})
            return
        config = self.server.config
        target = config.cache_file(config.previews_dir, key, ".jpg")
        try:
            if not target.is_file():
                with config.media_semaphore:
                    if not target.is_file():
                        config.ensure_image(key, target, max_side=1600, quality=88)
        except Exception:
            self.send_json(404, {"error": "preview unavailable"})
            return
        self.send_file(target, "image/jpeg", cache_control="public, max-age=86400")

    def handle_video(self) -> None:
        key, kind = self.claim_key()
        if key is None:
            return
        if kind != "video":
            self.send_json(415, {"error": "not a video"})
            return
        config = self.server.config
        target = config.cache_file(config.videos_dir, key, ".mp4")
        try:
            if not target.is_file():
                with config.media_semaphore:
                    if not target.is_file():
                        config.ensure_video_preview(key, target)
        except Exception:
            # Fallback: let the browser try the original object.
            self.send_response(302)
            self.send_header("Location", config.presigned_url(key, expires=1800))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_file(target, "video/mp4", cache_control="public, max-age=86400")

    def handle_raw(self) -> None:
        key, _ = self.claim_key()
        if key is None:
            return
        self.send_response(302)
        self.send_header("Location", self.server.config.presigned_url(key, expires=1800))
        self.send_header("Content-Length", "0")
        self.end_headers()

    def parse_keys(self, content_type: str, raw: bytes) -> list[str]:
        if content_type.startswith("application/json"):
            payload = json.loads(raw.decode("utf-8"))
            keys = payload.get("keys") if isinstance(payload, dict) else None
        else:
            form = parse_qs(raw.decode("utf-8"), keep_blank_values=False)
            keys = form.get("key", [])
        if not isinstance(keys, list) or not all(isinstance(key, str) for key in keys):
            raise ValueError("keys must be an array of strings")
        if len(keys) > 5000:
            raise ValueError("too many keys")
        return keys

    def handle_sync(self) -> None:
        raw = self.read_body()
        try:
            keys = self.parse_keys(self.headers.get("Content-Type", ""), raw)
        except Exception as exc:
            self.send_json(400, {"error": str(exc)})
            return
        result = self.server.config.sync_keys(keys)
        self.send_json(200, result)

    def handle_download(self) -> None:
        raw = self.read_body(limit=16 * 1024 * 1024)
        try:
            keys = self.parse_keys(self.headers.get("Content-Type", ""), raw)
        except Exception as exc:
            self.send_json(400, {"error": str(exc)})
            return
        if not keys:
            self.send_json(400, {"error": "no keys selected"})
            return
        zip_path = self.server.config.build_zip(keys)
        if zip_path is None:
            self.send_json(404, {"error": "no objects could be downloaded"})
            return
        try:
            self.send_file(zip_path, "application/zip", attachment_name=zip_path.name)
        finally:
            unlink_quiet(zip_path)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Browse the MinIO photo bucket and download selected items")
    parser.add_argument("--config", default=os.environ.get("PHOTO_BACKUP_S3_CONFIG", DEFAULT_CONFIG))
    parser.add_argument("--local-dir", default=os.environ.get("PHOTO_BACKUP_LOCAL_DIR", DEFAULT_LOCAL_DIR))
    parser.add_argument("--cache-dir", default=os.environ.get("PHOTO_BACKUP_GALLERY_CACHE", DEFAULT_CACHE_DIR))
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8899)
    parser.add_argument("--open", action="store_true", help="open the gallery in the default browser")
    parser.add_argument("--no-refresh", action="store_true", help="serve the cached index only without listing MinIO in the background")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    project_root = Path(__file__).resolve().parent
    web_dir = project_root / "web"
    cache_dir = Path(args.cache_dir)
    if not cache_dir.is_absolute():
        cache_dir = project_root / cache_dir
    config = GalleryConfig(
        Path(args.config).expanduser(),
        Path(args.local_dir).expanduser(),
        cache_dir,
        web_dir,
        allow_refresh=not args.no_refresh,
    )
    try:
        config.client.head_bucket(Bucket=config.bucket)
    except Exception as exc:
        print(f"Cannot access MinIO bucket {config.bucket}: {exc}", file=sys.stderr)
        return 1
    try:
        server = GalleryServer((args.host, args.port), config)
    except OSError as exc:
        print(f"Cannot listen on {args.host}:{args.port}: {exc}", file=sys.stderr)
        return 1
    url = f"http://{args.host}:{args.port}"
    print(f"MinIO gallery v{APP_VERSION}")
    print(f"Bucket: {config.bucket}  prefix: {config.prefix or '(root)'}")
    print(f"Local sync folder: {config.local_dir}")
    print(f"Open: {url}")
    try:
        items, index_state = config.get_items_snapshot(refresh=False)
        print(
            f"Index: {len(items)} cached media items (source={index_state.get('source')}, "
            f"complete={index_state.get('complete')}, refreshing={index_state.get('refreshing')})"
        )
    except Exception as exc:
        print(f"Index seed failed: {exc}", file=sys.stderr)
    print("Press Ctrl+C to stop.")
    if args.open:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        print("\\nStopping gallery...")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
