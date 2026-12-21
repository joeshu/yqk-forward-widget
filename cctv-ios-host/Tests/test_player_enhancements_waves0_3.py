import importlib.util
import pathlib
import struct
import sys
import unittest
import urllib.request
from unittest.mock import MagicMock, patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
PLUGINS = ROOT / "Plugins"
SOURCES = ROOT / "Sources"
SCRIPTS = ROOT / "Scripts"

if str(PLUGINS) not in sys.path:
    sys.path.insert(0, str(PLUGINS))


def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Wave2PythonRuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.smb2 = _load_module("host_smb2_w2", PLUGINS / "host_smb2.py")
        cls.dash = _load_module("host_dash_w2", PLUGINS / "host_dash.py")
        cls.relay = _load_module("host_media_relay_w2", PLUGINS / "host_media_relay.py")
        cls.servers = _load_module("host_media_servers_w2", PLUGINS / "host_media_servers.py")
        cls.service_src = (PLUGINS / "media-service.py").read_text(encoding="utf-8")

    def test_smb2_md4_rfc1320_vectors(self):
        self.assertEqual(self.smb2._md4(b"").hex(), "31d6cfe0d16ae931b73c59d7e0c089c0")
        self.assertEqual(self.smb2._md4(b"a").hex(), "bde52cb31de33e46245e05fbdbd6fb24")
        self.assertEqual(self.smb2._md4(b"abc").hex(), "a448017aaf21d8525fc10ae87aa6729d")

    def test_smb2_ntlmv2_auth_blob_structure(self):
        challenge = b"NTLMSSP\x00" + struct.pack("<I", 2) + b"\x00" * 12 + b"12345678" + b"\x00" * 8 + struct.pack("<HHI", 0, 0, 48)
        blob, sess_key = self.smb2._ntlmv2_auth_blob(challenge, "alice", "secret", "WORKGROUP")
        self.assertTrue(blob.startswith(b"NTLMSSP\x00" + struct.pack("<I", 3)))
        self.assertEqual(len(sess_key), 16)
        self.assertIn("alice".encode("utf-16le"), blob)
        self.assertIn("WORKGROUP".encode("utf-16le"), blob)

    def test_smb_open_forwards_credentials(self):
        srv_src = (PLUGINS / "host_media_servers.py").read_text(encoding="utf-8")
        self.assertIn("client.session_setup(self.config.get('username', ''), self.config.get('password', ''))", srv_src)
        smb_src = (PLUGINS / "host_smb2.py").read_text(encoding="utf-8")
        self.assertIn("0x0311", smb_src)

    def test_dash_clearkey_subtitles_and_codecs_metadata(self):
        mpd_protected = b"""<?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT10S">
          <Period>
            <AdaptationSet mimeType="video/mp4" frameRate="30000/1001">
              <ContentProtection schemeIdUri="urn:uuid:e2719d58-a985-b3c9-781a-b030af78d30e"/>
              <Representation id="v1" bandwidth="2000000" width="1920" height="1080" codecs="avc1.640028">
                <SegmentTemplate media="v_$Number$.m4s" initialization="v_init.m4s" duration="5" timescale="1" startNumber="1"/>
              </Representation>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="zh">
              <AudioChannelConfiguration value="2"/>
              <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2">
                <SegmentTemplate media="a_$Number$.m4s" initialization="a_init.m4s" duration="5" timescale="1" startNumber="1"/>
              </Representation>
            </AdaptationSet>
            <AdaptationSet mimeType="text/vtt" lang="en">
              <Representation id="s1" bandwidth="1000">
                <BaseURL>sub_en.vtt</BaseURL>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>"""
        with self.assertRaises(ValueError) as ctx:
            self.dash.parse_mpd(mpd_protected, "https://example.test/manifest.mpd")
        self.assertIn("dash_requires_license", str(ctx.exception))

        parsed = self.dash.parse_mpd(
            mpd_protected,
            "https://example.test/manifest.mpd",
            clearkey_keys={"00112233445566778899aabbccddeeff": "ffeeddccbbaa99887766554433221100"},
        )
        tracks = parsed["tracks"]
        video = [t for t in tracks if t["kind"] == "video"]
        audio = [t for t in tracks if t["kind"] == "audio"]
        subs = [t for t in tracks if t["kind"] == "subtitle"]
        self.assertTrue(video)
        self.assertTrue(audio)
        self.assertTrue(subs)
        self.assertEqual(subs[0]["language"], "en")
        self.assertEqual(video[0]["frameRate"], "29.970")
        self.assertEqual(audio[0]["channels"], "2")
        self.assertIn("clearkey", parsed)

    def test_relay_https_downgrade_blocked_and_http80_upgrade_allowed(self):
        redir = self.relay.ScopedRedirect()
        req_https = urllib.request.Request("https://cdn.example.test/a.m3u8")
        with self.assertRaises(Exception):
            redir.redirect_request(req_https, None, 302, "Found", {}, "http://cdn.example.test/b.m3u8")

        req_http = urllib.request.Request("http://cdn.example.test/a.m3u8")
        upgraded = redir.redirect_request(req_http, None, 302, "Found", {}, "https://cdn.example.test/a.m3u8")
        self.assertIsNotNone(upgraded)
        self.assertEqual(upgraded.full_url, "https://cdn.example.test/a.m3u8")

    def test_relay_ad_filter_hoists_key_and_map(self):
        playlist = "\n".join([
            "#EXTM3U",
            "#EXT-X-VERSION:6",
            '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.test/key.bin"',
            '#EXT-X-MAP:URI="https://cdn.example.test/init.mp4"',
            "#EXTINF:5.0,",
            "https://ad.example.test/ad_01.ts",
            "#EXTINF:5.0,",
            "https://ad.example.test/ad_02.ts",
            "#EXT-X-DISCONTINUITY",
        ] + [line for i in range(20) for line in ("#EXTINF:6.0,", f"https://cdn.example.test/main_{i:02d}.ts")] + ["#EXT-X-ENDLIST"])
        cleaned, dropped = self.relay._drop_spliced_ad_segments(playlist, "https://cdn.example.test/live.m3u8")
        self.assertEqual(dropped, 2)
        self.assertIn("#EXT-X-KEY:", cleaned)
        self.assertIn("#EXT-X-MAP:", cleaned)
        relay_src = (PLUGINS / "host_media_relay.py").read_text(encoding="utf-8")
        self.assertIn("gb18030", relay_src)
        self.assertIn("hev1", relay_src)
        self.assertIn("hvc1", relay_src)

    def test_relay_keep_alive_connection_header(self):
        h11 = MagicMock()
        h11.request_version = "HTTP/1.1"
        h11.protocol_version = "HTTP/1.1"
        h11.headers = {"Connection": "keep-alive"}
        self.assertEqual(self.relay.MediaRelay._connection_header(h11, True), "keep-alive")
        h10 = MagicMock()
        h10.request_version = "HTTP/1.0"
        h10.protocol_version = "HTTP/1.0"
        h10.headers = {}
        self.assertEqual(self.relay.MediaRelay._connection_header(h10, True), "close")

    def test_webdav_sidecar_subtitles_and_progress_api(self):
        dav_xml = b"""<?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
          <d:response><d:href>/dav/movie.mkv</d:href><d:propstat><d:prop><d:displayname>movie.mkv</d:displayname><d:resourcetype/></d:prop></d:propstat></d:response>
          <d:response><d:href>/dav/movie.srt</d:href><d:propstat><d:prop><d:displayname>movie.srt</d:displayname><d:resourcetype/></d:prop></d:propstat></d:response>
          <d:response><d:href>/dav/movie.ass</d:href><d:propstat><d:prop><d:displayname>movie.ass</d:displayname><d:resourcetype/></d:prop></d:propstat></d:response>
        </d:multistatus>"""
        adapter = self.servers.ServerSpider()
        adapter.kind = "webdav"
        adapter.base = "http://dav.test/dav/"
        adapter.origin = ("http", "dav.test")
        adapter.config = {"kind": "webdav", "url": "http://dav.test/dav/", "name": "DAV"}
        with patch.object(adapter, "_request", return_value=dav_xml):
            rows = adapter._dav("")
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["name"], "movie.mkv")
        self.assertEqual(len(rows[0]["subtitles"]), 2)

        emby = self.servers.ServerSpider()
        emby.kind = "emby"
        emby.base = "http://emby.test/"
        emby.user_id = "u1"
        emby.token = "t1"
        emby.config = {"kind": "emby", "url": "http://emby.test/", "userId": "u1", "token": "t1", "name": "Emby"}
        with patch.object(emby, "_request", return_value={}) as req_mock:
            ok = emby.report_playback_progress({"itemId": "123", "position": 45.0, "paused": False})
        self.assertTrue(ok)
        self.assertTrue(req_mock.called)

    def test_media_service_runtime_contracts(self):
        self.assertIn("self.media_slots = threading.BoundedSemaphore(24)", self.service_src)
        self.assertIn("media_relay_slot_rejected", self.service_src)
        self.assertIn("if operation == 'progress':", self.service_src)
        self.assertIn("report_playback_progress", self.service_src)
        self.assertIn("protocol_version = 'HTTP/1.1'", self.service_src)


class Waves0To3ObjCStructuralTests(unittest.TestCase):
    EXPECTED_NEW_FILES = [
        "HostPlaybackNetworkMonitor.h",
        "HostPlaybackNetworkMonitor.m",
        "HostPlayerStatsHUDView.h",
        "HostPlayerStatsHUDView.m",
        "HostPlaybackStallRecovery.h",
        "HostPlaybackStallRecovery.m",
        "MediaPlaybackViewController+Enhancements.h",
        "MediaPlaybackViewController+Enhancements.m",
        "HostDLNACastManager.h",
        "HostDLNACastManager.m",
        "HostVODFullscreenDrawerViewController.h",
        "HostVODFullscreenDrawerViewController.m",
        "HostLiveOverlayDrawerViewController.h",
        "HostLiveOverlayDrawerViewController.m",
    ]

    def test_new_wave_files_exist_and_avoid_forbidden_apis(self):
        for fname in self.EXPECTED_NEW_FILES:
            path = SOURCES / fname
            self.assertTrue(path.exists(), f"Missing {fname}")
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("UIBlurEffect", text, f"Forbidden UIBlurEffect in {fname}")
            self.assertNotIn("@available(iOS 16", text, f"Forbidden @available(iOS 16 in {fname}")

    def test_mpv_exported_symbols_strictly_mpv_prefixed(self):
        sym_path = SCRIPTS / "mpv_exported_symbols.txt"
        symbols = [
            line.strip()
            for line in sym_path.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        for sym in symbols:
            self.assertTrue(sym.startswith("_mpv_"), f"Unexpected symbol: {sym}")
        for required in (
            "_mpv_render_context_create",
            "_mpv_render_context_render",
            "_mpv_render_context_free",
            "_mpv_render_context_update",
        ):
            self.assertIn(required, symbols)

    def test_metal_and_network_frameworks_linked_everywhere(self):
        for rel in ("project.yml", "Scripts/ci-build.sh", "Scripts/ui-smoke.sh"):
            text = (ROOT / rel).read_text(encoding="utf-8")
            self.assertIn("Metal", text, f"Metal.framework missing in {rel}")
            self.assertIn("Network", text, f"Network.framework missing in {rel}")

    def test_line_budgets_strictly_enforced(self):
        for path in sorted(SOURCES.glob("RootViewController*.m")):
            with path.open(encoding="utf-8") as fh:
                count = sum(1 for _ in fh)
            self.assertLess(count, 1800, f"{path.name} exceeded 1800 lines: {count}")
        mpvc = SOURCES / "MediaPlaybackViewController.m"
        with mpvc.open(encoding="utf-8") as fh:
            count = sum(1 for _ in fh)
        self.assertLess(count, 3100, f"MediaPlaybackViewController.m exceeded 3100 lines: {count}")

    def test_liquid_glass_helper_usage_in_stats_hud_and_drawers(self):
        hud = (SOURCES / "HostPlayerStatsHUDView.m").read_text(encoding="utf-8")
        self.assertIn("HostMakeLiquidGlassView(YES, NO,", hud)
        self.assertIn("[glass.contentView addSubview:stack];", hud)
        for drawer in ("HostVODFullscreenDrawerViewController.m", "HostLiveOverlayDrawerViewController.m"):
            src = (SOURCES / drawer).read_text(encoding="utf-8")
            self.assertIn("HostMakeLiquidGlassView(", src, f"{drawer} should use HostMakeLiquidGlassView")
            self.assertNotIn("[UIGlassEffect effectWithStyle:", src, f"{drawer} should not bypass Reduce Transparency")

    def test_wave3_key_features_present(self):
        fs = (SOURCES / "MediaPlaybackFullscreenHost.m").read_text(encoding="utf-8")
        for needle in (
            "media-fullscreen-stats-hud",
            "UIControlEventValueChanged",
            "UIPinchGestureRecognizer",
            "AVRoutePickerView",
            "showAutoNextCountdownWithTitle:",
            "keyCommands",
        ):
            self.assertIn(needle, fs)
        lm = (SOURCES / "LocalMediaViewController.m").read_text(encoding="utf-8")
        self.assertIn("metadataQueue", lm)
        self.assertIn("AVAssetImageGenerator", lm)
        sd = (SOURCES / "ShortDramaVerticalFeedController.m").read_text(encoding="utf-8")
        for needle in (
            "reusablePlayerPool",
            "prerollAtRate:1.0",
            "HostDLNACastManager",
            "MediaPlaybackMPVAdapter",
            "sessionSupportsSkipInterval",
            "sessionSeekToTime:",
            "seekPanLinkedToScrollView",
            "HostMemoryBudgetDidTrimNotification",
        ):
            self.assertIn(needle, sd)

    def test_wave0_to_3_end_to_end_wiring_closure(self):
        import re

        live_sheet_h = (SOURCES / "CCTVLiveControlSheetViewController.h").read_text(encoding="utf-8")
        live_sheet_m = (SOURCES / "CCTVLiveControlSheetViewController.m").read_text(encoding="utf-8")
        live_engine = (SOURCES / "RootViewController+LiveEngine.m").read_text(encoding="utf-8")
        live_pb = (SOURCES / "RootViewController+Playback.m").read_text(encoding="utf-8")
        root_hdr = (SOURCES / "RootViewController_Internal.h").read_text(encoding="utf-8")
        mpvc_h = (SOURCES / "MediaPlaybackViewController.h").read_text(encoding="utf-8")
        mpvc_m = (SOURCES / "MediaPlaybackViewController.m").read_text(encoding="utf-8")
        enh_h = (SOURCES / "MediaPlaybackViewController+Enhancements.h").read_text(encoding="utf-8")
        enh_m = (SOURCES / "MediaPlaybackViewController+Enhancements.m").read_text(encoding="utf-8")

        # 1. Live overlay drawer wired via control sheet and 'd' key command
        self.assertIn("onOpenOverlayDrawer", live_sheet_h)
        self.assertIn("self.onOpenOverlayDrawer", live_sheet_m)
        self.assertIn("configureLiveControlSheetEnhancements:", root_hdr)
        self.assertIn("presentLiveOverlayDrawer", root_hdr)
        self.assertIn("[self configureLiveControlSheetEnhancements:sheet];", live_pb)
        self.assertIn("sheet.onOpenOverlayDrawer = ^{ [weakSelf presentLiveOverlayDrawer]; };", live_engine)
        self.assertIn('action:@selector(presentLiveOverlayDrawer) input:@"d"', live_engine)

        # 2. VOD drawer sleep timer wired
        self.assertIn("drawer.onSelectSleepMinutes =", enh_m)
        self.assertIn("configureMediaSleepTimerMinutes:", enh_m)

        # 3. Every KVC key & NSSelectorFromString in Enhancements resolves in MediaPlaybackViewController
        mpvc_all = mpvc_h + "\n" + mpvc_m
        for key in sorted(set(re.findall(r'Enh(?:Get|Set)Value\([^,]+,\s*@"([^"]+)"', enh_m))):
            has_prop = bool(re.search(rf"@property\b[^;]*\b{re.escape(key)}\b", mpvc_all))
            has_method = bool(re.search(rf"-\s*\([^)]+\)\s*{re.escape(key)}\b", mpvc_all))
            self.assertTrue(has_prop or has_method, f"Unresolved KVC key in Enhancements: {key}")
        for sel in sorted(set(re.findall(r'NSSelectorFromString\(@"([^"]+)"\)', enh_m))):
            base = sel.split(":")[0]
            self.assertRegex(mpvc_all, rf"-\s*\([^)]+\)\s*{re.escape(base)}\b", f"Unresolved selector: {sel}")
        self.assertNotIn("enterCicadaFullscreen", enh_m)
        self.assertIn("toggleCicadaFullscreen", enh_m)

        # 4. Fullscreen auto-next countdown wired end-to-end
        self.assertIn("presentFullscreenAutoNextCountdownIfPossibleWithConfirm:", enh_h)
        self.assertIn("showAutoNextCountdownWithTitle:", enh_m)
        self.assertIn("presentFullscreenAutoNextCountdownIfPossibleWithConfirm:", mpvc_m)

        # 5. Remote playback progress reporting wired end-to-end (plus Plex paused fix)
        self.assertIn("- (void)reportRemotePlaybackProgress:(NSTimeInterval)position duration:(NSTimeInterval)duration paused:(BOOL)paused completed:(BOOL)completed;", enh_h)
        self.assertIn("/api/v1/progress", enh_m)
        self.assertEqual(mpvc_m.count("[self reportRemotePlaybackProgress:"), 3)
        servers_src = (PLUGINS / "host_media_servers.py").read_text(encoding="utf-8")
        self.assertIn("state = 'paused' if paused else 'playing'", servers_src)

        # 6. No block-based notification observer leak in Enhancements
        self.assertNotIn("addObserverForName:", enh_m)
        self.assertIn("addObserver:self selector:@selector(refreshInlineStatsHUD)", enh_m)


if __name__ == "__main__":
    unittest.main()
