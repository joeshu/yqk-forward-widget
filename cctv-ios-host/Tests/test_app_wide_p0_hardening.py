#!/usr/bin/env python3
"""Unit & contract tests for the App-Wide P0 Hardening & Enhancement waves (A–D)."""

import http.client
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST_ROOT = REPO_ROOT / "cctv-ios-host"
SOURCES = HOST_ROOT / "Sources"
PLUGINS = HOST_ROOT / "Plugins"
SCRIPTS = HOST_ROOT / "Scripts"


def read_text(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


class WaveACrashSafetyTests(unittest.TestCase):
    def test_a1_mpv_pip_teardown_synchronizes_before_terminate_destroy(self):
        src = read_text(SOURCES / "MediaPlaybackMPVAdapter.m")
        self.assertIn("pipRenderTeardownGroup", src)
        self.assertIn("dispatch_group_enter(teardownGroup)", src)
        self.assertIn("dispatch_group_leave(teardownGroup)", src)
        self.assertIn("dispatch_group_wait(pipTeardownGroup", src)

    def test_a2_pyhost_aes_ctr_lock_and_gil_release_on_objc_callbacks(self):
        src = read_text(SOURCES / "PyHost.m")
        self.assertIn("pthread_mutex_t lock;", src)
        self.assertIn("pthread_mutex_lock(&self->lock)", src)
        self.assertIn("pthread_mutex_destroy(&self->lock)", src)
        # pyHostWrite and pyThread release GIL around ObjC calls
        self.assertIn("Py_BEGIN_ALLOW_THREADS", src)
        self.assertIn("emitLogForIdentifier", src)

    def test_a3_memory_trim_dispatches_on_main_queue(self):
        coord = read_text(SOURCES / "HostMemoryBudgetCoordinator.m")
        self.assertIn("HostMemoryBudgetDidTrimNotification", coord)
        self.assertIn("dispatch_get_main_queue()", coord)
        feed = read_text(SOURCES / "ShortDramaVerticalFeedController.m")
        self.assertIn("trimOffscreenSlotsForMemoryPressure", feed)
        self.assertIn("NSThread.isMainThread", feed)

    def test_a4_catalog_filter_snapshots_catchup_indexes_on_main_thread(self):
        src = read_text(SOURCES / "RootViewController+Catalog.m")
        self.assertIn("catchupGroupSnapshot", src)
        self.assertIn("catchupCanonicalSnapshot", src)
        self.assertNotIn("return [owner channelSupportsCatchup:o];", src)

    def test_a5_playback_kvo_and_native_callbacks_hardened(self):
        src = read_text(SOURCES / "RootViewController+Playback.m")
        # No NSKeyValueObservingOptionInitial on status / readyForDisplay
        self.assertNotIn("forKeyPath:@\"status\" options:NSKeyValueObservingOptionInitial", src)
        self.assertNotIn("forKeyPath:@\"readyForDisplay\" options:NSKeyValueObservingOptionInitial", src)
        # Main-thread + generation guard on playerPeriodicTimeEvent and programPubicChanged
        for sel in (
            "- (void)player:(id)player programPubicChanged:(BOOL)isPublic {",
            "- (void)player:(id)player programPubicChanged:(BOOL)isPublic type:(NSUInteger)sourceType error:(NSError *)error {",
            "- (void)playerPeriodicTimeEvent:(id)player {",
        ):
            idx = src.find(sel)
            self.assertNotEqual(idx, -1, f"Missing {sel}")
            snippet = src[idx : idx + 320]
            self.assertIn("isMainThread", snippet)
            self.assertIn("playbackGeneration", snippet)

    def test_a6_jar_and_package_downloader_synchronization(self):
        jar = read_text(SOURCES / "MediaJARRuntime.m")
        self.assertIn("bridgeSlotReleased", jar)
        self.assertIn("@synchronized(ticket)", jar)
        self.assertIn("@synchronized(self)", jar)

        dl = read_text(SOURCES / "MediaPackageDownloader.m")
        prog_idx = dl.find("- (void)progress:(NSString *)stage {")
        self.assertNotEqual(prog_idx, -1)
        prog_body = dl[prog_idx : prog_idx + 420]
        self.assertIn("@synchronized(self)", prog_body)


class WaveBLiveAndPiPTests(unittest.TestCase):
    def test_b1_stop_playback_preserves_failure_overlay_and_route_picker(self):
        pb = read_text(SOURCES / "RootViewController+Playback.m")
        self.assertIn("v == self.playbackFailureOverlay || v == self.hiddenRoutePicker", pb)
        root = read_text(SOURCES / "RootViewController.m")
        idx = root.find("- (void)showPlaybackFailureOverlayWithMessage:")
        self.assertNotEqual(idx, -1)
        self.assertIn("self.playbackFailureOverlay.superview != self.playerBox", root[idx : idx + 420])

    def test_b2_auto_pip_wired_on_avlayer_and_mpv_background(self):
        pb = read_text(SOURCES / "RootViewController+Playback.m")
        self.assertIn("canStartPictureInPictureAutomaticallyFromInline=CCTVBoolPreference(@\"autoPiP\",NO)", pb)
        mpv = read_text(SOURCES / "MediaPlaybackMPVAdapter.m")
        idx = mpv.find("- (void)handleApplicationDidEnterBackground:(NSNotification *)note {")
        self.assertNotEqual(idx, -1)
        snippet = mpv[idx : idx + 1100]
        self.assertIn("self.pipController.isPictureInPictureActive || self.pipStarting || self.pipStartRequested", snippet)

    def test_b3_mpv_stats_methods_do_not_block_on_command_queue_sync(self):
        mpv = read_text(SOURCES / "MediaPlaybackMPVAdapter.m")
        self.assertIn("scheduleAsyncPlaybackStatsRefreshIfNeeded", mpv)
        snap_idx = mpv.find("- (NSDictionary<NSString *, id> *)playbackStatsSnapshot {")
        self.assertNotEqual(snap_idx, -1)
        self.assertNotIn("runOnCommandQueueSync:", mpv[snap_idx : snap_idx + 1200])
        stat_idx = mpv.find("- (NSDictionary<NSString *, id> *)playbackStatistics {")
        self.assertNotEqual(stat_idx, -1)
        stat_body = mpv[stat_idx : stat_idx + 1600]
        self.assertIn("if (NSThread.isMainThread)", stat_body)
        self.assertIn("[self scheduleAsyncPlaybackStatsRefreshIfNeeded];", stat_body)


class WaveCPersistenceAndDLNATests(unittest.TestCase):
    def test_c1_plist_sanitizers_and_eviction_cleanup(self):
        tvbox = read_text(SOURCES / "TVBoxCatalogStore.m")
        self.assertIn("TVBoxPlistSafeValue", tvbox)
        self.assertNotIn("![(NSString *)sExt length]", tvbox)
        self.assertIn("if(!catalog){[NSFileManager.defaultManager removeItemAtPath:bundleDir error:NULL];return nil;}", tvbox)
        self.assertIn("evictedIDs", tvbox)

        svc = read_text(SOURCES / "ServiceStore.m")
        self.assertIn("ServiceStorePlistSafeValue", svc)

    def test_c2_host_library_timestamp_and_fallback_mutators(self):
        lib = read_text(SOURCES / "HostLibraryStore.m")
        self.assertIn("HostLibraryTimestamp(", lib)
        self.assertIn("HostLibraryPlistSafeValue(", lib)
        self.assertGreaterEqual(lib.count("HostLibraryFallbackPendingKey"), 8)

    def test_c3_channel_sqlite_index_checks_steps_and_rolls_back(self):
        idx_src = read_text(SOURCES / "ChannelSQLiteIndex.m")
        self.assertIn("if (sqlite3_step(insStmt) != SQLITE_DONE)", idx_src)
        self.assertIn("sqlite3_close(self.db);", idx_src)
        self.assertIn("respondsToSelector:@selector(doubleValue)", idx_src)

    def test_c4_cache_image_loader_and_importer_hardening(self):
        cache = read_text(SOURCES / "MediaMetadataCache.m")
        self.assertIn("clearEpoch", cache)
        self.assertIn("isfinite([(NSNumber *)value doubleValue])", cache)
        self.assertGreaterEqual(cache.count("isValidJSONObject:"), 6)

        api = read_text(SOURCES / "MediaAPIClient.m")
        self.assertIn("isValidJSONObject:filters", api)
        self.assertIn("isValidJSONObject:bodyArgs", api)

        loader = read_text(SOURCES / "HostImageLoader.m")
        self.assertIn("pendingDiskWrites>=16", loader)
        self.assertIn("diskWritesSinceTrim>=50", loader)

        imp = read_text(SOURCES / "MediaPackageImporter.m")
        self.assertIn("@synchronized(ServiceStore.class)", imp)
        self.assertIn("NSString *ruleTitle=[rule[@\"title\"] isKindOfClass:NSString.class]", imp)

    def test_c5_dlna_bounds_monotonic_clock_and_xxe_disabled(self):
        dlna = read_text(SOURCES / "HostDLNACastManager.m")
        self.assertIn("kHostDLNAMaxLocations = 32", dlna)
        self.assertIn("kHostDLNAMaxDescriptionBytes = 256 * 1024", dlna)
        self.assertIn("shouldResolveExternalEntities = NO", dlna)
        self.assertIn("NSXMLParserResolveExternalEntitiesNever", dlna)
        self.assertIn("CACurrentMediaTime()", dlna)
        self.assertIn("HostDLNABoundedFetch", dlna)


class WaveDSecurityTests(unittest.TestCase):
    def test_d1_webview_and_subscription_token_contracts(self):
        web = read_text(SOURCES / "MediaWebViewController.m")
        self.assertIn("NSHTTPCookieSecure", web)
        self.assertIn("targetLoopback && !originLoopback", web)

        sub = read_text(SOURCES / "RootViewController+Subscriptions.m")
        self.assertIn("X-CCTVHost-Token", sub)

    def test_d2_host_service_runtime_strips_control_token_from_plugin_sessions(self):
        old_val = os.environ.get("CCTVHOST_CONTROL_TOKEN")
        try:
            os.environ["CCTVHOST_CONTROL_TOKEN"] = "unit-test-secret-token"
            spec = importlib.util.spec_from_file_location(
                "host_service_runtime_testmod", SCRIPTS / "host_service_runtime.py"
            )
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            self.assertEqual(mod._host_control_token, "unit-test-secret-token")
            session = mod.Session("third-party-plugin")
            self.assertNotIn("CCTVHOST_CONTROL_TOKEN", session.environment)
        finally:
            if old_val is None:
                os.environ.pop("CCTVHOST_CONTROL_TOKEN", None)
            else:
                os.environ["CCTVHOST_CONTROL_TOKEN"] = old_val

    def test_d3_ssrf_public_host_validation_blocks_loopback_and_private_ips(self):
        sys.path.insert(0, str(PLUGINS))
        try:
            import host_media_relay as hmr
            for blocked in ("127.0.0.1", "localhost", "::1", "10.0.0.1", "192.168.1.1", "172.16.0.5", "169.254.169.254", "0.0.0.0"):
                self.assertFalse(hmr._is_public_network_host(blocked, 443), f"Expected blocked: {blocked}")
            self.assertTrue(hmr._is_public_network_host("1.1.1.1", 443))
            self.assertTrue(hmr._is_public_network_host("8.8.8.8", 443))
        finally:
            if str(PLUGINS) in sys.path:
                sys.path.remove(str(PLUGINS))

    def test_d1_d3_media_service_token_enforcement_and_host_fetch_ssrf(self):
        sys.path.insert(0, str(PLUGINS))
        old_val = os.environ.get("CCTVHOST_CONTROL_TOKEN")
        server = None
        try:
            os.environ["CCTVHOST_CONTROL_TOKEN"] = "strict-token-123"
            spec = importlib.util.spec_from_file_location(
                "media_service_d_test", PLUGINS / "media-service.py"
            )
            ms = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(ms)

            class DummyRuntime:
                stopping = threading.Event()
                def health_status(self):
                    return {"ready": True}
                def call(self, op, args, *rest):
                    if op == "catalog":
                        return []
                    return {}

            server = ms.Server(("127.0.0.1", 0), DummyRuntime())
            t = threading.Thread(target=server.serve_forever, daemon=True)
            t.start()
            port = server.server_port

            for method, path in (
                ("GET", "/all.m3u"),
                ("GET", "/m3u"),
                ("GET", "/proxy?url=https://example.com"),
                ("GET", "/live/cctv1.m3u8"),
                ("HEAD", "/all.m3u"),
                ("HEAD", "/proxy?url=https://example.com"),
                ("HEAD", "/health"),
            ):
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                conn.request(method, path)
                resp = conn.getresponse()
                resp.read()
                conn.close()
                self.assertEqual(resp.status, 403, f"Unauthenticated {method} {path} should be 403")

            # Authorized HEAD /all.m3u succeeds
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
            conn.request("HEAD", "/all.m3u", headers={"X-CCTVHost-Token": "strict-token-123"})
            resp = conn.getresponse()
            resp.read()
            conn.close()
            self.assertEqual(resp.status, 200)

            # host-fetch blocks loopback SSRF even with valid host-fetch token
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
            body = json.dumps({"url": "https://127.0.0.1/secret"}).encode()
            conn.request(
                "POST",
                "/_cctvhost/host-fetch",
                body=body,
                headers={
                    "Content-Type": "application/json",
                    "X-CCTVHost-Host-Fetch": server.host_fetch_token,
                },
            )
            resp = conn.getresponse()
            data = resp.read().decode("utf-8", errors="ignore")
            conn.close()
            self.assertEqual(resp.status, 502)
            self.assertIn("non-public", data)
        finally:
            if server is not None:
                server.shutdown()
                server.server_close()
            if old_val is None:
                os.environ.pop("CCTVHOST_CONTROL_TOKEN", None)
            else:
                os.environ["CCTVHOST_CONTROL_TOKEN"] = old_val
            if str(PLUGINS) in sys.path:
                sys.path.remove(str(PLUGINS))

    def test_d2_node_plugin_host_syntax_and_security_contracts(self):
        res = subprocess.run(
            ["node", "--check", str(PLUGINS / "node-plugin-host.cjs")],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        js = read_text(PLUGINS / "node-plugin-host.cjs")
        self.assertIn("delete baseEnvironment.CCTVHOST_CONTROL_TOKEN", js)
        self.assertIn("插件文件访问超出资源沙盒目录", js)
        self.assertIn("host:'127.0.0.1'", js)

    def test_d3_pyhost_ffmpeg_and_jar_redirect_contracts(self):
        pyhost = read_text(SOURCES / "PyHost.m")
        self.assertIn('#import "ServiceStore.h"', pyhost)
        self.assertIn("protocol_whitelist", pyhost)
        self.assertIn("ServiceStore.directory", pyhost)
        jar = read_text(SOURCES / "MediaJARRuntime.m")
        self.assertIn('caseInsensitiveCompare:@"Host"', jar)
        self.assertIn("BOOL toPrivate=", jar)


if __name__ == "__main__":
    unittest.main()
