#!/usr/bin/env python3
"""
KernelPlay Local LAN Streaming Server (Windows / macOS / Linux)

Serves local ROMs (.gba, .chd, .iso, .pbp, .bin) over HTTP/1.1 with:
- Full HTTP HEAD + Accept-Ranges: bytes
- Strict 206 Partial Content byte-range responses
- Persistent keep-alive connections
- Auto-generated /catalog.json compatible with KernelPlay CatalogService
- Live Range request telemetry printed to stdout

Usage:
    python scripts/serve_roms.py --dir "C:\\Users\\you\\ROMs" --port 8080
"""

from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import socket
import sys
import urllib.parse
from pathlib import Path
from typing import Dict, List, Optional, Tuple

SUPPORTED_EXTENSIONS: Dict[str, str] = {
    ".gba": "gba",
    ".chd": "ps1",
    ".iso": "ps1",
    ".pbp": "ps1",
    ".bin": "ps1",
    ".img": "ps1",
}

ARTWORK_EXTENSIONS = (".jpg", ".jpeg", ".png", ".webp")
CHUNK_SIZE = 262_144  # 256 KiB


def detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(0.5)
            s.connect(("8.8.8.8", 80))
            ip = s.getsockname()[0]
            if ip and not ip.startswith("127."):
                return ip
    except OSError:
        pass
    try:
        return socket.gethostbyname(socket.gethostname())
    except OSError:
        return "127.0.0.1"


def infer_console(rel_path: Path) -> Optional[str]:
    ext = rel_path.suffix.lower()
    if ext not in SUPPORTED_EXTENSIONS:
        return None
    parts = [p.lower() for p in rel_path.parts[:-1]]
    if "gba" in parts:
        return "gba"
    if "ps1" in parts or "psx" in parts:
        return "ps1"
    return SUPPORTED_EXTENSIONS[ext]


def build_catalog_payload(root_dir: Path, base_url: str, server_name: str) -> bytes:
    games: List[dict] = []

    for dirpath, _, filenames in os.walk(root_dir):
        for name in sorted(filenames):
            if name.startswith("."):
                continue
            full_path = Path(dirpath) / name
            rel_path = full_path.relative_to(root_dir)
            console = infer_console(rel_path)
            if console is None:
                continue

            try:
                file_size = full_path.stat().st_size
            except OSError:
                continue

            if file_size <= 0:
                continue

            rel_posix = rel_path.as_posix()
            encoded_rel = "/".join(urllib.parse.quote(part) for part in rel_path.parts)
            stable_hash = hashlib.sha1(rel_posix.encode("utf-8")).hexdigest()[:12]
            game_id = f"{console}-{stable_hash}"
            title = full_path.stem.replace("_", " ").strip()
            ext = full_path.suffix.lstrip(".").lower()

            cover_url = f"kernel-mock://cover/{console}"
            for art_ext in ARTWORK_EXTENSIONS:
                art_candidate = full_path.with_suffix(art_ext)
                if art_candidate.is_file():
                    art_rel = art_candidate.relative_to(root_dir)
                    encoded_art = "/".join(urllib.parse.quote(p) for p in art_rel.parts)
                    cover_url = f"{base_url}/files/{encoded_art}"
                    break

            games.append(
                {
                    "id": game_id,
                    "title": title,
                    "console": console,
                    "releaseDate": "LAN Local",
                    "synopsis": f"Archivo en streaming directo desde servidor LAN ({full_path.name}).",
                    "coverUrl": cover_url,
                    "backdropUrl": cover_url,
                    "romUrl": f"{base_url}/files/{encoded_rel}",
                    "format": ext,
                    "fileSizeBytes": file_size,
                    "requiresJIT": False,
                    "genres": ["Streaming LAN"],
                    "developer": server_name,
                }
            )

    games.sort(key=lambda g: (g["console"], g["title"].lower()))
    payload = {
        "catalogVersion": 1,
        "serverName": server_name,
        "authType": "none",
        "games": games,
    }
    return json.dumps(payload, indent=2, ensure_ascii=False).encode("utf-8")


def parse_byte_range(range_header: Optional[str], total_size: int) -> Optional[Tuple[bool, int, int]]:
    """
    Returns None if invalid range (416),
    or (is_partial, start_byte, end_byte_inclusive).
    """
    if not range_header:
        return (False, 0, total_size - 1) if total_size > 0 else (False, 0, -1)

    value = range_header.strip()
    if not value.lower().startswith("bytes="):
        return None

    spec = value[6:].split(",", 1)[0].strip()
    if "-" not in spec:
        return None

    start_s, end_s = spec.split("-", 1)
    try:
        if start_s == "":
            suffix = int(end_s)
            if suffix <= 0 or total_size == 0:
                return None
            start = max(0, total_size - suffix)
            end = total_size - 1
            return (True, start, end)

        start = int(start_s)
        end = int(end_s) if end_s != "" else total_size - 1
    except ValueError:
        return None

    if start < 0 or start >= total_size or end < start:
        return None

    end = min(end, total_size - 1)
    return (True, start, end)


class KernelRangeRequestHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    root_dir: Path
    lan_ip: str
    listen_port: int
    server_name: str

    def log_message(self, format: str, *args) -> None:
        # Keep stdout clean; we print structured streaming telemetry explicitly.
        pass

    def _effective_base_url(self) -> str:
        host = self.headers.get("Host")
        if host:
            return f"http://{host}"
        return f"http://{self.lan_ip}:{self.listen_port}"

    def _resolve_safe_file(self, url_path: str) -> Optional[Path]:
        if url_path.startswith("/files/"):
            rel = url_path[len("/files/"):]
        else:
            rel = url_path.lstrip("/")
        rel_decoded = urllib.parse.unquote(rel)
        if not rel_decoded:
            return None

        root_resolved = self.root_dir.resolve()
        candidate = (root_resolved / rel_decoded).resolve()
        try:
            if os.path.commonpath([str(root_resolved), str(candidate)]) != str(root_resolved):
                return None
        except ValueError:
            return None

        return candidate if candidate.is_file() else None

    def _send_common_headers(self, content_length: int, content_type: str, etag: Optional[str] = None) -> None:
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(content_length))
        self.send_header("Content-Type", content_type)
        self.send_header("Connection", "keep-alive")
        if etag:
            self.send_header("ETag", etag)

    def _handle_request(self, send_body: bool) -> None:
        parsed = urllib.parse.urlparse(self.path)
        client_ip = self.client_address[0]

        if parsed.path in ("/", "/catalog.json"):
            base_url = self._effective_base_url()
            body = build_catalog_payload(self.root_dir, base_url, self.server_name)
            self.send_response(200)
            self._send_common_headers(len(body), "application/json; charset=utf-8")
            self.end_headers()
            if send_body:
                self.wfile.write(body)
            print(f"[CATALOG] {client_ip} -> {self.command} {parsed.path} ({len(body)} bytes)", flush=True)
            return

        file_path = self._resolve_safe_file(parsed.path)
        if not file_path:
            msg = b"404 Not Found\n"
            self.send_response(404)
            self._send_common_headers(len(msg), "text/plain; charset=utf-8")
            self.end_headers()
            if send_body:
                self.wfile.write(msg)
            return

        stat = file_path.stat()
        total_size = stat.st_size
        etag = f'"{total_size}-{int(stat.st_mtime)}"'
        content_type = "application/octet-stream"
        if file_path.suffix.lower() in (".jpg", ".jpeg"):
            content_type = "image/jpeg"
        elif file_path.suffix.lower() == ".png":
            content_type = "image/png"

        parsed_range = parse_byte_range(self.headers.get("Range"), total_size)
        if parsed_range is None:
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{total_size}")
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            print(f"[416] {client_ip} -> {file_path.name} invalid Range={self.headers.get('Range')}", flush=True)
            return

        is_partial, start, end = parsed_range
        length = (end - start + 1) if end >= start else 0

        if is_partial:
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{total_size}")
        else:
            self.send_response(200)

        self._send_common_headers(length, content_type, etag=etag)
        self.end_headers()

        rel_name = file_path.relative_to(self.root_dir).as_posix()
        mb = length / (1024 * 1024)
        print(
            f"[{self.command}{'/206' if is_partial else '/200'}] {client_ip} "
            f"{rel_name} bytes={start}-{end}/{total_size} ({mb:.2f} MiB)",
            flush=True,
        )

        if not send_body or length == 0:
            return

        try:
            with open(file_path, "rb") as f:
                f.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = f.read(min(CHUNK_SIZE, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            # Expected when CloudStreamVFS cancels speculative read-ahead connections
            pass

    def do_HEAD(self) -> None:
        self._handle_request(send_body=False)

    def do_GET(self) -> None:
        self._handle_request(send_body=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="KernelPlay LAN HTTP Range ROM Streaming Server")
    parser.add_argument(
        "--dir",
        default=".",
        help="Directorio raíz con ROMs (.gba, .chd, .iso, .pbp, .bin). Por defecto: directorio actual.",
    )
    parser.add_argument("--port", type=int, default=8080, help="Puerto TCP HTTP (por defecto: 8080).")
    parser.add_argument("--host", default="0.0.0.0", help="IP de escucha (por defecto: 0.0.0.0).")
    parser.add_argument("--name", default="Servidor Local KernelPlay", help="Nombre visible del catálogo.")
    args = parser.parse_args()

    root_dir = Path(args.dir).expanduser().resolve()
    if not root_dir.is_dir():
        print(f"Error: el directorio '{root_dir}' no existe.", file=sys.stderr)
        return 1

    lan_ip = detect_lan_ip()
    KernelRangeRequestHandler.root_dir = root_dir
    KernelRangeRequestHandler.lan_ip = lan_ip
    KernelRangeRequestHandler.listen_port = args.port
    KernelRangeRequestHandler.server_name = args.name

    sample_catalog = json.loads(
        build_catalog_payload(root_dir, f"http://{lan_ip}:{args.port}", args.name).decode("utf-8")
    )
    game_count = len(sample_catalog["games"])

    server = http.server.ThreadingHTTPServer((args.host, args.port), KernelRangeRequestHandler)
    server.daemon_threads = True

    print("=" * 68, flush=True)
    print("  KernelPlay HTTP/1.1 Range Streaming Server", flush=True)
    print(f"  Carpeta ROMs   : {root_dir}", flush=True)
    print(f"  Juegos detect. : {game_count} (.gba/.chd/.iso/.pbp/.bin)", flush=True)
    print(f"  URL para iPhone: http://{lan_ip}:{args.port}/catalog.json", flush=True)
    print("=" * 68, flush=True)
    print("  En KernelPlay -> Ajustes -> Añadir fuente JSON -> pega la URL de arriba.", flush=True)
    print("  Pulsa Ctrl+C para detener.\n", flush=True)

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nServidor detenido.", flush=True)
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
