"""Execute the runtime used by home/category requests, including refresh races."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import sys
import threading
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Plugins'))
import host_media_runtime as media


class Engine:
    def __init__(self):
        self.calls = []
        self.lock = threading.Lock()
        self.entered = threading.Event()
        self.release = threading.Event()
        self.block_version = None
    def call(self, operation, args):
        with self.lock:
            self.calls.append((operation, dict(args)))
            version = len(self.calls)
        if version == self.block_version:
            self.entered.set()
            if not self.release.wait(3):
                raise RuntimeError('fixture release timed out')
        return {'list': [{'vod_id': str(version), 'vod_name': 'version ' + str(version)}]}
    def close(self):
        self.release.set()


class HomeRequestCacheTests(unittest.TestCase):
    def setUp(self):
        self.engine = Engine()
        self.runtime = media.MediaRuntime(self.engine)
    def tearDown(self):
        self.engine.release.set()
        self.runtime.close()

    def test_warm_home_request_returns_independent_results_without_engine_call(self):
        first = self.runtime.call('home', {'provider': 'a'})
        first['items'].clear()
        second = self.runtime.call('home', {'provider': 'a'})
        self.assertEqual(second['items'][0]['id'], '1')
        self.assertEqual(len(self.engine.calls), 1)

    def test_force_refresh_replaces_cached_home_and_preserves_byte_accounting(self):
        for operation in ('home', 'category', 'search'):
            args = {'provider': 'a', 'page': 1}
            self.runtime.call(operation, args)
            refreshed = self.runtime.call(operation, dict(args, forceRefresh=True))
            self.assertEqual(refreshed['items'][0]['id'], str(len(self.engine.calls)))
            self.assertEqual(self.runtime.call(operation, args), refreshed)
            self.assertEqual(self.runtime.cache_bytes, sum(len(entry[1]) for entry in self.runtime.cache.values()))

    def test_force_refresh_supersedes_an_older_request_without_repopulating_old_cache(self):
        self.engine.block_version = 1
        with ThreadPoolExecutor(max_workers=2) as threads:
            old = threads.submit(self.runtime.call, 'home', {'provider': 'a'})
            self.assertTrue(self.engine.entered.wait(1))
            try:
                fresh = threads.submit(self.runtime.call, 'home', {'provider': 'a', 'forceRefresh': True}).result(.5)
                self.assertEqual(fresh['items'][0]['id'], '2')
            finally:
                self.engine.release.set()
            with self.assertRaises(media.MediaError) as failure:
                old.result(2)
            self.assertEqual(failure.exception.code, 'REFRESHED')
        self.assertEqual(self.runtime.call('home', {'provider': 'a'})['items'][0]['id'], '2')
        self.assertEqual(len(self.engine.calls), 2)

    def test_simultaneous_refreshes_share_one_new_request(self):
        self.runtime.call('home', {'provider': 'a'})
        self.engine.block_version = 2
        waiter_entered = threading.Event()
        original_flight = media._MediaFlight
        class Flight(original_flight):
            def __init__(self):
                super().__init__()
                original_wait = self.ready.wait
                def wait(timeout=None):
                    waiter_entered.set()
                    return original_wait(timeout)
                self.ready.wait = wait
        with mock.patch.object(media, '_MediaFlight', Flight), ThreadPoolExecutor(max_workers=2) as threads:
            first = threads.submit(self.runtime.call, 'home', {'provider': 'a', 'forceRefresh': True})
            self.assertTrue(self.engine.entered.wait(1))
            second = threads.submit(self.runtime.call, 'home', {'provider': 'a', 'refresh': True})
            try:
                self.assertTrue(waiter_entered.wait(1))
            finally:
                self.engine.release.set()
            self.assertEqual(first.result(2), second.result(2))
        self.assertEqual(len(self.engine.calls), 2)

    def test_provider_and_filter_changes_do_not_reuse_another_listing(self):
        for provider, filters in [('a', {}), ('b', {}), ('a', {'year': '2026'})]:
            self.runtime.call('category', {'provider': provider, 'categoryId': '1', 'page': 1, 'filters': filters})
        self.assertEqual(len(self.engine.calls), 3)


if __name__ == '__main__':
    unittest.main()
