"""Playback races against real, gated HTTP responses; no decoder required."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import http.client
import http.server
from pathlib import Path
import re
import socket
import sys
import threading
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Plugins'))
import host_media_relay as relay
from test_round43_stage2_dash_ui_cache_and_m3u import _build_hev1_init_mp4


class WarmupHandoffTests(unittest.TestCase):
    def setUp(self):
        self.media = relay.MediaRelay(speculative_warmup=True)
        self.payloads = {'key': b'0123456789abcdef', 'init.mp4': _build_hev1_init_mp4(),
                         'first.m4s': b'\x00\x00\x00\x18moofbox!' + b's' * 8192}
        self.counts = Counter()
        self.lock = threading.Lock()
        self.gates = {name: threading.Event() for name in self.payloads}
        self.entered = {name: threading.Event() for name in self.payloads}
        for gate in self.gates.values():
            gate.set()
        self.frontend_entered = threading.Event()
        self.frontend_count = 0
        self.connection_close = False
        owner = self
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'
            def log_message(self, *_):
                pass
            def handle(self):
                try:
                    super().handle()
                except (BrokenPipeError, ConnectionResetError):
                    pass
            def do_HEAD(self):
                self.do_GET()
            def do_GET(self):
                self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                if self.path.startswith('/media/'):
                    with owner.lock:
                        owner.frontend_count += 1
                        if owner.frontend_count >= 3:
                            owner.frontend_entered.set()
                    owner.media.serve(self, self.path.rsplit('/', 1)[1], head=self.command == 'HEAD')
                    return
                name = self.path.lstrip('/')
                data = owner.payloads[name]
                with owner.lock:
                    owner.counts[name] += 1
                owner.entered[name].set()
                full_length = len(data)
                selected = self.headers.get('Range')
                if selected:
                    start, end = selected.removeprefix('bytes=').split('-')
                    start, end = int(start), int(end)
                    data = data[start:end+1]
                self.send_response(206 if selected else 200)
                self.send_header('Content-Length', str(len(data)))
                self.send_header('Content-Type', 'application/octet-stream')
                if owner.connection_close:
                    self.send_header('Connection', 'close')
                    self.close_connection = True
                if selected:
                    self.send_header('Content-Range', f'bytes {start}-{end}/{full_length}')
                self.end_headers()
                if self.command != 'HEAD':
                    if not selected:
                        owner.gates[name].wait(4)
                    try:
                        self.wfile.write(data)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.media.allow_trusted_origin('http', '127.0.0.1', self.server.server_port)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': .01}, daemon=True)
        self.thread.start()
        self.base = f'http://127.0.0.1:{self.server.server_port}'
        self.log = mock.patch.object(relay, 'print', create=True)
        self.log.start()

    def tearDown(self):
        for gate in self.gates.values():
            gate.set()
        executor = self.media._warmup_executor
        self.media.close()
        if executor:
            executor.shutdown(wait=True)
        relay._UPSTREAM_POOL.clear()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)
        self.log.stop()

    def rewrite(self):
        playlist = '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:4,\nfirst.m4s\n'
        rewritten = self.media.rewrite(playlist, self.base + '/playlist.m3u8', {}, ('http', self.server.server_address[0] + ':' + str(self.server.server_port)), self.base)
        return re.findall(r'/media/([0-9a-f]{32}(?:\.[a-z0-9]+)?)', rewritten)

    def fetch(self, token, method='GET', headers=None):
        conn = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        try:
            conn.request(method, '/media/' + token, headers=headers or {})
            response = conn.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            conn.close()

    def test_foreground_joins_pending_key_map_and_media_without_duplicate_gets(self):
        for gate in self.gates.values():
            gate.clear()
        tokens = self.rewrite()
        for event in self.entered.values():
            self.assertTrue(event.wait(1))
        with ThreadPoolExecutor(max_workers=3) as clients:
            futures = [clients.submit(self.fetch, token) for token in tokens]
            self.assertTrue(self.frontend_entered.wait(1))
            # Keep upstream reads pending while foreground requests arrive.
            threading.Event().wait(.2)
            for gate in self.gates.values():
                gate.set()
            responses = [future.result(3) for future in futures]
        self.assertTrue(all(status == 200 for status, _, _ in responses))
        self.assertEqual(responses[0][2], self.payloads['key'])
        self.assertEqual(responses[2][2], self.payloads['first.m4s'])
        self.assertEqual(self.counts, {'key': 1, 'init.mp4': 1, 'first.m4s': 1})

    def test_warmed_init_get_matches_cold_get_codec_normalization(self):
        tokens = self.rewrite()
        self.media._warmup_executor.shutdown(wait=True)
        warmed = self.fetch(tokens[1])
        with self.media.lock:
            self.media.remote_map_cache.clear()
        cold = self.fetch(tokens[1])
        self.assertIn(b'hvc1', cold[2])
        self.assertEqual(warmed[2], cold[2])
        self.assertEqual(int(warmed[1]['Content-Length']), len(warmed[2]))

    def test_cached_key_does_not_override_range_response(self):
        tokens = self.rewrite()
        self.media._warmup_executor.shutdown(wait=True)
        status, headers, data = self.fetch(tokens[0], headers={'Range': 'bytes=4-7'})
        self.assertEqual(status, 206)
        self.assertEqual(data, b'4567')
        self.assertEqual(headers['Content-Range'], 'bytes 4-7/16')

    def test_init_range_is_byte_exact_without_codec_rewrite(self):
        raw = self.payloads['init.mp4']
        token = self.media.register(self.base + '/init.mp4', {}, segment=True, resource_kind='map')
        status, headers, data = self.fetch(token, headers={'Range': f'bytes=0-{len(raw)-1}'})
        self.assertEqual(status, 206)
        self.assertEqual(data, raw)
        self.assertEqual(headers['Content-Range'], f'bytes 0-{len(raw)-1}/{len(raw)}')

    def test_aborting_released_response_does_not_close_reused_connection(self):
        import urllib.request
        with relay._with_trusted_origins(self.media.trusted_origins):
            first = relay._open_with_timeout_retry(urllib.request.Request(self.base + '/key'))
            self.assertEqual(first.read(), self.payloads['key'])
            self.gates['first.m4s'].clear()
            second = relay._open_with_timeout_retry(urllib.request.Request(self.base + '/first.m4s'))
        try:
            self.assertTrue(second._host_media_transport_metrics['connection_reused'])
            relay._abort_response(first)
            self.gates['first.m4s'].set()
            self.assertEqual(second.read(), self.payloads['first.m4s'])
        finally:
            self.gates['first.m4s'].set()
            first.close()
            second.close()

    def _assert_close_interrupts_warmup_body_read(self):
        self.gates['key'].clear()
        token = self.media.register(self.base + '/key', {}, segment=True, resource_kind='key')
        reading = threading.Event()
        finished = threading.Event()
        original_open = relay._open_with_timeout_retry
        def observe_read(*args, **kwargs):
            response = original_open(*args, **kwargs)
            original_read = response.read
            def read(*read_args):
                reading.set()
                return original_read(*read_args)
            response.read = read
            return response
        closer = None
        with mock.patch.object(relay, '_open_with_timeout_retry', side_effect=observe_read), ThreadPoolExecutor(max_workers=1) as executor:
            future = executor.submit(self.media.warmup_manifest_assets, token)
            future.add_done_callback(lambda _: finished.set())
            self.assertTrue(reading.wait(1))
            try:
                closer = threading.Thread(target=self.media.close, daemon=True)
                closer.start()
                closer.join(.5)
                worker_stopped = finished.wait(.5)
                close_stopped = not closer.is_alive()
            finally:
                self.gates['key'].set()
                if closer:
                    closer.join(2)
            self.assertTrue(close_stopped, 'closing must not block behind an upstream body read')
            self.assertTrue(worker_stopped, 'stop must cancel the in-progress speculative read')

    def test_close_interrupts_warmup_body_read(self):
        self._assert_close_interrupts_warmup_body_read()

    def test_close_interrupts_non_keepalive_warmup_body_read(self):
        self.connection_close = True
        self._assert_close_interrupts_warmup_body_read()


if __name__ == '__main__':
    unittest.main()
