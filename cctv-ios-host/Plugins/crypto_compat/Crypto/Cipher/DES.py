"""Pure-Python PyCryptodome-shaped DES cipher compatibility module.

Supports ECB, CBC, CFB, OFB, and CTR modes so community TVBox Python spiders
that import ``Crypto.Cipher.DES`` (or ``Cryptodome.Cipher.DES``) load cleanly
on iOS without desktop native wheels.
"""

MODE_ECB = 1
MODE_CBC = 2
MODE_CFB = 3
MODE_OFB = 5
MODE_CTR = 6
block_size = 8
key_size = 8

_IP = (
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
)
_FP = (
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
)
_E = (
    32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
    8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
)
_P = (
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
)
_PC1 = (
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
)
_PC2 = (
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, 23, 19, 12, 4,
    26, 8, 16, 7, 27, 20, 13, 2, 41, 52, 31, 37, 47, 55, 30, 40,
    51, 45, 33, 48, 44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
)
_SHIFTS = (1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1)
_SBOX = (
    (14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
     0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
     4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
     15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13),
    (15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
     3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
     0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
     13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9),
    (10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
     13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
     13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
     1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12),
    (7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
     13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
     10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
     3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14),
    (2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
     14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
     4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
     11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3),
    (12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
     10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
     9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
     4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13),
    (4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
     13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
     1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
     6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12),
    (13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
     1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
     7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
     2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11),
)


def _permute(val, table, in_bits):
    out = 0
    for pos in table:
        out = (out << 1) | ((val >> (in_bits - pos)) & 1)
    return out


def _key_schedule(key_bytes):
    key_int = int.from_bytes(key_bytes, 'big')
    k56 = _permute(key_int, _PC1, 64)
    c = (k56 >> 28) & 0x0FFFFFFF
    d = k56 & 0x0FFFFFFF
    subkeys = []
    for shift in _SHIFTS:
        c = ((c << shift) | (c >> (28 - shift))) & 0x0FFFFFFF
        d = ((d << shift) | (d >> (28 - shift))) & 0x0FFFFFFF
        subkeys.append(_permute((c << 28) | d, _PC2, 56))
    return subkeys


def _feistel(r, subkey):
    expanded = _permute(r, _E, 32) ^ subkey
    out = 0
    for i in range(8):
        chunk = (expanded >> (42 - 6 * i)) & 0x3F
        row = ((chunk & 0x20) >> 4) | (chunk & 0x01)
        col = (chunk >> 1) & 0x0F
        out = (out << 4) | _SBOX[i][(row << 4) | col]
    return _permute(out, _P, 32)


def _des_block_int(val, subkeys):
    p = _permute(val, _IP, 64)
    left = (p >> 32) & 0xFFFFFFFF
    right = p & 0xFFFFFFFF
    for sk in subkeys:
        left, right = right, left ^ _feistel(right, sk)
    return _permute((right << 32) | left, _FP, 64)


class _DESCore:
    def __init__(self, key):
        self._enc = _key_schedule(key)
        self._dec = list(reversed(self._enc))

    def encrypt_block(self, block):
        return _des_block_int(int.from_bytes(block, 'big'), self._enc).to_bytes(8, 'big')

    def decrypt_block(self, block):
        return _des_block_int(int.from_bytes(block, 'big'), self._dec).to_bytes(8, 'big')


def _bytes(value, label):
    if not isinstance(value, (bytes, bytearray, memoryview)):
        raise TypeError("%s must be bytes-like" % label)
    return bytes(value)


class _BlockCipher:
    def __init__(self, core, mode, iv=None, nonce=None, initial_value=None, segment_size=8):
        self._core = core
        self.mode = mode
        self._iv = None
        self._keystream = b''
        self._segment_size = segment_size
        self._counter_prefix = b''
        self._counter_bytes = block_size
        self._counter = 0
        self._counter_mod = 1 << 64
        if mode == MODE_ECB:
            pass
        elif mode in (MODE_CBC, MODE_CFB, MODE_OFB):
            self._iv = _bytes(iv, 'iv')
            if len(self._iv) != block_size:
                raise ValueError('IV must be 8 bytes long')
            if mode == MODE_CFB and (segment_size < 8 or segment_size > 64 or segment_size % 8):
                raise ValueError('segment_size must be a multiple of 8 between 8 and 64')
        elif mode == MODE_CTR:
            nonce = b'' if nonce is None else _bytes(nonce, 'nonce')
            if len(nonce) >= block_size:
                raise ValueError('CTR nonce must be shorter than 8 bytes')
            self._counter_prefix = nonce
            self._counter_bytes = block_size - len(nonce)
            self._counter_mod = 1 << (self._counter_bytes * 8)
            iv_val = 0 if initial_value is None else initial_value
            if isinstance(iv_val, (bytes, bytearray, memoryview)):
                iv_val = int.from_bytes(bytes(iv_val), 'big')
            self._counter = int(iv_val) % self._counter_mod
        else:
            raise ValueError('unsupported DES mode')

    def _ctr(self, data):
        out = bytearray()
        for byte in data:
            if not self._keystream:
                cb = self._counter_prefix + self._counter.to_bytes(self._counter_bytes, 'big')
                self._keystream = self._core.encrypt_block(cb)
                self._counter = (self._counter + 1) % self._counter_mod
            out.append(byte ^ self._keystream[0])
            self._keystream = self._keystream[1:]
        return bytes(out)

    def _ofb(self, data):
        out = bytearray()
        while data:
            if not self._keystream:
                self._iv = self._core.encrypt_block(self._iv)
                self._keystream = self._iv
            take = min(len(data), len(self._keystream))
            out.extend(a ^ b for a, b in zip(data[:take], self._keystream[:take]))
            self._keystream = self._keystream[take:]
            data = data[take:]
        return bytes(out)

    def _cfb(self, data, decrypt=False):
        seg = self._segment_size // 8
        out = bytearray()
        for i in range(0, len(data), seg):
            chunk = data[i:i + seg]
            ks = self._core.encrypt_block(self._iv)[:len(chunk)]
            transformed = bytes(a ^ b for a, b in zip(chunk, ks))
            out.extend(transformed)
            self._iv = (self._iv[len(chunk):] + (chunk if decrypt else transformed))[-block_size:]
        return bytes(out)

    def encrypt(self, plaintext):
        data = _bytes(plaintext, 'plaintext')
        if self.mode == MODE_CTR:
            return self._ctr(data)
        if self.mode == MODE_OFB:
            return self._ofb(data)
        if self.mode == MODE_CFB:
            return self._cfb(data, decrypt=False)
        if len(data) % block_size:
            raise ValueError('data length must be a multiple of 8 bytes')
        out = bytearray()
        for pos in range(0, len(data), block_size):
            block = data[pos:pos + block_size]
            if self.mode == MODE_CBC:
                block = bytes(a ^ b for a, b in zip(block, self._iv))
            enc = self._core.encrypt_block(block)
            out.extend(enc)
            if self.mode == MODE_CBC:
                self._iv = enc
        return bytes(out)

    def decrypt(self, ciphertext):
        data = _bytes(ciphertext, 'ciphertext')
        if self.mode == MODE_CTR:
            return self._ctr(data)
        if self.mode == MODE_OFB:
            return self._ofb(data)
        if self.mode == MODE_CFB:
            return self._cfb(data, decrypt=True)
        if len(data) % block_size:
            raise ValueError('data length must be a multiple of 8 bytes')
        out = bytearray()
        for pos in range(0, len(data), block_size):
            block = data[pos:pos + block_size]
            dec = self._core.decrypt_block(block)
            if self.mode == MODE_CBC:
                dec = bytes(a ^ b for a, b in zip(dec, self._iv))
                self._iv = block
            out.extend(dec)
        return bytes(out)


def new(key, mode, iv=None, IV=None, nonce=None, initial_value=None, segment_size=8, **_kwargs):
    key_bytes = _bytes(key, 'key')
    if len(key_bytes) != key_size:
        raise ValueError('DES key must be 8 bytes long')
    if iv is None and IV is not None:
        iv = IV
    return _BlockCipher(_DESCore(key_bytes), mode, iv=iv, nonce=nonce,
                        initial_value=initial_value, segment_size=segment_size)


__all__ = ['MODE_ECB', 'MODE_CBC', 'MODE_CFB', 'MODE_OFB', 'MODE_CTR',
           'block_size', 'key_size', 'new']
