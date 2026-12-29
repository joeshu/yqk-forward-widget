import engine from './upstream/drpy2.js'

const DRPY_SHADOWED_GLOBALS = [
  'process', 'require', 'module', 'exports', 'global', 'globalThis',
  'window', 'self', 'top', 'parent', 'frames',
  'Function', 'eval', 'fetch', 'XMLHttpRequest', 'WebSocket', 'importScripts',
  'Buffer', 'Deno', 'Bun',
  '__hostLog', '__hostUUID', '__hostRandomBytes', '__hostStorage',
  '__hostListPackageFiles', '__hostReadPackageFile', '__hostFetchSync', '__hostFetch',
  '__hostSetTimeout', '__hostClearTimeout', '__hostSetInterval', '__hostClearInterval',
  '__cctvInvoke', '__cctvImport', '__cctvTransformSource', '__cctvActiveOptions'
]

function getNodeVM(){
  try{
    if(typeof globalThis.process==='object'&&globalThis.process&&typeof globalThis.process.getBuiltinModule==='function'){
      return globalThis.process.getBuiltinModule('node:vm')
    }
  }catch{}
  return null
}

function evalDrpyRuleInSandbox(code, extractExpr){
  const body = `var rule, __drpyDefault, plugin;\n${code}\n;(${extractExpr});`
  const nodeVM = getNodeVM()
  let _raw
  if(nodeVM && typeof nodeVM.createContext === 'function' && typeof nodeVM.runInContext === 'function'){
    const sandbox = Object.create(null)
    const ctx = nodeVM.createContext(sandbox, { codeGeneration: { strings: false, wasm: false } })
    _raw = nodeVM.runInContext(body, ctx, { timeout: 2000 })
  }else{
    const evaluator = new Function(...DRPY_SHADOWED_GLOBALS, `var rule, __drpyDefault, plugin;\n${code}\n;return (${extractExpr});`)
    _raw = evaluator.apply(Object.create(null), DRPY_SHADOWED_GLOBALS.map(() => undefined))
  }
  if(!_raw || typeof _raw !== 'object') return undefined
  const hostRule = {}
  for(const k of Object.keys(_raw)){
    if(k === '__proto__' || k === 'constructor' || k === 'prototype') continue
    const v = _raw[k]
    if(v !== undefined) hostRule[k] = v
  }
  return hostRule
}

function stripDrpyImportsAndExports(raw){
  let s=String(raw??'')
  for(let pass=0;pass<8;pass++){
    const next=s.replace(/(^|[\r\n;}]|\*\/)\s*import\b[^;\r\n]*;?/g,'$1;')
    if(next===s)break
    s=next
  }
  return s
    .replace(/(^|[\r\n;}]|\*\/)\s*export\s+default(?:\s+|(?=[{[(]))/g,'$1var __drpyDefault=')
    .replace(/(^|[\r\n;}]|\*\/)\s*export\s*\{[^}]*\}\s*;?/g,'$1;')
    .replace(/(^|[\r\n;}]|\*\/)\s*export\s+(?=(?:var|let|const|function|async|class)\b)/g,'$1')
}

function unwrapRemoteDrpyRule(raw){
  let s=String(raw??'').trim()
  if(!s)return s
  const starIdx=s.lastIndexOf('**')
  if(starIdx>=0&&starIdx+2<s.length){
    try{
      const b64=s.slice(starIdx+2).replace(/\s+/g,'')
      const decoded=typeof Buffer!=='undefined'?Buffer.from(b64,'base64').toString('utf8'):''
      if(decoded&&(decoded.includes('rule')||decoded.includes('{')))return decoded
    }catch{}
  }
  if(!/[{};=]/.test(s.slice(0,24))&&/^[A-Za-z0-9+/=\s]{32,}$/.test(s)){
    try{
      const decoded=typeof Buffer!=='undefined'?Buffer.from(s.replace(/\s+/g,''),'base64').toString('utf8'):''
      if(decoded&&(decoded.includes('rule')||decoded.includes('{')))return decoded
    }catch{}
  }
  return s
}

function hasForbiddenHostPrimitive(code){
  const stripped = String(code ?? '').replace(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|\/\*[\s\S]*?\*\/|\/\/[^\r\n]*/g, ' ')
  return /\b(?:process|require|child_process)\b|\bimport\s*\(/.test(stripped)
}

function loadRuleFromExt(ext){
  if(/^http:\/\//i.test(ext)){
    throw new Error('安全策略拒绝明文 HTTP 远端规则，请改用 HTTPS：'+ext)
  }
  const rawCode=/^https?:\/\//i.test(ext)?(typeof globalThis.request==='function'?globalThis.request(ext,{method:'GET'}):''):ext
  const code=unwrapRemoteDrpyRule(rawCode)
  if(!code||typeof code!=='string'||!code.trim()||code.length>2097152||/^\s*<(?:!doctype|html)/i.test(code)){
    throw new Error('DRPY 站点规则加载失败或远端返回了非脚本内容：'+ext)
  }
  if(/^\s*\{/.test(code)){
    try{
      const jsonRule=JSON.parse(code)
      if(jsonRule&&typeof jsonRule==='object'&&Object.keys(jsonRule).length)return jsonRule
    }catch{}
  }
  if(hasForbiddenHostPrimitive(code)){
    throw new Error('DRPY 规则包含被安全策略禁止的宿主访问原语：'+ext)
  }
  const cleanExt=stripDrpyImportsAndExports(code).replace(/\b(?:var|let|const)\s+rule\s*=/g,'rule =')
  const parsed=evalDrpyRuleInSandbox(cleanExt,`typeof rule!=='undefined'&&rule&&Object.keys(rule).length?rule:(typeof __drpyDefault!=='undefined'?__drpyDefault:undefined)`)
  if(!parsed||typeof parsed!=='object'||!Object.keys(parsed).length){
    throw new Error('DRPY 站点规则未定义有效 rule 对象：'+ext)
  }
  return parsed
}

export function load(source,options){
  if(source&&typeof source==='object'){
    engine.init(Object.assign({},source,options&&typeof options==='object'?options:{}))
    return {...engine,init(){},detail:ids=>engine.detail(Array.isArray(ids)?ids[0]:ids)}
  }
  const text=String(source??'')
  const isEngineShell=text.includes('assets://js/lib/cheerio.min.js')||((text.includes('cheerio.min.js')||text.includes('crypto-js.js'))&&(/\b(?:let|var|const)\s+rule\s*=\s*\{\s*\}|[,;]\s*rule\s*=\s*\{\s*\}/.test(text)||text.includes('DRPY')||text.includes('gbk.js')||text.includes('init_test')))
  const rawExt=typeof options==='string'?options.trim():(options&&typeof options==='object'?String(options.ext??options.extend??options.rule??'').trim():'')
  if(isEngineShell){
    if(rawExt){
      const ext=loadRuleFromExt(rawExt)
      engine.init(ext)
      return {...engine,init(){},detail:ids=>engine.detail(Array.isArray(ids)?ids[0]:ids)}
    }
    if(options&&typeof options==='object'&&(options.host||options.title||options.一级||options.二级)){
      engine.init(options)
      return {...engine,init(){},detail:ids=>engine.detail(Array.isArray(ids)?ids[0]:ids)}
    }
    throw new Error('此 drpy 站点仅提供引擎壳（drpy2.min.js），未在合集 ext 中提供规则地址或内容')
  }
  const cleanText=stripDrpyImportsAndExports(text)
  if(hasForbiddenHostPrimitive(cleanText)){
    throw new Error('DRPY 脚本包含被安全策略禁止的宿主访问原语')
  }
  const rule=evalDrpyRuleInSandbox(cleanText,`typeof rule!=='undefined'&&rule&&Object.keys(rule).length?rule:(typeof __drpyDefault!=='undefined'?__drpyDefault:(typeof plugin!=='undefined'?plugin:undefined))`)
  if(!rule||typeof rule!=='object'||!Object.keys(rule).length){
    if(rawExt){
      const ext=loadRuleFromExt(rawExt)
      engine.init(ext)
      return {...engine,init(){},detail:ids=>engine.detail(Array.isArray(ids)?ids[0]:ids)}
    }
    throw new Error('文件未定义 drpy rule 对象')
  }
  engine.init(Object.assign(rule,options&&typeof options==='object'?options:{}))
  return {...engine,init(){},detail:ids=>engine.detail(Array.isArray(ids)?ids[0]:ids)}
}
