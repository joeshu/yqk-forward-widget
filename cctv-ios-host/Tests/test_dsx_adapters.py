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

    def test_native_request_roundtrip_preserves_unicode(self):
        body = dsx.encrypt_request('search', {'text': '电影', 'pg': 2}, csrf=123, iv=bytes(16))
        self.assertEqual(dsx.decrypt_request(body)['data']['text'], '电影')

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
        meta = {'u':'https://fixture.test/watch', 's':True, 'p':['https://fixture.test/parser?url=']}
        with mock.patch.object(dsx, '_read_url', return_value=(None,None,b'{"url":"https://fixture.test/video"}',None)), \
             mock.patch.object(dsx, '_probe_media', return_value=('https://fixture.test/video','mp4')):
            result = spider._resolve_play(meta)
        self.assertEqual(spider.client.call.call_args.kwargs['timeout'], 8)
        self.assertEqual(result['format'], 'mp4')
