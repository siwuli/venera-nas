"""Venera -> Komga. Python 3.12, python3-requests. The work directory is private."""

import base64, hashlib, hmac, http.client, ipaddress, json, os, re, shutil, socket, ssl
import errno, stat
import threading, time, zipfile, queue, logging, secrets, requests
from concurrent.futures import ThreadPoolExecutor, wait, FIRST_COMPLETED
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
# Independent of URL, TLS certificates and rotating access tokens.
identity_path = STAGE / ".server-id"
if not identity_path.exists():
    with identity_path.open("x") as identity:
        identity.write(secrets.token_hex(16))
SERVER_ID = identity_path.read_text().strip()
if not re.fullmatch("[0-9a-f]{32}", SERVER_ID):
    raise ValueError("Invalid bridge identity")
MAX = 48 * 1024**2
lock = threading.RLock()
jobs = queue.Queue()
# All chapter workers share one bounded pool. A client's slider is an upper
# bound for a chapter, never permission to create unbounded worker threads.
MAX_THREADS = C.get("max_download_threads", 16)
if type(MAX_THREADS) is not int or not 1 <= MAX_THREADS <= 16:
    raise ValueError("max_download_threads must be an integer between 1 and 16")
DEFAULT_THREADS = min(MAX_THREADS, 4)
page_pool = ThreadPoolExecutor(max_workers=MAX_THREADS, thread_name_prefix="page")
scans = {}
snapshots = {}
snapshot_lock = threading.Lock()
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


def linked_directory(path):
    # Windows directory junctions also redirect writes, but are not symlinks.
    return path.is_symlink() or (os.name == "nt" and path.is_junction())


def target(m):
    root = BASE / component(m["root"])
    require(root.name in C["roots"] and root.is_dir() and not linked_directory(root))
    d = root
    for s in m["path"].split("/"):
        d /= component(s)
        require(not linked_directory(d) and (not d.exists() or d.is_dir()))
    require(
        len(d.parts) - len(root.parts) <= 10
        and d.resolve().is_relative_to(root.resolve())
    )
    return d


def safe(s):
    return re.sub(r'[/\\:\x00-\x1f*?"<>|]', "_", s).strip(" .")[:44] or "章节"


def fingerprint(s):
    return hashlib.sha256(json.dumps(s, ensure_ascii=False).encode()).hexdigest()


def chapter_key(m):
    require(type(m["number"]) is int and 0 < m["number"] <= 99999999)
    require(all(isinstance(m[k], str) and len(m[k]) <= 4096 for k in ("source", "id", "ep")))
    return fingerprint([m[k] for k in ("root", "path", "source", "id", "ep")])


def chapter_suffix(key):
    return " [" + key[:16] + "].cbz"


INDEX = ".venera-chapters.json"


def read_chapters(folder):
    path = folder / INDEX
    require(not path.is_symlink())
    try:
        data = json.loads(path.read_bytes())
    except FileNotFoundError:
        return {}
    require(isinstance(data, dict) and data.get("version") == 1)
    rows = data["chapters"]
    require(isinstance(rows, dict))
    used = set()
    for tag, row in rows.items():
        require(re.fullmatch(r"[a-f0-9]{16}", tag) and isinstance(row, dict))
        name = component(row["name"])
        require(name.endswith(".cbz") and name.casefold() not in used)
        require(type(row["number"]) is int and 0 < row["number"] <= 99999999)
        used.add(name.casefold())
    return rows


def save_chapters(folder, rows):
    dest = folder / INDEX
    require(not dest.is_symlink())
    data = json.dumps(dict(version=1, chapters=rows), ensure_ascii=False).encode()
    write(dest, data)


def chapter_files(folder):
    """Reserve old names even if deleted. Only a real file means 'done'."""
    rows = read_chapters(folder)
    paths = {tag: folder / row["name"] for tag, row in rows.items()}
    reserved = {p.name.casefold() for p in paths.values()}
    used = set(reserved)
    try:
        for path in folder.iterdir():
            used.add(path.name.casefold())
            # Before NAS 13 the tag was the last part of the file name.
            match = re.search(r" \[([0-9a-f]{16})\]\.cbz$", path.name)
            if path.name.casefold() in reserved:
                continue
            if match and match[1] not in rows:
                paths[match[1]] = path
            elif match and not paths[match[1]].exists():
                paths[match[1]] = path
    except FileNotFoundError:
        pass
    return paths, used


def chapter_stem(title):
    text = safe(re.sub(r"(?i)\.cbz$", "", title))
    if re.match(r"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)", text, re.I):
        text = "_" + text
    return text


def book(m):
    require(type(m["count"]) is int and 0 < m["count"] <= 5000)
    require(all(isinstance(m[k], str) and len(m[k]) <= 4096 for k in ("title", "chapter")))
    key = chapter_key(m)
    d = target(m)
    if m["source"] == "jm":
        return key, d / f"{m['number']:02d}.cbz"
    paths, used = chapter_files(d)
    if key[:16] in paths:
        path = paths[key[:16]]
        require(not path.is_symlink() and
                (not path.exists() or (path.is_file() and path.stat().st_size > 0)))
        return key, path
    stem = chapter_stem(m["chapter"])
    for i in range(1, 10000):
        name = f"{stem}.cbz" if i == 1 else f"{stem} ({i}).cbz"
        if name.casefold() not in used:
            return key, d / name
    raise ValueError()


def chapter_status(m):
    """Read-only check under the transfer lock, independent of Komga scans."""
    require(isinstance(m, dict))
    chapters = m["chapters"]
    require(isinstance(chapters, list) and 0 < len(chapters) <= 128)
    folder = target(m)
    # One directory scan per batch. Do not interpret I/O errors as an empty
    # directory: requesting the page list can itself consume a reader's quota.
    if m["source"] != "jm":
        paths, _ = chapter_files(folder)
    results = []
    for row in chapters:
        require(isinstance(row, dict))
        data = dict(m, ep=row["ep"], number=row["number"])
        key = chapter_key(data)
        if m["source"] == "jm":
            out = folder / f"{row['number']:02d}.cbz"
        else:
            out = paths.get(key[:16])
        stage = STAGE / key
        state = "missing"
        if out is not None and (out.exists() or out.is_symlink()):
            require(not out.is_symlink() and out.is_file() and out.stat().st_size > 0)
            state = "done"
        elif (stage / "meta").is_file():
            meta = json.loads((stage / "meta").read_bytes())
            require(chapter_key(meta) == key)
            count = meta["count"]
            require(type(count) is int and 0 < count <= 5000)
            if (stage / "job").exists():
                state = "queued"
            elif all((stage / f"{i:05d}.page").is_file() for i in range(count)):
                state = "ready"
        results.append(dict(ep=row["ep"], key=key, state=state))
    return {"chapters": results}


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


IMAGE_MIME = {
    "jpg": "image/jpeg",
    "png": "image/png",
    "webp": "image/webp",
    "gif": "image/gif",
    "avif": "image/avif",
}


def save_cover(d, series_dir):
    exts = ("jpg", "png", "webp", "gif", "avif")
    # Komga libraries can already contain Poster.jpeg or user-supplied artwork.
    if any(p.stem.casefold() in {"cover", "poster"} for p in series_dir.iterdir()):
        return
    for candidate in (d / "cover", d / "00000.page"):
        if not candidate.exists():
            continue
        try:
            data = candidate.read_bytes()
            ext = kind(data)
        except (OSError, ValueError):
            continue
        if ext not in exts:
            continue
        tmp = series_dir / ("." + secrets.token_hex(12) + ".tmp")
        saved = False
        try:
            tmp.write_bytes(data)
            tmp.chmod(0o644)
            try:
                os.link(tmp, series_dir / f"cover.{ext}")
                saved = True
            except FileExistsError:
                saved = True
        except OSError:
            pass
        finally:
            tmp.unlink(missing_ok=True)
        if saved:
            return


def save_page(d, i, b):
    kind(b)
    if shutil.disk_usage(STAGE).free <= 2 * 1024**3:
        raise OSError(errno.ENOSPC, "stage")
    write(d / f"{i:05d}.page", b)


class TransferError(ValueError):
    pass


def direct_headers(item):
    headers = {}
    for k, v in item["headers"].items():
        name = k.lower()
        if name not in ("referer", "user-agent", "origin", "accept", "accept-language", "x-image-ticket"):
            continue
        require(isinstance(v, str) and len(v) < 4096 and "\r" not in v and "\n" not in v)
        if name == "x-image-ticket":
            require(urlsplit(item["url"]).scheme == "https" and v and v.isascii())
        headers[name] = v
    return headers


def fetch(item):
    url = item["url"]
    headers = direct_headers(item)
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
                        if k.lower() not in ("origin", "referer", "x-image-ticket")
                    }
                url = redirect
                continue
            if r.status != 200:
                raise TransferError(f"http_{r.status}")
            if r.length is not None and r.length > MAX:
                raise TransferError("size")
            data = r.read(MAX + 1)
            if len(data) > MAX:
                raise TransferError("size")
            try:
                kind(data)
            except ValueError:
                raise TransferError("image") from None
            return data
        finally:
            conn.close()
    raise ValueError()


def scan(root):
    try:
        lib = C["roots"][root].get("id")
        if not lib or not C.get("komga_url"):
            return
        s, base = komga()
        with s:
            res = s.post(
                f"{base}/api/v1/libraries/{lib}/scan", timeout=12, allow_redirects=False
            )
            require(res.status_code in (200, 202, 204))
        invalidate_index(root)
        # Komga accepts the scan before it has imported the files.
        for delay in (2, 6, 20):
            timer = threading.Timer(delay, invalidate_index, args=(root,))
            timer.daemon = True
            timer.start()
        logging.info("Komga scan accepted %s", root)
    except Exception as e:
        logging.warning("Scan deferred: %s", type(e).__name__)


def komga():
    base = C.get("komga_url")
    require(isinstance(base, str) and base)
    s = requests.Session()
    s.trust_env = False
    if C.get("api_key"):
        s.headers["X-API-Key"] = C["api_key"]
    elif C.get("auth"):
        s.auth = tuple(C["auth"])
    return s, base.rstrip("/")


# Snapshots are per configured library. Never hold the transfer lock during
# a Komga request. A scan invalidates the snapshot even if a rebuild is busy.
index_locks = {root: threading.Lock() for root in C["roots"]}
indexes = {}
versions = {root: 0 for root in C["roots"]}


def invalidate_index(root):
    versions[root] += 1


def library_index(root):
    require(root in index_locks)
    with index_locks[root]:
        version = versions[root]
        cached = indexes.get(root)
        if cached and cached[0] == version and cached[1] > time.monotonic():
            return cached[2]
        lib = C["roots"][root].get("id")
        require(lib)
        by_id, by_name = {}, {}
        seen = set()
        session, base = komga()
        with session:
            page = 0
            while True:
                res = session.get(
                    base + "/api/v1/series",
                    params=dict(
                        library_id=lib, page=page, size=200, sort="created,desc"
                    ),
                    timeout=12,
                    allow_redirects=False,
                )
                require(res.status_code == 200)
                data = res.json()
                rows = data["content"]
                require(isinstance(rows, list))
                before = len(seen)
                for row in rows:
                    ident = row.get("id")
                    require(isinstance(ident, str) and ident)
                    require(row.get("libraryId", lib) == lib)
                    if ident in seen:
                        continue
                    seen.add(ident)
                    name = row["name"]
                    item = series_dto(row)
                    by_name.setdefault(name, []).append(item)
                    match = re.match(r"^JM([0-9]+)-", name, re.I)
                    if match:
                        by_id.setdefault(match[1], []).append(item)
                total = data.get("totalElements")
                if total is not None:
                    require(type(total) is int and total >= 0)
                    if len(seen) >= total:
                        break
                    # A partial snapshot must never replace the last complete index.
                    require(not data.get("last"))
                elif data.get("last", True):
                    break
                require(len(seen) > before)
                page += 1
        result = (by_id, by_name)
        indexes[root] = (version, time.monotonic() + 120, result)
        return result


def destination(series):
    """Return only a verified path relative to an allowed library, never a host path."""
    for root, config in C["roots"].items():
        if not config.get("id") or config["id"] != series.get("libraryId"):
            continue
        try:
            remote = Path(series["url"])
            require(remote.name == series["name"])
            # Bind mounts can have different parent names in Komga and Bridge.
            session, base = komga()
            with session:
                res = session.get(
                    f"{base}/api/v1/libraries/{config['id']}",
                    timeout=8,
                    allow_redirects=False,
                )
                require(res.status_code == 200)
                relative = remote.relative_to(res.json()["root"]).as_posix()
            dest = dict(root=root, path=relative, label=config["name"])
            require(target(dest).is_dir())
            return dest
        except (ValueError, KeyError, OSError, TypeError):
            return None
    return None


def series_dto(s, detail=False):
    require(isinstance(s, dict))
    out = {
        k: s.get(k)
        for k in (
            "id",
            "name",
            "booksCount",
            "booksReadCount",
            "booksUnreadCount",
            "booksInProgressCount",
            "created",
            "lastModified",
        )
    }
    if detail:
        if dest := destination(s):
            out["destination"] = dest
        md = s.get("metadata")
        out["metadata"] = (
            {k: md.get(k) for k in ("title", "summary", "authors")}
            if isinstance(md, dict)
            else None
        )
    return out


def book_dto(b, ordinals=None):
    require(isinstance(b, dict))
    media = b.get("media") if isinstance(b.get("media"), dict) else {}
    progress = b.get("readProgress")
    if isinstance(progress, dict):
        progress = dict(
            page=int(progress.get("page") or 0),
            completed=bool(progress.get("completed", False)),
            readDate=str(progress.get("readDate") or ""),
            lastModified=str(progress.get("lastModified") or ""),
        )
    else:
        progress = None
    out = dict(
        id=b.get("id"),
        name=b.get("name"),
        number=b.get("number"),
        created=b.get("created"),
        lastModified=b.get("lastModified"),
        media=dict(
            pagesCount=int(media.get("pagesCount") or 0),
            mediaType=str(media.get("mediaType") or ""),
            status=str(media.get("status") or ""),
        ),
        readProgress=progress,
    )
    if isinstance(b.get("metadata"), dict) and b["metadata"].get("number") is not None:
        out["sourceNumber"] = b["metadata"]["number"]
    if type(b.get("sizeBytes")) is int:
        out["sizeBytes"] = b["sizeBytes"]
    if isinstance(b.get("url"), str):
        out["cbz"] = b["url"].lower().endswith(".cbz")
    name = b.get("name")
    if ordinals and name in ordinals:
        number = ordinals[name]
        out.update(archiveName=name, archiveNumber=number, sourceNumber=number)
        # Older clients treat a numeric title as the source ordinal even
        # for extras or series that start at a later episode.
        if name.isdecimal() and int(name) != number:
            out["name"] = f"第{number}章 · {name}"
    return out


def komga_image(path):
    s, base = komga()
    with s, s.get(base + path, timeout=12, allow_redirects=False, stream=True) as res:
        require(res.status_code == 200)
        data = bytearray()
        for chunk in res.iter_content(64 * 1024):
            require(len(data) + len(chunk) <= MAX)
            data.extend(chunk)
    return data, IMAGE_MIME[kind(data)]


def finish(d, m):
    key, out = book(m)
    if out.exists():
        require(out.is_file() and not out.is_symlink())
        shutil.rmtree(d, ignore_errors=True)
        return
    require(all((d / f"{i:05d}.page").is_file() for i in range(m["count"])))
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
        # The transfer lock serializes reservations. Write the mapping first:
        # a crash before link leaves a missing file, never a false positive.
        if m["source"] != "jm":
            rows = read_chapters(out.parent)
            rows[key[:16]] = dict(name=out.name, number=m["number"])
            save_chapters(out.parent, rows)
        os.link(tmp, out)  # no partial output and no clobber
        try:
            save_cover(d, out.parent)
            os.utime(out.parent, None)
        except OSError as error:
            logging.warning("Artwork unavailable: %s", type(error).__name__)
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


# Only publish a fixed set of metadata. Neither URLs nor exception strings
# (which can include credentials) belong in progress replies or logs.
def report(d, m, phase, **fields):
    row = snapshots.get(d.name)
    if row is None or phase in ("queued", "relay", "restored"):
        pages = list(d.glob("*.page"))
        row = dict(title=m["title"][:160], chapter=m["chapter"][:100], number=m["number"],
                   count=m["count"], saved=len(pages), size=sum(p.stat().st_size for p in pages))
    if phase != "downloading":
        fields["inFlight"] = []
    row = dict(row, phase=phase, updated=int(time.time()), **fields)
    with snapshot_lock:
        snapshots[d.name] = row
        if phase == "done":
            completed = [k for k, v in snapshots.items() if v["phase"] == "done"]
            if len(completed) > 20:
                del snapshots[min(completed, key=lambda k: snapshots[k]["updated"])]


def forget(d):
    with snapshot_lock:
        snapshots.pop(d.name, None)


def failure_code(error, packing=False):
    if isinstance(error, TransferError):
        return error.args[0]
    if isinstance(error, TimeoutError):
        return "timeout"
    if isinstance(error, socket.gaierror):
        return "dns"
    if isinstance(error, ssl.SSLError):
        return "tls"
    if isinstance(error, PermissionError):
        return "permission"
    if isinstance(error, OSError) and error.errno == errno.ENOSPC:
        return "storage"
    if packing:
        return "archive"
    return "invalid" if isinstance(error, ValueError) else "network"


def record_failure(d, m, error, page):
    code = failure_code(error, page == 0)
    report(d, m, "failed", error=code, page=page)
    logging.info("Transfer failed %s page %d %s", d.name[:10], page, code)
    try:
        write(d / "failure", json.dumps(dict(error=code, page=page)).encode())
    except OSError:
        pass


def thread_limit(value):
    require(type(value) is int and 1 <= value <= 16)
    return min(value, MAX_THREADS)


def enqueue(d, items, threads):
    job = {"nonce": secrets.token_hex(8), "items": items, "threads": threads}
    write(d / "job", json.dumps(job).encode())
    jobs.put((d, job["nonce"]))


def read_job(path):
    try:
        job = json.loads(path.read_bytes())
        require(isinstance(job, dict) and isinstance(job.get("nonce"), str))
        require(isinstance(job.get("items"), list) and job["items"])
        return job
    except FileNotFoundError:
        return None
    except ValueError:
        # A broken direct request can be retried through relay. Keep every page.
        logging.warning("Paused invalid queue entry %s", path.parent.name[:10])
        path.unlink(missing_ok=True)
        return None


def restore_jobs():
    for path in STAGE.glob("*/meta"):
        d = path.parent
        if not re.fullmatch("[0-9a-f]{64}", d.name):
            continue
        try:
            meta = json.loads(path.read_bytes())
            report(d, meta, "restored")
            report(d, meta, "paused")
            if (d / "failure").exists():
                reason = json.loads((d / "failure").read_bytes())
                report(d, meta, "failed", error=reason["error"], page=reason["page"])
        except (OSError, ValueError, KeyError, TypeError):
            logging.warning("Cannot read transfer metadata %s", d.name[:10])
    for path in STAGE.glob("*/job"):
        if not re.fullmatch("[0-9a-f]{64}", path.parent.name):
            continue
        try:
            job = read_job(path)
            if job is not None:
                if path.parent.name in snapshots:
                    report(path.parent, json.loads((path.parent / "meta").read_bytes()), "queued",
                           threads=thread_limit(job.get("threads", DEFAULT_THREADS)))
                jobs.put((path.parent, job["nonce"]))
        except OSError as error:
            logging.warning("Cannot restore job %s: %s", path.parent.name[:10], type(error).__name__)


def is_current_job(path, nonce):
    job = read_job(path)
    return job is not None and job["nonce"] == nonce


def worker():
    while True:
        process_job(*jobs.get())


def download_pages(d, job, meta):
    path, nonce = d / "job", job["nonce"]
    remaining = (i for i in range(meta["count"]) if not (d / f"{i:05d}.page").exists())
    active = set()
    pending = set()
    failure = []
    exhausted = False

    def progress(**fields):
        report(d, meta, "downloading", page=min(active, default=0),
               inFlight=sorted(active), **fields)

    def transfer(i):
        with lock:
            if failure or not is_current_job(path, nonce):
                return
            active.add(i + 1)
            progress()
        try:
            # Network I/O must not block status, pause, or other page requests.
            data = fetch(job["items"][i])
            with lock:
                if not is_current_job(path, nonce):
                    return
                save_page(d, i, data)
                row = snapshots[d.name]
                active.remove(i + 1)
                progress(saved=row["saved"] + 1, size=row["size"] + len(data))
        except Exception as exc:
            with lock:
                if not is_current_job(path, nonce):
                    return
                active.discard(i + 1)
                if not failure:
                    failure.append((i + 1, exc))
                progress()

    while True:
        with lock:
            if not is_current_job(path, nonce):
                for task in pending:
                    task.cancel()
                return None
            # Stop starting pages after a failure. Save successful peers that
            # were already in flight before recording the first error.
            limit = snapshots[d.name].get("threads", DEFAULT_THREADS)
            while not failure and not exhausted and len(pending) < limit:
                i = next(remaining, None)
                if i is None:
                    exhausted = True
                    break
                pending.add(page_pool.submit(transfer, i))
            if not pending:
                return failure[0] if failure else (0, None)
        done, pending = wait(pending, return_when=FIRST_COMPLETED)
        for task in done:
            task.result()


def process_job(d, nonce):
    p = d / "job"
    page = 0
    m = None
    try:
        with lock:
            job = read_job(p)
            if job is None or job["nonce"] != nonce:
                return
            m = json.loads((d / "meta").read_bytes())
        result = download_pages(d, job, m)
        if result is None:
            return
        page, error = result
        if error is not None:
            raise error
        with lock:
            if is_current_job(p, nonce):
                report(d, m, "packing", page=0)
                finish(d, m)
                report(d, m, "done", saved=m["count"])
    except Exception as e:
        try:
            with lock:
                if is_current_job(p, nonce):
                    p.unlink(missing_ok=True)
                    if m is not None:
                        record_failure(d, m, e, page)
        except OSError as error:
            logging.warning("Unable to pause %s: %s", d.name[:10], type(error).__name__)
    finally:
        jobs.task_done()


def status(d):
    return dict(
        state="queued" if (d / "job").exists() else "relay",
        received=sorted(int(p.stem) for p in d.glob("*.page")),
        key=d.name,
        **snapshots.get(d.name, {}),
    )


def route(path, b):
    if path == "/probe":
        kind(b)
        return {"hash": hashlib.sha256(b).hexdigest()}
    if path == "/libraries":
        return {
            "serverId": SERVER_ID,
            "jmIndex": True,
            "chapterStatus": 1,
            "transferStatus": 1,
            "originalFile": 1,
            "storageIndex": 1,
            "maxDownloadThreads": MAX_THREADS,
            "direct": bool(C.get("direct", True)),
            "ticketHeaders": ["x-image-ticket"],
            "roots": {
                k: v["name"]
                for k, v in C["roots"].items()
                if (BASE / component(k)).is_dir() and not linked_directory(BASE / k)
            },
        }
    if path == "/library/storage/list":
        query = json.loads(b)
        return storage_list(query["path"], query.get("index") is True)
    if path == "/library/storage/hash":
        stream, size, tag = original_book(json.loads(b)["path"])
        with stream:
            before = os.fstat(stream.fileno())
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
            after = os.fstat(stream.fileno())
            require(before.st_size == after.st_size == size and
                    before.st_mtime_ns == after.st_mtime_ns)
        return {"sizeBytes": size, "sha256": digest}
    if path == "/library/storage/cover":
        folder = storage_path(json.loads(b)["path"])
        for item in folder.iterdir():
            if (item.stem.casefold() in ("cover", "poster") and
                    item.suffix.lower() in (".png", ".jpg", ".jpeg", ".webp", ".gif", ".avif")
                    and not linked_directory(item) and item.is_file()):
                with item.open("rb") as fp:
                    data = fp.read(MAX + 1)
                return data, IMAGE_MIME[kind(data)]
        raise ValueError()
    if path == "/library/jm-index":
        root = json.loads(b)["root"]
        by_id, _ = library_index(root)
        return {n: items[0]["id"] for n, items in by_id.items() if len(items) == 1}
    if path == "/library/locate":
        m = json.loads(b)
        root = m["root"]
        require(target(m).is_dir())
        _, by_name = library_index(root)
        for item in by_name.get(Path(m["path"]).name, []):
            session, base = komga()
            with session:
                result = session.get(
                    f"{base}/api/v1/series/{item['id']}",
                    timeout=10,
                    allow_redirects=False,
                )
                if result.status_code == 200:
                    dest = destination(result.json())
                    if dest and dest["root"] == root and dest["path"] == m["path"]:
                        return {"id": item["id"]}
        return {"id": None}
    if path == "/library/series":
        m = json.loads(b)
        require(isinstance(m, dict))
        root = m.get("root")
        require(isinstance(root, str) and root in C["roots"])
        lib_id = C["roots"][root].get("id")
        require(isinstance(lib_id, str) and lib_id)
        page = m.get("page", 0)
        size = m.get("size", 24)
        require(type(page) is int and page >= 0)
        require(type(size) is int and 1 <= size <= 60)
        params = dict(library_id=lib_id, page=page, size=size, sort="created,desc")
        search = m.get("search")
        if isinstance(search, str):
            search = search.strip()
            if search:
                match = re.fullmatch(r"(JM)?([0-9]{1,12})-?", search, re.I)
                if match:
                    rows = library_index(root)[0].get(match[2], [])
                    if rows or match[1]:
                        start = page * size
                        return dict(
                            content=rows[start : start + size],
                            totalElements=len(rows),
                            page=page,
                            size=size,
                        )
                params["search"] = search[:100]
        s, base = komga()
        with s:
            res = s.get(
                f"{base}/api/v1/series",
                params=params,
                timeout=12,
                allow_redirects=False,
            )
            require(res.status_code == 200)
            data = res.json()
        require(isinstance(data, dict))
        content = data.get("content", [])
        require(isinstance(content, list))
        return {
            "content": [series_dto(x) for x in content],
            "totalElements": data.get("totalElements", page * size + len(content)),
            "page": data.get("page", page),
            "size": data.get("size", size),
        }
    match = re.fullmatch(r"/library/series/([A-Za-z0-9_-]{1,64})", path)
    if match:
        series_id = match.group(1)
        s, base = komga()
        with s:
            res = s.get(
                f"{base}/api/v1/series/{series_id}",
                timeout=12,
                allow_redirects=False,
            )
            require(res.status_code == 200)
            series = res.json()
            require(isinstance(series, dict))
            res = s.get(
                f"{base}/api/v1/series/{series_id}/books?unpaged=true&sort=number,asc",
                timeout=12,
                allow_redirects=False,
            )
            require(res.status_code == 200)
            books = res.json()
        if isinstance(books, dict):
            books = books.get("content")
        require(isinstance(books, list))
        info = series_dto(series, True)
        dest = info.get("destination")
        rows = read_chapters(target(dest)) if dest else {}
        ordinals = {v["name"][:-4]: v["number"] for v in rows.values()}
        items = []
        for book_row in books:
            row = book_dto(book_row, ordinals)
            if dest and row.get("cbz") and not book_row.get("deleted"):
                remote = Path(book_row["url"])
                if remote.parent == Path(series["url"]):
                    row["storagePath"] = "/".join([dest["root"], dest["path"], remote.name])
            items.append(row)
        return {
            "series": info,
            "books": items,
        }
    match = re.fullmatch(r"/library/series/([A-Za-z0-9_-]{1,64})/thumbnail", path)
    if match:
        return komga_image(f"/api/v1/series/{match.group(1)}/thumbnail")
    match = re.fullmatch(r"/library/books/([A-Za-z0-9_-]{1,64})/thumbnail", path)
    if match:
        return komga_image(f"/api/v1/books/{match.group(1)}/thumbnail")
    match = re.fullmatch(
        r"/library/books/([A-Za-z0-9_-]{1,64})/pages/([0-9]{1,5})", path
    )
    if match:
        book_id, number = match.groups()
        number = int(number)
        require(1 <= number <= 99999)
        return komga_image(f"/api/v1/books/{book_id}/pages/{number}")
    match = re.fullmatch(r"/library/progress/([A-Za-z0-9_-]{1,64})", path)
    if match:
        m = json.loads(b)
        require(isinstance(m, dict))
        payload = {}
        if "page" in m:
            page = m["page"]
            require(type(page) is int and page >= 1)
            payload["page"] = page
        if "completed" in m:
            completed = m["completed"]
            require(type(completed) is bool)
            payload["completed"] = completed
        require(payload)
        s, base = komga()
        with s:
            res = s.patch(
                f"{base}/api/v1/books/{match.group(1)}/read-progress",
                json=payload,
                timeout=12,
                allow_redirects=False,
            )
            require(res.status_code in (200, 204))
        return {"state": "saved"}
    if path == "/status/tasks":
        # Allow the phone to see the packing phase even while finish() is
        # holding the transfer lock. Published rows are never mutated.
        with snapshot_lock:
            snapshot = list(snapshots.values())
        rows = sorted(snapshot, key=lambda r: (
            r["phase"] not in ("downloading", "packing", "queued"), -r["updated"]))
        return {"tasks": rows[:100], "total": len(rows)}
    if path == "/status/chapters":
        return chapter_status(json.loads(b))
    if path == "/begin":
        m = json.loads(b)
        require(isinstance(m, dict))
        threads = thread_limit(m.pop("threads", DEFAULT_THREADS))
        items = m.pop("items", None)
        cover = m.pop("cover", None)
        key, out = book(m)
        if out.exists():
            require(out.is_file() and not out.is_symlink())
            if (STAGE / key).is_dir():
                forget(STAGE / key)
                shutil.rmtree(STAGE / key, ignore_errors=True)
            return dict(state="done", key=key)
        # Validate the entire replacement before touching resumable pages.
        if not C.get("direct", True):
            items = None
        if items is not None:
            require(isinstance(items, list) and len(items) == m["count"])
            require(all(
                isinstance(item, dict) and isinstance(item.get("url"), str)
                and isinstance(item.get("headers"), dict) for item in items
            ))
            items = [dict(url=x["url"], headers=direct_headers(x)) for x in items]
        if cover is not None:
            require(isinstance(cover, str) and len(cover) <= 8 * 1024**2)
            cover = base64.b64decode(cover, validate=True)
            kind(cover)
        d = STAGE / key
        d.mkdir(exist_ok=True, mode=0o700)
        if (d / "meta").exists():
            old = json.loads((d / "meta").read_bytes())
            if (d / "job").exists():
                return status(d)
            if old["count"] != m["count"] or old.get("layout") != m.get("layout"):
                shutil.rmtree(d)
                d.mkdir(mode=0o700)
        write(d / "meta", json.dumps(m).encode())
        if cover is not None:
            write(d / "cover", cover)
        if not (d / "job").exists():
            (d / "failure").unlink(missing_ok=True)
            if items:
                enqueue(d, items, threads)
            report(d, m, "queued" if items else "relay", threads=threads)
        return status(d)
    match = re.fullmatch(
        r"/(status|page|finish|pause|cancel)/([0-9a-f]{64})(?:/(\d{1,5}))?", path
    )
    require(match)
    action, key, index = match.groups()
    require((action == "page") == (index is not None))
    d = STAGE / key
    if not (d / "meta").is_file():
        return {"state": "gone"}
    if action == "status":
        request = json.loads(b) if b else {}
        if isinstance(request, dict) and "threads" in request and (d / "job").exists():
            limit = thread_limit(request["threads"])
            row = snapshots.get(key)
            if row and row.get("threads") != limit:
                job = read_job(d / "job")
                if job:
                    job["threads"] = limit
                    write(d / "job", json.dumps(job).encode())
                    with snapshot_lock:
                        snapshots[key] = dict(row, threads=limit)
        return status(d)
    if action in ("pause", "cancel"):
        (d / "job").unlink(missing_ok=True)
        if action == "cancel":
            shutil.rmtree(d)
            forget(d)
        else:
            report(d, json.loads((d / "meta").read_bytes()), "paused")
        return {"state": "stopped"}
    m = json.loads((d / "meta").read_bytes())
    require(not (d / "job").exists())
    if action == "page":
        require(0 <= int(index) < m["count"])
        row = snapshots.get(key)
        page_path = d / f"{int(index):05d}.page"
        previous = page_path.stat().st_size if page_path.exists() else 0
        try:
            save_page(d, int(index), b)
        except Exception as error:
            record_failure(d, m, error, int(index) + 1)
            raise
        if row and row["phase"] == "relay":
            with snapshot_lock:
                snapshots[key] = dict(row, page=int(index) + 1,
                                      saved=row["saved"] + int(not previous),
                                      size=row["size"] + len(b) - previous,
                                      updated=int(time.time()))
        else:
            report(d, m, "relay", page=int(index)+1)
        return {"state": "saved"}
    try:
        report(d, m, "packing", page=0)
        finish(d, m)
    except Exception as error:
        record_failure(d, m, error, 0)
        raise
    report(d, m, "done", saved=m["count"])
    return {"state": "done"}


def storage_path(relative):
    # The Bridge token grants access only to configured storage roots.
    require(isinstance(relative, str) and len(relative.encode()) <= 4096)
    parts = relative.split("/")
    require(1 <= len(parts) <= 32 and parts[0] in C["roots"])
    file = BASE
    for part in parts:
        require(part and not part.startswith(".") and len(part.encode()) <= 255)
        require(not re.search(r'[\\:\x00-\x1f]', part))
        file /= part
        require(not linked_directory(file))
    require(file.resolve(strict=True).is_relative_to(BASE / parts[0]))
    return file


def storage_list(relative, index=False):
    folder = storage_path(relative)
    require(folder.is_dir())
    tags = {}
    if index:
        try:
            tags = {row["name"]: (tag, row["number"])
                    for tag, row in read_chapters(folder).items()}
        except (ValueError, KeyError, TypeError, OSError):
            pass  # A damaged optional index must not hide readable CBZs.
    entries = []
    for item in folder.iterdir():
        name = item.name
        if name.startswith(".") or re.search(r'[\\:\x00-\x1f]', name):
            continue
        if linked_directory(item):
            continue
        if item.is_dir():
            entries.append(dict(name=name, directory=True))
        elif item.suffix.lower() == ".cbz" and item.is_file():
            entry = dict(name=name, directory=False, sizeBytes=item.stat().st_size)
            if name in tags:
                entry["tag"], entry["number"] = tags[name]
            entries.append(entry)
    return sorted(entries, key=lambda row: (not row["directory"], row["name"]))


def original_book(relative):
    file = storage_path(relative)
    require(file.suffix.lower() == ".cbz" and file.is_file())
    fd = os.open(file, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) |
                 getattr(os, "O_BINARY", 0) | getattr(os, "O_NONBLOCK", 0))
    stream = os.fdopen(fd, "rb")
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode))
        require(0 < info.st_size <= 1024**3)
        if os.name == "posix" and Path("/proc/self/fd").exists():
            require(Path(f"/proc/self/fd/{fd}").resolve(strict=True) == file)
        tag = fingerprint([relative, info.st_dev, info.st_ino, info.st_size,
                           info.st_mtime_ns, info.st_ctime_ns])
        return stream, info.st_size, f'"{tag}"'
    except Exception:
        stream.close()
        raise


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_original(self, relative):
        try:
            stream, total, tag = original_book(relative)
        except PermissionError:
            self.send_error(403)
            return
        except (ValueError, KeyError, TypeError, FileNotFoundError):
            self.send_error(404)
            return
        except (OSError, requests.RequestException):
            self.send_error(502)
            return
        with stream:
            start, end = 0, total - 1
            span = self.headers.get("Range")
            partial = span is not None and self.headers.get("If-Range", tag) == tag
            if partial:
                m = re.fullmatch(r"bytes=(\d{1,12})-(\d{0,12})", span)
                if m:
                    start = int(m[1])
                    if m[2]:
                        end = min(end, int(m[2]))
                if not m or start > end:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{total}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
            left = end - start + 1
            stream.seek(start)
            self.send_response(206 if partial else 200)
            self.send_header("Content-Type", "application/vnd.comicbook+zip")
            self.send_header("Content-Length", str(left))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Cache-Control", "private, no-store")
            self.send_header("ETag", tag)
            if partial:
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.end_headers()
            try:
                while left:
                    block = stream.read(min(256 * 1024, left))
                    if not block:
                        self.close_connection = True
                        return
                    self.wfile.write(block)
                    left -= len(block)
            except OSError:
                self.close_connection = True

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
            if self.path == "/library/storage/file":
                return Handler.send_original(self, json.loads(body)["path"])
            if self.path.startswith("/library/") or self.path == "/status/tasks":
                data = route(self.path, body)
            else:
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
        if isinstance(data, tuple):
            data, mime = data
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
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
                    forget(d)
        time.sleep(3600)


if __name__ == "__main__":
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("tls.pem", "tls.key")
    httpd = Server((C.get("bind", "127.0.0.1"), int(C.get("port", 8092))), Handler)
    restore_jobs()
    for fn in (worker, worker, cleanup):
        threading.Thread(target=fn, daemon=True).start()
    httpd.serve_forever()
