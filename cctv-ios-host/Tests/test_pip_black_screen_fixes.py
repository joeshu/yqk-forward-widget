"""Regression tests for Wave UI CI fix and detail-page inline PiP black-screen fixes."""

import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"
TESTS = ROOT / "Tests"


def read(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


class TestWaveUICIFix(unittest.TestCase):
    def test_host_player_stats_hud_imports_host_theme(self) -> None:
        src = read(SOURCES / "HostPlayerStatsHUDView.m")
        self.assertIn('#import "HostTheme.h"', src)


class TestMPVPiPBlackScreenFixes(unittest.TestCase):
    def setUp(self) -> None:
        self.mpv = read(SOURCES / "MediaPlaybackMPVAdapter.m")

    def test_render_context_created_before_switching_vo_to_libmpv(self) -> None:
        body = self.mpv.split(
            "- (void)activateSoftwareRenderContextForPiPWithGeneration:(NSUInteger)generation triggerManualStart:(BOOL)triggerManualStart {",
            1,
        )[1].split(
            "- (void)attemptStartPiPIfReadyForGeneration:", 1
        )[0]
        create_idx = body.index("syms->render_context_create(&renderCtx, ctx, params)")
        vo_idx = body.index('name:"vo" value:"libmpv"')
        self.assertLess(create_idx, vo_idx)
        self.assertIn('name:"vid" value:"auto"', body)

    def test_vo_switched_off_libmpv_before_render_context_free(self) -> None:
        body = self.mpv.split("- (void)teardownPictureInPictureResourcesRestoringMetal:(BOOL)restoreMetal {", 1)[1].split(
            "- (void)pictureInPictureControllerWillStartPictureInPicture:", 1
        )[0]
        vo_gpu_idx = body.index('name:"vo" value:"gpu-next"')
        vo_null_idx = body.index('name:"vo" value:"null"')
        free_idx = body.index("syms->render_context_free(renderCtx);")
        self.assertLess(vo_gpu_idx, free_idx)
        self.assertLess(vo_null_idx, free_idx)
        self.assertIn('operation:@"pipStopRestoreWID"', body)
        self.assertIn('operation:@"pipStopRestoreVid"', body)

    def test_sw_render_format_alpha_timebase_and_layer_contracts(self) -> None:
        self.assertIn("static const int CCTV_MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME = 12;", self.mpv)
        self.assertIn('(void *)"bgr0"', self.mpv)
        self.assertIn("0xFF000000u", self.mpv)
        self.assertIn("layer.controlTimebase", self.mpv)
        self.assertIn("layer.backgroundColor = UIColor.clearColor.CGColor;", self.mpv)
        self.assertIn("self.pipFirstFrameEnqueued", self.mpv)
        self.assertIn("self.pipController.isPictureInPicturePossible", self.mpv)
        self.assertIn("pictureInPictureControllerWillStartPictureInPicture:", self.mpv)
        self.assertIn("pictureInPictureControllerDidStartPictureInPicture:", self.mpv)
        self.assertIn("HostEnginePictureInPictureDidStartNotification", self.mpv)

    def test_metal_layer_view_resizes_sample_buffer_display_layer(self) -> None:
        layout = self.mpv.split("- (void)layoutSubviews {", 1)[1].split("@end", 1)[0]
        self.assertIn("AVSampleBufferDisplayLayer.class", layout)
        self.assertIn("sublayer.frame = bounds;", layout)

    def test_background_guard_protects_starting_and_requested_pip(self) -> None:
        bg = self.mpv.split("- (void)handleApplicationDidEnterBackground:(NSNotification *)note {", 1)[1].split(
            "- (void)handleApplicationDidBecomeActive:", 1
        )[0]
        self.assertIn("self.pipStarting", bg)
        self.assertIn("self.pipStartRequested", bg)

    def test_pump_always_checks_render_context_update_before_rendering(self) -> None:
        pump = self.mpv.split("- (void)pumpSinglePiPFrameOnRenderQueue {", 1)[1].split(
            "- (void)teardownPictureInPictureResourcesRestoringMetal:", 1
        )[0]
        self.assertNotIn("forceFirst", pump)
        self.assertIn("CCTV_MPV_RENDER_UPDATE_FRAME", pump)
        self.assertIn("CCTV_MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME", pump)


class TestCoordinatorAndDetailInlinePiPFixes(unittest.TestCase):
    def test_did_start_notification_declared_defined_and_stubbed(self) -> None:
        coord_h = read(SOURCES / "HostPictureInPictureCoordinator.h")
        coord_m = read(SOURCES / "HostPictureInPictureCoordinator.m")
        smoke_m = read(TESTS / "MPVSmoke" / "main.m")
        symbol = "HostEnginePictureInPictureDidStartNotification"
        self.assertIn(symbol, coord_h)
        self.assertIn(symbol, coord_m)
        self.assertIn(symbol, smoke_m)

    def test_coordinator_waits_for_pip_possible_before_starting_aux_pip(self) -> None:
        coord_m = read(SOURCES / "HostPictureInPictureCoordinator.m")
        audio_m = read(SOURCES / "HostAudioSessionCoordinator.m")
        self.assertIn("startAuxiliaryPiPWhenPossible:", coord_m)
        self.assertIn("aux.isPictureInPicturePossible", coord_m)
        self.assertIn("HostAudioSessionCoordinator", coord_m)
        self.assertIn("AVAudioSessionCategoryPlayback", audio_m)

    def test_media_playback_vc_handles_engine_pip_and_stays_under_budget(self) -> None:
        mpvc_path = SOURCES / "MediaPlaybackViewController.m"
        mpvc = read(mpvc_path)
        mpvc_h = read(SOURCES / "MediaPlaybackViewController.h")
        enh_h = read(SOURCES / "MediaPlaybackViewController+Enhancements.h")
        enh_m = read(SOURCES / "MediaPlaybackViewController+Enhancements.m")

        self.assertIn("- (BOOL)isPictureInPictureActive;", mpvc_h)
        self.assertIn("HostEnginePictureInPictureDidStartNotification", mpvc)
        self.assertIn("if(!self.embeddedMode||[self isPictureInPictureActive])return;", mpvc)
        first_frame = mpvc.split("- (void)markFirstVideoFrameReadyForItem:(AVPlayerItem *)item {", 1)[1].split(
            "- (void)recordPlaybackAttemptOutcome:", 1
        )[0]
        self.assertIn("consumePendingPiPAfterSwitchForOwner:self", first_frame)
        self.assertIn("handleMPVPictureInPictureFailureNotification:", enh_h)
        self.assertIn("handleMPVPictureInPictureFailureNotification:", enh_m)
        line_count = sum(1 for _ in mpvc.splitlines())
        self.assertLess(line_count, 3100, f"MediaPlaybackViewController.m exceeded 3100 lines: {line_count}")

    def test_detail_view_disappear_guards_pause_and_teardown_while_pip_active(self) -> None:
        browser = read(SOURCES / "MediaBrowserViewController.m")
        line = browser.split("- (void)viewDidDisappear:(BOOL)animated {", 1)[1].split("\n- (void)scrollToEpisodes", 1)[0]
        self.assertIn("[self.inlinePlaybackController isPictureInPictureActive]", line)
        self.assertIn("if(!pipOn)[self.inlinePlaybackController pauseForBackground];", line)
        self.assertIn("if(!pipOn)[self teardownInlinePlayback];", line)


if __name__ == "__main__":
    unittest.main()
