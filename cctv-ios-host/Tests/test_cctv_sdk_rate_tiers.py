"""Contract tests for CCTV SDK multi-tier high-bitrate selection and default MAX quality.

Verifies:
1. CCTVNativeRateController defines 8 tiers defaulting to MAX (highest quality),
   lifts NLOGIN b=200-1600 ceiling via VipRatePermission + LIVEBitrate_ADRange +
   wide-floor CDNBitrate_info, and preserves CCTV-3/6/8 b=200-1200 narrow protection.
2. PrepareDone selects highest/target CicadaPlayer track via getMediaInfo/selectTrack:
   and VDN ready enables configVipRatePermission: + expands channelConfigItem.bitratesArr.
3. NativeChannelPreloader uses enrichedConfigOptionsForChannelID: so preloaded
   channels do not regress to 540P (1.6M).
4. CNPlayerSessionDelegate forwards vipRatePlayFailed: and RootViewController
   handles graceful downgrade without crashing.
5. UI entry points exist across CCTVLiveControlSheetViewController, Catalog route
   sheet/panel, PlaybackInfo, and SettingsViewController.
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

    def test_01_controller_defaults_to_max_and_defines_full_multi_tier_ladder(self):
        self.assertIn('NSString *const CCTVNativePreferredRatePreferenceKey = @"cctv.nativePreferredRate.v1";', self.rate_m)
        self.assertIn("return CCTVNativeRateTierMax;", self.rate_m)
        for tier in (
            "CCTVNativeRateTierMax",
            "CCTVNativeRateTier4K",
            "CCTVNativeRateTier1080P50",
            "CCTVNativeRateTier1080P",
            "CCTVNativeRateTier720P",
            "CCTVNativeRateTier540P",
            "CCTVNativeRateTier360P",
            "CCTVNativeRateTierAuto",
        ):
            self.assertIn(tier, self.rate_h)
            self.assertIn(tier, self.rate_m)
        # Wide-floor windows prevent empty M3U8 while unlocking high bitrates.
        self.assertIn('@"b=200-25000"', self.rate_m)
        self.assertIn('@"b=200-20000"', self.rate_m)
        self.assertIn('@"b=200-8000"', self.rate_m)
        self.assertIn('@"b=200-4000"', self.rate_m)

    def test_02_narrow_window_protection_for_cctv3_6_8_and_sdk_option_keys(self):
        self.assertIn('[lower isEqualToString:@"cctv3"] || [lower isEqualToString:@"cctv6"] || [lower isEqualToString:@"cctv8"]', self.rate_m)
        self.assertIn('if ([self isNarrowBitrateChannelID:channelID]) return @"b=200-1200";', self.rate_m)
        for key in (
            'CNPlayerConfigOptionKey_DefaultRate',
            'CNPlayerConfigOptionKey_VipRatePermission',
            'CNPlayerConfigOptionKey_LIVEBitrate_ADRange',
            'CNPlayerConfigOptionKey_CDNBitrate_info',
            'CNPlayerConfigOptionKey_RateName_info',
            'CNPlayerConfigOptionKey_RateBitrate_info',
        ):
            self.assertIn(key, self.rate_m)
        self.assertIn('opts[kSDKOptVipRatePermission] = @"1";', self.rate_m)
        self.assertIn("+ (NSString *)adjustedUDRMURL:(NSString *)url channelID:(NSString *)channelID", self.rate_m)

    def test_03_cicada_track_selection_and_vdn_expansion_hooks(self):
        self.assertIn('NSSelectorFromString(@"getMediaInfo")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"selectTrack:")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"configVipRatePermission:")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"setBitratesArr:")', self.rate_m)
        self.assertIn('NSSelectorFromString(@"switchToRate:completionBlock:")', self.rate_m)
        self.assertIn("- (void)switchToRate:(NSString *)rate completionBlock:", self.sdk_h)
        self.assertIn("- (void)configVipRatePermission:(BOOL)permission;", self.sdk_h)

    def test_04_playback_and_preloader_wiring_and_line_budget(self):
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

    def test_05_ui_entry_points_across_control_sheet_routes_info_and_settings(self):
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
