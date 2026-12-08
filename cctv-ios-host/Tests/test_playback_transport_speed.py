"""Real loopback HTTP regression checks for playback connection reuse/startup."""
import http.client
import http.server
from pathlib import Path
import sys
import threading
import unittest
import urllib.request
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Plugins'))
import host_media_relay as relay


class TunnelHTTPConnection(http.client.HTTPConnection):
    default_port = 443


class PlaybackTunnelReuseTests(unittest.TestCase):
    def setUp(self):
        owner = self
        self.tunnels = []

        class Proxy(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'
            def log_message(self, *_):
                pass
            def do_CONNECT(self):
                self.destination = self.path
                owner.tunnels.append((self.path, self.headers.get('Proxy-Authorization')))
                self.send_response(200)
                self.end_headers()
            def do_GET(self):
                data = (self.destination + self.path).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Proxy)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': .01}, daemon=True)
        self.thread.start()
        self.pool = relay.UpstreamConnectionPool()
        self.patch = mock.patch.object(relay, '_UPSTREAM_POOL', self.pool)
        self.patch.start()
        self.handler = relay.KeepAliveHTTPSHandler()

    def tearDown(self):
        self.pool.clear()
        self.patch.stop()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)

    def fetch(self, target='cdn-a.example', auth='Basic fixture-a'):
        req = urllib.request.Request('https://' + target + '/segment.ts', headers={'Proxy-Authorization': auth})
        req.set_proxy('127.0.0.1:' + str(self.server.server_port), 'http')
        req.timeout = 2
        # Exercise real CONNECT and http.client. TLS is outside this fixture;
        # certificate checking is never disabled in production or tests.
        with self.handler.do_open(TunnelHTTPConnection, req) as response:
            data = response.read()
            return data, getattr(response, '_host_media_transport_metrics', {})

    def test_same_tunnel_is_reused_without_reconfiguring_established_socket(self):
        self.assertEqual(self.fetch()[0], b'cdn-a.example:443/segment.ts')
        self.assertEqual(self.fetch()[0], b'cdn-a.example:443/segment.ts')
        self.assertEqual(len(self.tunnels), 1)

    def test_different_tunnel_targets_and_credentials_are_isolated(self):
        for host, auth in [('cdn-a.example', 'Basic fixture-a'),
                           ('cdn-b.example', 'Basic fixture-a'),
                           ('cdn-b.example', 'Basic fixture-b')]:
            self.assertEqual(self.fetch(host, auth)[0], (host + ':443/segment.ts').encode())
        self.assertEqual(len(self.tunnels), 3)

    def test_connection_metrics_distinguish_new_and_reused_links(self):
        _, cold = self.fetch()
        _, warm = self.fetch()
        self.assertFalse(cold['connection_reused'])
        self.assertTrue(warm['connection_reused'])
        self.assertGreaterEqual(cold['upstream_connect_ms'], 0)
        self.assertGreaterEqual(cold['upstream_headers_ms'], cold['upstream_connect_ms'])
        self.assertEqual(warm['upstream_connect_ms'], 0)
        self.assertNotIn('fixture-a', repr(cold))


class PlaybackWarmupSchedulingTests(unittest.TestCase):
    def test_slow_key_does_not_block_init_and_first_media_and_reload_is_deduplicated(self):
        media = relay.MediaRelay(speculative_warmup=True)
        entered = {name: threading.Event() for name in ('key', 'map', 'media')}
        release = threading.Event()
        calls = []
        def warmup(key=None, init=None, segment=None):
            kind = 'key' if key else ('map' if init else 'media')
            calls.append(kind)
            entered[kind].set()
            release.wait(3)
        playlist = '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:4,\nfirst.ts\n'
        try:
            with mock.patch.object(media, 'warmup_manifest_assets', side_effect=warmup):
                media.rewrite(playlist, 'http://cdn.example/playlist.m3u8', {}, ('http', 'cdn.example'), 'http://127.0.0.1:12345')
                self.assertTrue(entered['key'].wait(1))
                self.assertTrue(entered['map'].wait(1), 'init must start while key is still waiting')
                self.assertTrue(entered['media'].wait(1), 'first segment must start while key is still waiting')
                media.rewrite(playlist, 'http://cdn.example/playlist.m3u8', {}, ('http', 'cdn.example'), 'http://127.0.0.1:12345')
                self.assertCountEqual(calls, ['key', 'map', 'media'])
        finally:
            release.set()
            executor = media._warmup_executor
            media.close()
            if executor:
                executor.shutdown(wait=True)


if __name__ == '__main__':
    unittest.main()
