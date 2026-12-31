# -*- coding: utf-8 -*-
"""大师兄 V7 秒播 · 原生单文件站源（CCTVHost / Python 3.8+）。

按参考包 appv7dashixiong（AppV7Dsx）的 V7 秒播模块重写请求层：
  * 配置、请求加密、响应解密、解析结果解密全部由 wex 站的
    appv7/crypto.php 服务端完成，本地不再维护 AES 密钥/前缀偏移；
  * 业务接口走 {config.host}/v7/logs（config.host 形如
    http://appp.dsx.ac/ndsx.php），csrf 必须是当前毫秒时间戳；
  * video_detail 必须携带 config 里的 sign_md5 / apk_path / apk_length，
    否则服务端返回 code 666「检测到破解版本」；
  * 解析接口返回的非 JSON 文本用 crypto.php?action=parse_decrypt 解码。
仅此一个文件，无同目录模块、无 pip 依赖；base.spider 由宿主提供。
"""
import base64
import gzip
import hashlib
import html
import json
import re
import time
import threading
import urllib.error
import urllib.parse
import urllib.request
import zlib

try:
    from base.spider import Spider as BaseSpider
except ImportError:
    BaseSpider = object

CONFIG_KEY = 'AppV7Dsx'
# 参考包实测可用的 wex 站（crypto.php 就在其下）；可被 extend 覆盖。
WEX_SITES = ('http://103.36.222.35:9595/wexfnwshinidie',)
DEFAULT_UA = 'Dart/3.11 (dart:io)'
MAX_BODY = 16 * 1024 * 1024


class V7Error(RuntimeError):
    pass


def _no_constant(value):
    raise ValueError('Invalid JSON constant: ' + value)


def _json(text):
    return json.loads(text, parse_constant=_no_constant)


def _json_or_none(text):
    try:
        obj = _json(text)
    except (ValueError, TypeError):
        return None
    return obj if isinstance(obj, dict) else None


def _decode_body(raw, encoding):
    if isinstance(raw, str):
        return raw
    low = (encoding or '').lower()
    if raw[:2] == b'\x1f\x8b' or 'gzip' in low:
        try:
            raw = gzip.decompress(raw)
        except OSError:
            pass
    elif 'deflate' in low:
        try:
            raw = zlib.decompress(raw)
        except zlib.error:
            try:
                raw = zlib.decompress(raw, -zlib.MAX_WBITS)
            except zlib.error:
                pass
    return raw.decode('utf-8-sig', 'replace')


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _http_text(url, data=None, headers=None, timeout=12, limit=MAX_BODY, follow=True):
    """GET/POST 返回文本；HTTP 错误转成 V7Error 带短摘要。"""
    req = urllib.request.Request(url, data=data, headers=headers or {},
                                 method='POST' if data is not None else 'GET')
    opener = urllib.request.build_opener() if follow else urllib.request.build_opener(_NoRedirect())
    try:
        with opener.open(req, timeout=max(0.1, timeout)) as response:
            raw = response.read(limit + 1)
            encoding = response.headers.get('Content-Encoding', '')
    except urllib.error.HTTPError as exc:
        detail = ''
        try:
            body = exc.read(512)
            detail = _decode_body(body, exc.headers.get('Content-Encoding', ''))
            detail = html.unescape(re.sub(r'<[^>]*>', ' ', detail))
            detail = re.sub(r'\s+', ' ', detail).strip()[:120]
        except Exception:
            pass
        raise V7Error('HTTP %s %s%s' % (exc.code, exc.reason,
                                        (': ' + detail) if detail else '')) from exc
    except (OSError, ValueError) as exc:
        raise V7Error(str(exc)) from exc
    if len(raw) > limit:
        raise V7Error('响应超过 %d 字节' % limit)
    return _decode_body(raw, encoding)


def _config_from(data):
    """把 crypto.php 的 data 整理成请求所需的配置。"""
    def s(key, default=''):
        value = data.get(key)
        return default if value is None else str(value)

    cfg = {
        'key': s('key', CONFIG_KEY),
        'name': s('name'),
        'home_url': s('home_url'),
        'host': s('host').rstrip('/'),
        'version': s('version'),
        'version_number': s('version_number'),
        'pk_id': s('pk_id'),
        'build_time': s('build_time'),
        'sign_md5': s('sign_md5'),
        'apk_length': s('apk_length', '0'),
        'parse_key': s('parse_key'),
        'platform': s('platform', 'android'),
        'platform_version': s('platform_version', 'TP1A.220624.014'),
        'user_agent': s('user_agent', DEFAULT_UA),
    }
    cfg['headers'] = {
        'user-agent': cfg['user_agent'],
        'version': cfg['version'],
        'accept-encoding': 'gzip',
        'version-number': cfg['version_number'],
        'content-type': 'text/plain',
        'pk-id': cfg['pk_id'],
        'build-time': cfg['build_time'],
        'platform': cfg['platform'],
        'platform-version': cfg['platform_version'],
    }
    # 参考包里的 Android 安装路径：host 端做完整性校验用，不校验就判破解版。
    cfg['apk_path'] = ('/data/app/~~mLGfF_Nezy4R4TqUevJVlg==/%s-NlNuzFF6p4657CBJv-ue4Q==/base.apk'
                       % cfg['pk_id'])
    return cfg


class V7Client:
    """AppV7（师兄|秒播）客户端：配置 + crypto.php 中转的加密接口。"""

    def __init__(self, wex_sites=None, config_key=CONFIG_KEY, timeout=12):
        self.wex_sites = [x.rstrip('/') for x in (wex_sites or WEX_SITES) if isinstance(x, str) and x.strip()]
        self.config_key = config_key or CONFIG_KEY
        self.timeout = timeout
        self.config = None
        self.wex = ''
        self.crypto_url = ''
        self._last_error = None

    # ---- 初始化 -------------------------------------------------
    def ensure(self):
        if self.config:
            return self.config
        errors = []
        for site in self.wex_sites:
            try:
                url = site + '/appv7/crypto.php'
                text = _http_text(url + '?action=config&key=' + urllib.parse.quote(self.config_key, safe=''),
                                  headers={'user-agent': DEFAULT_UA, 'accept': 'application/json'},
                                  timeout=self.timeout)
                obj = _json_or_none(text) or {}
                if obj.get('error'):
                    raise V7Error(str(obj['error']))
                data = obj.get('data')
                if not isinstance(data, dict) or not str(data.get('host') or '').strip():
                    raise V7Error('配置为空')
                cfg = _config_from(data)
                self.config, self.wex, self.crypto_url = cfg, site, url
                self._last_error = None
                return cfg
            except Exception as exc:
                errors.append('%s: %s' % (site, exc))
        self._last_error = '；'.join(errors[:4]) or '未配置 wex 站点'
        raise V7Error('V7 配置获取失败：' + self._last_error)

    def host(self):
        return self.ensure()['host']

    def key(self):
        return self.ensure()['key']

    def logs_url(self):
        return self.ensure()['host'] + '/v7/logs'

    # ---- crypto.php ---------------------------------------------
    def crypto(self, action, raw):
        self.ensure()
        if not self.crypto_url:
            raise V7Error('crypto 地址缺失')
        url = self.crypto_url + '?action=' + urllib.parse.quote(action, safe='')
        body = json.dumps({'key': self.config['key'], 'raw': '' if raw is None else str(raw)},
                          ensure_ascii=False).encode('utf-8')
        text = _http_text(url, body, {'content-type': 'application/json',
                                      'accept': 'application/json',
                                      'user-agent': DEFAULT_UA},
                          timeout=max(self.timeout, 20))
        obj = _json_or_none(text)
        if obj is None:
            raise V7Error('crypto %s 响应不是 JSON' % action)
        if obj.get('error'):
            raise V7Error('crypto %s: %s' % (action, obj['error']))
        return obj

    # ---- 业务接口 -------------------------------------------------
    def call(self, method, data=None):
        cfg = self.ensure()
        payload = json.dumps({'method': method,
                              'data': data if isinstance(data, dict) else {'token': ''},
                              'csrf': int(time.time() * 1000)},
                             ensure_ascii=False, separators=(',', ':'), allow_nan=False)
        encrypted = str(self.crypto('encrypt', payload).get('body') or '')
        if not encrypted:
            raise V7Error('crypto encrypt 未返回 body')
        url = self.logs_url()
        headers = dict(cfg['headers'])
        headers['host'] = urllib.parse.urlsplit(url).netloc
        headers['content-length'] = str(len(encrypted.encode('utf-8')))
        text = _http_text(url, encrypted.encode('utf-8'), headers, timeout=self.timeout, follow=False)
        obj = _json_or_none(text)
        if obj:
            self._ok(obj, method)
            return obj
        dec = self.crypto('decrypt', text)
        data = dec.get('data')
        if isinstance(data, (dict, list)):
            if isinstance(data, dict):
                self._ok(data, method)
            return data
        inner = _json_or_none(dec.get('text') or '')
        if inner:
            self._ok(inner, method)
            return inner
        raise V7Error('响应解密失败（method=%s）' % method)

    @staticmethod
    def _ok(obj, method):
        if 'code' in obj and str(obj.get('code')) != '1':
            raise V7Error('V7 接口 %s（%s）: %s' % (obj.get('code'), method, obj.get('msg') or ''))
        return True

    def parse_decrypt(self, text):
        obj = self.crypto('parse_decrypt', text)
        return obj

    def nav(self):
        return self.call('nav')

    def home(self):
        return self.call('index_recommend')

    def search(self, text, page=1):
        return self.call('search', {'token': '', 'text': str(text), 'pg': int(page)})

    def video_list(self, tid, page=1, **filters):
        data = {'token': '', 'pg': int(page), 'tid': int(tid), 'class': '', 'area': '',
                'lang': '', 'year': '', 'order': '最新'}
        for key, value in filters.items():
            if key in ('class', 'area', 'lang', 'year', 'order') and value is not None:
                data[key] = str(value)
        return self.call('video_list', data)

    def detail(self, vod_id):
        cfg = self.ensure()
        try:
            apk_length = int(cfg.get('apk_length') or 0)
        except ValueError:
            apk_length = 0
        return self.call('video_detail', {'token': '', 'id': int(vod_id),
                                          'sign_md5': cfg.get('sign_md5', ''),
                                          'apk_path': cfg.get('apk_path', ''),
                                          'apk_length': apk_length})

    def secret_parse_api_url(self, url, player_code=''):
        return self.call('secret_parse_api_url', {'token': '', 'url': str(url),
                                                  'player_code': str(player_code or '')})


def _direct_url(url):
    try:
        parsed = urllib.parse.urlsplit(url)
        return parsed.scheme in ('http','https') and bool(parsed.netloc) and bool(re.search(r'\.(?:m3u8|mp4)$',parsed.path,re.I))
    except (ValueError,TypeError): return False

# Public same-protocol parser CRT; verified against captured parser responses.
_RSA_CRT = {'p': 'fbc7ab9d75533e39971e41b554990a57149ea3d115298d9d17630138a40f315339b7a69c6254dde2ffed520f5ad8c48fd2ef18ffd6c97ea0ca8d7329cf0146d5',
 'q': 'f36bda059d298c1cf92fae597fcccc5ccb715e3935b485cb4185d20c6c19a3249ca195f4e604ebf1c26f08f75174e72764499d722ee2e10232f16e3aacd9f0fb',
 'dp': '7f28e1d0bd6f944eabb6d942c67e208dc85932ad273dfc4aa984141ad228e6257d51f670a6ecebbf78b81828af1e296fe5fd61a7dc87994f85dd189bb5f3941d',
 'dq': '6d86a9a2bd0464b6e4a83f9aa596509db02c6268fb712e8236093069c67a029e069bee0d333223b7b3f4a1e42612a3af65c079c756b15eecce5f3369d33c7ce1',
 'qi': '88911352f605c0254a3464d8333520eefdd06e5a985c1f88873714dfbb0764e9fa6b8e95e5e24369d6af22fb849a8c491d64f26e2fb566437b2de514838ca50b'}

# Playback metadata is self-contained, so selection still works after host reload.
_PLAY_PREFIX = 'dsxplay:'


def _http_url(value):
    try:
        p = urllib.parse.urlsplit(value)
        return isinstance(value,str) and p.scheme.lower() in ('http','https') and bool(p.netloc) and not any(c in value for c in '\r\n')
    except (ValueError,TypeError): return False


def _headers(value):
    result = {}
    if isinstance(value,str):
        try: value = _json(value)
        except ValueError:
            value = dict(line.split(':',1) for line in value.replace('\\n','\n').splitlines() if ':' in line)
    if isinstance(value,dict):
        for name,val in value.items():
            name = str(name).strip()
            if (re.fullmatch(r'[A-Za-z0-9!#$%&\'*+.^_`|~-]+',name) and name.lower() not in ('host','content-length','connection','transfer-encoding')
                    and isinstance(val,(str,int,float)) and not any(c in str(val) for c in '\r\n')):
                result[name] = str(val).strip()
    return result


def _merge_headers(*values):
    out = {}
    for value in values:
        for key,val in _headers(value).items():
            for old in list(out):
                if old.lower() == key.lower(): del out[old]
            out[key] = val
    return out


def _source_apis(source):
    values = [source.get('parse_api') or '']
    extra = source.get('extra_parse_api') or ''
    values += extra if isinstance(extra,list) else str(extra).replace('\\n','\n').splitlines()
    return list(dict.fromkeys(x.strip() for x in values if isinstance(x,str) and _http_url(x.strip())))[:5]


def _is_true(value): return value is True or str(value).lower() in ('1','true','yes')


def _pack_play(value):
    return _PLAY_PREFIX+base64.urlsafe_b64encode(json.dumps(value,ensure_ascii=False,separators=(',',':'),allow_nan=False).encode()).decode().rstrip('=')


def _unpack_play(value):
    if not isinstance(value,str) or not value.startswith(_PLAY_PREFIX) or len(value)>60000: raise ValueError('播放描述符无效')
    encoded = value[len(_PLAY_PREFIX):]
    if not re.fullmatch(r'[A-Za-z0-9_-]+',encoded): raise ValueError('播放描述符编码无效')
    obj = _json(base64.b64decode(encoded+'='*(-len(encoded)%4),altchars=b'-_',validate=True).decode('utf-8'))
    if not isinstance(obj,dict) or obj.get('v') != 1 or not isinstance(obj.get('u'),str) or not obj['u'] or len(obj['u'])>16384: raise ValueError('播放描述符内容无效')
    if not isinstance(obj.get('p',[]),list): raise ValueError('解析地址列表无效')
    obj['p'] = list(dict.fromkeys(x for x in obj.get('p',[]) if isinstance(x,str) and _http_url(x)))[:5]
    obj['h'] = _headers(obj.get('h',{}))
    return obj


def _video_id(value):
    if isinstance(value,(list,tuple)):
        if not value: raise ValueError('影片ID为空')
        value = value[0]
    text = str(value)
    if text.isdigit() and int(text)>0: return int(text)
    match = re.search(r'[?&](?:id|vod_id)=(\d+)(?:[&#]|$)',text)
    if not match: match = re.search(r'(?:/|\$)(\d+)(?:[?#].*)?$',text)
    if not match or int(match.group(1))<=0: raise ValueError('影片ID无效')
    return int(match.group(1))


def _build_play_groups(video):
    video = dict(video)
    names,groups,used = [],[],set()
    for source in video.get('vod_url_with_player') or []:
        if not isinstance(source,dict): continue
        code = str(source.get('code') or '')
        apis = _source_apis(source)
        secret = _is_true(source.get('parse_secret'))
        headers = _headers(source.get('headers') or source.get('header') or {})
        normal,backup,seen = [],[],set()
        for part in str(source.get('url') or '').split('#'):
            label,sep,origin = part.partition('$')
            if not sep or not origin or origin in seen: continue
            # Unknown opaque values without a resolver cannot be played.
            if not (_http_url(origin) or apis or secret): continue
            seen.add(origin)
            label = re.sub(r'[$#\r\n]','',label).strip() or str(len(normal)+1)
            meta = {'v':1,'u':origin,'c':code,'p':apis,'h':headers,'s':secret,'m':'auto'}
            normal.append(label+'$'+_pack_play(meta))
            if _direct_url(origin) and (apis or secret):
                backup.append(label+'$'+_pack_play(dict(meta,m='parse')))
        if not normal: continue
        name = re.sub(r'[$#\r\n]','',str(source.get('name') or code or '线路')).strip()
        if name in used: name += '·'+(code or str(len(names)+1))
        while name in used: name += '·备用'
        used.add(name);names.append(name);groups.append('#'.join(normal))
        if backup:
            name += '·解析备用'
            while name in used: name += '·备用'
            used.add(name);names.append(name);groups.append('#'.join(backup))
    video['vod_play_from'],video['vod_play_url'] = '$$$'.join(names),'$$$'.join(groups)
    return video


def _rsa_decode(text):
    raw = str(text).strip().replace('-','+').replace('_','/')
    if not re.fullmatch(r'[A-Za-z0-9+/]+={0,2}',raw): raise ValueError('解析响应不是Base64')
    raw = base64.b64decode(raw+'='*(-len(raw)%4),validate=True)
    if not raw or len(raw)%128 or len(raw)>8192: raise ValueError('RSA响应块大小无效')
    keys = {k:int(v,16) for k,v in _RSA_CRT.items()}
    out = bytearray()
    for i in range(0,len(raw),128):
        c = int.from_bytes(raw[i:i+128],'big')
        if c >= keys['p']*keys['q']: raise ValueError('RSA值超出模数')
        a,b = pow(c,keys['dp'],keys['p']),pow(c,keys['dq'],keys['q'])
        m = b+keys['q']*((a-b)*keys['qi']%keys['p'])
        block = m.to_bytes(128,'big')
        if block[:2] not in (b'\0\1',b'\0\2'): raise ValueError('RSA填充类型无效')
        end = block.find(b'\0',2)
        if end < 10 or (block[1] == 1 and block[2:end] != b'\xff'*(end-2)): raise ValueError('RSA填充无效')
        out.extend(block[end+1:])
    return out.decode('utf-8')


def _parser_reply(text, target='', client=None):
    text = text.lstrip('\ufeff').strip()
    try: return _json(text)
    except ValueError: pass
    if _http_url(text): return {'code':200,'url':text}
    if text.startswith('#EXTM3U') and _http_url(target): return {'code':200,'url':target,'type':'m3u8'}
    if client is not None:
        # V7 服务端解：解析器返回 base64(RSA) 时交给 crypto.php?action=parse_decrypt
        try:
            obj = client.parse_decrypt(text)
            inner = obj.get('text') if isinstance(obj,dict) else None
            if isinstance(inner,str) and inner.strip():
                try: return _json(inner)
                except ValueError:
                    if _http_url(inner.strip()): return {'code':200,'url':inner.strip()}
            data = obj.get('data') if isinstance(obj,dict) else None
            if isinstance(data,dict): return data
            if isinstance(data,str):
                try: return _json(data)
                except ValueError:
                    if _http_url(data.strip()): return {'code':200,'url':data.strip()}
        except Exception:
            pass
    return _json(_rsa_decode(text))


def _play_data(obj, inherited=None, depth=0):
    if depth>5: return None
    if isinstance(obj,list):
        for entry in obj:
            found = _play_data(entry,inherited,depth+1)
            if found: return found
        return None
    if isinstance(obj,str): return {'url':obj,'header':_headers(inherited),'type':''} if _http_url(obj) else None
    if not isinstance(obj,dict): return None
    if obj.get('code') is not None and str(obj['code']) not in ('1','200'): return None
    headers = _merge_headers(inherited,obj.get('header'),obj.get('headers'))
    ua = obj.get('UA') or obj.get('ua') or obj.get('user_agent')
    if ua: headers = _merge_headers(headers,{'User-Agent':ua})
    referer = obj.get('referer') or obj.get('Referer')
    if referer: headers = _merge_headers(headers,{'Referer':referer})
    if _http_url(obj.get('url')): return {'url':obj['url'],'header':headers,'type':str(obj.get('type') or '')}
    return _play_data(obj.get('data'),headers,depth+1)


def _parser_target(api, origin):
    escaped = urllib.parse.quote(origin,safe='')
    return api.replace('{url}',escaped) if '{url}' in api else api+escaped


def _read_url(url, headers, timeout=8, limit=2*1024*1024):
    req = urllib.request.Request(url,headers=_merge_headers({'User-Agent':'Dart/3.13 (dart:io)','Accept-Encoding':'identity'},headers))
    with urllib.request.urlopen(req,timeout=max(0.1,timeout)) as response:
        body = response.read(limit+1)
        if len(body)>limit: raise ValueError('解析响应过大')
        return response.status,dict(response.headers),body,response.url


def _sniff_media(body):
    stripped = body.lstrip(b'\xef\xbb\xbf \t\r\n')
    if stripped.startswith(b'#EXTM3U'): return 'm3u8'
    if stripped.startswith((b'<',b'{',b'[')): return ''
    offset = 0
    while offset+8 <= min(len(body),128):
        size = int.from_bytes(body[offset:offset+4],'big')
        kind = body[offset+4:offset+8]
        header = 8
        if size == 1:
            if offset+16 > len(body): break
            size,header = int.from_bytes(body[offset+8:offset+16],'big'),16
        if size < header: break
        if kind in (b'ftyp',b'styp') and size >= header+8: return 'mp4'
        if kind in (b'moof',b'moov',b'mdat',b'sidx'): return 'mp4'
        if kind not in (b'free',b'skip',b'wide') or offset+size > len(body): break
        offset += size
    if body.startswith(b'\x1aE\xdf\xa3'): return 'webm'
    if body.startswith(b'FLV'): return 'flv'
    if body.startswith(b'ID3') or (len(body)>1 and body[0]==255 and body[1]&246==240): return 'audio'
    for offset in range(max(0,min(188,len(body)-376))):
        if body[offset] == body[offset+188] == body[offset+376] == 71: return 'ts'
    return ''


def _probe_media(url, headers, timeout=4):
    # Limit the read even if the upstream ignores Range. Never fetch whole videos.
    req = urllib.request.Request(url,headers=_merge_headers(headers,{'Range':'bytes=0-1023','Accept-Encoding':'identity'}))
    with urllib.request.urlopen(req,timeout=max(0.1,timeout)) as response:
        body = response.read(2048)
        kind = _sniff_media(body)
        if not kind: raise ValueError('媒体探测未通过：未识别到播放列表或媒体头')
        return response.url,kind


class Spider(BaseSpider):
    def getName(self): return '大师兄V7秒播'
    def init(self, extend=''):
        wex, key = [], CONFIG_KEY
        if isinstance(extend, dict):
            value = extend.get('wex') or extend.get('wexSiteUrl') or extend.get('wex_url')
            if isinstance(value, str): wex = [value]
            elif isinstance(value, (list, tuple)): wex = [x for x in value if isinstance(x, str)]
            key = str(extend.get('config') or extend.get('key') or CONFIG_KEY)
        elif isinstance(extend, str) and extend.strip():
            try:
                obj = _json(extend)
            except ValueError:
                obj = None
            if isinstance(obj, dict):
                value = obj.get('wex') or obj.get('wexSiteUrl') or obj.get('wex_url')
                if isinstance(value, str): wex = [value]
                key = str(obj.get('config') or obj.get('key') or CONFIG_KEY)
            else:
                key = extend.strip()
        self.client = V7Client(wex or WEX_SITES, key)
    def _api(self):
        if not hasattr(self,'client'): self.client = V7Client()
        return self.client
    def _catalog_cached(self, key, loader, ttl=300):
        cache = self.__dict__.setdefault('_catalog_cache', {})
        saved = cache.get(key)
        now = time.monotonic()
        if saved and now-saved[0] < ttl:
            return saved[1]
        try:
            value = loader()
            cache[key] = (now, value)
            return value
        except Exception:
            # A stale catalog is useful when its metadata endpoint is unavailable.
            if saved:
                return saved[1]
            raise
    @staticmethod
    def _object_list(value):
        if not isinstance(value, list):
            raise ValueError('分类数据格式无效')
        return [x for x in value if isinstance(x, dict)]
    def _navigation(self):
        def load():
            return self._object_list(self._api().nav().get('data'))
        try:
            return self._catalog_cached('nav', load, 1800)
        except Exception:
            return [{'type_id':i, 'type_name':n, 'type_extend':{}}
                    for i,n in ((1,'电影'),(2,'剧集'),(3,'综艺'),(4,'动漫'),
                                (63,'短剧'),(64,'AI漫剧'),(62,'少儿'),(58,'直播'))]
    def _home_sections(self):
        def load():
            data = self._api().home().get('data')
            if not isinstance(data, dict):
                raise ValueError('首页板块格式无效')
            return self._object_list(data.get('videos'))
        return self._catalog_cached('home', load, 180)
    def _ranking_tabs(self):
        def load():
            return self._object_list(self._api().call('rank_list').get('data'))
        return self._catalog_cached('ranks', load, 1800)
    @staticmethod
    def _clean_text(value):
        return html.unescape(re.sub(r'<[^>]*>', '', str(value or ''))).strip()
    @classmethod
    def _cards(cls, rows):
        output, seen = [], set()
        for row in rows if isinstance(rows, list) else []:
            if not isinstance(row, dict) or row.get('vod_id') is None:
                continue
            key = str(row['vod_id'])
            if key in seen:
                continue
            seen.add(key)
            card = dict(row)
            for name in ('vod_name','vod_remarks','vod_blurb','type_name'):
                if name in card:
                    card[name] = cls._clean_text(card[name])
            output.append(card)
        return output
    @staticmethod
    def _filter_values(value):
        if isinstance(value, str):
            value = re.split(r'[,，\n|]', value)
        if not isinstance(value, (list,tuple)):
            return []
        output, seen = [], set()
        for item in value:
            item = str(item).strip()
            if item and item not in seen and item != '全部':
                seen.add(item)
                output.append({'n':item, 'v':item})
        return output
    @classmethod
    def _category_filters(cls, category):
        extend = category.get('type_extend') or {}
        if not isinstance(extend, dict):
            extend = {}
        filters = []
        for field, label in (('class','类型'),('area','地区'),('lang','语言'),('year','年份')):
            values = cls._filter_values(extend.get(field))
            if values:
                filters.append({'key':field, 'name':label,
                                'value':[{'n':'全部','v':''}]+values})
        # Only publish order values established by the native request captures.
        filters.append({'key':'order','name':'排序',
                        'value':[{'n':o,'v':o} for o in ('最新','最热','评分')]})
        return filters
    def homeContent(self, filter=False):
        categories, filters, seen = [], {}, set()
        for item in self._navigation():
            tid = str(item.get('type_id',''))
            if not tid.isdigit() or tid in seen:
                continue
            seen.add(tid)
            categories.append({'type_id':tid, 'type_name':self._clean_text(item.get('type_name')) or tid})
            filters[tid] = self._category_filters(item)
        # These are explicitly named views of real server lists, not invented taxonomies.
        for prefix, label, loader in (('rank','榜单·',self._ranking_tabs),
                                      ('home','推荐·',self._home_sections)):
            try:
                entries = loader()
            except Exception:
                entries = []
            for item in entries:
                ident = str(item.get('id',''))
                tid = prefix+':'+ident
                if not ident.isdigit() or tid in seen:
                    continue
                seen.add(tid)
                categories.append({'type_id':tid, 'type_name':label+self._clean_text(item.get('name') or ident)})
        result = {'class':categories}
        if filter:
            result['filters'] = filters
        return result
    def homeVideoContent(self):
        rows = []
        for section in self._home_sections():
            rows.extend(section.get('vlist') or [])
        return {'list':self._cards(rows)}
    @staticmethod
    def _positive_int(value, default=1):
        try:
            value = int(value)
            return value if value > 0 else default
        except (ValueError,TypeError):
            return default
    @classmethod
    def _page(cls, obj):
        rows = cls._cards(obj.get('data'))
        limit = cls._positive_int(obj.get('limit'), len(rows) or 20)
        total = max(len(rows), cls._positive_int(obj.get('total'), len(rows)))
        return {'list':rows,'page':cls._positive_int(obj.get('page')),
                'pagecount':cls._positive_int(obj.get('pagecount'), max(1,(total+limit-1)//limit)),
                'limit':limit,'total':total}
    @classmethod
    def _local_page(cls, rows, page, size=21):
        rows = cls._cards(rows)
        return {'list':rows[(page-1)*size:page*size], 'page':page,
                'pagecount':max(1,(len(rows)+size-1)//size), 'limit':size, 'total':len(rows)}
    def categoryContent(self, tid, pg, filter=False, extend=None):
        page = self._positive_int(pg)
        tid = str(tid)
        if tid.startswith('home:'):
            ident = tid.split(':',1)[1]
            sections = self._home_sections()
            rows = next((s.get('vlist') or [] for s in sections if str(s.get('id')) == ident), [])
            return self._local_page(rows, page)
        if tid.startswith('rank:'):
            ident = tid.split(':',1)[1]
            if not ident.isdigit():
                raise ValueError('榜单ID无效')
            def load():
                # rank_video_list pg is unverified; paginate the actual returned list locally.
                return self._object_list(self._api().call('rank_video_list',{'id':int(ident)}).get('data'))
            return self._local_page(self._catalog_cached('rank:'+ident, load, 120), page)
        if not tid.isdigit():
            raise ValueError('分类ID无效')
        filters = {k:v for k,v in (extend or {}).items() if k in ('class','area','lang','year','order')}
        return self._page(self._api().video_list(int(tid),page,**filters))
    def searchContent(self, key, quick=False, pg=1):
        return self._page(self._api().search(key,self._positive_int(pg)))
    def detailContent(self, ids):
        return {'list':[_build_play_groups(self._api().detail(_video_id(ids))['data']['vod_info'])]}
    def _resolve_play(self, meta):
        deadline = time.monotonic()+25
        origin = meta['u']
        headers = _merge_headers({'User-Agent':'Dart/3.13 (dart:io)'},meta.get('h'))
        failures = []
        candidate = None
        def verified(play):
            remaining = deadline-time.monotonic()
            if remaining<=0: raise ValueError('解析达到总时限')
            merged = _merge_headers(headers,play.get('header'))
            url,kind = _probe_media(play['url'],merged,min(4,remaining))
            return {'parse':0,'playUrl':'','url':url,'header':merged,'type':kind,'format':'hls' if kind=='m3u8' else kind}
        if meta.get('m')!='parse' and _http_url(origin) and (_direct_url(origin) or not meta.get('p') and not _is_true(meta.get('s'))):
            try: return verified({'url':origin})
            except Exception as exc: failures.append(str(exc))
        if _is_true(meta.get('s')):
            try:
                reply = self._api().call('secret_parse_api_url',{'url':origin,'player_code':meta.get('c','')})
                play = _play_data(reply)
                if play: return verified(play)
                failures.append('原生解析未返回有效媒体地址')
            except Exception as exc: failures.append(str(exc))
        for api in meta.get('p',[])[:5]:
            remaining = deadline-time.monotonic()
            if remaining<=0: break
            try:
                target = _parser_target(api,origin)
                _,_,body,_ = _read_url(target,headers,min(8,remaining))
                play = _play_data(_parser_reply(body.decode('utf-8-sig'),target,self._api()))
                if not play: raise ValueError('解析未返回有效媒体地址')
                if not candidate: candidate = play
                return verified(play)
            except Exception as exc: failures.append(str(exc))
        if meta.get('m')=='parse' and _direct_url(origin):
            try: return verified({'url':origin})
            except Exception as exc: failures.append(str(exc))
        if not meta.get('p') and not _is_true(meta.get('s')) and _http_url(origin) and not _direct_url(origin):
            return {'parse':1,'playUrl':'','url':origin,'header':headers}
        if candidate and _http_url(candidate.get('url')):
            # 探测失败但确实拿到了播放地址：交给客户端直接尝试（如字节云仅认终端 IP）。
            return {'parse':1,'playUrl':'','url':candidate['url'],
                    'header':_merge_headers(headers,candidate.get('header'))}
        raise ValueError('该线路当前未取得可验证的媒体，可切换其他线路。'+(' 最后错误：'+failures[-1][:160] if failures else ''))
    def playerContent(self, flag, pid, vipFlags=None):
        if not isinstance(pid,str) or not pid.startswith(_PLAY_PREFIX):
            if not _direct_url(pid): raise ValueError('播放地址无效')
            return {'parse':0,'playUrl':'','url':pid,'header':{'User-Agent':'Dart/3.13 (dart:io)'}}
        key = hashlib.sha256(pid.encode()).hexdigest()
        guard = self.__dict__.setdefault('_play_guard', threading.Lock())
        with guard:
            cache = self.__dict__.setdefault('_play_cache', {})
            flights = self.__dict__.setdefault('_play_flights', {})
            flight = flights.setdefault(key, [threading.Lock(), 0])
            flight[1] += 1
        try:
            with flight[0]:
                with guard:
                    saved = cache.get(key)
                if saved and time.monotonic() - saved[0] < 60:
                    return dict(saved[1], header=dict(saved[1]['header']))
                result = self._resolve_play(_unpack_play(pid))
                with guard:
                    cache.pop(key, None)
                    if len(cache) >= 128:
                        cache.pop(next(iter(cache)))
                    cache[key] = (time.monotonic(), dict(result, header=dict(result['header'])))
                return result
        finally:
            with guard:
                flight[1] -= 1
                if not flight[1]:
                    flights.pop(key, None)
    def isVideoFormat(self,url): return isinstance(url,str) and (url.startswith(_PLAY_PREFIX) or _direct_url(url))
    def manualVideoCheck(self): return False
    def localProxy(self,param): return None
    def destroy(self): pass
