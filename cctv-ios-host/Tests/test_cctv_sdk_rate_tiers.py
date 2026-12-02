"""Contract tests for CCTV SDK multi-tier bitrate selection, 1080P default, and adaptive step-down.

Verifies:
1. CCTVNativeRateController defaults to 1080P (HSD, b=200-4000) matching the CDN-verified
   5-tier ladder (1080P _pd 3.2M / 720P _td 1.8M / 576P _ud 1.35M / 480P _hd 0.9M / 360P _md 0.6M),
   plus optional 1080P50, 4K, MAX, and Auto ABR tiers.
2. Descending track selection clamps to highest available <= target (never drops to lowest
   when a channel lacks 1080P/4K), handles Cicada HLS variant trackType == 3, and retries
   track locking on FirstRender / early periodic ticks if PrepareDone tracks are empty.
3. Scientific network-adaptive step-down & recovery state machine:
   5s startup grace, 30s sliding stall window (>=2 stalls) or >=4.5s continuous stall -> step down
   1 tier at a time with 12s cooldown, session-only (never overwrites preferredTierID),
   single-track guard, and 60s continuous smooth playback -> conservative step-up recovery.
4. Preserves CCTV-3/6/8 b=200-1200 narrow protection, VipRatePermission @"1", dynamic
   NativeChannelPreloader lookup, and UI entry points across Control Sheet, Catalog, Info, Settings.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(rel):
    return (SOURCES / rel).read_text(encoding="utf-8")


class CCTVSDKRateTiersContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rate_h = _read("CCTVNativeRateController.h")
        cls.rate_m = _read("CCTVNativeRateController.m")
        cls.sdk_h = _read("Include/CNPlayerSDK.h")
        cls.delegate_m = _read("CNPlayerSessionDelegate.m")
        cls.preloader_m = _read("NativeChannelPreloader.m")
        cls.playback_m = _read("RootViewController+Playback.m")
        cls.catalog_m = _read("RootViewController+Catalog.m")
        cls.metrics_m = _read("RootViewController+StreamMetrics.m")
        cls.root_m = _read("RootViewController.m")
        cls.sheet_h = _read("CCTVLiveControlSheetViewController.h")
        cls.sheet_m = _read("CCTVLiveControlSheetViewController.m")
        cls.settings_m = _read("SettingsViewController.m")

    def test_01_controller_defaults_to_1080p_and_defines_cdn_aligned_ladder(self):
        self.assertIn('NSString *const CCTVNativePreferredRatePreferenceKey = @"cctv.nativePreferredRate.v2";', self.rate_m)
        self.assertIn("return CCTVNativeRateTier1080P;", self.rate_m)
        for tier in (
            "CCTVNativeRateTierMax",
            "CCTVNativeRateTier4K",
            "CCTVNativeRateTier1080P50",
            "CCTVNativeRateTier1080P",
            "CCTVNativeRateTier720P",
            "CCTVNativeRateTier540P",
            "CCTVNativeRateTier480P",
            "CCTVNativeRateTier360P",
            "CCTVNativeRateTierAuto",
        ):
            self.assertIn(tier, self.rate_h)
            self.assertIn(tier, self.rate_m)
        # Exact CDN-verified windows from CCTV live stream analysis
        for win in ('@"b=200-4000"', '@"b=200-2100"', '@"b=200-1600"', '@"b=200-1000"', '@"b=200-700"'):
            self.assertIn(win, self.rate_m)

    def test_02_narrow_window_protection_for_cctv3_6_8_and_sdk_option_keys(self):
        self.assertIn('[lower isEqualToString:@"cctv3"] || [lower isEqualToString:@"cctv6"] || [lower isEqualToString:@"cctv8"]', self.rate_m)
        self.assertIn('if ([self isNarrowBitrateChannelID:channelID]) return @"b=200-1200";', self.rate_m)
        # Non-overlapping SDK CDN bands prevent IJK/Cicada from dropping to 360P (600kbps)
        for band in ('@"b=2200-4000"', '@"b=1600-2100"', '@"b=1300-1600"', '@"b=800-1200"', '@"b=200-700"'):
            self.assertIn(band, self.rate_m)
        for key in (
            'CNPlayerConfigOptionKey_DefaultRate',
            'CNPlayerConfigOptionKey_DefaultRateBitrate',
            'CNPlayerConfigOptionKey_VipRatePermission',
            'CNPlayerConfigOptionKey_LIVEBitrate_ADRange',
            'CNPlayerConfigOptionKey_CDNBitrate_info',
            'CNPlayerConfigOptionKey_RateName_info',
            'CNPlayerConfigOptionKey_RateBitrate_info',
        ):
            self.assertIn(key, self.rate_m)
        self.assertIn('opts[kSDKOptVipRatePermission] = @"1";', self.rate_m)
        self.assertNotIn('opts[kSDKOptDefaultRate] = @"AD";', self.rate_m)
        self.assertIn("+ (NSString *)adjustedUDRMURL:(NSString *)url channelID:(NSString *)channelID", self.rate_m)

    def test_03_cicada_track_selection_hls_variant_fix_and_descending_clamp(self):
        self.assertIn('NSSelectorFromString(@"getMediaInfo")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"selectTrack:")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"configVipRatePermission:")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"switchToRate:completionBlock:")', self.rate_m)
        # Must NOT blindly inject fake rates into channelConfigItem.bitratesArr; must read real videoRateItems
        self.assertNotIn('NSSelectorFromString(@"setBitratesArr:")', self.rate_m)
        self.assertIn('CCTVRateCollectSDKVideoRates', self.rate_m)
        self.assertIn('enforceRealSDKRateIfNeededForPlayer:', self.rate_m)
        # Must accept Cicada HLS variant trackType == 3 and exclude audio(1)/subtitle(2)
        self.assertIn("if (trackType == 1 || trackType == 2) continue;", self.rate_m)
        self.assertIn("(trackType == 3)", self.rate_m)
        # High-tier clamp must never drop to lowest track
        self.assertIn("if (maxHeight >= 1080 || maxHeight <= 0) {\n        return sortedTracks.firstObject;", self.rate_m)
        self.assertIn("- (void)switchToRate:(NSString *)rate completionBlock:", self.sdk_h)
        self.assertIn("- (void)configVipRatePermission:(BOOL)permission;", self.sdk_h)

    def test_04_scientific_network_adaptive_step_down_and_recovery(self):
        self.assertIn("kRateStartupGraceSeconds = 5.0;", self.rate_m)
        self.assertIn("kRateStallWindowSeconds = 30.0;", self.rate_m)
        self.assertIn("kRateStallCountThreshold = 2;", self.rate_m)
        self.assertIn("kRateSingleStallThreshold = 4.5;", self.rate_m)
        self.assertIn("kRateSwitchCooldownSeconds = 12.0;", self.rate_m)
        self.assertIn("kRateRecoveryStableSeconds = 60.0;", self.rate_m)
        self.assertIn("if (self.observedVideoTracks.count == 1 || self.observedSDKRates.count == 1)", self.rate_m)
        self.assertIn("noteFirstRenderForPlayer:", self.rate_m)
        self.assertIn("noteLoadState:", self.rate_m)
        self.assertIn("notePeriodicTickForPlayer:", self.rate_m)
        self.assertIn("performSessionStepDownForPlayer:", self.rate_m)
        self.assertIn("performSessionStepUpForPlayer:", self.rate_m)
        # Playback.m wires stall/recovery (11/12), periodic tick, and firstRender hooks
        self.assertIn("noteLoadState:state player:player channelID:self.channelID", self.playback_m)
        self.assertIn("notePeriodicTickForPlayer:player channelID:self.channelID", self.playback_m)
        self.assertIn("noteFirstRenderForPlayer:player channelID:self.channelID", self.playback_m)

    def test_05_playback_and_preloader_wiring_and_line_budget(self):
        self.assertLess(len(self.playback_m.splitlines()), 1800)
        self.assertNotIn("switchToRateNumber:", self.playback_m)
        self.assertEqual(self.playback_m.count("[CCTVNativeRateController enrichedConfigOptionsForChannelID:cid"), 2)
        self.assertIn("[CCTVNativeRateController adjustedUDRMURL:", self.playback_m)
        self.assertIn("[self.nativeRateController handleVDNReadyForPlayer:inst channelID:cid];", self.playback_m)
        self.assertIn("[self.nativeRateController handleVDNReadyForPlayer:player channelID:self.channelID];", self.playback_m)
        self.assertIn("[self.nativeRateController applyPreferredTrackOnPrepareDoneForPlayer:player channelID:self.channelID]", self.playback_m)
        self.assertIn('NSClassFromString(@"CCTVNativeRateController")', self.preloader_m)
        self.assertIn('NSSelectorFromString(@"enrichedConfigOptionsForChannelID:baseOptions:")', self.preloader_m)
        self.assertIn("player:vipRatePlayFailed:", self.delegate_m)
        self.assertIn("- (void)player:(id)player vipRatePlayFailed:(NSError *)error", self.metrics_m)
        self.assertIn("handleVIPRateFailureForPlayer:player channelID:self.channelID", self.metrics_m)
        self.assertIn("owner.livePeakBitrateBps = 0;", self.catalog_m)

    def test_06_ui_entry_points_across_control_sheet_routes_info_and_settings(self):
        self.assertIn("@property(nonatomic, copy, nullable) NSString *qualityLabel;", self.sheet_h)
        self.assertIn("@property(nonatomic, copy, nullable) dispatch_block_t onQuality;", self.sheet_h)
        self.assertIn('makeActionRowWithTitle:@"画质档位"', self.sheet_m)
        self.assertIn("sheet.onQuality = ^{ [weakSelf showNativeQualityPicker]; };", self.playback_m)
        self.assertIn("- (void)showNativeQualityPicker", self.catalog_m)
        self.assertIn('@"kind":@"quality"', self.catalog_m)
        self.assertIn('@{@"title": @"画质档位", @"value": tierText}', self.metrics_m)
        self.assertIn('@"action":@"defaultNativeRate"', self.settings_m)
        self.assertIn("- (void)presentNativeRatePicker:(NSIndexPath *)ip", self.settings_m)
        self.assertIn("CCTVNativePreferredRatePreferenceKey", self.root_m)


if __name__ == "__main__":
    unittest.main()
