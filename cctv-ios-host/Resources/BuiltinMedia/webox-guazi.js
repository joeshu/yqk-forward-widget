// aiwex.json 的「瓜子┃秒播」，沿用原 WeBox 源的收藏和选集标识。
WeBox.define({
 api:"1.5",id:"dev.webox.native.guazi",name:"瓜子",version:"1.0.7",allowHttp:true,requires:["crypto"],
 cache:{list:120,detail:30,filters:3600},
 async filters(ctx,req){return guaziFilters();},
 async list(ctx,req){return guaziClient(ctx).list(req);},
 async search(ctx,req){return guaziClient(ctx).search(req);},
 async detail(ctx,req){return guaziClient(ctx).detail(req);},
 async play(ctx,req){return guaziClient(ctx).play(req);}
});
function guaziClient(ctx) {
  // 登录态由源私有存储共享；请求和取消必须使用这次调用的 ctx。
  return createGuazi(ctx);
}

class GuaziError extends Error {
  constructor(code, message, details, flags) {
    super(message);
    this.code = code;
    this.details = details;
    Object.assign(this, flags);
  }
}

function createGuazi(ctx){
 function parseJson(v){return typeof v==='string'?JSON.parse(v):v;}
 async function guaziPost(url,text,options={}){
  ctx.signal.throwIfAborted();
   const r=await ctx.http.post(url,{text,headers:options.headers||{},responseType:'text',timeoutMs:options.timeoutMs||5000});
  return r;
 }
const API_UA = 'okhttp/3.12.0';
const MEDIA_UA = 'Lavf/57.83.100';
const MEDIA_REFERER = 'http://WJiZxLXA2.com/';

const FALLBACK_HOSTS = [
  'https://api.anctjd.com',
  'https://apinew.uozvr.com',
  'https://api.h27sq4f.com',
  'https://api.wbhxjjv.com',
  'https://sdapi.e2wu4ht.com',
  'https://sdapi.7wstgq6.com',
  'https://api.w32z7vtd.com',
  'https://api.6a7nnf7.com',
  'https://api.umygrx3.com',
  'https://api.rmedphk.com'
];

const CONTROL_URLS = [
  'https://api.rqqakqyn.com'
];

const AES_KEY = 'OITxa5OqAYjhswxx';
const AES_IV = 'rCMNwZASNBKZ8mXV';
const DEVICE_OLD_KEY = 'aLFBMWpxBrIDAD1Si/KVvm41';

const RSA_PUBLIC_KEY = `-----BEGIN PUBLIC KEY-----
MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDUM5+/y8sPsWkd1/RQS64X259E
UwxFXFE5HlA65MqrxnPs0JqoSRojSDy5QhwvROlaD6TwRQHKMY2OAZ6SnQeUJsCh
TEFIR9qUkwrs3/MVUMxjsv6JS6Oe/juclyJGTgVmDhB55EafXsD0SQYVj/QXXsxR
6ewR5E2kL52yAAD4yQIDAQAB
-----END PUBLIC KEY-----`;

const RSA_PRIVATE_KEY = `-----BEGIN PRIVATE KEY-----
MIICdgIBADANBgkqhkiG9w0BAQEFAASCAmAwggJcAgEAAoGAe6hKrWLi1zQmjTT1
ozbE4QdFeJGNxubxld6GrFGximxfMsMB6BpJhpcTouAqywAFppiKetUBBbXwYsYU
1wNr648XVmPmCMCy4rY8vdliFnbMUj086DU6Z+/oXBdWU3/b1G0DN3E9wULRSwcK
ZT3wj/cCI1vsCm3gj2R5SqkA9Y0CAwEAAQKBgAJH+4CxV0/zBVcLiBCHvSANm0l7
HetybTh/j2p0Y1sTXro4ALwAaCTUeqdBjWiLSo9lNwDHFyq8zX90+gNxa7c5EqcW
V9FmlVXr8VhfBzcZo1nXeNdXFT7tQ2yah/odtdcx+vRMSGJd1t/5k5bDd9wAvYdI
DblMAg+wiKKZ5KcdAkEA1cCakEN4NexkF5tHPRrR6XOY/XHfkqXxEhMqmNbB9U34
saTJnLWIHC8IXys6Qmzz30TtzCjuOqKRRy+FMM4TdwJBAJQZFPjsGC+RqcG5UvVM
iMPhnwe/bXEehShK86yJK/g/UiKrO87h3aEu5gcJqBygTq3BBBoH2md3pr/W+hUM
WBsCQQChfhTIrdDinKi6lRxrdBnn0Ohjg2cwuqK5zzU9p/N+S9x7Ck8wUI53DKm8
jUJE8WAG7WLj/oCOWEh+ic6NIwTdAkEAj0X8nhx6AXsgCYRql1klbqtVmL8+95KZ
K7PnLWG/IfjQUy3pPGoSaZ7fdquG8bq8oyf5+dzjE/oTXcByS+6XRQJAP/5ciy1b
L3NhUhsaOVy55MHXnPjdcTX0FaLi+ybXZIfIQ2P4rb19mVq1feMbCXhz+L1rG8oa
t5lYKfpe8k83ZA==
-----END PRIVATE KEY-----`;

const CACHE_KEY = 'guazi_new_auth_v3';
const AUTH_PROFILE = 'GZ0313/3.0.6.4';

const state = {
  hosts: FALLBACK_HOSTS.slice(),
  hostIndex: 0,
  deviceId: '',
  deviceKey: '',
  token: '',
  tokenId: '',
  refreshedAt: 0,
  profile: ''
};

function pad4(num) {
  return ('000' + num.toString(16)).slice(-4);
}

function apiJsonStringify(obj) {
  return JSON.stringify(obj).replace(/[^\x00-\x7F]/g, (ch) => '\\u' + pad4(ch.charCodeAt(0)));
}

function md5Upper(str){return ctx.crypto.md5(str).toUpperCase();}

function base64DecodeToStr(s){try{return ctx.crypto.base64Decode(s);}catch(e){return '';}}
function aesEncryptHex(s, key, iv) {
  return ctx.crypto.aesEncrypt(s, key, iv, { outputEncoding: 'hex' }).toUpperCase();
}
function aesDecryptHex(s,key,iv){return ctx.crypto.aesDecrypt(s,key,iv,{inputEncoding:'hex',outputEncoding:'utf8'});}
function rsaEncryptText(s){return ctx.crypto.rsaEncrypt(s,RSA_PUBLIC_KEY);}
function rsaDecryptText(ciphertext) {
  const bytes = typeof atob === 'function' ? atob(ciphertext) : null;
  if (!bytes || bytes.length <= 128) return ctx.crypto.rsaDecrypt(ciphertext, RSA_PRIVATE_KEY);
  const parts = [];
  // 瓜子的 RSA 响应可能由多个 1024-bit 密文块组成。
  for (let offset = 0; offset < bytes.length; offset += 128) {
    parts.push(ctx.crypto.rsaDecrypt(btoa(bytes.slice(offset, offset + 128)), RSA_PRIVATE_KEY));
  }
  return parts.join('');
}

function requestCipher() {
  // 老版本兼容桥只暴露 ctx.crypto。现版宿主为每个请求单独生成 AES 参数。
  if (typeof crypto === 'undefined' || typeof crypto.getRandomValues !== 'function') {
    return { key: AES_KEY, iv: AES_IV };
  }
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  const hex = Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
  return { key: hex.slice(0, 16), iv: hex.slice(16) };
}
function currentHost() {
  return state.hosts[state.hostIndex];
}

function rotateHost() {
  state.hostIndex = (state.hostIndex + 1) % state.hosts.length;
}

function buildHeaders() {
  return {
    'User-Agent': API_UA,
    'code': 'GZ0313',
    'deviceId': state.deviceId,
    'lang': 'zh_cn',
    'Cache-Control': 'no-cache',
    'Content-Type': 'application/x-www-form-urlencoded',
    'Version': '2610029',
    'PackageName': 'com.ffa50da8a6.uf5ae0671c.p1bea7eaa820261203',
    'Ver': '3.0.6.4',
    'api-ver': '3.0.6.4',
    'Referer': currentHost()
  };
}

function initDevice() {
  let deviceId = '';
  for (let i = 0; i < 15; i++) {
    deviceId += Math.floor(Math.random() * 10).toString();
  }

  let deviceKey = '';
  const hexChars = '0123456789ABCDEF';
  for (let i = 0; i < 40; i++) {
    deviceKey += hexChars[Math.floor(Math.random() * 16)];
  }

  state.deviceId = deviceId;
  state.deviceKey = deviceKey;
}

async function loadAuth() {
  const saved = await ctx.store.get(CACHE_KEY);
  if (saved && typeof saved === 'object') {
    for (const key of ['deviceId', 'deviceKey', 'token', 'tokenId']) {
      if (typeof saved[key] === 'string') state[key] = saved[key];
    }
    state.refreshedAt = Number(saved.refreshedAt) || 0;
    state.profile = typeof saved.profile === 'string' ? saved.profile : '';
  }
  if (!state.deviceId || !state.deviceKey) {
    initDevice();
    state.token = '';
    state.tokenId = '';
    state.refreshedAt = 0;
    await saveAuth();
  }
}

async function saveAuth() {
  await ctx.store.set(CACHE_KEY, {
    deviceId: state.deviceId,
    deviceKey: state.deviceKey,
    token: state.token,
    tokenId: state.tokenId,
    refreshedAt: state.refreshedAt,
    profile: state.profile
  });
}
async function fetchLatestHosts() {
  for (const controlUrl of CONTROL_URLS) {
    ctx.signal.throwIfAborted();
    try {
      const resp = await guaziPost(
        controlUrl + '/gz/initialize/getApiUrlList?parameter=key',
        '',
        {
          headers: {
            'User-Agent': API_UA,
            'Content-Type': 'application/x-www-form-urlencoded'
          }, timeoutMs:4000
        }
      );

      if (resp.status !== 200) continue;
      const body = typeof resp.data === 'string' ? parseJson(resp.data) : resp.data;
      if (!body || Number(body.code) !== 200 || !body.data) continue;

      // An AES ciphertext also decodes as Base64, but its bytes are not JSON.
      // Try AES after JSON parsing fails, rather than only after an empty decode.
      let parsedData = null;
      for (const decode of [
        () => base64DecodeToStr(String(body.data)),
        () => ctx.crypto.aesDecrypt(String(body.data),AES_KEY,AES_IV,{inputEncoding:'base64',outputEncoding:'utf8'})
      ]) {
        try {
          const value = JSON.parse(decode());
          if (value && typeof value === 'object') { parsedData = value; break; }
        } catch (e) {ctx.signal.throwIfAborted();}
      }
      if (!parsedData) continue;

      let rawHosts = null;
      if (Array.isArray(parsedData) && parsedData.length) {
        rawHosts = parsedData;
      } else if (typeof parsedData === 'object') {
        for (const key of ['list', 'urls', 'data', 'hosts']) {
          if (Array.isArray(parsedData[key]) && parsedData[key].length) {
            rawHosts = parsedData[key];
            break;
          }
        }
      }

      if (rawHosts) {
        const validHosts = rawHosts
          .map(item => typeof item === 'string' ? item.trim().replace(/\/+$/, '') : '')
          .filter(item => /^https:\/\/[\w.-]+(?::\d+)?$/i.test(item));

        if (validHosts.length) {
          state.hosts = [...new Set([...validHosts, ...FALLBACK_HOSTS])];
          state.hostIndex = 0;
          return;
        }
      }
    } catch (e) {ctx.signal.throwIfAborted();}
  }
}

let hostsReady = false,lastGoodHost='';
async function rememberHost(value){
 const host=currentHost();if(host!==lastGoodHost){await ctx.store.set('guazi_good_host_v1',host);lastGoodHost=host;}
 return value;
}
async function preferKnownHost(){
 const host=await ctx.store.get('guazi_good_host_v1'),index=state.hosts.indexOf(host);
 if(index>=0){state.hostIndex=index;lastGoodHost=host;}
}
async function ensureHosts() {
  if (hostsReady) return;
  const saved=await ctx.store.get('guazi_hosts_v2');
  if (saved && saved.until > Date.now() && Array.isArray(saved.hosts) && saved.hosts.length &&
      saved.hosts.every(host => typeof host === 'string' && /^https:\/\/[\w.-]+(?::\d+)?$/i.test(host))) {
    state.hosts = saved.hosts;
    await preferKnownHost();
    hostsReady = true;
    return;
  }
  try {
    await fetchLatestHosts();
    await ctx.store.set('guazi_hosts_v2',{hosts:state.hosts,until:Date.now()+6*3600000});
  } catch (e) {ctx.signal.throwIfAborted();}
  await preferKnownHost();
  hostsReady = true;
}

async function applyAuth(authData) {
  const token = String((authData && authData.token) || '');
  if (!token) ctx.fail('INVALID_RESPONSE', '瓜子认证响应未返回会话', { stage: 'auth' });
  state.token = token;

  const tokenId = String(authData.app_user_id || authData.token_id || '');
  if (tokenId) state.tokenId = tokenId;

  state.refreshedAt = Date.now();
  state.profile = AUTH_PROFILE;
  await saveAuth();
}

async function signUp() {
  const data = await rawApiRequest(
    '/App/Authentication/Device/signUp',
    {
      new_key: state.deviceKey,
      old_key: DEVICE_OLD_KEY,
      recommend_id: ''
    },
    { isAuth: true }
  );
  await applyAuth(data);
}

async function signIn() {
  const data = await rawApiRequest(
    '/App/Authentication/Device/signIn',
    {
      new_key: state.deviceKey,
      old_key: DEVICE_OLD_KEY
    },
    { isAuth: true, anonymous: true }
  );
  await applyAuth(data);
}

async function refreshToken() {
  const data = await rawApiRequest(
    '/App/Authentication/Authenticator/refresh',
    {},
    { isAuth: true }
  );
  await applyAuth(data);
}

async function ensureToken(force) {
  if (!state.deviceId) await loadAuth();
  const age = Date.now() - state.refreshedAt;
  if (!force && state.token && state.profile === AUTH_PROFILE && age >= 0 && age < 30 * 60 * 1000) return;

  if (!state.token) {
    try {
      await signUp();
    } catch (e) {
      ctx.signal.throwIfAborted();
      if (!e?.canSignIn) throw e;
      await signIn();
    }
    return;
  }

  try {
    await refreshToken();
  } catch (e) {
    ctx.signal.throwIfAborted();
    if (!e?.authRejected) throw e;
    await signIn();
  }
}

function dictToURI(dict) {
  const parts = [];
  for (const key in dict) {
    parts.push(encodeURIComponent(key) + '=' + encodeURIComponent(dict[key]));
  }
  return parts.join('&');
}

async function rawApiRequest(path, params = {}, options = {}) {
  ctx.signal.throwIfAborted();
  const stage = options.isAuth ? 'auth' : path.split('/').pop();
  if (!options.isAuth) await ensureToken(false);
  await ensureHosts();

  const payload = Object.assign({}, params);
  if (payload.token !== undefined) payload.token = state.token;
  if (payload.token_id !== undefined) payload.token_id = state.tokenId;
  const { key, iv } = requestCipher();
  const form = {
    token_id: '', token: options.anonymous ? '' : state.token, phone_type: '1',
    request_key: aesEncryptHex(apiJsonStringify(payload), key, iv), app_id: '1',
    time: String(Math.floor(Date.now() / 1000)), keys: rsaEncryptText(JSON.stringify({ iv, key }))
  };
  const signatureInput = Object.entries(form).map(([name, value]) => name + '=' + value).join(',');
  form.signature = md5Upper(signatureInput + '*&zvdvdvddbfikkkumtmdwqppp?|4Y!s!2br');
  form.phone_model = 'xiaomi-25031|Android13|1080x2400';
  form.ad_version = '1';
  const body = dictToURI(form);

  let failure;
  for (let attempt = 0; attempt < Math.min(3, state.hosts.length); attempt++) {
    let response;
    try {
      response = await guaziPost(currentHost() + path, body, { headers: buildHeaders() });
    } catch (_) {
      ctx.signal.throwIfAborted();
      failure = new GuaziError('NETWORK', '瓜子接口连接失败', { stage, recoverable: true });
      rotateHost();
      continue;
    }
    const status = response.status;
    if (status === 429) throw new GuaziError('RATE_LIMITED', '瓜子接口请求过于频繁', { stage, httpStatus: status });
    if (status === 401 && !options.isAuth && !options.authRetried) {
      await ensureToken(true);
      return rawApiRequest(path, params, { ...options, authRetried: true });
    }
    if (status === 401 || status === 403) {
      throw new GuaziError('AUTH_REQUIRED', '瓜子接口拒绝了当前会话', { stage, httpStatus: status }, { authRejected: status === 401 });
    }
    if (status < 200 || status >= 300) {
      failure = new GuaziError('NETWORK', '瓜子接口请求失败', { stage, httpStatus: status, recoverable: true });
      rotateHost();
      continue;
    }

    let envelope;
    try {
      envelope = parseJson(response.data);
    } catch (_) {
      failure = new GuaziError('INVALID_RESPONSE', '瓜子接口未返回有效 JSON', { stage });
      rotateHost();
      continue;
    }
    if (!envelope || typeof envelope !== 'object') {
      throw new GuaziError('INVALID_RESPONSE', '瓜子接口返回格式异常', { stage });
    }
    if (envelope.code != null && Number(envelope.code) !== 200) {
      const message = String(envelope.msg || envelope.message || '');
      const code = Number(envelope.code);
      const authRejected = code === 401 || /token|会话失效|登录过期|未登录|未认证/i.test(message);
      if (authRejected && !options.isAuth && !options.authRetried) {
        await ensureToken(true);
        return rawApiRequest(path, params, { ...options, authRetried: true });
      }
      if (code === 429 || /频繁|限流/.test(message)) {
        throw new GuaziError('RATE_LIMITED', '瓜子接口请求过于频繁', { stage });
      }
      const unavailableCloud = path === '/App/Resource/Vurl/show' && /(?:当前|该)?线路(?:暂时|暂)?未(?:开放|开通|启用)/.test(message);
      const notFound = code === 404 || /未找到|不存在|暂无/.test(message) || unavailableCloud;
      throw new GuaziError(
        authRejected || code === 403 ? 'AUTH_REQUIRED' : notFound ? 'NOT_FOUND' : 'INVALID_RESPONSE',
        '瓜子接口未返回可用数据', { stage },
        { authRejected, canSignIn: /用户已(?:经)?存在|设备号登入|设备已注册/.test(message) }
      );
    }

    const data = envelope.data;
    if (!data || typeof data !== 'object' || Array.isArray(data)) {
      throw new GuaziError('INVALID_RESPONSE', '瓜子接口响应缺少数据', { stage });
    }
    if (!data.response_key) return rememberHost(data);
    let decoded;
    try {
      const responseCipher = data.keys ? parseJson(rsaDecryptText(data.keys)) : { key, iv };
      decoded = parseJson(aesDecryptHex(data.response_key, responseCipher.key, responseCipher.iv));
    } catch (_) {
      ctx.signal.throwIfAborted();
      throw new GuaziError('INVALID_RESPONSE', '瓜子接口响应解码失败', { stage });
    }
    if (!decoded || typeof decoded !== 'object' || Array.isArray(decoded)) {
      throw new GuaziError('INVALID_RESPONSE', '瓜子接口解码后格式异常', { stage });
    }
    return rememberHost(decoded);
  }
  throw failure || new GuaziError('NETWORK', '瓜子接口无法连接', { stage });
}


 function number(cursor){
  if(cursor===null)return 1;
  if(typeof cursor!=="string"||!/^([1-9]\d*)$/.test(cursor)||!Number.isSafeInteger(Number(cursor)))ctx.fail("INVALID_RESPONSE","分页游标无效");
  return Number(cursor);
 }
 function httpUrl(value) {
  if (typeof value !== 'string') return '';
  const url = value.trim();
  return /^https?:\/\/[^\s/@]+(?:[/?#][^\s]*)?$/i.test(url) ? url : '';
 }
 function displayText(...values) {
  for (const value of values) {
    const text = String(value ?? '').trim();
    if (text && text !== '0') return text;
  }
  return '';
 }
 function card(item) {
  const id = String(item?.vod_id ?? '').trim();
  const title = String(item?.vod_name ?? '').trim();
  if (!id || !title) ctx.fail('INVALID_RESPONSE', '瓜子目录条目缺少片名或编号');
  const poster = httpUrl(item.vod_pic);
  const subtitle = displayText(item.new_continue, item.vod_continu);
  return {
    id, title: title.slice(0, 240), kind: 'unknown',
    ...(poster ? { poster } : {}),
    ...(subtitle ? { subtitle: subtitle.slice(0, 1024) } : {})
  };
 }
 function page(res, n, size) {
  if (!Array.isArray(res.list)) ctx.fail('INVALID_RESPONSE', '瓜子列表格式无效');
  const total = Number(res.total);
  const hasTotal = res.total != null && res.total !== '' && Number.isFinite(total) && total >= 0;
  const more = res.list.length > 0 && (hasTotal ? n * size < total : res.list.length >= size);
  return { items: res.list.map(card), nextCursor: more ? String(n + 1) : null };
 }
 async function list(req){
  const f=req.filters||{},category=f.category||'hot',n=number(req.cursor);
  if(!TAB_IDS.includes(category))ctx.fail("INVALID_RESPONSE","分类无效");
  const type=f['type_'+category];
  return page(await rawApiRequest('/App/IndexList/indexList',{
   area:f.area||'0',year:f.year||'0',sort:f.sort||(category==='hot'?'d_hits':'d_id'),pageSize:'30',page:String(n),tid:type|| (category==='hot'?'0':category)
  }),n,30);
 }
 async function search(req){
  const query=String(req.query||'').trim();if(!query)return {items:[],nextCursor:null};
  let n,previous='';
  const cursor=typeof req.cursor==='string'&&/^g1:([1-9]\d*):([0-9A-F]{32}):([0-9A-F]{32})$/.exec(req.cursor);
  if(cursor){
   n=number(cursor[1]);
   if(cursor[2]!==md5Upper(query))ctx.fail('INVALID_RESPONSE','搜索分页与关键词不匹配');
   previous=cursor[3];
  }else n=number(req.cursor);
  const res=await rawApiRequest('/App/Index/findMoreVod',{keywords:query,order_val:'1',page:String(n)});
  if(!Array.isArray(res.list))ctx.fail("INVALID_RESPONSE","搜索格式无效");
  const items=res.list.map(card),fingerprint=md5Upper(JSON.stringify(items.map(item=>item.id).sort()));
  // Some current backends ignore page and return the same 99 hits forever.
  // Carry the preceding ID-set digest across runtimes and stop exact repeats.
  if(previous&&previous===fingerprint)return {items:[],nextCursor:null};
  return {items,nextCursor:items.length?'g1:'+String(n+1)+':'+md5Upper(query)+':'+fingerprint:null};
 }
  async function tracks(id) {
    if (typeof id !== 'string' || !/^\d+$/.test(id)) ctx.fail('NOT_FOUND', '影片标识无效');
    let fallback = { list: [] };
    for (const cloud of ['2', '1', '3']) {
      try {
        const result = await rawApiRequest('/App/Resource/Vurl/show', { vurl_cloud_id: cloud, vod_d_id: id });
        if (!Array.isArray(result.list)) ctx.fail('INVALID_RESPONSE', '瓜子选集格式无效');
        if (result.list.length) return result;
        if (result.vodInfo) fallback = result;
      } catch (error) {
        ctx.signal.throwIfAborted();
        if (!(error instanceof GuaziError) || error.code !== 'NOT_FOUND') throw error;
      }
    }
    return fallback;
  }

  function episodeRows(items) {
    const seen = new Set();
    return items.map(item => {
      const id = String(item?.title || '').trim();
      if (!id || id.length > 1024 || seen.has(id)) ctx.fail('INVALID_RESPONSE', '源站选集标识缺失或重复');
      seen.add(id);
      return { id, name: id.slice(0, 240) };
    });
  }

  async function detail(req) {
    const result = await tracks(req.id);
    let info = result.vodInfo || {};
    if (!String(info.vod_name || '').trim()) {
      try {
        const data = await rawApiRequest('/App/IndexPlay/playInfo', {
          token_id: '', vod_id: req.id, mobile_time: Math.floor(Date.now() / 1000), token: ''
        });
        info = data.vodInfo || info;
      } catch (error) {
        ctx.signal.throwIfAborted();
        if (!(error instanceof GuaziError) || !['NOT_FOUND', 'INVALID_RESPONSE'].includes(error.code)) throw error;
        // Supplemental metadata must not hide the valid directory already loaded.
        if (!result.list.length) throw error;
      }
    }
    const title = String(info.vod_name || '').trim();
    const poster = httpUrl(info.vod_pic);
    const summary = String(info.vod_use_content || info.vod_content || '').trim();
    const subtitle = displayText(info.new_continue, info.vod_year);
    const episodes = episodeRows(result.list);
    return {
      id: req.id, kind: episodes.length > 1 ? 'series' : 'unknown',
      ...(title ? { title: title.slice(0, 240) } : {}),
      ...(poster ? { poster } : {}),
      ...(subtitle ? { subtitle: subtitle.slice(0, 1024) } : {}),
      ...(summary ? { summary: summary.slice(0, 65536) } : {}),
      groups: episodes.length ? [{ id: 'main', name: '瓜子专线', episodes }] : []
    };
  }

  function playbackParams(raw, quality) {
    const params = Object.create(null);
    // 源站参数可能已经编码。按原字节签名，不用 URLSearchParams 二次解码。
    for (const part of raw.split('&')) {
      const separator = part.indexOf('=');
      if (separator <= 0) continue;
      const name = part.slice(0, separator);
      if (!['__proto__', 'prototype', 'constructor'].includes(name)) {
        params[name] = part.slice(separator + 1);
      }
    }
    delete params._client_ts;
    if (params.vod_d_id && params.vurl_id) {
      params.vod_id = params.vod_d_id;
      delete params.vod_d_id;
      params.type = 'play';
    }
    params.resolution = quality;
    return params;
  }

  async function play(req) {
    if (req.groupId !== 'main' || typeof req.episodeId !== 'string' || !req.episodeId) {
      ctx.fail('NOT_FOUND', '选集无效');
    }
    if (req.refresh) await ensureToken(true);
    const result = await tracks(req.contentId);
    const rows = episodeRows(result.list);
    const index = rows.findIndex(item => item.id === req.episodeId);
    if (index < 0) ctx.fail('NOT_FOUND', '选集已变化，请重新打开详情');
    const choices = result.list[index].play;
    if (!choices || typeof choices !== 'object') return { sources: [] };

    const order = ['8k', '4k', '3840', '2160', '1440', '1080', '720', '480', '360', '240'];
    const qualities = [...new Set([...order, ...Object.keys(choices)])]
      .filter(quality => typeof choices[quality]?.param === 'string' && choices[quality].param.trim());
    if (!qualities.length) return { sources: [] };
    let referer = MEDIA_REFERER;
    if (playbackParams(choices[qualities[0]].param, qualities[0]).type === 'play') {
      try {
        const profile = await rawApiRequest('/App/UserInfo/getUserInfo');
        referer = httpUrl(profile.playRef) || MEDIA_REFERER;
      } catch (error) {
        ctx.signal.throwIfAborted();
        if (!(error instanceof GuaziError) || !['NOT_FOUND', 'INVALID_RESPONSE'].includes(error.code)) throw error;
      }
    }

    for (const quality of qualities.slice(0, 3)) {
      const params = playbackParams(choices[quality].param, quality);
      try {
        const data = await rawApiRequest('/App/Resource/VurlDetail/showOne', params);
        const url = httpUrl(data.url || data.play_url || data.m3u8_url);
        if (!url) continue;
        const mime = /\.m3u8(?:[?#]|$)/i.test(url) ? 'application/vnd.apple.mpegurl'
          : /\.mp4(?:[?#]|$)/i.test(url) ? 'video/mp4' : '';
        return { sources: [{
          id: 'main', name: '瓜子专线', url,
          ...(mime ? { mime } : {}),
          headers: { 'User-Agent': MEDIA_UA, Referer: referer, Origin: ctx.url.origin(referer) }
        }] };
      } catch (error) {
        ctx.signal.throwIfAborted();
        if (!(error instanceof GuaziError) || error.code !== 'NOT_FOUND') throw error;
      }
    }
    ctx.fail('INVALID_RESPONSE', '瓜子没有返回可用的播放地址', { stage: 'play' });
  }

  function operation(run) {
    return async req => {
      ctx.signal.throwIfAborted();
      try {
        return await run(req);
      } catch (error) {
        ctx.signal.throwIfAborted();
        if (error instanceof GuaziError) ctx.fail(error.code, error.message, error.details);
        throw error;
      }
    };
  }

  return { list: operation(list), search: operation(search), detail: operation(detail), play: operation(play) };
}
function makeYearFilter() {
  const values = [{ n: '全部', v: '0' }];
  for (let year = new Date().getFullYear(); year >= 1900; year--) {
    values.push({ n: String(year), v: String(year) });
  }

  return {
    key: 'year',
    name: '年份',
    value: values
  };
}

const AREA_FILTER = {
  key: 'area',
  name: '地区',
  value: [
    { n: '全部', v: '0' },
    { n: '大陆', v: '大陆' },
    { n: '香港', v: '香港' },
    { n: '台湾', v: '台湾' },
    { n: '美国', v: '美国' },
    { n: '韩国', v: '韩国' },
    { n: '日本', v: '日本' },
    { n: '英国', v: '英国' },
    { n: '法国', v: '法国' },
    { n: '泰国', v: '泰国' },
    { n: '印度', v: '印度' },
    { n: '其他', v: '其他' }
  ]
};

const SORT_FILTER = {
  key: 'sort',
  name: '排序',
  value: [
    { n: '最新入库', v: 'd_id' },
    { n: '热度优先', v: 'd_hits' },
    { n: '评分优先', v: 'd_score' }
  ]
};

const TYPE_FILTERS = {
  '1': { key: 'type', name: '类型', value: [
    { n: '全部', v: '0' }, { n: '动作', v: '5' }, { n: '喜剧', v: '6' },
    { n: '爱情', v: '7' }, { n: '科幻', v: '8' }, { n: '恐怖', v: '9' },
    { n: '剧情', v: '10' }, { n: '战争', v: '11' }, { n: '悬疑', v: '29' }
  ] },
  '2': { key: 'type', name: '类型', value: [
    { n: '全部', v: '0' }, { n: '国产', v: '12' }, { n: '香港', v: '13' },
    { n: '台湾', v: '14' }, { n: '欧美', v: '15' }, { n: '日本', v: '16' },
    { n: '韩国', v: '17' }, { n: '海外', v: '18' }, { n: '泰国', v: '19' }
  ] },
  '3': { key: 'type', name: '类型', value: [
    { n: '全部', v: '0' }, { n: '大陆', v: '22' }, { n: '日韩', v: '24' }
  ] },
  '4': { key: 'type', name: '类型', value: [
    { n: '全部', v: '0' }, { n: '中国', v: '30' }, { n: '日本', v: '31' },
    { n: '欧美', v: '33' }
  ] }
};

const TAB_IDS = ['hot', '1', '2', '4', '3', '64', '74', '33'];


function guaziFilters(){
 const categories=[['热门','hot'],['电影','1'],['电视剧','2'],['动漫','4'],['综艺','3'],['短剧','64'],['漫剧','74'],['欧美动漫','33']];
 const fields=[{key:'category',label:'分类',type:'select',default:'hot',options:categories.map(([label,value])=>({label,value}))}];
 function field(group,key,condition){return {key,label:group.name,type:'select',default:group.key==='sort'?'d_id':'',options:group.value.map(o=>({label:o.n,value:o.v==='0'?'':o.v})),...(condition?{showWhen:condition}:{})};}
 for(const key of Object.keys(TYPE_FILTERS))fields.push(field(TYPE_FILTERS[key],'type_'+key,{key:'category',equals:key}));
 fields.push(field(AREA_FILTER,'area'),field(makeYearFilter(),'year'),field(SORT_FILTER,'sort'));return fields;
}
