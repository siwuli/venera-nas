"""Run with python -m unittest in the bridge directory. No live service required."""

import base64
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
import zipfile


class Managed:
    closed = False

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.closed = True


class FakeResponse(Managed):
    def __init__(self, payload=None, content=b"", status_code=200):
        self.payload = payload
        self.content = content
        self.status_code = status_code

    def iter_content(self, size):
        for i in range(0, len(self.content), size):
            yield self.content[i:i + size]

    def json(self):
        return self.payload


class FakeSession(Managed):
    def __init__(self, *responses):
        self.responses = list(responses)
        self.headers = {}
        self.auth = None
        self.trust_env = True
        self.calls = []

    def _call(self, method, url, **kwargs):
        if not self.responses:
            raise AssertionError("Unexpected Komga request")
        self.calls.append((method, url, kwargs))
        return self.responses.pop(0)

    def get(self, url, **kwargs):
        return self._call("GET", url, **kwargs)

    def post(self, url, **kwargs):
        return self._call("POST", url, **kwargs)


    def patch(self, url, **kwargs):
        return self._call("PATCH", url, **kwargs)


class RecordingHandler:
    def __init__(self, token, path, body=b""):
        self.path = path
        self.headers = {
            "Authorization": token,
            "Content-Length": str(len(body)),
        }
        self.rfile = io.BytesIO(body)
        self.wfile = io.BytesIO()
        self.sent = []
        self.close_connection = False

    def send_response(self, code):
        self.sent.append(("status", code))

    def send_header(self, name, value):
        self.sent.append((name, value))

    def end_headers(self):
        pass

    def send_error(self, code):
        self.sent.append(("error", code))


class TestBridge(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        work = Path(self.tmp.name)
        self.root = work / "media" / "Books"
        self.root.mkdir(parents=True)
        (work / "token").write_text("x" * 48)
        (work / "komga.json").write_text(
            json.dumps(
                {
                    "media": str(self.root.parent),
                    "roots": {"Books": {"name": "Test", "id": "lib-books"}},
                    "komga_url": "http://komga.test/",
                    "api_key": "secret",
                }
            )
        )
        src = Path(__file__).resolve().with_name("server.py")
        self.image = (src.parents[1] / "assets" / "app_icon.png").read_bytes()
        spec = importlib.util.spec_from_file_location("bridge_under_test", src)
        self.b = importlib.util.module_from_spec(spec)
        cwd = Path.cwd()
        media = os.environ.pop("MEDIA", None)
        try:
            os.chdir(work)
            spec.loader.exec_module(self.b)
        finally:
            os.chdir(cwd)
            if media is not None:
                os.environ["MEDIA"] = media
        self.m = dict(
            root="Books",
            path="测试/Series",
            title="A & B",
            id="42",
            number=1,
            count=2,
            ep="1",
            chapter="Start",
            source="demo",
        )

        def cancel_scans():
            for timer in self.b.scans.values():
                timer.cancel()

        self.addCleanup(cancel_scans)
        self.addCleanup(self.b.page_pool.shutdown)

    @property
    def series_dir(self):
        return self.root / "测试" / "Series"

    def begin(self, **kwargs):
        return self.b.route("/begin", json.dumps(self.m | kwargs).encode())

    def use_session(self, *responses):
        session = FakeSession(*responses)
        patcher = patch.object(self.b.requests, "Session", return_value=session)
        patcher.start()
        self.addCleanup(patcher.stop)
        return session

    def save_pages_and_finish(self, key, pages=None):
        pages = pages if pages is not None else [self.image] * self.m["count"]
        for i, data in enumerate(pages):
            self.b.route(f"/page/{key}/{i}", data)
        self.b.route(f"/finish/{key}", b"")

    def probe(self, **changes):
        data = {k: self.m[k] for k in ("root", "path", "source", "id")}
        data["chapters"] = [dict(ep=self.m["ep"], number=self.m["number"])]
        return self.b.route("/status/chapters", json.dumps(data | changes).encode())["chapters"]

    def test_relay_without_items_never_enqueues_direct_job(self):
        from unittest.mock import patch

        with patch.object(self.b, 'enqueue') as enqueue:
            response = self.begin()
            self.assertEqual(response['state'], 'relay')
            self.assertEqual(response['received'], [])
            self.assertEqual(self.begin()['state'], 'relay')
            enqueue.assert_not_called()

    def test_preflight_is_read_only_and_matches_begin(self):
        self.assertEqual(self.b.route("/libraries", b"")["chapterStatus"], 1)
        before = set(self.b.STAGE.iterdir())
        row = self.probe()[0]
        self.assertEqual(row["state"], "missing")
        self.assertEqual(before, set(self.b.STAGE.iterdir()))
        self.assertFalse(self.series_dir.exists())
        key = self.begin()["key"]
        self.assertEqual(row["key"], key)
        self.b.route(f"/page/{key}/0", self.image)
        self.assertEqual(self.probe()[0]["state"], "missing")
        self.assertEqual(self.b.status(self.b.STAGE / key)["received"], [0])
        self.b.route(f"/page/{key}/1", self.image)
        self.assertEqual(self.probe()[0]["state"], "ready")
        self.b.route(f"/finish/{key}", b"")
        self.assertEqual(self.probe()[0]["state"], "done")
        self.assertEqual(self.probe(id="other")[0]["state"], "missing")
        self.assertEqual(self.probe(path="other")[0]["state"], "missing")
        self.assertEqual(self.probe(source="other")[0]["state"], "missing")
        # Titles and chapter order can change while the task is paused.
        cbz = next(self.series_dir.glob("*.cbz"))
        cbz.rename(self.series_dir / ("renamed" + self.b.chapter_suffix(key)))
        rows = self.probe(chapters=[dict(ep="2", number=1), dict(ep="1", number=8)])
        self.assertEqual([r["state"] for r in rows], ["missing", "done"])
        self.assertEqual(self.begin(number=8)["state"], "done")

    def test_title_archives_preserve_order_and_identity(self):
        key = self.begin(chapter="01", number=12)["key"]
        self.save_pages_and_finish(key)
        output = self.series_dir / "01.cbz"
        self.assertTrue(output.is_file())
        self.assertEqual(self.probe()[0]["state"], "done")
        self.assertEqual(self.begin(chapter="renamed", number=99)["state"], "done")
        rows = self.b.read_chapters(self.series_dir)
        self.assertEqual(rows[key[:16]], {"name": "01.cbz", "number": 12})
        dto = self.b.book_dto(dict(name="01",number=1), {"01":12})
        self.assertEqual((dto["archiveName"],dto["archiveNumber"]), ("01",12))
        second = self.begin(ep="another", chapter="01", number=13)["key"]
        self.save_pages_and_finish(second)
        self.assertTrue((self.series_dir / "01 (2).cbz").is_file())
        output.unlink()
        self.assertEqual(self.probe()[0]["state"], "missing")
        self.assertEqual(self.probe(chapters=[dict(ep="another", number=13)])[0]["state"], "done")

    def test_unrelated_file_is_not_a_download(self):
        self.series_dir.mkdir(parents=True)
        foreign = self.series_dir / "Start.cbz"
        foreign.write_bytes(b"foreign")
        self.assertEqual(self.probe()[0]["state"], "missing")
        self.save_pages_and_finish(self.begin()["key"])
        self.assertEqual(foreign.read_bytes(), b"foreign")
        self.assertTrue((self.series_dir / "Start (2).cbz").exists())

    def test_legacy_tag_and_invalid_index(self):
        self.series_dir.mkdir(parents=True)
        key = self.b.chapter_key(self.m)
        legacy = self.series_dir / ("00001 Start" + self.b.chapter_suffix(key))
        legacy.write_bytes(b"existing")
        self.assertEqual(self.probe()[0]["state"], "done")
        self.assertEqual(self.begin()["state"], "done")
        self.b.save_chapters(self.series_dir, {key[:16]:dict(name="../x.cbz",number=1)})
        with self.assertRaises(ValueError):
            self.probe()

    def test_preflight_jm_and_invalid_targets(self):
        self.series_dir.mkdir(parents=True)
        (self.series_dir / "05.cbz").write_bytes(b"existing")
        batch = [dict(ep="abc", number=5), dict(ep="def", number=1)]
        self.assertEqual([r["state"] for r in self.probe(source="jm", chapters=batch)],
                         ["done", "missing"])
        for change in (dict(path="../wrong"), dict(root="unknown"),
                       dict(chapters=[]), dict(chapters=batch*65),
                       dict(chapters=[dict(ep="", number=False)])):
            with self.assertRaises(ValueError):
                self.probe(**change)
        (self.series_dir / "01.cbz").mkdir()
        with self.assertRaises(ValueError):
            self.probe(source="jm")

    def test_preflight_waits_for_direct_job(self):
        key = self.begin(items=[{"url":"https://example.invalid/", "headers":{}}]*2)["key"]
        self.assertEqual(self.probe()[0], dict(state="queued", ep="1", key=key))
        self.b.route(f"/pause/{key}", b"")
        self.assertEqual(self.probe()[0]["state"], "missing")

    def test_traversal(self):
        for path in ["../other", "/tmp", "foo//bar", "x\\y", ".hidden"]:
            with self.assertRaises(ValueError):
                self.begin(path=path)
        with self.assertRaises(ValueError):
            self.begin(root="Other")
        with self.assertRaises(ValueError):
            self.b.fetch({"url": "http://127.0.0.1/", "headers": {}})

    def make_directory_link(self, link, target):
        if os.name == "nt":
            # Directory junctions do not require the symlink privilege.
            import _winapi
            _winapi.CreateJunction(str(target), str(link))
        else:
            link.symlink_to(target, target_is_directory=True)

    def test_linked_directory(self):
        destination = self.root / "other"
        destination.mkdir()
        self.make_directory_link(self.root / "link", destination)
        with self.assertRaises(ValueError):
            self.begin(path="link/sub")
        self.assertEqual(list(destination.iterdir()), [])

    def test_linked_library_root(self):
        link = self.root.parent / "Alias"
        self.make_directory_link(link, self.root)
        self.b.C["roots"]["Alias"] = {"name": "Alias", "id": "other"}
        self.assertNotIn("Alias", self.b.route("/libraries", b"")["roots"])
        with self.assertRaises(ValueError):
            self.begin(root="Alias")

    def test_ticket_tied_to_origin(self):
        item = dict(url="https://example.org/image", headers={
            "X-Image-Ticket": "temp", "User-Agent": "reader", "Cookie": "secret",
            "Authorization": "private"})
        self.assertEqual(self.b.direct_headers(item), {"x-image-ticket": "temp", "user-agent": "reader"})
        with self.assertRaises(ValueError):
            self.b.direct_headers(item | dict(url="http://example.org/image"))
        with self.assertRaises(ValueError):
            self.b.direct_headers(item | dict(headers={"X-Image-Ticket": "bad\r\nheader"}))
        from unittest.mock import MagicMock
        first, second = MagicMock(), MagicMock()
        first.getresponse.return_value.status = 302
        first.getresponse.return_value.getheader.return_value = "https://cdn.example.org/image"
        reply = second.getresponse.return_value
        reply.status, reply.length = 200, len(self.image)
        reply.read.return_value = self.image
        with patch.object(self.b.socket, "getaddrinfo", return_value=[(0,0,0,0,("8.8.8.8", 443))]), \
                patch.object(self.b.http.client,"HTTPSConnection",side_effect=[first,second]):
            self.assertEqual(self.b.fetch(item), self.image)
        self.assertIn("x-image-ticket", first.request.call_args.kwargs["headers"])
        self.assertNotIn("x-image-ticket", second.request.call_args.kwargs["headers"])

    def test_live_progress_and_failure(self):
        item = dict(url="https://example.org/secret-link", headers={"X-Image-Ticket":"private-ticket"})
        first = self.begin(items=[item, item], threads=1)
        key = first["key"]
        self.assertEqual(first["phase"], "queued")
        def status():
            return self.b.route("/status/" + key, b"")
        observed = []
        def fetch(_):
            observed.append(status())
            if len(observed) == 2:
                raise self.b.TransferError("http_403")
            return self.image
        with patch.object(self.b, "fetch", side_effect=fetch):
            self.b.process_job(*self.b.jobs.get_nowait())
        self.assertEqual([r["page"] for r in observed], [1, 2])
        self.assertEqual(observed[1]["phase"], "downloading")
        self.assertEqual(observed[1]["saved"], 1)
        self.assertEqual(observed[1]["size"], len(self.image))
        self.assertEqual(status()["phase"], "failed")
        self.assertEqual(status()["error"], "http_403")
        self.assertEqual(status()["received"], [0])
        self.b.snapshots.clear()
        self.b.restore_jobs()
        panel = self.b.route("/status/tasks", b"")
        self.assertEqual(panel["tasks"][0]["error"], "http_403")
        self.assertNotIn("secret-link", str(panel))
        self.assertNotIn("private-ticket", str(panel))
        self.assertFalse((self.b.STAGE / key / "job").exists())
        self.begin(items=[item, item])
        with patch.object(self.b, "fetch",return_value=self.image) as mocked:
            self.b.process_job(*self.b.jobs.get_nowait())
        self.assertEqual(mocked.call_count, 1)
        row = self.b.route("/status/tasks", b"")["tasks"][0]
        self.assertEqual((row["phase"],row["saved"],row["size"]),("done",2,2*len(self.image)))
        self.assertNotIn("error", row)

    def test_adjust_threads_and_keep_order(self):
        items = [dict(url=f"https://example.org/{i}", headers={}) for i in range(8)]
        key = self.begin(items=items, count=8, threads=2)["key"]
        path = "/status/" + key
        self.assertEqual(self.b.route(path, b"")["threads"], 2)
        for bad in (0, -1, True, 5.5, 17, "3"):
            with self.assertRaises(ValueError):
                self.b.route(path, json.dumps({"threads":bad}).encode())
        gate = [threading.Event() for _ in items]
        entered = [threading.Event() for _ in items]
        def fetch(item):
            i = items.index(item)
            entered[i].set()
            if not gate[i].wait(5):
                raise TimeoutError()
            return self.image + bytes([i])
        with patch.object(self.b, "fetch", side_effect=fetch):
            worker = threading.Thread(target=self.b.process_job, args=self.b.jobs.get_nowait())
            worker.start()
            try:
                self.assertTrue(entered[1].wait(3))
                self.assertTrue(entered[0].wait(3))
                self.assertFalse(entered[2].is_set())
                self.b.route(path, b'{"threads":4}')
                gate[1].set()
                for i in (2, 3, 4):
                    self.assertTrue(entered[i].wait(3))
                self.assertEqual(self.b.route(path,b"")["inFlight"], [1,3,4,5])
                self.b.route(path, b'{"threads":1}')
                self.assertEqual(json.loads((self.b.STAGE/key/"job").read_bytes())["threads"],1)
                for i in (2, 3, 4):
                    gate[i].set()
                import time
                for _ in range(200):
                    if self.b.route(path,b"")["saved"]==4:
                        break
                    time.sleep(.01)
                self.assertFalse(entered[5].is_set())
            finally:
                for event in gate:
                    event.set()
                worker.join(8)
        self.assertFalse(worker.is_alive())
        with zipfile.ZipFile(next(self.root.rglob("*.cbz"))) as z:
            for i in range(8):
                self.assertEqual(z.read(f"{i+1:05d}.png"),self.image+bytes([i]))

    def test_concurrent_failure_keeps_successful_peers(self):
        items = [dict(url=f"https://example.org/{i}", headers={}) for i in range(4)]
        key = self.begin(items=items, count=4, threads=4)["key"]
        barrier = threading.Barrier(4, timeout=4)
        def fetch(item):
            barrier.wait()
            if item==items[2]:
                raise self.b.TransferError("http_429")
            return self.image
        with patch.object(self.b, "fetch", side_effect=fetch):
            self.b.process_job(*self.b.jobs.get_nowait())
        row = self.b.route("/status/"+key, b"")
        self.assertEqual(row["received"], [0,1,3])
        self.assertEqual((row["phase"],row["page"],row["error"]),("failed",3,"http_429"))
        self.assertEqual(row["inFlight"], [])

    def test_direct_disabled_and_stale_worker(self):
        item = dict(url="https://example.org",headers={})
        self.b.C["direct"]=False
        self.assertFalse(self.b.route("/libraries",b"")["direct"])
        self.assertEqual(self.begin(items=[item,item])["phase"], "relay")
        self.b.C["direct"]=True
        key = self.begin(items=[item,item])["key"]
        self.b.route("/pause/"+key,b"")
        self.b.process_job(*self.b.jobs.get_nowait())
        self.assertEqual(self.b.route("/status/"+key,b"")["phase"],"paused")
        self.b.route("/cancel/"+key,b"")
        self.assertEqual(self.b.route("/status/tasks", b"")["tasks"], [])

    def test_resume_finish(self):
        key = self.begin()["key"]
        self.b.route("/page/" + key + "/1", self.image)
        with self.assertRaises(ValueError):
            self.b.route("/page/" + key + "/0", b"<html>denied</html>")
        self.assertEqual(self.begin()["received"], [1])
        self.assertFalse(list(self.root.rglob("*.cbz")))
        self.b.route("/page/" + key + "/0", self.image)
        self.b.route("/finish/" + key, b"")
        self.assertEqual(self.begin()["state"], "done")
        books = list(self.root.rglob("*.cbz"))
        self.assertEqual(len(books), 1)
        with zipfile.ZipFile(books[0]) as z:
            self.assertIsNone(z.testzip())
            self.assertEqual(z.read("00001.png"), self.image)
            self.assertIn(b"A &amp; B", z.read("ComicInfo.xml"))

    def test_invalid_restart_keeps_resumable_pages(self):
        key = self.begin(layout="original")["key"]
        self.b.route(f"/page/{key}/0", self.image)
        for changes in (dict(count=True), dict(number=1.5), dict(cover="bad!"), dict(items=[])):
            with self.assertRaises(ValueError):
                self.begin(layout="other", **changes)
            self.assertEqual(self.b.route(f"/status/{key}", b"")["received"], [0])
        self.assertEqual(self.begin(layout="original")["received"], [0])
        self.assertEqual(self.begin(layout="new")["received"], [])

    def test_invalid_action_shapes_do_not_change_state(self):
        key = self.begin()["key"]
        for path in (f"/page/{key}", f"/cancel/{key}/1", f"/finish/{key}/0"):
            with self.assertRaises(ValueError):
                self.b.route(path, self.image)
        self.assertEqual(self.b.route(f"/status/{key}", b"")["state"], "relay")

    def test_corrupt_job_does_not_block_restart_or_remove_pages(self):
        item = {"url": "https://example.invalid/a", "headers": {}}
        key = self.begin()["key"]
        self.b.route(f"/page/{key}/0", self.image)
        bad = self.b.STAGE / key / "job"
        bad.write_bytes(b'{"nonce":')
        other = self.begin(ep="2")["key"]
        valid = self.b.STAGE / other / "job"
        valid.write_text(json.dumps({"nonce": "current", "items": [item, item]}))
        self.b.restore_jobs()
        self.assertEqual(self.b.jobs.get_nowait(), (valid.parent, "current"))
        self.assertFalse(self.b.is_current_job(valid, "old"))
        status = self.b.route(f"/status/{key}", b"")
        self.assertEqual(status["state"], "relay")
        self.assertEqual(status["received"], [0])

    def test_cancel(self):
        key = self.begin()["key"]
        self.b.route("/cancel/" + key, b"")
        self.assertEqual(self.b.route("/status/" + key, b"")["state"], "gone")

    def test_jm_filename(self):
        self.m.update(source="jm", number=1)
        with self.assertRaises(ValueError):
            self.begin(number=0)
        with self.assertRaises(ValueError):
            self.begin(number=100000000)
        key = self.begin()["key"]
        self.save_pages_and_finish(key)
        book = self.series_dir / "01.cbz"
        self.assertEqual(list(self.series_dir.glob("*.cbz")), [book])
        self.assertEqual(self.begin(), {"state": "done", "key": key})

    def test_cover_from_begin(self):
        cover = base64.b64encode(self.image).decode()
        key = self.begin(cover=cover)["key"]
        stage = self.b.STAGE / key
        meta = json.loads((stage / "meta").read_bytes())
        self.assertNotIn("cover", meta)
        self.assertEqual((stage / "cover").read_bytes(), self.image)
        jpg = b"\xff\xd8\xff" + b"x" * 20 + b"\xff\xd9"
        self.save_pages_and_finish(key, [jpg, self.image])
        self.assertEqual((self.series_dir / "cover.png").read_bytes(), self.image)
        self.assertFalse((self.series_dir / "cover.jpg").exists())
        self.assertEqual(list(self.series_dir.glob(".*.tmp")), [])

    def test_cover_not_overwritten(self):
        self.series_dir.mkdir(parents=True)
        old = b"existing-cover"
        (self.series_dir / "cover.jpg").write_bytes(old)
        cover = base64.b64encode(self.image).decode()
        key = self.begin(cover=cover)["key"]
        self.save_pages_and_finish(key)
        self.assertEqual((self.series_dir / "cover.jpg").read_bytes(), old)
        self.assertFalse((self.series_dir / "cover.png").exists())

    def test_do_not_publish_cover_if_archive_is_incomplete(self):
        key = self.begin()["key"]
        self.b.route(f"/page/{key}/0", self.image)
        with self.assertRaises(ValueError):
            self.b.route(f"/finish/{key}", b"")
        self.assertFalse(self.series_dir.exists())
        self.assertEqual(self.begin()["received"], [0])

    def test_preserve_poster_with_mixed_case_extension(self):
        self.series_dir.mkdir(parents=True)
        poster = self.series_dir / "Poster.JPEG"
        poster.write_bytes(b"custom")
        self.save_pages_and_finish(self.begin()["key"])
        self.assertEqual(poster.read_bytes(), b"custom")
        self.assertFalse((self.series_dir / "cover.png").exists())

    def test_already_imported_chapter_releases_staging(self):
        key = self.begin()["key"]
        _, out = self.b.book(self.m)
        out.parent.mkdir(parents=True)
        # The other writer has published a matching chapter, not just a
        # different chapter that happens to share the same title.
        self.b.save_chapters(out.parent, {key[:16]: dict(name=out.name, number=1)})
        out.write_bytes(b"external")
        self.assertEqual(self.begin()["state"], "done")
        self.assertFalse((self.b.STAGE / key).exists())
        self.assertEqual(out.read_bytes(), b"external")

    def test_cover_from_first_page(self):
        key = self.begin()["key"]
        self.save_pages_and_finish(key)
        self.assertEqual((self.series_dir / "cover.png").read_bytes(), self.image)

    def test_index_follows_capped_pages_and_deduplicates_overlaps(self):
        first = {"id": "s1", "name": "jm12-A"}
        second = {"id": "s2", "name": "JM13-B"}
        third = {"id": "s3", "name": "JM13-C"}
        session = self.use_session(
            FakeResponse({"content": [first], "totalElements": 3}),
            FakeResponse({"content": [first, second], "totalElements": 3}),
            FakeResponse({"content": [third], "totalElements": 3, "last": True}),
        )
        self.assertEqual(
            self.b.route("/library/jm-index", b'{"root":"Books"}'), {"12": "s1"}
        )
        self.assertEqual([call[2]["params"]["page"] for call in session.calls], [0, 1, 2])
        self.assertEqual(len(self.b.library_index("Books")[0]["13"]), 2)
        self.assertTrue(session.closed)

    def test_incomplete_index_never_replaces_good_snapshot(self):
        first = {"id": "s1", "name": "JM12-A"}
        self.use_session(
            FakeResponse({"content": [first], "totalElements": 1}),
            FakeResponse({"content": [first], "totalElements": 2}),
            FakeResponse({"content": [first], "totalElements": 2}),
        )
        self.b.library_index("Books")
        previous = self.b.indexes["Books"]
        self.b.invalidate_index("Books")
        with self.assertRaises(ValueError):
            self.b.library_index("Books")
        self.assertIs(self.b.indexes["Books"], previous)

    def test_missing_total_still_lists_results(self):
        self.use_session(FakeResponse({"content": [{"id": "a", "name": "A"}]}))
        result = self.b.route("/library/series", b'{"root":"Books"}')
        self.assertEqual(result["totalElements"], 1)

    def test_komga_sessions_closed_on_success_and_failure(self):
        for path, payload, responses in (
            ("/library/series", {"root": "Books"}, [FakeResponse({"content": []})]),
            ("/library/series/abc", {}, [FakeResponse({}), FakeResponse([])]),
            ("/library/progress/abc", {"page": 1}, [FakeResponse(status_code=204)]),
        ):
            with self.subTest(path=path):
                session = self.use_session(*responses)
                self.b.route(path, json.dumps(payload))
                self.assertTrue(session.closed)
                session = self.use_session(FakeResponse(status_code=503))
                with self.assertRaises(ValueError):
                    self.b.route(path, json.dumps(payload))
                self.assertTrue(session.closed)

    def test_scan_releases_its_session(self):
        session = self.use_session(FakeResponse(status_code=202))
        with patch.object(self.b.threading, "Timer"):
            self.b.scan("Books")
        self.assertEqual(session.calls[0][0], "POST")
        self.assertTrue(session.closed)
        self.assertEqual(self.b.versions["Books"], 1)

    def test_library_series(self):
        raw = {
            "id": "series-1",
            "name": "Series One",
            "booksCount": 4,
            "booksReadCount": 1,
            "booksUnreadCount": 2,
            "booksInProgressCount": 1,
            "created": "2026-01-01T00:00:00Z",
            "lastModified": "2026-01-02T00:00:00Z",
            "libraryId": "lib-books",
            "metadata": {"title": "drop me"},
        }
        expected = {
            k: raw[k]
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
        session = self.use_session(
            FakeResponse(
                {
                    "content": [raw],
                    "totalElements": 9,
                    "page": 3,
                    "size": 20,
                }
            )
        )
        search = "  " + "x" * 120 + "  "
        result = self.b.route(
            "/library/series",
            json.dumps(
                {"root": "Books", "page": 2, "size": 60, "search": search}
            ).encode(),
        )
        self.assertFalse(session.trust_env)
        self.assertEqual(session.headers, {"X-API-Key": "secret"})
        self.assertEqual(len(session.calls), 1)
        method, url, kwargs = session.calls[0]
        self.assertEqual(method, "GET")
        self.assertEqual(url, "http://komga.test/api/v1/series")
        self.assertEqual(
            kwargs["params"],
            {
                "library_id": "lib-books",
                "page": 2,
                "size": 60,
                "sort": "created,desc",
                "search": "x" * 100,
            },
        )
        self.assertEqual(kwargs["timeout"], 12)
        self.assertFalse(kwargs["allow_redirects"])
        self.assertEqual(
            result,
            {
                "content": [expected],
                "totalElements": 9,
                "page": 3,
                "size": 20,
            },
        )

    def test_library_series_defaults_and_validation(self):
        responses = [
            FakeResponse(
                {"content": [], "totalElements": 0, "page": 0, "size": 24}
            )
            for _ in range(2)
        ]
        session = self.use_session(*responses)
        self.b.route("/library/series", b'{"root":"Books"}')
        self.b.route(
            "/library/series",
            json.dumps({"root": "Books", "search": "   "}).encode(),
        )
        for _, _, kwargs in session.calls:
            self.assertEqual(
                kwargs["params"],
                {
                    "library_id": "lib-books",
                    "page": 0,
                    "size": 24,
                    "sort": "created,desc",
                },
            )
        for body in (
            {"root": "Other"},
            {"root": "Books", "page": -1},
            {"root": "Books", "size": 0},
            {"root": "Books", "size": 61},
        ):
            with self.assertRaises(ValueError):
                self.b.route("/library/series", json.dumps(body).encode())

    def test_library_series_detail(self):
        raw_series = {
            "id": "series_01-A",
            "name": "Series A",
            "booksCount": 2,
            "booksReadCount": 1,
            "booksUnreadCount": 1,
            "booksInProgressCount": 0,
            "created": "2026-01-01T00:00:00Z",
            "lastModified": "2026-01-02T00:00:00Z",
            "metadata": {
                "title": "Title",
                "summary": "Summary",
                "authors": [{"name": "Author", "role": "writer"}],
                "publisher": "ignored",
            },
            "libraryId": "ignored",
        }
        raw_books = [
            {
                "id": "book-1",
                "name": "Chapter 1",
                "number": 1,
                "created": "2026-01-03T00:00:00Z",
                "lastModified": "2026-01-04T00:00:00Z",
                "media": {
                    "pagesCount": 24,
                    "mediaType": "application/zip",
                    "status": "READY",
                    "bitrate": 123,
                },
                "readProgress": {
                    "page": 5,
                    "completed": True,
                    "readDate": "2026-01-05T00:00:00Z",
                    "lastModified": "2026-01-06T00:00:00Z",
                    "device": "ignored",
                },
                "seriesId": "ignored",
            },
            {
                "id": "book-2",
                "name": "Chapter 2",
                "number": 2,
                "created": "2026-01-07T00:00:00Z",
                "lastModified": "2026-01-08T00:00:00Z",
                "media": {
                    "pagesCount": 18,
                    "mediaType": "application/zip",
                    "status": "READY",
                },
                "readProgress": None,
                "seriesId": "ignored",
            },
        ]
        session = self.use_session(
            FakeResponse(raw_series), FakeResponse(raw_books)
        )
        result = self.b.route("/library/series/series_01-A", b"")
        self.assertEqual(
            result,
            {
                "series": {
                    "id": "series_01-A",
                    "name": "Series A",
                    "booksCount": 2,
                    "booksReadCount": 1,
                    "booksUnreadCount": 1,
                    "booksInProgressCount": 0,
                    "created": "2026-01-01T00:00:00Z",
                    "lastModified": "2026-01-02T00:00:00Z",
                    "metadata": {
                        "title": "Title",
                        "summary": "Summary",
                        "authors": [{"name": "Author", "role": "writer"}],
                    },
                },
                "books": [
                    {
                        "id": "book-1",
                        "name": "Chapter 1",
                        "number": 1,
                        "created": "2026-01-03T00:00:00Z",
                        "lastModified": "2026-01-04T00:00:00Z",
                        "media": {
                            "pagesCount": 24,
                            "mediaType": "application/zip",
                            "status": "READY",
                        },
                        "readProgress": {
                            "page": 5,
                            "completed": True,
                            "readDate": "2026-01-05T00:00:00Z",
                            "lastModified": "2026-01-06T00:00:00Z",
                        },
                    },
                    {
                        "id": "book-2",
                        "name": "Chapter 2",
                        "number": 2,
                        "created": "2026-01-07T00:00:00Z",
                        "lastModified": "2026-01-08T00:00:00Z",
                        "media": {
                            "pagesCount": 18,
                            "mediaType": "application/zip",
                            "status": "READY",
                        },
                        "readProgress": None,
                    },
                ],
            },
        )
        self.assertEqual(len(session.calls), 2)
        self.assertEqual(
            session.calls[0],
            (
                "GET",
                "http://komga.test/api/v1/series/series_01-A",
                {"timeout": 12, "allow_redirects": False},
            ),
        )
        self.assertEqual(
            session.calls[1],
            (
                "GET",
                "http://komga.test/api/v1/series/series_01-A/books"
                "?unpaged=true&sort=number,asc",
                {"timeout": 12, "allow_redirects": False},
            ),
        )

    def test_original_download(self):
        folder = self.root / "Series"
        folder.mkdir()
        book = folder / "第1话.cbz"
        data = b"PK" + bytes(range(256)) * 3000
        book.write_bytes(data)
        def fetch(span=None, tag=None, auth=None, path="Books/Series/第1话.cbz"):
            h = RecordingHandler(auth or self.b.TOKEN, "/library/storage/file",
                                 json.dumps({"path": path}).encode())
            if span:
                h.headers["Range"] = span
            if tag:
                h.headers["If-Range"] = tag
            self.b.Handler.do_POST(h)
            return dict(h.sent), h.wfile.getvalue()

        meta, full = fetch()
        self.assertEqual(meta["status"], 200)
        self.assertEqual(full, data)
        meta2, part = fetch("bytes=106-", meta["ETag"])
        self.assertEqual(meta2["status"], 206)
        self.assertEqual(part, data[106:])
        self.assertEqual(fetch("bytes=3-8")[1], data[3:9])
        self.assertEqual(fetch("bytes=106-", '"old"')[1], data)
        self.assertEqual(fetch("bytes=9999999-")[0]["status"], 416)
        self.assertEqual(fetch(auth="wrong")[0]["error"], 401)
        self.assertEqual(fetch(path="Books/../Series/x.cbz")[0]["error"], 404)
        self.assertEqual(fetch(path="Unknown/Series/a.cbz")[0]["error"], 404)
        (folder / "cover.jpg").write_bytes(self.image)
        self.assertEqual(self.b.route("/library/storage/cover", b'{"path":"Books/Series"}'),
                         (self.image, "image/png"))
        (folder / ".hidden.cbz").write_bytes(data)
        for file in ("cover.jpg", ".hidden.cbz"):
            self.assertEqual(fetch(path="Books/Series/" + file)[0]["error"], 404)
        self.assertEqual(self.b.route("/library/storage/list", b'{"path":"Books/Series"}'),
                         [dict(name=book.name, directory=False, sizeBytes=len(data))])
        self.b.save_chapters(folder, {"a"*16: dict(name=book.name, number=7)})
        rows = self.b.route("/library/storage/list", b'{"path":"Books/Series","index":true}')
        self.assertEqual((rows[0]["tag"],rows[0]["number"]),("a"*16,7))
        digest = self.b.route("/library/storage/hash",json.dumps({"path":"Books/Series/"+book.name}).encode())
        self.assertEqual(digest,dict(sizeBytes=len(data),sha256=self.b.hashlib.sha256(data).hexdigest()))
        for path in ["Books/../other.cbz", "Books/Series/cover.jpg", "Books/Series/.hidden.cbz"]:
            with self.assertRaises(ValueError):
                self.b.route("/library/storage/hash",json.dumps({"path":path}).encode())
        try:
            (folder / "link.cbz").symlink_to(book)
        except OSError:
            return
        self.assertEqual(fetch(path="Books/Series/link.cbz")[0]["error"], 404)

    def test_library_images(self):
        session = self.use_session(
            FakeResponse(content=self.image),
            FakeResponse(content=self.image),
            FakeResponse(content=self.image),
        )
        expected = (self.image, "image/png")
        self.assertEqual(
            self.b.route("/library/series/series-1/thumbnail", b""), expected
        )
        self.assertEqual(
            self.b.route("/library/books/book-1/thumbnail", b""), expected
        )
        self.assertEqual(
            self.b.route("/library/books/book-1/pages/12", b""), expected
        )
        self.assertEqual(
            [call[1] for call in session.calls],
            [
                "http://komga.test/api/v1/series/series-1/thumbnail",
                "http://komga.test/api/v1/books/book-1/thumbnail",
                "http://komga.test/api/v1/books/book-1/pages/12",
            ],
        )
        for _, _, kwargs in session.calls:
            self.assertEqual(
                kwargs, {"timeout": 12, "allow_redirects": False, "stream": True}
            )
        for path in (
            "/library/books/book-1/pages/0",
            "/library/books/book-1/pages/100000",
            "/library/series/bad.id/thumbnail",
        ):
            with self.assertRaises(ValueError):
                self.b.route(path, b"")

    def test_oversize_image_stops_stream_and_releases_connection(self):
        response = FakeResponse()

        def chunks(size):
            yield b"x" * 32
            yield b"y" * 32
            self.fail("should stop consuming after crossing limit")

        response.iter_content = chunks
        session = self.use_session(response)
        with patch.object(self.b, "MAX", 48), self.assertRaises(ValueError):
            self.b.komga_image("/thumbnail")
        self.assertTrue(response.closed)
        self.assertTrue(session.closed)

    def test_library_progress(self):
        session = self.use_session(
            FakeResponse(status_code=204),
            FakeResponse(status_code=200),
            FakeResponse(status_code=204),
        )
        result = self.b.route(
            "/library/progress/book-1",
            json.dumps({"page": 7, "completed": True}).encode(),
        )
        self.assertEqual(result, {"state": "saved"})
        method, url, kwargs = session.calls[0]
        self.assertEqual(method, "PATCH")
        self.assertEqual(
            url, "http://komga.test/api/v1/books/book-1/read-progress"
        )
        self.assertEqual(kwargs["json"], {"page": 7, "completed": True})
        self.assertEqual(kwargs["timeout"], 12)
        self.assertFalse(kwargs["allow_redirects"])
        self.b.route(
            "/library/progress/book-1",
            json.dumps({"page": 2}).encode(),
        )
        self.assertEqual(session.calls[1][2]["json"], {"page": 2})
        self.b.route(
            "/library/progress/book-1",
            json.dumps({"completed": False}).encode(),
        )
        self.assertEqual(session.calls[2][2]["json"], {"completed": False})
        for body in (
            {},
            {"page": 0},
            {"page": True},
            {"page": "1"},
            {"completed": 1},
            {"completed": None},
        ):
            with self.assertRaises(ValueError):
                self.b.route(
                    "/library/progress/book-1", json.dumps(body).encode()
                )
        with self.assertRaises(ValueError):
            self.b.route("/library/progress/bad.id", b"{}")

    def test_library_komga_errors(self):
        session = self.use_session(
            FakeResponse(status_code=404),
            FakeResponse(status_code=403),
        )
        with self.assertRaises(ValueError):
            self.b.route("/library/series/series-1/thumbnail", b"")
        with self.assertRaises(ValueError):
            self.b.route(
                "/library/progress/book-1",
                json.dumps({"page": 1}).encode(),
            )
        self.assertEqual(len(session.calls), 2)

    def test_handler_binary_response(self):
        self.use_session(FakeResponse(content=self.image))
        handler = RecordingHandler(
            self.b.TOKEN, "/library/series/series-1/thumbnail"
        )
        self.b.Handler.do_POST(handler)
        self.assertEqual(
            handler.sent,
            [
                ("status", 200),
                ("Content-Type", "image/png"),
                ("Content-Length", str(len(self.image))),
            ],
        )
        self.assertEqual(handler.wfile.getvalue(), self.image)

    def test_handler_komga_error_is_json(self):
        self.use_session(FakeResponse(status_code=404))
        handler = RecordingHandler(
            self.b.TOKEN, "/library/series/series-1/thumbnail"
        )
        self.b.Handler.do_POST(handler)
        self.assertEqual(handler.sent[0], ("status", 400))
        self.assertIn(("Content-Type", "application/json"), handler.sent)
        self.assertIn("error", json.loads(handler.wfile.getvalue().decode()))
