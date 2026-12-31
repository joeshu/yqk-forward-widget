import base64
import json
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Plugins'))
import host_media_runtime as media
from host_media_relay import MediaRelay
SPEC = importlib.util.spec_from_file_location('dsx_builtin', ROOT / 'Resources/BuiltinMedia/dsx-python.py')
dsx = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(dsx)


class DSXPlaybackTests(unittest.TestCase):
    def test_spider_runtime_keeps_opaque_hls_format_and_signed_headers(self):
        engine = media.PythonSpider(str(ROOT / 'Resources/BuiltinMedia'), 'dsx-python.py')
        try:
            meta = {'v': 1, 'u': 'https://fixture.test/stream?sig=a%2Bb', 'p': [],
                    'h': {'Referer': 'https://fixture.test/'}, 's': False, 'c': '', 'm': 'auto'}
            token = dsx._pack_play(meta)
            self.assertTrue(token.startswith('dsxplay:'))
            with mock.patch.object(sys.modules[engine.spider.__class__.__module__], '_probe_media',
                                   return_value=(meta['u'], 'm3u8')):
                result = media.playback(engine.call('play', {'id': token}))
            self.assertEqual(result['url'], meta['u'])
            self.assertEqual(result['format'], 'hls')
            self.assertTrue(result['nativePlayable'])
            self.assertEqual(result['headers']['Referer'], meta['h']['Referer'])
        finally:
            engine.close()

    def test_verified_media_rejects_error_body(self):
        self.assertEqual(dsx._sniff_media(b'<html>denied</html>'), '')
        self.assertEqual(dsx._sniff_media(b'#EXTM3U\n#EXTINF:6,\nsegment.ts'), 'm3u8')
        self.assertEqual(dsx._sniff_media(b'\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom'), 'mp4')

    def test_play_descriptor_roundtrip_preserves_unicode_and_rejects_tampering(self):
        meta = {'v': 1, 'u': 'https://fixture.test/剧集/ep1.m3u8?签名=a%2Bb', 'p': [],
                'h': {'Referer': 'https://fixture.test/'}, 's': False, 'c': '', 'm': 'auto'}
        token = dsx._pack_play(meta)
        unpacked = dsx._unpack_play(token)
        self.assertEqual(unpacked['u'], meta['u'])
        self.assertEqual(unpacked['h']['Referer'], 'https://fixture.test/')
        self.assertEqual(unpacked['p'], [])
        bad_scheme = 'dsxplay:' + base64.urlsafe_b64encode(
            json.dumps({'v': 1, 'u': ''}).encode()).decode().rstrip('=')
        with self.assertRaises(ValueError):
            dsx._unpack_play(bad_scheme)
        with self.assertRaises(ValueError):
            dsx._unpack_play('dsxplay:%%%not-base64%%%')
        too_long = 'dsxplay:' + base64.urlsafe_b64encode(
            json.dumps({'v': 1, 'u': 'https://fixture.test/x'}).encode()).decode().rstrip('=') + 'A' * 60000
        with self.assertRaises(ValueError):
            dsx._unpack_play(too_long)

    def test_v7_client_normalizes_wex_sites_and_keeps_config_key(self):
        client = dsx.V7Client(['http://fixture.test/wex/'], 'AppV7Dsx')
        self.assertEqual(client.wex_sites, ['http://fixture.test/wex'])
        self.assertEqual(client.config_key, 'AppV7Dsx')
        self.assertIsNone(client.config)

    def test_hls_relay_preserves_signed_segment_and_local_extension(self):
        relay = MediaRelay()
        self.addCleanup(relay.close)
        with mock.patch.object(relay, '_should_speculative_warmup', return_value=False):
            playlist = relay.rewrite('#EXTM3U\n#EXTINF:6,\nts/opaque?sig=a%2Bb\n#EXTINF:6,\npart.m4s',
                                     'https://fixture.test/play/list', {}, ('https','fixture.test'), 'http://localhost')
        first, second = [line.rsplit('/',1)[-1] for line in playlist.splitlines() if line.startswith('http')]
        with mock.patch.object(relay, '_should_speculative_warmup', return_value=False):
            fragmented = relay.rewrite('#EXTM3U\n#EXT-X-MAP:URI="init"\n#EXTINF:6,\nchunk',
                                       'https://fixture.test/play/list', {}, ('https','fixture.test'), 'http://localhost')
        self.assertIn('.mp4"', fragmented)
        self.assertTrue(fragmented.strip().endswith('.m4s'))
        self.assertTrue(first.endswith('.ts'))
        self.assertTrue(second.endswith('.m4s'))
        self.assertEqual(relay.segments[first][0][0], 'https://fixture.test/play/ts/opaque?sig=a%2Bb')

    def test_slow_secret_parser_leaves_time_for_backup(self):
        spider = dsx.Spider()
        spider.client = mock.Mock()
        spider.client.call.side_effect = TimeoutError()
        spider.client.parse_decrypt.side_effect = TimeoutError()
        meta = {'u': 'https://fixture.test/watch', 's': True, 'p': ['https://fixture.test/parser?url=']}
        with mock.patch.object(dsx, '_read_url', return_value=(200, {}, b'{"url":"https://fixture.test/video"}', None)), \
             mock.patch.object(dsx, '_probe_media', return_value=('https://fixture.test/video', 'mp4')):
            result = spider._resolve_play(meta)
        self.assertEqual(result['url'], 'https://fixture.test/video')
        self.assertEqual(result['format'], 'mp4')
        self.assertEqual(spider.client.call.call_args[0][0], 'secret_parse_api_url')
