"""Offline playback contract for the 猫猫影视 PythonSpider adapter.

All HTTP traffic stays on loopback; no content site is contacted. The fixture
encrypts a parse response with the public key corresponding to the private key
embedded in the adapter, proving the RSA-1024 playback path through the real
CCTVHost PythonSpider engine.
"""
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Plugins'))
import host_media_runtime as media  # noqa: E402

EXAMPLE = ROOT / 'Examples' / 'maomao-python'
SPEC = importlib.util.spec_from_file_location('_maomao_fixture_spider', str(EXAMPLE / 'spider.py'))
spider_mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(spider_mod)

MEDIA_URL = 'https://cdn.example.test/video/bba.mp4'
TOKEN = 'ETH-' + 'ab' * 64
DETAIL = {
    'code': 1, 'msg': '视频详情',
    'data': {'vod_info': {
        'vod_id': 8391, 'vod_name': '庆余年 fixture', 'vod_pic': 'https://img.example.test/p.webp',
        'vod_content': '测试简介', 'vod_remarks': '已完结',
        'vod_url_with_player': [
            {'code': 'BBA', 'parse_api': '', 'url': '', 'headers': 'User-Agent: dart'},
            {'code': 'qq', 'parse_api': '', 'url': '第1集$https://v.qq.com/x/cover/x.html', 'headers': ''},
        ],
    }},
}
SEARCH = {'code': 1, 'data': [
    {'vod_id': 8391, 'vod_name': '庆余年 fixture', 'vod_pic': 'https://img.example.test/p.webp', 'vod_remarks': '已完结'},
]}
NAV = {'code': 1, 'data': [{'type_id': 2, 'type_name': '剧集', 'type_extend': {'class': '古装'}}]}
REC = {'code': 1, 'data': {'videos': [{'vlist': [{'vod_id': 8391, 'vod_name': '庆余年 fixture',
                                                'vod_pic': 'https://img.example.test/p.webp'}]}]}}


def rsa_public():
    n, e, _d, ksize = spider_mod.load_rsa()
    return n, e, ksize


def rsa_encrypt_pkcs1(msg, n, e, ksize):
    out = bytearray()
    chunk = ksize - 11
    for i in range(0, len(msg), chunk):
        part = msg[i:i + chunk]
        ps = bytearray()
        while len(ps) < ksize - len(part) - 3:
            b = os.urandom(1)[0]
            if b:
                ps.append(b)
        em = b'\x00\x02' + bytes(ps) + b'\x00' + part
        out += pow(int.from_bytes(em, 'big'), e, n).to_bytes(ksize, 'big')
    return bytes(out)


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        body = base64.urlsafe_b64decode(raw.decode().rstrip('=') + '=' * (-len(raw.decode().rstrip('=')) % 4))
        plain = spider_mod.cbc_decrypt(body[16:], body[:16])
        req = json.JSONDecoder().raw_decode(plain.decode('utf-8', 'replace'))[0]
        method = req.get('method')
        payload = {'nav': NAV, 'index_recommend': REC, 'search': SEARCH, 'video_detail': DETAIL}.get(method, {})
        if method == 'video_detail':
            payload = json.loads(json.dumps(DETAIL))
            payload['data']['vod_info']['vod_url_with_player'][0] = {
                'code': 'BBA',
                'parse_api': 'http://127.0.0.1:%d/x/bt2.php?url=' % self.server.server_port,
                'url': '第01集$%s#第02集$%s' % (TOKEN, TOKEN),
                'headers': 'User-Agent: dart',
            }
        data = json.dumps(payload, ensure_ascii=False).encode('utf-8')
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        assert self.path.startswith('/x/bt2.php?url=' + TOKEN), self.path
        n, e, ksize = rsa_public()
        msg = json.dumps({'code': 200, 'url': MEDIA_URL, 'msg': 'ok'}).encode()
        blob = base64.b64encode(rsa_encrypt_pkcs1(msg, n, e, ksize))
        self.send_response(200)
        self.send_header('Content-Length', str(len(blob)))
        self.end_headers()
        self.wfile.write(blob)


class MaomaoPlaybackTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.httpd = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()
        cls.api = 'http://127.0.0.1:%d' % cls.httpd.server_port

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def engine(self):
        manifest = json.loads((EXAMPLE / 'cctvhost.json').read_text(encoding='utf-8'))
        engine = media.PythonSpider(str(EXAMPLE), manifest['entry'],
                                    options={'apiHost': self.api})
        return engine

    def test_home_search_detail_play(self):
        engine = self.engine()
        try:
            with media._allow_trusted_request_origin(self.api):
                self.assertTrue(engine._is_tvbox_spider)
                home = engine.call('home', {})
                self.assertEqual(home['class'][0]['type_name'], '剧集')
                self.assertEqual(home['list'][0]['vod_id'], 8391)

                found = engine.call('search', {'keyword': '庆余年', 'page': 1})
                self.assertEqual(found['list'][0]['vod_id'], 8391)

                detail = engine.call('detail', {'id': '8391'})
                item = detail['list'][0]
                self.assertIn('BBA', item['vod_play_from'])
                self.assertIn('8391.2', item['vod_play_url'])

                played = engine.call('play', {'lineId': 'BBA', 'id': '8391.2'})
                self.assertEqual(played['parse'], 0)
                self.assertEqual(played['url'], MEDIA_URL)
                self.assertIn(played['format'], ('mp4', 'm3u8'))
        finally:
            engine.close()


if __name__ == '__main__':
    unittest.main()
