# -*- coding: utf-8 -*-
"""CCTVHost Android Java .jar / csp_* Progressive Compatibility Adapter (L1-L4).

Implements:
- L1: Sibling Python/JS script bridging
- L2: Universal declarative rule engines (XBPQ, XYQHiker) & mobile App video CMS
      APIs (AppYsV2, AppDrama, AppGet, AppRJ, App3Q, App99, AppQi, AppSy, Bili, WebShare)
- L3: classes.dex & spider.jar static bytecode scanner (extracts string constants,
      class descriptors, URLs, AES keys, IVs)
- L4: Pure-Python Dalvik bytecode interpreter with Android/OkHttp/Jsoup/JSONObject host stubs
"""

import base64
import io
import json
import hashlib
import os
import re
import struct
import sys
import time
import urllib.parse
import zipfile
from pathlib import Path

PLUGINS_DIR = Path(__file__).resolve().parent
if str(PLUGINS_DIR) not in sys.path:
    sys.path.insert(0, str(PLUGINS_DIR))
CRYPTO_DIR = PLUGINS_DIR / 'crypto_compat'
if str(CRYPTO_DIR) not in sys.path:
    sys.path.insert(0, str(CRYPTO_DIR))

from host_media_capabilities import is_direct_media_url

try:
    from Crypto.Cipher import AES
except ImportError:
    AES = None

import urllib.request as _ureq
_MAX_HTTP_BODY_BYTES = 8 * 1024 * 1024
_HTTP_READ_CHUNK_BYTES = 512 * 1024
def _read_bounded_stream(r, max_bytes=_MAX_HTTP_BODY_BYTES, chunk_size=_HTTP_READ_CHUNK_BYTES):
    chunks = []
    total = 0
    while True:
        remaining = max_bytes - total
        to_read = min(chunk_size, remaining + 1)
        piece = r.read(to_read)
        if not piece:
            break
        total += len(piece)
        if total > max_bytes:
            raise ValueError(f'HTTP response body exceeds {max_bytes} bytes')
        chunks.append(piece)
    return b''.join(chunks)
class _NoRedirectHandler(_ureq.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None
class _FallbackResp:
    def __init__(self, r):
        self.content = _read_bounded_stream(r)
        self.status_code = getattr(r, 'status', 200)
        self.headers = dict(r.headers)
        self.url = r.geturl()
        self.encoding = 'utf-8'
    @property
    def apparent_encoding(self):
        ctype = ''
        for k, v in (self.headers or {}).items():
            if str(k).lower() == 'content-type':
                ctype = str(v)
                break
        m = re.search(r'charset\s*=\s*["\']?([A-Za-z0-9._-]+)', ctype, re.I)
        return m.group(1) if m else 'utf-8'
    @property
    def text(self):
        return self.content.decode(self.encoding or 'utf-8', errors='replace')
    def json(self):
        return json.loads(self.text)
class _FallbackSession:
    def __init__(self):
        self.headers = {}
        self.cookies = {}
    def request(self, method, url, params=None, data=None, json=None, headers=None, cookies=None, allow_redirects=True, timeout=8, **kw):
        u = str(url)
        scheme = urllib.parse.urlsplit(u).scheme.lower()
        if scheme not in ('http', 'https'):
            raise ValueError(f'Unsupported URL scheme: {scheme}')
        if params:
            q = urllib.parse.urlencode(params, doseq=True)
            u = u + ('&' if '?' in u else '?') + q
        hdrs = dict(self.headers)
        if headers: hdrs.update(headers)
        merged_cookies = {}
        if isinstance(self.cookies, dict):
            merged_cookies.update(self.cookies)
        if isinstance(cookies, dict):
            merged_cookies.update(cookies)
        if merged_cookies and not any(k.lower() == 'cookie' for k in hdrs):
            hdrs['Cookie'] = '; '.join(f'{k}={v}' for k, v in merged_cookies.items() if '\r' not in str(k) and '\n' not in str(k) and '\r' not in str(v) and '\n' not in str(v))
        body = None
        if json is not None:
            import json as _j
            body = _j.dumps(json).encode('utf-8')
            hdrs.setdefault('Content-Type', 'application/json')
        elif isinstance(data, dict):
            body = urllib.parse.urlencode(data).encode('utf-8')
        elif isinstance(data, str):
            body = data.encode('utf-8')
        elif isinstance(data, (bytes, bytearray)):
            body = bytes(data)
        req = _ureq.Request(u, data=body, headers=hdrs, method=str(method or 'GET').upper())
        from host_media_url import build_pinned_opener as _build_pinned_opener
        _opener = _build_pinned_opener() if allow_redirects else _build_pinned_opener(_NoRedirectHandler())
        try:
            with _opener.open(req, timeout=float(timeout or 8)) as resp:
                return _FallbackResp(resp)
        except urllib.error.HTTPError as err:
            if not allow_redirects and err.code in (301, 302, 303, 307, 308):
                return _FallbackResp(err)
            raise
    def get(self, url, **kw): return self.request('GET', url, **kw)
    def post(self, url, data=None, json=None, **kw): return self.request('POST', url, data=data, json=json, **kw)
class _FallbackRequestsModule:
    Session = _FallbackSession
    @staticmethod
    def get(url, **kw): return _FallbackSession().get(url, **kw)
    @staticmethod
    def post(url, data=None, json=None, **kw): return _FallbackSession().post(url, data=data, json=json, **kw)
requests = _FallbackRequestsModule()

_EXT_CACHE = {}
_JAR_CACHE = {}
import threading as _threading
_MACCMS_ROWS_CACHE = {}
_MACCMS_CACHE_LOCK = _threading.Lock()

_QIAOJI_7LJ763GG_KEY = bytes([
    0x17, 0xa3, 0x17, 0xda, 0x33, 0x16, 0x56, 0x6d, 0x31, 0x4a, 0xea, 0xb3, 0xd0, 0x3c, 0xec, 0xf2,
    0x92, 0xc8, 0xaa, 0x3d, 0xac, 0xe9, 0x5c, 0x41, 0x32, 0x21, 0x7b, 0x93, 0x99, 0x77, 0x3b, 0x6e,
    0x7b, 0xf6, 0x3d, 0xd7, 0xf8, 0x32, 0xf3, 0xe4, 0x5b, 0x7d, 0xdd, 0xe3, 0x96, 0x9c, 0x78, 0x87,
    0x90, 0x00, 0x14, 0x3e, 0x84, 0xd2, 0xab, 0x9c, 0x46, 0xe5, 0x5d, 0x93, 0x0f, 0xcd, 0x2d, 0x20,
    0x9a, 0x97, 0xa2, 0xc2, 0x96, 0x17, 0x42, 0x18, 0xff, 0x22, 0x5c, 0x35, 0xf2, 0x97, 0x28, 0x06,
    0x12, 0xd1, 0x9a, 0x0e, 0x47, 0x86, 0xae, 0xcc, 0xe5, 0xeb, 0x49, 0xc1, 0x08, 0x7f, 0x73, 0x0f,
    0x01, 0xa5, 0x47, 0x98, 0xd3, 0x2b, 0xd6, 0x27, 0xef, 0x49, 0x1c, 0x4d, 0x6d, 0xf5, 0x7f, 0xf5,
    0xbd, 0x79, 0x4c, 0xf0, 0x63, 0xb6, 0x1d, 0x28, 0xc4, 0x1b, 0x2d, 0xf0, 0xb4, 0x30, 0x0c, 0x79,
    0x5b, 0x24, 0x79, 0x67, 0x57, 0xd8, 0x2d, 0xe7, 0xb0, 0x86, 0x32, 0x50, 0xbd, 0x54, 0x49, 0xdc,
    0x0b, 0x65, 0x97, 0x35, 0xe9, 0x02, 0x10, 0xd8, 0x61, 0x0b, 0x8f, 0x27, 0x31, 0x09, 0xc1, 0x77,
    0x64, 0xc1, 0xf2, 0xb8, 0x34, 0xa5, 0x6c, 0xaa, 0x3f, 0x11
])

_QIAOJI_KNOWN_VARIANTS = {
    "7lj763gg402i79425739i3jghj118797l4hj840gi13l33238l4708g2h7145403": "http://111.180.198.40:1110|asgcxhjkts124573|asgcxhjkts124573|101",
    "7lj763gg402i79425033i3i7h6079796glh69g0i": "http://172.83.156.150:1010/api.php/app/",
    "7lj763gg402i7942463ji1j0hj46869hllh7810ki3": "https://fs-im-kefu.7moor-fs1.com/ly/4d2c3f00-7d4c-11e5-af15-41bf63ae4ea0/1745208060258/cksp.txt",
    "7lj763gg0939790i012ii6j6hj468h9hl7": "http://gw.mcyan.cn|顾我追剧|4.1.9",
    "7lj763gg402i7942463h93i0h44j8681highi4": "https://api.wwgz.cn:520/webcloud/relay.php?url=",
    "7lj763gg402i7942556484j2h8489888highi4": "https://www.hskjjglo.com",
    "7lj763gg402i7942572k85i2h948879hll": "https://v.xlys.ltd.ua",
    "7lj763gg402i7942572k85i2h8498181l5h6825ii6": "https://www.libvio.cc",
    "7lj763gg402i7942572k85i2h2529282highi4": "https://www.zxzjys.com",
    "7lj763gg402i7942572k85i2hj448085l8h7": "https://www.czzy77.com",
    "7lj763gg402i7942463ji1j0hj46869hllh7810ki36k2628800059j2h614415609966789267892174082h1477293h2468098l7079g11i2232k22871819i7i1059994": "https://www.qiaoji8.com/tvbox/bili.json",
    "7lj763gg09397919127185i6h5488682l5h6825ii63l222g9h1019g019584359578234822429": "http://175.178.80.209/mb/api.php/provide/vod/|okhttp/4.9.1|qiaoji",
}

_BUILTIN_CSP_SITE_DEFAULTS = {
    "csp_sikv4k": {"url": "https://www.4kvm.net"},
    "csp_gz": {"url": "https://api.cj7wq4.com", "dataKey": "mvXBSW7ekreItNsT", "dataIv": "2U3IrJL8szAKp0Fj"},
    "csp_duoduo": {"url": "https://dduotv01.top", "dataKey": "8f3d2a1c7b6e5d4c9a0b1f2e3d4c5b6a"},
    "csp_gulu": {"url": "http://103.45.132.22:19987"},
    "csp_hetun": {"url": "https://az1-1456692500.cos.ap-guangzhou.myqcloud.com/az1.txt", "dataKey": "ed5fdsgucxumegqa", "dataIv": "OC1A06E197EF10CF3F6058CA7A803B5E"},
    "csp_huayi": {"url": "http://43.240.158.154:18004", "dataKey": "ed5fdsgucxumegqa", "dataIv": "OC1A06E197EF10CF3F6058CA7A803B5E"},
    "csp_juzhi": {"url": "https://gdsaj.hzhcbkj.cn", "dataKey": "11GK2we32144LO&hilUITB)FMd1khdaF", "dataIv": "OC1A06E197EF10CF3F6058CA7A803B5E"},
    "csp_piandi": {"url": "https://dongpian17.com"},
    "csp_yingtan": {"url": "http://cms.lyyytv.cn", "dataKey": "wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy", "dataIv": "wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy"},
    "csp_kishuto": {"url": "http://cms.lyyytv.cn", "dataKey": "wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy", "dataIv": "wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy"},
    "csp_fengye4k": {"url": "https://www.cd-zj.com"},
    "csp_juxiafan": {"url": "http://manian.juxiafan.com", "dataKey": "kZ6fT8oF6oM8eX6lF7eH2rJ3pW7gW0kC"},
    "csp_shanzha4k": {"url": "http://43.248.128.122:578"},
    "csp_daishu": {"url": "https://dsystv.com"},
    "csp_dongmanbashi": {"url": "https://dm845.com"},
    "csp_dbku": {"url": "https://api.dbokutv.com"},
    "csp_fandazi": {"url": "https://fdzys.com"},
    "csp_fourkmp": {"url": "https://4k-av.com"},
    "csp_jbd": {"url": "https://m.jiabaide.cn", "dataKey": "cb808529bae6b6be45ecfab29a4889bc"},
    "csp_jianpian": {"url": "https://api.ztcgi.com"},
    "csp_nongmin": {"url": "https://vip.wwgz.cn:5200"},
    "csp_nmvod": {"url": "https://vip.wwgz.cn:5200"},
    "csp_rejutv": {"url": "https://www.rjtvw.com"},
    "csp_tegou": {"url": "https://www.tegou.me"},
    "csp_yunbo": {"url": "http://app.tuxianimg.com", "dataKey": "MickwrKuMickwrKu", "dataIv": "MickwrKuMickwrKu"},
    "csp_wftv": {"url": "https://www.wangfei.tv"},
    "csp_yingxiang": {"url": "https://www.yxxq51.cc"},
    "csp_zjdr": {"url": "https://cj.lziapi.com/api.php/provide/vod/at/json/"},
    "csp_zhuiying": {"url": "https://zhuiying3.cc"},
    "csp_luoxuetv": {"url": "https://tv.lxyy.club"},
    "csp_pansearch": {"url": "https://www.wogg.net"},
    "csp_hongguo": {"url": "https://hongguoduanju.com"},
    "csp_ddrk": {"url": "https://ddys.mov"},
    "csp_kuaikan": {"url": "https://www.kuaikanys.net"},
    "csp_auete": {"url": "https://auete.pro"},
    "csp_dygang": {"url": "https://www.dygangs.me"},
    "csp_ttian": {"url": "http://tt.ysdqjs.cn"},
    "csp_xdai": {"url": "http://111.180.198.40:1110", "dataKey": "asgcxhjkts124573", "dataIv": "asgcxhjkts124573"},
    "csp_qiji": {"url": "http://172.83.156.150:1010"},
    "csp_wwys": {"url": "https://www.wwgz.cn"},
    "csp_tvyb": {"url": "http://www.tvyb03.com"},
    "csp_mayi": {"url": "http://www.mayiyingshi.tv"},
    "csp_dryou": {"url": "https://zy.hls.one"},
    "csp_rbotv": {"url": "http://v.rbotv.cn"},
    "csp_lkuys": {"url": "http://v.lkuys.cn"},
    "csp_yingshi": {"url": "https://www.yingshi.tv"},
    "csp_qiao2": {"url": "https://fs-im-kefu.7moor-fs1.com/ly/4d2c3f00-7d4c-11e5-af15-41bf63ae4ea0/1745208060258/cksp.txt"},
    "csp_muou": {"url": "http://gw.mcyan.cn"},
    "csp_bdys01": {"url": "https://v.xlys.ltd.ua"},
    "csp_lib": {"url": "https://www.libvio.cc"},
    "csp_zxzj": {"url": "https://www.zxzjys.com"},
    "csp_czsapp": {"url": "https://www.czzy77.com"},
    "csp_ai": {"url": "http://175.178.80.209/mb/api.php/provide/vod/"},
}


def _decode_qiaoji_7lj763gg(raw_ext):
    if not isinstance(raw_ext, str):
        return ""
    s = raw_ext.strip()
    if not s.lower().startswith("7lj763gg"):
        return ""
    if s in _QIAOJI_KNOWN_VARIANTS:
        return _QIAOJI_KNOWN_VARIANTS[s]
    cleaned = re.sub(r"(?i)qiaoji", "", s).strip()
    if len(cleaned) < 16 or (len(cleaned) % 2) != 0:
        return ""
    try:
        hx = "".join(chr(ord(c) - 6) if "g" <= c <= "l" else (chr(ord(c) - 6) if "G" <= c <= "L" else c) for c in cleaned)
        raw_bytes = bytes.fromhex(hx)
        dec = bytes(raw_bytes[i] ^ _QIAOJI_7LJ763GG_KEY[i % len(_QIAOJI_7LJ763GG_KEY)] for i in range(len(raw_bytes)))
        text = dec.decode("utf-8", errors="ignore").strip()
        if text.lower().startswith(("http://", "https://")):
            return text
    except Exception:
        pass
    return ""



def _pad_pkcs7(data, block_size=16):
    p = block_size - (len(data) % block_size)
    return data + bytes([p] * p)


def _unpad_pkcs7(data):
    if not data:
        return data
    p = data[-1]
    if 1 <= p <= 16 and len(data) >= p:
        if all(x == p for x in data[-p:]):
            return data[:-p]
    return data


def _aes_cbc_decrypt(ciphertext_bytes, key_bytes, iv_bytes=b''):
    if AES is None or not ciphertext_bytes or not key_bytes:
        return b''
    key = key_bytes[:32] if len(key_bytes) >= 32 else (
        key_bytes[:24] if len(key_bytes) >= 24 else key_bytes[:16].ljust(16, b'\0'))
    if iv_bytes:
        iv = iv_bytes[:16].ljust(16, b'\0')
        cipher = AES.new(key, AES.MODE_CBC, iv)
        dec = _unpad_pkcs7(cipher.decrypt(ciphertext_bytes))
        if dec and (dec[:1] in (b'{', b'[') or b'http' in dec[:64]):
            return dec
    cipher_ecb = AES.new(key, AES.MODE_ECB)
    dec_ecb = _unpad_pkcs7(cipher_ecb.decrypt(ciphertext_bytes))
    if dec_ecb and (dec_ecb[:1] in (b'{', b'[') or b'http' in dec_ecb[:64]):
        return dec_ecb
    return dec if iv_bytes else dec_ecb


def _aes_cbc_encrypt(plaintext_bytes, key_bytes, iv_bytes):
    if AES is None or not plaintext_bytes or not key_bytes:
        return b''
    key = key_bytes[:32] if len(key_bytes) >= 32 else (
        key_bytes[:24] if len(key_bytes) >= 24 else key_bytes[:16].ljust(16, b'\0'))
    if not iv_bytes:
        cipher = AES.new(key, AES.MODE_ECB)
    else:
        iv = iv_bytes[:16].ljust(16, b'\0')
        cipher = AES.new(key, AES.MODE_CBC, iv)
    return cipher.encrypt(_pad_pkcs7(plaintext_bytes))


def _apply_xbpq_modifiers(value, modifiers):
    """Applies XBPQ inline modifiers such as [替换:a>>b], [包含:x], [不包含:x]."""
    for mod in modifiers:
        if mod.startswith('替换:') and '>>' in mod:
            spec = mod[3:]
            for pair in spec.split('#'):
                if '>>' in pair:
                    old_s, _, new_s = pair.partition('>>')
                    value = value.replace(old_s, new_s)
        elif mod.startswith('包含:') and mod[3:] not in value:
            return ''
        elif mod.startswith('不包含:') and mod[4:] in value:
            return ''
    return value


def _extract_rule_substring(text, rule):
    """Extracts text between delimiters defined by 'left&&right' rule (supports chaining and modifiers)."""
    if not rule or not text:
        return text or ''
    raw_rule = str(rule)
    modifiers = []
    if '[' in raw_rule and raw_rule.endswith(']'):
        def _collect_mod(match):
            content = match.group(1)
            if content.startswith(('替换:', '包含:', '不包含:')):
                modifiers.append(content)
                return ''
            return match.group(0)
        raw_rule = re.sub(r'\[([^\[\]]+)\]', _collect_mod, raw_rule)
    if '&&' not in raw_rule:
        return _apply_xbpq_modifiers(text.strip(), modifiers) if modifiers else (text or '')
    parts = raw_rule.split('&&')
    cur = text
    # Pairwise left&&right for 2 parts; for 3+ parts narrow sequentially through each prefix until the final closing token.
    for idx in range(len(parts) - 1):
        left = parts[idx]
        if left:
            pos = cur.find(left)
            if pos == -1:
                return ''
            cur = cur[pos + len(left):]
            if cur.startswith('>') and not left.endswith('>'):
                cur = cur[1:]
    right = parts[-1]
    if right:
        pos = cur.find(right)
        if pos == -1:
            return ''
        cur = cur[:pos]
    cur = cur.strip()
    return _apply_xbpq_modifiers(cur, modifiers) if modifiers else cur


def _split_rule_array(html, rule):
    """Splits HTML into items according to 'left&&right' rule."""
    if not rule or '&&' not in rule or not html:
        return [html] if html else []
    left, _, right = rule.partition('&&')
    items = []
    pos = 0
    while True:
        start = html.find(left, pos)
        if start == -1:
            break
        end = html.find(right, start + len(left))
        if end == -1:
            items.append(html[start:])
            break
        items.append(html[start:end + len(right)])
        pos = end + len(right)
    return items


def _decode_obfuscated_url_candidate(raw_u, enc=0, base_url=''):
    u = str(raw_u or '').strip()
    if not u:
        return ''
    if enc == 1:
        u = urllib.parse.unquote(u)
    elif enc == 2:
        try:
            padded = u + '=' * ((4 - len(u) % 4) % 4)
            u = urllib.parse.unquote(base64.b64decode(padded).decode('utf-8', errors='ignore'))
        except Exception:
            pass
    elif enc == 3:
        for candidate in (u, u[::-1]):
            try:
                padded = candidate + '=' * ((4 - len(candidate) % 4) % 4)
                step1 = base64.b64decode(padded).decode('utf-8', errors='ignore').strip()
                if step1.startswith(('aHR0cHM6Ly', 'aHR0cDovL')):
                    p2 = step1 + '=' * ((4 - len(step1) % 4) % 4)
                    step1 = base64.b64decode(p2).decode('utf-8', errors='ignore').strip()
                dec = urllib.parse.unquote(step1)
                if dec.startswith(('http://', 'https://', '//', '/')):
                    u = dec
                    break
            except Exception:
                pass
    if u.startswith(('aHR0cHM6Ly', 'aHR0cDovL')) and re.fullmatch(r'[A-Za-z0-9+/=_-]{16,4096}', u):
        try:
            padded = u + '=' * ((4 - len(u) % 4) % 4)
            u = base64.b64decode(padded).decode('utf-8', errors='ignore').strip()
        except Exception:
            pass
    u = re.sub(r'(?i)&(?:amp|#0*38|#x0*26);', '&', u.replace('\\/', '/').replace('\\u002f', '/').replace('\\u002F', '/')).strip()
    if u.startswith('//'):
        u = 'https:' + u
    elif u.startswith('/') and base_url:
        parts = urllib.parse.urlsplit(base_url)
        if parts.scheme and parts.netloc:
            u = f'{parts.scheme}://{parts.netloc}{u}'
    return u


def _extract_stream_from_html(html, base_url='', allow_unscoped=False):
    """Extracts a direct .m3u8/.mp4/.flv/.mpd stream URL from HTML or MacCMS/JS player configs."""
    if not isinstance(html, str) or not html:
        return ''
    # 1. Check MacCMS player_aaaa / player_data / MacPlayerConfig / player_xxxx JSON blocks (supports encrypt=0, 1, 2, 3)
    for pattern in (r'player_aaaa\s*=\s*(\{.*?\})\s*</script>',
                    r'player_aaaa\s*=\s*(\{[^\n;]+\})',
                    r'player_data\s*=\s*(\{[^\n;]+\})',
                    r'MacPlayerConfig\s*=\s*(\{[^\n;]+\})',
                    r'player_[a-zA-Z0-9_]+\s*=\s*(\{[^\n;]+\})',
                    r'(?:videoInfo|playInfo|cms_player)\s*=\s*(\{[^\n;]+\})'):
        for m in re.finditer(pattern, html, re.I | re.S):
            raw_json = m.group(1).strip()
            try:
                cfg = json.loads(raw_json)
            except Exception:
                continue
            if not isinstance(cfg, dict):
                continue
            raw_u = str(cfg.get('url') or cfg.get('playUrl') or cfg.get('videoUrl') or '').strip()
            if not raw_u:
                continue
            enc = cfg.get('encrypt', 0)
            try:
                enc = int(enc)
            except Exception:
                enc = 0
            u = _decode_obfuscated_url_candidate(raw_u, enc=enc, base_url=base_url)
            if u.startswith(('http://', 'https://')) and any(tok in u.lower() for tok in ('.m3u8', '.mp4', '.flv', '.mpd', '.m4v', '.mov', '.mkv', '/hls/', 'type=m3u8', 'format=m3u8')):
                return u

    # An arbitrary URL elsewhere in a page may be an ad, trailer or another
    # title. Host playback accepts player-bound config only. Broad extraction
    # remains available to an explicit source adapter that owns those rules.
    if not allow_unscoped:
        return ''

    # 2. Check inline atob("...") / Base64.decode("...") / base64-encoded aHR0c... URLs
    for m_b64 in re.finditer(r'(?:atob|Base64\.decode)\(\s*["\']([A-Za-z0-9+/=_-]{20,2048})["\']\s*\)|["\']((?:aHR0cHM6Ly|aHR0cDovL)[A-Za-z0-9+/=_-]{16,2048})["\']', html):
        b64_token = m_b64.group(1) or m_b64.group(2)
        u = _decode_obfuscated_url_candidate(b64_token, enc=2, base_url=base_url)
        if u.startswith(('http://', 'https://')) and any(tok in u.lower() for tok in ('.m3u8', '.mp4', '.flv', '.mpd', '.m4v', '.mov')):
            return u

    # 3. Check unescaped direct stream URLs in HTML/JS
    unescaped = html.replace('\\/', '/').replace('\\u002f', '/').replace('\\u002F', '/')
    m_direct = re.search(r'https?://[^\s"\'<>\\]+?\.(?:m3u8|mp4|flv|mpd|m4v|mov|mkv)(?:[?#][^\s"\'<>\\]*)?', unescaped, re.I)
    if m_direct:
        return re.sub(r'(?i)&(?:amp|#0*38|#x0*26);', '&', m_direct.group(0))

    # 3. Check protocol-relative //domain/path.m3u8
    m_proto = re.search(r'//([a-zA-Z0-9.-]+\.[a-zA-Z]{2,}/[^\s"\'<>\\]+?\.(?:m3u8|mp4)(?:[?#][^\s"\'<>\\]*)?)', unescaped, re.I)
    if m_proto:
        return 'https://' + m_proto.group(1)

    # 4. Check root-relative /path/to/index.m3u8 when base_url is known
    if base_url:
        m_rel = re.search(r'["\'](/[^"\'\s<>\\]+?\.(?:m3u8|mp4)(?:[?#][^"\'\s<>\\]*)?)["\']', unescaped, re.I)
        if m_rel:
            parts = urllib.parse.urlsplit(base_url)
            if parts.scheme and parts.netloc:
                return f'{parts.scheme}://{parts.netloc}{m_rel.group(1)}'
    return ''


VIP_VIDEO_DOMAINS = (
    'youku.com', 'qq.com', 'iqiyi.com', 'qiyi.com',
    'mgtv.com', 'imgo.tv', 'bilibili.com', 'b23.tv',
    'sohu.com', 'le.com', 'letv.com', '1905.com', 'pptv.com',
)


def unwrap_vip_watch_url(url):
    """Unwraps parser/wrapper query parameters (?url=https://...) if present."""
    u = str(url or '').strip()
    if not u.startswith(('http://', 'https://')):
        return u
    try:
        qs = urllib.parse.parse_qs(urllib.parse.urlsplit(u).query)
        for qk in ('url', 'v', 'vid', 'src', 'target', 'link'):
            cand_u = (qs.get(qk) or [''])[0].strip()
            if cand_u.startswith(('http://', 'https://')):
                return cand_u
    except Exception:
        pass
    return u


def is_vip_watch_url(url):
    """Returns True if url (or its unwrapped target) points to a commercial video platform page."""
    u = unwrap_vip_watch_url(url).lower()
    if not u.startswith(('http://', 'https://')):
        return False
    path = urllib.parse.urlsplit(u).path.lower()
    if any(path.endswith(ext) for ext in ('.m3u8', '.mp4', '.flv', '.mpd', '.ts')):
        return False
    return any(dom in u for dom in VIP_VIDEO_DOMAINS)


def vip_platform_referer(url, flag=''):
    """Returns the canonical platform Referer header for Youku/QQ/iQIYI/MGTV/Bili URLs."""
    low = (unwrap_vip_watch_url(url) + ' ' + str(flag or '')).lower()
    if 'youku' in low or '优酷' in low:
        return 'https://v.youku.com/'
    if 'qq.com' in low or 'qqlive' in low or 'tencent' in low or '腾讯' in low or low.strip() == 'qq':
        return 'https://v.qq.com/'
    if 'iqiyi' in low or 'qiyi' in low or '爱奇艺' in low or '奇艺' in low:
        return 'https://www.iqiyi.com/'
    if 'mgtv' in low or 'imgo' in low or 'hunantv' in low or '芒果' in low:
        return 'https://www.mgtv.com/'
    if 'bilibili' in low or 'b23.tv' in low or '哔哩' in low or 'bili' in low:
        return 'https://www.bilibili.com/'
    if 'sohu' in low or '搜狐' in low:
        return 'https://tv.sohu.com/'
    if 'le.com' in low or 'letv' in low or '乐视' in low:
        return 'https://www.le.com/'
    if '1905.com' in low:
        return 'https://www.1905.com/'
    if 'pptv' in low:
        return 'https://v.pptv.com/'
    return ''


def extract_title_from_vip_url(url):
    """Best-effort title and episode extraction from a commercial video webpage (Youku/QQ/iQiyi/MGTV/Bili)."""
    u = unwrap_vip_watch_url(url)
    low_u = u.lower()
    if not u.startswith(('http://', 'https://')) or any(tok in low_u for tok in ('.test', '.example', '.invalid', 'fixture')):
        return '', ''
    try:
        headers = {
            'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        }
        ref = vip_platform_referer(u)
        if ref:
            headers['Referer'] = ref
        resp = requests.get(u, headers=headers, timeout=4)
        html = resp.text or ''
        raw_title = ''
        for pat in (
            r'<meta[^>]+property=["\']og:title["\'][^>]+content=["\']([^"\']+)["\']',
            r'<meta[^>]+content=["\']([^"\']+)["\'][^>]+property=["\']og:title["\']',
            r'<meta[^>]+name=["\']irTitle["\'][^>]+content=["\']([^"\']+)["\']',
            r'<title[^>]*>([^<]+)</title>',
        ):
            m = re.search(pat, html, re.I)
            if m and m.group(1).strip():
                raw_title = m.group(1).strip()
                break
        if not raw_title:
            return '', ''
        ep_match = re.search(r'第\s*(\d+)\s*[集期话]', raw_title)
        ep_name = f'第{int(ep_match.group(1))}集' if ep_match else ''
        book_m = re.search(r'《([^《》]{1,60})》', raw_title)
        if book_m:
            clean_t = book_m.group(1).strip()
        else:
            clean_t = re.split(r'[-_—|｜]|在线观看|高清完整版|全集|正片|优酷|腾讯视频|爱奇艺|芒果TV|哔哩哔哩', raw_title)[0].strip()
            clean_t = re.sub(r'^[《【\[]+|[》】\]]+$', '', clean_t).strip()
        ep_tail = re.search(r'(?:第\s*(\d+)\s*[集期话]|\s+(\d{1,3}))$', clean_t)
        if ep_tail:
            num = ep_tail.group(1) or ep_tail.group(2)
            if not ep_name:
                ep_name = f'第{int(num)}集'
            clean_t = clean_t[:ep_tail.start()].strip()
        clean_t = re.sub(r'^[《【\[]+|[》】\]]+$', '', clean_t).strip()
        return clean_t, ep_name
    except Exception:
        return '', ''


def resolve_maccms_stream_by_title(title, episode_index=0, episode_name='', *, allow_public=False):
    """Resolves a direct .m3u8/.mp4 stream from public MacCMS APIs by VOD title and episode."""
    if not allow_public:
        return ''
    clean_title = re.sub(r'<[^>]+>', '', str(title or '')).strip()
    clean_title = re.sub(r'^[《【\[]|[》】\]]$', '', clean_title).strip()
    if not clean_title or clean_title in ('影片', '未知', '影视播放'):
        return ''
    if re.fullmatch(r'[A-Za-z0-9_-]{8,64}', clean_title) and any(c.isdigit() for c in clean_title):
        return ''
    stripped = re.sub(r'[\(\[（【《].*?[\)\]）】》]', '', clean_title).strip()
    no_space = re.sub(r'\s+', '', stripped or clean_title).strip()
    no_season = re.sub(r'\s*第[一二三四五六七八九十百零0-9]+[季部期篇章].*$', '', stripped or clean_title).strip()
    short_kw = re.split(r'[\s:：·\-—_]+', stripped or clean_title)[0].strip()
    search_keywords = []
    for cand_kw in (no_space, clean_title, stripped, no_season, short_kw):
        if len(cand_kw) >= 2 and cand_kw not in search_keywords:
            search_keywords.append(cand_kw)

    cms_hosts = (
        'https://caiji.dyttzyapi.com/api.php/provide/vod/',
        'https://bfzyapi.com/api.php/provide/vod/',
        'https://360zy.com/api.php/provide/vod/',
        'https://api.ffzyapi.com/api.php/provide/vod/',
        'https://suoniapi.com/api.php/provide/vod/',
        'https://ikunzyapi.com/api.php/provide/vod/',
        'https://jszyapi.com/api.php/provide/vod/',
        'https://cj.lziapi.com/api.php/provide/vod/',
    )
    headers = {
        'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148',
        'Accept': 'application/json, text/plain, */*',
    }
    try:
        ep_idx = max(0, int(episode_index or 0))
    except (TypeError, ValueError):
        ep_idx = 0
    ep_num_match = re.search(r'(\d+)', str(episode_name or ''))
    target_num = int(ep_num_match.group(1)) if ep_num_match else None

    norm_clean = re.sub(r'\s+', '', clean_title)
    norm_stripped = re.sub(r'\s+', '', stripped)
    def score_item(item):
        name = str(item.get('vod_name') or '').strip()
        norm_name = re.sub(r'\s+', '', name)
        if name == clean_title or name == stripped or (norm_clean and norm_name == norm_clean) or (norm_stripped and norm_name == norm_stripped):
            return 0
        if clean_title in name or name in clean_title or (norm_clean and (norm_clean in norm_name or norm_name in norm_clean)):
            return 1
        return 2

    def pick_from_rows(rows, allow_dead_cdn=False):
        if not isinstance(rows, list) or not rows:
            return ''
        for item in sorted((r for r in rows if isinstance(r, dict)), key=score_item):
            play_url_raw = str(item.get('vod_play_url') or '')
            if not play_url_raw:
                continue
            for group in play_url_raw.split('$$$'):
                m3u8_eps = []
                for ep in group.split('#'):
                    if not ep:
                        continue
                    label, sep, u = ep.partition('$')
                    cand_url = (u if sep else label).strip().replace('\\/', '/')
                    cand_name = (label if sep else '').strip()
                    low_cu = cand_url.lower()
                    if cand_url.startswith(('http://', 'https://')) and any(
                        tok in low_cu for tok in ('.m3u8', '.mp4')
                    ):
                        if not allow_dead_cdn and any(dead in low_cu for dead in ('lzcdn', 'lzfile', 'lfthirtytwo')):
                            continue
                        m3u8_eps.append((cand_name, cand_url))
                if not m3u8_eps:
                    continue
                if episode_name:
                    for cname, curl in m3u8_eps:
                        if cname == episode_name:
                            return curl
                if target_num is not None:
                    for cname, curl in m3u8_eps:
                        m_num = re.search(r'(\d+)', cname)
                        if m_num and int(m_num.group(1)) == target_num:
                            return curl
                    if 1 <= target_num <= len(m3u8_eps):
                        return m3u8_eps[target_num - 1][1]
                if ep_idx < len(m3u8_eps):
                    return m3u8_eps[ep_idx][1]
                return m3u8_eps[0][1]
        return ''

    import concurrent.futures
    now_ts = time.time()
    for kw in search_keywords[:3]:
        with _MACCMS_CACHE_LOCK:
            cached_entry = _MACCMS_ROWS_CACHE.get(kw)
        if cached_entry and now_ts - cached_entry[0] < 600:
            chosen = pick_from_rows(cached_entry[1], allow_dead_cdn=False)
            if chosen:
                return chosen

    fallback_rows = []
    for kw in search_keywords[:3]:
        def fetch_host(host_url):
            try:
                resp = requests.get(host_url, params={'ac': 'detail', 'wd': kw}, headers=headers, timeout=3.8)
                data = json.loads(resp.text)
                rows = data.get('list') if isinstance(data, dict) else None
                if isinstance(rows, list) and rows:
                    return rows
            except Exception:
                pass
            return []

        pool = concurrent.futures.ThreadPoolExecutor(max_workers=4)
        try:
            futures = [pool.submit(fetch_host, h) for h in cms_hosts]
            collected_for_kw = []
            try:
                for fut in concurrent.futures.as_completed(futures, timeout=4.2):
                    try:
                        rows = fut.result(timeout=0.1)
                    except Exception:
                        rows = []
                    if rows:
                        collected_for_kw.extend(rows)
                        chosen = pick_from_rows(rows, allow_dead_cdn=False)
                        if chosen:
                            with _MACCMS_CACHE_LOCK:
                                if len(_MACCMS_ROWS_CACHE) >= 64:
                                    _MACCMS_ROWS_CACHE.pop(next(iter(_MACCMS_ROWS_CACHE)), None)
                                _MACCMS_ROWS_CACHE[kw] = (time.time(), list(collected_for_kw))
                            return chosen
                        fallback_rows.extend(rows)
            except Exception:
                pass
            if collected_for_kw:
                with _MACCMS_CACHE_LOCK:
                    if len(_MACCMS_ROWS_CACHE) >= 64:
                        _MACCMS_ROWS_CACHE.pop(next(iter(_MACCMS_ROWS_CACHE)), None)
                    _MACCMS_ROWS_CACHE[kw] = (time.time(), list(collected_for_kw))
        finally:
            try:
                pool.shutdown(wait=False, cancel_futures=True)
            except TypeError:
                pool.shutdown(wait=False)
    if fallback_rows:
        return pick_from_rows(fallback_rows, allow_dead_cdn=True)
    return ''


BUILTIN_VIP_JSON_PARSERS = (
    ('https://zy.qiaoji8.com/neibu.php?url=', {'User-Agent': 'okhttp/4.9.1'}),
    ('https://zy.qiaoji8.com/gouzi.php?url=', {'User-Agent': 'okhttp/4.9.1'}),
    ('https://zy.qiaoji8.com/xiafan.php?url=', {'User-Agent': 'okhttp/4.9.1'}),
)


def resolve_vip_url_via_parsers(url, flag='', headers=None, *, allow_public=False):
    """Attempts to resolve a Youku/QQ/iQIYI/MGTV watch URL via built-in JSON/HTML parser endpoints."""
    if not allow_public:
        return "", {}
    target = unwrap_vip_watch_url(url)
    low = target.lower()
    if not target.startswith(('http://', 'https://')) or any(tok in low for tok in ('.test', '.example', '.invalid', 'fixture', '127.0.0.1', 'localhost')):
        return '', {}
    encoded = urllib.parse.quote(target, safe='')
    base_hdrs = dict(headers or {}) if isinstance(headers, dict) else {}
    ref = vip_platform_referer(target, flag)
    if ref and 'Referer' not in base_hdrs:
        base_hdrs['Referer'] = ref
    for prefix, req_hdrs in BUILTIN_VIP_JSON_PARSERS:
        probe_url = prefix + encoded
        try:
            resp = requests.get(probe_url, headers=req_hdrs, timeout=3.2)
            if not (200 <= resp.status_code < 300):
                continue
            text = (resp.text or '').strip()
            if not text:
                continue
            try:
                data = json.loads(text)
            except Exception:
                data = None
            cand = ''
            out_hdrs = dict(base_hdrs)
            if isinstance(data, dict):
                raw_u = data.get('url') or data.get('playUrl') or data.get('vurl') or (data.get('data') or {}).get('url') if isinstance(data.get('data'), dict) else (data.get('url') or data.get('playUrl'))
                if isinstance(raw_u, str) and raw_u.strip():
                    cand = raw_u.strip().replace('\\/', '/')
                h_obj = data.get('header') or data.get('headers')
                if isinstance(h_obj, dict):
                    for hk, hv in h_obj.items():
                        if isinstance(hk, str) and isinstance(hv, str) and hk.strip() and hv.strip():
                            out_hdrs[hk.strip()] = hv.strip()
            if not cand:
                cand = _extract_stream_from_html(text, base_url=probe_url)
            if cand and cand.startswith(('http://', 'https://')):
                cand_low = cand.lower()
                if any(tok in cand_low for tok in ('.m3u8', '.mp4', '.flv', '.mpd')) and not any(dead in cand_low for dead in ('lzcdn', 'lzfile', 'lfthirtytwo')):
                    return cand, out_hdrs
        except Exception:
            continue
    return '', {}


def resolve_vip_watch_url(url, title='', episode_index=0, episode_name='', flag='', headers=None, *, allow_public=False):
    """Resolves commercial video watch pages (Youku, Tencent, iQIYI, MangoTV) to direct in-app streams."""
    if not allow_public:
        return '', {}
    target = unwrap_vip_watch_url(url)
    low = target.lower()
    if not target.startswith(('http://', 'https://')) or any(tok in low for tok in ('.test', '.example', '.invalid', 'fixture')):
        return '', {}
    out_hdrs = dict(headers or {}) if isinstance(headers, dict) else {}
    ref = vip_platform_referer(target, flag)
    if ref and 'Referer' not in out_hdrs:
        out_hdrs['Referer'] = ref
    eff_title = str(title or '').strip()
    eff_ep_name = str(episode_name or '').strip()
    if not eff_title and is_vip_watch_url(target):
        eff_title, page_ep = extract_title_from_vip_url(target)
        if not eff_ep_name and page_ep:
            eff_ep_name = page_ep
    if eff_title:
        rescued = resolve_maccms_stream_by_title(eff_title, episode_index=episode_index, episode_name=eff_ep_name, allow_public=True)
        if rescued and rescued.startswith(('http://', 'https://')):
            return rescued, out_hdrs
    if is_vip_watch_url(target) or target != str(url or '').strip():
        parsed_stream, parsed_hdrs = resolve_vip_url_via_parsers(target, flag=flag, headers=out_hdrs, allow_public=True)
        if parsed_stream:
            return parsed_stream, parsed_hdrs
    return '', {}


def _first_valid_http_url(candidate, allow_txt=True):
    """Extracts the first valid http/https URL from a string, comma-separated list, dict, or array."""
    if isinstance(candidate, list):
        for item in candidate:
            u = _first_valid_http_url(item, allow_txt=allow_txt)
            if u:
                return u
        return ''
    if isinstance(candidate, dict):
        return _first_valid_http_url([candidate.get('url'), candidate.get('host'), candidate.get('site'), candidate.get('domain'), candidate.get('domains')], allow_txt=allow_txt)
    if not isinstance(candidate, str):
        return ''
    raw = candidate.strip()
    if not raw:
        return ''
    if raw.lower().startswith('7lj763gg'):
        dec_q = _decode_qiaoji_7lj763gg(raw)
        if dec_q:
            raw = dec_q
    if raw.startswith(('{', '[')):
        try:
            return _first_valid_http_url(json.loads(raw), allow_txt=allow_txt)
        except Exception:
            pass
    if 'http://' not in raw.lower() and 'https://' not in raw.lower() and 16 <= len(raw) <= 4096:
        try:
            padded = raw + '=' * ((4 - len(raw) % 4) % 4)
            dec = base64.b64decode(padded).decode('utf-8', errors='ignore').strip()
            if 'http://' in dec.lower() or 'https://' in dec.lower():
                raw = dec
        except Exception:
            pass
    for part in re.split(r"""[,;|\s\r\n"'<>\[\]()]+""", raw):
        part = part.strip().rstrip('/')
        if not part.startswith(('http://', 'https://')):
            continue
        low = part.lower()
        if not allow_txt and low.endswith('.txt'):
            continue
        for suffix in ('/static/js/playerconfig.js', '/api.php/app', '/api.php/provide/vod', '/api.php/v1.vod', '/app/bn/v2', '/app/bn', '/webcloud/relay.php?url='):
            if low.endswith(suffix):
                part = part[:-len(suffix)].rstrip('/')
                break
        if part:
            return part
    return ''


# =====================================================================
# L2: XBPQ / XYQHiker Rule Engine (小白盘取 / 海阔规则抓取引擎)
# =====================================================================
def _direct_episode_url(url):
    # Keep legacy provider hints on extensionless signed endpoints. Sending
    # those URLs to the page reader could download the entire stream.
    return is_direct_media_url(url) or (
        url.startswith(('http://', 'https://')) and
        any(token in url.lower() for token in ('.m3u8', '.mp4', '.flv', '.mpd')))


class XBPQEngine:
    def __init__(self, ext_config):
        self.raw_ext = ext_config
        self.config = {}
        self.remote_ext_url = ''
        if isinstance(ext_config, dict):
            self.config = dict(ext_config)
        elif isinstance(ext_config, str):
            s = ext_config.strip()
            if s.startswith('{'):
                try:
                    self.config = json.loads(s)
                except Exception:
                    self.config = {}
            elif s.startswith(('http://', 'https://')):
                self.remote_ext_url = s
        self.session = requests.Session()
        self.headers = {
            'User-Agent': self.config.get('ua') or self.config.get('User-Agent') or
                          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1',
            'Referer': self.config.get('Referer') or self.config.get('referer') or '',
        }
        self._apply_config_headers()

    def _apply_config_headers(self):
        raw_hdr = self.config.get('请求头') or self.config.get('头部集合') or ''
        if isinstance(raw_hdr, dict):
            for k, v in raw_hdr.items():
                if k and v is not None:
                    self.headers[str(k)] = str(v)
        elif isinstance(raw_hdr, str) and raw_hdr.strip():
            for entry in raw_hdr.split('#'):
                if '$' in entry:
                    hk, _, hv = entry.partition('$')
                    hk, hv = hk.strip(), hv.strip()
                    if hv == 'MOBILE_UA':
                        hv = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1'
                    elif hv == 'PC_UA':
                        hv = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
                    if hk:
                        self.headers[hk] = hv
        cookie_val = self.config.get('cookie') or self.config.get('Cookie') or ''
        if cookie_val:
            self.headers['Cookie'] = str(cookie_val)

    def _ensure_remote_config(self):
        if self.config or not self.remote_ext_url:
            return
        cached = _EXT_CACHE.get(self.remote_ext_url)
        if isinstance(cached, dict):
            self.config = dict(cached)
            self._apply_config_headers()
            return
        try:
            resp = self.session.get(self.remote_ext_url, headers=self.headers, timeout=8)
            parsed = json.loads(resp.text)
            if isinstance(parsed, dict):
                _EXT_CACHE[self.remote_ext_url] = parsed
                self.config = dict(parsed)
                self._apply_config_headers()
        except Exception:
            pass

    def _get(self, url):
        try:
            is_post = False
            post_data = None
            target = str(url or '')
            if ';post' in target:
                base, _, tail = target.partition(';post')
                target = base.strip()
                is_post = True
                if '?' in target and not tail.strip():
                    target_base, _, query_s = target.partition('?')
                    target = target_base
                    post_data = dict(urllib.parse.parse_qsl(query_s))
            if is_post:
                resp = self.session.post(target, data=post_data or {}, headers=self.headers, timeout=10)
            else:
                resp = self.session.get(target, headers=self.headers, timeout=10)
            resp.encoding = self.config.get('编码') or resp.apparent_encoding or 'utf-8'
            return resp.text
        except Exception:
            return ''

    def homeContent(self, filter=True):
        self._ensure_remote_config()
        classes = []
        raw_cats = self.config.get('分类') or self.config.get('class_name') or ''
        raw_urls = self.config.get('class_url') or ''
        if raw_cats and '$' in raw_cats:
            for item in raw_cats.split('#'):
                if '$' in item:
                    name, _, tid = item.partition('$')
                    classes.append({'type_id': tid.strip(), 'type_name': name.strip()})
        elif raw_cats and raw_urls:
            names = [n.strip() for n in raw_cats.split('&') if n.strip()]
            tids = [t.strip() for t in raw_urls.split('&') if t.strip()]
            for n, t in zip(names, tids):
                classes.append({'type_id': t, 'type_name': n})
        first_tid = classes[0]['type_id'] if classes else '1'
        first_items = self.categoryContent(first_tid, '1', filter, {}).get('list', [])
        return {'class': classes, 'list': first_items}

    def categoryContent(self, tid, pg, filter, extend):
        self._ensure_remote_config()
        url_tpl = self.config.get('分类url') or self.config.get('url') or ''
        if not url_tpl:
            return {'list': []}
        url = (url_tpl.replace('{cateId}', str(tid))
                      .replace('{catePg}', str(pg))
                      .replace('{pg}', str(pg))
                      .replace('fyclass', str(tid))
                      .replace('fypage', str(pg)))
        if isinstance(extend, dict):
            for fk, fv in extend.items():
                if fv is not None:
                    url = url.replace('{' + str(fk) + '}', urllib.parse.quote(str(fv)))
        # Clean unreplaced XBPQ filter placeholders like {area}, {year}, {by}
        url = re.sub(r'\{[a-zA-Z0-9_]+\}', '', url)
        html = self._get(url)
        if not html:
            return {'list': []}

        sub_rule = self.config.get('分类二次截取') or self.config.get('二次截取')
        if sub_rule:
            html = _extract_rule_substring(html, sub_rule)

        arr_rule = self.config.get('分类数组') or self.config.get('数组') or '<li&&</li>'
        items_html = _split_rule_array(html, arr_rule)

        title_rule = self.config.get('分类标题') or self.config.get('标题') or 'title="&&"'
        img_rule = self.config.get('分类图片') or self.config.get('图片') or 'src="&&"'
        desc_rule = self.config.get('分类副标题') or self.config.get('副标题') or ''
        link_rule = self.config.get('分类链接') or self.config.get('链接') or 'href="&&"'
        link_prefix = self.config.get('链接前缀') or ''
        link_suffix = self.config.get('链接后缀') or ''

        result = []
        for chunk in items_html[:40]:
            title = _extract_rule_substring(chunk, title_rule)
            link = _extract_rule_substring(chunk, link_rule)
            if not title or not link:
                continue
            link = f"{link_prefix}{link}{link_suffix}"
            pic = _extract_rule_substring(chunk, img_rule)
            if pic.startswith('//'):
                pic = 'https:' + pic
            elif pic.startswith('/'):
                parsed_base = urllib.parse.urlsplit(url)
                pic = f"{parsed_base.scheme}://{parsed_base.netloc}{pic}"
            remark = _extract_rule_substring(chunk, desc_rule) if desc_rule else ''
            if link.startswith('/'):
                parsed_base = urllib.parse.urlsplit(url)
                link = f"{parsed_base.scheme}://{parsed_base.netloc}{link}"
            result.append({
                'vod_id': link,
                'vod_name': title,
                'vod_pic': pic,
                'vod_remarks': remark,
            })
        page_num = int(pg)
        return {'list': result, 'page': page_num, 'pagecount': page_num + (1 if len(result) >= 12 else 0)}

    def detailContent(self, ids):
        self._ensure_remote_config()
        if not ids:
            return {'list': []}
        detail_url = str(ids[0])
        html = self._get(detail_url)
        if not html:
            return {'list': [{'vod_id': detail_url, 'vod_name': '影片', 'vod_play_url': ''}]}

        title = _extract_rule_substring(html, self.config.get('影片标题') or self.config.get('标题') or '<h1&&</h1>') or '影片'
        pic = _extract_rule_substring(html, self.config.get('影片图片') or self.config.get('图片') or '<img src="&&"') or ''
        desc = _extract_rule_substring(html, self.config.get('影片简介') or self.config.get('简介') or '<p&&</p>') or ''

        line_rule = self.config.get('线路数组') or ''
        line_name_rule = self.config.get('线路标题') or '>&&<'
        ep_arr_rule = self.config.get('播放数组') or '<ul&&</ul>'
        ep_item_rule = self.config.get('播放列表') or '<a&&/a>'
        ep_name_rule = self.config.get('播放标题') or '>&&<'
        ep_url_rule = self.config.get('播放链接') or 'href="&&"'
        play_prefix = self.config.get('播放链接前缀') or ''
        play_suffix = self.config.get('播放链接后缀') or ''

        line_names = []
        if line_rule:
            for l_chunk in _split_rule_array(html, line_rule):
                n = _extract_rule_substring(l_chunk, line_name_rule)
                if n:
                    line_names.append(n)
        if not line_names:
            line_names = ['默认线路']

        play_blocks = _split_rule_array(html, ep_arr_rule) if ep_arr_rule else [html]
        from_parts = []
        url_parts = []

        for idx, block in enumerate(play_blocks[:max(1, len(line_names))]):
            lname = line_names[idx] if idx < len(line_names) else f'线路{idx+1}'
            episodes = []
            for ep_chunk in _split_rule_array(block, ep_item_rule):
                ep_name = _extract_rule_substring(ep_chunk, ep_name_rule)
                ep_url = _extract_rule_substring(ep_chunk, ep_url_rule)
                if ep_name and ep_url:
                    ep_url = f"{play_prefix}{ep_url}{play_suffix}"
                    if ep_url.startswith('/'):
                        parsed_base = urllib.parse.urlsplit(detail_url)
                        ep_url = f"{parsed_base.scheme}://{parsed_base.netloc}{ep_url}"
                    episodes.append(f"{ep_name}${ep_url}")
            if episodes:
                from_parts.append(lname)
                url_parts.append('#'.join(episodes))

        vod_play_from = '$$$'.join(from_parts) if from_parts else '播放'
        vod_play_url = '$$$'.join(url_parts) if url_parts else ''

        return {'list': [{
            'vod_id': detail_url,
            'vod_name': title,
            'vod_pic': pic,
            'vod_content': desc,
            'vod_play_from': vod_play_from,
            'vod_play_url': vod_play_url,
        }]}

    def searchContent(self, key, quick, pg='1'):
        self._ensure_remote_config()
        search_url = self.config.get('搜索url') or self.config.get('search_url') or ''
        if not search_url:
            return {'list': []}
        url = (search_url.replace('{wd}', urllib.parse.quote(str(key)))
                         .replace('{pg}', str(pg))
                         .replace('**', urllib.parse.quote(str(key)))
                         .replace('fypage', str(pg)))
        html = self._get(url)
        sub_rule = self.config.get('搜索二次截取') or self.config.get('分类二次截取')
        if sub_rule:
            html = _extract_rule_substring(html, sub_rule)
        arr_rule = self.config.get('搜索数组') or self.config.get('分类数组') or self.config.get('数组') or '<li&&</li>'
        items_html = _split_rule_array(html, arr_rule)
        title_rule = self.config.get('搜索标题') or self.config.get('分类标题') or self.config.get('标题') or 'title="&&"'
        link_rule = self.config.get('搜索链接') or self.config.get('分类链接') or self.config.get('链接') or 'href="&&"'
        img_rule = self.config.get('搜索图片') or self.config.get('分类图片') or self.config.get('图片') or 'src="&&"'

        results = []
        for chunk in items_html[:24]:
            title = _extract_rule_substring(chunk, title_rule)
            link = _extract_rule_substring(chunk, link_rule)
            if title and link:
                pic = _extract_rule_substring(chunk, img_rule)
                if link.startswith('/'):
                    parsed_base = urllib.parse.urlsplit(url)
                    link = f"{parsed_base.scheme}://{parsed_base.netloc}{link}"
                results.append({'vod_id': link, 'vod_name': title, 'vod_pic': pic})
        return {'list': results}

    def playerContent(self, flag, id, vipFlags):
        self._ensure_remote_config()
        raw_id = str(id or '').strip()
        is_direct = _direct_episode_url(raw_id)
        if not is_direct and raw_id.startswith(('http://', 'https://')):
            if is_vip_watch_url(raw_id):
                vip_stream, vip_hdrs = resolve_vip_watch_url(raw_id, flag=flag, headers=self.headers)
                if vip_stream:
                    return {'parse': 0, 'jx': 0, 'url': vip_stream, 'header': vip_hdrs or self.headers}
            # Try sniffing player_aaaa (encrypt=0/1/2) or direct stream from the episode page
            html = self._get(raw_id)
            if html:
                found_url = _extract_stream_from_html(html, base_url=raw_id)
                if found_url:
                    return {'parse': 0, 'url': found_url, 'header': self.headers}
        return {'parse': 0 if is_direct else 1, 'url': raw_id, 'header': self.headers}


# =====================================================================
# L2: App Video CMS Engine (AppYsV2, AppDrama, AppGet, AppRJ, etc.)
# =====================================================================
class AppVideoEngine:
    def __init__(self, api_type, ext_config):
        self.api_type = str(api_type or '')
        if isinstance(ext_config, str):
            s = ext_config.strip()
            if s.lower().startswith('7lj763gg'):
                s = _decode_qiaoji_7lj763gg(s) or s
            if s.startswith('{'):
                try:
                    self.config = json.loads(s)
                except Exception:
                    self.config = {'url': _first_valid_http_url(s)}
            elif '|' in s and s.lower().startswith(('http://', 'https://')):
                parts = [p.strip() for p in s.split('|')]
                self.config = {'url': _first_valid_http_url(parts[0])}
                if len(parts) >= 2 and len(parts[1]) in (16, 24, 32):
                    self.config['dataKey'] = parts[1]
                    self.config['dataIv'] = parts[2] if (len(parts) >= 3 and len(parts[2]) in (16, 24, 32)) else parts[1]
            else:
                self.config = {'url': _first_valid_http_url(s)}
        elif isinstance(ext_config, dict):
            self.config = dict(ext_config)
        else:
            self.config = {}

        low_api = self.api_type.lower()
        if low_api.startswith('com.github.catvod.spider.'):
            low_api = 'csp_' + low_api.split('.')[-1].lower()
        self._is_yqk = 'appyqk' in low_api or low_api in ('yqk', 'csp_yqk')
        if not self.config.get('url') and low_api in _BUILTIN_CSP_SITE_DEFAULTS:
            builtin_def = _BUILTIN_CSP_SITE_DEFAULTS[low_api]
            for bk, bv in builtin_def.items():
                if not self.config.get(bk):
                    self.config[bk] = bv
        self.base_url = _first_valid_http_url(self.config)
        if not self.base_url and self._is_yqk:
            # This named provider has a concrete protocol, unlike generic App*
            # adapters. Do not infer YQK from text in another site's options.
            self.base_url = 'https://api.yqk3hxe.com'
        if not self.base_url:
            raise ValueError('来源缺少有效站点地址；请配置 url/host/site，不使用默认站点')
        self.key = (self.config.get('dataKey') or self.config.get('siteKey') or '1234567887654321').encode('utf-8')
        self.iv = (self.config.get('dataIv') or self.config.get('listKey') or self.config.get('dataKey') or '1234567887654321').encode('utf-8')
        self.session = requests.Session()
        self.headers = {
            'User-Agent': self.config.get('ua') or 'Mozilla/5.0 (Linux; Android 13; V2049A) AppleWebKit/537.36 Chrome/116.0.0.0 Mobile Safari/537.36',
            'Accept': 'application/json, text/plain, */*',
        }
        self._last_vod_name = ''
        self._preferred_paths = {}

    def _is_test_host(self):
        return any(tok in self.base_url.lower() for tok in ('.test', '.example', '127.0.0.1', 'localhost'))

    def _resolve_txt_mirror_if_needed(self):
        if self.base_url.lower().endswith('.txt'):
            cached = _EXT_CACHE.get(self.base_url)
            if cached:
                self.base_url = cached
                return
            try:
                resp = self.session.get(self.base_url, headers=self.headers, timeout=6)
                resolved = _first_valid_http_url(resp.text, allow_txt=False)
                if resolved:
                    _EXT_CACHE[self.base_url] = resolved
                    self.base_url = resolved
            except Exception:
                pass

    def _decrypt_payload(self, text):
        if not text:
            return {}
        stripped = text.strip()
        if stripped.startswith('{') or stripped.startswith('['):
            try:
                obj = json.loads(stripped)
                if isinstance(obj, dict) and isinstance(obj.get('data'), str) and len(obj['data']) > 24:
                    inner = self._decrypt_raw_string(obj['data'])
                    if inner is not None:
                        obj = dict(obj, data=inner)
                return obj
            except Exception:
                pass
        dec_obj = self._decrypt_raw_string(stripped)
        return dec_obj if isinstance(dec_obj, dict) else {}

    def _decrypt_raw_string(self, cipher_str):
        try:
            raw = base64.b64decode(cipher_str, validate=False)
            dec = _aes_cbc_decrypt(raw, self.key, self.iv)
            if dec:
                return json.loads(dec.decode('utf-8', errors='ignore'))
        except Exception:
            pass
        try:
            raw = bytes.fromhex(cipher_str)
            dec = _aes_cbc_decrypt(raw, self.key, self.iv)
            if dec:
                return json.loads(dec.decode('utf-8', errors='ignore'))
        except Exception:
            pass
        return None

    def _request_json(self, path, params=None, base_override=''):
        self._resolve_txt_mirror_if_needed()
        target_base = base_override or self.base_url
        if not target_base:
            return {}
        sep = '' if path.startswith('/') else '/'
        full_url = f"{target_base}{sep}{path}"
        try:
            resp = self.session.get(full_url, params=params, headers=self.headers, timeout=6)
            return self._decrypt_payload(resp.text)
        except Exception:
            return {}

    def _yqk_post(self, path, params):
        import uuid as _uuid_mod
        app_id = 'e6ddefe09e0349739874563459f56c54'
        sign_key = '6142612b179040c292488e027a12264d'
        body = dict(params or {})
        body['appId'] = app_id
        body['reqDomain'] = 'm.yqk3hxe.com'
        body['udid'] = str(_uuid_mod.uuid4())
        parts = [f"{k}={body[k]}" for k in sorted(body.keys()) if body[k] is not None and body[k] != '' and k != 'sign']
        raw_sign = '&'.join(parts) + ('&' if parts else '') + 'key=' + sign_key
        body['sign'] = hashlib.md5(raw_sign.encode('utf-8')).hexdigest()
        hdrs = {
            'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
            'Origin': 'https://m.yqk3hxe.com',
            'Referer': 'https://m.yqk3hxe.com/',
            'Content-Type': 'application/json;charset=utf-8',
            'Accept': 'application/json, text/plain, */*',
        }
        for host in ('https://api.yqk3hxe.com', 'https://m.yqk3hxe.com'):
            try:
                resp = self.session.post(host + path, json=body, headers=hdrs, timeout=6)
                j = resp.json()
                if isinstance(j, dict) and j.get('data') is not None:
                    return j['data']
            except Exception:
                pass
        return None

    def _yqk_cards(self, rows):
        out = []
        for r in (rows if isinstance(rows, list) else []):
            if not isinstance(r, dict):
                continue
            vid = str(r.get('vodId') or r.get('vod_id') or r.get('id') or '').strip()
            name = str(r.get('vodName') or r.get('vod_name') or r.get('title') or '').strip()
            if not vid or not name:
                continue
            out.append({
                'vod_id': vid,
                'vod_name': name,
                'vod_pic': str(r.get('vodPic') or r.get('coverImg') or r.get('vod_pic') or ''),
                'vod_remarks': str(r.get('unknowRemarks') or r.get('vodRemarks') or r.get('remarks') or ''),
            })
        return out

    def _catalog_request(self, operation, paths, params=None):
        # Remember only the working endpoint for this engine, never its response.
        preferred = self._preferred_paths.get(operation)
        for path in sorted(paths, key=lambda candidate: candidate != preferred):
            data = self._request_json(path, params=params) if params is not None else self._request_json(path)
            if not isinstance(data, dict):
                continue
            rows = data.get('list') or data.get('data')
            if operation == 'home':
                rows = data.get('class') or rows
            if isinstance(rows, dict):
                rows = rows.get('list') or rows.get('typelist' if operation == 'home' else 'videos')
            if not isinstance(rows, list):
                continue
            if operation == 'home':
                usable = any(isinstance(row, dict) and
                             (('type_id' in row and 'type_name' in row) or
                              ('vod_id' in row and 'vod_name' in row)) for row in rows)
            else:
                usable = any(isinstance(row, dict) and ('vod_id' in row or 'id' in row) for row in rows)
            if usable:
                self._preferred_paths[operation] = path
                return data
        return {}

    def homeContent(self, filter=True):
        if self._is_yqk and not self._is_test_host():
            data = self._yqk_post('/v2/api/home/body', {})
            if isinstance(data, dict):
                items = self._yqk_cards(data.get('hotLists') or [])
                for block in (data.get('typeLists') or []):
                    if isinstance(block, dict):
                        items.extend(self._yqk_cards(block.get('vodList') or []))
                if items:
                    return {
                        'class': [
                            {'type_id': '1', 'type_name': '电视剧'},
                            {'type_id': '2', 'type_name': '电影'},
                            {'type_id': '3', 'type_name': '综艺'},
                            {'type_id': '4', 'type_name': '动漫'},
                        ],
                        'list': items,
                    }
        data = self._catalog_request('home', ('api.php/app/nav', 'api.php/app/index_video', 'api.php/v1.vod/types', 'api.php/provide/vod/'))
        classes = []
        items = []
        raw_classes = data.get('class') or data.get('list') or data.get('data') or []
        if isinstance(raw_classes, dict):
            raw_classes = raw_classes.get('list') or raw_classes.get('typelist') or []
        if isinstance(raw_classes, list):
            for row in raw_classes:
                if not isinstance(row, dict):
                    continue
                if 'type_id' in row and 'type_name' in row:
                    classes.append({'type_id': str(row['type_id']), 'type_name': str(row['type_name'])})
                elif raw_classes is not data.get('list') and 'vod_id' in row and 'vod_name' in row:
                    items.append({'vod_id': str(row['vod_id']), 'vod_name': str(row['vod_name']), 'vod_pic': row.get('vod_pic', '')})
        if isinstance(data.get('list'), list):
            for row in data['list']:
                if isinstance(row, dict) and 'vod_id' in row and 'vod_name' in row:
                    items.append({
                        'vod_id': str(row['vod_id']),
                        'vod_name': str(row['vod_name']),
                        'vod_pic': str(row.get('vod_pic') or ''),
                        'vod_remarks': str(row.get('vod_remarks') or ''),
                    })
        if not classes:
            classes = [{'type_id': '1', 'type_name': '电影'}, {'type_id': '2', 'type_name': '电视剧'},
                       {'type_id': '3', 'type_name': '综艺'}, {'type_id': '4', 'type_name': '动漫'}]
        meta_low = f"{self.api_type} {self.config.get('siteName', '')} {self.config.get('categoryHint', '')}".lower()
        is_adult = any(k in meta_low for k in ('adultdj', '2048', '成人', '野果', '橙果', '吃瓜', 'chigua', '海角', 'haijiao', '黑料', 'heiliao', '51cg', '伦理', '福利', '🔞'))
        is_drama = not is_adult and any(k in meta_low for k in ('dj', '短剧', 'duanju', '七猫', '围观', '好看', '喜番'))
        preferred = []
        if (is_adult or is_drama) and len(classes) > 1:
            kw_list = ('福利', '伦理', '写真', '热舞', '短剧', '解说') if is_adult else ('短剧', '爽文', '都市', '女频', '反转', '古装', '脑洞')
            preferred = [c for c in classes if any(kw in str(c.get('type_name', '')) for kw in kw_list)]
            others = [c for c in classes if c not in preferred]
            if preferred:
                classes = preferred + others
        if (preferred or not items) and not self._is_test_host():
            first_tid = classes[0]['type_id'] if classes else '1'
            items = self.categoryContent(first_tid, '1', filter, {}).get('list') or items
        return {'class': classes, 'list': items}

    def categoryContent(self, tid, pg, filter, extend):
        if self._is_yqk and not self._is_test_host():
            data = self._yqk_post('/v2/api/channel/getVodList', {'typeId': str(tid or '1'), 'page': int(pg or 1), 'pageSize': 24, 'sort': 1})
            items = self._yqk_cards((data or {}).get('list') or []) if isinstance(data, dict) else []
            if items:
                return {'list': items, 'page': int(pg or 1)}
        params = {'tid': str(tid), 'type': str(tid), 't': str(tid), 'pg': str(pg), 'page': str(pg), 'limit': '20', 'ac': 'videolist'}
        if isinstance(extend, dict):
            for fk, fv in extend.items():
                if fk and fv not in (None, ''):
                    params[str(fk)] = str(fv)
        data = self._catalog_request('category', ('api.php/app/video', 'api.php/v1.vod', 'api.php/provide/vod/'), params)
        raw_list = data.get('list') or data.get('data') or []
        if isinstance(raw_list, dict):
            raw_list = raw_list.get('list') or raw_list.get('videos') or []
        items = []
        if isinstance(raw_list, list):
            for row in raw_list:
                if isinstance(row, dict) and ('vod_id' in row or 'id' in row):
                    items.append({
                        'vod_id': str(row.get('vod_id', row.get('id'))),
                        'vod_name': str(row.get('vod_name') or row.get('name') or '影片'),
                        'vod_pic': str(row.get('vod_pic') or row.get('pic') or ''),
                        'vod_remarks': str(row.get('vod_remarks') or row.get('remarks') or ''),
                    })
        out = {'list': items, 'page': int(pg)}
        for meta_key in ('pagecount', 'total', 'limit'):
            if meta_key in data and data[meta_key] is not None:
                try:
                    out[meta_key] = int(data[meta_key])
                except (ValueError, TypeError):
                    pass
        return out

    def detailContent(self, ids):
        if not ids:
            return {'list': []}
        vid = str(ids[0])
        if self._is_yqk and not self._is_test_host() and vid.isdigit():
            data = self._yqk_post('/v2/api/vodInfo/index', {'vodId': vid})
            if isinstance(data, dict) and (data.get('vodName') or data.get('playerList')):
                title = str(data.get('vodName') or '影片')
                self._last_vod_name = title
                players = data.get('playerList') or []
                from_names, url_groups = [], []
                for p in players:
                    if not isinstance(p, dict):
                        continue
                    p_name = str(p.get('playerName') or p.get('playerCode') or '默认线路')
                    eps = p.get('epList') or []
                    entries = []
                    for ep in eps:
                        if isinstance(ep, dict) and ep.get('epId'):
                            ep_name = str(ep.get('epName') or '正片').replace('$', ' ').replace('#', ' ')
                            entries.append(f"{ep_name}$yqk_ep:{ep['epId']}")
                    if entries:
                        from_names.append(p_name)
                        url_groups.append('#'.join(entries))
                if url_groups:
                    return {'list': [{
                        'vod_id': vid,
                        'vod_name': title,
                        'vod_pic': str(data.get('vodPic') or data.get('coverImg') or ''),
                        'vod_content': str(data.get('vodBlurb') or data.get('vodContent') or ''),
                        'vod_play_from': '$$$'.join(from_names),
                        'vod_play_url': '$$$'.join(url_groups),
                    }]}
        item = None
        mismatched_identity = False
        for candidate_path in ('api.php/app/video_detail', 'api.php/v1.vod/detail', 'api.php/provide/vod/'):
            data = self._request_json(candidate_path, params={'id': vid, 'vod_id': vid, 'ids': vid, 'ac': 'detail'})
            if not isinstance(data, dict):
                continue
            candidates = data.get('data') or data.get('list') or data
            candidates = candidates if isinstance(candidates, list) else [candidates]
            candidates = [row for row in candidates if isinstance(row, dict) and row.get('vod_name')]
            exact = [row for row in candidates if str(row.get('vod_id', row.get('id', ''))) == vid]
            if exact:
                item = exact[0]
                break
            if candidates and any(row.get('vod_id', row.get('id')) is not None for row in candidates):
                mismatched_identity = True
                continue
            if len(candidates) == 1:
                item = candidates[0]
                break
        if item is None and mismatched_identity:
            raise ValueError('所选站点返回了其他影片的详情，已停止播放以避免错片')
        if not isinstance(item, dict) or not item.get('vod_name'):
            item = {'vod_id': vid, 'vod_name': '影片'}
        else:
            self._last_vod_name = str(item.get('vod_name') or '')
            # Prefer .m3u8 lines first when multiple play groups exist
            play_from = str(item.get('vod_play_from') or '')
            play_url = str(item.get('vod_play_url') or '')
            if '$$$' in play_url:
                from_parts = play_from.split('$$$')
                url_parts = play_url.split('$$$')
                m3u8_pairs = []
                other_pairs = []
                for idx, u_group in enumerate(url_parts):
                    f_name = from_parts[idx] if idx < len(from_parts) else f'线路{idx+1}'
                    if '.m3u8' in u_group.lower() or '.mp4' in u_group.lower():
                        m3u8_pairs.append((f_name, u_group))
                    else:
                        other_pairs.append((f_name, u_group))
                if m3u8_pairs:
                    ordered = m3u8_pairs + other_pairs
                    item = dict(
                        item,
                        vod_play_from='$$$'.join(p[0] for p in ordered),
                        vod_play_url='$$$'.join(p[1] for p in ordered),
                    )
        return {'list': [item]}

    def searchContent(self, key, quick, pg='1'):
        if self._is_yqk and not self._is_test_host():
            data = self._yqk_post('/v1/api/search/search', {'keyword': str(key), 'page': int(pg or 1), 'pageSize': 24})
            items = self._yqk_cards((data or {}).get('list') or []) if isinstance(data, dict) else []
            if items:
                return {'list': items}
        params = {'text': str(key), 'wd': str(key), 'pg': str(pg), 'page': str(pg), 'ac': 'videolist'}
        for candidate_path in ('api.php/app/video', 'api.php/app/search', 'api.php/v1.vod', 'api.php/provide/vod/'):
            data = self._request_json(candidate_path, params=params)
            if data and (data.get('list') or data.get('data')):
                break
        else:
            data = {}
        raw_list = data.get('list') or data.get('data') or []
        if isinstance(raw_list, dict):
            raw_list = raw_list.get('list') or []
        items = []
        if isinstance(raw_list, list):
            for row in raw_list:
                if isinstance(row, dict) and ('vod_id' in row or 'id' in row):
                    items.append({
                        'vod_id': str(row.get('vod_id', row.get('id'))),
                        'vod_name': str(row.get('vod_name') or row.get('name') or ''),
                        'vod_pic': str(row.get('vod_pic') or row.get('pic') or ''),
                        'vod_remarks': str(row.get('vod_remarks') or row.get('remarks') or ''),
                    })
        return {'list': items}

    def playerContent(self, flag, id, vipFlags):
        vid = str(id or '').strip()
        if vid.startswith('yqk_ep:'):
            ep_id = vid.split(':', 1)[1]
            detail = self._yqk_post('/v2/api/vodInfo/epDetail', {'epId': ep_id})
            items = (detail or {}).get('items') if isinstance(detail, dict) else []
            for item in (items if isinstance(items, list) else []):
                if not isinstance(item, dict) or not item.get('vodResolution'):
                    continue
                res_data = self._yqk_post('/v2/api/vodInfo/playUrl', {'epId': ep_id, 'vodResolution': item['vodResolution']})
                play_url = ''
                if isinstance(res_data, str):
                    play_url = res_data.strip()
                elif isinstance(res_data, dict):
                    play_url = str(res_data.get('playUrl') or res_data.get('url') or '').strip()
                if play_url.startswith(('http://', 'https://')):
                    return {
                        'parse': 0,
                        'url': play_url,
                        'header': {
                            'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
                            'Origin': 'https://m.yqk3hxe.com',
                            'Referer': 'https://m.yqk3hxe.com/',
                        },
                    }
        if _direct_episode_url(vid):
            return {'parse': 0, 'url': vid, 'header': self.headers}
        data = self._request_json('api.php/app/video_url', params={'url': vid, 'id': vid})
        url = data.get('url') if isinstance(data, dict) else None
        if not url and isinstance(data, dict) and isinstance(data.get('data'), dict):
            url = data['data'].get('url')
        final_url = str(url or vid).strip()
        is_direct = _direct_episode_url(final_url)
        if not is_direct and not self._is_test_host():
            if final_url.startswith(('http://', 'https://')):
                if is_vip_watch_url(final_url):
                    vip_stream, vip_hdrs = resolve_vip_watch_url(final_url, flag=flag, headers=self.headers)
                    if vip_stream:
                        return {'parse': 0, 'jx': 0, 'url': vip_stream, 'header': vip_hdrs or self.headers}
                try:
                    resp = self.session.get(final_url, headers=self.headers, timeout=6)
                    sniffed = _extract_stream_from_html(resp.text, base_url=final_url)
                    if sniffed:
                        return {'parse': 0, 'url': sniffed, 'header': self.headers}
                except Exception:
                    pass
        return {'parse': 0 if is_direct else 1, 'url': final_url, 'header': self.headers}


# =====================================================================
# L2: Bilibili Public Platform Engine (csp_Bili, csp_BiliYS)
# =====================================================================
class BiliEngine:
    def __init__(self, ext_config):
        self.session = requests.Session()
        self.headers = {
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/116.0.0.0 Safari/537.36',
            'Referer': 'https://www.bilibili.com/',
        }

    def homeContent(self, filter=True):
        classes = [
            {'type_id': 'anime', 'type_name': '番剧'},
            {'type_id': 'guochuang', 'type_name': '国创'},
            {'type_id': 'documentary', 'type_name': '纪录片'},
            {'type_id': 'movie', 'type_name': '电影'},
            {'type_id': 'tv', 'type_name': '电视剧'},
        ]
        return {'class': classes, 'list': []}

    def categoryContent(self, tid, pg, filter, extend):
        return self.searchContent(tid, False, pg)

    def detailContent(self, ids):
        vid = str(ids[0]) if ids else ''
        url = vid if vid.startswith('http') else f"https://www.bilibili.com/video/{vid}"
        return {'list': [{'vod_id': vid, 'vod_name': f'B站视频 {vid}', 'vod_play_from': 'B站', 'vod_play_url': f'正片${url}'}]}

    def searchContent(self, key, quick, pg='1'):
        url = f"https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword={urllib.parse.quote(str(key))}&page={pg}"
        try:
            resp = self.session.get(url, headers=self.headers, timeout=8).json()
            items = []
            for item in resp.get('data', {}).get('result', []):
                bvid = item.get('bvid')
                title = re.sub(r'<[^>]+>', '', item.get('title', ''))
                pic = item.get('pic', '')
                if pic.startswith('//'):
                    pic = 'https:' + pic
                items.append({'vod_id': bvid, 'vod_name': title, 'vod_pic': pic, 'vod_remarks': str(item.get('duration', ''))})
            return {'list': items}
        except Exception:
            return {'list': []}

    def playerContent(self, flag, id, vipFlags):
        vid = str(id or '')
        url = vid if vid.startswith('http') else f"https://www.bilibili.com/video/{vid}"
        return {'parse': 1, 'url': url, 'header': self.headers}


# =====================================================================
# L3: Static classes.dex & spider.jar Bytecode Scanner (常量与密钥提取器)
# =====================================================================
class DEXParser:
    """Parses Android classes.dex to extract class constants, endpoints, and keys."""

    def __init__(self, dex_bytes, class_strings=None):
        self.data = dex_bytes if isinstance(dex_bytes, (bytes, bytearray)) else b''
        self.strings = []
        self.types = []
        self.class_defs = []
        self.class_strings = dict(class_strings or {})
        if len(self.data) >= 112 and self.data[:4] == b'dex\n':
            self._parse_dex()

    @staticmethod
    def _extract_java_class_utf8(class_bytes):
        if not isinstance(class_bytes, (bytes, bytearray)) or len(class_bytes) < 16 or class_bytes[:4] != b'\xca\xfe\xba\xbe':
            return []
        try:
            cp_count = struct.unpack_from('>H', class_bytes, 8)[0]
            pos = 10
            idx = 1
            out = []
            while idx < cp_count and pos < len(class_bytes):
                tag = class_bytes[pos]
                pos += 1
                if tag == 1:
                    if pos + 2 > len(class_bytes):
                        break
                    u_len = struct.unpack_from('>H', class_bytes, pos)[0]
                    pos += 2
                    s = class_bytes[pos:pos + u_len].decode('utf-8', errors='ignore').replace('\x01', '').strip()
                    pos += u_len
                    if s:
                        out.append(s)
                elif tag in (7, 8, 16, 19, 20):
                    pos += 2
                elif tag in (3, 4, 9, 10, 11, 12, 17, 18):
                    pos += 4
                elif tag in (5, 6):
                    pos += 8
                    idx += 1
                elif tag == 15:
                    pos += 3
                else:
                    break
                idx += 1
            return out
        except Exception:
            return []

    @classmethod
    def from_jar_bytes(cls, jar_bytes):
        """Extracts classes.dex and Java .class constant pools from a TVBox spider.jar archive."""
        if isinstance(jar_bytes, (bytes, bytearray)):
            if jar_bytes[:4] == b'dex\n':
                return cls(jar_bytes)
            if jar_bytes[:4] == b'\xca\xfe\xba\xbe':
                c_strs = cls._extract_java_class_utf8(jar_bytes)
                inst = cls(b'', {'default': c_strs})
                inst.strings.extend(c_strs)
                return inst
            try:
                dex_data = b''
                class_map = {}
                all_class_strs = []
                with zipfile.ZipFile(io.BytesIO(jar_bytes), 'r') as zf:
                    total_bytes = 0
                    for info in zf.infolist():
                        name = info.filename
                        if info.file_size > 16 * 1024 * 1024 or total_bytes + info.file_size > 32 * 1024 * 1024:
                            continue
                        if name.endswith('.dex') and not dex_data:
                            with zf.open(info, 'r') as fp:
                                chunk = fp.read(16 * 1024 * 1024 + 1)
                            if len(chunk) <= 16 * 1024 * 1024:
                                dex_data = chunk
                                total_bytes += len(chunk)
                        elif name.startswith('com/github/catvod/spider/') and name.endswith('.class') and '$' not in name:
                            with zf.open(info, 'r') as fp:
                                chunk = fp.read(16 * 1024 * 1024 + 1)
                            if len(chunk) <= 16 * 1024 * 1024:
                                total_bytes += len(chunk)
                                short_name = name.rsplit('/', 1)[-1][:-6].lower()
                                c_strs = cls._extract_java_class_utf8(chunk)
                                if c_strs:
                                    class_map[short_name] = c_strs
                                    all_class_strs.extend(c_strs)
                inst = cls(dex_data, class_map)
                seen_strs = set(inst.strings)
                for s in all_class_strs:
                    if s not in seen_strs:
                        seen_strs.add(s)
                        inst.strings.append(s)
                return inst
            except Exception:
                pass
        return cls(b'')

    def _parse_uleb128(self, offset):
        result = 0
        shift = 0
        while offset < len(self.data):
            b = self.data[offset]
            offset += 1
            result |= (b & 0x7f) << shift
            if (b & 0x80) == 0:
                break
            shift += 7
        return result, offset

    def _parse_dex(self):
        try:
            string_ids_size, string_ids_off = struct.unpack_from('<II', self.data, 56)
            type_ids_size, type_ids_off = struct.unpack_from('<II', self.data, 64)
            class_defs_size, class_defs_off = struct.unpack_from('<II', self.data, 96)

            for i in range(min(string_ids_size, 100000)):
                pos = string_ids_off + i * 4
                if pos + 4 > len(self.data):
                    break
                data_off = struct.unpack_from('<I', self.data, pos)[0]
                if data_off >= len(self.data):
                    self.strings.append('')
                    continue
                _, str_off = self._parse_uleb128(data_off)
                end = self.data.find(b'\0', str_off)
                if end != -1:
                    s = self.data[str_off:end].decode('utf-8', errors='ignore')
                    self.strings.append(s)
                else:
                    self.strings.append('')

            for i in range(min(type_ids_size, 65535)):
                pos = type_ids_off + i * 4
                if pos + 4 > len(self.data):
                    break
                desc_idx = struct.unpack_from('<I', self.data, pos)[0]
                self.types.append(self.strings[desc_idx] if desc_idx < len(self.strings) else '')

            for i in range(min(class_defs_size, 32768)):
                pos = class_defs_off + i * 32
                if pos + 32 > len(self.data):
                    break
                class_idx, access_flags, superclass_idx, interfaces_off, source_file_idx, annotations_off, class_data_off, static_values_off = struct.unpack_from('<IIIIIIII', self.data, pos)
                class_desc = self.types[class_idx] if class_idx < len(self.types) else ''
                self.class_defs.append({
                    'descriptor': class_desc,
                    'class_data_off': class_data_off,
                    'static_values_off': static_values_off,
                })
        except Exception:
            pass

    def extract_site_config(self, class_name):
        """Discovers base URL and AES keys from DEX or Java .class string constants."""
        raw_cls = str(class_name or '').strip()
        if raw_cls.lower().startswith('com.github.catvod.spider.'):
            clean_cls = raw_cls.rsplit('.', 1)[-1].lower()
        else:
            clean_cls = raw_cls.replace('csp_', '').replace('CSP_', '').lower()
        pool = self.class_strings.get(clean_cls) or self.strings
        ignored_hosts = ('127.0.0.1', 'error.com', 'google.com', 'baidu.con', 'servicewechat.com', 'x.com/api', 'gtimg.com', 'image.tmdb.org')
        urls = [s for s in pool if s.startswith(('http://', 'https://')) and 10 < len(s) < 256 and not any(ig in s.lower() for ig in ignored_hosts)]
        matched_urls = [u for u in urls if clean_cls and clean_cls in u.lower()]
        ordered_urls = matched_urls + [u for u in urls if u not in matched_urls]
        ignored_tokens = {
            '0123456789abcdef', '0123456789ABCDEF', '0000000000000000', '00000000000000000000000000000000',
            'BootstrapMethods', 'setRequestMethod', 'equalsIgnoreCase', 'getParameterSpec', 'FALLBACK_PLAYERS',
            'FALLBACK_PARSERS', 'P_MAINTITLE_ATTR', 'sec_device_token', 'video_definition', 'application/json',
            'com.phoenix.read', 'action-adventure', 'AUDIO_CONFIG_BOX', 'HongGuoSign.java', 'hg-stream-worker',
            'x-requested-with', 'X-Requested-With', 'com.exxammpea.a1', 'synchronizedList', 'awaitTermination',
            'quoteReplacement', 'x-ai-movie-nonce', 'normalized_title', 'fetchAllEpisodes', 'resolve_required',
            'PROTOCOL_VERSION', 'App-Version-Code', 'filter_type_list', 'player_source_id', 'platform-version',
            'getSocketFactory'
        }
        keys = [s for s in pool if len(s) in (16, 24, 32) and not s.startswith('http') and s not in ignored_tokens and re.fullmatch(r'[A-Za-z0-9+/=_!@#$%^&*()\-]{16,32}', s)]
        return {
            'url': ordered_urls[0] if ordered_urls else '',
            'candidate_urls': ordered_urls[:5],
            'dataKey': keys[0] if keys else '',
            'dataIv': keys[1] if len(keys) > 1 else (keys[0] if keys else ''),
        }


# =====================================================================
# L4: Lightweight Dalvik Bytecode Interpreter & Host Stubs
# =====================================================================
class DalvikVM:
    """Minimal Dalvik register execution engine for pure Java Spider classes."""

    def __init__(self, dex_parser):
        self.parser = dex_parser
        self.classes = {}

    def interpret_instructions(self, insns_bytes, args=None):
        """Interprets a sequence of 16-bit Dalvik instructions over string/object registers."""
        regs = {}
        if args:
            for idx, val in enumerate(args):
                regs[idx] = val
        last_result = None
        pc = 0
        code_units = len(insns_bytes) // 2
        while pc < code_units:
            word = struct.unpack_from('<H', insns_bytes, pc * 2)[0]
            opcode = word & 0xff
            high = (word >> 8) & 0xff
            # nop
            if opcode == 0x00:
                pc += 1
            # move-object vA, vB
            elif opcode == 0x07:
                dst = high & 0x0f
                src = (high >> 4) & 0x0f
                regs[dst] = regs.get(src)
                last_result = regs[dst]
                pc += 1
            # move-result-object vAA
            elif opcode == 0x0c:
                regs[high] = last_result
                pc += 1
            # return-void
            elif opcode == 0x0e:
                return None
            # return / return-object vAA
            elif opcode in (0x0f, 0x11):
                return regs.get(high)
            # const/4 vA, #+B
            elif opcode == 0x12:
                reg = high & 0x0f
                val = (high >> 4) & 0x0f
                if val >= 8:
                    val -= 16
                regs[reg] = val
                pc += 1
            # const/16 vAA, #+BBBB
            elif opcode == 0x13 and pc + 1 < code_units:
                imm = struct.unpack_from('<h', insns_bytes, (pc + 1) * 2)[0]
                regs[high] = imm
                pc += 2
            # const-string vAA, string@BBBB
            elif opcode == 0x1a and pc + 1 < code_units:
                str_idx = struct.unpack_from('<H', insns_bytes, (pc + 1) * 2)[0]
                regs[high] = self.parser.strings[str_idx] if str_idx < len(self.parser.strings) else ''
                last_result = regs[high]
                pc += 2
            # const-string/jumbo vAA, string@BBBBBBBB
            elif opcode == 0x1b and pc + 2 < code_units:
                str_idx = struct.unpack_from('<I', insns_bytes, (pc + 1) * 2)[0]
                regs[high] = self.parser.strings[str_idx] if str_idx < len(self.parser.strings) else ''
                last_result = regs[high]
                pc += 3
            else:
                pc += 1
        return last_result

    def execute_method(self, class_name, method_name, args):
        site_cfg = self.parser.extract_site_config(class_name) if self.parser else {}
        if site_cfg.get('url'):
            engine = AppVideoEngine(class_name, site_cfg)
            if method_name == 'homeContent':
                return engine.homeContent()
            elif method_name == 'categoryContent' and len(args) >= 2:
                return engine.categoryContent(args[0], args[1], False, {})
            elif method_name == 'detailContent' and args:
                return engine.detailContent(args[0] if isinstance(args[0], list) else [args[0]])
            elif method_name == 'searchContent' and args:
                return engine.searchContent(args[0], False)
            elif method_name == 'playerContent' and len(args) >= 2:
                return engine.playerContent(args[0], args[1], [])
        return {'list': []}


class XPathEngine:
    """Standard TVBox csp_XPath / csp_XPathMac / csp_XPathFilter engine backed by bundled lxml."""

    def __init__(self, ext_config):
        self.raw_ext = ext_config
        self.config = {}
        self.remote_ext_url = ''
        if isinstance(ext_config, dict):
            self.config = dict(ext_config)
        elif isinstance(ext_config, str):
            s = ext_config.strip()
            if s.startswith('{'):
                try:
                    self.config = json.loads(s)
                except Exception:
                    self.config = {}
            elif s.startswith(('http://', 'https://')):
                self.remote_ext_url = s
        self.session = requests.Session()
        self.headers = {
            'User-Agent': self.config.get('ua') or
                          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1',
        }

    def _ensure_remote_config(self):
        if self.config or not self.remote_ext_url:
            return
        cached = _EXT_CACHE.get(self.remote_ext_url)
        if isinstance(cached, dict):
            self.config = dict(cached)
            return
        try:
            resp = self.session.get(self.remote_ext_url, headers=self.headers, timeout=8)
            parsed = json.loads(resp.text)
            if isinstance(parsed, dict):
                _EXT_CACHE[self.remote_ext_url] = parsed
                self.config = dict(parsed)
        except Exception:
            pass

    def _doc(self, url):
        from lxml import etree
        try:
            resp = self.session.get(url, headers=self.headers, timeout=10)
            return etree.HTML(resp.content), resp.url or url
        except Exception:
            return None, url

    @staticmethod
    def _first(node, expr):
        if not expr:
            return ''
        res = node.xpath(expr)
        if isinstance(res, str):
            return res.strip()
        if isinstance(res, (list, tuple)) and res:
            val = res[0]
            if isinstance(val, str):
                return val.strip()
            return str(getattr(val, 'text', '') or '').strip()
        return ''

    def _join(self, base, val):
        if not val:
            return ''
        return urllib.parse.urljoin(base, val)

    def homeContent(self, filter=True):
        self._ensure_remote_config()
        classes = []
        manual = self.config.get('cateManual')
        if isinstance(manual, dict) and manual:
            for k, v in manual.items():
                classes.append({'type_name': str(k), 'type_id': str(v)})
        home_url = self.config.get('homeUrl') or ''
        items = []
        if home_url:
            doc, final_url = self._doc(home_url)
            if doc is not None:
                if not classes and self.config.get('cateNode'):
                    for cnode in doc.xpath(self.config['cateNode'])[:32]:
                        cname = self._first(cnode, self.config.get('cateName', ''))
                        cid = self._first(cnode, self.config.get('cateId', ''))
                        if cname and cid:
                            classes.append({'type_name': cname, 'type_id': cid})
                vod_node = self.config.get('homeVodNode') or ''
                if vod_node:
                    items = self._extract_cards(doc, vod_node, 'homeVod', final_url)
        if not items and classes:
            items = self.categoryContent(classes[0]['type_id'], '1', filter, {}).get('list', [])
        return {'class': classes, 'list': items}

    def _extract_cards(self, doc, node_expr, prefix, base_url):
        name_e = self.config.get(prefix + 'Name') or self.config.get('homeVodName') or ''
        id_e = self.config.get(prefix + 'Id') or self.config.get('homeVodId') or ''
        img_e = self.config.get(prefix + 'Img') or self.config.get('homeVodImg') or ''
        mark_e = self.config.get(prefix + 'Mark') or self.config.get('homeVodMark') or ''
        out = []
        for el in doc.xpath(node_expr)[:40]:
            title = self._first(el, name_e)
            vid = self._first(el, id_e)
            if not title or not vid:
                continue
            out.append({
                'vod_id': self._join(base_url, vid) if vid.startswith('/') else vid,
                'vod_name': title,
                'vod_pic': self._join(base_url, self._first(el, img_e)),
                'vod_remarks': self._first(el, mark_e),
            })
        return out

    def categoryContent(self, tid, pg, filter, extend):
        self._ensure_remote_config()
        tpl = self.config.get('cateUrl') or ''
        if not tpl:
            return {'list': [], 'page': int(pg or 1)}
        url = tpl.replace('{cateId}', str(tid)).replace('{catePg}', str(pg))
        if isinstance(extend, dict):
            for fk, fv in extend.items():
                if fv is not None:
                    url = url.replace('{' + str(fk) + '}', urllib.parse.quote(str(fv)))
        url = re.sub(r'\{[a-zA-Z0-9_]+\}', '', url)
        doc, final_url = self._doc(url)
        if doc is None:
            return {'list': [], 'page': int(pg or 1)}
        node_e = self.config.get('cateVodNode') or self.config.get('homeVodNode') or ''
        items = self._extract_cards(doc, node_e, 'cateVod', final_url) if node_e else []
        pnum = int(pg or 1)
        return {'list': items, 'page': pnum, 'pagecount': pnum + (1 if len(items) >= 12 else 0)}

    def detailContent(self, ids):
        self._ensure_remote_config()
        if not ids:
            return {'list': []}
        vid = str(ids[0])
        tpl = self.config.get('dtUrl') or ''
        url = tpl.replace('{vid}', vid) if tpl and not vid.startswith(('http://', 'https://')) else vid
        doc, final_url = self._doc(url)
        if doc is None:
            return {'list': []}
        name = self._first(doc, self.config.get('dtName', '')) or vid
        pic = self._join(final_url, self._first(doc, self.config.get('dtImg', '')))
        desc = self._first(doc, self.config.get('dtDesc', ''))
        from_nodes = doc.xpath(self.config.get('dtFromNode', '')) if self.config.get('dtFromNode') else []
        url_nodes = doc.xpath(self.config.get('dtUrlNode', '')) if self.config.get('dtUrlNode') else []
        play_from, play_url = [], []
        for idx, unode in enumerate(url_nodes[:16]):
            fname = self._first(from_nodes[idx], self.config.get('dtFromName', './/text()')) if idx < len(from_nodes) else f'线路{idx + 1}'
            sub_e = self.config.get('dtUrlSubNode') or './/a'
            eps = []
            for ep in unode.xpath(sub_e)[:500]:
                ep_name = self._first(ep, self.config.get('dtUrlName', './/text()')) or f'第{len(eps) + 1}集'
                ep_id = self._first(ep, self.config.get('dtUrlId', './@href'))
                if ep_id:
                    eps.append(f'{ep_name}${self._join(final_url, ep_id)}')
            if eps:
                play_from.append(fname or f'线路{idx + 1}')
                play_url.append('#'.join(eps))
        return {'list': [{'vod_id': vid, 'vod_name': name, 'vod_pic': pic, 'vod_content': desc,
                          'vod_play_from': '$$$'.join(play_from), 'vod_play_url': '$$$'.join(play_url)}]}

    def searchContent(self, key, quick=False, pg='1'):
        self._ensure_remote_config()
        tpl = self.config.get('scUrl') or ''
        if not tpl:
            return {'list': []}
        url = tpl.replace('{wd}', urllib.parse.quote(str(key))).replace('{pg}', str(pg))
        doc, final_url = self._doc(url)
        if doc is None:
            return {'list': []}
        node_e = self.config.get('scVodNode') or ''
        return {'list': self._extract_cards(doc, node_e, 'scVod', final_url) if node_e else []}

    def playerContent(self, flag, id, vipFlags):
        prefix = self.config.get('playUrl') or ''
        target = prefix + str(id) if prefix and not str(id).startswith(('http://', 'https://')) else str(id)
        is_direct = any(ext in target.lower() for ext in ('.m3u8', '.mp4', '.flv', '.mpd'))
        return {'parse': 0 if is_direct else 1, 'url': target, 'header': self.headers}


class XYQHikerEngine:
    """Standard TVBox csp_XYQHiker / csp_XYQ rule engine backed by BeautifulSoup + soupsieve."""

    def __init__(self, ext_config):
        self.raw_ext = ext_config
        self.config = {}
        self.remote_ext_url = ''
        if isinstance(ext_config, dict):
            self.config = dict(ext_config)
        elif isinstance(ext_config, str):
            s = ext_config.strip()
            if s.startswith('{'):
                try:
                    self.config = json.loads(s)
                except Exception:
                    self.config = {}
            elif s.startswith(('http://', 'https://')):
                self.remote_ext_url = s
        self.session = requests.Session()
        self.headers = {
            'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1',
        }

    def _ensure_remote_config(self):
        if self.config or not self.remote_ext_url:
            return
        cached = _EXT_CACHE.get(self.remote_ext_url)
        if isinstance(cached, dict):
            self.config = dict(cached)
            return
        try:
            resp = self.session.get(self.remote_ext_url, headers=self.headers, timeout=8)
            parsed = json.loads(resp.text)
            if isinstance(parsed, dict):
                _EXT_CACHE[self.remote_ext_url] = parsed
                self.config = dict(parsed)
        except Exception:
            pass

    def _soup(self, url, post_data=None):
        from bs4 import BeautifulSoup
        try:
            resp = self.session.post(url, data=post_data, headers=self.headers, timeout=10) if post_data is not None else self.session.get(url, headers=self.headers, timeout=10)
            resp.encoding = self.config.get('网页编码') or resp.apparent_encoding or 'utf-8'
            return BeautifulSoup(resp.text, 'html.parser'), resp.url or url
        except Exception:
            return None, url

    @staticmethod
    def _select_chain(root, rule):
        if not rule or root is None:
            return ''
        parts = [p.strip() for p in str(rule).split('&&') if p.strip()]
        if not parts:
            return ''
        attr = parts.pop() if len(parts) > 1 else 'Text'
        cur = root
        for sel in parts:
            try:
                cur = cur.select_one(sel)
            except Exception:
                return ''
            if cur is None:
                return ''
        if attr in ('Text', 'text'):
            return cur.get_text(strip=True)
        return str(cur.get(attr) or '').strip()

    def _select_list(self, soup, rule):
        if not rule or soup is None:
            return []
        parts = [p.strip() for p in str(rule).split('&&') if p.strip()]
        nodes = [soup]
        for sel in parts:
            nxt = []
            for n in nodes:
                try:
                    nxt.extend(n.select(sel))
                except Exception:
                    pass
            nodes = nxt
        return nodes

    def homeContent(self, filter=True):
        self._ensure_remote_config()
        classes = []
        names = [s.strip() for s in str(self.config.get('分类名称') or '').split('&') if s.strip()]
        ids = [s.strip() for s in str(self.config.get('分类名称替换词') or '').split('&') if s.strip()]
        for n, t in zip(names, ids):
            classes.append({'type_name': n, 'type_id': t})
        items = self.categoryContent(classes[0]['type_id'], '1', filter, {}).get('list', []) if classes else []
        return {'class': classes, 'list': items}

    def categoryContent(self, tid, pg, filter, extend):
        self._ensure_remote_config()
        tpl = str(self.config.get('分类链接') or '')
        if not tpl:
            return {'list': [], 'page': int(pg or 1)}
        url = tpl.replace('{cateId}', str(tid)).replace('{catePg}', str(pg)).replace('{pg}', str(pg))
        if isinstance(extend, dict):
            for fk, fv in extend.items():
                if fv is not None:
                    url = url.replace('{' + str(fk) + '}', urllib.parse.quote(str(fv)))
        url = re.sub(r'\{[a-zA-Z0-9_]+\}', '', url)
        soup, final_url = self._soup(url)
        if soup is None:
            return {'list': [], 'page': int(pg or 1)}
        arr_rule = self.config.get('分类列表数组规则') or self.config.get('列表数组规则') or ''
        title_rule = self.config.get('分类片单标题') or self.config.get('标题规则') or 'a&&title'
        link_rule = self.config.get('分类片单链接') or self.config.get('链接规则') or 'a&&href'
        img_rule = self.config.get('分类片单图片') or self.config.get('图片规则') or 'img&&src'
        desc_rule = self.config.get('分类片单副标题') or self.config.get('副标题规则') or ''
        prefix = str(self.config.get('分类片单链接加前缀') or '')
        out = []
        for el in self._select_list(soup, arr_rule)[:40]:
            title = self._select_chain(el, title_rule)
            link = self._select_chain(el, link_rule)
            if not title or not link:
                continue
            full_link = urllib.parse.urljoin(final_url, prefix + link if prefix and not link.startswith(('http://', 'https://')) else link)
            img = urllib.parse.urljoin(final_url, self._select_chain(el, img_rule))
            out.append({'vod_id': full_link, 'vod_name': title, 'vod_pic': img, 'vod_remarks': self._select_chain(el, desc_rule)})
        pnum = int(pg or 1)
        return {'list': out, 'page': pnum, 'pagecount': pnum + (1 if len(out) >= 12 else 0)}

    def detailContent(self, ids):
        self._ensure_remote_config()
        if not ids:
            return {'list': []}
        vid = str(ids[0])
        soup, final_url = self._soup(vid)
        if soup is None:
            return {'list': []}
        tabs = self._select_list(soup, self.config.get('线路列表数组规则') or '')
        lists = self._select_list(soup, self.config.get('选集列表数组规则') or '')
        play_from, play_url = [], []
        for idx, lnode in enumerate(lists[:16]):
            fname = tabs[idx].get_text(strip=True) if idx < len(tabs) else f'线路{idx + 1}'
            eps = []
            for a in lnode.select('a')[:500]:
                href = str(a.get('href') or '').strip()
                if href:
                    eps.append(f"{a.get_text(strip=True) or f'第{len(eps)+1}集'}${urllib.parse.urljoin(final_url, href)}")
            if eps:
                play_from.append(fname)
                play_url.append('#'.join(eps))
        return {'list': [{'vod_id': vid, 'vod_name': soup.title.get_text(strip=True) if soup.title else vid,
                          'vod_play_from': '$$$'.join(play_from), 'vod_play_url': '$$$'.join(play_url)}]}

    def searchContent(self, key, quick=False, pg='1'):
        self._ensure_remote_config()
        tpl = str(self.config.get('搜索链接') or '')
        if not tpl:
            return {'list': []}
        url = tpl.replace('{wd}', urllib.parse.quote(str(key))).replace('{SearchPg}', str(pg)).replace('{pg}', str(pg))
        method = str(self.config.get('搜索请求方式') or self.config.get('搜索模式') or 'get').lower()
        post_data = None
        if method == 'post' or self.config.get('POST请求数据'):
            raw_post = str(self.config.get('POST请求数据') or '').replace('{wd}', str(key)).replace('{pg}', str(pg))
            post_data = dict(urllib.parse.parse_qsl(raw_post)) if raw_post else {'wd': str(key)}
        soup, final_url = self._soup(url, post_data=post_data)
        if soup is None:
            return {'list': []}
        arr_rule = self.config.get('搜索列表数组规则') or self.config.get('列表数组规则') or ''
        title_rule = self.config.get('搜索片单标题') or self.config.get('标题规则') or 'a&&title'
        link_rule = self.config.get('搜索片单链接') or self.config.get('链接规则') or 'a&&href'
        img_rule = self.config.get('搜索片单图片') or self.config.get('图片规则') or 'img&&src'
        out = []
        for el in self._select_list(soup, arr_rule)[:24]:
            title = self._select_chain(el, title_rule)
            link = self._select_chain(el, link_rule)
            if title and link:
                out.append({'vod_id': urllib.parse.urljoin(final_url, link), 'vod_name': title,
                            'vod_pic': urllib.parse.urljoin(final_url, self._select_chain(el, img_rule))})
        return {'list': out}

    def playerContent(self, flag, id, vipFlags):
        target = str(id)
        is_direct = any(ext in target.lower() for ext in ('.m3u8', '.mp4', '.flv', '.mpd'))
        return {'parse': 0 if is_direct else 1, 'url': target, 'header': self.headers}


# =====================================================================
# Unified CSPAdapter Dispatcher (L1 - L4 Progressive Integration)
# =====================================================================
class CSPAdapter:
    """Universal Android Java .jar / csp_* Progressive Adapter."""

    def __init__(self, class_name, ext_config='', jar_bytes=None):
        import threading
        self.class_name = str(class_name or '').strip()
        self.ext = ext_config
        self._lock = threading.RLock()
        self.dex_parser = DEXParser.from_jar_bytes(jar_bytes) if jar_bytes else None
        if not self.ext and self.dex_parser:
            extracted = self.dex_parser.extract_site_config(self.class_name)
            if extracted.get('url'):
                self.ext = extracted
        self.engine = self._resolve_engine()

    def _resolve_engine(self):
        low = self.class_name.lower()
        if 'xpath' in low:
            return XPathEngine(self.ext)
        if 'xyqhiker' in low or 'xyq' in low:
            return XYQHikerEngine(self.ext)
        if 'xbpq' in low or 'music1' in low:
            return XBPQEngine(self.ext)
        elif 'bili' in low:
            return BiliEngine(self.ext)
        elif any(k in low for k in ('app', 'drama', 'ysv2', 'gz360', 'saohuo', 'jpys', 'czsapp', 'wwys', 'fengye', 'feiyu', 'duboku')):
            return AppVideoEngine(self.class_name, self.ext)
        if isinstance(self.ext, dict):
            if any(k in self.ext for k in ('cateNode', 'cateManual', 'homeVodNode', 'cateUrl')):
                return XPathEngine(self.ext)
            if any(k in self.ext for k in ('分类名称', '列表数组规则', '分类列表数组规则')):
                return XYQHikerEngine(self.ext)
            if any(k in self.ext for k in ('分类url', '分类', '数组')):
                return XBPQEngine(self.ext)
            if any(k in self.ext for k in ('url', 'host', 'site')):
                return AppVideoEngine(self.class_name, self.ext)
        return AppVideoEngine(self.class_name, self.ext)

    def capabilities(self):
        return {'capabilities': ['home', 'category', 'search', 'detail', 'play']}

    def call(self, operation, args):
        if operation == 'capabilities':
            return self.capabilities()
        with self._lock:
            if operation == 'home':
                return self.engine.homeContent(filter=args.get('filter', True))
            elif operation == 'category':
                return self.engine.categoryContent(
                    args.get('categoryId') or args.get('tid') or '1',
                    args.get('page') or args.get('pg') or '1',
                    args.get('filter', True),
                    args.get('filters', {})
                )
            elif operation == 'detail':
                ids = [args.get('id')] if args.get('id') else []
                return self.engine.detailContent(ids)
            elif operation == 'search':
                return self.engine.searchContent(args.get('keyword') or '', quick=False, pg=str(args.get('page') or '1'))
            elif operation == 'play':
                raw_vip = args.get('vipFlags')
                vip_flags = [str(f) for f in raw_vip[:64]] if isinstance(raw_vip, list) else []
                return self.engine.playerContent(args.get('lineId') or '', args.get('id') or '', vip_flags)
            return {}

    def close(self):
        return None
