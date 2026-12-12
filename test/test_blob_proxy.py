# Copyright 2026 Karim Akacem
# SPDX-License-Identifier: Apache-2.0
#
# Unit tests for user-data/common/blob-proxy.py request-path filtering.
# Run: python3 -m unittest discover -s test -p 'test_*.py'

import importlib.util
import os
import threading
import unittest
from http.server import HTTPServer
from urllib.error import HTTPError
from urllib.request import urlopen

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "blob_proxy", os.path.join(HERE, "..", "user-data", "common", "blob-proxy.py"))
blob_proxy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(blob_proxy)


class AllowedPathTest(unittest.TestCase):
    def test_accepts_beacon_api_paths(self):
        for path in [
            "/eth/v1/beacon/genesis",
            "/eth/v1/beacon/blobs/123",
            "/eth/v1/beacon/blobs/123?versioned_hashes=0x01" + "ab" * 31,
            "/eth/v1/beacon/blobs/123?versioned_hashes=0x01" + "ab" * 31 + "&versioned_hashes=0x01" + "cd" * 31,
            "/eth/v2/beacon/blocks/head",
            "/eth/v1/config/spec",
        ]:
            self.assertTrue(blob_proxy.is_allowed_path(path), path)

    def test_rejects_everything_else(self):
        for path in [
            "",
            "/",
            "/metrics",
            "/lighthouse/health",
            "/eth",
            "http://169.254.169.254/latest/meta-data/",
            "//evil.example/eth/v1",
            "/eth/../admin",
            "/eth/v1/%2e%2e/admin",
            "/eth/v1/beacon@evil.example",
            "/eth/v1/beacon/genesis#frag",
            "/eth/v1/beacon/genesis?x=1\r\nHost: evil",
        ]:
            self.assertFalse(blob_proxy.is_allowed_path(path), path)


class HandlerTest(unittest.TestCase):
    """The handler answers 400 before any outbound request for a rejected path."""

    @classmethod
    def setUpClass(cls):
        # No beacon configured: an allowed path would answer 502, a rejected
        # path must answer 400 without trying to proxy.
        blob_proxy.REAL_BEACON = ""
        cls.server = HTTPServer(("127.0.0.1", 0), blob_proxy.BlobProxyHandler)
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def status(self, path):
        try:
            with urlopen(f"http://127.0.0.1:{self.port}{path}", timeout=5) as r:
                return r.status
        except HTTPError as e:
            with e:
                return e.code

    def test_rejected_path_is_400(self):
        self.assertEqual(self.status("/metrics"), 400)
        self.assertEqual(self.status("/eth/../admin"), 400)

    def test_allowed_path_reaches_proxy(self):
        self.assertEqual(self.status("/eth/v1/beacon/genesis"), 502)


if __name__ == "__main__":
    unittest.main()
