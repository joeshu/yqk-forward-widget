import builtins
import http.client
import http.server
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
from contextlib import redirect_stdout
from unittest import mock

PLUGINS = Path(__file__).resolve().parents[1] / 'Plugins'
sys.path.insert(0, str(PLUGINS))
import host_media_runtime as media
from host_media_relay import MediaRelay, safe_error_summary
SPEC = importlib.util.spec_from_file_location('media_service', PLUGINS / 'media-service.py')
transport = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(transport)

SPIDER = '''
class Spider:
    def init(self, extend=''): self.options=extend
    def homeContent(self, filter): return {'class':[{'type_id':'movies','type_name':'电影'}]}
    def homeVideoContent(self): return {'list':[{'vod_id':'movie/1','vod_name':'测试电影','vod_pic':'https://example.test/1.jpg'}]}
    def categoryContent(self, tid, pg, filter, extend): return {'page':int(pg),'pagecount':3,'list':[{'vod_id':tid+pg,'vod_name':'分页'}]}
    def searchContent(self, key, quick, pg='1'): return {'page':int(pg),'pagecount':2,'list':[{'vod_id':key,'vod_name':key}]}
    def detailContent(self, ids): return {'list':[{'vod_id':ids[0],'vod_name':'详情','vod_play_from':'甲$$$乙','vod_play_url':'第一集$https://a.test/one?a=$x#第二集$two$$$正片$three'}]}
    def playerContent(self, flag, id, vipFlags): return {'parse':0,'url':id if id.startswith('http') else 'https://a.test/'+id, 'header':{'Referer':'https://a.test/','User-Agent':'fixture'}}
    def destroy(self): self.destroyed=True
'''


import host_media_relay


class MediaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._orig_is_public = host_media_relay._is_public_network_host
        host_media_relay._is_public_network_host = lambda host, port=80: True

    @classmethod
    def tearDownClass(cls):
        host_media_relay._is_public_network_host = cls._orig_is_public

    def test_control_token_protects_health_api_and_media_routes(self):
        token = 'unit-test-control-token'
        runtime = media.MediaRuntime()
        with mock.patch.dict(os.environ, {'CCTVHOST_CONTROL_TOKEN': token}):
            server = transport.Server(('127.0.0.1', 0), runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            def request(path, headers=None):
                conn = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                conn.request('GET', path, headers=headers or {})
                response = conn.getresponse()
                body = response.read()
                conn.close()
                return response.status, body
            self.assertEqual(request('/health')[0], 403)
            self.assertEqual(request('/api/v1/home')[0], 403)
            self.assertEqual(request('/health', {'X-CCTVHost-Token': token})[0], 200)
            # A-09: Media routes now enforce X-CCTVHost-Token when control_token is configured.
            for media_path in ('/media/not-a-token', '/artwork/not-a-token', '/cenc/not-a-token.mp4', '/spider/test', '/_cctvhost/host-fetch'):
                self.assertEqual(request(media_path)[0], 403, f'{media_path} must reject missing token')
                self.assertNotEqual(request(media_path, {'X-CCTVHost-Token': token})[0], 403, f'{media_path} must accept valid token')
        finally:
            server.shutdown()
            server.server_close()
            runtime.close()
            thread.join(timeout=2)

    def test_nested_playback_aliases_keep_signed_addresses_and_per_choice_headers(self):
        result = media.playback({'url': {'values': [
            {'url': 'http://127.0.0.1:18700/one.m3u8?sig=a%2Bb',
             'headers': {'Cookie': 'fixture-local-auth'}},
            {'playUrl': 'http://127.0.0.1:18700/two.m3u8?sig=c%2Fd',
             'headers': {'Cookie': 'fixture-local-auth'}},
            {'url': 'https://external.test/video.m3u8',
             'headers': {'Referer': 'https://external.test/'}}]}})
        self.assertTrue(result['url'].endswith('?sig=a%2Bb'))
        self.assertEqual(len(result['alternates']), 3)
        self.assertTrue(result['alternates'][1]['url'].endswith('?sig=c%2Fd'))
        self.assertEqual(result['alternates'][1]['headers']['Cookie'], 'fixture-local-auth')
        self.assertNotIn('Cookie', result['alternates'][2].get('headers', {}))

    def test_invalid_first_quality_does_not_hide_valid_media_or_leak_its_headers(self):
        rows = [{'url': '', 'format': 'invalid', 'headers': {'Cookie': 'invalid-choice'}},
                {'playUrl': 'https://cdn.test/video.m3u8?sig=a%2Bb',
                 'format': 'hls', 'headers': {'X-Quality': 'valid'}}]
        for shape in (rows, {'values': rows}):
            with self.subTest(shape=type(shape).__name__):
                result = media.playback({'url': shape})
                self.assertEqual(result['url'], rows[1]['playUrl'])
                self.assertEqual(result['headers'], {'X-Quality': 'valid'})
                self.assertEqual(result['format'], 'hls')
                self.assertEqual(len(result['alternates']), 1)
        result = media.playback({'url': 'https://cdn.test/main.m3u8',
                                 'alternates': [{'playUrl': rows[1]['playUrl']}]})
        self.assertEqual(result['alternates'][0]['url'], rows[1]['playUrl'])
        with self.assertRaises(media.MediaError):
            media.playback({'url': [{'url': 'javascript:invalid'}]})

    def test_quality_choices_have_independent_web_and_native_routing(self):
        result = media.playback({'url': [
            {'url': 'https://site.test/watch.html', 'parse': 1, 'requiresWebPlayback': True},
            {'url': 'https://cdn.test/movie.m3u8?sig=a%2Bb', 'parse': 0},
            {'url': 'https://cdn.test/stream', 'format': 'hls', 'parse': 0}]})
        web, hls, extensionless = result['alternates']
        self.assertTrue(web['requiresWebPlayback'])
        self.assertFalse(web['nativePlayable'])
        self.assertFalse(hls['requiresWebPlayback'])
        self.assertTrue(hls['nativePlayable'])
        self.assertEqual(hls['parse'], 0)
        self.assertTrue(extensionless['nativePlayable'])
        self.assertEqual(extensionless['format'], 'hls')

    def test_home_preserves_only_structured_recommendation_failure(self):
        for flag, expected in ((True, True), (False, False), ('true', False), (None, False)):
            with self.subTest(flag=flag):
                result = media.home({'class': [{'type_id': 'movie', 'type_name': 'Movies'}],
                                     'recommendationsUnavailable': flag,
                                     'warning': 'untrusted upstream message'})
                self.assertIs(result['recommendationsUnavailable'], expected)
                self.assertEqual(result['categories'][0]['id'], 'movie')
                self.assertNotIn('warning', result)


    def test_html_playback_fallback_requests_web_resolution(self):
        with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                'url': 'https://fixture.test/play/one.html', 'parse': 0,
                'format': 'mp4', 'contentType': 'video/mp4'}):
            result = self.engine.call('play', {'id': 'one'})
        self.assertEqual(result['parse'], 1)
        self.assertTrue(result['requiresWebPlayback'])
        self.assertNotIn('format', result)
        with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                'url': 'https://fixture.test/123/1/7', 'parse': 0, 'format': 'mp4'}):
            result = self.engine.call('play', {'id': 'https://fixture.test/123/1/7'})
        self.assertEqual(result['parse'], 1)
        with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                'url': 'https://fixture.test/video.m3u8?signature=a%2Bb', 'parse': 0}):
            result = self.engine.call('play', {'id': 'one'})
        self.assertEqual(result['url'], 'https://fixture.test/video.m3u8?signature=a%2Bb')
        self.assertEqual(result['parse'], 0)

    def test_youku_style_parser_result_stays_in_host_web_player(self):
        page = 'https://v.youku.com/video?vid=fixture-show-id'
        with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                'jx': 1, 'parse': 1, 'url': page, 'header': ''}):
            result = self.runtime.call('play', {'lineId': '优酷', 'id': 'fixture-video-id'})
        self.assertEqual(result['url'], page)
        self.assertEqual(result['jx'], 1)
        self.assertEqual(result['parse'], 1)
        self.assertTrue(result['requiresWebPlayback'])
        self.assertFalse(result['nativePlayable'])

    def test_empty_spider_play_result_uses_direct_episode_media_url(self):
        address = 'https://cdn.fixture.test/episode.m3u8?token=a%2Fb&expires=123'
        self.engine.spider.playerContent = lambda *_: None
        with mock.patch('builtins.print') as log:
            result = self.runtime.call('play', {'lineId': '主线', 'id': address})
        self.assertEqual(result['url'], address)
        self.assertTrue(result['nativePlayable'])
        self.assertFalse(result['requiresWebPlayback'])
        events = [json.loads(call.args[0].split('] ', 1)[1]) for call in log.call_args_list
                  if str(call.args[0]).startswith('[CCTVHostMediaResult] ')]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]['event'], 'media_play_direct_episode_fallback')
        self.assertNotIn('token', json.dumps(events))
        self.assertNotIn('cdn.fixture.test', json.dumps(events))

    def test_dash_manifest_is_a_native_cicada_playback_result(self):
        address = 'https://cdn.fixture.test/manifest.mpd?token=a%2Fb'
        with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                'url': address, 'format': 'mpd', 'parse': 1, 'jx': 1,
                'header': {'Referer': 'https://source.fixture.test/'}}):
            result = self.runtime.call('play', {'lineId': '主线', 'id': 'episode-1'})
        self.assertEqual(result['url'], address)
        self.assertEqual(result['playbackEngine'], 'cicada')
        self.assertTrue(result['directMedia'])
        self.assertFalse(result['nativePlayable'])
        self.assertFalse(result['requiresWebPlayback'])

    def test_dash_mime_routes_extensionless_media_directly(self):
        address = 'https://cdn.fixture.test/dash/stream?id=fixture'
        for metadata in ({'contentType': 'application/dash+xml'},
                         {'format': 'application/dash+xml'}):
            with self.subTest(metadata=metadata):
                with mock.patch.object(self.engine.spider, 'playerContent', return_value={
                        'url': address, **metadata, 'parse': 1}):
                    result = self.runtime.call('play', {'lineId': '主线', 'id': 'episode-1'})
                self.assertEqual(result['url'], address)
                self.assertEqual(result['playbackEngine'], 'cicada')
                self.assertTrue(result['directMedia'])
                self.assertFalse(result['requiresWebPlayback'])

    def test_empty_spider_result_direct_episode_mpd_is_recognized(self):
        address = 'https://cdn.fixture.test/episode.mpd?token=a%2Fb'
        self.engine.spider.playerContent = lambda *_: None
        result = self.runtime.call('play', {'lineId': '主线', 'id': address})
        self.assertEqual(result['url'], address)
        self.assertEqual(result['playbackEngine'], 'cicada')
        self.assertTrue(result['directMedia'])
        self.assertFalse(result['requiresWebPlayback'])

    def test_direct_episode_fallback_does_not_override_explicit_errors_or_pages(self):
        address = 'https://cdn.fixture.test/episode.m3u8?token=private'
        for raw in ({'error': 'source denied'},
                    {'message': 'temporarily unavailable'},
                    {'data': {'status': 'empty'}}):
            with self.subTest(raw=raw):
                self.engine.spider.playerContent = lambda *_args, value=raw: value
                with self.assertRaises(media.MediaError) as raised:
                    self.runtime.call('play', {'id': address})
                self.assertEqual(raised.exception.code, 'NO_MEDIA')
        self.engine.spider.playerContent = lambda *_: {'url': 'https://site.fixture.test/watch.html'}
        page_result = self.runtime.call('play', {'id': address})
        self.assertEqual(page_result['url'], 'https://site.fixture.test/watch.html')
        self.assertTrue(page_result['requiresWebPlayback'])
        self.engine.spider.playerContent = lambda *_: None
        for address in ('opaque-episode-id', 'https://site.fixture.test/watch.html',
                        'javascript:alert(1)', 'https://user:password@cdn.fixture.test/movie.mp4'):
            with self.subTest(address=address):
                with self.assertRaises(media.MediaError):
                    self.runtime.call('play', {'id': address})

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        Path(self.tmp.name, '影视.py').write_text(SPIDER)
        self.engine = media.PythonSpider(self.tmp.name, '影视.py')
        self.runtime = media.MediaRuntime(self.engine)

    def tearDown(self):
        self.runtime.close()
        self.tmp.cleanup()

    def test_python_spider_prepare_logs_module_and_init_phase_timings(self):
        source = Path(self.tmp.name, 'slow.py')
        source.write_text('''import time
class Spider:
    def init(self, extend=''):
        time.sleep(0.05)
    def homeContent(self, filter): return {'list': []}
''')
        output = io.StringIO()
        phases = []
        previous_callback = vars(builtins).get('_cctvhost_python_stage')
        builtins._cctvhost_python_stage = lambda identifier, phase: phases.append((identifier, phase))
        owner = type('Owner', (), {'identifier': 'timing-fixture'})()
        current_thread = threading.current_thread()
        previous_owner = getattr(current_thread, '_host_session', None)
        current_thread._host_session = owner
        try:
            with redirect_stdout(output):
                engine = media.PythonSpider(self.tmp.name, 'slow.py')
        finally:
            if previous_owner is None:
                del current_thread._host_session
            else:
                current_thread._host_session = previous_owner
            vars(builtins).pop('_cctvhost_python_stage', None)
            if previous_callback is not None:
                builtins._cctvhost_python_stage = previous_callback
        try:
            events = [json.loads(line.split(' ', 1)[1])
                      for line in output.getvalue().splitlines()
                      if line.startswith('[CCTVHostMediaAPI] ')]
            names = [event['event'] for event in events]
            self.assertEqual(names, ['python_spider_prepare_started',
                                     'python_spider_module_loaded',
                                     'python_spider_constructor_started',
                                     'python_spider_init_started',
                                     'python_spider_init_succeeded',
                                     'python_spider_ready'])
            init = next(event for event in events if event['event'] == 'python_spider_init_succeeded')
            self.assertGreaterEqual(init['elapsed_ms'], 40)
            self.assertTrue(all(event['entry'] == 'slow.py' for event in events))
            self.assertEqual(phases, [
                ('timing-fixture', 'spider_module_import_started'),
                ('timing-fixture', 'spider_module_loaded'),
                ('timing-fixture', 'spider_constructor_started'),
                ('timing-fixture', 'spider_init_started'),
                ('timing-fixture', 'spider_init_succeeded'),
                ('timing-fixture', 'spider_ready'),
            ])
        finally:
            engine.close()

    def test_spider_home_pagination_multiline_and_play_headers(self):
        home = self.runtime.call('home')
        self.assertEqual(home['categories'], [{'id': 'movies', 'name': '电影'}])
        self.assertEqual(home['items'][0]['id'], 'movie/1')
        page = self.runtime.call('category', {'categoryId': 'movies', 'page': 2})
        self.assertEqual((page['page'], page['pagecount'], page['hasMore']), (2, 3, True))
        self.assertEqual(self.runtime.call('search', {'keyword': '中文', 'page': 2})['hasMore'], False)
        detail = self.runtime.call('detail', {'id': 'movie/1'})
        self.assertEqual([line['id'] for line in detail['lines']], ['甲', '乙'])
        self.assertEqual(detail['lines'][0]['episodes'][0]['id'], 'https://a.test/one?a=$x')
        play = self.runtime.call('play', {'lineId': '乙', 'id': 'three'})
        self.assertEqual(play['headers']['Referer'], 'https://a.test/')
        self.assertEqual(play['url'], 'https://a.test/three')

    def test_detail_preserves_optional_metadata_for_native_film_page(self):
        detail = media.detail({'vod_id': 'film-1', 'vod_name': '影片',
                               'vod_content': '简介', 'vod_actor': '演员',
                               'vod_year': '2026', 'vod_area': '中国大陆',
                               'vod_lang': '普通话', 'vod_class': '剧集',
                               'vod_director': '导演', 'vod_remarks': '更新中',
                               'backdrop': 'https://example.test/banner.jpg',
                               'vod_play_from': '主线', 'vod_play_url': '第1集$opaque'},
                              'film-1')
        self.assertEqual((detail['year'], detail['area'], detail['lang'], detail['type']),
                         ('2026', '中国大陆', '普通话', '剧集'))
        self.assertEqual((detail['director'], detail['remarks'], detail['banner']),
                         ('导演', '更新中', 'https://example.test/banner.jpg'))
        self.assertEqual(detail['description'], '简介')

    def test_detail_normalizes_url_episodes_for_native_picker(self):
        value = media.detail({'vod_id': 'film-2', 'vod_name': 'URL 分集',
                              'episodes': [{'title': '第 1 集', 'url': 'https://cdn.test/one?token=a%2Bb'},
                                           {'name': '第 2 集', 'id': 'opaque-2'},
                                           {'name': '缺少地址'}]}, 'film-2')
        self.assertEqual(value['lines'][0]['episodes'], [
            {'id': 'https://cdn.test/one?token=a%2Bb', 'name': '第 1 集'},
            {'id': 'opaque-2', 'name': '第 2 集'},
        ])

    def test_detail_unwraps_common_provider_envelopes_and_episode_aliases(self):
        value = media.detail({'code': 200, 'data': {'vod_info': {
            'vod_id': 'wrapped-film', 'vod_name': '包装详情',
            'episodes': [{'label': '第 1 集', 'play_url': 'https://cdn.test/1.m3u8?token=a%2Fb'},
                         {'title': '第 2 集', 'value': 'opaque-2'}]}}}, 'wrapped-film')
        self.assertEqual(value['name'], '包装详情')
        self.assertEqual(value['lines'][0]['episodes'], [
            {'id': 'https://cdn.test/1.m3u8?token=a%2Fb', 'name': '第 1 集'},
            {'id': 'opaque-2', 'name': '第 2 集'},
        ])

    def test_detail_falls_back_to_raw_maccms_episodes_when_normalized_lines_are_empty(self):
        value = media.detail({'vod_id': 'mixed-film', 'vod_name': '混合格式',
                              'lines': [{'id': 'empty', 'name': '空线路', 'episodes': []}],
                              'vod_play_from': '主线',
                              'vod_play_url': '第 1 集$https://cdn.test/one.m3u8?token=a%2Fb'},
                             'mixed-film')
        self.assertEqual(value['lines'], [{
            'id': '主线', 'name': '主线',
            'episodes': [{'id': 'https://cdn.test/one.m3u8?token=a%2Fb', 'name': '第 1 集'}],
        }])

    def test_search_cache_is_provider_and_page_scoped_and_returns_copies(self):
        with mock.patch.object(self.engine, 'call', wraps=self.engine.call) as call:
            a = self.runtime.call('search', {'keyword': 'word', 'page': 1, 'provider': 'one'})
            a['items'].clear()
            b = self.runtime.call('search', {'keyword': 'word', 'page': 1, 'provider': 'one'})
            self.assertEqual(len(b['items']), 1)
            self.assertEqual(call.call_count, 1)
            self.runtime.call('search', {'keyword': 'word', 'page': 2, 'provider': 'one'})
            self.runtime.call('search', {'keyword': 'word', 'page': 1, 'provider': 'two'})
            self.assertEqual(call.call_count, 3)

    def test_identical_inflight_catalog_requests_merge_but_parameters_stay_isolated(self):
        original = self.engine.call
        entered = threading.Event()
        waiter_entered = threading.Event()
        release = threading.Event()
        calls = []
        results = []
        class ObservedWait:
            def __init__(self): self.event = threading.Event()
            def wait(self, timeout=None):
                waiter_entered.set()
                return self.event.wait(timeout)
            def set(self): self.event.set()
            def is_set(self): return self.event.is_set()
        class ObservedFlight:
            def __init__(self):
                self.ready = ObservedWait()
                self.value = None
                self.error = None
        def delayed(operation, args):
            calls.append((operation, dict(args)))
            if args.get('keyword') == 'same':
                entered.set()
                self.assertTrue(release.wait(2))
            return original(operation, args)
        with mock.patch.object(self.engine, 'call', side_effect=delayed), mock.patch.object(media, '_MediaFlight', ObservedFlight):
            first = threading.Thread(target=lambda: results.append(self.runtime.call('search', {'keyword': 'same', 'page': 1})))
            second = threading.Thread(target=lambda: results.append(self.runtime.call('search', {'keyword': 'same', 'page': 1})))
            try:
                first.start()
                self.assertTrue(entered.wait(2))
                second.start()
                self.assertTrue(waiter_entered.wait(2))
            finally:
                release.set()
                first.join(2)
                if second.ident is not None:
                    second.join(2)
            self.assertFalse(first.is_alive())
            self.assertFalse(second.is_alive())
            self.assertEqual(len(results), 2)
            self.assertEqual(len(calls), 1)
            different = self.runtime.call('search', {'keyword': 'different', 'page': 1})
            self.assertEqual(different['items'][0]['name'], 'different')
            self.assertEqual(len(calls), 2)

    def test_playback_marks_web_tasks_and_rejects_invalid_schemes(self):
        self.assertEqual(media.playback({'parse': 1, 'url': 'https://a.test/'})['parse'], 1)
        self.assertEqual(media.playback({'jx': 1, 'url': 'https://a.test/watch'})['jx'], 1)
        for result in [{'url': 'file:///private/data'}, {'url': ''}]:
            with self.assertRaises(media.MediaError):
                media.playback(result)
        with self.assertRaises(media.MediaError):
            media.playback({'url': 'https://user:pass@example.test/video'})
        value = media.playback({'url': 'https://a.test/video', 'header': {'X-Foo': 'ok', 'Cookie': 'one\r\ntwo', 'Host': 'spoof'}})
        self.assertEqual(value['headers'], {'X-Foo': 'ok'})
        text_headers = media.playback({'url': 'https://a.test/video', 'header': 'User-Agent$fixture#Referer$https://a.test/'})
        self.assertEqual(text_headers['headers'], {'User-Agent': 'fixture', 'Referer': 'https://a.test/'})
        choices = media.playback({'url': {'values': [{'name': '1080P', 'url': 'https://a.test/1080.m3u8'},
                                                      {'name': '720P', 'url': 'https://a.test/720.m3u8'}],
                                  'headers': {'Referer': 'https://a.test/'}}})
        self.assertEqual(choices['url'], 'https://a.test/1080.m3u8')
        self.assertEqual(choices['alternates'][1]['name'], '720P')
        self.assertEqual(choices['headers']['Referer'], 'https://a.test/')

    def test_playback_explicit_proxy_accepts_only_absolute_proxy_addresses(self):
        value = media.playback({'url': 'hongguo://episode-42', 'proxy': 1,
                                'format': 'mp4', 'contentType': 'video/mp4'})
        self.assertEqual(value['url'], 'hongguo://episode-42')
        self.assertTrue(value['proxy'])
        self.assertTrue(value['nativePlayable'])
        with self.assertRaises(media.MediaError):
            media.playback({'url': 'javascript:alert(1)', 'proxy': 1})
        with self.assertRaises(media.MediaError):
            media.playback({'url': 'hongguo://episode-42'})
        nested = media.playback({'url': {'url': 'x:episode-42', 'proxy': 1, 'format': 'mp4'}})
        self.assertEqual(nested['url'], 'x:episode-42')
        self.assertTrue(nested['proxy'])

    def test_playback_removes_only_redundant_hls_format_suffix(self):
        signed = 'https://a.test/master.m3u8?token=a%2Fb&expires=123&format=.m3u8'
        repaired = media.playback({'url': signed, 'parse': 0, 'format': 'hls',
                                   'contentType': 'application/vnd.apple.mpegurl',
                                   'header': {'Referer': 'https://a.test/'}})
        self.assertEqual(repaired['url'], 'https://a.test/master.m3u8?token=a%2Fb&expires=123')
        self.assertEqual(repaired['headers']['Referer'], 'https://a.test/')
        # Do not rewrite an extensionless endpoint, a non-HLS response, or a
        # playlist whose path has no .m3u8 extension.
        extensionless = 'https://a.test/media?token=x&format=.m3u8'
        self.assertEqual(media.playback({'url': extensionless, 'format': 'hls'})['url'], extensionless)
        explicit = 'https://a.test/master.m3u8?format=.m3u8'
        self.assertEqual(media.playback({'url': explicit, 'format': 'mp4'})['url'], explicit)

    def test_playback_normalizes_nested_media_metadata_and_legacy_url_shapes(self):
        wrapped = media.playback({'code': 1, 'parse': '0', 'headers': {'X-Shared': 'top'},
            'data': {'url': {'url': '//cdn.test/manifest.php?token=a%2Fb', 'format': 'hls',
                            'contentType': 'application/vnd.apple.mpegurl',
                            'header': {'Referer': 'https://site.test/'}}}})
        self.assertEqual(wrapped['url'], 'https://cdn.test/manifest.php?token=a%2Fb')
        self.assertEqual(wrapped['headers'], {'X-Shared': 'top', 'Referer': 'https://site.test/'})
        self.assertTrue(wrapped['nativePlayable'])
        self.assertFalse(wrapped['requiresWebPlayback'])
        self.assertEqual(wrapped['contentType'], 'application/vnd.apple.mpegurl')
        self.assertEqual(media.playback({'url': ['//cdn.test/1.m3u8', 'https://cdn.test/2.m3u8']})['url'],
                         'https://cdn.test/1.m3u8')
        self.assertEqual(len(media.playback({'url': ['https://cdn.test/1.m3u8',
                                                     'https://cdn.test/2.m3u8']})['alternates']), 2)
        self.assertFalse(media.playback({'url': 'https://cdn.test/1.m3u8',
                                         'requiresWebPlayback': 'false'})['requiresWebPlayback'])
        quality_list = media.playback({'url': [
            {'name': '主线路', 'url': 'https://cdn.test/manifest.php?token=one',
             'format': 'hls', 'parse': 1,
             'header': {'Referer': 'https://site.test/'}, 'headers': {'X-Quality': 'main'}},
            {'name': '备用', 'url': 'https://cdn.test/backup.m3u8'}]})
        self.assertTrue(quality_list['nativePlayable'])
        self.assertFalse(quality_list['requiresWebPlayback'])
        self.assertEqual(quality_list['headers'], {'Referer': 'https://site.test/',
                                                    'X-Quality': 'main'})
        self.assertEqual(quality_list['alternates'][0]['format'], 'hls')

    def test_playback_decodes_html_escaped_hls_query_separators(self):
        encoded = 'https://a.test/master.m3u8?token=a%2Fb&amp;expires=123&amp;format=.m3u8'
        repaired = media.playback({'url': encoded, 'format': 'hls'})
        self.assertEqual(repaired['url'], 'https://a.test/master.m3u8?token=a%2Fb&expires=123')

    def test_playback_preserves_safe_headers_per_quality_choice(self):
        choices = media.playback({'url': {'values': [
            {'name': '1080P', 'url': 'https://a.test/1080.m3u8',
             'headers': {'X-Quality': 'high', 'Host': 'spoof'}},
            {'name': '720P', 'url': 'https://a.test/720.m3u8',
             'header': 'X-Quality$low#Referer$https://a.test/watch'}],
            'headers': {'X-Shared': 'source'}}})
        # The first quality is the primary URL, so its request headers must be
        # used immediately. Keep source-wide headers separately so selecting a
        # different quality does not inherit the first quality's credentials.
        self.assertEqual(choices['headers'], {'X-Shared': 'source', 'X-Quality': 'high'})
        self.assertEqual(choices['baseHeaders'], {'X-Shared': 'source'})
        self.assertEqual(choices['alternates'][0]['headers'], {'X-Quality': 'high'})
        self.assertEqual(choices['alternates'][1]['headers'], {
            'X-Quality': 'low', 'Referer': 'https://a.test/watch'})

    def test_top_level_alternates_keep_quality_specific_headers(self):
        value = media.playback({'url': 'https://a.test/default.m3u8',
                                'alternates': [{'name': '专用线路', 'url': 'https://a.test/specific.m3u8',
                                                'header': {'X-Quality': 'specific'}}]})
        self.assertEqual(value['alternates'][0]['headers'], {'X-Quality': 'specific'})

    def test_quality_alternates_preserve_codec_capability_metadata(self):
        value = media.playback({'url': 'https://a.test/default.m3u8', 'alternates': [
            {'name': 'VP9', 'url': 'https://a.test/vp9.webm', 'videoCodec': 'VP9'},
            {'name': 'H264', 'url': 'https://a.test/h264.mp4', 'videoCodec': 'AVC1'}]})
        self.assertEqual([row['videoCodec'] for row in value['alternates']], ['VP9', 'AVC1'])

    def test_plugin_error_summary_keeps_reason_but_redacts_signed_urls(self):
        value = safe_error_summary('source timeout at https://cdn.test/session?access_token=private-value')
        self.assertIn('source timeout', value)
        self.assertNotIn('cdn.test', value)
        self.assertNotIn('private-value', value)
        xtream = safe_error_summary('failed /movie/xtream-user/private-password/42.mp4')
        self.assertNotIn('xtream-user', xtream)
        self.assertNotIn('private-password', xtream)
        self.assertLessEqual(len(safe_error_summary('x' * 500)), 180)

    def test_busy_spider_does_not_execute_concurrently(self):
        self.engine.lock_timeout = .01
        self.engine.lock.acquire()
        try:
            with self.assertRaisesRegex(media.MediaError, '排队超时'):
                self.runtime.call('search', {'keyword': 'busy'})
        finally:
            self.engine.lock.release()

    def test_local_proxy_queue_allows_long_first_decode_without_changing_normal_api_timeout(self):
        self.engine.lock_timeout = .01
        self.engine.proxy_lock_timeout = .5
        self.engine.spider.localProxy = lambda _args: [200, {'Content-Type': 'video/mp4'}, b'frame']
        started = threading.Event()
        results, failures = [], []
        self.engine.lock.acquire()

        def invoke_proxy():
            started.set()
            try:
                results.append(self.runtime.call('proxy', {'method': 'GET'}))
            except Exception as error:
                failures.append(error)

        worker = threading.Thread(target=invoke_proxy)
        worker.start()
        try:
            self.assertTrue(started.wait(1))
            time.sleep(.05)
        finally:
            self.engine.lock.release()
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual(failures, [])
        self.assertEqual(results, [[200, {'Content-Type': 'video/mp4'}, b'frame']])

        self.engine.lock.acquire()
        try:
            with self.assertRaisesRegex(media.MediaError, '排队超时'):
                self.runtime.call('search', {'keyword': 'busy'})
        finally:
            self.engine.lock.release()

    def test_spider_serializes_overlapping_requests_instead_of_immediate_busy(self):
        self.engine.lock_timeout = 1.0
        active = 0
        maximum_active = 0
        guard = threading.Lock()

        def enter():
            nonlocal active, maximum_active
            with guard:
                active += 1
                maximum_active = max(maximum_active, active)
            time.sleep(.08)
            with guard:
                active -= 1

        self.engine.spider.homeContent = lambda _filter: (enter() or {'list': []})
        self.engine.spider.searchContent = lambda _key, _quick, _page='1': (enter() or {'list': []})
        results = []
        failures = []

        def invoke(operation):
            try:
                results.append(self.engine.call(operation, {'keyword': 'fixture'}))
            except Exception as error:
                failures.append(error)

        first = threading.Thread(target=invoke, args=('home',))
        second = threading.Thread(target=invoke, args=('search',))
        first.start()
        time.sleep(.01)
        second.start()
        first.join(1)
        second.join(1)
        self.assertFalse(first.is_alive() or second.is_alive())
        self.assertEqual(failures, [])
        self.assertEqual(len(results), 2)
        self.assertEqual(maximum_active, 1)

    def test_runtime_call_checkpoints_distinguish_success_and_failure(self):
        handler = object.__new__(transport.Handler)
        runtime = mock.Mock()
        runtime.call.return_value = {'items': []}
        with mock.patch.object(transport, 'report_runtime_stage') as stage:
            handler.call_runtime(runtime, 'category', {}, 'request-fixture', 'trace-fixture')
        self.assertEqual([x.args[0] for x in stage.call_args_list],
                         ['media_call_category_started', 'media_call_category_succeeded'])
        runtime.call.side_effect = RuntimeError('fixture')
        with mock.patch.object(transport, 'report_runtime_stage') as stage:
            with self.assertRaises(RuntimeError):
                handler.call_runtime(runtime, 'category', {}, 'request-fixture', 'trace-fixture')
        self.assertEqual([x.args[0] for x in stage.call_args_list],
                         ['media_call_category_started', 'media_call_category_failed'])
        self.assertFalse(hasattr(threading.current_thread(), '_host_media_request_context'))

    def test_relay_manifest_diagnostics_are_bounded_and_do_not_include_signed_url(self):
        relay = MediaRelay(limit=1)
        token = relay.register('https://fixture.test/index.m3u8?token=private', {'Range': 'bytes=4-8'}, diagnostic_id='manifest-trace')
        response = mock.Mock(status=200)
        response.headers = {'Content-Type': 'application/vnd.apple.mpegurl'}
        response.geturl.return_value = 'https://fixture.test/index.m3u8?token=private'
        response.read.return_value = b'#EXTM3U\n#EXT-X-ENDLIST\n'
        handler = mock.Mock()
        handler.headers = {'Range': 'bytes=0-1'}
        handler.server.server_port = 18799
        with mock.patch('urllib.request.build_opener') as opener, mock.patch('builtins.print') as log:
            opener.return_value.open.return_value = response
            relay.serve(handler, token, head=True)
            relay.serve(handler, token)
            relay.serve(handler, token)
        for opened in opener.return_value.open.call_args_list:
            self.assertIsNone(opened.args[0].get_header('Range'))
        records = [json.loads(x.args[0].split('] ', 1)[1]) for x in log.call_args_list]
        self.assertEqual([x['event'] for x in records],
                         ['media_relay_manifest_requested', 'media_relay_manifest_readable'])
        self.assertEqual(records[1]['upstream_status'], 200)
        self.assertNotIn('private', json.dumps(records))
        relay.register('https://fixture.test/second.m3u8', {})
        self.assertNotIn(token, relay.diagnosed_manifests)
        relay.close()
        self.assertFalse(relay.diagnosed_manifests)

    def test_http_handler_propagates_request_ids_to_spider_queue_diagnostics(self):
        handler = object.__new__(transport.Handler)
        observed = {}

        class Runtime:
            def call(self, operation, args):
                observed['operation'] = operation
                observed['args'] = args
                observed['context'] = getattr(threading.current_thread(), '_host_media_request_context', None)
                return {'ok': True}

        result = handler.call_runtime(Runtime(), 'detail', {'id': 'fixture'}, 'request-fixture', 'trace-fixture')
        self.assertEqual(result, {'ok': True})
        self.assertEqual(observed['context'], {
            'request_id': 'request-fixture', 'correlation_id': 'trace-fixture', 'operation': 'detail'})
        self.assertFalse(hasattr(threading.current_thread(), '_host_media_request_context'))

    def test_queued_spider_log_joins_service_request_and_correlation_ids(self):
        self.engine.lock_timeout = 1.0
        self.engine.service_identifier = 'service-fixture'
        self.engine.lock.acquire()
        output = io.StringIO()
        failures = []

        def invoke():
            thread = threading.current_thread()
            thread._host_media_request_context = {
                'request_id': 'request-fixture', 'correlation_id': 'trace-fixture'}
            try:
                self.engine.call('search', {'keyword': 'queued'})
            except Exception as error:
                failures.append(error)
            finally:
                del thread._host_media_request_context

        worker = threading.Thread(target=invoke)
        try:
            with redirect_stdout(output):
                worker.start()
                time.sleep(.12)
                self.engine.lock.release()
                worker.join(1)
        finally:
            if self.engine.lock.locked():
                self.engine.lock.release()
        self.assertFalse(worker.is_alive())
        self.assertEqual(failures, [])
        record = json.loads(output.getvalue().split(' ', 1)[1])
        self.assertEqual(record['event'], 'python_spider_request_queued')
        self.assertEqual(record['service_id'], 'service-fixture')
        self.assertEqual(record['request_id'], 'request-fixture')
        self.assertEqual(record['correlation_id'], 'trace-fixture')

    def test_close_releases_module_and_rejects_new_requests(self):
        name = self.engine.module_name
        self.assertIn(name, sys.modules)
        self.runtime.close()
        self.assertNotIn(name, sys.modules)
        self.assertTrue(self.engine.spider.destroyed)
        with self.assertRaisesRegex(media.MediaError, '停止'):
            self.runtime.call('home')

    def test_spider_owned_loopback_playback_proxy_stops_with_source(self):
        entry = Path(self.tmp.name, 'proxy_spider.py')
        entry.write_text('''
import threading
from http.server import BaseHTTPRequestHandler
from socketserver import TCPServer
class Spider:
    def playerContent(self, flag, ident, vipFlags):
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
        server = TCPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        return {'url': 'http://127.0.0.1:%d/video' % server.server_address[1]}
''')
        engine = media.PythonSpider(self.tmp.name, entry.name)
        try:
            result = engine.call('play', {'id': 'episode'})
            port = urllib.parse.urlsplit(result['url']).port
            connection = socket.create_connection(('127.0.0.1', port), timeout=1)
            connection.close()
            self.assertEqual(len(engine.local_proxy_servers), 1)
        finally:
            engine.close()
        with self.assertRaises(OSError):
            socket.create_connection(('127.0.0.1', port), timeout=.2)

    def test_failed_spider_import_does_not_leave_package_modules_loaded(self):
        helper = Path(self.tmp.name, '_fixture_import_helper.py')
        entry = Path(self.tmp.name, 'broken_spider.py')
        helper.write_text('VALUE = 1')
        entry.write_text('import _fixture_import_helper\nraise RuntimeError("fixture init failed")')
        with self.assertRaisesRegex(RuntimeError, 'fixture init failed'):
            media.PythonSpider(self.tmp.name, entry.name)
        self.assertNotIn('_fixture_import_helper', sys.modules)
        self.assertIn(self.engine.module_name, sys.modules)
        self.assertIn(os.path.realpath(self.tmp.name), [os.path.realpath(path) for path in sys.path])  # The running Spider owns this import path, regardless of macOS's /var symlink.

    def test_cache_entry_budget(self):
        for i in range(40):
            self.runtime.call('search', {'keyword': str(i)})
        self.assertEqual(len(self.runtime.cache), 32)
        self.assertLessEqual(self.runtime.cache_bytes, 8 * 1024 * 1024)

    def test_real_http_api_and_head_probe(self):
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        def request(path, method='GET', data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            try:
                client.request(method, path, json.dumps(data).encode() if data is not None else None)
                result = client.getresponse()
                body = result.read()
                return result.status, json.loads(body) if body else None
            finally:
                client.close()
        try:
            with mock.patch.object(self.engine, 'call', wraps=self.engine.call) as call:
                self.assertEqual(request('/api/v1/play', 'HEAD'), (200, None))
                self.assertEqual(call.call_count, 0)
            self.assertTrue(request('/health')[1]['ok'])
            status, reply = request('/api/v1/search', 'POST', {'keyword': '影片', 'page': 2})
            self.assertEqual(status, 200)
            self.assertEqual(reply['data']['items'][0]['name'], '影片')
            self.assertFalse(reply['data']['hasMore'])
            status, reply = request('/api/v1/play', 'POST', {'id': 'one'})
            self.assertEqual(status, 200)
            self.assertTrue(reply['data']['url'].startswith(f'http://127.0.0.1:{server.server_port}/media/'))
            self.assertEqual(reply['data']['originalURL'], 'https://a.test/one')
            self.engine.spider.playerContent = lambda *_: {'parse': 1, 'url': 'https://a.test/direct.m3u8?token=x', 'header': {'Referer': 'https://a.test/'}}
            status, reply = request('/api/v1/play', 'POST', {'id': 'direct'})
            self.assertEqual(status, 200)
            self.assertEqual(reply['data']['parse'], 1)
            self.assertTrue(reply['data']['url'].startswith(f'http://127.0.0.1:{server.server_port}/media/'))
            self.assertEqual(reply['data']['originalURL'], 'https://a.test/direct.m3u8?token=x')
            self.engine.spider.playerContent = lambda *_: {'parse': 1, 'url': 'https://a.test/watch?id=direct', 'header': {'Referer': 'https://a.test/'}}
            status, reply = request('/api/v1/play', 'POST', {'id': 'web'})
            self.assertEqual(status, 200)
            self.assertEqual(reply['data']['url'], 'https://a.test/watch?id=direct')
            self.assertNotIn('originalURL', reply['data'])
            self.assertEqual(request('/missing')[0], 404)
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_node_https_host_fetch_requires_token_and_preserves_upstream_response(self):
        runtime = media.MediaRuntime()
        server = transport.Server(('127.0.0.1', 0), runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        observed = []

        class Response:
            def __init__(self):
                from email.message import Message
                self.headers = Message()
                self.headers.add_header('Content-Type', 'video/mp2t')
                self.headers.add_header('Content-Range', 'bytes 0-6/20')
                self.headers.add_header('X-Fixture', 'upstream')
                self.reason = 'Partial Content'

            def getcode(self): return 206
            def read(self, limit): return b'segment'
            def close(self): pass

        class Opener:
            def open(self, request, timeout):
                observed.append((request.full_url, request.get_method(), request.data,
                                 request.get_header('X-fixture'), timeout))
                return Response()

        token = server.host_fetch_token
        payload = json.dumps({'url': 'https://media.fixture.test/segment.ts?sig=a%2Bb',
                              'method': 'GET', 'headers': {'X-Fixture': 'preserved', 'Host': 'cdn.fixture.test'},
                              'timeoutMs': 2500}).encode()
        try:
            with mock.patch.object(transport.urllib.request, 'build_opener', return_value=Opener()):
                client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                client.request('POST', '/_cctvhost/host-fetch', payload,
                               {'X-CCTVHost-Host-Fetch': token, 'Content-Type': 'application/json'})
                response = client.getresponse(); body = response.read()
                self.assertEqual((response.status, body), (206, b'segment'))
                self.assertEqual(response.getheader('Content-Type'), 'video/mp2t')
                self.assertEqual(response.getheader('Content-Range'), 'bytes 0-6/20')
                client.close()
                client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                client.request('POST', '/_cctvhost/host-fetch', payload, {'Content-Type': 'application/json'})
                self.assertEqual(client.getresponse().status, 403)
                client.close()
                client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                client.request('GET', '/_cctvhost/host-fetch')
                self.assertEqual(client.getresponse().status, 405)
                client.close()
            self.assertEqual(observed, [('https://media.fixture.test/segment.ts?sig=a%2Bb', 'GET', None,
                                         'preserved', 2.5)])
        finally:
            server.shutdown(); server.server_close(); thread.join(2); runtime.close()

    def test_health_listener_is_available_while_spider_initializes(self):
        entered = threading.Event()
        release = threading.Event()
        class Engine:
            def capabilities(self): return {'capabilities': ['home']}
            def call(self, operation, args): return {}
            def close(self): pass
        runtime = media.MediaRuntime()
        def initialize():
            entered.set()
            release.wait(2)
            return Engine()
        runtime.start_initialization(initialize)
        server = transport.Server(('127.0.0.1', 0), runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        def request(path):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=2)
            try:
                client.request('GET' if path == '/health' else 'POST', path,
                               None if path == '/health' else b'{}',
                               {} if path == '/health' else {'Content-Type': 'application/json'})
                response = client.getresponse()
                return response.status, json.loads(response.read())
            finally:
                client.close()
        try:
            self.assertTrue(entered.wait(1))
            status, health = request('/health')
            self.assertEqual(status, 200)
            self.assertTrue(health['ok'])
            self.assertFalse(health['runtime_ready'])
            self.assertEqual(health['runtime_state'], 'starting')
            status, pending = request('/api/v1/capabilities')
            self.assertEqual(status, 503)
            self.assertEqual(pending['error']['code'], 'BUSY')
            self.assertTrue(pending['error']['retryable'])
            release.set()
            for _ in range(30):
                status, ready = request('/api/v1/capabilities')
                if status == 200:
                    break
                threading.Event().wait(.02)
            self.assertEqual(status, 200)
            self.assertEqual(ready['data']['capabilities'], ['home'])
            self.assertTrue(request('/health')[1]['runtime_ready'])
        finally:
            release.set()
            runtime.close()
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_failed_async_spider_initialization_is_reported_not_left_busy(self):
        runtime = media.MediaRuntime()
        def initialize(): raise RuntimeError('fixture init failure')
        runtime.start_initialization(initialize)
        try:
            for _ in range(50):
                if runtime.health_status()['runtime_state'] == 'failed':
                    break
                threading.Event().wait(.02)
            self.assertEqual(runtime.health_status()['runtime_state'], 'failed')
            with self.assertRaises(media.MediaError) as failure:
                runtime.call('capabilities')
            self.assertEqual(failure.exception.code, 'STARTUP_FAILED')
            self.assertFalse(failure.exception.retryable)
        finally:
            runtime.close()

    def test_startup_index_error_keeps_source_location_without_secret_values(self):
        with tempfile.TemporaryDirectory() as root:
            Path(root, 'source.py').write_text("class Spider:\n    def init(self, extend=''):\n        secret='tk_fixture_secret'\n        return [][1]\n")
            runtime = media.MediaRuntime()
            runtime.start_initialization(lambda: media.PythonSpider(root, 'source.py'))
            try:
                for _ in range(100):
                    if runtime.health_status()['runtime_state'] == 'failed':
                        break
                    threading.Event().wait(.01)
                health = runtime.health_status()
                self.assertEqual(health['startup_error'], 'IndexError')
                self.assertEqual(health['startup_failure'], {'stage': 'spider_init', 'entry': 'source.py',
                    'error_type': 'IndexError', 'line': 4, 'function': 'init'})
                self.assertNotIn('tk_fixture_secret', json.dumps(health))
                self.assertNotIn(root, json.dumps(health))
            finally:
                runtime.close()

    def test_async_initialization_preserves_host_service_context(self):
        class Owner:
            def __init__(self):
                self.stopping = threading.Event()
                self.threads = set()
        owner = Owner()
        runtime = media.MediaRuntime()
        observed = []
        class Engine:
            def capabilities(self): return {'capabilities': []}
            def call(self, operation, args): return {}
            def close(self): pass
        previous = getattr(threading.current_thread(), '_host_session', None)
        threading.current_thread()._host_session = owner
        try:
            runtime.start_initialization(lambda: observed.append(
                getattr(threading.current_thread(), '_host_session', None)) or Engine())
            runtime._startup_thread.join(2)
            self.assertFalse(runtime._startup_thread.is_alive())
            self.assertEqual(observed, [owner])
            self.assertEqual(runtime.health_status()['runtime_state'], 'ready')
        finally:
            if previous is None:
                del threading.current_thread()._host_session
            else:
                threading.current_thread()._host_session = previous
            runtime.close()

    def test_engine_created_after_stop_is_closed_without_becoming_ready(self):
        entered = threading.Event()
        release = threading.Event()
        closed = threading.Event()
        class Engine:
            def close(self): closed.set()
        runtime = media.MediaRuntime()
        def initialize():
            entered.set()
            release.wait(2)
            return Engine()
        runtime.start_initialization(initialize)
        self.assertTrue(entered.wait(1))
        runtime.close()
        release.set()
        runtime._startup_thread.join(2)
        self.assertFalse(runtime._startup_thread.is_alive())
        self.assertTrue(closed.is_set())
        self.assertEqual(runtime.health_status()['runtime_state'], 'stopping')

    def test_configuration_refresh_discards_old_inflight_result_and_cache(self):
        entered=threading.Event();release=threading.Event();errors=[]
        class Engine:
            count=0
            def capabilities(self):return {}
            def call(self,operation,args):
                self.count+=1;current=self.count
                if current==1:entered.set();release.wait(3)
                return {'list':[{'vod_id':str(current),'vod_name':'version '+str(current)}]}
            def close(self):pass
        engine=Engine();runtime=media.MediaRuntime(engine)
        def old_request():
            try:runtime.call('home')
            except media.MediaError as error:errors.append(error.code)
        thread=threading.Thread(target=old_request);thread.start();self.assertTrue(entered.wait(1))
        try:
            self.assertTrue(runtime.call('invalidate')['invalidated'])
            self.assertEqual(runtime.call('home')['items'][0]['id'],'2')
            release.set();thread.join(2)
            self.assertEqual(errors,['REFRESHED'])
            self.assertEqual(runtime.call('home')['items'][0]['id'],'2')
            self.assertEqual(engine.count,2)
        finally:release.set();thread.join(2);runtime.close()

    def test_empty_detail_result_is_not_reported_as_a_loaded_movie(self):
        with self.assertRaises(media.MediaError) as failure:
            media.detail({'list': []}, 'missing')
        self.assertEqual(failure.exception.code,'NO_DETAIL')

    def test_protected_artwork_uses_separate_relay_and_configuration_is_reachable(self):
        observed=[]
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self,*args): pass
            def do_GET(self):
                observed.append((self.path,self.headers.get('Cookie')))
                body=b'fixture-image'
                self.send_response(200 if self.headers.get('Cookie')=='web_token=fixture' else 401)
                self.send_header('Content-Type','image/png');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
        upstream=http.server.ThreadingHTTPServer(('127.0.0.1',0),Upstream)
        threading.Thread(target=upstream.serve_forever,daemon=True).start()
        poster=f'http://127.0.0.1:{upstream.server_port}/image.png?ticket=fixture'
        class Engine:
            def capabilities(self):return {'capabilities':['home','configuration']}
            def call(self,operation,args):
                if operation=='configuration':return {'url':f'http://127.0.0.1:{upstream.server_port}/website','configurationPage':True}
                return {'list':[{'vod_id':'id','vod_name':'Movie','vod_pic':poster,'posterHeaders':{'Cookie':'web_token=fixture'}}]}
            def close(self):pass
        runtime=media.MediaRuntime(Engine());server=transport.Server(('127.0.0.1',0),runtime)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        def request(path):
            client=http.client.HTTPConnection('127.0.0.1',server.server_port,timeout=3)
            try:
                client.request('GET',path);response=client.getresponse();return response.status,response.read()
            finally:client.close()
        try:
            status,body=request('/api/v1/home');self.assertEqual(status,200)
            self.assertNotIn(b'web_token',body);self.assertNotIn(b'posterHeaders',body)
            item=json.loads(body)['data']['items'][0];self.assertIn('/artwork/',item['poster'])
            token=server.relay.register('https://fixture.test/active.m3u8',{})
            for index in range(300):server.artwork_relay.register(f'https://fixture.test/{index}.png',{})
            self.assertIn(token,server.relay.targets)
            # Re-register after deliberately overflowing only the artwork budget.
            _,body=request('/api/v1/home');item=json.loads(body)['data']['items'][0]
            self.assertEqual(request(urllib.parse.urlsplit(item['poster']).path),(200,b'fixture-image'))
            self.assertEqual(observed[-1],('/image.png?ticket=fixture','web_token=fixture'))
            _,body=request('/api/v1/configuration');self.assertTrue(json.loads(body)['data']['configurationPage'])
        finally:
            server.shutdown();server.server_close();runtime.close();upstream.shutdown();upstream.server_close()

    def test_catpaw_local_route_is_reachable_for_avplayer_and_head_probes(self):
        class RouteEngine:
            def __init__(self): self.requests = []
            def capabilities(self): return {'capabilities': ['home', 'play', 'proxy']}
            def call(self, operation, args):
                self.requests.append((operation, args))
                if operation == 'route':
                    return {'statusCode': 200, 'headers': {'content-type': 'application/vnd.apple.mpegurl'},
                            'body': '#EXTM3U\n#EXTINF:6,\nsegment.ts\n'}
                return {}
            def close(self): pass
        engine = RouteEngine()
        runtime = media.MediaRuntime(engine)
        server = transport.Server(('127.0.0.1', 0), runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        def request(method, path):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            try:
                client.request(method, path, headers={'Range': 'bytes=0-10', 'User-Agent': 'fixture-agent'})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally: client.close()
        try:
            path = '/spider/demo/3/proxy/index.m3u8?token=fixture'
            status, headers, body = request('GET', path)
            self.assertEqual((status, body), (200, b'#EXTM3U\n#EXTINF:6,\nsegment.ts\n'))
            self.assertEqual(next(value for key, value in headers.items() if key.lower() == 'content-type'), 'application/vnd.apple.mpegurl')
            args = engine.requests[-1][1]
            self.assertEqual((args['method'], args['path'], args['query']['token'], args['headers']['Range']),
                             ('GET', '/spider/demo/3/proxy/index.m3u8', 'fixture', 'bytes=0-10'))
            self.assertEqual(args['host'], f'127.0.0.1:{server.server_port}')
            status, _, body = request('HEAD', path)
            self.assertEqual((status, body), (200, b''))
            self.assertEqual(engine.requests[-1][1]['method'], 'HEAD')
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            thread.join(2)
            runtime.close()

    def test_python_spider_proxy_preserves_http_headers_ranges_and_head(self):
        calls = []
        def local_proxy(args):
            calls.append(args)
            headers = {'Content-Type': 'video/mp2t', 'Content-Range': 'bytes 2-5/10',
                       'Accept-Ranges': 'bytes', 'Content-Length': '999', 'Connection': 'keep-alive',
                       'X-Fixture': 'ok'}
            if args['method'] == 'HEAD':
                headers['Content-Length'] = '4'
            return [206, headers, b'' if args['method'] == 'HEAD' else b'2345']
        self.engine.spider.localProxy = local_proxy
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        def request(method):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            try:
                client.request(method, '/proxy?url=https%3A%2F%2Ffixture.test%2Fsegment.ts',
                               headers={'Range': 'bytes=2-5', 'User-Agent': 'fixture-agent'})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()
        try:
            status, headers, body = request('GET')
            lower = {key.lower(): value for key, value in headers.items()}
            self.assertEqual((status, body, lower['content-type'], lower['content-range']),
                             (206, b'2345', 'video/mp2t', 'bytes 2-5/10'))
            self.assertEqual(lower['content-length'], '4')
            self.assertEqual(lower['x-fixture'], 'ok')
            self.assertEqual(lower['connection'], 'close')
            self.assertEqual(calls[-1]['method'], 'GET')
            self.assertEqual(calls[-1]['headers']['Range'], 'bytes=2-5')
            status, headers, body = request('HEAD')
            self.assertEqual((status, body), (206, b''))
            self.assertEqual({key.lower(): value for key, value in headers.items()}['content-length'], '4')
            self.assertEqual(calls[-1]['method'], 'HEAD')
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_python_spider_receives_its_writable_resource_data_directory(self):
        data_dir = Path(self.tmp.name, 'plugin-data')
        data_dir.mkdir()
        engine = media.PythonSpider(self.tmp.name, '影视.py', data_dir=str(data_dir))
        try:
            self.assertEqual(engine.spider._cctvhost_data_dir, os.path.realpath(data_dir))
        finally:
            engine.close()

    def test_node_proxy_file_response_reads_only_bounded_range_from_source_data_dir(self):
        with tempfile.TemporaryDirectory() as directory:
            data_dir = Path(directory, 'data')
            data_dir.mkdir()
            media_path = data_dir / 'video.mp4'
            media_path.write_bytes(b'0123456789')
            outside_path = Path(directory, 'outside.mp4')
            outside_path.write_bytes(b'not-in-source-data')

            class NodeFileEngine:
                def __init__(self): self.path = str(media_path)
                def capabilities(self): return {'capabilities': ['proxy']}
                def call(self, operation, args):
                    if operation != 'proxy': return {}
                    if args['method'] == 'HEAD':
                        offset, length = 2, 4
                    else:
                        offset, length = 2, 4
                    return [206, {'Content-Type': 'video/mp4', 'Accept-Ranges': 'bytes',
                                  'Content-Range': 'bytes 2-5/10', 'Content-Length': '4'},
                            {'__cctvhostFileResponse': True, 'path': self.path,
                             'offset': offset, 'length': length}]
                def close(self): pass

            runtime = media.MediaRuntime(NodeFileEngine())
            server = transport.Server(('127.0.0.1', 0), runtime)
            server.node_proxy_file_root = str(data_dir)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()

            def request(method):
                client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
                try:
                    client.request(method, '/proxy?url=cenc%3A%2F%2F123', headers={'Range': 'bytes=2-5'})
                    response = client.getresponse()
                    return response.status, {key.lower(): value for key, value in response.getheaders()}, response.read()
                finally:
                    client.close()

            try:
                status, headers, body = request('GET')
                self.assertEqual((status, body), (206, b'2345'))
                self.assertEqual(headers['content-range'], 'bytes 2-5/10')
                self.assertEqual(headers['content-length'], '4')
                status, headers, body = request('HEAD')
                self.assertEqual((status, body), (206, b''))
                self.assertEqual(headers['content-length'], '4')
                runtime.engine.path = str(outside_path)
                status, _, body = request('GET')
                self.assertEqual(status, 502)
                self.assertNotIn(b'not-in-source-data', body)
            finally:
                server.shutdown(); server.server_close(); runtime.close(); thread.join(2)

    def test_player_content_proxy_uses_host_url_and_forwards_range_to_local_proxy(self):
        calls = []
        self.engine.spider.playerContent = lambda *_: {
            'url': 'hongguo://episode-42', 'proxy': 1, 'format': 'mp4',
            'contentType': 'video/mp4',
            'alternates': [{'name': '备用画质', 'url': 'hongguo://episode-42-hd'}],
            'header': {'Referer': 'https://source.test/', 'Cookie': 'upstream-secret'}}

        def local_proxy(args):
            calls.append(args)
            length = 1 if args['method'] == 'HEAD' else 4
            return [206, {'Content-Type': 'video/mp4', 'Accept-Ranges': 'bytes',
                          'Content-Range': 'bytes 2-5/10', 'Content-Length': str(length)},
                    b'' if args['method'] == 'HEAD' else b'2345']

        self.engine.spider.localProxy = local_proxy
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def request(method, path, headers=None, data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps(data).encode() if data is not None else None
                client.request(method, path, body, headers or {})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()

        try:
            status, _, payload = request('POST', '/api/v1/play',
                {'Content-Type': 'application/json'}, {'id': 'episode-42'})
            self.assertEqual(status, 200)
            result = json.loads(payload)['data']
            self.assertTrue(result['url'].startswith(f'http://127.0.0.1:{server.server_port}/proxy/'))
            self.assertEqual(result['originalURL'], 'hongguo://episode-42')
            self.assertTrue(result['proxy'])
            self.assertEqual(result['headers'], {})

            path = urllib.parse.urlsplit(result['url']).path
            status, response_headers, body = request('GET', path,
                {'Range': 'bytes=2-5', 'User-Agent': 'fixture-player'})
            lower = {key.lower(): value for key, value in response_headers.items()}
            self.assertEqual((status, body, lower['content-type'], lower['content-range']),
                             (206, b'2345', 'video/mp4', 'bytes 2-5/10'))
            self.assertEqual(calls[-1]['url'], 'hongguo://episode-42')
            self.assertEqual(calls[-1]['method'], 'GET')
            self.assertEqual(calls[-1]['range'], 'bytes=2-5')
            self.assertEqual(calls[-1]['headers']['Range'], 'bytes=2-5')
            self.assertEqual(calls[-1]['headers']['User-Agent'], 'fixture-player')
            self.assertEqual(calls[-1]['upstreamHeaders']['Cookie'], 'upstream-secret')

            alternate_path = urllib.parse.urlsplit(result['alternates'][0]['url']).path
            status, _, body = request('GET', alternate_path, {'Range': 'bytes=0-3'})
            self.assertEqual((status, body), (206, b'2345'))
            self.assertEqual(calls[-1]['url'], 'hongguo://episode-42-hd')

            status, response_headers, body = request('HEAD', path, {'Range': 'bytes=2-2'})
            self.assertEqual((status, body), (206, b''))
            self.assertEqual({key.lower(): value for key, value in response_headers.items()}['content-length'], '1')
            self.assertEqual(calls[-1]['method'], 'HEAD')
            self.assertEqual(calls[-1]['range'], 'bytes=2-2')
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_long_hls_playlist_keeps_first_segment_key_and_manifest_reachable(self):
        seen = []
        manifest = ('#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
                    '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n' +
                    ''.join('#EXTINF:4,\ns%d.ts\n' % index for index in range(1000)) +
                    '#EXT-X-ENDLIST\n').encode()
        class Upstream(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append((self.path, self.headers.get('Range')))
                body = manifest if self.path == '/index.m3u8' else (b'0123456789abcdef' if self.path == '/key.bin' else b'segment-fixture')
                ranged = self.headers.get('Range') == 'bytes=2-4'
                total = len(body)
                if ranged: body = body[2:5]
                self.send_response(206 if ranged else 200)
                self.send_header('Content-Type', 'application/vnd.apple.mpegurl' if self.path == '/index.m3u8' else 'application/octet-stream')
                if ranged: self.send_header('Content-Range', 'bytes 2-4/%d' % total)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers(); self.wfile.write(body)
            def log_message(self, *_): pass
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        threads = [threading.Thread(target=item.serve_forever, daemon=True) for item in (upstream, server)]
        for thread in threads: thread.start()
        token = server.relay.register('http://127.0.0.1:%d/index.m3u8' % upstream.server_port,
                                      {}, diagnostic_id='long-manifest-fixture', expected_hls=True)
        def get(path, headers=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=6)
            try:
                client.request('GET', path, headers=headers or {})
                response = client.getresponse()
                return response.status, response.read()
            finally: client.close()
        try:
            status, body = get('/media/' + token, {'Range': 'bytes=0-1'})
            self.assertEqual(status, 200)
            self.assertEqual(seen[0], ('/index.m3u8', None))
            lines = body.decode().splitlines()
            segments = [line for line in lines if line.startswith('http')]
            self.assertEqual(len(segments), 1000)
            self.assertEqual(get(urllib.parse.urlsplit(segments[0]).path), (200, b'segment-fixture'))
            self.assertEqual(get(urllib.parse.urlsplit(segments[-1]).path, {'Range': 'bytes=2-4'}), (206, b'gme'))
            key_url = next(line.split('URI="', 1)[1].split('"')[0] for line in lines if line.startswith('#EXT-X-KEY'))
            self.assertEqual(get(urllib.parse.urlsplit(key_url).path), (200, b'0123456789abcdef'))
            self.assertIn(token, server.relay.targets)
            self.assertEqual(len(server.relay.segments), 1001)
            self.assertEqual(get('/media/' + token)[0], 200)
            self.assertEqual(len(server.relay.segments), 1001)
        finally:
            for item in (server, upstream): item.shutdown(); item.server_close()
            for thread in threads: thread.join(2)

    def test_segment_registry_is_bounded_and_rejects_overbudget_manifest_explicitly(self):
        relay = MediaRelay(limit=1, segment_limit=4)
        parent = relay.register('https://fixture.test/index.m3u8', {})
        first = relay.register('https://fixture.test/s.ts', {'X-Quality': 'a'}, segment=True)
        other = relay.register('https://fixture.test/s.ts', {'X-Quality': 'b'}, segment=True)
        self.assertNotEqual(first, other)
        self.assertEqual(relay.register('https://fixture.test/s.ts', {'X-Quality': 'a'}, segment=True), first)
        with self.assertRaisesRegex(Exception, 'manifest_entries_exceeded'):
            relay.rewrite('#EXTM3U\n' + ''.join('s%d.ts\n' % i for i in range(5)),
                          'https://fixture.test/index.m3u8', {}, ('https', 'fixture.test'), 'http://127.0.0.1:1')
        self.assertIn(parent, relay.targets)
        self.assertLessEqual(len(relay.segments), 4)
        self.assertLessEqual(len(relay.segment_index), 4)
        relay.close()
        self.assertFalse(relay.segments)
        self.assertFalse(relay.segment_index)

    def test_extensionless_hls_children_use_playlist_semantics_and_refresh(self):
        relay = MediaRelay()
        refresh = lambda: None
        text = ('#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI="audio.php?id=1"\n'
                '#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100,URI="iframe"\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=1000\n\n#comment\nvariant.php?id=2\n'
                '#EXT-X-KEY:METHOD=AES-128,URI="key.php"\n'
                '#EXT-X-MAP:URI="init.php"\n#EXTINF:4,\nsegment.php\n')
        relay.rewrite(text, 'https://fixture.test/master', {}, ('https', 'fixture.test'),
                      'http://127.0.0.1:18780', refresh=refresh, refresh_interval=30)
        self.assertEqual(len(relay.targets), 3)
        self.assertEqual(len(relay.segments), 3)
        for record in relay.targets.values():
            self.assertTrue(record[0][5])
            self.assertIs(record[3], refresh)
            self.assertIsNotNone(record[6])
        for record in relay.segments.values():
            self.assertFalse(record[0][5])
            self.assertIsNone(record[3])
        relay.close()

    def test_relay_rewrites_master_segments_keys_and_maps_without_open_proxy(self):
        relay = MediaRelay(limit=4)
        text = '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXT-X-MAP:URI="init.mp4"\nsegment.ts\n'
        rewritten = relay.rewrite(text, 'https://a.test/path/index.m3u8', {'Referer': 'https://a.test/'}, 'a.test', 'http://127.0.0.1:18780')
        self.assertNotIn('URI="key.bin"', rewritten)
        self.assertNotIn('\nsegment.ts', rewritten)
        targets = [value[0][0] for value in list(relay.targets.values()) + list(relay.segments.values())]
        self.assertEqual(targets, ['https://a.test/path/key.bin', 'https://a.test/path/init.mp4', 'https://a.test/path/segment.ts'])
        for i in range(8):
            relay.register(f'https://a.test/{i}.ts', {})
        self.assertEqual(len(relay.targets), 4)
        with self.assertRaises(ValueError):
            relay.register('file:///etc/passwd', {})
        relay.close()
        self.assertFalse(relay.targets)

    def test_relay_refresh_updates_expiring_manifest_and_rebases_child_playlist(self):
        relay=MediaRelay(limit=8)
        refreshes=[]
        def refresh():
            refreshes.append(1)
            return {'url':'https://new.test/live/master.m3u8?token=new',
                    'headers':{'Referer':'https://new.test/'},
                    'refreshInterval':30,'refreshAfter':time.time()+30}
        root=relay.register('https://old.test/live/master.m3u8?token=old',{},refresh=refresh,
                            refresh_after=time.time()-1,refresh_interval=30)
        updated=relay._refresh_record(root)
        self.assertEqual(updated[0][0],'https://new.test/live/master.m3u8?token=new')
        self.assertEqual(dict(updated[0][1])['Referer'],'https://new.test/')
        self.assertEqual(len(refreshes),1)
        rewritten=relay.rewrite('#EXTM3U\nvariants/720/index.m3u8\n',
            'https://old.test/live/master.m3u8?token=old',{},('https','old.test'),
            'http://127.0.0.1:18780','refresh-child',refresh=refresh,
            refresh_after=time.time()-1,refresh_interval=30)
        token=rewritten.splitlines()[-1].rsplit('/',1)[-1]
        child=relay._refresh_record(token)
        self.assertEqual(child[0][0],'https://new.test/live/variants/720/index.m3u8?token=new')
        self.assertEqual(len(refreshes),2)
        nested=relay.rewrite('#EXTM3U\navc1/index.m3u8\n',child[0][0],dict(child[0][1]),child[0][2],
            'http://127.0.0.1:18780','nested-child',refresh=refresh,
            refresh_after=time.time()-1,refresh_interval=30,refresh_relative_base=child[6])
        nested_token=nested.splitlines()[-1].rsplit('/',1)[-1]
        grandchild=relay._refresh_record(nested_token)
        self.assertEqual(grandchild[0][0],'https://new.test/live/variants/720/avc1/index.m3u8?token=new')
        self.assertEqual(len(refreshes),3)
        relay.close()

    def test_failed_refresh_is_coalesced_and_uses_bounded_backoff(self):
        relay=MediaRelay(limit=8)
        calls=[]
        def refresh():
            calls.append(1)
            raise OSError('upstream unavailable')
        token=relay.register('https://old.test/live/master.m3u8',{},refresh=refresh,
                             refresh_after=time.time()-1,refresh_interval=5)
        with self.assertRaisesRegex(Exception,'media_refresh_failed'):
            relay._refresh_record(token)
        with self.assertRaisesRegex(Exception,'media_refresh_backoff'):
            relay._refresh_record(token,force=True)
        self.assertEqual(len(calls),1)
        relay.close()

    def test_relay_inherits_signed_query_for_same_origin_children_only(self):
        relay = MediaRelay(limit=8)
        source = 'https://a.test/path/master.m3u8?token=shared%2Bvalue&expires=123'
        text = ('#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="keys/key.bin"\n'
                'segments/one.ts\n/root/two.ts\nhttps://b.test/three.ts\n'
                'https://a.test/absolute.ts\nhttps://a.test/own.ts?part_signature=own-value\n'
                '#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://asset-id"\n')
        rewritten = relay.rewrite(text, source, {}, ('https', 'a.test'),
                                  'http://127.0.0.1:18780', 'play-correlation')
        self.assertIn('URI="skd://asset-id"', rewritten)
        self.assertNotIn('segments/one.ts', rewritten)
        self.assertNotIn('/root/two.ts', rewritten)
        targets = {record[0][0]: record for record in list(relay.targets.values()) + list(relay.segments.values())}
        self.assertIn('https://a.test/path/segments/one.ts?token=shared%2Bvalue&expires=123', targets)
        self.assertIn('https://a.test/root/two.ts?token=shared%2Bvalue&expires=123', targets)
        self.assertIn('https://a.test/path/keys/key.bin?token=shared%2Bvalue&expires=123', targets)
        self.assertIn('https://b.test/three.ts', targets)
        self.assertIn('https://a.test/absolute.ts?token=shared%2Bvalue&expires=123', targets)
        self.assertIn('https://a.test/own.ts?part_signature=own-value', targets)
        self.assertNotIn('token=shared%2Bvalue', targets['https://b.test/three.ts'][0][0])
        self.assertNotIn('token=shared%2Bvalue', targets['https://a.test/own.ts?part_signature=own-value'][0][0])
        self.assertEqual(targets['https://a.test/path/segments/one.ts?token=shared%2Bvalue&expires=123'][2], 'play-correlation')
        fallback = targets['https://a.test/path/segments/one.ts?token=shared%2Bvalue&expires=123'][0][3]
        self.assertEqual(fallback, 'https://a.test/path/segments/one.ts')
        relay.close()

    def test_real_hls_relay_preserves_headers_and_ranges_and_strips_redirect_credentials(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append((self.path, dict(self.headers)))
                if self.path == '/redirect':
                    self.send_response(302);self.send_header('Location', f'http://localhost:{self.server.server_port}/target');self.end_headers();return
                body = b'#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXTINF:6,\nsegment.ts\n' if self.path in ('/index.m3u8', '/variant.php') else b'0123456789'
                if self.path == '/master.m3u8':
                    body = b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nvariant.php\n'
                ranged = self.headers.get('Range') == 'bytes=2-5'
                if ranged: body = body[2:6]
                self.send_response(206 if ranged else 200)
                self.send_header('Content-Type', 'application/vnd.apple.mpegurl' if self.path.endswith('.m3u8') else 'video/mp2t')
                if ranged: self.send_header('Content-Range', 'bytes 2-5/10')
                self.send_header('Content-Length', str(len(body) + (99 if self.path == '/truncated.ts' else 0)));self.end_headers();self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        threads = [threading.Thread(target=item.serve_forever, daemon=True) for item in (upstream, server)]
        for thread in threads: thread.start()
        def get(path, headers=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            try:
                client.request('GET', path, headers=headers or {});response=client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally: client.close()
        try:
            base = f'http://127.0.0.1:{upstream.server_port}'
            headers = {'Referer': 'https://source.test/', 'Cookie': 'fixture-cookie', 'Authorization': 'fixture-auth'}
            token = server.relay.register(base + '/index.m3u8', headers)
            status, _, body = get('/media/' + token)
            self.assertEqual(status, 200)
            segment = body.decode().strip().splitlines()[-1]
            status, response_headers, body = get(urllib.parse.urlsplit(segment).path, {'Range': 'bytes=2-5'})
            self.assertEqual((status, body, response_headers['Content-Range']), (206, b'2345', 'bytes 2-5/10'))
            self.assertEqual(received[-1][1]['Cookie'], 'fixture-cookie')
            self.assertEqual(received[-1][1]['Referer'], 'https://source.test/')
            master = server.relay.register(base + '/master.m3u8', headers)
            status, _, body = get('/media/' + master)
            self.assertEqual(status, 200)
            variant = body.decode().strip().splitlines()[-1]
            status, _, body = get(urllib.parse.urlsplit(variant).path, {'Range': 'bytes=2-5'})
            self.assertEqual(status, 200)
            self.assertTrue(body.startswith(b'#EXTM3U'))
            self.assertNotIn('Range', received[-1][1])
            self.assertNotIn('segment.ts', body.decode())
            truncated = server.relay.register(base + '/truncated.ts', {}, diagnostic_id='truncated-http')
            with mock.patch('builtins.print') as log:
                with self.assertRaises(http.client.IncompleteRead):
                    get('/media/' + truncated)
            failures = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list]
            self.assertTrue(any(r.get('stage') == 'upstream_body_truncated' and
                                r.get('request_id') == 'truncated-http' for r in failures))
            token = server.relay.register(base + '/redirect', headers)
            self.assertEqual(get('/media/' + token)[0], 200)
            self.assertNotIn('Cookie', received[-1][1]);self.assertNotIn('Authorization', received[-1][1])
            self.assertEqual(get('/media/unknown')[0], 404)
            server.relay.close()
            self.assertEqual(get('/media/' + token)[0], 404)
        finally:
            for item in (upstream, server): item.shutdown();item.server_close()
            for thread in threads: thread.join(2)

    def test_expired_relay_response_is_diagnosed_without_holding_registry_lock(self):
        relay = MediaRelay()
        handler = mock.Mock()
        handler.command = 'GET'
        def check_unlocked(*_):
            acquired = relay.lock.acquire(blocking=False)
            self.assertTrue(acquired, 'response writes must not hold the registry lock')
            if acquired: relay.lock.release()
        handler.send_response.side_effect = check_unlocked
        with mock.patch('builtins.print') as log:
            relay.serve(handler, 'private-token-not-registered')
        record = json.loads(log.call_args.args[0].split('] ', 1)[1])
        self.assertEqual(record['stage'], 'media_session_expired')
        self.assertEqual(record['upstream_status'], 0)
        self.assertNotIn('private-token', json.dumps(record))
        handler.send_response.assert_called_once_with(404)
        body = json.loads(handler.wfile.write.call_args.args[0])
        self.assertEqual(body['request_id'], record['request_id'])
        handler.reset_mock()
        handler.command = 'HEAD'
        relay.close()
        with mock.patch('builtins.print') as log:
            relay.serve(handler, 'private-token-not-registered', head=True)
        record = json.loads(log.call_args.args[0].split('] ', 1)[1])
        self.assertEqual(record['stage'], 'media_service_stopping')
        handler.send_response.assert_called_once_with(404)
        handler.wfile.write.assert_not_called()

    def test_relay_rejects_html_for_declared_hls_and_diagnoses_truncated_bodies(self):
        cases = [
            ('html', True, 'text/html', '100', [b'<html>private-cookie-error</html>'], 'manifest_invalid', 502),
            ('manifest', True, 'application/vnd.apple.mpegurl', '1000', [b'#EXTM3U\n'], 'upstream_body_truncated', 502),
            ('segment', False, 'video/mp2t', '1000', [b'partial', b''], 'upstream_body_truncated', 200),
            ('chunked', False, 'video/mp2t', '', [http.client.IncompleteRead(b'private-payload', 99)], 'upstream_body_truncated', 200),
        ]
        for name, hls, mime, length, reads, stage, status in cases:
            with self.subTest(name=name):
                relay = MediaRelay()
                token = relay.register('https://fixture.test/resource.php?token=private', {},
                                       diagnostic_id='body-trace', expected_hls=hls)
                response = mock.Mock(status=200)
                response.headers = {'Content-Type': mime, 'Content-Length': length}
                response.geturl.return_value = 'https://fixture.test/resource.php'
                response.read.side_effect = reads
                handler = mock.Mock(command='GET')
                handler.headers = {}
                with mock.patch('urllib.request.build_opener') as opener, mock.patch('builtins.print') as log:
                    opener.return_value.open.return_value = response
                    relay.serve(handler, token)
                records = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list]
                failures = [r for r in records if r['event'] == 'media_relay_failed']
                self.assertEqual(len(failures), 1)
                self.assertEqual(failures[0]['stage'], stage)
                self.assertEqual(failures[0]['request_id'], 'body-trace')
                self.assertNotIn('private', json.dumps(records))
                handler.send_response.assert_called_once_with(status)
                response.close.assert_called_once()
                self.assertFalse(relay.responses)
                relay.close()

    def test_invalid_play_result_shape_does_not_record_values_or_arbitrary_keys(self):
        raw = {'url': '', 'header': {'Cookie': 'private-cookie'}, 'private-token-key': 'private-value'}
        shape = media.media_result_shape(raw)
        self.assertEqual(shape['validation_reason'], 'missing_or_empty_address')
        self.assertEqual(shape['recognized_fields'], 'url')
        self.assertNotIn('private', json.dumps(shape))
        self.assertEqual(media.media_result_shape({'url': {'src': 'private'}})['address_type'], 'object')
        self.assertEqual(media.media_result_shape({'url': ['private'] * 100})['candidate_count'], 32)
        self.engine.spider.playerContent = lambda *_: raw
        with mock.patch('builtins.print') as log:
            with self.assertRaises(media.MediaError): self.runtime.call('play', {'id': 'episode'})
        records = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list
                   if str(c.args[0]).startswith('[CCTVHostMediaResult] ')]
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]['stage'], 'play_result_validation')
        self.assertNotIn('private', json.dumps(records))

    def test_resource_trace_scope_isolated_between_plays_with_shared_correlation(self):
        relay = MediaRelay()
        a = relay.register('https://fixture.test/segment.ts', {}, diagnostic_id='shared', segment=True, resource_scope='play-a')
        b = relay.register('https://fixture.test/segment.ts', {}, diagnostic_id='shared', segment=True, resource_scope='play-b')
        self.assertNotEqual(a, b)
        self.assertEqual(relay.segments[a][0][7], 'play-a')
        relay.rewrite('#EXTM3U\n#EXTINF:4,\nsegment.ts\n', 'https://fixture.test/index.m3u8', {},
                      ('https', 'fixture.test'), 'http://127.0.0.1:1', 'shared', resource_scope='play-a')
        self.assertEqual(len(relay.segments), 2)
        relay.close()

    def test_relay_streams_first_available_bytes_before_upstream_finishes(self):
        release = threading.Event()
        sent_all = threading.Event()
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                self.send_response(200)
                self.send_header('Content-Type', 'video/mp2t')
                self.send_header('Content-Length', '1088')
                self.end_headers()
                self.wfile.write(b'a' * 64);self.wfile.flush()
                release.wait(4)
                self.wfile.write(b'b' * 1024);sent_all.set()
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        self.assertTrue(server.relay.stream_media)
        self.assertFalse(server.artwork_relay.stream_media)
        threads = [threading.Thread(target=x.serve_forever, daemon=True) for x in (upstream, server)]
        for thread in threads: thread.start()
        client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
        try:
            token = server.relay.register(f'http://127.0.0.1:{upstream.server_port}/segment.ts', {},
                                          diagnostic_id='stream-fixture', segment=True)
            with mock.patch('builtins.print') as log:
                client.request('GET', '/media/' + token)
                response = client.getresponse()
                self.assertEqual(response.read1(64), b'a' * 64)
                self.assertFalse(sent_all.is_set(), 'first bytes must not wait for the rest of the segment')
                release.set()
                self.assertEqual(response.read(), b'b' * 1024)
                deadline = time.monotonic() + 1
                while len(log.call_args_list) < 4 and time.monotonic() < deadline: time.sleep(.01)
                records = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list]
                self.assertEqual([r['event'] for r in records], [
                    'media_relay_first_resource_' + phase for phase in ('requested', 'headers', 'byte', 'completed')])
                self.assertEqual(records[-1]['response_bytes'], 1088)
                self.assertTrue(all(r['request_id'] == 'stream-fixture' for r in records))
        finally:
            release.set();client.close();server.relay.close()
            for item in (upstream, server): item.shutdown();item.server_close()
            for thread in threads: thread.join(2)

    def test_relay_client_disconnect_is_not_upstream_failure(self):
        relay = MediaRelay()
        token = relay.register('https://fixture.test/video.mp4?signature=private', {}, diagnostic_id='disconnect-trace')
        response = mock.Mock(status=200)
        response.headers = {'Content-Type': 'video/mp4'}
        response.geturl.return_value = 'https://fixture.test/video.mp4'
        response.read.side_effect = [b'data', b'']
        handler = mock.Mock()
        handler.headers = {}
        handler.wfile.write.side_effect = BrokenPipeError('closed')
        with mock.patch('urllib.request.build_opener') as opener, mock.patch('builtins.print') as log:
            opener.return_value.open.return_value = response
            relay.serve(handler, token)
        records = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list]
        self.assertEqual([r['event'] for r in records], ['media_relay_client_disconnected'])
        self.assertEqual(records[0]['request_id'], 'disconnect-trace')
        self.assertNotIn('private', json.dumps(records))
        response.close.assert_called_once()
        self.assertFalse(relay.responses)
        response.reset_mock()
        response.read.side_effect = ConnectionResetError('upstream reset')
        handler.wfile.write.side_effect = None
        with mock.patch('urllib.request.build_opener') as opener, mock.patch('builtins.print') as log:
            opener.return_value.open.return_value = response
            relay.serve(handler, token)
        records = [json.loads(c.args[0].split('] ', 1)[1]) for c in log.call_args_list]
        self.assertEqual(records[0]['event'], 'media_relay_failed')
        response.close.assert_called_once()
        relay.close()

    def test_relay_retries_one_transient_handshake_timeout_without_logging_credentials(self):
        relay = MediaRelay()
        token = relay.register('https://fixture.test/video.mp4?signature=private-signature',
                               {'Cookie': 'private-cookie'}, diagnostic_id='retry-trace')
        response = mock.Mock(status=200)
        response.headers = {'Content-Type': 'video/mp4', 'Content-Length': '4'}
        response.geturl.return_value = 'https://fixture.test/video.mp4'
        response.read.side_effect = [b'data', b'']
        handler = mock.Mock(command='GET')
        handler.headers = {}
        first = mock.Mock()
        first.open.side_effect = urllib.error.URLError(socket.timeout('TLS handshake timed out'))
        second = mock.Mock()
        second.open.return_value = response
        with mock.patch('urllib.request.build_opener', side_effect=[first, second]), \
             mock.patch('host_media_relay.time.sleep') as sleep, \
             mock.patch('builtins.print') as log:
            relay.serve(handler, token)
        first_request = first.open.call_args.args[0]
        retry_call = second.open.call_args
        retry_request = retry_call.args[0]
        self.assertEqual(first.open.call_args.kwargs['timeout'], 8)
        self.assertEqual(retry_call.kwargs['timeout'], 2)
        self.assertEqual(retry_request.full_url, first_request.full_url)
        self.assertEqual(retry_request.get_header('Cookie'), 'private-cookie')
        self.assertEqual(handler.send_response.call_args.args, (200,))
        self.assertEqual(handler.wfile.write.call_args.args, (b'data',))
        self.assertEqual(sleep.call_args.args, (.15,))
        records = [json.loads(call.args[0].split('] ', 1)[1]) for call in log.call_args_list]
        self.assertEqual([record['event'] for record in records], ['media_relay_retry'])
        self.assertEqual(records[0]['request_id'], 'retry-trace')
        self.assertEqual(records[0]['stage'], 'upstream_timeout')
        self.assertNotIn('private', json.dumps(records))
        response.close.assert_called_once()
        self.assertFalse(relay.responses)
        relay.close()

    def test_relay_timeout_retry_is_bounded_and_reports_final_failure(self):
        relay = MediaRelay()
        token = relay.register('https://fixture.test/master.m3u8?token=private', {},
                               diagnostic_id='retry-failed-trace')
        opener = mock.Mock()
        opener.open.side_effect = [urllib.error.URLError(socket.timeout('handshake timed out')),
                                   urllib.error.URLError(socket.timeout('handshake timed out'))]
        handler = mock.Mock(command='GET')
        handler.headers = {}
        with mock.patch('urllib.request.build_opener', return_value=opener), \
             mock.patch('host_media_relay.time.sleep'), \
             mock.patch('builtins.print') as log:
            relay.serve(handler, token)
        self.assertEqual(opener.open.call_count, 2)
        self.assertEqual([call.kwargs['timeout'] for call in opener.open.call_args_list], [8, 2])
        self.assertEqual(handler.send_response.call_args.args, (504,))
        records = [json.loads(call.args[0].split('] ', 1)[1]) for call in log.call_args_list]
        self.assertEqual([record['event'] for record in records],
                         ['media_relay_manifest_requested', 'media_relay_retry', 'media_relay_failed'])
        self.assertEqual(records[-1]['stage'], 'upstream_timeout')
        self.assertEqual(records[-1]['request_id'], 'retry-failed-trace')
        self.assertNotIn('private', json.dumps(records))
        relay.close()

    def test_relay_surfaces_upstream_status_and_logs_correlated_redacted_failure(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append(self.path)
                self.send_response(403)
                self.send_header('Content-Length', '0')
                self.end_headers()
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        threads = [threading.Thread(target=item.serve_forever, daemon=True) for item in (upstream, server)]
        for thread in threads: thread.start()
        client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
        try:
            target = f'http://127.0.0.1:{upstream.server_port}/denied.m3u8?signature=do-not-log'
            token = server.relay.register(target, {}, diagnostic_id='playback-trace-7')
            with mock.patch('builtins.print') as log:
                client.request('GET', '/media/' + token)
                response = client.getresponse()
                body = response.read()
                record = ''.join(str(call.args[0]) for call in log.call_args_list)
            self.assertEqual(response.status, 403)
            self.assertEqual(response.getheader('X-CCTVHost-Relay-Stage'), 'upstream_http_error')
            self.assertEqual(response.getheader('X-CCTVHost-Request-ID'), 'playback-trace-7')
            self.assertIn(b'upstream_http_error', body)
            self.assertEqual(received, ['/denied.m3u8?signature=do-not-log'])
            self.assertIn('playback-trace-7', record)
            self.assertNotIn('do-not-log', record)
            for relay_token, expected_status in ((token, '403'), ('unknown', '0')):
                client.request('HEAD', '/media/' + relay_token, headers={'X-CCTVHost-Relay-Status-Only': '1'})
                status_response = client.getresponse()
                self.assertEqual(status_response.status, 204)
                self.assertEqual(status_response.getheader('X-CCTVHost-Relay-Upstream-Status'), expected_status)
                self.assertEqual(status_response.read(), b'')
            self.assertEqual(received, ['/denied.m3u8?signature=do-not-log'])
        finally:
            client.close()
            for item in (upstream, server): item.shutdown();item.server_close()
            for thread in threads: thread.join(2)

    def test_live_playlist_route_preserves_source_query_and_refreshes_host_media_session(self):
        received=[]
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self,*_):pass
            def do_GET(self):
                received.append(self.path)
                if urllib.parse.urlsplit(self.path).path=='/fresh.m3u8':
                    body=b'#EXTM3U\n#EXTINF:6,\nsegment.ts\n'
                    self.send_response(200);self.send_header('Content-Type','application/vnd.apple.mpegurl')
                elif urllib.parse.urlsplit(self.path).path=='/segment.ts':
                    body=b'segment-data';self.send_response(200);self.send_header('Content-Type','video/mp2t')
                else:
                    self.send_error(404);return
                self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
        upstream=http.server.ThreadingHTTPServer(('127.0.0.1',0),Upstream)
        base='http://127.0.0.1:'+str(upstream.server_port)
        class Engine:
            def __init__(self):self.calls=[]
            def capabilities(self):return {'capabilities':['live']}
            def call(self,operation,args):
                self.calls.append((operation,dict(args)))
                if operation=='resolve':
                    return {'url':base+'/old.m3u8?token=old','headers':{},'sessionID':'session-ysp',
                            'expiresAt':time.time()+60,'refreshInterval':5,'refreshAfter':time.time()-1}
                if operation=='refreshMedia':
                    return {'url':base+'/fresh.m3u8?token=fresh','headers':{},
                            'expiresAt':time.time()+60,'refreshInterval':30,'refreshAfter':time.time()+30}
                raise AssertionError(operation)
            def close(self):pass
        engine=Engine();runtime=media.MediaRuntime(engine)
        server=transport.Server(('127.0.0.1',0),runtime)
        threads=[threading.Thread(target=item.serve_forever,daemon=True) for item in (upstream,server)]
        for thread in threads:thread.start()
        client=http.client.HTTPConnection('127.0.0.1',server.server_port,timeout=4)
        try:
            client.request('GET','/live/cctv1.m3u8?source=bk&rate=fhd')
            response=client.getresponse();response.read();self.assertEqual(response.status,302)
            media_path=urllib.parse.urlsplit(response.getheader('Location')).path
            client.request('GET',media_path);response=client.getresponse();playlist=response.read()
            self.assertEqual(response.status,200);self.assertIn(b'/media/',playlist)
            self.assertIn(('resolve',{'ref':'cctv1','id':'cctv1','query':{'source':'bk','rate':'fhd'},
                'selfBase':'http://127.0.0.1:'+str(server.server_port),'userAgent':''}),engine.calls)
            self.assertTrue(any(operation=='refreshMedia' and args['sessionID']=='session-ysp' for operation,args in engine.calls))
            self.assertIn('/fresh.m3u8?token=fresh',received)
            child=next(line for line in playlist.decode().splitlines() if line.startswith('http://127.0.0.1:'))
            client.request('GET',urllib.parse.urlsplit(child).path);response=client.getresponse()
            self.assertEqual((response.status,response.read()),(200,b'segment-data'))
            self.assertIn('/segment.ts?token=fresh',received)
        finally:
            client.close();runtime.close()
            for item in (upstream,server):item.shutdown();item.server_close()
            for thread in threads:thread.join(2)

    def test_live_catalog_becomes_channel_page_m3u_entries(self):
        class Engine:
            def capabilities(self):return {'capabilities':['live']}
            def call(self,operation,args):
                if operation=='catalog':return [{'id':'cctv1','name':'CCTV-1 综合','group':'央视','logo':'https://logo.test/cctv1.png'}]
                raise AssertionError(operation)
            def close(self):pass
        runtime=media.MediaRuntime(Engine());server=transport.Server(('127.0.0.1',0),runtime)
        thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
        client=http.client.HTTPConnection('127.0.0.1',server.server_port,timeout=3)
        try:
            client.request('GET','/all.m3u');response=client.getresponse();playlist=response.read().decode()
            self.assertEqual(response.status,200)
            self.assertIn('#EXTM3U',playlist)
            self.assertIn('group-title="央视",CCTV-1 综合',playlist)
            self.assertIn(f'http://127.0.0.1:{server.server_port}/live/cctv1.m3u8',playlist)
        finally:
            client.close();runtime.close();server.shutdown();server.server_close();thread.join(2)

    def test_relay_falls_back_when_inherited_signature_is_scoped_to_manifest_path(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append(self.path)
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path == '/master.m3u8':
                    body = b'#EXTM3U\n#EXTINF:6,\nsegment.ts\n'
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/vnd.apple.mpegurl')
                elif parsed.path == '/segment.ts' and parsed.query:
                    body = b''
                    self.send_response(403)
                elif parsed.path == '/segment.ts':
                    body = b'segment-data'
                    self.send_response(200)
                    self.send_header('Content-Type', 'video/mp2t')
                else:
                    self.send_error(404)
                    return
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        threads = [threading.Thread(target=item.serve_forever, daemon=True) for item in (upstream, server)]
        for thread in threads: thread.start()
        def get(path):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            try:
                client.request('GET', path)
                response = client.getresponse()
                return response.status, response.read()
            finally:
                client.close()
        try:
            master = f'http://127.0.0.1:{upstream.server_port}/master.m3u8?signature=master-only'
            token = server.relay.register(master, {}, diagnostic_id='manifest-scoped-signature')
            status, playlist = get('/media/' + token)
            self.assertEqual(status, 200)
            child = next(line for line in playlist.decode().splitlines() if line and not line.startswith('#'))
            status, segment = get(urllib.parse.urlsplit(child).path)
            self.assertEqual((status, segment), (200, b'segment-data'))
            self.assertEqual(received[-2:], ['/segment.ts?signature=master-only', '/segment.ts'])
        finally:
            for item in (upstream, server): item.shutdown();item.server_close()
            for thread in threads: thread.join(2)

    def test_python_spider_play_reaches_hls_segment_through_local_relay(self):
        received = []
        segment_data = b'0123456789'
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append((self.path, dict(self.headers)))
                request_path = urllib.parse.urlsplit(self.path)
                if request_path.path == '/index.m3u8':
                    body = b'#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nsegment.ts\n#EXT-X-ENDLIST\n'
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/vnd.apple.mpegurl')
                elif request_path.path == '/segment.ts' and request_path.query == 'access_token=fixture-signature':
                    range_value = self.headers.get('Range')
                    if range_value == 'bytes=2-5':
                        body = segment_data[2:6]
                        self.send_response(206)
                        self.send_header('Content-Range', 'bytes 2-5/10')
                    else:
                        body = segment_data
                        self.send_response(200)
                    self.send_header('Content-Type', 'video/mp2t')
                    self.send_header('Accept-Ranges', 'bytes')
                else:
                    self.send_error(404)
                    return
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        upstream_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        upstream_thread.start()
        self.engine.spider.playerContent = lambda *_: {
            'parse': 0, 'url': f'http://127.0.0.1:{upstream.server_port}/index.m3u8?access_token=fixture-signature',
            'header': {'Referer': f'http://127.0.0.1:{upstream.server_port}/',
                       'User-Agent': 'fixture-player', 'Cookie': 'fixture-cookie'}}
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        service_thread = threading.Thread(target=server.serve_forever, daemon=True)
        service_thread.start()
        def request(method, path, headers=None, data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps(data).encode() if data is not None else None
                client.request(method, path, body, headers or {})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()
        try:
            status, _, response = request('POST', '/api/v1/play', {'Content-Type': 'application/json', 'X-CCTVHost-Correlation-ID': 'play-correlation'}, {'id': 'episode-1'})
            self.assertEqual(status, 200)
            play_result = json.loads(response)['data']
            self.assertEqual(play_result['originalURL'], f'http://127.0.0.1:{upstream.server_port}/index.m3u8?access_token=fixture-signature')
            proxy = play_result['url']
            status, _, playlist = request('GET', urllib.parse.urlsplit(proxy).path)
            self.assertEqual(status, 200)
            lines = playlist.decode().splitlines()
            segment_url = next(line for line in lines if line and not line.startswith('#'))
            self.assertTrue(segment_url.startswith(f'http://127.0.0.1:{server.server_port}/media/'))
            status, response_headers, body = request('GET', urllib.parse.urlsplit(segment_url).path,
                                                     {'Range': 'bytes=2-5'})
            lower = {key.lower(): value for key, value in response_headers.items()}
            self.assertEqual((status, body, lower['content-range']), (206, b'2345', 'bytes 2-5/10'))
            self.assertEqual(received[-1][1]['Range'], 'bytes=2-5')
            self.assertEqual(received[-1][1]['Cookie'], 'fixture-cookie')
            self.assertEqual(received[-1][1]['Referer'], f'http://127.0.0.1:{upstream.server_port}/')
            self.assertEqual(received[-1][1]['User-Agent'], 'fixture-player')
            self.assertEqual(urllib.parse.urlsplit(received[-1][0]).query, 'access_token=fixture-signature')
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            service_thread.join(2)
            upstream.shutdown()
            upstream.server_close()
            upstream_thread.join(2)

    def test_empty_spider_result_direct_episode_url_reaches_hls_segment(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append(self.path)
                if self.path.startswith('/index.m3u8'):
                    body = b'#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST\n'
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/vnd.apple.mpegurl')
                elif urllib.parse.urlsplit(self.path).path == '/segment.ts':
                    body = b'\x47' + b'\x00' * 187
                    self.send_response(200)
                    self.send_header('Content-Type', 'video/mp2t')
                else:
                    self.send_error(404)
                    return
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        upstream_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        upstream_thread.start()
        self.engine.spider.playerContent = lambda *_: None
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        service_thread = threading.Thread(target=server.serve_forever, daemon=True)
        service_thread.start()
        def request(method, path, data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps(data).encode() if data is not None else None
                client.request(method, path, body, {'Content-Type': 'application/json'} if body is not None else {})
                response = client.getresponse()
                return response.status, response.read()
            finally:
                client.close()
        try:
            address = f'http://127.0.0.1:{upstream.server_port}/index.m3u8?token=a%2Fb'
            status, payload = request('POST', '/api/v1/play', {'id': address})
            self.assertEqual(status, 200, payload)
            result = json.loads(payload)['data']
            self.assertEqual(result['originalURL'], address)
            status, manifest = request('GET', urllib.parse.urlsplit(result['url']).path)
            self.assertEqual(status, 200)
            segment_url = next(line for line in manifest.decode().splitlines()
                               if line and not line.startswith('#'))
            status, segment = request('GET', urllib.parse.urlsplit(segment_url).path)
            self.assertEqual((status, segment), (200, b'\x47' + b'\x00' * 187))
            self.assertTrue(any(path.startswith('/index.m3u8?token=a%2Fb') for path in received))
            self.assertTrue(any(urllib.parse.urlsplit(path).path == '/segment.ts'
                                for path in received))
        finally:
            server.shutdown(); server.server_close(); service_thread.join(2)
            upstream.shutdown(); upstream.server_close(); upstream_thread.join(2)

    def test_hls_is_relayed_even_when_source_does_not_require_headers(self):
        source_url = 'https://cdn.example/live.m3u8?token=signature'
        alternate_url = 'https://cdn.example/alternate.m3u8?token=alternate-signature'
        self.engine.spider.playerContent = lambda *_: {
            'parse': 0, 'url': source_url,
            'alternates': [{'name': '备用清晰度', 'url': alternate_url},
                           {'name': '网页线路', 'url': 'https://site.test/watch.html',
                            'parse': 1, 'headers': {'Referer': 'https://site.test/'}}],
        }
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=3)
        try:
            body = json.dumps({'id': 'episode-1'}).encode()
            client.request('POST', '/api/v1/play', body,
                           {'Content-Type': 'application/json', 'Content-Length': str(len(body))})
            response = client.getresponse()
            payload = json.loads(response.read())
            self.assertEqual(response.status, 200)
            self.assertEqual(payload['data']['originalURL'], source_url)
            self.assertTrue(payload['data']['url'].startswith(f'http://127.0.0.1:{server.server_port}/media/'))
            alternate = payload['data']['alternates'][0]
            self.assertEqual(alternate['originalURL'], alternate_url)
            self.assertTrue(alternate['url'].startswith(f'http://127.0.0.1:{server.server_port}/media/'))
            webpage = payload['data']['alternates'][1]
            self.assertEqual(webpage['url'], 'https://site.test/watch.html')
            self.assertTrue(webpage['requiresWebPlayback'])
            self.assertNotIn('originalURL', webpage)
        finally:
            client.close()
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_extensionless_signed_hls_is_mime_sniffed_and_preserves_child_signature(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append(self.path)
                if self.path == '/manifest?access_token=fixture':
                    body = b'#EXTM3U\n#EXTINF:6,\nsegments/one.ts\n#EXT-X-ENDLIST\n'
                    content_type = 'application/vnd.apple.mpegurl'
                elif self.path == '/segments/one.ts?access_token=fixture':
                    body = b'signed-segment'
                    content_type = 'video/mp2t'
                else:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header('Content-Type', content_type)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        upstream_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        upstream_thread.start()
        source_url = f'http://127.0.0.1:{upstream.server_port}/manifest?access_token=fixture'
        self.engine.spider.playerContent = lambda *_: {'parse': 0, 'url': source_url}
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        service_thread = threading.Thread(target=server.serve_forever, daemon=True)
        service_thread.start()
        def request(path):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                client.request('GET', path)
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()
        try:
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps({'id': 'episode-1'}).encode()
                client.request('POST', '/api/v1/play', body, {'Content-Type': 'application/json'})
                response = client.getresponse()
                payload = json.loads(response.read())['data']
            finally:
                client.close()
            self.assertEqual(payload['originalURL'], source_url)
            self.assertIn('/media/', payload['url'])
            status, _, playlist = request(urllib.parse.urlsplit(payload['url']).path)
            self.assertEqual(status, 200)
            segment = next(line for line in playlist.decode().splitlines()
                           if line and not line.startswith('#'))
            status, _, data = request(urllib.parse.urlsplit(segment).path)
            self.assertEqual((status, data), (200, b'signed-segment'))
            self.assertEqual(received, ['/manifest?access_token=fixture',
                                        '/segments/one.ts?access_token=fixture'])
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            service_thread.join(2)
            upstream.shutdown()
            upstream.server_close()
            upstream_thread.join(2)

    @mock.patch.object(MediaRelay, 'register_dash', side_effect=ValueError('dash_fixture_unsupported'))
    def test_dash_manifest_keeps_original_url_for_relative_segment_resolution(self, _register_dash):
        address = 'https://cdn.fixture.test/dash/manifest.mpd?token=fixture'
        alternate = 'https://cdn.fixture.test/dash/alternate.mpd?token=alternate'
        self.engine.spider.playerContent = lambda *_: {
            'url': address, 'format': 'mpd', 'parse': 1, 'jx': 1,
            'header': {'Referer': 'https://source.fixture.test/'},
            'alternates': [{'name': '备用', 'url': alternate, 'format': 'dash'}]}
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
        try:
            body = json.dumps({'id': 'episode-1'}).encode()
            client.request('POST', '/api/v1/play', body,
                           {'Content-Type': 'application/json', 'Content-Length': str(len(body))})
            response = client.getresponse()
            payload = json.loads(response.read())
            self.assertEqual(response.status, 200)
            result = payload['data']
            self.assertEqual(result['url'], address)
            self.assertNotIn('originalURL', result)
            self.assertEqual(result['alternates'][0]['url'], alternate)
            self.assertEqual(result['playbackEngine'], 'cicada')
            self.assertFalse(result['requiresWebPlayback'])
            self.assertEqual(result['headers']['Referer'], 'https://source.fixture.test/')
        finally:
            client.close()
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_declared_hls_on_php_endpoint_is_proxied_and_rewritten_without_headers(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append(self.path)
                if self.path == '/manifest.php?token=fixture':
                    body = b'#EXTM3U\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST\n'
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/html; charset=utf-8')
                elif self.path == '/segment.ts?token=fixture':
                    body = b'fixture-ts-segment'
                    self.send_response(200)
                    self.send_header('Content-Type', 'video/mp2t')
                else:
                    self.send_error(404)
                    return
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        upstream_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        upstream_thread.start()
        source_url = f'http://127.0.0.1:{upstream.server_port}/manifest.php?token=fixture'
        self.engine.spider.playerContent = lambda *_: {
            'parse': 1, 'url': source_url, 'format': 'hls',
            'contentType': 'application/vnd.apple.mpegurl'}
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        service_thread = threading.Thread(target=server.serve_forever, daemon=True)
        service_thread.start()
        def request(method, path, data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps(data).encode() if data is not None else None
                client.request(method, path, body,
                               {'Content-Type': 'application/json'} if body is not None else {})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()
        try:
            status, _, body = request('POST', '/api/v1/play', {'id': 'episode-1'})
            self.assertEqual(status, 200)
            result = json.loads(body)['data']
            self.assertEqual(result['originalURL'], source_url)
            self.assertTrue(result['nativePlayable'])
            self.assertFalse(result['requiresWebPlayback'])
            status, headers, playlist = request('GET', urllib.parse.urlsplit(result['url']).path)
            self.assertEqual(status, 200)
            self.assertIn('mpegurl', next(value for key, value in headers.items()
                                          if key.lower() == 'content-type').lower())
            segment = next(line for line in playlist.decode().splitlines()
                           if line and not line.startswith('#'))
            status, _, body = request('GET', urllib.parse.urlsplit(segment).path)
            self.assertEqual((status, body), (200, b'fixture-ts-segment'))
            self.assertEqual(received, ['/manifest.php?token=fixture',
                                        '/segment.ts?token=fixture'])
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            service_thread.join(2)
            upstream.shutdown()
            upstream.server_close()
            upstream_thread.join(2)

    def test_quality_specific_headers_reach_hls_alternate_and_its_segments(self):
        received = []
        class Upstream(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self):
                received.append((self.path, dict(self.headers)))
                name = urllib.parse.urlsplit(self.path).path
                expected_quality = {'/alternate.m3u8': 'high', '/segment-high.ts': 'high',
                                    '/low.m3u8': 'low', '/segment-low.ts': 'low'}
                if (self.headers.get('X-Shared') != 'source' or
                        self.headers.get('X-Quality') != expected_quality.get(name)):
                    self.send_error(403)
                    return
                if self.path == '/alternate.m3u8':
                    body = b'#EXTM3U\n#EXTINF:6,\nsegment-high.ts\n#EXT-X-ENDLIST\n'
                    content_type = 'application/vnd.apple.mpegurl'
                elif self.path == '/low.m3u8':
                    body = b'#EXTM3U\n#EXTINF:6,\nsegment-low.ts\n#EXT-X-ENDLIST\n'
                    content_type = 'application/vnd.apple.mpegurl'
                elif self.path in ('/segment-high.ts', '/segment-low.ts'):
                    body = b'fixture-segment'
                    content_type = 'video/mp2t'
                else:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header('Content-Type', content_type)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        upstream_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        upstream_thread.start()
        base = f'http://127.0.0.1:{upstream.server_port}'
        self.engine.spider.playerContent = lambda *_: {
            'url': base + '/primary.mp4', 'headers': {'X-Shared': 'source'},
            'alternates': [{'name': '高清', 'url': base + '/alternate.m3u8',
                            'headers': {'X-Quality': 'high'}},
                           {'name': '流畅', 'url': base + '/low.m3u8',
                            'headers': {'X-Quality': 'low'}}]}
        server = transport.Server(('127.0.0.1', 0), self.runtime)
        service_thread = threading.Thread(target=server.serve_forever, daemon=True)
        service_thread.start()
        def request(method, path, data=None):
            client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=4)
            try:
                body = json.dumps(data).encode() if data is not None else None
                client.request(method, path, body,
                               {'Content-Type': 'application/json'} if body is not None else {})
                response = client.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                client.close()
        try:
            status, _, body = request('POST', '/api/v1/play', {'id': 'episode-1'})
            self.assertEqual(status, 200)
            result = json.loads(body)['data']
            self.assertEqual(result['headers'], {'X-Shared': 'source'})
            self.assertEqual([item['headers']['X-Quality'] for item in result['alternates']],
                             ['high', 'low'])
            for alternate in result['alternates']:
                status, _, playlist = request('GET', urllib.parse.urlsplit(alternate['url']).path)
                self.assertEqual(status, 200)
                segment = next(line for line in playlist.decode().splitlines()
                               if line and not line.startswith('#'))
                status, _, segment_body = request('GET', urllib.parse.urlsplit(segment).path)
                self.assertEqual((status, segment_body), (200, b'fixture-segment'))
            self.assertEqual([headers['X-Quality'] for _, headers in received],
                             ['high', 'high', 'low', 'low'])
            self.assertEqual([headers['X-Shared'] for _, headers in received],
                             ['source'] * 4)
        finally:
            server.relay.close()
            server.shutdown()
            server.server_close()
            service_thread.join(2)
            upstream.shutdown()
            upstream.server_close()
            upstream_thread.join(2)


if __name__ == '__main__':
    unittest.main()
