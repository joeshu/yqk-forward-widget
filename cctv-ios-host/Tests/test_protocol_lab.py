import socket
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Plugins'))
import host_media_relay as relay


class ProtocolLabTests(unittest.TestCase):
    def test_idle_peer(self):
        a, b = socket.socketpair()
        with a, b:
            conn = SimpleNamespace(sock=a)
            self.assertFalse(relay.UpstreamConnectionPool._peer_closed(conn))
            b.close()
            self.assertTrue(relay.UpstreamConnectionPool._peer_closed(conn))

    def selection(self, marker='', end=''):
        media = relay.MediaRelay(stream_media=True, speculative_warmup=True)
        self.addCleanup(media.close)
        body = ('#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:42\n'
                '#EXT-X-KEY:METHOD=AES-128,URI="a.key"\n#EXTINF:4,\na.ts\n'
                '#EXT-X-KEY:METHOD=AES-128,URI="b.key"\n' + marker +
                '#EXTINF:4,\nb.ts\n#EXTINF:4,\nc.ts\n#EXTINF:4,\nd.ts\n' + end)
        with patch.object(media, '_schedule_manifest_warmup') as schedule:
            media.rewrite(body, 'http://cdn.example/list.m3u8', {},
                          ('http','cdn.example'), 'http://127.0.0.1:12345')
        return [(media.segments.get(t) or media.targets[t])[0][0].split('/')[-1]
                if t else None for t in schedule.call_args.args[1:]]

    def test_rotating_live_window(self):
        self.assertEqual(self.selection(), ['b.key',None,'b.ts'])
        self.assertEqual(self.selection('#EXT-X-KEY:METHOD=NONE\n'), [None,None,'b.ts'])
        self.assertEqual(self.selection(end='#EXT-X-ENDLIST'), ['a.key',None,'a.ts'])

    def test_no_unbounded_range_or_gap(self):
        for tag in ('#EXT-X-BYTERANGE:72@128\n','#EXT-X-GAP\n'):
            self.assertIsNone(self.selection(tag)[2])

    def test_queue_preserves_raw_underrun(self):
        import runpy
        stats = runpy.run_path(str(Path(__file__).resolve().parents[1] /
                                   'Scripts/benchmark_protocol_playback.py'))['queue_stats']
        frames = [0, .04, .5, .54]
        self.assertEqual(stats(frames)[0], 1)
        self.assertEqual(stats(frames, .5), (0, 0))
        self.assertEqual(stats([0, .04, .9], .5)[0], 1)
