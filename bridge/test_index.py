"""Run with python -m unittest discover -s bridge using temporary fixtures."""

import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock


class BridgeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        source = Path(__file__).resolve().with_name("server.py")
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.tmp.name)
        Path("media/books/JM1250-Test").mkdir(parents=True)
        Path("token").write_text("a" * 64)
        Path("komga.json").write_text(
            json.dumps({"roots": {"books": {"id": "abc", "name": "Books"}}})
        )
        spec = importlib.util.spec_from_file_location("bridge_fixture", source)
        self.s = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.s)
        self.spec = spec

    def test_identity(self):
        other = importlib.util.module_from_spec(self.spec)
        self.spec.loader.exec_module(other)
        self.assertEqual(self.s.route("/libraries", b"{}")["serverId"], other.SERVER_ID)

    def test_full_index_and_invalidation(self):
        client = MagicMock()
        self.s.komga = lambda: (client, "https://example.invalid")

        def get(url, params, **kwargs):
            start = params["page"] * params["size"]
            rows = [
                {"id": str(i), "name": f"JM{i}-Test", "libraryId": "abc"}
                for i in range(start, min(1251, start + params["size"]))
            ]
            return MagicMock(
                status_code=200,
                json=lambda: {
                    "content": rows,
                    "totalElements": 1251,
                    "size": params["size"],
                },
            )

        client.get.side_effect = get

        def query(keyword):
            return self.s.route(
                "/library/series",
                json.dumps(dict(root="books", search=keyword)).encode(),
            )

        self.assertEqual(query("JM1250-")["content"][0]["id"], "1250")
        self.assertEqual(query("1250")["totalElements"], 1)
        self.assertEqual(query("JM125")["totalElements"], 1)
        self.assertEqual(query("JM1251")["totalElements"], 0)
        self.assertEqual(client.get.call_count, 7)
        self.assertEqual(
            len(self.s.route("/library/jm-index", b'{"root":"books"}')), 1251
        )
        self.s.invalidate_index("books")
        query("JM1250")
        self.assertEqual(client.get.call_count, 14)

    def test_verified_relative_destination(self):
        client = MagicMock()
        self.s.komga = lambda: (client, "https://example.invalid")
        client.get.return_value = MagicMock(
            status_code=200, json=lambda: {"root": "/mnt/Komga"}
        )
        row = dict(name="JM1250-Test", url="/mnt/Komga/JM1250-Test", libraryId="abc")
        self.assertEqual(self.s.destination(row)["path"], row["name"])
        self.assertIsNone(self.s.destination(dict(row, url="/mnt/other/JM1250-Test")))
        self.assertIsNone(self.s.destination(dict(row, libraryId="unknown")))
