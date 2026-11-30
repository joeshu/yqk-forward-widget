"""Regression tests for the 1.98 device finding (2026-11-30, session f1cbc832):
MPV failed 3/3 m3u8 loads (-13 loading failed) while mp4 played fine and the
AVPlayer fallback worked every time. Root cause, proven against mpv v0.41.0
source (MPVKit 1.0.0): the adapter applied non-UA headers via
mpv_set_option_string(ctx, "http-header-fields-append", ...), but the "-append"
suffix is resolved only in the CLI/config parser (m_config_mogrify_cli_opt);
the C API path (mpv_set_option -> m_config_set_option) does an exact-name
lookup, so the call always returns MPV_ERROR_OPTION_NOT_FOUND (-5) and every
header is dropped -- including the X-CCTVHost-Token the local relay requires
(the relay gates / and /health on it). MPV's relay request then gets a 401
and the load fails; AVPlayer gets the token properly and plays.

Fix: collect non-UA/non-Referer headers pre-init, then append them with the
documented `change-list http-header-fields append` command after initialize
and before loadfile. Also report the numeric mpv error code alongside each
rejected option name in mpv_option_failed so the next device log shows the
errno directly.
"""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class Round20MPVRelayHeadersTests(unittest.TestCase):
    def test_01_no_http_header_fields_append_option_call(self):
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        # The CLI-only "-append" suffix must never be passed to mpv_set_option_string.
        # (The name still appears in explanatory comments describing why it is gone.)
        self.assertNotIn('mpvSetOptionString:ctx name:"http-header-fields-append"', mpv_m)
        self.assertNotIn('name:@"http-header-fields-append"', mpv_m)

    def test_02_headers_applied_via_change_list_after_init_before_loadfile(self):
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        # Declaration + implementation of the post-init header step.
        self.assertIn("- (void)applyPendingHTTPHeadersOnHandle:(mpv_handle *)ctx;", mpv_m)
        self.assertIn('"change-list", "http-header-fields", "append"', mpv_m)
        # Collected pre-init, not set as an option.
        self.assertIn("pendingHTTPHeaderFields", mpv_m)
        self.assertIn("[self.pendingHTTPHeaderFields addObject:field];", mpv_m)
        # Ordering inside prepareHandleWithSymbols: init -> observe -> apply
        # headers -> report -> loadfile.
        prepare = mpv_m[mpv_m.index("prepareHandleWithSymbols:"):]
        init_pos = prepare.index("syms->initialize(ctx)")
        apply_pos = prepare.index("[self applyPendingHTTPHeadersOnHandle:ctx];")
        report_pos = prepare.index('recordEvent:@"mpv_option_failed"')
        load_pos = prepare.index('loadCmd[] = {"loadfile"')
        self.assertLess(init_pos, apply_pos)
        self.assertLess(apply_pos, report_pos)
        self.assertLess(report_pos, load_pos)

    def test_03_ua_and_referer_still_set_as_pre_init_options(self):
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        self.assertIn('mpvSetOptionString:ctx name:"user-agent"', mpv_m)
        self.assertIn('mpvSetOptionString:ctx name:"referrer"', mpv_m)

    def test_04_option_failed_event_carries_numeric_error_codes(self):
        mpv_m = _read("MediaPlaybackMPVAdapter.m")
        self.assertIn("failedOptionCodes", mpv_m)
        self.assertIn('"option_error_codes"', mpv_m)
        self.assertIn("[self.failedOptionCodes addObject:@(err)];", mpv_m)
        self.assertIn("[self.failedOptionCodes removeAllObjects];", mpv_m)

    def test_05_relay_token_still_added_for_loopback_effective_url(self):
        vc_m = _read("MediaPlaybackViewController.m")
        # The token is what the relay gates on; the adapter fix only helps if
        # the VC still hands it over for loopback relay URLs.
        self.assertIn('mut[@"X-CCTVHost-Token"]=tok', vc_m)
        self.assertIn("isEffectiveLoopback", vc_m)
