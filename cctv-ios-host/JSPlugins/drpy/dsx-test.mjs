import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import vm from 'node:vm'
import {randomBytes,randomUUID} from 'node:crypto'
const source=readFileSync(new URL('../../Resources/BuiltinMedia/dsx-drpy.js',import.meta.url),'utf8')
const manifest='#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nsegment.ts\n'
let errorPage=false
// 伪造时钟：解析器每次按请求的 timeout 耗时返回，让超时预算可 deterministically 断言。
let fakeNow=1000000,parserFetches=0,logTimeouts=[]
class FakeDate extends Date{static now(){return fakeNow}}
const context=vm.createContext({Date:FakeDate,__hostLog(){},__hostUUID:randomUUID,__hostRandomBytes:n=>[...randomBytes(n)],__hostStorage(){return null},__hostListPackageFiles:()=>['rule.js'],__hostReadPackageFile:()=>source,
 __hostFetchSync(url,optionsJson){if(url.includes('/logs')){try{const opts=JSON.parse(optionsJson||'{}');if(typeof opts.timeout==='number')logTimeouts.push(opts.timeout)}catch{};return {code:200,headers:{},content:JSON.stringify({code:1,data:[]})}}
  if(url.includes('/parser-stall')){let took=4000;try{const opts=JSON.parse(optionsJson||'{}');if(typeof opts.timeout==='number')took=Math.min(opts.timeout,15000)}catch{};fakeNow+=took;parserFetches++;return {code:200,headers:{'Content-Type':'application/json'},content:'{"code":200,"data":{}}',url}}
  if(url.endsWith('/binary'))return {code:206,headers:{},content:'',base64:Buffer.from([0,0,0,24,102,116,121,112,105,115,111,109,0,0,255,254]).toString('base64'),url}
  return {base64:Buffer.from(errorPage?'<html>denied</html>':manifest).toString('base64'),code:errorPage?403:200,headers:{'Content-Type':errorPage?'text/html':'application/vnd.apple.mpegurl'},content:errorPage?'<html>denied</html>':manifest,url}},
 __hostSetTimeout:setTimeout,__hostClearTimeout:clearTimeout})
vm.runInContext(readFileSync(new URL('../../GeneratedJS/js-runtime.bundle.js',import.meta.url),'utf8'),context)
const invoke=(op,payload={})=>new Promise(resolve=>context.__cctvInvoke(op,payload,raw=>resolve(JSON.parse(raw))))
let result=await invoke('start',{entry:'rule.js',moduleType:'script',protocol:'drpy'})
assert.equal(result.ok,true,JSON.stringify(result))
const meta={v:1,u:'https://fixture.test/stream?sig=a%2Bb',c:'',p:[],h:{Referer:'https://fixture.test/'},s:false,m:'auto'}
const token='dsxplay:'+Buffer.from(JSON.stringify(meta)).toString('base64url')
result=await invoke('play',{id:token,lineId:'fixture'})
if(typeof result.result==='string')result.result=JSON.parse(result.result);assert.equal(result.ok,true,JSON.stringify(result));assert.equal(result.result.url,meta.u);assert.equal(result.result.format,'hls');assert.equal(result.result.header.Referer,meta.h.Referer)
const binary={...meta,u:'https://fixture.test/binary'}
result=await invoke('play',{id:'dsxplay:'+Buffer.from(JSON.stringify(binary)).toString('base64url'),lineId:'fixture'})
if(typeof result.result==='string')result.result=JSON.parse(result.result)
assert.equal(result.result.format,'mp4')
assert.equal(result.result.parse,0)
errorPage=true
meta.u='https://fixture.test/error.m3u8';meta.p=['https://fixture.test/parser?url=']
result=await invoke('play',{id:'dsxplay:'+Buffer.from(JSON.stringify(meta)).toString('base64url'),lineId:'fixture'})
if(typeof result.result==='string')result.result=JSON.parse(result.result)
assert.ok(!result.ok||!result.result.url||result.result.parse===1,JSON.stringify(result))
// 播放桥上限 12 秒：三个挂起的解析器须在 10 秒总预算内收敛，而不是 25 秒。
// 每次解析按请求的 timeout 耗时（4000+4000+2000），总耗时恰好 10000ms。
// 蜘蛛抛错后运行时按惯例回 parse:1（与真机日志一致），关键是它在预算内收敛而不是挂住。
errorPage=false;parserFetches=0;logTimeouts=[];fakeNow=1000000
const stallMeta={v:1,u:'ETH-0123456789abcdef',c:'',p:['https://fixture.test/parser-stall?url=','https://fixture.test/parser-stall?url=','https://fixture.test/parser-stall?url='],h:{},s:false,m:'auto'}
result=await invoke('play',{id:'dsxplay:'+Buffer.from(JSON.stringify(stallMeta)).toString('base64url'),lineId:'fixture'})
if(typeof result.result==='string')result.result=JSON.parse(result.result)
assert.equal(result.result.parse,1,JSON.stringify(result))
assert.equal(parserFetches,3,JSON.stringify(result))
assert.equal(fakeNow-1000000,10000,'play must converge within the 10s spider budget, below the 12s bridge cap')
// 加密解析的接口超时也须按剩余预算封顶（<=8000），不能沿用 15 秒默认值。
logTimeouts=[];fakeNow=1000000
const secretMeta={v:1,u:'ETH-0123456789abcdef',c:'BBA',p:[],h:{},s:true,m:'auto'}
result=await invoke('play',{id:'dsxplay:'+Buffer.from(JSON.stringify(secretMeta)).toString('base64url'),lineId:'fixture'})
if(typeof result.result==='string')result.result=JSON.parse(result.result)
assert.equal(result.result.parse,1,JSON.stringify(result))
assert.equal(logTimeouts.length,1,JSON.stringify(logTimeouts))
assert.ok(logTimeouts[0]<=8000,'secret-parse api timeout must fit the play budget, got '+logTimeouts[0])
console.log('DSX drpy runtime playback passed')
