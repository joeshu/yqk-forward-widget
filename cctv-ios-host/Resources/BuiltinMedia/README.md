# Bundled media resources

These files are registered locally as grouped resource catalogs on first launch. TVBox sites and live playlists stay under one parent resource and are loaded only after the user picks an entry. The JavaScript widget is statically inspected and copied into the imported-resource store; registration never executes it.

`lytvs-ios.json` contains the iOS subscription's 324 internal entries, including 223 Python Spider endpoints and 40 live lists. Its subscription credential is replaced with `__LYTVS_SUBSCRIPTION_TOKEN__` in this public repository. The app asks for the token only when a protected site is first selected and keeps it in this device's Keychain; individual Python scripts are downloaded and checked on demand.

`hongguo-python.py` and `hongguo-node.js` are the standalone Red Fruit short-drama sources. The app imports them as two separate local resources on first launch; both keep the 120-second playback-resolution budget, and neither executes during registration. They are maintained byte-for-byte with `Examples/hgtv-python/hgtv_public_1_0_5.py` and `Examples/hgtv-node/hgtv.js`.

`for-adm.json` registers joeshu's For-ADM CCTVHost collection as one catalog row. Its eight JS sites remain remote and are fetched only when selected; the app recognizes their CatVod-compatible `home/category/search/detail/play` exports and passes returned media URLs and headers to the native player.

`dsx-python.py` and `dsx-drpy.js` adapt the supplied DSX enhanced scripts as two local resources. The drpy bridge supports `$js.toString` and structured `withHeaders` responses; the JS rule explicitly enables playback parsing. Both sources preserve verified HLS format hints for extensionless URLs. Upgrades seed the new resources and refresh bundled code.

`webox-*.js` are plaintext snapshots of the WeBox scripts (4k影视 / HStream / 瓜子 / 肉 / ONE). WeBox 官方目录自 2026-12 起把远程脚本换成 `WBXJS1.` 加密容器（AES-256-GCM，1 字节 key_id + 12 字节 nonce + 密文 + 16 字节 tag，AAD 为 `WBXJS1.` 接 key_id）；`Scripts/webox_decrypt.py` 用 WeBox 客户端的密钥表（`assets/webox/webox-script-keys.json`）把这种容器解回明文，`webox-guazi.js` 即为 1.0.7 解密结果。下载器遇到加密脚本时：有内置快照的（瓜子等）直接用快照，没有的显式报 WBXJS1 错误，不会把加密体当 JS 落盘。
