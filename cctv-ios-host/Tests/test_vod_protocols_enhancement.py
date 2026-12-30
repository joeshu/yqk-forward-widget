import io
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
PLUGINS = ROOT / 'Plugins'
SOURCES = ROOT / 'Sources'
JSPLUGINS = ROOT / 'JSPlugins'

if str(PLUGINS) not in sys.path:
    sys.path.insert(0, str(PLUGINS))


class TestVODProtocolsEnhancement(unittest.TestCase):
    def test_media_service_no_double_semaphore_and_bytesio_proxy(self):
        src = (PLUGINS / 'media-service.py').read_text(encoding='utf-8')
        self.assertIn('self._host_workers = None', src)
        self.assertNotIn('self._host_workers = self.slots', src)
        self.assertIn("callable(getattr(value, 'read', None))", src)
        self.assertIn('_is_self_proxy', src)

    def test_base_spider_helpers_and_ephemeral_cache_no_fsync(self):
        from base.spider import Spider
        sp = Spider()
        sp._cctvhost_proxy_url = 'http://127.0.0.1:19999/proxy'
        proxy_url = sp.js2Proxy(1, 3, 'demo', 'https://example.com/a.m3u8', {'Referer': 'https://example.com/'})
        self.assertIn('http://127.0.0.1:19999/proxy?', proxy_url)
        self.assertIn('do=py', proxy_url)
        self.assertIn('siteKey=demo', proxy_url)
        self.assertTrue(callable(sp.postJson))
        self.assertTrue(callable(sp.evalJS))
        with mock.patch.object(sp, '_save_persistent_cache') as save_mock:
            sp.setCache('temp_key_not_persistent', 'value', 60)
            self.assertEqual(sp.getCache('temp_key_not_persistent'), 'value')
            sp.delCache('temp_key_not_persistent')
            save_mock.assert_not_called()

    def test_host_media_runtime_proxy_scheme_and_click_and_search_page(self):
        import host_media_runtime as hmr
        res = hmr.playback({'url': 'proxy://do=py&id=123', 'parse': 0, 'click': '.play-btn'})
        self.assertTrue(res.get('proxy'))
        self.assertEqual(res['url'], 'proxy://do=py&id=123')
        self.assertEqual(res.get('click'), '.play-btn')

        with mock.patch.dict(os.environ, {'CCTVHOST_PROXY_URL': 'http://127.0.0.1:18888/proxy'}):
            res2 = hmr.playback({'url': 'http://127.0.0.1:9978/proxy?do=js&url=abc', 'parse': 0})
            self.assertEqual(res2['url'], 'http://127.0.0.1:18888/proxy?do=js&url=abc')

        src = (PLUGINS / 'host_media_runtime.py').read_text(encoding='utf-8')
        self.assertIn("getattr(spider, 'searchContentPage', None)", src)
        self.assertIn("raw_vip_flags = args.get('vipFlags')", src)
        self.assertIn('top_name = self.namespace', src)
        self.assertIn('accept-encoding', src.lower())

    def test_crypto_compat_des_and_des3_roundtrip(self):
        crypto_root = PLUGINS / 'crypto_compat'
        if str(crypto_root) not in sys.path:
            sys.path.insert(0, str(crypto_root))
        from Crypto.Cipher import DES, DES3
        from Crypto.Util.Padding import pad, unpad

        key8 = b'12345678'
        iv8 = b'87654321'
        pt = b'hello cctvhost des!'
        for mode in (DES.MODE_ECB, DES.MODE_CBC):
            padded = pad(pt, DES.block_size)
            if mode == DES.MODE_ECB:
                ct = DES.new(key8, mode).encrypt(padded)
                out = unpad(DES.new(key8, mode).decrypt(ct), DES.block_size)
            else:
                ct = DES.new(key8, mode, iv=iv8).encrypt(padded)
                out = unpad(DES.new(key8, mode, iv=iv8).decrypt(ct), DES.block_size)
            self.assertEqual(out, pt)

        # Known FIPS 46-3 DES ECB test vector
        des_vec = DES.new(bytes.fromhex('133457799BBCDFF1'), DES.MODE_ECB)
        self.assertEqual(des_vec.encrypt(bytes.fromhex('0123456789ABCDEF')).hex().upper(), '85E813540F0AB405')

        # DES3 24-byte CBC & CTR
        key24 = bytes.fromhex('0123456789ABCDEFFEDCBA987654321089ABCDEF01234567')
        padded = pad(pt, DES3.block_size)
        ct3 = DES3.new(key24, DES3.MODE_CBC, iv=iv8).encrypt(padded)
        self.assertEqual(unpad(DES3.new(key24, DES3.MODE_CBC, iv=iv8).decrypt(ct3), DES3.block_size), pt)
        ct3_ctr = DES3.new(key24, DES3.MODE_CTR, nonce=b'abcd').encrypt(pt)
        self.assertEqual(DES3.new(key24, DES3.MODE_CTR, nonce=b'abcd').decrypt(ct3_ctr), pt)

    def test_lxml_scalar_xpath_xml_and_gbk(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('_test_bundled_lxml_etree', str(PLUGINS / 'lxml' / 'etree.py'))
        etree = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(etree)
        doc = etree.HTML('<html><body><h1>Hello</h1><a href="/1">A</a><a href="/2">B</a></body></html>')
        self.assertEqual(doc.xpath('string(//h1)', smart_strings=False), 'Hello')
        self.assertEqual(doc.xpath('count(//a)'), 2.0)

        import codecs
        try:
            codecs.lookup('gb18030')
            gbk_bytes = '<html><head><meta charset="gbk"></head><body><h1>中文测试</h1></body></html>'.encode('gb18030')
            doc_gbk = etree.HTML(gbk_bytes)
            self.assertEqual(doc_gbk.xpath('string(//h1)'), '中文测试')
        except LookupError:
            pass

        xml_doc = etree.XML('<root><item>ok</item></root>')
        self.assertEqual(xml_doc.xpath('string(//item)'), 'ok')

    def test_pyquery_traversal_helpers(self):
        from pyquery import PyQuery as pq
        doc = pq('<div class="wrap"><p class="a">1</p><p class="b">2</p><a href="/ep/1">play</a></div>')
        self.assertEqual(doc('.a').next().text(), '2')
        self.assertEqual(doc('.b').prev().text(), '1')
        self.assertEqual(doc('.a').siblings('.b').text(), '2')
        self.assertEqual(doc('.a').closest('.wrap').attr('class'), 'wrap')
        doc.make_links_absolute('https://example.com')
        self.assertEqual(doc('a').attr('href'), 'https://example.com/ep/1')

    def test_csp_adapter_xbpq_modifiers_xpath_and_xyqhiker(self):
        import csp_adapter
        self.assertEqual(
            csp_adapter._extract_rule_substring('<div><a title="HD_Demo">x</a></div>', 'a title="&&"[替换:HD_>>]'),
            'Demo',
        )
        self.assertEqual(
            csp_adapter._extract_rule_substring('<div class="box"><span class="t">Hello</span></div>', 'class="box"&&class="t"&&</span>'),
            'Hello',
        )
        xp = csp_adapter.CSPAdapter('csp_XPath', {'cateManual': {'电影': '1'}, 'homeVodNode': '//li'})
        self.assertIsInstance(xp.engine, csp_adapter.XPathEngine)
        xyq = csp_adapter.CSPAdapter('csp_XYQHiker', {'分类名称': '电影', '分类名称替换词': '1'})
        self.assertIsInstance(xyq.engine, csp_adapter.XYQHikerEngine)

    def test_js_and_native_contracts(self):
        entry_js = (JSPLUGINS / 'generic/entry.mjs').read_text(encoding='utf-8')
        drpy_globals = (JSPLUGINS / 'drpy/globals.mjs').read_text(encoding='utf-8')
        drpy_adapter = (JSPLUGINS / 'drpy/adapter.mjs').read_text(encoding='utf-8')
        node_host = (PLUGINS / 'node-plugin-host.cjs').read_text(encoding='utf-8')
        jar_hdr = (SOURCES / 'MediaJARSource.h').read_text(encoding='utf-8')
        catalog_m = (SOURCES / 'TVBoxCatalogStore.m').read_text(encoding='utf-8')
        api_m = (SOURCES / 'MediaAPIClient.m').read_text(encoding='utf-8')
        player_m = (SOURCES / 'MediaPlaybackViewController.m').read_text(encoding='utf-8')

        self.assertIn("'proxy'", entry_js)
        self.assertIn('g.js2Proxy=', entry_js)
        self.assertIn('g.js2Proxy=', drpy_globals)
        self.assertIn('unwrapRemoteDrpyRule', drpy_adapter)
        self.assertIn('global.js2Proxy=', node_host)
        self.assertIn('NSCaseInsensitiveSearch', jar_hdr)
        self.assertIn('NSBackwardsSearch', catalog_m)
        self.assertIn('@"widgets"', catalog_m)
        self.assertIn('[rawApiField.lowercaseString hasPrefix:@"py_"]', catalog_m)
        self.assertIn('@[@"1",@"2",@"3",@"json",@"api"]', api_m)
        self.assertIn('base64EncodedStringWithOptions:0', api_m)
        self.assertIn('result[@"click"]', player_m)
        self.assertIn('10.0*NSEC_PER_SEC', player_m)
        self.assertIn('getAllCookies:', player_m)
        self.assertIn("TextDecoder('gb18030'", node_host)

        media_srv = (PLUGINS / 'media-service.py').read_text(encoding='utf-8')
        self.assertIn("raw_entry_url.lower().startswith('proxy://')", media_srv)
        self.assertIn('_p9978 = urllib.parse.urlsplit(_raw_play_url)', media_srv)

        inspect_m = (SOURCES / 'ResourceContentInspection.m').read_text(encoding='utf-8')
        self.assertIn('@"fwd"', inspect_m)
        self.assertIn('json[@"widgets"]', inspect_m)
    def test_parallel_parses_racing_contracts(self):
        api_client = (ROOT / 'Sources' / 'MediaAPIClient.m').read_text(encoding='utf-8')
        self.assertIn('@property(nonatomic,strong) NSMutableArray<NSURLSessionDataTask *> *parserTasks;', api_client)
        self.assertIn('- (void)cancelActiveParserTasks {', api_client)
        self.assertIn('- (void)launchNextParserTasks {', api_client)
        self.assertIn('NSUInteger maxConcurrent=self.selectedParserID.length?1:3;', api_client)
        self.assertIn('[self cancelActiveParserTasks];', api_client)

    def test_tvbox_ads_webview_injection_contracts(self):
        store_h = (ROOT / 'Sources' / 'TVBoxCatalogStore.h').read_text(encoding='utf-8')
        store_m = (ROOT / 'Sources' / 'TVBoxCatalogStore.m').read_text(encoding='utf-8')
        player_m = (ROOT / 'Sources' / 'MediaPlaybackViewController.m').read_text(encoding='utf-8')
        web_m = (ROOT / 'Sources' / 'MediaWebViewController.m').read_text(encoding='utf-8')
        self.assertIn('adBlockDomainsForCatalogID:', store_h)
        self.assertIn('adBlockContentRuleListJSONForCatalogID:', store_h)
        self.assertIn('+ (NSArray<NSString *> *)adBlockDomainsForCatalogID:', store_m)
        self.assertIn('+ (nullable NSString *)adBlockContentRuleListJSONForCatalogID:', store_m)
        self.assertIn('^https?://%@[:/]', store_m)
        self.assertIn('^https?://[a-z0-9.-]+\\\\.%@[:/]', store_m)
        self.assertNotIn('([^/]+\\\\.)?', store_m)
        self.assertIn('owner.context[@"source"]', player_m)
        self.assertIn('window.__cctvAdDomains', player_m)
        self.assertIn('WKContentRuleListStore.defaultStore', player_m)
        self.assertIn('adBlockContentRuleListJSONForCatalogID:', web_m)
        self.assertLess(len(player_m.splitlines()), 3100)


if __name__ == '__main__':
    unittest.main()
