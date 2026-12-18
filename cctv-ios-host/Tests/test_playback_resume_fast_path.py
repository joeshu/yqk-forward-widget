from pathlib import Path
import unittest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"
MPV = (SOURCES / "MediaPlaybackMPVAdapter.m").read_text()
PLAYER = (SOURCES / "MediaPlaybackViewController.m").read_text()


def method(source, signature):
    return source.split(signature + " {", 1)[1].split("\n}", 1)[0]


class ResumeTests(unittest.TestCase):
    def test_mpv_pause_and_play_only_lock_on_command_queue(self):
        for name in ["start", "pause"]:
            caller, worker = method(MPV, "- (void)" + name).split("[self runOnCommandQueue:", 1)
            self.assertNotIn("mpvLock", caller)
            self.assertIn("self.handlePublished", caller)
            self.assertLess(worker.index("[strongSelf.mpvLock lock]"), worker.index("strongSelf.mpvHandle"))
            self.assertLess(worker.index("mpvSetProperty:"), worker.index("[strongSelf.mpvLock unlock]"))

    def test_superseded_seek_is_discarded_before_decoder_work(self):
        command = MPV.split('NSString *target = [NSString stringWithFormat:@"%.3f", clamped];', 1)[1]
        self.assertLess(command.index("strongSelf.pendingSeekID != seekID"), command.index("syms->command_async"))
        self.assertIn("@property (atomic) NSUInteger pendingSeekID;", MPV)

    def test_foreground_waits_for_active_owner(self):
        foreground = method(PLAYER, "- (void)applicationWillEnterForeground:(NSNotification *)notification")
        self.assertNotIn("playbackSuspendedForVisibility=NO", foreground)
        for guard in ["viewIfLoaded.window", "UIApplicationDidBecomeActiveNotification", "currentSession", "playbackSuspendedForVisibility"]:
            self.assertLess(foreground.index(guard), foreground.index("[self resumeAfterVisibilityChange]"))

    def test_restore_blocks_early_autoplay_and_history_overwrite(self):
        for name in ["persistPlaybackProgress", "playActiveEngine"]:
            self.assertIn("[self isRestoringPlaybackPosition]", method(PLAYER, "- (void)" + name))
        self.assertEqual(PLAYER.count("toleranceBefore:MediaPlaybackHistoryTolerance() toleranceAfter:kCMTimeZero"), 1)
        self.assertIn("toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero", method(PLAYER, "- (void)applyPendingPlaybackSeekForItem:(AVPlayerItem *)item"))
