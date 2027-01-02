import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"


def read_source(name: str) -> str:
    return (SOURCES / name).read_text(encoding="utf-8")


class MediaBrowserSpeedStabilityContractTests(unittest.TestCase):
    def test_metadata_cache_async_store_and_write_throttling(self):
        cache_h = read_source("MediaMetadataCache.h")
        cache_m = read_source("MediaMetadataCache.m")
        self.assertIn("- (void)storeResultAsync:(id)result", cache_h)
        self.assertIn("com.cctvhost.media-metadata-cache.store", cache_m)
        self.assertIn("- (void)storeResultAsync:(id)result", cache_m)
        self.assertIn("capturedEpoch=self.clearEpoch;", cache_m)
        self.assertIn("self.clearEpoch!=capturedEpoch", cache_m)
        self.assertIn("accessed-prevAccess>=60.0", cache_m)
        self.assertIn("600*NSEC_PER_MSEC", cache_m)

    def test_service_store_in_memory_cache_and_one_time_cleanup(self):
        store = read_source("ServiceStore.m")
        self.assertIn("static NSArray<NSDictionary *> *gCachedServices = nil;", store)
        self.assertIn("static BOOL gLegacyPlaceholderCleanupDone = NO;", store)
        self.assertIn("gCachedRawServices==stored || [gCachedRawServices isEqualToArray:stored]", store)
        self.assertGreaterEqual(store.count("gCachedServices = nil;"), 3)

    def test_media_api_client_shared_session_pool(self):
        api = read_source("MediaAPIClient.m")
        self.assertIn("+ (instancetype)sharedPool", api)
        self.assertIn("strongToWeakObjectsMapTable", api)
        self.assertIn("dataTaskForOperation:", api)
        self.assertIn("unregisterTask:", api)
        self.assertIn("evictSession:", api)
        self.assertIn("didBecomeInvalidWithError:", api)
        self.assertIn("pool.poolDelegateQueue.maxConcurrentOperationCount=1;", api)
        self.assertIn("configuration.HTTPMaximumConnectionsPerHost=6;", api)
        dealloc_start = api.index("- (void)dealloc {")
        dealloc_end = api.index("}", dealloc_start)
        dealloc_body = api[dealloc_start:dealloc_end]
        self.assertNotIn("[self.session invalidateAndCancel]", dealloc_body)
        self.assertNotIn("[self.playSession invalidateAndCancel]", dealloc_body)

    def test_local_service_readiness_faster_initial_preparing_backoff(self):
        readiness = read_source("LocalServiceReadiness.m")
        self.assertIn("if(self.attemptCount==1)pollInterval=0.25;", readiness)
        self.assertIn("else if(self.attemptCount==2)pollInterval=0.45;", readiness)
        self.assertIn("else pollInterval=MAX(0.75,pollInterval);", readiness)

    def test_media_browser_protocol_aware_shelf_concurrency_and_state_isolation(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn("MediaBrowserHomeShelfConcurrencyForSource", browser)
        self.assertIn('if ([protocol isEqualToString:@"jar-bridge"]) return 1;', browser)
        self.assertIn("if (!MediaSourceUsesNativeCatalogAPI(source)) return 2;", browser)
        self.assertNotIn('self.activeMediaOperation=@"home_shelf";', browser)
        self.assertIn("storeResultAsync:normalized forSource:owner.source operation:@\"category\"", browser)
        self.assertIn("storeResultAsync:owner.homeResult forSource:owner.source operation:@\"home\"", browser)
        self.assertIn("storeResultAsync:normalized forSource:owner.source operation:operation", browser)

    def test_media_browser_fast_path_category_reuse_and_foreground_visibility_guard(self):
        browser = read_source("MediaBrowserViewController.m")
        self.assertIn("BOOL canFastPathHome=", browser)
        self.assertIn("BOOL alreadyApplied=", browser)
        self.assertIn("BOOL canReuseCategoryButtons=", browser)
        self.assertIn("if(!self.isViewLoaded||!self.view.window||self.view.hidden)return;", browser)
        self.assertIn("if(!detail.onActivateService)detail.onActivateService=self.onActivateService;", browser)
        self.assertIn("owner.onActivateService(owner.source,^(NSError *activateError){", browser)


if __name__ == "__main__":
    unittest.main()
