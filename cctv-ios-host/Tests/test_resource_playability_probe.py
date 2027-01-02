import pathlib
import re
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


class ResourcePlayabilityProbeTests(unittest.TestCase):
    def read_source(self, name: str) -> str:
        path = SOURCES / name
        self.assertTrue(path.exists(), f"Missing source file: {path}")
        return path.read_text(encoding="utf-8")

    def test_store_declares_five_states_keys_and_writeback_api(self):
        header = self.read_source("ResourcePlayabilityStore.h")
        impl = self.read_source("ResourcePlayabilityStore.m")

        for state in (
            "ResourcePlayabilityStateUnknown",
            "ResourcePlayabilityStatePlayable",
            "ResourcePlayabilityStateContentReady",
            "ResourcePlayabilityStateIndexOnly",
            "ResourcePlayabilityStateUnplayable",
        ):
            self.assertIn(state, header)

        for symbol in (
            "ResourcePlayabilityDidUpdateNotification",
            "keyForSubscriptionURL:",
            "keyForPluginServiceID:",
            "keyForCatalogID:",
            "siteKey:",
            "liveURL:",
            "keyForMediaSource:",
            "keyForConfigProfile:",
            "summaryForCatalog:",
            "badgeTextForRecord:",
            "recordPlaybackFirstFrameForSource:",
            "recordPlaybackTerminalFailureForSource:",
        ):
            self.assertIn(symbol, header)
            self.assertIn(symbol, impl)

        # Ensure debounced atomic persistence, LRU cap, and zero @try
        self.assertIn("ResourcePlayability-v1.json", impl)
        self.assertIn("NSDataWritingAtomic", impl)
        self.assertNotIn("@try", impl)

    def test_prober_implements_protocol_pipelines_ssrf_and_concurrency_caps(self):
        header = self.read_source("ResourcePlayabilityProber.h")
        impl = self.read_source("ResourcePlayabilityProber.m")

        for method in (
            "probeSubscriptionURL:",
            "probePluginService:",
            "probeCatalogSite:",
            "probeCatalogLive:",
            "probeCatalog:",
            "cancel",
        ):
            self.assertIn(method, header)

        # Must import MediaJARSource.h rather than declaring extern for static helper
        self.assertIn('#import "MediaJARSource.h"', impl)
        self.assertNotIn("extern void MediaJARAttachSource", impl)

        # SSRF guard, Range GET, MediaChannelProbe, VOD pipeline, douban/JAR handling
        self.assertIn("HostURLIsPublicDestinationInline", impl)
        self.assertIn("HostURLIsLoopback", impl)
        self.assertIn("bytes=0-65535", impl)
        self.assertIn("MediaChannelProbe", impl)
        self.assertIn("douban-index", impl)
        self.assertIn("jar-bridge", impl)
        self.assertIn("ResourcePlayabilityStateIndexOnly", impl)
        self.assertIn("ResourcePlayabilityStateContentReady", impl)
        self.assertIn("ResourcePlayabilityStatePlayable", impl)
        self.assertIn("ResourcePlayabilityStateUnplayable", impl)
        self.assertIn("batchPlaybackBusy", impl)
        self.assertNotIn("@try", impl)

    def test_playback_controller_writes_back_first_frame_and_terminal_failure(self):
        src = self.read_source("MediaPlaybackViewController.m")
        self.assertIn('#import "ResourcePlayabilityStore.h"', src)
        self.assertGreaterEqual(
            src.count("recordPlaybackFirstFrameForSource:"),
            2,
            "Expected both AVPlayer and Cicada/MPV first-frame writebacks",
        )
        self.assertIn("recordPlaybackTerminalFailureForSource:", src)

    def test_tvbox_catalog_vc_wires_probe_filter_badges_and_cleanup(self):
        src = self.read_source("TVBoxCatalogViewController.m")
        self.assertIn('#import "ResourcePlayabilityStore.h"', src)
        self.assertIn('#import "ResourcePlayabilityProber.h"', src)
        self.assertIn("tvbox.catalog.probe", src)
        self.assertIn("tvbox.catalog.playability-filter", src)
        self.assertIn("深度探测全部（含 JAR）", src)
        self.assertIn("ResourcePlayabilityDidUpdateNotification", src)
        self.assertIn("[_playabilityProber cancel]", src)
        self.assertIn("summaryForCatalog:", src)
        self.assertIn("badgeTextForRecord:", src)

    def test_config_center_wires_playability_without_breaking_speed_test_contract(self):
        src = self.read_source("ConfigCenterViewController.m")
        self.assertIn('#import "ResourcePlayabilityStore.h"', src)
        self.assertIn('#import "ResourcePlayabilityProber.h"', src)
        self.assertIn('self.probingResources?@"停止测速":@"一键测速"', src)
        self.assertIn("探测全部资源可播放性", src)
        self.assertIn("runPlayabilityProbeQueue:", src)
        self.assertNotIn("__weak __block void (^weakRunNext)", src)
        self.assertIn("ResourcePlayabilityDidUpdateNotification", src)
        self.assertIn("[_playabilityProber cancel]", src)
        self.assertIn("summaryForCatalog:", src)

    def test_media_browser_picker_shows_playability_badges(self):
        src = self.read_source("MediaBrowserViewController.m")
        self.assertIn('#import "ResourcePlayabilityStore.h"', src)
        self.assertIn("badgeTextForRecord:", src)
        self.assertIn("keyForCatalogID:catalogID liveURL:", src)

    def test_global_at_try_budget_preserved(self):
        total = 0
        for path in SOURCES.iterdir():
            if path.suffix in {".h", ".m", ".mm", ".c"} and path.is_file():
                total += len(re.findall(r"@try\b", path.read_text(encoding="utf-8", errors="ignore")))
        self.assertLess(total, 40, f"@try count {total} must remain strictly below 40")


if __name__ == "__main__":
    unittest.main()
