"""Regression tests for CI run 46329205059 (182fc881) step 17/88:
1. Small catalogs (<500) execute applyFilter synchronously so shownChannels
   and immediate callers (subscription filter checks, layoutIfNeeded, pull refresh)
   never observe stale data, while large catalogs (>=500) remain async on filterQueue
   with generation staleness protection.
2. Both channelGrid and table stay synchronized when shownChannels changes.
3. refreshVisibleChannelSelectionFromID:toID: and partial item reload helpers never
   call reloadItemsAtIndexPaths: / reloadRowsAtIndexPaths: on hidden, off-window, or
   count-desynced collection/table views (falling back to reloadData instead).
"""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def _method_body(text: str, signature: str, next_marker: str) -> str:
    start = text.index(signature)
    end = text.index(next_marker, start + len(signature))
    return text[start:end]


class CIFilterAndChannelGridSyncRegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.catalog_m = (SOURCES / "RootViewController+Catalog.m").read_text(encoding="utf-8")
        cls.playback_m = (SOURCES / "RootViewController+Playback.m").read_text(encoding="utf-8")

    def test_01_apply_filter_uses_sync_fast_path_for_small_catalogs_and_async_for_large(self):
        body = _method_body(self.catalog_m, "- (void)applyFilter {", "\n- (void)rememberChannel:")
        # Generation must still bump before fast-path so an older in-flight async filter cannot overwrite a newer sync filter
        gen_idx = body.index("CCTVCatalogFilterGenerationKey")
        sync_idx = body.index("if (allChannelsSnapshot.count < 500) {")
        async_idx = body.index("dispatch_async(filterQueue, ^{")
        self.assertLess(gen_idx, sync_idx)
        self.assertLess(sync_idx, async_idx)
        self.assertIn("commitFiltered(self, computeFiltered(self));", body)
        self.assertIn("if (latestGen != generation) return;", body)

    def test_02_apply_filter_notifies_both_channel_grid_and_table(self):
        body = _method_body(self.catalog_m, "- (void)applyFilter {", "\n- (void)rememberChannel:")
        self.assertIn("if (!strongOwner.gridMode) [strongOwner.channelGrid reloadData];", body)
        self.assertIn("[strongOwner.channelGrid reloadData];\n            [strongOwner.table reloadData];", body)

    def test_03_refresh_visible_channel_selection_guards_hidden_offwindow_and_count_desync(self):
        body = _method_body(
            self.playback_m,
            "- (void)refreshVisibleChannelSelectionFromID:(NSString *)previousID toID:(NSString *)currentID {",
            "\n- (void)ensureNativeTimeshiftPlayingForTrigger:",
        )
        self.assertIn("NSInteger expectedCount = (NSInteger)self.shownChannels.count;", body)
        self.assertIn("BOOL gridVisible = !self.channelGrid.hidden && self.channelGrid.window != nil;", body)
        self.assertIn("[self.channelGrid numberOfItemsInSection:0] == expectedCount", body)
        self.assertIn("if (!gridVisible || !gridInSync) {\n            [self.channelGrid reloadData];", body)
        self.assertIn("BOOL tableVisible = !self.table.hidden && self.table.window != nil;", body)
        self.assertIn("[self.table numberOfRowsInSection:0] == expectedCount", body)
        self.assertIn("if (!tableVisible || !tableInSync) {\n            [self.table reloadData];", body)

    def test_04_catalog_single_item_partial_reload_guards_window_and_count_sync(self):
        start = self.catalog_m.index("NSIndexPath *matchPath = [self indexPathForChannelID:cid];")
        end = self.catalog_m.index("- (void)onLongPress:", start)
        block = self.catalog_m[start:end]
        self.assertIn("[self.table numberOfRowsInSection:0] == expectedCount", block)
        self.assertIn("[self.channelGrid numberOfItemsInSection:0] == expectedCount", block)
        self.assertIn("self.table.window", block)
        self.assertIn("self.channelGrid.window", block)


if __name__ == "__main__":
    unittest.main()
