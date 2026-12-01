"""Self-selected live routes fix contract & behavior-model tests (2026-11-30 / 2026-12-01).

Covers BRIEF.md §4 requirements, R1–R4 first-frame gate rework, and F-UDRM-1..5:
- (a) User-selected SDK route failure (-12909) fails fast visibly with route
  label + error code and retains selected route; publicRequestFailed fallback
  to sdk_auto updates requestedNativeRoute / directNativeRouteActive / routeName
  and shows a visible fallback notice so '● 当前' stays consistent.
- (b) / R1–R2: statEvent == 3 (FirstRenderDidStart) alone never completes first
  frame. nativePlayerHasRenderedVideoFrame: accepts ONLY frame-measured signals
  (playerCore.fpsAtOutput > 0 or playerCore.monitor.fps > 0) with an attached
  non-empty player.view. Stream-metadata size disjuncts (width/height/naturalSize)
  and periodic ticks alone do NOT commit first frame; watchdog and periodic ticks
  serve strictly as re-check triggers.
- (c) No fabricated CNPlayerConfigOptionKey_DrmConfig or configSDK_CICADA_UDRMUrl:
  override on bare UDRM URLs.
- (d) Bounded 25s connect timeout on user_selected path retains selected route
  (recoverNativeStartupForReason: returns NO for directNativeRouteActive).
- (f) Both -12909 and publicRequestFailed emit playback_failed diagnostic events
  with error_code, error_domain, and error_message.
- (g) attachVideoView logs nil vs attached status on the URL path and is also
  invoked after prepareToPlay and on statEvent 2/3 & periodic ticks.
- (i) / R3: SDKStub.m models playerCore.fpsAtOutput and playerCore.monitor.fps
  with configurable smokeSetEmitFirstFrame:, and SmokeDriver.m exercises
  smokeSetEmitFirstFrame:NO to verify firstRender stays NO and watchdog stays armed.
- F-UDRM-1..5: playViaSDKURL: enriches bare UDRM URLs with contentid=2820180516001
  (plus b=200-8000 for CCTV /ldncctvcpud/, /ldocctvcpud/, /ldcctvcpud/ groups,
  except b=200-1200 for CCTV-3/6/8 per the SDK's own fallback data),
  emits udrm_url_authorized + native_playback_start_requested authorization fields,
  and SDKStub models bare UDRM URLs failing with -12909 while contentid-bearing
  UDRM URLs are accepted.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"
UISMOKE = ROOT / "Tests" / "UISmoke"


def _read(path):
    return path.read_text(encoding="utf-8")


class FirstFrameGateModel:
    """Behavior mirror of statEvent:3 + narrowed nativePlayerHasRenderedVideoFrame:.

    Only frame-measured rates (fps_at_output > 0 or monitor_fps > 0) with an
    attached non-empty view count as rendered-frame evidence. Container/metadata
    dimensions (width/height) and periodic clock ticks never commit by themselves;
    ticks only re-trigger the gate check.
    """

    def __init__(self):
        self.first_render = False
        self.first_render_start_observed = False
        self.spinner_animating = True
        self.watchdog_active = True
        self.recorded_events = []

    @staticmethod
    def has_real_frame(view_attached, view_non_empty, fps_at_output=0.0, monitor_fps=0.0):
        if not (view_attached and view_non_empty):
            return False
        return (fps_at_output > 0.0) or (monitor_fps > 0.0)

    def on_stat_event_3(self, view_attached, view_non_empty, fps_at_output=0.0, monitor_fps=0.0):
        if self.first_render:
            return "already_rendered"
        self.first_render_start_observed = True
        if not self.has_real_frame(view_attached, view_non_empty, fps_at_output, monitor_fps):
            return "deferred_no_real_frame"
        self.first_render = True
        self.spinner_animating = False
        self.watchdog_active = False
        self.recorded_events.append("playback_first_frame")
        return "committed_first_frame"

    def on_recheck_trigger(self, view_attached, view_non_empty, fps_at_output=0.0, monitor_fps=0.0):
        """Models tick: / playerPeriodicTimeEvent: re-checking the gate without being evidence."""
        if self.first_render_start_observed and not self.first_render:
            return self.on_stat_event_3(view_attached, view_non_empty, fps_at_output, monitor_fps)
        return "trigger_only"


class UDRMURLAuthorizerModel:
    """Behavior mirror of authorizedUDRMURLForURL:channelID:didAppendParams:..."""

    CONTENT_ID = "2820180516001"
    CCTV_BITRATE_WINDOW = "200-8000"

    @classmethod
    def authorize(cls, url, route_requires_sdk=False, channel_id=""):
        if not url:
            return url, False, False, ""
        lower = url.lower()
        is_udrm = ("/udrm" in lower) or bool(route_requires_sdk)
        has_cid = ("?contentid=" in lower) or ("&contentid=" in lower)
        if not is_udrm or has_cid:
            return url, False, has_cid, ""
        needs_b = (
            any(p in lower for p in ("/ldncctvcpud/", "/ldocctvcpud/", "/ldcctvcpud/"))
            and ("?b=" not in lower)
            and ("&b=" not in lower)
        )
        # Mirror of the ObjC authorizer: the SDK's own fallback data uses
        # b=200-1200 for CCTV-3/6/8 and b=200-8000 for the other CCTV groups.
        b_win = ""
        if needs_b:
            narrow = (channel_id or "").lower() in ("cctv3", "cctv6", "cctv8")
            b_win = "200-1200" if narrow else cls.CCTV_BITRATE_WINDOW
        sep = "&" if "?" in url else "?"
        if b_win:
            enriched = f"{url}{sep}contentid={cls.CONTENT_ID}&b={b_win}"
        else:
            enriched = f"{url}{sep}contentid={cls.CONTENT_ID}"
        return enriched, True, True, b_win

    @staticmethod
    def stub_accepts_udrm_url(url):
        lower = (url or "").lower()
        if "/udrm" in lower and ("?contentid=" not in lower) and ("&contentid=" not in lower):
            return False, -12909
        return True, 0


class SelfSelectedLiveRoutesFixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.playback = _read(SOURCES / "RootViewController+Playback.m")
        cls.header = _read(SOURCES / "RootViewController_Internal.h")
        cls.stub = _read(UISMOKE / "SDKStub.m")
        cls.driver = _read(UISMOKE / "SmokeDriver.m")

    def _method_body(self, signature, next_marker):
        start = self.playback.index(signature)
        end = self.playback.index(next_marker, start)
        return self.playback[start:end]

    # --- Behavior-model tests (R2) ---

    def test_bare_stat_event_3_with_zero_fps_does_not_commit_first_frame(self):
        gate = FirstFrameGateModel()
        outcome = gate.on_stat_event_3(
            view_attached=True, view_non_empty=True, fps_at_output=0.0, monitor_fps=0.0
        )
        self.assertEqual(outcome, "deferred_no_real_frame")
        self.assertFalse(gate.first_render)
        self.assertTrue(gate.spinner_animating)
        self.assertTrue(gate.watchdog_active)
        self.assertEqual(gate.recorded_events, [])

    def test_periodic_tick_alone_with_zero_fps_does_not_commit_first_frame(self):
        # Inverted R2 check: periodic ticks / watchdog ticks with fps==0 must NOT commit.
        gate = FirstFrameGateModel()
        self.assertEqual(
            gate.on_stat_event_3(True, True, fps_at_output=0.0, monitor_fps=0.0),
            "deferred_no_real_frame",
        )
        for _ in range(5):
            self.assertEqual(
                gate.on_recheck_trigger(True, True, fps_at_output=0.0, monitor_fps=0.0),
                "deferred_no_real_frame",
            )
        self.assertFalse(gate.first_render)
        self.assertTrue(gate.spinner_animating)
        self.assertTrue(gate.watchdog_active)
        self.assertEqual(gate.recorded_events, [])

    def test_stat_event_3_with_unattached_view_does_not_commit_even_with_positive_fps(self):
        gate = FirstFrameGateModel()
        outcome = gate.on_stat_event_3(
            view_attached=False, view_non_empty=False, fps_at_output=25.0, monitor_fps=25.0
        )
        self.assertEqual(outcome, "deferred_no_real_frame")
        self.assertFalse(gate.first_render)
        self.assertTrue(gate.watchdog_active)

    def test_stat_event_3_commits_when_fps_at_output_or_monitor_fps_becomes_positive(self):
        gate = FirstFrameGateModel()
        self.assertEqual(
            gate.on_stat_event_3(True, True, fps_at_output=0.0, monitor_fps=0.0),
            "deferred_no_real_frame",
        )
        self.assertEqual(
            gate.on_recheck_trigger(True, True, fps_at_output=24.9, monitor_fps=0.0),
            "committed_first_frame",
        )
        self.assertTrue(gate.first_render)
        self.assertFalse(gate.spinner_animating)
        self.assertFalse(gate.watchdog_active)
        self.assertEqual(gate.recorded_events, ["playback_first_frame"])

        gate_mon = FirstFrameGateModel()
        self.assertEqual(
            gate_mon.on_stat_event_3(True, True, fps_at_output=0.0, monitor_fps=25.0),
            "committed_first_frame",
        )
        self.assertTrue(gate_mon.first_render)

    # --- Behavior-model tests (F-UDRM-2 & F-UDRM-5) ---

    def test_udrm_authorizer_appends_contentid_and_bitrate_window_for_cctv_and_ws_groups(self):
        cctv2_ws = "https://ldocctvcpudcnc.v.wscdns.com/ldocctvcpud/udrmldcctv2_1/index.m3u8"
        enriched, appended, has_cid, b_win = UDRMURLAuthorizerModel.authorize(cctv2_ws, channel_id="cctv2")
        self.assertTrue(appended)
        self.assertTrue(has_cid)
        self.assertEqual(b_win, "200-8000")
        self.assertEqual(
            enriched,
            cctv2_ws + "?contentid=2820180516001&b=200-8000",
        )
        # Bare UDRM fails with -12909 in stub model; enriched URL is accepted.
        self.assertEqual(UDRMURLAuthorizerModel.stub_accepts_udrm_url(cctv2_ws), (False, -12909))
        self.assertEqual(UDRMURLAuthorizerModel.stub_accepts_udrm_url(enriched), (True, 0))

        # CCTV-3/6/8 use the SDK's narrower b=200-1200 window, not 200-2100.
        cctv6_bd = "https://ldocctvcpudbd.a.bdydns.com/ldocctvcpud/udrmldcctv6_1/index.m3u8"
        enriched6, appended6, has_cid6, b_win6 = UDRMURLAuthorizerModel.authorize(cctv6_bd, channel_id="cctv6")
        self.assertTrue(appended6)
        self.assertTrue(has_cid6)
        self.assertEqual(b_win6, "200-1200")
        self.assertEqual(enriched6, cctv6_bd + "?contentid=2820180516001&b=200-1200")
        self.assertEqual(UDRMURLAuthorizerModel.stub_accepts_udrm_url(enriched6), (True, 0))

        # Provincial / satellite TV (/wstvcpud/) gets contentid only, no b= window.
        anhui_ws = "https://wstvcpudcnc.v.wscdns.com/wstvcpud/udrmwsanhui_1/index.m3u8"
        enriched_ws, appended_ws, has_cid_ws, b_win_ws = UDRMURLAuthorizerModel.authorize(anhui_ws)
        self.assertTrue(appended_ws)
        self.assertTrue(has_cid_ws)
        self.assertEqual(b_win_ws, "")
        self.assertEqual(enriched_ws, anhui_ws + "?contentid=2820180516001")

    def test_udrm_authorizer_is_idempotent_and_preserves_existing_query_params(self):
        already = "https://ldncctvcpudbd.a.bdydns.com/ldncctvcpud/udrmldcctv1_1/index.m3u8?contentid=2820180516001&b=200-2100"
        out, appended, has_cid, b_win = UDRMURLAuthorizerModel.authorize(already)
        self.assertFalse(appended)
        self.assertTrue(has_cid)
        self.assertEqual(out, already)

        with_other_q = "https://ldocctvcpudks.v.kcdnvip.com/ldocctvcpud/udrmldcctv4_1/index.m3u8?foo=1"
        out2, appended2, has_cid2, b_win2 = UDRMURLAuthorizerModel.authorize(with_other_q)
        self.assertTrue(appended2)
        self.assertTrue(has_cid2)
        self.assertEqual(b_win2, "200-8000")
        self.assertEqual(out2, with_other_q + "&contentid=2820180516001&b=200-8000")

        plain = "https://example.com/live/cctv1.m3u8"
        out3, appended3, has_cid3, _ = UDRMURLAuthorizerModel.authorize(plain)
        self.assertFalse(appended3)
        self.assertFalse(has_cid3)
        self.assertEqual(out3, plain)

    # --- Source contract tests ---

    def test_req_a_and_f_12909_fails_visibly_and_records_diagnostics(self):
        body = self._method_body(
            "- (void)player:(id)player playbackFailed:(NSError *)error {",
            "- (void)retryPlaybackWithAlternateSource",
        )
        branch = body.split("error.code == -12909", 1)[1].split(
            "if (error.code >= 4000 && error.code < 5000)", 1
        )[0]
        self.assertIn("displayNativePlaybackFailure:", branch)
        self.assertIn("自选地址 %@ 解码失败", branch)
        self.assertNotIn("[self retryPlaybackWithAlternateSource];", branch)
        disp = self._method_body(
            "- (void)displayNativePlaybackFailure:(NSString *)stage error:(NSError *)error {",
            "- (void)player:(id)player vdnRequestFailed:",
        )
        self.assertIn('@"playback_failed"', disp)
        self.assertIn('@"error_code":@(error.code)', disp)
        self.assertIn('@"error_domain":error.domain?:@""', disp)
        self.assertIn('@"error_message":error.localizedDescription?:@""', disp)
        self.assertIn("自选地址 %@ %@", disp)

    def test_req_a_and_f_public_request_failed_records_diagnostics_and_syncs_route_state(self):
        body = self._method_body(
            "- (void)player:(id)player publicRequestFailed:(NSError *)error {",
            "- (void)authFailed:",
        )
        self.assertIn('@"playback_failed"', body)
        self.assertIn('@"error_code":@(error.code)', body)
        self.assertIn('@"error_domain":error.domain?:@""', body)
        self.assertIn('@"error_message":error.localizedDescription?:@""', body)
        self.assertIn("self.requestedNativeRoute=nil;", body)
        self.assertIn("self.directNativeRouteActive=NO;", body)
        self.assertIn('self.routeName=@"自动";', body)
        self.assertIn("已切回 SDK 自动", body)
        self.assertIn("[self.channelGrid reloadData];[self.table reloadData];", body)
        self.assertIn("[self playViaSDK:self.channelID title:self.channelName ?: self.channelID];", body)

    def test_req_b_r1_gate_uses_only_frame_measured_fps_signals_not_size_or_ticks(self):
        stat_body = self._method_body(
            "- (void)player:(id)player statEvent:(NSUInteger)event value:(id)value {",
            "- (void)refreshVisibleChannelSelectionFromID:",
        )
        self.assertIn("self.nativeFirstRenderStartObserved = YES;", stat_body)
        self.assertIn("if (![self nativePlayerHasRenderedVideoFrame:player])", stat_body)
        gate_pos = stat_body.index("if (![self nativePlayerHasRenderedVideoFrame:player])")
        self.assertLess(gate_pos, stat_body.index("self.firstRender = YES;"))
        self.assertLess(gate_pos, stat_body.index("[self.watchdog invalidate];"))
        self.assertLess(gate_pos, stat_body.index("[self.spinner stopAnimating];"))
        self.assertLess(gate_pos, stat_body.index('@"playback_first_frame"'))

        helper = self._method_body(
            "- (BOOL)nativePlayerHasRenderedVideoFrame:(id)player {",
            "- (void)togglePlayPause {",
        )
        self.assertIn("v.superview != self.playerBox || CGRectIsEmpty(v.bounds)", helper)
        self.assertIn('@"playerCore"', helper)
        self.assertIn('@"fpsAtOutput"', helper)
        self.assertIn('@"monitor"', helper)
        self.assertIn('@"fps"', helper)
        self.assertNotIn('@"width"', helper)
        self.assertNotIn('@"height"', helper)
        self.assertNotIn('@"naturalSize"', helper)
        self.assertNotIn("nativePeriodicTickCount", helper)
        self.assertNotIn("nativePeriodicTickCount", self.header)

    def test_req_c_no_fabricated_drm_config_or_udrm_url_override(self):
        sdk_url = self._method_body(
            "- (void)playViaSDKURL:(NSString *)url channelID:(NSString *)cid title:(NSString *)title {",
            "- (void)playViaSDK:(NSString *)cid title:(NSString *)title {",
        )
        self.assertNotIn("CNPlayerConfigOptionKey_DrmConfig", sdk_url)
        self.assertNotIn("configSDK_CICADA_UDRMUrl", self.playback)

    def test_f_udrm_2_and_4_play_via_sdk_url_enriches_contentid_and_emits_diagnostics(self):
        auth_helper = self._method_body(
            "- (NSString *)authorizedUDRMURLForURL:(NSString *)url channelID:(NSString *)cid",
            "- (void)playViaSDKURL:(NSString *)url channelID:(NSString *)cid title:(NSString *)title {",
        )
        self.assertIn('kCNPlayerUDRMContentID = @"2820180516001"', auth_helper)
        self.assertIn('@"?contentid="', auth_helper)
        self.assertIn('@"&contentid="', auth_helper)
        self.assertIn('@"/ldncctvcpud/"', auth_helper)
        self.assertIn('@"/ldocctvcpud/"', auth_helper)
        self.assertIn('@"200-8000"', auth_helper)

        sdk_url = self._method_body(
            "- (void)playViaSDKURL:(NSString *)url channelID:(NSString *)cid title:(NSString *)title {",
            "- (void)playViaSDK:(NSString *)cid title:(NSString *)title {",
        )
        self.assertIn("NSString *dispatchURL = [self authorizedUDRMURLForURL:url channelID:cid", sdk_url)
        self.assertIn("args:@[dispatchURL,session,options]", sdk_url)
        self.assertIn('@"udrm_url_enriched"', sdk_url)
        self.assertIn('@"udrm_has_content_id"', sdk_url)
        self.assertIn('@"udrm_bitrate_window"', sdk_url)
        self.assertIn('@"udrm_cicada_license_override":@NO', sdk_url)
        self.assertIn('@"udrm_url_authorized"', sdk_url)

    def test_req_d_bounded_25s_timeout_retains_selected_route(self):
        recover = self._method_body(
            "- (BOOL)recoverNativeStartupForReason:(NSString *)reason {",
            "- (void)tick:(NSTimer *)timer {",
        )
        self.assertIn("if(self.directNativeRouteActive ||", recover)
        tick = self._method_body(
            "- (void)tick:(NSTimer *)timer {",
            "#pragma mark - 通用调用",
        )
        self.assertIn("attemptElapsed>=25", tick)
        self.assertIn('[self displayNativePlaybackFailure:@"起播超时" error:nil];', tick)
        self.assertIn("[self stopPlayback];", tick)
        self.assertIn("self.nativeFirstRenderStartObserved && [self nativePlayerHasRenderedVideoFrame:self.currentPlayer]", tick)

    def test_req_g_attach_video_view_logs_and_runs_outside_watchdog(self):
        attach = self._method_body(
            "- (void)attachVideoView {",
            "- (BOOL)nativePlayerHasRenderedVideoFrame:(id)player {",
        )
        self.assertIn("SDK URL 路径 attachVideoView：player.view 为空", attach)
        self.assertIn("SDK URL 路径 attachVideoView：已挂载", attach)
        self.assertIn("UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight", attach)

        sdk_url = self._method_body(
            "- (void)playViaSDKURL:(NSString *)url channelID:(NSString *)cid title:(NSString *)title {",
            "- (void)playViaSDK:(NSString *)cid title:(NSString *)title {",
        )
        self.assertIn('[self call:player sel:@"prepareToPlay"];[self attachVideoView];', sdk_url)

        stat_body = self._method_body(
            "- (void)player:(id)player statEvent:(NSUInteger)event value:(id)value {",
            "- (void)refreshVisibleChannelSelectionFromID:",
        )
        self.assertGreaterEqual(stat_body.count("[self attachVideoView];"), 2)

    def test_req_i_r3_f_udrm_5_sdk_stub_models_bare_udrm_12909_and_contentid_acceptance(self):
        # Stub models frame-rate evidence via playerCore.fpsAtOutput and playerCore.monitor.fps.
        self.assertIn("CNPlayerSmokeCore", self.stub)
        self.assertIn("CNPlayerSmokeMonitor", self.stub)
        self.assertIn("@property(nonatomic, assign) float fpsAtOutput;", self.stub)
        self.assertIn("@property(nonatomic, assign) float fps;", self.stub)
        self.assertIn("+ (void)smokeSetEmitFirstFrame:(BOOL)emit", self.stub)
        self.assertIn("CNPlayerSmokeInnerCore", self.stub)
        self.assertIn("if (emitFirstFrame) { self.playerCore.playerCore.fpsAtOutput = 25.0f;", self.stub)
        # F-UDRM-5: stub fails bare UDRM URLs with -12909 and accepts contentid-bearing UDRM URLs.
        self.assertIn('BOOL bareUDRM = [lowerURL containsString:@"/udrm"] && ![lowerURL containsString:@"?contentid="] && ![lowerURL containsString:@"&contentid="];', self.stub)
        self.assertIn("code:-12909", self.stub)
        self.assertIn("[self.delegate player:self playbackFailed:udrmErr];", self.stub)

        # SmokeDriver exercises smokeSetEmitFirstFrame:NO and verifies enriched contentid URL.
        self.assertIn("+ (void)smokeSetEmitFirstFrame:(BOOL)emit;", self.driver)
        self.assertIn("[CNPlayer smokeSetEmitFirstFrame:NO];", self.driver)
        self.assertIn('containsString:@"contentid=2820180516001"', self.driver)
        self.assertIn('check(![[root valueForKey:@"firstRender"] boolValue]', self.driver)
        self.assertIn('check([[root valueForKey:@"nativeFirstRenderStartObserved"] boolValue]', self.driver)
        self.assertIn('check([root valueForKey:@"watchdog"]!=nil', self.driver)
        self.assertIn("[CNPlayer smokeSetEmitFirstFrame:YES];", self.driver)



class InnerCoreAndGraceGateModel:
    """Behavior mirror of 2-level midCore->innerCore gate + 2s grace fallback + 25s watchdog disarm."""

    def __init__(self, core_supports_fps=True):
        self.core_supports_fps = core_supports_fps
        self.first_render = False
        self.first_render_start_observed = False
        self.first_render_start_at = 0.0
        self.prepared_observed = False
        self.playback_state_playing = False
        self.playback_failed = False
        self.watchdog_armed = True
        self.spinner_animating = True
        self.kvc_exceptions = 0
        self.disarmed_events = []

    def evaluate_gate(self, now, inner_fps=0.0, inner_monitor_fps=0.0):
        if self.playback_failed:
            return False
        if self.core_supports_fps:
            # Uses respondsToSelector: on innerCore -> 0 KVC exceptions on midCore.
            return (inner_fps > 0.0) or (inner_monitor_fps > 0.0)
        # Non-fps core fallback: requires event 3 + playing state + >= 2.0s grace without errors.
        if self.first_render_start_observed and self.playback_state_playing and self.first_render_start_at > 0:
            return (now - self.first_render_start_at) >= 2.0
        return False

    def on_stat_event_3(self, now, inner_fps=0.0, inner_monitor_fps=0.0):
        self.first_render_start_observed = True
        if self.first_render_start_at <= 0:
            self.first_render_start_at = now
        if self.evaluate_gate(now, inner_fps, inner_monitor_fps):
            self.first_render = True
            self.watchdog_armed = False
            self.spinner_animating = False
            return "committed"
        return "deferred"

    def on_25s_watchdog(self):
        if self.first_render_start_observed and self.prepared_observed and not self.playback_failed:
            self.watchdog_armed = False
            self.spinner_animating = False
            self.disarmed_events.append("native_watchdog_disarmed_playing")
            return "disarmed_playing"
        self.watchdog_armed = False
        self.spinner_animating = False
        self.playback_failed = True
        return "timeout_failure"


class FpsGate1101ReworkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.playback = _read(SOURCES / "RootViewController+Playback.m")
        cls.header = _read(SOURCES / "RootViewController_Internal.h")
        cls.stub = _read(UISMOKE / "SDKStub.m")

    def _method_body(self, signature, next_marker):
        start = self.playback.index(signature)
        end = self.playback.index(next_marker, start)
        return self.playback[start:end]

    def test_non_fps_core_rejects_bare_event_3_and_requires_playing_plus_2s_grace(self):
        m = InnerCoreAndGraceGateModel(core_supports_fps=False)
        # Bare event 3 without playing state: rejected even after 5s.
        self.assertEqual(m.on_stat_event_3(10.0), "deferred")
        self.assertFalse(m.evaluate_gate(15.0))
        # Playing state arrives at 10.5s, still inside 2s grace window -> rejected.
        m.playback_state_playing = True
        self.assertFalse(m.evaluate_gate(11.5))
        # At 12.0s (>= 2.0s after event 3) with no error -> commits.
        self.assertTrue(m.evaluate_gate(12.0))
        self.assertEqual(m.kvc_exceptions, 0)

    def test_non_fps_core_does_not_swallow_12909_within_2s_grace_window(self):
        m = InnerCoreAndGraceGateModel(core_supports_fps=False)
        m.on_stat_event_3(10.0)
        m.playback_state_playing = True
        # Real -12909 arrives at 11.2s (within 2s grace): gate must stay False forever.
        m.playback_failed = True
        self.assertFalse(m.evaluate_gate(15.0))
        self.assertFalse(m.first_render)

    def test_25s_watchdog_disarms_without_killing_playing_stream_when_event3_and_prepared_seen(self):
        m = InnerCoreAndGraceGateModel(core_supports_fps=True)
        m.on_stat_event_3(1.0, inner_fps=0.0)
        m.prepared_observed = True
        self.assertEqual(m.on_25s_watchdog(), "disarmed_playing")
        self.assertFalse(m.watchdog_armed)
        self.assertFalse(m.spinner_animating)
        self.assertFalse(m.playback_failed)
        self.assertEqual(m.disarmed_events, ["native_watchdog_disarmed_playing"])

        # Truly stalled stream (no PrepareDone / no FirstRenderDidStart) still fails at 25s.
        stalled = InnerCoreAndGraceGateModel(core_supports_fps=True)
        self.assertEqual(stalled.on_25s_watchdog(), "timeout_failure")
        self.assertTrue(stalled.playback_failed)

    def test_gate_probes_inner_core_via_responds_to_selector_with_one_shot_log(self):
        gate = self._method_body(
            "- (BOOL)nativePlayerHasRenderedVideoFrame:(id)player {",
            "- (void)togglePlayPause {",
        )
        self.assertIn("respondsToSelector:selCore", gate)
        self.assertIn("respondsToSelector:selFps", gate)
        self.assertIn("respondsToSelector:selMon", gate)
        self.assertIn("respondsToSelector:selMonFps", gate)
        self.assertIn("id innerCore = (midCore && [midCore respondsToSelector:selCore])", gate)
        self.assertIn("if (!self.nativeCoreProbeLogged && midCore)", gate)
        # The no-error guard the 2s grace rule requires lives at the top of
        # this method (pre-existing since the 1.100 self-selected rework):
        # a failed stream returns NO before any branch can promote it, so
        # the grace condition itself needs no duplicate check.
        self.assertIn("if (!player || player != self.currentPlayer || self.nativePlaybackFailed) return NO;", gate)
        self.assertIn("SDK 内核探测", gate)
        self.assertIn("self.nativeCoreSupportsFPS", gate)
        self.assertIn("self.nativePlaybackStatePlaying", gate)
        self.assertIn(">= 2.0", gate)

    def test_diagnostic_logging_for_playback_state_and_stat_event_value_dict(self):
        pb_state = self._method_body(
            "- (void)player:(id)player playBackStateDidChanged:(NSUInteger)state {",
            "- (void)player:(id)player playbackFailed:(NSError *)error {",
        )
        self.assertIn("SDK 播放状态变更 state=%lu", pb_state)
        self.assertIn("self.nativePlaybackStatePlaying = (state == 1);", pb_state)

        stat = self._method_body(
            "- (void)player:(id)player statEvent:(NSUInteger)event value:(id)value {",
            "- (void)refreshVisibleChannelSelectionFromID:",
        )
        self.assertIn('if (value) [self log:@"SDK statEvent=%lu value=%@"', stat)
        self.assertIn("self.nativeFirstRenderStartAt = CACurrentMediaTime();", stat)

    def test_tick_disarms_25s_watchdog_for_event3_plus_prepared_without_error(self):
        tick = self._method_body(
            "- (void)tick:(NSTimer *)timer {",
            "#pragma mark - 通用调用",
        )
        self.assertIn(
            'if(self.nativeFirstRenderStartObserved && self.startupTrace.stages[@"prepared"]!=nil && !self.nativePlaybackFailed)',
            tick,
        )
        self.assertIn('@"native_watchdog_disarmed_playing"', tick)
        # Disarm guard must run BEFORE recoverNativeStartupForReason / displayNativePlaybackFailure:@"起播超时"
        self.assertLess(
            tick.index('@"native_watchdog_disarmed_playing"'),
            tick.index('[self displayNativePlaybackFailure:@"起播超时" error:nil];'),
        )


if __name__ == "__main__":
    unittest.main()
