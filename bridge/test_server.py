"""Run with python -m unittest in the bridge directory. No live service required."""

import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
import zipfile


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
                {"media": str(self.root.parent), "roots": {"Books": {"name": "Test"}}}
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

    def begin(self, **kwargs):
        return self.b.route("/begin", json.dumps(self.m | kwargs).encode())

    def test_traversal(self):
        for path in ["../other", "/tmp", "foo//bar", "x\\y", ".hidden"]:
            with self.assertRaises(ValueError):
                self.begin(path=path)
        with self.assertRaises(ValueError):
            self.begin(root="Other")
        with self.assertRaises(ValueError):
            self.b.fetch({"url": "http://127.0.0.1/", "headers": {}})

    @unittest.skipIf(os.name == "nt", "symlink creation may require elevation")
    def test_symlink(self):
        (self.root / "link").symlink_to(self.root.parent, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.begin(path="link/sub")

    def test_resume_finish(self):
        key = self.begin()["key"]
        self.b.route("/page/" + key + "/1", self.image)
        with self.assertRaises(ValueError):
            self.b.route("/page/" + key + "/0", b"<html>denied</html>")
        self.assertEqual(self.begin()["received"], [1])
        self.assertFalse(list(self.root.rglob("*.cbz")))
        self.b.route("/page/" + key + "/0", self.image)
        self.b.route("/finish/" + key, b"")
        for timer in self.b.scans.values():
            timer.cancel()
        self.assertEqual(self.begin()["state"], "done")
        books = list(self.root.rglob("*.cbz"))
        self.assertEqual(len(books), 1)
        with zipfile.ZipFile(books[0]) as z:
            self.assertIsNone(z.testzip())
            self.assertEqual(z.read("00001.png"), self.image)
            self.assertIn(b"A &amp; B", z.read("ComicInfo.xml"))

    def test_cancel(self):
        key = self.begin()["key"]
        self.b.route("/cancel/" + key, b"")
        self.assertEqual(self.b.route("/status/" + key, b"")["state"], "gone")
