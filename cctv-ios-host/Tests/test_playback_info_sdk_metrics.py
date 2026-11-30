"""Regression tests for CNPlayerSDK live playback-info metrics and terminal timeout.

Covers:
1. Guarded CNPlayerSDK runtime introspection in NativeCDNPreference (+observedStreamMetricsForPlayer:)
   using @try/@catch KVC and respondsToSelector:/NSMethodSignature checks for verified SDK members
   (CNPlayer -> playerCore -> IJKFFMoviePlayerController/IJKFFMonitor/CicadaPlayer).
2. RootViewController+StreamMetrics.m SDK branch uses observedStreamMetricsForPlayer:, keeps route
   metadata w/h fallback, drops the catalog HTTP-probe sampleKBps bitrate hijack, and resolves
   missing resolution/bitrate/peak/fps to terminal "暂无" after firstRender + 10s (never stuck on
   "检测中" or "等待视频信息").
3. AVPlayer and Cicada branches remain intact; statEvent:value: consumes dictionary payloads;
   line budgets stay within limits.
"""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class PlaybackInfoSDKMetricsTests(unittest.TestCase):
    def test_01_native_cdn_preference_exposes_guarded_sdk_stream_metrics_helper(self):
        cdn_h = _read("NativeCDNPreference.h")
        cdn_m = _read("NativeCDNPreference.m")

        self.assertIn("+ (NSDictionary *)observedStreamMetricsForPlayer:(nullable id)player;", cdn_h)
        for token in (
            "+ (NSDictionary *)observedStreamMetricsForPlayer:(id)player",
            "CCTVSDKValueForKey(player, @\"playerCore\")",
            "CCTVSDKValueForKey(midCore, @\"playerCore\")",
            "CCTVSDKValueForKey(innerCore, @\"monitor\")",
            "CCTVSDKValueForKey(innerCore, @\"naturalSize\")",
            "CCTVSDKDoubleForKey(innerCore, @\"fpsAtOutput\")",
            "CCTVSDKDoubleForKey(innerCore, @\"fpsInMeta\")",
            "CCTVSDKDoubleForKey(monitor, @\"fps\")",
            "CCTVSDKInvokeNumericSelector(innerCore, @\"GetBitrate\")",
            "CCTVSDKDoubleForKey(monitor, @\"bitrate\")",
            "CCTVSDKDoubleForKey(player, @\"currentBitrate\")",
            "CCTVSDKStringForKey(monitor, @\"vcodec\")",
            "CCTVSDKStringForKey(monitor, @\"acodec\")",
            "CCTVSDKDoubleForKey(player, @\"bufferDuration\")",
            "NSSelectorFromString(@\"getCurrentTrack:\")",
            "@try",
            "@catch",
            "respondsToSelector:",
            "methodSignatureForSelector:",
        ):
            self.assertIn(token, cdn_m)

    def test_02_sdk_branch_uses_introspected_metrics_drops_probe_hijack_and_times_out_to_terminal(self):
        sm_m = _read("RootViewController+StreamMetrics.m")
        hdr = _read("RootViewController_Internal.h")

        self.assertIn("- (NSString *)formatBitrateMbps:(double)bps timedOut:(BOOL)timedOut;", hdr)
        self.assertIn(
            'if (bps <= 0 || isnan(bps) || isinf(bps)) return timedOut ? @"暂无" : @"检测中";',
            sm_m,
        )

        # Extract collectLiveStreamMetrics body
        start = sm_m.index("- (NSDictionary *)collectLiveStreamMetrics")
        end = sm_m.index("- (void)updateLiveQualityBadge", start)
        collector = sm_m[start:end]

        # SDK branch uses observedStreamMetricsForPlayer: and keeps route w/h fallback
        sdk_branch_start = collector.index("} else if (self.currentPlayer) {")
        sdk_branch = collector[sdk_branch_start:]
        self.assertIn("[NativeCDNPreference observedStreamMetricsForPlayer:self.currentPlayer]", sdk_branch)
        self.assertIn('self.requestedNativeRoute[@"w"]', sdk_branch)
        self.assertIn('self.requestedNativeRoute[@"h"]', sdk_branch)

        # SDK branch must NOT hijack catalog HTTP-probe sampleKBps as live bitrate
        self.assertNotIn("sampleKBps", collector)
        self.assertNotIn("channelTelemetryStore", collector)

        # Terminal timeout after firstRender + 10s for resolution, bitrate, peak, fps
        self.assertIn(
            "BOOL metricsTimedOut = self.firstRender && self.playStartedAt > 0 && (CACurrentMediaTime() - (self.playStartedAt + self.firstFrameSeconds)) >= 10.0;",
            collector,
        )
        self.assertIn('(metricsTimedOut ? @"暂无" : @"等待视频信息")', collector)
        self.assertIn("[self formatBitrateMbps:bitrateBps timedOut:metricsTimedOut]", collector)
        self.assertIn('(metricsTimedOut ? @"暂无" : @"—")', collector)

        # AVPlayer and Cicada branches remain intact
        self.assertIn("if (self.avPlayer.currentItem)", collector)
        self.assertIn("event.observedBitrate", collector)
        self.assertIn("at.nominalFrameRate", collector)
        self.assertIn("} else if (self.remoteAdapter) {", collector)
        self.assertIn("[self.remoteAdapter availableTracks]", collector)

    def test_03_stat_event_consumes_dictionary_payloads_and_line_budgets_hold(self):
        pb_m = _read("RootViewController+Playback.m")
        self.assertIn("if ([value isKindOfClass:NSDictionary.class])", pb_m)
        self.assertIn("self.livePeakBitrateBps = MAX(self.livePeakBitrateBps, bps);", pb_m)

        # Line budget guardrails
        self.assertLessEqual(len(_read("RootViewController.m").splitlines()), 1800)
        self.assertLessEqual(len(pb_m.splitlines()), 1800)
        self.assertLessEqual(len(_read("MediaPlaybackViewController.m").splitlines()), 3100)


if __name__ == "__main__":
    unittest.main()
