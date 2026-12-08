#!/usr/bin/env python3
"""Compare serial/parallel HLS bootstrap using a delayed loopback HTTP origin.

This measures preparation of key/init/media, not iOS decode or first frame.
Optional --probe-url samples a real URL with normal TLS verification and prints
only its hostname and timing (never its signed path, query or response bytes).
"""
import argparse
import http.server
import json
from pathlib import Path
import socket
import statistics
import sys
import threading
import time
import urllib.parse
import urllib.request
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Plugins'))
import host_media_relay as relay


def measure_bootstrap(delay, parallel):
    payloads = {'/key': b'0123456789abcdef',
                '/init.mp4': b'\x00\x00\x00\x18ftypmp42' + b'm' * 64,
                '/first.m4s': b'\x00\x00\x00\x18moofbox!' + b's' * 8192}
    requests = []
    class Origin(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *_):
            pass
        def handle(self):
            try:
                super().handle()
            except (ConnectionResetError, BrokenPipeError):
                pass  # The bounded prefetch intentionally closes unread media.
        def do_GET(self):
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            requests.append(self.path)
            time.sleep(delay)
            data = payloads[self.path]
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Origin)
    thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .01}, daemon=True)
    thread.start()
    media = relay.MediaRelay(speculative_warmup=True)
    playlist = '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:4,\nfirst.m4s\n'
    def serial(executor, key, init, segment):
        executor.submit(media.warmup_manifest_assets, key, init, segment)
    try:
        patch = (mock.patch.object(media, '_schedule_manifest_warmup', side_effect=serial)
                 if not parallel else mock.patch.object(media, '_schedule_manifest_warmup', wraps=media._schedule_manifest_warmup))
        with patch:
            started = time.perf_counter()
            media.rewrite(playlist, f'http://127.0.0.1:{server.server_port}/playlist.m3u8', {},
                          ('http', f'127.0.0.1:{server.server_port}'), 'http://127.0.0.1:12345')
            deadline = started + 5
            while time.perf_counter() < deadline:
                with media.lock:
                    ready = bool(media.remote_key_cache and media.remote_map_cache and media.prefetched_segment_streams)
                if ready:
                    return {'elapsed_ms': round((time.perf_counter() - started) * 1000, 2),
                            'upstream_gets': len(requests)}
                time.sleep(.002)
            raise RuntimeError('bootstrap fixture did not complete')
    finally:
        executor = media._warmup_executor
        media.close()
        if executor:
            executor.shutdown(wait=True)
        relay._UPSTREAM_POOL.clear()
        server.shutdown()
        server.server_close()
        thread.join(2)


def probe(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password:
        raise ValueError('probe requires an HTTP(S) URL without embedded credentials')
    runs = []
    for _ in range(3):
        started = time.perf_counter()
        with relay._open_with_timeout_retry(urllib.request.Request(url, headers={'Accept-Encoding': 'identity'})) as response:
            reader = response.read1 if callable(getattr(type(response), 'read1', None)) else response.read
            sample = reader(4096)
            runs.append({**getattr(response, '_host_media_transport_metrics', {}),
                         'http_status': response.status, 'sample_bytes': len(sample),
                         'sample_ready_ms': round((time.perf_counter() - started) * 1000, 2)})
    return {'host': parsed.hostname, 'scope': 'bounded HTTP sample; not playback/decoder throughput', 'runs': runs}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--delay-ms', type=int, default=120, choices=range(20, 501))
    parser.add_argument('--repeats', type=int, default=3, choices=range(1, 6))
    parser.add_argument('--probe-url')
    args = parser.parse_args()
    result = {'scope': 'synthetic HTTP loopback bootstrap; not iPhone first-frame or production CDN speed',
              'per_resource_delay_ms': args.delay_ms, 'results': {}}
    for mode, parallel in [('serial', False), ('parallel', True)]:
        runs = [measure_bootstrap(args.delay_ms / 1000, parallel) for _ in range(args.repeats)]
        result['results'][mode] = {'median_ms': round(statistics.median(r['elapsed_ms'] for r in runs), 2), 'runs': runs}
    if args.probe_url:
        result['probe'] = probe(args.probe_url)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
