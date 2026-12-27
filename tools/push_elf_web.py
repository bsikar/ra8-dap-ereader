#!/usr/bin/env python3
r"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Stdlib-only CLI uploader for pushing compiled Cortex-M ELFs and virtual
microSD files to a running `ra8-dap-ereader-mcp --web` instance.

Usage examples:
    python3 tools/push_elf_web.py \
        --url http://127.0.0.1:8080 \
        --cpu0 zig-out/bin/ra8_dap_ereader_cpu0_m85.elf \
        --cpu1 zig-out/bin/ra8_dap_ereader_cpu1_m33.elf \
        --sd ./books/alice.epub:BOOKS/alice.epub \
        --wait-status

    python3 tools/push_elf_web.py --selftest
"""

from __future__ import annotations

import argparse
import contextlib
import http.client
import http.server
import io
import json
import os
import posixpath
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

ELF_MAGIC = b"\x7fELF"
MAX_ELF_BYTES = 16 * 1024 * 1024
MAX_SD_BYTES = (1 << 32) - 1  # FAT32 max file size (4 GiB - 1)
SD_STREAM_CHUNK_BYTES = 64 * 1024
DEFAULT_URL = "http://127.0.0.1:8080"
DEFAULT_TIMEOUT_S = 30.0
USER_AGENT = "ra8-push-elf-web/1.0"


class ValidationError(ValueError):
    """Raised when local input files, paths, or CLI arguments fail checks."""


class UploadHttpError(RuntimeError):
    """Raised when the remote --web endpoint rejects or fails a request."""

    def __init__(self, message: str, status: int | None = None) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class SdUploadItem:
    local_path: Path
    remote_path: str


def normalize_base_url(raw_url: str) -> str:
    """Validate and normalize the target base URL."""
    url = raw_url.strip().rstrip("/")
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValidationError(
            f"invalid --url {raw_url!r}: expected http:// or https:// host"
        )
    if parsed.query or parsed.fragment:
        raise ValidationError(
            f"invalid --url {raw_url!r}: query strings and fragments are not allowed"
        )
    return url


def validate_elf_bytes(data: bytes, label: str, max_bytes: int = MAX_ELF_BYTES) -> None:
    """Validate ELF magic header and size cap."""
    if len(data) < len(ELF_MAGIC):
        raise ValidationError(
            f"{label}: file too small ({len(data)} bytes) to be a valid ELF"
        )
    if data[:4] != ELF_MAGIC:
        raise ValidationError(
            f"{label}: invalid ELF magic {data[:4]!r} (expected {ELF_MAGIC!r})"
        )
    if len(data) > max_bytes:
        raise ValidationError(
            f"{label}: ELF size {len(data)} bytes exceeds limit of {max_bytes} bytes (16 MiB)"
        )


def validate_elf_file(path: Path, max_bytes: int = MAX_ELF_BYTES) -> tuple[str, bytes]:
    """Read and validate an ELF file before upload."""
    if not path.exists():
        raise ValidationError(f"ELF file not found: {path}")
    if not path.is_file():
        raise ValidationError(f"ELF path is not a regular file: {path}")

    size = path.stat().st_size
    if size > max_bytes:
        raise ValidationError(
            f"{path}: ELF size {size} bytes exceeds limit of {max_bytes} bytes (16 MiB)"
        )

    data = path.read_bytes()
    validate_elf_bytes(data, str(path), max_bytes=max_bytes)

    name = path.name
    if not name or "/" in name or "\\" in name or "\x00" in name:
        raise ValidationError(f"invalid ELF filename: {name!r}")
    return name, data


def validate_sd_remote_path(remote_path: str) -> str:
    """Validate a relative virtual microSD destination path."""
    if not remote_path:
        raise ValidationError("SD remote path must not be empty")
    if "\x00" in remote_path:
        raise ValidationError(f"SD remote path contains NUL byte: {remote_path!r}")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in remote_path):
        raise ValidationError(
            f"SD remote path contains control characters: {remote_path!r}"
        )
    if "\\" in remote_path:
        raise ValidationError(
            f"SD remote path must not contain backslashes: {remote_path!r}"
        )
    if remote_path.startswith("/"):
        raise ValidationError(
            f"SD remote path must be relative (no leading '/'): {remote_path!r}"
        )
    if remote_path.endswith("/"):
        raise ValidationError(
            f"SD remote path must reference a file, not a directory: {remote_path!r}"
        )

    segments = remote_path.split("/")
    for seg in segments:
        if seg in ("", ".", ".."):
            raise ValidationError(
                f"SD remote path contains invalid segment {seg!r}: {remote_path!r}"
            )

    normalized = posixpath.normpath(remote_path)
    if normalized.startswith("/") or normalized == ".." or normalized.startswith("../"):
        raise ValidationError(f"SD remote path escapes root: {remote_path!r}")
    return remote_path


def parse_sd_spec(spec: str) -> SdUploadItem:
    """Parse a `<local_path>:<remote_path>` argument."""
    if ":" not in spec:
        raise ValidationError(
            f"invalid --sd value {spec!r}: expected '<local_path>:<remote_path>'"
        )
    local_raw, remote_raw = spec.rsplit(":", 1)
    if not local_raw:
        raise ValidationError(f"invalid --sd value {spec!r}: empty local path")
    remote = validate_sd_remote_path(remote_raw)
    return SdUploadItem(local_path=Path(local_raw), remote_path=remote)


def validate_sd_file(item: SdUploadItem, max_bytes: int = MAX_SD_BYTES) -> int:
    """Validate a local file destined for virtual microSD and return its size without loading it into RAM."""
    validate_sd_remote_path(item.remote_path)
    if not item.local_path.exists():
        raise ValidationError(f"SD source file not found: {item.local_path}")
    if not item.local_path.is_file():
        raise ValidationError(f"SD source path is not a regular file: {item.local_path}")

    size = item.local_path.stat().st_size
    if size > max_bytes:
        raise ValidationError(
            f"{item.local_path}: SD file size {size} bytes exceeds limit of {max_bytes} bytes"
        )
    return size


def _build_opener(url: str) -> urllib.request.OpenerDirector:
    """Bypass environment HTTP proxies for loopback targets."""
    host = (urllib.parse.urlparse(url).hostname or "").lower()
    if host in ("127.0.0.1", "localhost", "::1"):
        return urllib.request.build_opener(urllib.request.ProxyHandler({}))
    return urllib.request.build_opener()


def _request(
    *,
    method: str,
    url: str,
    token: str | None,
    body: bytes | None = None,
    content_type: str | None = None,
    timeout: float = DEFAULT_TIMEOUT_S,
) -> tuple[int, dict[str, str], bytes]:
    headers: dict[str, str] = {"User-Agent": USER_AGENT}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if content_type:
        headers["Content-Type"] = content_type
    if body is not None:
        headers["Content-Length"] = str(len(body))

    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    opener = _build_opener(url)
    try:
        with opener.open(req, timeout=timeout) as resp:
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, resp_headers, resp.read()
    except urllib.error.HTTPError as exc:
        err_body = exc.read().decode("utf-8", errors="replace").strip()
        detail = f": {err_body}" if err_body else ""
        raise UploadHttpError(
            f"{method} {url} failed with HTTP {exc.code}{detail}", status=exc.code
        ) from exc
    except urllib.error.URLError as exc:
        raise UploadHttpError(f"{method} {url} connection error: {exc.reason}") from exc


def upload_sd_file(
    base_url: str,
    token: str | None,
    item: SdUploadItem,
    size: int | None = None,
    timeout: float = DEFAULT_TIMEOUT_S,
    chunk_size: int = SD_STREAM_CHUNK_BYTES,
) -> bytes:
    """Stream a validated file in 64 KiB chunks to `POST /api/sd/upload?path=...` via `http.client`."""
    file_size = item.local_path.stat().st_size if size is None else size
    query = urllib.parse.urlencode(
        {"path": item.remote_path}, quote_via=urllib.parse.quote
    )
    url = f"{base_url}/api/sd/upload?{query}"
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname
    if not host:
        raise ValidationError(f"invalid target URL: {base_url!r}")
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    target = parsed.path or "/"
    if parsed.query:
        target = f"{target}?{parsed.query}"

    conn_cls = (
        http.client.HTTPSConnection
        if parsed.scheme == "https"
        else http.client.HTTPConnection
    )
    conn = conn_cls(host, port, timeout=timeout)
    try:
        conn.putrequest("POST", target)
        conn.putheader("User-Agent", USER_AGENT)
        conn.putheader("Content-Type", "application/octet-stream")
        conn.putheader("Content-Length", str(file_size))
        conn.putheader("Connection", "close")
        if token:
            conn.putheader("Authorization", f"Bearer {token}")
        conn.endheaders()

        remaining = file_size
        with item.local_path.open("rb") as fp:
            while remaining > 0:
                chunk = fp.read(min(chunk_size, remaining))
                if not chunk:
                    raise ValidationError(
                        f"{item.local_path}: file shrank during upload ({file_size - remaining}/{file_size} bytes)"
                    )
                conn.send(chunk)
                remaining -= len(chunk)

        resp = conn.getresponse()
        resp_body = resp.read()
        if resp.status >= 400:
            err_text = resp_body.decode("utf-8", errors="replace").strip()
            detail = f": {err_text}" if err_text else ""
            raise UploadHttpError(
                f"POST {url} failed with HTTP {resp.status}{detail}",
                status=resp.status,
            )
        return resp_body
    except (http.client.HTTPException, OSError) as exc:
        raise UploadHttpError(f"POST {url} connection error: {exc}") from exc
    finally:
        conn.close()


def upload_elf(
    base_url: str,
    token: str | None,
    slot: str,
    name: str,
    data: bytes,
    reboot: bool,
    timeout: float = DEFAULT_TIMEOUT_S,
) -> bytes:
    """Upload a validated ELF binary to `POST /api/elf?slot=...&name=...&reboot=...`."""
    if slot not in ("cpu0", "cpu1"):
        raise ValidationError(f"unsupported ELF slot: {slot!r}")
    query = urllib.parse.urlencode(
        {"slot": slot, "name": name, "reboot": "1" if reboot else "0"},
        quote_via=urllib.parse.quote,
    )
    url = f"{base_url}/api/elf?{query}"
    _, _, resp_body = _request(
        method="POST",
        url=url,
        token=token,
        body=data,
        content_type="application/octet-stream",
        timeout=timeout,
    )
    return resp_body


def wait_for_status(
    base_url: str,
    token: str | None,
    timeout: float = DEFAULT_TIMEOUT_S,
    poll_interval: float = 0.25,
) -> dict[str, Any]:
    """Poll `GET /api/status` until a valid JSON status payload is returned."""
    url = f"{base_url}/api/status"
    deadline = time.monotonic() + max(timeout, 0.1)
    last_err: Exception | None = None

    while True:
        try:
            _, _, resp_body = _request(
                method="GET",
                url=url,
                token=token,
                timeout=min(timeout, 5.0),
            )
            parsed = json.loads(resp_body.decode("utf-8"))
            if not isinstance(parsed, dict):
                raise UploadHttpError(f"GET {url} returned non-object JSON payload")
            return parsed
        except UploadHttpError as exc:
            # Do not retry auth or client errors; fail immediately.
            if exc.status is not None and 400 <= exc.status < 500:
                raise
            last_err = exc
        except (json.JSONDecodeError, UnicodeDecodeError) as exc:
            last_err = UploadHttpError(f"GET {url} returned invalid JSON: {exc}")

        if time.monotonic() >= deadline:
            raise UploadHttpError(
                f"timed out waiting for {url} ({last_err})"
            ) from last_err
        time.sleep(poll_interval)


def execute_push(args: argparse.Namespace) -> int:
    """Validate all local inputs first, then execute uploads in order."""
    base_url = normalize_base_url(args.url)
    token = args.token if args.token is not None else os.environ.get("RA8_WEB_TOKEN")
    if token == "":
        token = None

    sd_specs: list[str] = args.sd or []
    if not args.cpu0 and not args.cpu1 and not sd_specs and not args.wait_status:
        raise ValidationError(
            "nothing to do: pass at least one of --cpu0, --cpu1, --sd, or --wait-status"
        )

    # Validate everything locally before making any HTTP calls.
    sd_items: list[tuple[SdUploadItem, int]] = []
    for spec in sd_specs:
        item = parse_sd_spec(spec)
        sd_items.append((item, validate_sd_file(item)))

    elf_payloads: list[tuple[str, str, bytes]] = []
    if args.cpu0:
        name0, data0 = validate_elf_file(Path(args.cpu0))
        elf_payloads.append(("cpu0", name0, data0))
    if args.cpu1:
        name1, data1 = validate_elf_file(Path(args.cpu1))
        elf_payloads.append(("cpu1", name1, data1))

    # 1. Stream SD files first so they are present when firmware boots.
    for item, size in sd_items:
        upload_sd_file(base_url, token, item, size=size, timeout=args.timeout)
        print(f"sd: uploaded {item.local_path} -> {item.remote_path} ({size} bytes)")

    # 2. Push ELFs; when both cores are provided, reboot once on the final upload.
    for idx, (slot, name, data) in enumerate(elf_payloads):
        is_last = idx == len(elf_payloads) - 1
        reboot_now = (not args.no_reboot) and is_last
        upload_elf(
            base_url,
            token,
            slot=slot,
            name=name,
            data=data,
            reboot=reboot_now,
            timeout=args.timeout,
        )
        print(
            f"elf: uploaded {slot} ({name}, {len(data)} bytes, reboot={int(reboot_now)})"
        )

    # 3. Optionally wait for /api/status and emit compact summary.
    if args.wait_status:
        status = wait_for_status(base_url, token, timeout=args.timeout)
        print("status: " + json.dumps(status, sort_keys=True, ensure_ascii=True))

    return 0


def run_selftest() -> int:
    """Run an offline in-process mock HTTP server self-test."""
    expected_token = "selftest-token-42"
    recorded: list[dict[str, Any]] = []
    status_calls = {"count": 0}

    class MockHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _check_auth(self) -> bool:
            auth = self.headers.get("Authorization", "")
            if auth != f"Bearer {expected_token}":
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"error":"unauthorized"}')
                return False
            return True

        def do_GET(self) -> None:
            if not self._check_auth():
                return
            parsed = urllib.parse.urlsplit(self.path)
            if parsed.path == "/api/status":
                status_calls["count"] += 1
                if status_calls["count"] == 1:
                    self.send_response(503)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"error":"rebooting"}')
                    return
                payload = json.dumps(
                    {
                        "ok": True,
                        "paused": False,
                        "refresh_count": 3,
                        "audio_seq": 12,
                    }
                ).encode("ascii")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self) -> None:
            if not self._check_auth():
                return
            parsed = urllib.parse.urlsplit(self.path)
            qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length)
            recorded.append(
                {
                    "path": parsed.path,
                    "query": {k: v[0] for k, v in qs.items()},
                    "auth": self.headers.get("Authorization"),
                    "content_type": self.headers.get("Content-Type"),
                    "body": body,
                }
            )
            resp = b'{"ok":true}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    port = server.server_address[1]
    base_url = f"http://127.0.0.1:{port}"
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    saved_env_token = os.environ.get("RA8_WEB_TOKEN")
    try:
        with tempfile.TemporaryDirectory(prefix="push_elf_web_test_") as tmp_dir:
            tmp = Path(tmp_dir)
            elf0 = tmp / "cpu0.elf"
            elf1 = tmp / "cpu1.elf"
            bad_elf = tmp / "not_an_elf.bin"
            book = tmp / "alice.epub"
            track = tmp / "track01.flac"

            elf0_bytes = ELF_MAGIC + b"\x01\x01\x01\x00" + b"CPU0_PAYLOAD"
            elf1_bytes = ELF_MAGIC + b"\x01\x01\x01\x00" + b"CPU1_PAYLOAD"
            book_bytes = b"PK\x03\x04EPUB_SAMPLE"
            track_bytes = b"fLaC_SAMPLE_AUDIO"

            elf0.write_bytes(elf0_bytes)
            elf1.write_bytes(elf1_bytes)
            bad_elf.write_bytes(b"NOPE_NOT_ELF")
            book.write_bytes(book_bytes)
            track.write_bytes(track_bytes)

            def run_captured(argv_list: list[str]) -> tuple[int, str, str]:
                out_buf, err_buf = io.StringIO(), io.StringIO()
                with (
                    contextlib.redirect_stdout(out_buf),
                    contextlib.redirect_stderr(err_buf),
                ):
                    code = main(argv_list)
                return code, out_buf.getvalue(), err_buf.getvalue()

            # 1. End-to-end SD + dual-core ELF upload + --wait-status retry.
            rc, out1, err1 = run_captured(
                [
                    "--url",
                    base_url,
                    "--token",
                    expected_token,
                    "--sd",
                    f"{book}:BOOKS/alice.epub",
                    "--sd",
                    f"{track}:MUSIC/track 01.flac",
                    "--cpu0",
                    str(elf0),
                    "--cpu1",
                    str(elf1),
                    "--wait-status",
                ]
            )
            assert rc == 0, f"expected rc=0, got {rc}: {err1}"
            assert "status: " in out1 and not err1
            assert len(recorded) == 4, f"expected 4 POSTs, got {len(recorded)}"
            assert recorded[0]["path"] == "/api/sd/upload"
            assert recorded[0]["query"] == {"path": "BOOKS/alice.epub"}
            assert recorded[0]["body"] == book_bytes
            assert recorded[0]["auth"] == f"Bearer {expected_token}"
            assert recorded[1]["path"] == "/api/sd/upload"
            assert recorded[1]["query"] == {"path": "MUSIC/track 01.flac"}
            assert recorded[1]["body"] == track_bytes
            assert recorded[2]["path"] == "/api/elf"
            assert recorded[2]["query"] == {
                "slot": "cpu0",
                "name": "cpu0.elf",
                "reboot": "0",
            }
            assert recorded[2]["body"] == elf0_bytes
            assert recorded[3]["path"] == "/api/elf"
            assert recorded[3]["query"] == {
                "slot": "cpu1",
                "name": "cpu1.elf",
                "reboot": "1",
            }
            assert recorded[3]["body"] == elf1_bytes
            assert status_calls["count"] == 2, "expected 503 retry then 200 on /api/status"

            # 2. --no-reboot + RA8_WEB_TOKEN environment variable.
            recorded.clear()
            os.environ["RA8_WEB_TOKEN"] = expected_token
            rc_noreboot, _, err_nr = run_captured(
                ["--url", base_url, "--cpu0", str(elf0), "--no-reboot"]
            )
            assert rc_noreboot == 0, f"expected rc=0, got {rc_noreboot}: {err_nr}"
            assert len(recorded) == 1
            assert recorded[0]["query"]["reboot"] == "0"
            assert recorded[0]["auth"] == f"Bearer {expected_token}"

            # 3. Wrong token fails with HTTP 401.
            recorded.clear()
            rc_unauth, _, err_unauth = run_captured(
                ["--url", base_url, "--token", "wrong-secret", "--cpu0", str(elf0)]
            )
            assert rc_unauth == 1, f"expected HTTP error rc=1, got {rc_unauth}"
            assert "HTTP 401" in err_unauth
            assert len(recorded) == 0

            # 4. Local bad ELF magic rejected with zero network traffic.
            rc_bad_magic, _, err_magic = run_captured(
                ["--url", base_url, "--token", expected_token, "--cpu0", str(bad_elf)]
            )
            assert rc_bad_magic == 2, f"expected validation rc=2, got {rc_bad_magic}"
            assert "invalid ELF magic" in err_magic
            assert len(recorded) == 0

            # 5. Local ELF size limit (> 16 MiB) rejected cleanly.
            try:
                validate_elf_bytes(ELF_MAGIC + b"\x00" * 16, "oversize.elf", max_bytes=12)
                raise AssertionError("expected oversized ELF to fail validation")
            except ValidationError:
                pass

            # 6. Multi-chunk (> 64 KiB) streaming upload verification via http.client.
            recorded.clear()
            big_book = tmp / "manga_vol01.epub"
            big_bytes = bytes((i * 37 + 11) & 0xFF for i in range(256 * 1024 + 137))
            big_book.write_bytes(big_bytes)
            rc_big, out_big, err_big = run_captured(
                [
                    "--url",
                    base_url,
                    "--token",
                    expected_token,
                    "--sd",
                    f"{big_book}:BOOKS/manga_vol01.epub",
                ]
            )
            assert rc_big == 0, f"expected rc=0 for streamed SD upload, got {rc_big}: {err_big}"
            assert str(len(big_bytes)) in out_big
            assert len(recorded) == 1
            assert recorded[0]["body"] == big_bytes
            assert MAX_SD_BYTES == (1 << 32) - 1

            # 7. Local SD path traversal, leading slash, backslash, NUL, and size cap rejected.
            recorded.clear()
            bad_remote_paths = [
                "../escape.txt",
                "BOOKS/../../escape.txt",
                "/BOOKS/leading.epub",
                "BOOKS\\backslash.epub",
                "BOOKS/nul\x00.epub",
                "BOOKS/",
                "",
                "BOOKS//double.epub",
            ]
            for bad_remote in bad_remote_paths:
                rc_bad_sd, _, err_sd = run_captured(
                    [
                        "--url",
                        base_url,
                        "--token",
                        expected_token,
                        "--sd",
                        f"{book}:{bad_remote}",
                    ]
                )
                assert rc_bad_sd == 2, (
                    f"expected validation rc=2 for {bad_remote!r}, got {rc_bad_sd}"
                )
                assert "error:" in err_sd
            assert len(recorded) == 0

            try:
                validate_sd_file(SdUploadItem(book, "BOOKS/big.epub"), max_bytes=4)
                raise AssertionError("expected oversized SD file to fail validation")
            except ValidationError:
                pass
    finally:
        if saved_env_token is None:
            os.environ.pop("RA8_WEB_TOKEN", None)
        else:
            os.environ["RA8_WEB_TOKEN"] = saved_env_token
        server.shutdown()
        server.server_close()

    print("push_elf_web.py --selftest: ALL PASS")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Push compiled Cortex-M ELFs and virtual microSD files to a running "
            "ra8-dap-ereader-mcp --web server."
        )
    )
    parser.add_argument(
        "--url",
        default=DEFAULT_URL,
        help=f"Base URL of the --web server (default: {DEFAULT_URL})",
    )
    parser.add_argument(
        "--token",
        default=None,
        help="Bearer auth token (defaults to RA8_WEB_TOKEN environment variable)",
    )
    parser.add_argument(
        "--cpu0",
        default=None,
        help="Path to Cortex-M85 (cpu0) ELF binary (<= 16 MiB)",
    )
    parser.add_argument(
        "--cpu1",
        default=None,
        help="Path to Cortex-M33 (cpu1) ELF binary (<= 16 MiB)",
    )
    parser.add_argument(
        "--sd",
        action="append",
        default=[],
        metavar="LOCAL:REMOTE_PATH",
        help="Upload local file to virtual SD relative path (repeatable, streamed in 64 KiB chunks up to 4 GiB-1)",
    )
    parser.add_argument(
        "--no-reboot",
        action="store_true",
        help="Stage ELF uploads without rebooting the virtual handheld",
    )
    parser.add_argument(
        "--wait-status",
        action="store_true",
        help="Poll GET /api/status after uploads and print JSON status",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_S,
        help=f"HTTP request and status wait timeout in seconds (default: {DEFAULT_TIMEOUT_S:g})",
    )
    parser.add_argument(
        "--selftest",
        action="store_true",
        help="Run built-in offline self-test with an in-process mock HTTP server",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    try:
        return execute_push(args)
    except ValidationError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except UploadHttpError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
