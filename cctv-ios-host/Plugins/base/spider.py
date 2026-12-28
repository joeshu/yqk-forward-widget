"""Small host base for conventional Python Spider packages.

Requests and BeautifulSoup are optional adapters; imported modules continue to
use their original Python code. Cache state is service-scoped and bounded.
"""
import json
import os
import threading
import time
import urllib.parse
import urllib.request


_CACHE_LIMIT = 128
_PERSISTENT_CACHE_LIMIT = 32
_PERSISTENT_CACHE_BYTES = 64 * 1024
_PERSISTENT_CACHE_NAME = 'spider-cache.json'


def _persistent_url_key(key):
    """Persist only conventional, non-secret site base URL cache entries."""
    name = str(key or '').strip().lower()
    return (len(name) <= 128 and
            name.endswith(('_site_url', '_base_url', '_home_url', '_host_url')))


def _safe_base_url(value):
    if not isinstance(value, str) or not value or len(value) > 2048:
        return False
    try:
        parsed = urllib.parse.urlsplit(value.strip())
        parsed.port
        return (parsed.scheme.lower() in ('http', 'https') and bool(parsed.hostname)
                and not parsed.username and not parsed.password
                and not parsed.query and not parsed.fragment
                and '?' not in value and '#' not in value
                and not any(ord(char) <= 32 or ord(char) == 127 for char in value))
    except ValueError:
        return False


class _Response:
    def __init__(self, response):
        self.content = response.read(4 * 1024 * 1024 + 1)
        if len(self.content) > 4 * 1024 * 1024:
            raise ValueError('Spider 请求响应超过 4 MB')
        self.headers = dict(response.headers)
        self.status_code = response.status
        self.url = response.geturl()
        self.encoding = response.headers.get_content_charset() or 'utf-8'

    @property
    def text(self):
        return self.content.decode(self.encoding, errors='replace')

    def json(self):
        return json.loads(self.text)


class Spider:
    def __init__(self):
        self._host_cache = {}
        self._host_cache_lock = threading.Lock()
        self._host_persistent_cache = {}
        self._host_persistent_cache_loaded = False

    def log(self, *values, **kwargs):
        """Accept the logging calls used by Android TVBox base classes.

        Provider messages may contain signed URLs or credentials. The iOS host
        keeps its own redacted diagnostics, so the compatibility shim must not
        forward arbitrary Spider text into the app log.
        """
        return None

    def _persistent_cache_path(self):
        data_dir = os.environ.get('CCTVHOST_DATA_DIR') or os.environ.get('YSP_DATA_DIR')
        if not data_dir:
            return None
        root = os.path.realpath(data_dir)
        if not os.path.isdir(root):
            return None
        return os.path.join(root, _PERSISTENT_CACHE_NAME)

    def _load_persistent_cache(self):
        if self._host_persistent_cache_loaded:
            return
        self._host_persistent_cache_loaded = True
        path = self._persistent_cache_path()
        if not path:
            return
        try:
            if os.path.getsize(path) > _PERSISTENT_CACHE_BYTES:
                return
            with open(path, 'r', encoding='utf-8') as handle:
                payload = json.load(handle)
            if not isinstance(payload, dict) or payload.get('version') != 1:
                return
            entries = payload.get('entries')
            if not isinstance(entries, dict):
                return
            now = time.time()
            monotonic_now = time.monotonic()
            for key, row in list(entries.items())[:_PERSISTENT_CACHE_LIMIT]:
                if not _persistent_url_key(key) or not isinstance(row, dict):
                    continue
                value = row.get('value')
                try:
                    expires_at = float(row.get('expires_at', 0))
                    remaining = expires_at - now
                except (TypeError, ValueError):
                    continue
                if remaining <= 0 or not _safe_base_url(value):
                    continue
                self._host_persistent_cache[key] = (expires_at, value)
                self._host_cache[key] = (monotonic_now + remaining, value)
        except (OSError, UnicodeError, ValueError, TypeError):
            return

    def _save_persistent_cache(self):
        path = self._persistent_cache_path()
        if not path:
            return
        now = time.time()
        self._host_persistent_cache = {
            key: row for key, row in self._host_persistent_cache.items()
            if (now < row[0] and _persistent_url_key(key)
                and _safe_base_url(row[1]))
        }
        if not self._host_persistent_cache:
            try:
                os.remove(path)
            except OSError:
                pass
            return
        while len(self._host_persistent_cache) > _PERSISTENT_CACHE_LIMIT:
            self._host_persistent_cache.pop(next(iter(self._host_persistent_cache)))
        entries = dict(list(self._host_persistent_cache.items())[-_PERSISTENT_CACHE_LIMIT:])
        payload = {'version': 1, 'entries': {
            key: {'expires_at': expiry, 'value': value}
            for key, (expiry, value) in entries.items()
        }}
        try:
            encoded = json.dumps(payload, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
            if len(encoded) > _PERSISTENT_CACHE_BYTES:
                return
            temporary = path + '.tmp'
            with open(temporary, 'wb') as handle:
                handle.write(encoded)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(temporary, 0o600)
            os.replace(temporary, path)
        except (OSError, TypeError, ValueError):
            try:
                os.remove(path + '.tmp')
            except OSError:
                pass

    def init(self, extend=''):
        pass

    def getName(self):
        return type(self).__name__

    def getDependence(self):
        return []

    def getProxyUrl(self, local=True):
        return getattr(self, '_cctvhost_proxy_url', '')

    def html(self, content):
        from lxml import etree
        if isinstance(content, bytes):
            content = content.decode('utf-8', errors='ignore')
        return etree.HTML(str(content or ''))

    def str2json(self, text):
        if isinstance(text, (dict, list)):
            return text
        try:
            return json.loads(str(text or '{}'))
        except Exception:
            return {}

    def regStr(self, reg, src='', group=1):
        import re
        s = str(src or '')
        r = str(reg or '')
        try:
            m = re.search(r, s, re.I | re.S)
            if m:
                return m.group(group) if group <= (m.lastindex or 0) else m.group(0)
        except Exception:
            pass
        try:
            m = re.search(s, r, re.I | re.S)
            if m:
                return m.group(group) if group <= (m.lastindex or 0) else m.group(0)
        except Exception:
            pass
        return ''

    def cleanText(self, src):
        import html as _html
        import re
        text = re.sub(r'<[^>]+>', '', str(src or ''))
        text = _html.unescape(text)
        clean = re.sub(r'[\t\r\n\s]+', ' ', text)
        return clean.strip()

    def removeHtmlTags(self, src):
        import re
        return re.sub(r'<[^>]+>', '', str(src or '')).strip()

    def isVideoFormat(self, url):
        u = str(url or '').lower()
        return any(ext in u for ext in ('.m3u8', '.mp4', '.flv', '.mpd', '.m4v', '.mov', '.ts'))

    def manualVideoCheck(self):
        return False

    def getCache(self, key):
        key = str(key)
        with self._host_cache_lock:
            self._load_persistent_cache()
            cache = getattr(self, '_host_cache', {})
            value = cache.get(key)
            if value and value[0] > time.monotonic():
                return value[1]
            cache.pop(key, None)
            if key in self._host_persistent_cache:
                self._host_persistent_cache.pop(key, None)
                self._save_persistent_cache()
            return None

    def setCache(self, key, value, expire=3600):
        key = str(key)
        duration = max(0, float(expire))
        with self._host_cache_lock:
            self._load_persistent_cache()
            if key not in self._host_cache and len(self._host_cache) >= _CACHE_LIMIT:
                self._host_cache.pop(next(iter(self._host_cache)))
            if duration:
                self._host_cache[key] = (time.monotonic() + duration, value)
            else:
                self._host_cache.pop(key, None)
            should_persist = False
            if _persistent_url_key(key) and duration and _safe_base_url(value):
                new_expiry = time.time() + duration
                prev = self._host_persistent_cache.get(key)
                if prev is None or prev[1] != value or abs(prev[0] - new_expiry) > 5.0:
                    self._host_persistent_cache[key] = (new_expiry, value)
                    should_persist = True
            elif key in self._host_persistent_cache:
                self._host_persistent_cache.pop(key, None)
                should_persist = True
            if should_persist:
                self._save_persistent_cache()
        return 'ok'

    def delCache(self, key):
        key = str(key)
        with self._host_cache_lock:
            getattr(self, '_host_cache', {}).pop(key, None)
            if key in self._host_persistent_cache:
                self._host_persistent_cache.pop(key, None)
                self._save_persistent_cache()
        return 'ok'

    def js2Proxy(self, dynamic=1, siteType=3, siteKey='', url='', headers=None):
        base = self.getProxyUrl(local=True) or 'http://127.0.0.1:9978/proxy'
        sep = '&' if '?' in base else '?'
        query = {'do': 'py', 'url': str(url or '')}
        if siteKey:
            query['siteKey'] = str(siteKey)
        if headers and isinstance(headers, dict):
            query['headers'] = json.dumps(headers, ensure_ascii=False, separators=(',', ':'))
        return base + sep + urllib.parse.urlencode(query)

    def evalJS(self, code, func_name=None, args=None):
        """Invoke the host JSCore bridge when embedded inside CCTVHost (pyjs hybrid support)."""
        import builtins as _builtins
        import sys as _sys
        _hsr = _sys.modules.get('host_service_runtime')
        _scoped = _hsr.get_host_bridge('_cctvhost_js_call') if _hsr is not None and hasattr(_hsr, 'get_host_bridge') else None
        bridge = _scoped or getattr(_builtins, '_cctvhost_js_call', None)
        if not callable(bridge):
            raise RuntimeError('当前环境未提供 JSCore evalJS 桥接')
        payload = {'code': str(code or '')}
        if func_name:
            payload['func'] = str(func_name)
        if args is not None:
            payload['args'] = list(args) if isinstance(args, (list, tuple)) else [args]
        return bridge(payload)

    def fetch(self, url, headers=None, cookies=None, timeout=8, **kwargs):
        if urllib.parse.urlsplit(url).scheme.lower() not in ('http', 'https'):
            raise ValueError('Spider 仅支持 HTTP/HTTPS 网络请求')
        try:
            import requests
        except ImportError:
            req_headers = dict(headers or {})
            if isinstance(cookies, dict) and cookies and not any(k.lower() == 'cookie' for k in req_headers):
                req_headers['Cookie'] = '; '.join(f'{k}={v}' for k, v in cookies.items())
            req = urllib.request.Request(url, headers=req_headers)
            try:
                from host_media_url import build_pinned_opener as _build_pinned_opener
                with _build_pinned_opener().open(req, timeout=min(float(timeout or 8), 10)) as response:
                    return _Response(response)
            except ImportError:
                with urllib.request.urlopen(req, timeout=min(float(timeout or 8), 10)) as response:
                    return _Response(response)
        return requests.get(url, headers=headers, cookies=cookies, timeout=min(float(timeout or 8), 10), **kwargs)

    def post(self, url, data=None, headers=None, cookies=None, timeout=8, **kwargs):
        try:
            import requests
        except ImportError:
            req_headers = dict(headers or {})
            if isinstance(cookies, dict) and cookies and not any(k.lower() == 'cookie' for k in req_headers):
                req_headers['Cookie'] = '; '.join(f'{k}={v}' for k, v in cookies.items())
            body = urllib.parse.urlencode(data).encode() if isinstance(data, dict) else data
            if isinstance(body, str):
                body = body.encode()
            req = urllib.request.Request(url, data=body or b'', headers=req_headers, method='POST')
            try:
                from host_media_url import build_pinned_opener as _build_pinned_opener
                with _build_pinned_opener().open(req, timeout=min(float(timeout or 8), 10)) as response:
                    return _Response(response)
            except ImportError:
                with urllib.request.urlopen(req, timeout=min(float(timeout or 8), 10)) as response:
                    return _Response(response)
        return requests.post(url, data=data, headers=headers, cookies=cookies, timeout=min(float(timeout or 8), 10), **kwargs)

    def postJson(self, url, json_obj=None, headers=None, cookies=None, timeout=8, **kwargs):
        req_headers = dict(headers or {})
        if not any(k.lower() == 'content-type' for k in req_headers):
            req_headers['Content-Type'] = 'application/json'
        payload = json.dumps(json_obj if json_obj is not None else {}, ensure_ascii=False)
        return self.post(url, data=payload.encode('utf-8'), headers=req_headers, cookies=cookies, timeout=timeout, **kwargs)

    def destroy(self):
        getattr(self, '_host_cache', {}).clear()
