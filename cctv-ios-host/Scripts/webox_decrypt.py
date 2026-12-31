#!/usr/bin/env python3
"""Decrypt WeBox WBXJS1 encrypted script containers into plain .webox.js text.

Format (recovered from the WeBox Android app, com.aiotvlauncher.data.webox.d):

    "WBXJS1." + base64url( payload )
    payload = key_id (1 byte) || nonce (12 bytes) || ciphertext || tag (16 bytes)

    cipher = AES-256-GCM, AAD = b"WBXJS1." + key_id byte, key = KEYS[key_id]

The key table mirrors the app's assets/webox/webox-script-keys.json.

Usage:
    python3 Scripts/webox_decrypt.py <input.webox.enc|-> [output]
    python3 Scripts/webox_decrypt.py --verify <input>

With no output path the plaintext goes to stdout. Exits non-zero on any
format or tag failure so callers never write garbage into BuiltinMedia/.
"""
import argparse
import base64
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'Plugins', 'crypto_compat'))
from Crypto.Cipher import AES  # noqa: E402  (bundled pure-python compatible AES-GCM)

MAGIC = b'WBXJS1.'
KEY_TABLE = {
    1: 'VcfsUmEk7bexW5FRFZHXtPw0vy4C8wLEaAZdRcG+uJM=',
}


def _keys():
    return {int(k): base64.b64decode(v) for k, v in KEY_TABLE.items()}


def decrypt_payload(data: bytes, keys=None) -> bytes:
    """Decrypt raw WBXJS1 container bytes to UTF-8 script bytes."""
    text = data.decode('ascii', 'strict').strip()
    if not text.startswith(MAGIC.decode()):
        raise ValueError('not a WBXJS1. encrypted script')
    blob = text[len(MAGIC):].strip()
    blob = blob.replace('-', '+').replace('_', '/')
    blob += '=' * (-len(blob) % 4)
    raw = base64.b64decode(blob)
    if len(raw) < 1 + 12 + 16:
        raise ValueError('truncated WBXJS1. payload (%d bytes)' % len(raw))
    key_id = raw[0]
    keys = keys if keys is not None else _keys()
    key = keys.get(key_id)
    if not key:
        raise ValueError('unsupported key id: %d' % key_id)
    nonce, sealed = raw[1:13], raw[13:]
    ciphertext, tag = sealed[:-16], sealed[-16:]
    cipher = AES.new(key, AES.MODE_GCM, nonce=nonce)
    cipher.update(MAGIC + bytes([key_id]))
    return cipher.decrypt_and_verify(ciphertext, tag)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('input', help='encrypted script path, or - for stdin')
    ap.add_argument('output', nargs='?', help='plaintext output path (default: stdout)')
    ap.add_argument('--verify', action='store_true', help='only check that decryption succeeds')
    args = ap.parse_args(argv)

    data = sys.stdin.buffer.read() if args.input == '-' else open(args.input, 'rb').read()
    plain = decrypt_payload(data)
    if args.verify:
        print('ok %d bytes' % len(plain))
        return 0
    if args.output:
        with open(args.output, 'wb') as fh:
            fh.write(plain)
        print('wrote %s (%d bytes)' % (args.output, len(plain)), file=sys.stderr)
    else:
        sys.stdout.buffer.write(plain)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001 - CLI surface
        print('webox_decrypt: %s' % exc, file=sys.stderr)
        sys.exit(1)
