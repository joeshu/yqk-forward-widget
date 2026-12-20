"""Pure-Python minimal SMB2/3 client for LAN directory browsing (zero C dependencies).

Implements NetBIOS framing + SMB2 Negotiate / Session Setup (Anonymous/Guest) /
Tree Connect / Create / Query Directory (FileIdBothDirectoryInformation) / Close
over TCP 445 so iOS embedded Python 3.13 can browse LAN NAS shares natively.
"""
import socket
import struct

SMB2_MAGIC = b'\xfeSMB'
SMB2_HEADER_LEN = 64

CMD_NEGOTIATE = 0x0000
CMD_SESSION_SETUP = 0x0001
CMD_TREE_CONNECT = 0x0003
CMD_CREATE = 0x0005
CMD_READ = 0x0008
CMD_CLOSE = 0x0006
CMD_QUERY_DIRECTORY = 0x000E

STATUS_SUCCESS = 0x00000000
STATUS_MORE_PROCESSING_REQUIRED = 0xC0000016
STATUS_NO_MORE_FILES = 0x80000006

FILE_ATTRIBUTE_DIRECTORY = 0x00000010


class SMB2Error(RuntimeError):
    pass


def pack_smb2_header(command: int, message_id: int, session_id: int = 0, tree_id: int = 0, credits_req: int = 1) -> bytes:
    return struct.pack(
        '<4sHHIHHIIQIIQ16s',
        SMB2_MAGIC,
        SMB2_HEADER_LEN,
        0,              # CreditCharge
        0,              # Status
        command,
        credits_req,
        0,              # Flags
        0,              # NextCommand
        message_id,
        0,              # Reserved / ProcessId
        tree_id,
        session_id,
        b'\x00' * 16,   # Signature
    )


def parse_smb2_header(packet: bytes) -> dict:
    if len(packet) < SMB2_HEADER_LEN or packet[:4] != SMB2_MAGIC:
        raise SMB2Error('Invalid SMB2 header')
    (_, struct_size, _, status, command, _, flags, _, msg_id, _, tree_id, session_id, _) = struct.unpack_from(
        '<4sHHIHHIIQIIQ16s', packet, 0
    )
    if struct_size != SMB2_HEADER_LEN:
        raise SMB2Error('Unexpected SMB2 header size')
    return {
        'status': status,
        'command': command,
        'flags': flags,
        'message_id': msg_id,
        'tree_id': tree_id,
        'session_id': session_id,
        'body': packet[SMB2_HEADER_LEN:],
    }


def parse_file_id_both_dir_info(buf: bytes) -> list[dict]:
    """Parse SMB2 FileIdBothDirectoryInformation (level 0x25) entries."""
    entries: list[dict] = []
    pos = 0
    while pos + 104 <= len(buf):
        next_offset = struct.unpack_from('<I', buf, pos)[0]
        end_of_file = struct.unpack_from('<Q', buf, pos + 40)[0]
        file_attrs = struct.unpack_from('<I', buf, pos + 56)[0]
        name_len = struct.unpack_from('<I', buf, pos + 60)[0]
        name_start = pos + 104
        name_end = name_start + name_len
        if name_end <= len(buf):
            name = buf[name_start:name_end].decode('utf-16le', errors='replace')
            if name not in ('.', '..'):
                entries.append({
                    'name': name,
                    'directory': bool(file_attrs & FILE_ATTRIBUTE_DIRECTORY),
                    'size': end_of_file,
                })
        if next_offset == 0:
            break
        pos += next_offset
    return entries


import hashlib
import hmac
import os


def _md4(data: bytes) -> bytes:
    """Pure-Python MD4 (RFC 1320) for NTLMv2 password hashing when OpenSSL disables MD4."""
    def _lrot(x, n):
        return ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF

    msg = bytearray(data)
    orig_len_bits = (8 * len(msg)) & 0xFFFFFFFFFFFFFFFF
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    msg += struct.pack('<Q', orig_len_bits)
    h0, h1, h2, h3 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476
    for off in range(0, len(msg), 64):
        x = struct.unpack_from('<16I', msg, off)
        a, b, c, d = h0, h1, h2, h3
        for i in range(16):
            f = (b & c) | ((~b & 0xFFFFFFFF) & d)
            s = (3, 7, 11, 19)[i % 4]
            a, b, c, d = d, _lrot((a + f + x[i]) & 0xFFFFFFFF, s), b, c
        for i in range(16):
            k = (i % 4) * 4 + (i // 4)
            f = (b & c) | (b & d) | (c & d)
            s = (3, 5, 9, 13)[i % 4]
            a, b, c, d = d, _lrot((a + f + x[k] + 0x5A827999) & 0xFFFFFFFF, s), b, c
        order = (0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15)
        for i in range(16):
            f = b ^ c ^ d
            s = (3, 9, 11, 15)[i % 4]
            a, b, c, d = d, _lrot((a + f + x[order[i]] + 0x6ED9EBA1) & 0xFFFFFFFF, s), b, c
        h0 = (h0 + a) & 0xFFFFFFFF
        h1 = (h1 + b) & 0xFFFFFFFF
        h2 = (h2 + c) & 0xFFFFFFFF
        h3 = (h3 + d) & 0xFFFFFFFF
    return struct.pack('<4I', h0, h1, h2, h3)


def _ntlmv2_auth_blob(challenge_blob: bytes, username: str, password: str, domain: str = '') -> tuple[bytes, bytes]:
    """Build NTLMv2 Type 3 auth blob and session base key from server Type 2 challenge."""
    server_challenge = b'\x00' * 8
    target_info = b''
    idx = challenge_blob.find(b'NTLMSSP\x00')
    if idx >= 0 and len(challenge_blob) >= idx + 48:
        t2 = challenge_blob[idx:]
        server_challenge = t2[24:32]
        ti_len, _ti_max, ti_off = struct.unpack_from('<HHI', t2, 40)
        if ti_off + ti_len <= len(t2):
            target_info = t2[ti_off:ti_off + ti_len]
    nt_hash = _md4(password.encode('utf-16le'))
    user_dom = (username.upper() + domain).encode('utf-16le')
    response_key_nt = hmac.new(nt_hash, user_dom, hashlib.md5).digest()
    client_challenge = os.urandom(8)
    ts_filetime = int((11644473600) * 10_000_000)
    temp = struct.pack('<BBHIQ8sI', 1, 1, 0, 0, ts_filetime, client_challenge, 0) + target_info + b'\x00' * 4
    nt_proof = hmac.new(response_key_nt, server_challenge + temp, hashlib.md5).digest()
    nt_response = nt_proof + temp
    session_base_key = hmac.new(response_key_nt, nt_proof, hashlib.md5).digest()
    lm_response = hmac.new(response_key_nt, server_challenge + client_challenge, hashlib.md5).digest() + client_challenge
    dom_u16 = domain.encode('utf-16le')
    user_u16 = username.encode('utf-16le')
    ws_u16 = b'CCTVHOST'.decode('ascii').encode('utf-16le')
    base_off = 12 + 48 + 4
    payload = dom_u16 + user_u16 + ws_u16 + lm_response + nt_response
    dom_off = base_off
    user_off = dom_off + len(dom_u16)
    ws_off = user_off + len(user_u16)
    lm_off = ws_off + len(ws_u16)
    nt_off = lm_off + len(lm_response)
    blob = b'NTLMSSP\x00' + struct.pack('<I', 3)
    blob += struct.pack('<HHI', len(lm_response), len(lm_response), lm_off)
    blob += struct.pack('<HHI', len(nt_response), len(nt_response), nt_off)
    blob += struct.pack('<HHI', len(dom_u16), len(dom_u16), dom_off)
    blob += struct.pack('<HHI', len(user_u16), len(user_u16), user_off)
    blob += struct.pack('<HHI', len(ws_u16), len(ws_u16), ws_off)
    blob += struct.pack('<HHI', 0, 0, base_off + len(payload))
    blob += struct.pack('<I', 0xE2888215) + payload
    return blob, session_base_key


def pack_smb2_header_ex(command: int, message_id: int, session_id: int = 0, tree_id: int = 0,
                        credits_req: int = 1, credit_charge: int = 1, flags: int = 0) -> bytes:
    return struct.pack(
        '<4sHHIHHIIQIIQ16s',
        SMB2_MAGIC,
        SMB2_HEADER_LEN,
        credit_charge,
        0,
        command,
        credits_req,
        flags,
        0,
        message_id,
        0,
        tree_id,
        session_id,
        b'\x00' * 16,
    )


class SMB2Client:
    def __init__(self, host: str, port: int = 445, timeout: float = 6.0):
        self.host = host
        self.port = int(port or 445)
        self.timeout = float(timeout)
        self.sock: socket.socket | None = None
        self.message_id = 0
        self.session_id = 0
        self.tree_id = 0
        self.dialect = 0x0202
        self.max_read_size = 65536
        self.signing_required = False
        self.session_key: bytes = b''

    def connect(self) -> None:
        self.sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        self.sock.settimeout(self.timeout)

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None

    def _recv_exact(self, length: int) -> bytes:
        assert self.sock is not None
        buf = bytearray()
        while len(buf) < length:
            chunk = self.sock.recv(length - len(buf))
            if not chunk:
                raise SMB2Error('SMB2 connection closed prematurely')
            buf.extend(chunk)
        return bytes(buf)

    def _sign_packet(self, packet: bytes) -> bytes:
        if not self.signing_required or not self.session_key:
            return packet
        signed = bytearray(packet)
        signed[48:64] = b'\x00' * 16
        sig = hmac.new(self.session_key[:16], bytes(signed), hashlib.sha256).digest()[:16]
        signed[48:64] = sig
        return bytes(signed)

    def _transact(self, command: int, body: bytes, credit_charge: int = 1) -> dict:
        if self.sock is None:
            raise SMB2Error('SMB2 socket not connected')
        mid = self.message_id
        self.message_id += max(1, credit_charge)
        flags = 0x00000008 if (self.signing_required and self.session_key and self.session_id) else 0
        header = pack_smb2_header_ex(command, mid, session_id=self.session_id, tree_id=self.tree_id,
                                     credits_req=max(1, credit_charge), credit_charge=credit_charge, flags=flags)
        payload = self._sign_packet(header + body)
        if len(payload) > 0xFFFFFF:
            raise SMB2Error('SMB2 request exceeds NetBIOS frame limit')
        frame = struct.pack('>I', len(payload)) + payload
        self.sock.sendall(frame)
        hdr = self._recv_exact(4)
        resp_len = struct.unpack('>I', hdr)[0] & 0xFFFFFF
        if resp_len < SMB2_HEADER_LEN or resp_len > 16 * 1024 * 1024:
            raise SMB2Error(f'Invalid SMB2 response length: {resp_len}')
        reply = parse_smb2_header(self._recv_exact(resp_len))
        if reply['command'] != command or reply['message_id'] != mid:
            raise SMB2Error('Unexpected SMB2 response')
        return reply

    def negotiate(self) -> int:
        dialects = (0x0202, 0x0210, 0x0300, 0x0302, 0x0311)
        body = struct.pack('<HHHHI16sQ', 36, len(dialects), 1, 0, 0, b'\x00' * 16, 0)
        body += b''.join(struct.pack('<H', d) for d in dialects)
        resp = self._transact(CMD_NEGOTIATE, body)
        if resp['status'] != STATUS_SUCCESS:
            raise SMB2Error(f'SMB2 negotiate failed: 0x{resp["status"]:08x}')
        if len(resp['body']) >= 6:
            self.dialect = struct.unpack_from('<H', resp['body'], 4)[0]
            sec_mode = struct.unpack_from('<H', resp['body'], 2)[0]
            self.signing_required = bool(sec_mode & 0x0002)
        if len(resp['body']) >= 40:
            srv_max_read = struct.unpack_from('<I', resp['body'], 32)[0]
            if srv_max_read >= 65536:
                self.max_read_size = min(srv_max_read, 1048576)
        return self.dialect

    def session_setup(self, username: str = '', password: str = '') -> int:
        ntlm_neg = b'NTLMSSP\x00' + struct.pack('<IIHHIHHI', 1, 0xE2888215 if (username or password) else 0x00008205, 0, 0, 0, 0, 0, 0)
        sec_offset = SMB2_HEADER_LEN + 24
        body = struct.pack('<HBBIIHHQ', 25, 0, 1, 0, 0, sec_offset, len(ntlm_neg), 0) + ntlm_neg
        resp = self._transact(CMD_SESSION_SETUP, body)
        if resp['status'] not in (STATUS_SUCCESS, STATUS_MORE_PROCESSING_REQUIRED):
            raise SMB2Error(f'SMB2 session setup failed: 0x{resp["status"]:08x}')
        self.session_id = resp['session_id']
        if resp['status'] == STATUS_MORE_PROCESSING_REQUIRED:
            if username or password:
                domain = ''
                user = username
                if '\\' in user:
                    domain, user = user.split('\\', 1)
                ntlm_auth, sess_key = _ntlmv2_auth_blob(resp['body'], user, password, domain)
                self.session_key = sess_key
            else:
                user_u16 = (username or '').encode('utf-16le')
                ntlm_auth = b'NTLMSSP\x00' + struct.pack('<I', 3)
                base_off = 12 + 48 + 4
                ntlm_auth += struct.pack('<HHI', 1, 1, base_off + len(user_u16))
                ntlm_auth += struct.pack('<HHI', 0, 0, base_off)
                ntlm_auth += struct.pack('<HHI', 0, 0, base_off)
                ntlm_auth += struct.pack('<HHI', len(user_u16), len(user_u16), base_off)
                ntlm_auth += struct.pack('<HHI', 0, 0, base_off + len(user_u16))
                ntlm_auth += struct.pack('<HHI', 0, 0, base_off + len(user_u16))
                ntlm_auth += struct.pack('<I', 0x00008A05) + user_u16 + b'\x00'
            body2 = struct.pack('<HBBIIHHQ', 25, 0, 1, 0, 0, sec_offset, len(ntlm_auth), 0) + ntlm_auth
            resp2 = self._transact(CMD_SESSION_SETUP, body2)
            if resp2['status'] != STATUS_SUCCESS:
                raise SMB2Error(f'SMB2 session auth failed: 0x{resp2["status"]:08x}')
            self.session_id = resp2['session_id']
        return self.session_id

    def tree_connect(self, share: str) -> int:
        unc = f'\\\\{self.host}\\{share.strip("/")}'.encode('utf-16le')
        path_offset = SMB2_HEADER_LEN + 8
        body = struct.pack('<HHHH', 9, 0, path_offset, len(unc)) + unc
        resp = self._transact(CMD_TREE_CONNECT, body)
        if resp['status'] != STATUS_SUCCESS:
            raise SMB2Error(f'SMB2 tree connect failed: 0x{resp["status"]:08x}')
        self.tree_id = resp['tree_id']
        return self.tree_id

    def open_file(self, path):
        name = path.replace('/', '\\').encode('utf-16le')
        body = struct.pack('<HBBIQQIIIIIHHII', 57, 0, 0, 2, 0, 0, 0x00100081,
                           0, 7, 1, 0x40, SMB2_HEADER_LEN + 56, len(name), 0, 0)
        reply = self._transact(CMD_CREATE, body + name)
        if reply['status'] or len(reply['body']) < 88:
            raise SMB2Error('SMB file open failed')
        self.last_write_time = reply['body'][24:32]
        return reply['body'][64:80], struct.unpack_from('<Q', reply['body'], 48)[0]

    def read_at(self, file_id, offset, length):
        limit = max(65536, min(self.max_read_size, 1048576))
        if not 0 < length <= limit:
            raise ValueError('Invalid SMB read size')
        credit_charge = max(1, (length + 65535) // 65536)
        body = struct.pack('<HBBIQ16sIIIHHB', 49, 0, 0, length, offset, file_id,
                           1, 0, 0, 0, 0, 0)
        reply = self._transact(CMD_READ, body, credit_charge=credit_charge)
        data = reply['body']
        if reply['status'] or len(data) < 16:
            raise SMB2Error('SMB read failed')
        start = data[2] - SMB2_HEADER_LEN
        size = struct.unpack_from('<I', data, 4)[0]
        if start < 16 or not 0 < size <= length or start + size > len(data):
            raise SMB2Error('Invalid SMB read response')
        return data[start:start + size]

    def list_directory(self, rel_path: str = '') -> list[dict]:
        clean = rel_path.strip('/').replace('/', '\\')
        name_u16 = clean.encode('utf-16le')
        name_offset = SMB2_HEADER_LEN + 56
        # SMB2 CREATE request (57 bytes fixed + name)
        create_body = struct.pack(
            '<HBBIQQIIIIIHHII',
            57, 0, 0, 2, 0, 0,
            0x00100081,  # FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE
            FILE_ATTRIBUTE_DIRECTORY,
            0x00000007,  # FILE_SHARE_READ | WRITE | DELETE
            1,           # FILE_OPEN
            0x00000001,  # FILE_DIRECTORY_FILE
            name_offset, len(name_u16),
            0, 0,
        ) + (name_u16 if name_u16 else b'\x00\x00')
        c_resp = self._transact(CMD_CREATE, create_body)
        if c_resp['status'] != STATUS_SUCCESS or len(c_resp['body']) < 80:
            raise SMB2Error(f'SMB2 open directory failed: 0x{c_resp["status"]:08x}')
        file_id = c_resp['body'][64:80]

        pattern = '*'.encode('utf-16le')
        pat_offset = SMB2_HEADER_LEN + 32
        entries: list[dict] = []
        try:
            previous = None
            for page in range(64):
                flags = 0x01 if page == 0 else 0
                q_body = struct.pack('<HBBI16sHHI', 33, 0x25, flags, 0, file_id,
                                     pat_offset, len(pattern), 65536) + pattern
                q_resp = self._transact(CMD_QUERY_DIRECTORY, q_body)
                if q_resp['status'] == STATUS_NO_MORE_FILES:
                    break
                if q_resp['status'] != STATUS_SUCCESS or len(q_resp['body']) < 8:
                    raise SMB2Error(f'SMB2 query directory failed: 0x{q_resp["status"]:08x}')
                out_off, out_len = struct.unpack_from('<HI', q_resp['body'], 2)
                if not out_len:
                    break
                rel_off = out_off - SMB2_HEADER_LEN
                if rel_off < 8 or rel_off + out_len > len(q_resp['body']):
                    raise SMB2Error('Invalid SMB2 directory response')
                payload = q_resp['body'][rel_off:rel_off + out_len]
                if payload == previous:
                    break
                previous = payload
                entries.extend(parse_file_id_both_dir_info(payload))
        finally:
            close_body = struct.pack('<HHI16s', 24, 0, 0, file_id)
            try:
                self._transact(CMD_CLOSE, close_body)
            except Exception:
                pass
        return entries


class SMBRangePool:
    """Exclusive leases for sequential HTTP ranges. Never share a socket across readers."""
    def __init__(self, limit=4, ttl=6.0):
        import threading
        self.lock = threading.Lock()
        self.idle = {}
        self.limit, self.ttl = limit, ttl
        self.closed = False
        self.timer = None

    def acquire(self, ticket, connect, path):
        import time
        with self.lock:
            if self.closed:
                raise SMB2Error('SMB relay stopped')
            old = self.idle.pop(ticket, None)
        if old:
            deadline, lease = old
            if time.monotonic() < deadline:
                return lease
            lease[0].close()
        client = connect()
        try:
            handle, size = client.open_file(path)
            return client, handle, size
        except Exception:
            client.close()
            raise

    def _schedule(self):
        import threading
        import time
        if not self.timer and self.idle and not self.closed:
            delay = min(v[0] for v in self.idle.values()) - time.monotonic()
            self.timer = threading.Timer(max(0.01, delay), self._expire)
            self.timer.daemon = True
            self.timer.start()

    def _expire(self):
        import time
        with self.lock:
            self.timer = None
            now = time.monotonic()
            expired = [k for k, v in self.idle.items() if v[0] <= now]
            clients = [self.idle.pop(k)[1][0] for k in expired]
            self._schedule()
        for client in clients:
            client.close()

    def release(self, ticket, lease):
        import time
        with self.lock:
            if not self.closed and ticket not in self.idle and len(self.idle) < self.limit:
                self.idle[ticket] = (time.monotonic() + self.ttl, lease)
                self._schedule()
                return
        lease[0].close()

    def close(self):
        with self.lock:
            self.closed = True
            if self.timer:
                self.timer.cancel()
            idle, self.idle = self.idle, {}
        for _, lease in idle.values():
            lease[0].close()
