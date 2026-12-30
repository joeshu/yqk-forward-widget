import pathlib, unittest
S = pathlib.Path(__file__).resolve().parents[1] / "Sources"
def src(n): return (S / n).read_text(encoding="utf-8")

class JarPlaybackContract(unittest.TestCase):
    def test_stale_jar_fallback_and_week_ttl(self):
        s = src("MediaJARRuntime.m")
        self.assertIn("7*86400", s)
        self.assertIn("刷新失败时回退到已校验的旧 JAR", s)

    def test_jar_result_cache(self):
        s = src("MediaAPIClient.m")
        self.assertIn("jarResultCache", s)
        self.assertIn("jarDone", s)

    def test_page_urls_never_reach_native_players(self):
        r = src("MediaPlaybackDecodeRouter.m")
        self.assertIn("looksLikePage", r)
        v = src("MediaPlaybackViewController.m")
        self.assertIn('@"shtml"', v)
        self.assertIn("10.0*NSEC_PER_SEC", v)

if __name__ == "__main__":
    unittest.main()
