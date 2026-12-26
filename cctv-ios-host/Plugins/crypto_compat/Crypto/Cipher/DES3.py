"""Pure-Python PyCryptodome-shaped Triple DES (DES3 / TDEA) compatibility module."""

from .DES import (
    MODE_ECB,
    MODE_CBC,
    MODE_CFB,
    MODE_OFB,
    MODE_CTR,
    block_size,
    _DESCore,
    _BlockCipher,
    _bytes,
)

key_size = (16, 24)


class _DES3Core:
    def __init__(self, key_bytes):
        if len(key_bytes) == 16:
            k1, k2, k3 = key_bytes[:8], key_bytes[8:16], key_bytes[:8]
        elif len(key_bytes) == 24:
            k1, k2, k3 = key_bytes[:8], key_bytes[8:16], key_bytes[16:24]
        else:
            raise ValueError('DES3 key must be 16 or 24 bytes long')
        self._k1 = _DESCore(k1)
        self._k2 = _DESCore(k2)
        self._k3 = _DESCore(k3)

    def encrypt_block(self, block):
        return self._k3.encrypt_block(self._k2.decrypt_block(self._k1.encrypt_block(block)))

    def decrypt_block(self, block):
        return self._k1.decrypt_block(self._k2.encrypt_block(self._k3.decrypt_block(block)))


def adjust_key_parity(key_in):
    out = bytearray()
    for b in _bytes(key_in, 'key_in'):
        ones = bin(b & 0xFE).count('1')
        out.append((b & 0xFE) | (0 if ones % 2 else 1))
    return bytes(out)


def new(key, mode, iv=None, IV=None, nonce=None, initial_value=None, segment_size=8, **_kwargs):
    key_bytes = _bytes(key, 'key')
    if len(key_bytes) not in key_size:
        raise ValueError('DES3 key must be 16 or 24 bytes long')
    if iv is None and IV is not None:
        iv = IV
    return _BlockCipher(_DES3Core(key_bytes), mode, iv=iv, nonce=nonce,
                        initial_value=initial_value, segment_size=segment_size)


__all__ = ['MODE_ECB', 'MODE_CBC', 'MODE_CFB', 'MODE_OFB', 'MODE_CTR',
           'block_size', 'key_size', 'adjust_key_parity', 'new']
