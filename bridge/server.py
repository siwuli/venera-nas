"""Venera -> Komga. Python 3.12, python3-requests. The work directory is private."""

import hashlib, hmac, http.client, ipaddress, json, os, re, shutil, socket, ssl
import threading, time, zipfile, queue, logging, secrets, requests
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, urljoin
from xml.etree import ElementTree as ET

C = json.loads(Path("komga.json").read_text(encoding="utf-8"))
TOKEN = "Bearer " + Path("token").read_text().strip()
if len(TOKEN.strip()) < 39:
    raise ValueError("Use at least 32 random characters for the token")
BASE = Path(os.environ.get("MEDIA", C.get("media", "./media"))).resolve(strict=True)
STAGE = Path(C.get("stage", BASE.parent / ".venera-queue"))
STAGE.mkdir(mode=0o700, exist_ok=True)
MAX = 48 * 1024**2
lock = threading.RLock()
jobs = queue.Queue()
scans = {}
tls = ssl.create_default_context()
logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")


def require(test):
    if not test:
        raise ValueError()


def component(s):
    require(
        isinstance(s, str)
        and s == s.strip()
        and 0 < len(s.encode()) <= 200
        and not s.startswith(".")
        and not re.search(r'[/\\:\x00-\x1f*?"<>|]', s)
    )
    return s


def target(m):
    root = BASE / component(m["root"])
    require(root.name in C["roots"] and root.is_dir() and not root.is_symlink())
    d = root
    for s in m["path"].split("/"):
        d /= component(s)
        require(not d.is_symlink() and (not d.exists() or d.is_dir()))
    require(
        len(d.parts) - len(root.parts) <= 10
        and d.resolve().is_relative_to(root.resolve())
    )
    return d


def safe(s):
    return re.sub(r'[/\\:\x00-\x1f*?"<>|]', "_", s).strip(" .")[:44] or "章节"


def fingerprint(s):
    return hashlib.sha256(json.dumps(s, ensure_ascii=False).encode()).hexdigest()


def book(m):
    require(0 < m["count"] <= 5000 and 0 < m["number"] <= 99999999)
    require(
        all(
            isinstance(m[k], str) and len(m[k]) <= 4096
            for k in ["source", "id", "ep", "title", "chapter"]
        )
    )
    key = fingerprint([m[k] for k in ("root", "path", "source", "id", "ep")])
    d = target(m)
    suffix = " [" + key[:16] + "].cbz"
    existing = next(
        (
            p
            for p in d.glob("*.cbz")
            if p.name.endswith(suffix) and p.is_file() and not p.is_symlink()
        ),
        None,
    )
    return key, existing or d / (f"{m['number']:05d} " + safe(m["chapter"]) + suffix)


def write(p, b):
    t = p.with_suffix("." + secrets.token_hex(6) + ".tmp")
    try:
        t.write_bytes(b)
        os.replace(t, p)
    finally:
        t.unlink(missing_ok=True)


def kind(b):
    require(16 < len(b) <= MAX)
    if b.startswith(b"\xff\xd8\xff") and b.rfind(b"\xff\xd9") > 0:
        return "jpg"
    if b.startswith(b"\x89PNG\r\n\x1a\n") and b"IEND" in b[-40:]:
        return "png"
    if b[:6] in (b"GIF87a", b"GIF89a") and b.rstrip().endswith(b";"):
        return "gif"
    if (
        b[0:4] == b"RIFF"
        and b[8:12] == b"WEBP"
        and int.from_bytes(b[4:8], "little") + 8 <= len(b)
    ):
        return "webp"
    if b[4:12] in (b"ftypavif", b"ftypavis"):
        return "avif"
    raise ValueError()


def save_page(d, i, b):
    kind(b)
    require(shutil.disk_usage(STAGE).free > 2 * 1024**3)
    write(d / f"{i:05d}.page", b)


def fetch(item):
    url = item["url"]
    headers = {
        k: v
        for k, v in item["headers"].items()
        if k.lower() in ("referer", "user-agent", "origin", "accept", "accept-language")
        and len(v) < 4096
    }
    for _ in range(4):
        u = urlsplit(url)
        require(
            u.scheme in ("https", "http")
            and u.hostname
            and not u.username
            and not u.password
        )
        port = 443 if u.scheme == "https" else 80
        require(u.port in (None, port))
        # Resolve once per hop. Pin the TCP peer, retaining the original TLS host.
        ips = [
            r[4][0]
            for r in socket.getaddrinfo(
                u.hostname, port, socket.AF_INET, socket.SOCK_STREAM
            )
        ]
        require(
            ips
            and all(
                ipaddress.ip_address(ip).is_global
                and not ipaddress.ip_address(ip).is_multicast
                for ip in ips
            )
        )
        conn = (
            http.client.HTTPSConnection(u.hostname, timeout=12, context=tls)
            if port == 443
            else http.client.HTTPConnection(u.hostname, timeout=12)
        )
        conn._create_connection = lambda addr, timeout, source: (
            socket.create_connection((ips[0], port), timeout)
        )
        try:
            conn.request(
                "GET",
                (u.path or "/") + ("?" + u.query if u.query else ""),
                headers=headers,
            )
            r = conn.getresponse()
            if r.status in (301, 302, 303, 307, 308):
                redirect = urljoin(url, r.getheader("Location"))
                require(not (url.startswith("https:") and redirect.startswith("http:")))
                if urlsplit(redirect).hostname != u.hostname:
                    headers = {
                        k: v
                        for k, v in headers.items()
                        if k.lower() not in ("origin", "referer")
                    }
                url = redirect
                continue
            require(r.status == 200 and (r.length is None or r.length <= MAX))
            data = r.read(MAX + 1)
            kind(data)
            return data
        finally:
            conn.close()
    raise ValueError()


def scan(root):
    try:
        s = requests.Session()
        s.trust_env = False
        lib = C["roots"][root].get("id")
        if not lib or not C.get("komga_url"):
            return
        if C.get("api_key"):
            s.headers["X-API-Key"] = C["api_key"]
        elif C.get("auth"):
            s.auth = tuple(C["auth"])
        base = C["komga_url"].rstrip("/")
        res = s.post(
            f"{base}/api/v1/libraries/{lib}/scan", timeout=12, allow_redirects=False
        )
        require(res.status_code in (200, 202, 204))
        logging.info("Komga scan accepted %s", root)
    except Exception as e:
        logging.warning("Scan deferred: %s", type(e).__name__)


def finish(d, m):
    key, out = book(m)
    if out.exists():
        return
    out.parent.mkdir(parents=True, exist_ok=True)
    target(m)
    tmp = out.parent / (".venera-" + secrets.token_hex(12) + ".tmp")
    try:
        with zipfile.ZipFile(tmp, "x", compression=zipfile.ZIP_STORED) as z:
            for i in range(m["count"]):
                b = (d / f"{i:05d}.page").read_bytes()
                z.writestr(f"{i + 1:05d}." + kind(b), b)
            xml = ET.Element("ComicInfo")
            for k, v in dict(
                Title=m["chapter"],
                Series=m["title"],
                Number=m["number"],
                PageCount=m["count"],
            ).items():
                ET.SubElement(xml, k).text = re.sub("[\x00-\x1f]", " ", str(v))
            z.writestr(
                "ComicInfo.xml",
                ET.tostring(xml, encoding="utf-8", xml_declaration=True),
            )
        target(m)
        tmp.chmod(0o644)
        os.link(tmp, out)  # no partial output and no clobber
        os.utime(out.parent, None)
        shutil.rmtree(d, ignore_errors=True)
        logging.info("Completed %s (%d pages)", key[:10], m["count"])
        root = m["root"]
        if root in scans:
            scans[root].cancel()
        scans[root] = threading.Timer(4, scan, args=[root])
        scans[root].daemon = True
        scans[root].start()
    finally:
        tmp.unlink(missing_ok=True)


def enqueue(d, items):
    job = {"nonce": secrets.token_hex(8), "items": items}
    write(d / "job", json.dumps(job).encode())
    jobs.put((d, job["nonce"]))


def worker():
    while True:
        d, nonce = jobs.get()
        p = d / "job"
        try:
            with lock:
                if not p.exists():
                    continue
                job = json.loads(p.read_bytes())
                if job["nonce"] != nonce:
                    continue
                m = json.loads((d / "meta").read_bytes())
            for i, item in enumerate(job["items"]):
                if (d / f"{i:05d}.page").exists():
                    continue
                if not p.exists():
                    break
                data = fetch(item)
                with lock:
                    if not p.exists() or json.loads(p.read_bytes())["nonce"] != nonce:
                        break
                    save_page(d, i, data)
            else:
                with lock:
                    if p.exists() and json.loads(p.read_bytes())["nonce"] == nonce:
                        finish(d, m)
        except Exception as e:
            with lock:
                if p.exists() and json.loads(p.read_bytes())["nonce"] == nonce:
                    p.unlink()
            logging.info("Switch to relay %s %s", d.name[:10], type(e).__name__)
        finally:
            jobs.task_done()


def status(d):
    return dict(
        state="queued" if (d / "job").exists() else "relay",
        received=sorted(int(p.stem) for p in d.glob("*.page")),
        key=d.name,
    )


def route(path, b):
    if path == "/probe":
        kind(b)
        return {"hash": hashlib.sha256(b).hexdigest()}
    if path == "/libraries":
        return {
            "roots": {
                k: v["name"]
                for k, v in C["roots"].items()
                if (BASE / component(k)).is_dir() and not (BASE / k).is_symlink()
            }
        }
    if path == "/begin":
        m = json.loads(b)
        items = m.pop("items", None)
        key, out = book(m)
        if out.exists():
            return dict(state="done", key=key)
        d = STAGE / key
        d.mkdir(exist_ok=True, mode=0o700)
        if (d / "meta").exists():
            old = json.loads((d / "meta").read_bytes())
            if old["count"] != m["count"] or old.get("layout") != m.get("layout"):
                shutil.rmtree(d)
                d.mkdir(mode=0o700)
        write(d / "meta", json.dumps(m).encode())
        if not C.get("direct", True):
            items = None
        if items and not (d / "job").exists():
            require(len(items) == m["count"])
            enqueue(d, items)
        return status(d)
    match = re.fullmatch(
        r"/(status|page|finish|pause|cancel)/([0-9a-f]{64})(?:/(\d{1,5}))?", path
    )
    require(match)
    action, key, index = match.groups()
    d = STAGE / key
    if not (d / "meta").is_file():
        return {"state": "gone"}
    if action == "status":
        return status(d)
    if action in ("pause", "cancel"):
        (d / "job").unlink(missing_ok=True)
        if action == "cancel":
            shutil.rmtree(d)
        return {"state": "stopped"}
    m = json.loads((d / "meta").read_bytes())
    require(not (d / "job").exists())
    if action == "page":
        require(0 <= int(index) < m["count"])
        save_page(d, int(index), b)
        return {"state": "saved"}
    finish(d, m)
    return {"state": "done"}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_POST(self):
        if not hmac.compare_digest(
            self.headers.get("Authorization", "").encode(), TOKEN.encode()
        ):
            self.send_error(401)
            return
        try:
            n = int(self.headers.get("Content-Length", "0"))
            require(0 <= n <= (MAX if self.path.startswith("/page/") else 8 * 1024**2))
            body = self.rfile.read(n)
            require(len(body) == n)
            with lock:
                data = route(self.path, body)
            code = 200
        except Exception as e:
            logging.warning("Request failed: %s", type(e).__name__)
            data = {
                "error": "目录或图片无效"
                if isinstance(e, ValueError)
                else "服务器写入失败"
            }
            code = 400 if isinstance(e, (ValueError, KeyError)) else 500
            self.close_connection = True
        out = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


class Server(ThreadingHTTPServer):
    slots = threading.BoundedSemaphore(32)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        super().process_request(request, address)

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(45)
        return context.wrap_socket(
            sock, server_side=True, do_handshake_on_connect=False
        ), addr

    def handle_error(self, *args):
        pass


def cleanup():
    while True:
        with lock:
            for d in STAGE.iterdir():
                if (
                    re.fullmatch("[0-9a-f]{64}", d.name)
                    and d.stat().st_mtime < time.time() - 7 * 86400
                    and not (d / "job").exists()
                ):
                    shutil.rmtree(d, ignore_errors=True)
        time.sleep(3600)


if __name__ == "__main__":
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("tls.pem", "tls.key")
    httpd = Server((C.get("bind", "127.0.0.1"), int(C.get("port", 8092))), Handler)
    for p in STAGE.glob("*/job"):
        jobs.put((p.parent, json.loads(p.read_bytes())["nonce"]))
    for fn in (worker, worker, cleanup):
        threading.Thread(target=fn, daemon=True).start()
    httpd.serve_forever()
