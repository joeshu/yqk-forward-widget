"""VOD / MPV player fixes & diagnostics contract tests (2026-12-01).

Covers BRIEF.md (commit 184c1805 baseline, strictly VOD / MPV path):
- F1 telemetry & render-surface sync: MPV observes video-params/aspect alongside
  w/h/rotate, exposes diagnosticVideoGeometrySnapshot (video_params_w/h/rotate/aspect,
  render_view_w/h/x/y, metal_drawable_w/h, metal_contents_scale, host_view_w/h),
  emits mpv_video_geometry_updated and merges geometry into media_first_frame_ready,
  and syncs Metal drawable metrics on dock resize without fake-zooming/cropping.
- F2 per-phase MPV load timing + cenc bypass telemetry + speed levers (no quality
  downgrade): diagnosticLoadTimingSnapshot (mpv_prepare_ms, mpv_start_file_ms,
  mpv_file_loaded_ms, mpv_first_cache_ms, mpv_first_video_params_ms,
  mpv_first_frame_ms), mpv_load_timing event, relay_bypassed / relay_bypass_reason
  on episode_player_handoff, prewarmSymbolsAsync in parallel with resolveAndPlay,
  and steady-playback background next-episode pre-resolution (>=5s observed).
- F3 12s stall-recovery trigger fix: re-checks real playback progress instead of
  silently returning when loading briefly flipped NO; emits playback_stall_recovery_skipped
  with explicit reason when skipped, and fires playback_stall_recovery_started +
  resolveAndPlay when position remained stalled <= 0.5s after 12s.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _read(name):
    return (SOURCES / name).read_text(encoding="utf-8")


class StallRecoveryModel:
    """Behavior mirror of the fixed 12s Cicada/MPV stall-recovery timer."""

    @staticmethod
    def decide(playing, resolving, attempts_used, stalled_at, current_pos, still_loading):
        if not playing:
            return ("skipped", "not_playing")
        if resolving:
            return ("skipped", "already_resolving")
        if attempts_used >= 1:
            return ("skipped", "attempt_limit_reached")
        # Pure position check: a stream that genuinely advanced > 0.5s is
        # progressing even while loading is still YES (slow-upstream trickle).
        # still_loading is kept as a parameter for the call sites but no
        # longer gates the skip decision.
        if abs(current_pos - stalled_at) > 0.5:
            return ("skipped", "playback_progress_resumed")
        return ("started", "stall_recovery")


class NextEpisodePreResolveModel:
    """Behavior mirror of prefetchNextEpisodeIfNeeded steady-playback trigger."""

    @staticmethod
    def should_prefetch(position, duration, buffered_ahead, observed_seconds, waiting, constrained):
        if waiting or constrained or buffered_ahead < 2.0:
            return False
        in_tail = (
            position >= 2.0
            and duration > 0
            and position < duration
            and (duration - position) <= min(90.0, duration * 0.25)
        )
        steady = observed_seconds >= 5.0
        return in_tail or steady


class VODPlayer20261201Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mpv_h = _read("MediaPlaybackMPVAdapter.h")
        cls.mpv_m = _read("MediaPlaybackMPVAdapter.m")
        cls.vc_m = _read("MediaPlaybackViewController.m")

    # --- Behavior-model tests ---

    def test_f3_stall_recovery_fires_when_position_stuck_even_if_loading_flag_flipped_no(self):
        # Attempt 1 regression: MPV finished a slow segment so loading flipped NO,
        # yet playback stayed stuck within <= 0.5s after 12s -> MUST trigger re-resolve.
        self.assertEqual(
            StallRecoveryModel.decide(
                playing=True, resolving=False, attempts_used=0,
                stalled_at=3.17, current_pos=3.30, still_loading=False,
            ),
            ("started", "stall_recovery"),
        )

    def test_f3_stall_recovery_skips_with_reason_when_playback_genuinely_resumed(self):
        self.assertEqual(
            StallRecoveryModel.decide(
                playing=True, resolving=False, attempts_used=0,
                stalled_at=3.17, current_pos=10.5, still_loading=False,
            ),
            ("skipped", "playback_progress_resumed"),
        )
        # Moved > 0.5s while loading is still YES: still progressing, must
        # skip recovery rather than restart a live stream.
        self.assertEqual(
            StallRecoveryModel.decide(
                playing=True, resolving=False, attempts_used=0,
                stalled_at=3.17, current_pos=10.5, still_loading=True,
            ),
            ("skipped", "playback_progress_resumed"),
        )
        self.assertEqual(
            StallRecoveryModel.decide(
                playing=True, resolving=False, attempts_used=1,
                stalled_at=3.17, current_pos=3.17, still_loading=True,
            ),
            ("skipped", "attempt_limit_reached"),
        )
        self.assertEqual(
            StallRecoveryModel.decide(
                playing=False, resolving=False, attempts_used=0,
                stalled_at=3.17, current_pos=3.17, still_loading=True,
            ),
            ("skipped", "not_playing"),
        )

    def test_f2_next_episode_pre_resolve_triggers_after_5s_steady_short_drama_playback(self):
        # Short drama ep 19 watched 12.48s of a 120s episode (not yet in last 25% tail):
        # steady-playback pre-resolve MUST trigger so tapping 下一集 hits prefetched result.
        self.assertTrue(
            NextEpisodePreResolveModel.should_prefetch(
                position=12.48, duration=120.0, buffered_ahead=8.0,
                observed_seconds=12.48, waiting=False, constrained=False,
            )
        )
        # Before 5s observed and outside tail: does not prefetch prematurely.
        self.assertFalse(
            NextEpisodePreResolveModel.should_prefetch(
                position=3.0, duration=120.0, buffered_ahead=8.0,
                observed_seconds=3.0, waiting=False, constrained=False,
            )
        )
        # While buffering/waiting or constrained: never prefetches.
        self.assertFalse(
            NextEpisodePreResolveModel.should_prefetch(
                position=15.0, duration=120.0, buffered_ahead=1.0,
                observed_seconds=15.0, waiting=False, constrained=False,
            )
        )
        self.assertFalse(
            NextEpisodePreResolveModel.should_prefetch(
                position=15.0, duration=120.0, buffered_ahead=8.0,
                observed_seconds=15.0, waiting=True, constrained=False,
            )
        )

    # --- Source contract tests ---

    def test_f1_mpv_observes_video_params_aspect_and_exposes_surface_geometry_snapshot(self):
        self.assertIn("- (void)syncRenderSurfaceGeometry;", self.mpv_h)
        self.assertIn("- (NSDictionary *)diagnosticVideoGeometrySnapshot;", self.mpv_h)
        self.assertIn('name:"video-params/aspect"', self.mpv_m)
        for key in (
            '@"video_params_w"', '@"video_params_h"', '@"video_params_rotate"',
            '@"video_params_aspect"', '@"render_view_w"', '@"render_view_h"',
            '@"metal_drawable_w"', '@"metal_drawable_h"', '@"host_view_w"', '@"host_view_h"',
        ):
            self.assertIn(key, self.mpv_m)
        # No fake zoom / crop: ResizeAspect still enforces keepaspect=yes, panscan=0.
        self.assertIn('name:"keepaspect" value:"yes"', self.mpv_m)
        self.assertIn("double panscan = 0.0;", self.mpv_m)
        # MediaPlaybackViewController syncs surface and emits geometry diagnostics.
        self.assertIn("syncRenderSurfaceGeometry", self.vc_m)
        self.assertIn('@"mpv_video_geometry_updated"', self.vc_m)
        self.assertIn("[mpv diagnosticVideoGeometrySnapshot]", self.vc_m)

    def test_f2_mpv_per_phase_load_timing_cenc_bypass_and_parallel_prewarm(self):
        self.assertIn("+ (void)prewarmSymbolsAsync;", self.mpv_h)
        self.assertIn("- (NSDictionary *)diagnosticLoadTimingSnapshot;", self.mpv_h)
        self.assertIn("case MPV_EVENT_START_FILE:", self.mpv_m)
        for key in (
            '@"mpv_prepare_ms"', '@"mpv_start_file_ms"', '@"mpv_file_loaded_ms"',
            '@"mpv_first_cache_ms"', '@"mpv_first_video_params_ms"', '@"mpv_first_frame_ms"',
        ):
            self.assertIn(key, self.mpv_m)
        self.assertIn('@"mpv_load_timing"', self.vc_m)
        self.assertIn('@"relay_bypassed"', self.vc_m)
        self.assertIn('@"relay_bypass_reason"', self.vc_m)
        self.assertIn('@"cenc_direct_source"', self.vc_m)
        self.assertIn("[MediaPlaybackMPVAdapter prewarmSymbolsAsync]", self.vc_m)
        self.assertIn("steadyPreResolve", self.vc_m)
        self.assertIn('@"episode_prefetch_completed"', self.vc_m)

    def test_f1_prepare_resets_all_geometry_state_not_just_aspect(self):
        start = self.mpv_m.index("- (void)prepareWithHardwareDecoder:(BOOL)enableHardwareDecoder {")
        end = self.mpv_m.index("- (void)prepareHandleWithSymbols:", start)
        body = self.mpv_m[start:end]
        self.assertIn("self.lastVideoAspect = 0;", body)
        self.assertIn("self.lastVideoSize = CGSizeZero;", body)
        self.assertIn("self.lastVideoRotation = 0;", body)

    def test_f3_stall_recovery_no_longer_requires_stale_loading_flag_and_logs_skips(self):
        start = self.vc_m.index("- (void)cicadaAdapter:(id)adapter didUpdateLoading:(BOOL)loading progress:(float)progress {")
        end = self.vc_m.index("- (void)cicadaAdapterDidSeek:", start)
        body = self.vc_m[start:end]
        self.assertNotIn("||!owner.cicadaAdapter.loading||", body)
        # The skip condition itself must be a pure position check: no
        # loading clause may gate it (matches the AVPlayer block).
        self.assertNotIn("fabs(position-stalledAt)>0.5&&!owner.cicadaAdapter.loading", body)
        self.assertIn('@"playback_stall_recovery_skipped"', body)
        self.assertIn('@"playback_stall_recovery_started"', body)
        self.assertIn('skipReason=@"playback_progress_resumed";', body)
        self.assertIn("[owner resolveAndPlay];", body)


if __name__ == "__main__":
    unittest.main()
