#!/usr/bin/env python3
"""Loopback FFmpeg decode lab. Needs ffmpeg, libsrt and impacket (SMB fixture only).
No external URLs, credentials or packet capture. See PROTOCOL-LAB.md for semantics.
"""
import argparse
import contextlib
import ctypes as C
import ctypes.util
import http.client
import http.server
import json
import logging
import os
from pathlib import Path
import re
import runpy
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import types
import urllib.request


PLUGINS = Path(__file__).resolve().parents[1] / "Plugins"
sys.path.insert(0, str(PLUGINS))
HOST = '127.0.0.1'
RATE, CHUNK = 50000, 1316
clock = time.monotonic


def worker(fn):
    thread = threading.Thread(target=fn, daemon=True)
    thread.start()
    return thread


class Feed:
    def __init__(self, pause):
        self.pause = pause
        self.lock = threading.Lock()
        self.sent = 0
        self.connected = self.fault = self.restored = None
        self.done = threading.Event()

    def pace(self, n):
        with self.lock:
            self._pace(n)

    def _pace(self, n):
        if not self.sent:
            self.start = clock()
        if self.sent >= 2 * RATE and not self.fault:
            self.fault = clock()
            self.done.wait(self.pause)
            self.restored = clock()
        due = self.start + self.sent/RATE + (self.pause if self.fault else 0)
        self.done.wait(max(0, due-clock()))
        self.sent += n

    def send(self, data, write):
        for i in range(0, len(data), CHUNK):
            self.pace(min(CHUNK,len(data)-i))
            if self.done.is_set():
                break
            write(data[i:i+CHUNK])


def address(socktype):
    s = socket.socket(type=socktype)
    s.bind((HOST, 0))
    s.settimeout(10)
    return s


def rtsp(server, feed, data):
    # RTSP/1.0 with interleaved RTP/AVP payload 33 (MPEG-TS).
    with server.accept()[0] as conn, conn.makefile('rb') as reader:
        conn.settimeout(8)
        while True:
            request = reader.readline()
            if not request:
                return
            method = request.split()[0]
            headers = http.client.parse_headers(reader)
            extra, body = '', b''
            if method == b'OPTIONS':
                extra = 'Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n'
            if method == b'DESCRIBE':
                extra = 'Content-Type: application/sdp\r\n'
                body = (b'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=lab\r\nc=IN IP4 127.0.0.1\r\n'
                        b't=0 0\r\nm=video 0 RTP/AVP 33\r\na=rtpmap:33 MP2T/90000\r\na=control:track1\r\n')
            if method == b'SETUP' and 'client_port=' in headers['Transport']:
                dest = int(re.search(r'client_port=(\d+)',headers['Transport'])[1])
                extra = f'Transport: RTP/AVP;unicast;client_port={dest}-{dest+1}\r\nSession: 12345\r\n'
            elif method == b'SETUP':
                dest = None
                extra = 'Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\nSession: 12345\r\n'
            if method == b'PLAY':
                extra = 'Session: 12345\r\n'
            conn.sendall((f'RTSP/1.0 200 OK\r\nCSeq: {headers["CSeq"]}\r\n{extra}'
                          f'Content-Length: {len(body)}\r\n\r\n').encode()+body)
            if method == b'PLAY':
                break
        feed.connected = clock()
        def send(block):
            seq = feed.sent//CHUNK
            packet = struct.pack('!BBHII',128,33,seq,int(seq*CHUNK*90000/RATE),4567)+block
            if dest:
                udp.sendto(packet,(HOST,dest))
            else:
                conn.sendall(struct.pack('!BBH',36,0,len(packet))+packet)
        with socket.socket(type=socket.SOCK_DGRAM) as udp, contextlib.suppress(OSError):
            feed.send(data,send)


def srt(stack, feed, data):
    # Official libsrt C API, IPv4 sockaddr_in on Linux.
    lib = C.CDLL(ctypes.util.find_library('srt-gnutls') or ctypes.util.find_library('srt') or 'libsrt.so')
    lib.srt_startup()
    listener = lib.srt_create_socket()
    stack.callback(lib.srt_close,listener)
    addr = C.create_string_buffer(struct.pack('=H',socket.AF_INET)+b'\0\0'+socket.inet_aton(HOST)+bytes(8),16)
    length = C.c_int(16)
    if lib.srt_bind(listener,addr,16) or lib.srt_listen(listener,1) or lib.srt_getsockname(listener,addr,C.byref(length)):
        raise RuntimeError('SRT listener unavailable')
    port = int.from_bytes(addr.raw[2:4],'big')
    def send():
        conn = lib.srt_accept(listener,addr,C.byref(length))
        if conn < 0:
            return
        feed.connected = clock()
        def write(block):
            if lib.srt_sendmsg(conn,block,len(block),-1,0)<0:
                raise OSError('SRT sender stopped')
        try:
            with contextlib.suppress(OSError):
                feed.send(data,write)
        finally:
            lib.srt_close(conn)
    worker(send)
    return f'srt://{HOST}:{port}?mode=caller&latency=120000'


def http_origin(stack, feed, root):
    feed.segment_requests = []
    class Origin(http.server.SimpleHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def __init__(self, *args):
            super().__init__(*args,directory=str(root))
        def log_message(self,*args):
            pass
        def do_GET(self):
            if not feed.connected:
                feed.connected = clock()
            super().do_GET()
        def copyfile(self, source, out):
            if self.path.endswith('.ts'):
                feed.segment_requests.append(self.path)
                with contextlib.suppress(OSError):
                    feed.send(source.read(),out.write)
            else:
                super().copyfile(source,out)
    server = http.server.ThreadingHTTPServer((HOST,0),Origin)
    stack.callback(server.server_close)
    worker(server.serve_forever)
    stack.callback(server.shutdown)
    gateway = runpy.run_path(str(PLUGINS/'media-service.py'))['Server']((HOST,0),types.SimpleNamespace(stopping=feed.done))
    gateway.relay.speculative_warmup = True
    stack.callback(gateway.server_close)
    worker(gateway.serve_forever)
    stack.callback(gateway.shutdown)
    token = gateway.relay.register(f'http://{HOST}:{server.server_port}/live.m3u8',{},expected_hls=True)
    return f'http://{HOST}:{gateway.server_port}/media/{token}'


def smb(stack, feed, root):
    from impacket import smbserver
    from host_smb2 import SMB2Client
    logging.getLogger('impacket').setLevel(logging.CRITICAL)
    fixture = smbserver.SimpleSMBServer(HOST, 0)
    fixture.addShare('MEDIA',str(root),readOnly='yes')
    fixture.setSMB2Support(True)
    port = fixture.getServer().server_address[1]
    worker(fixture.start)
    stack.callback(fixture.stop)
    stack.callback(fixture.getServer().shutdown)
    server = runpy.run_path(str(PLUGINS/'media-service.py'))['Server']
    gateway = server((HOST,0),types.SimpleNamespace(stopping=feed.done))
    stack.callback(gateway.server_close)
    worker(gateway.serve_forever)
    stack.callback(gateway.shutdown)
    feed.opens = 0
    class Reader(SMB2Client):
        def read_at(self, handle, offset, length):
            if feed.sent >= 2*RATE and not feed.fault and feed.pause:
                self.close()  # Lose the original SMB session during playback.
                feed.pace(0)
                raise ConnectionResetError('injected')
            n = min(CHUNK,length)
            feed.pace(n)
            return super().read_at(handle,offset,n)
    def connect(cls=Reader):
        client = cls(HOST,port,3)
        client.connect()
        client.negotiate()
        client.session_setup()
        client.tree_connect('MEDIA')
        feed.opens += 1
        if cls is Reader and not feed.connected:
            feed.connected = clock()
        return client
    url = gateway.register_smb_file(lambda:connect(SMB2Client),'video.ts')
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    data = (root/'video.ts').read_bytes()
    with opener.open(urllib.request.Request(url,method='HEAD'),timeout=5) as response:
        if int(response.headers['Content-Length']) != len(data):
            raise RuntimeError('SMB size mismatch')
    for a,b in [(0,31),(90000,90222),(1024,1279)]:
        request = urllib.request.Request(url,headers={'Range':f'bytes={a}-{b}'})
        with opener.open(request,timeout=5) as response:
            if response.status != 206 or response.read()!=data[a:b+1]:
                raise RuntimeError('SMB seek mismatch')
    if feed.opens!=1:
        raise RuntimeError('SMB range connection not reused')
    feed.opens=0
    return gateway.register_smb_file(connect,'video.ts')


def wait_udp_receiver(proc, port):
    # Check ownership too, so a port race cannot silently send to another app.
    fd = Path(f'/proc/{proc.pid}/fd')
    deadline = clock()+4
    while clock()<deadline and proc.poll() is None:
        sockets = set()
        for entry in fd.iterdir():
            with contextlib.suppress(FileNotFoundError):
                sockets.add(os.readlink(entry))
        for line in Path('/proc/net/udp').read_text().splitlines()[1:]:
            fields = line.split()
            if int(fields[1].split(':')[1],16)==port and f'socket:[{fields[9]}]' in sockets:
                return clock()
        time.sleep(.005)
    raise RuntimeError('UDP receiver did not bind')


def queue_stats(frames, reserve=0):
    start = end = frames[0]+reserve
    intervals = []
    for t in frames:
        if t-end > .25:
            intervals.append(t-end)
        end = max(end,t)+.04
    return len(intervals),round(sum(intervals)/(end-start),4)


def run(kind, root, pause, parallel=False, deep=False):
    feed = Feed(pause)
    data = (root/'video.ts').read_bytes()
    with contextlib.ExitStack() as stack:
        args = []
        if kind in ('rtsp','rtsp-udp'):
            sock = stack.enter_context(address(socket.SOCK_STREAM))
            sock.listen()
            worker(lambda:rtsp(sock,feed,data))
            url = f'rtsp://{HOST}:{sock.getsockname()[1]}/video'
            args = ['-rtsp_transport','tcp' if kind=='rtsp' else 'udp']
        elif kind == 'srt':
            url = srt(stack,feed,data)
        elif kind == 'udp':
            with address(socket.SOCK_DGRAM) as temp:
                dest = temp.getsockname()
            sock = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
            url = f'udp://{HOST}:{dest[1]}?timeout=4000000&overrun_nonfatal=1'
            if deep:
                args = ['-probesize','32768','-analyzeduration','150000']
            def send_udp():
                feed.send(data,lambda b:sock.sendto(b,dest))
        elif kind == 'smb':
            args = ['-seekable','0','-f','mpegts']
            if os.getenv('CCTVHOST_CONTROL_TOKEN'):
                raise RuntimeError('use an isolated test environment without a control token')
            url = smb(stack,feed,root)
        else:
            args = ['-http_multiple',str(int(parallel)),'-http_persistent','1','-f','hls','-allowed_extensions','ALL']
            url = http_origin(stack,feed,root)
        frames, packet = [], None
        start = clock()
        with subprocess.Popen(['ffmpeg','-nostdin','-hide_banner','-nostats','-loglevel','info','-debug_ts',
                               '-threads','1','-filter_threads','1','-probesize','8192','-analyzeduration','100000',
                               *args,'-i',url,'-an','-vf','showinfo','-frames:v','88','-f','null','-'],
                              stderr=subprocess.PIPE,stdout=subprocess.DEVNULL) as proc:
            watchdog = threading.Timer(14,proc.kill)
            watchdog.start()
            try:
                if kind=='udp':
                    bound = wait_udp_receiver(proc,dest[1])
                    worker(send_udp)
                for line in proc.stderr:
                    if b'demuxer ->' in line and b'type:video' in line and packet is None:
                        packet = clock()
                    if b'Parsed_showinfo' in line and re.search(rb'\bn:\s*\d+\s+pts:',line):
                        frames.append(clock())
                status = proc.wait()
            finally:
                watchdog.cancel()
                feed.done.set()
        if status or not packet or len(frames)<80 or not feed.restored or not frames[0]<feed.fault<feed.restored<frames[-1]:
            raise RuntimeError(f'{kind}: playback incomplete, exit={status}, frames={len(frames)}')
        # A burst of decoded HLS frames feeds a 25 fps presentation queue.
        # Count only actual underruns after consuming the queue.
        count,ratio = queue_stats(frames)
        resumed = next(t for t in frames if t>=feed.restored)
        def elapsed(t):
            return round(1000*(t-start),2) if t else None
        result = dict(protocol=kind,connection_ms=elapsed(feed.connected),first_packet_ms=elapsed(packet),
                      first_frame_ms=elapsed(frames[0]),frames=len(frames),stall_count=count,
                      stall_ratio=ratio,
                      fault_ms=round(pause*1000),recovery_ms=round((resumed-feed.restored)*1000,2) if pause else None)
        if kind=='udp':
            result['udp_probe_bytes']=32768 if deep else 8192
            result['bind_ms']=elapsed(bound)
            result['bind_to_frame_ms']=round((frames[0]-bound)*1000,2)
        if kind=='hls':
            result['parallel_hls']=parallel
            result['modeled_500ms_stall_ratio']=queue_stats(frames,.5)[1]
            result['first_segment_gets']=feed.segment_requests.count('/live0.ts')
            if result['first_segment_gets']!=1:
                raise RuntimeError('HLS first segment not reused')
        if kind=='smb':
            result['smb_connections']=feed.opens
            result['verified_ranges']=3
            if pause and feed.opens<2:
                raise RuntimeError('missing SMB reconnect')
        return result


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('protocols',nargs='*',default=['hls','udp','rtsp','rtsp-udp','srt','smb'])
    parser.add_argument('--pause',type=float,default=.8)
    parser.add_argument('--parallel-hls',action='store_true')
    parser.add_argument('--deep-udp',action='store_true')
    opts=parser.parse_args()
    if not 0<=opts.pause<=3:
        parser.error('pause must be 0–3 seconds')
    with tempfile.TemporaryDirectory() as path:
        root = Path(path)
        def ff(*cmd):
            subprocess.run(['ffmpeg','-nostdin','-loglevel','error',*cmd],cwd=root,check=True)
        ff('-f','lavfi','-i','testsrc2=size=128x96:rate=25','-t','6','-c:v','mpeg2video',
           '-g','12','-bf','0','-b:v','240k','-muxrate','400k','-f','mpegts','video.ts')
        ff('-i','video.ts','-c','copy','-hls_time','0.5','-hls_list_size','0','live.m3u8')
        errors=0
        for kind in opts.protocols:
            try:
                if kind not in ('hls','udp','rtsp','rtsp-udp','srt','smb'):
                    raise ValueError('unknown protocol')
                with contextlib.redirect_stdout(sys.stderr):
                    row = run(kind,root,opts.pause,opts.parallel_hls,opts.deep_udp)
                print(json.dumps(row),flush=True)
            except Exception as e:
                print(kind,type(e).__name__,str(e) if isinstance(e,RuntimeError) else '',file=sys.stderr)
                errors+=1
        return int(errors>0)


if __name__=='__main__':
    sys.exit(main())
