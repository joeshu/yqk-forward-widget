import unittest
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"
PLUGINS = ROOT / "Plugins"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestDeepP0Fixes(unittest.TestCase):
    def test_preview_asset_no_unsafe_assign(self):
        src = read(SOURCES / "MediaPlaybackViewController+Enhancements.m")
        self.assertNotIn("objc_setAssociatedObject(o, kHostPreviewAssetKey, asset, OBJC_ASSOCIATION_ASSIGN)", src)
        self.assertIn("gen.asset != asset", src)

    def test_mpv_destroy_waits_for_pip_teardown_group_forever_on_timeout(self):
        src = read(SOURCES / "MediaPlaybackMPVAdapter.m")
        self.assertIn("dispatch_group_notify(pipTeardownGroup, destroyQueue, finishDestroy)", src)

    def test_runtime_diagnostics_deadlock_and_nserror_apis(self):
        src = read(SOURCES / "RuntimeDiagnostics.m")
        set_enabled = src[src.index("- (void)setEnabled:(BOOL)enabled"):src.index("- (NSDictionary *)readSessionMarker")]
        sync_block = set_enabled[set_enabled.index("@synchronized (self)"):set_enabled.index("if (!changed)")]
        self.assertNotIn("recordEventSynchronously:", sync_block)
        self.assertNotIn("writeSessionMarker:", sync_block)
        self.assertIn("[reader seekToOffset:offset error:NULL]", src)
        self.assertIn("[reader readDataToEndOfFileAndReturnError:NULL]", src)
        self.assertIn("[reader closeAndReturnError:NULL]", src)
        self.assertIn("image_domain_backoff_started", src)
        self.assertIn("image_host", src)

    def test_lifecycle_coordinator_invokes_provider_outside_lock(self):
        src = read(SOURCES / "HostRuntimeLifecycleCoordinator.m")
        body = src[src.index("- (BOOL)isPlaybackActive"):src.index("#pragma mark - Leases")]
        self.assertNotIn("self.playbackProvider()", body)
        self.assertIn("return provider ? provider() : NO;", body)

    def test_app_delegate_avoids_background_root_vc_reads(self):
        src = read(SOURCES / "AppDelegate.m")
        self.assertIn("cachedRootPlaybackActive", src)
        self.assertIn("if (NSThread.isMainThread)", src)
        self.assertIn("#import <stdatomic.h>", src)

    def test_catalog_filter_safety_and_instance_version(self):
        src = read(SOURCES / "RootViewController+Catalog.m")
        self.assertIn("matchingOwnersSnapshot", src)
        self.assertNotIn("[owner subscriptionOwner:subOwner matchesLiveResourceSource:activeSource]", src)
        self.assertIn("[strongOwner.table numberOfRowsInSection:0]!=(NSInteger)oldShown.count", src)
        self.assertNotIn("static NSUInteger sLastIndexedCatalogVersion", src)
        self.assertIn("CCTVCatalogLastIndexedVersionKey", src)

    def test_epg_and_hls_route_probe_guards(self):
        epg = read(SOURCES / "EPGViewController.m")
        self.assertIn("key.length>5?[key substringFromIndex:5]:key", epg)
        probe = read(SOURCES / "HLSRouteProbe.m")
        self.assertIn("if (owner && !owner.cancelled && done) done(plain);", probe)

    def test_local_media_store_strict_bookmark_loading(self):
        src = read(SOURCES / "LocalMediaStore.m")
        self.assertIn("LocalMediaLoadBookmarksStrict", src)
        self.assertIn("NSPropertyListSerialization propertyListWithData:", src)
        self.assertNotIn("arrayWithContentsOfURL:plistURL]?:[NSMutableArray array]", src)

    def test_channel_sqlite_fts5_escaping_and_user_version(self):
        src = read(SOURCES / "ChannelSQLiteIndex.m")
        self.assertIn('stringByReplacingOccurrencesOfString:@"\\"" withString:@"\\"\\""', src)
        self.assertIn("PRAGMA user_version=1;", src)
        hl = read(SOURCES / "HostLibraryStore.m")
        self.assertIn("PRAGMA user_version=1;", hl)
        self.assertIn("rc != SQLITE_BUSY && rc != SQLITE_LOCKED", hl)

    def test_short_drama_mpv_lifecycle_and_active_guard(self):
        src = read(SOURCES / "ShortDramaVerticalFeedController.m")
        self.assertIn("key.integerValue == self.activeIndex && !slot.mpvTried", src)
        self.assertIn("[current.mpvAdapter pause];", src)
        self.assertGreaterEqual(src.count("[old.mpvAdapter.playerView removeFromSuperview];"), 1)
        self.assertIn("if (NSThread.isMainThread) [pv removeFromSuperview];", src)

    def test_pyhost_null_arg_guard(self):
        src = read(SOURCES / "PyHost.m")
        self.assertIn("if (!pyArg) { argumentsOK = NO; break; }", src)

    def test_js_plugin_runtime_host_fetch_loopback_validation(self):
        src = read(SOURCES / "JSPluginRuntime.m")
        self.assertIn('bridgeParts.path isEqual:@"/_cctvhost/host-fetch"', src)
        self.assertIn("if(bridgeURL&&bridgeLoopback)", src)

    def test_host_media_relay_ssrf_headers_and_png_cap(self):
        sys.path.insert(0, str(PLUGINS))
        try:
            import host_media_relay as relay
            cross = relay.scoped_headers(
                {"Referer": "https://user:pass@player.example.com/watch?token=secret#frag", "Origin": "https://player.example.com", "Authorization": "Bearer s"},
                ("https", "api.example.com:443"),
                "https://cdn.other.net/seg.ts",
            )
            self.assertEqual(cross.get("Referer"), "https://player.example.com/watch")
            self.assertNotIn("Authorization", cross)
            self.assertFalse(relay._is_public_network_host("::ffff:127.0.0.1"))
            self.assertFalse(relay._is_public_network_host("100.64.0.1"))
            self.assertFalse(relay._is_public_network_host("127.0.0.1"))
            self.assertFalse(relay._is_public_network_host("198.18.0.1"))
            self.assertTrue(relay._is_public_network_host("1.1.1.1"))
            self.assertTrue(relay._is_public_network_host("64:ff9b:1::1.1.1.1"))
            self.assertFalse(relay._is_public_network_host("64:ff9b:1::192.168.1.1"))
            orig_getaddrinfo = relay.socket.getaddrinfo
            try:
                relay.socket.getaddrinfo = lambda *a, **kw: [(relay.socket.AF_INET, relay.socket.SOCK_STREAM, 6, "", ("198.18.0.99", 443))]
                self.assertTrue(relay._is_public_network_host("alist.example.com", 443))
                relay.socket.getaddrinfo = lambda *a, **kw: [(relay.socket.AF_INET, relay.socket.SOCK_STREAM, 6, "", ("127.0.0.1", 443))]
                self.assertFalse(relay._is_public_network_host("rebind.example.com", 443))
                self.assertEqual(relay._classify_blocked_network_host("rebind.example.com", 443), "loopback")
            finally:
                relay.socket.getaddrinfo = orig_getaddrinfo
        finally:
            sys.path.remove(str(PLUGINS))
        src = read(PLUGINS / "host_media_relay.py")
        self.assertIn("threading.BoundedSemaphore(2)", src)
        self.assertIn("png_limit = 8 * 1024 * 1024", src)

    def test_media_service_location_response_close_and_route_headers(self):
        src = read(PLUGINS / "media-service.py")
        self.assertIn("from host_media_url import http_url", src)
        self.assertIn("if response is not None:\n                    response.close()", src)
        self.assertIn("url = http_url(url)\n                self.send_response(302)", src)
        self.assertIn("blocked_route_headers", src)

    def test_node_sandbox_argv_fs_and_zlib(self):
        src = read(PLUGINS / "node-plugin-host.cjs")
        self.assertIn("process.argv[3]=''", src)
        self.assertIn("writable?[owner.data]:[owner.data,owner.root,hostRuntimeDir]", src)
        self.assertIn("isWritableOpenFlag", src)
        self.assertIn("fromWritable=(name==='rename'||name==='link')", src)
        self.assertIn("maxOutputLength:32*1024*1024", src)

    def test_csp_adapter_jar_bomb_cap_and_set_dedup(self):
        src = read(PLUGINS / "csp_adapter.py")
        self.assertIn("info.file_size > 16 * 1024 * 1024", src)
        self.assertIn("seen_strs = set(inst.strings)", src)

    def test_redirect_and_webview_and_log_redactor(self):
        api = read(SOURCES / "MediaAPIClient.m")
        self.assertIn("BOOL downgrade=", api)
        self.assertIn('@[@"referer",@"origin"]', api)
        sync = read(SOURCES / "HostSyncRequest.m")
        self.assertIn("for (NSString *existingKey in redirect.allHTTPHeaderFields.allKeys)", sync)
        sniff = read(SOURCES / "MediaPlaybackSniffFetch.m")
        self.assertIn("for (NSString *existingKey in safe.allHTTPHeaderFields.allKeys)", sniff)
        web = read(SOURCES / "MediaWebViewController.m")
        self.assertIn("MediaWebHostIsLoopbackOrPrivate", web)
        self.assertIn("IN6_IS_ADDR_V4MAPPED", web)
        redactor = read(SOURCES / "HostLogRedactor.m")
        self.assertIn("(?:/|$|(?=[?#\\\\s]))", redactor)

    def test_tvbox_zip_slip_dlna_plugin_editor_and_xmltv_cap(self):
        tvbox = read(SOURCES / "TVBoxCatalogStore.m")
        self.assertIn("crc32(actualCRC", tvbox)
        self.assertIn("0120000", tvbox)
        self.assertIn("![dest hasPrefix:bundlePrefix]", tvbox)
        dlna = read(SOURCES / "HostDLNACastManager.m")
        self.assertIn("^urn:[A-Za-z0-9._:-]+$", dlna)
        self.assertIn("kHostDLNAMaxDescriptionBytes", dlna)
        editor = read(SOURCES / "PluginResourceDetailViewController.m")
        self.assertIn("URLByResolvingSymlinksInPath", editor)
        self.assertIn("![configPath hasPrefix:rootPrefix]", editor)
        xmltv = read(SOURCES / "XMLTVStore.m")
        self.assertIn("#import <float.h>", xmltv)
        self.assertIn("self.cache.count>=4", xmltv)

    def test_jar_cancel_dedup_and_node_rebind_lock(self):
        jar = read(SOURCES / "MediaJARRuntime.m")
        self.assertIn("@property(nonatomic) BOOL cancelDispatched;", jar)
        self.assertIn("dispatch_semaphore_t dlSema=self.downloaded;if(dlSema)dispatch_semaphore_signal(dlSema);", jar)
        node = read(SOURCES / "NodePluginRuntime.m")
        self.assertIn("rebindLock", node)
        self.assertIn("NSProcessInfo.processInfo.systemUptime", node)

    def test_second_wave_p0_fixes(self):
        diag = read(SOURCES / "RuntimeDiagnostics.m")
        self.assertIn("#import <fcntl.h>", diag)
        self.assertIn("#import <unistd.h>", diag)
        self.assertIn("#import <stdatomic.h>", diag)
        self.assertIn("RuntimeDiagnosticsWriteAll", diag)
        cicada = read(SOURCES / "MediaPlaybackCicadaAdapter.m")
        self.assertIn("detachAndStop", cicada)
        mpv = read(SOURCES / "MediaPlaybackMPVAdapter.m")
        self.assertIn('operation:@"backgroundQuiesceTimeout"', mpv)
        svc = read(PLUGINS / "media-service.py")
        self.assertIn("if client_ip not in ('127.0.0.1', '::1', '::ffff:127.0.0.1'):", svc)
        self.assertIn("urllib.parse.urlsplit(f'http://{host_header}')", svc)
        relay = read(PLUGINS / "host_media_relay.py")
        self.assertIn("Redirect to private or loopback host blocked", relay)
        node_host = read(PLUGINS / "node-plugin-host.cjs")
        self.assertIn("const esmHref=pathToFileURL(entry).href+'?v='", node_host)
        jar = read(SOURCES / "MediaJARRuntime.m")
        self.assertIn('[root stringByAppendingPathComponent:@"Runtimes"]', jar)
        pyhost = read(SOURCES / "PyHost.m")
        self.assertIn("ffmpegSlots = dispatch_semaphore_create(4);", pyhost)

    def test_wave5_loopback_tokens_mpv_json_cleanup_and_runtime_limits(self):
        sync = read(SOURCES / "HostSyncRequest.m")
        self.assertIn("HostBoundedResponse", sync)
        self.assertIn('@"X-CCTVHost-Token"', sync)
        self.assertIn("HostRedirectHeaders(request.allHTTPHeaderFields?:@{}", sync)

        subs = read(SOURCES / "RootViewController+Subscriptions.m")
        replace_fn = subs.split("- (void)replaceSubscription:", 1)[1].split("\n- (void)editProfile:", 1)[0]
        self.assertIn("PyHostControlToken()", replace_fn)
        self.assertIn("HostBoundedDataTask(request,10*1024*1024", replace_fn)
        self.assertNotIn("downloadTaskWithRequest:", replace_fn)

        detail = read(SOURCES / "PluginResourceDetailViewController.m")
        self.assertIn("healthProbeSession", detail)
        self.assertIn("PluginHealthProbeRedirectGuard", detail)
        self.assertIn("BOOL validFragment=", detail)
        self.assertGreaterEqual(detail.count('forHTTPHeaderField:@"X-CCTVHost-Token"'), 3)

        services = read(SOURCES / "ServicesViewController.m")
        self.assertIn('forHTTPHeaderField:@"X-CCTVHost-Token"', services)

        cfg = read(SOURCES / "ConfigCenterViewController.m")
        self.assertIn("ResourceHeaderProbeIsLoopbackURL", cfg)
        self.assertGreaterEqual(cfg.count('forHTTPHeaderField:@"X-CCTVHost-Token"'), 3)

        for name in ("MediaChannelProbe.m", "HLSRouteProbe.m", "XMLTVStore.m", "HostChannelSpeedTester.m"):
            src = read(SOURCES / name)
            self.assertNotIn('#import "PyHost.h"', src)
            self.assertIn('dlsym(RTLD_DEFAULT, "PyHostControlToken")', src)
            self.assertIn('forHTTPHeaderField:@"X-CCTVHost-Token"', src)

        speed = read(SOURCES / "HostChannelSpeedTester.m")
        self.assertIn("HostSpeedTesterDelegateProxy", speed)
        self.assertIn("completionHandler(NSURLSessionResponseCancel);", speed)
        self.assertIn("cancelledAfterHeaders", speed)

        modern_ui = read(SOURCES / "RootViewController+CatalogModernUI.m")
        self.assertIn('"probeURL": probeURLByID[channelID]', modern_ui)

        drama = read(SOURCES / "ShortDramaVerticalFeedController.m")
        self.assertIn("MediaPlaybackCicadaAdapterDelegate>", drama)
        self.assertIn("resolvedHeaders", drama)
        self.assertIn("- (void)teardownMPVOnSlot:", drama)
        self.assertIn("[neighbor.mpvAdapter pause];", drama)
        self.assertIn("- (void)handleActiveEpisodeDidFinishPlayback", drama)
        self.assertIn("- (void)cicadaAdapterDidComplete:(id)adapter", drama)
        self.assertIn("- (void)cicadaAdapter:(id)adapter didFailWithError:(NSError *)error", drama)
        self.assertIn("if (NSThread.isMainThread) [pv removeFromSuperview];", drama)
        self.assertIn("[old.mpvAdapter.playerView removeFromSuperview];", drama)

        backup = read(SOURCES / "HostBackup.m")
        self.assertIn("HostBackupJSONSafeValue", backup)
        importer = read(SOURCES / "TVBoxCatalogBulkImporter.m")
        self.assertIn("isValidJSONObject:headers", importer)
        jar_src = read(SOURCES / "MediaJARSource.h")
        self.assertGreaterEqual(jar_src.count("isValidJSONObject:"), 2)
        editor = read(SOURCES / "ServiceEditorViewController.m")
        self.assertIn("BOOL validOpt=", editor)
        tvbox_h = read(SOURCES / "TVBoxCatalogStore.h")
        self.assertIn("cleanupUncommittedBundleForCatalogID:", tvbox_h)
        tvbox = read(SOURCES / "TVBoxCatalogStore.m")
        self.assertIn("TVBoxJSONSafeValue", tvbox)
        self.assertIn("+ (void)cleanupUncommittedBundleForCatalogID:", tvbox)
        workflow = read(SOURCES / "ResourceImportWorkflowViewController.m")
        self.assertIn("ResourceImportCleanupUncommittedRow", workflow)
        self.assertIn("[TVBoxCatalogStore cleanupUncommittedBundleForCatalogID:", workflow)
        self.assertIn("[ServiceStore remove:", workflow)

        jar = read(SOURCES / "MediaJARRuntime.m")
        self.assertIn("@synchronized(queue){\n        if(queue.operationCount>=4)", jar)
        timeout_slice = jar.split("180*NSEC_PER_SEC", 1)[1].split("if(queueFull)", 1)[0]
        self.assertNotIn("releaseBridgeSlot();", timeout_slice)

        js = read(SOURCES / "JSPluginRuntime.m")
        self.assertIn("abandonedRuntimeCount", js)
        self.assertIn('errorWithDomain:@"JSPluginRuntime" code:8', js)

        pyhost = read(SOURCES / "PyHost.m")
        self.assertIn('(a == 169 && b == 254)', pyhost)
        self.assertIn('"follow_location"', pyhost)
        self.assertIn('hasPrefix:@"x-cctvhost-"', pyhost)
        self.assertIn("blockedFFmpegHeaders", pyhost)


if __name__ == "__main__":
    unittest.main()
