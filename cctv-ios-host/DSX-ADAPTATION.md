# DSX enhanced attachment integration

The supplied Python Spider and drpy JavaScript rule are bundled as separate media resources. Existing installations seed the new entries on upgrade. JavaScript uses automatic protocol detection and JavaScriptCore, without forcing this drpy rule through the CommonJS Node host.

Changes:
- Provide drpy `$js.toString` and structured `request(..., {withHeaders:true})` responses, including HTTP status and headers.
- Enable `play_parse` so opaque `dsxplay:` tokens run through the rule resolver.
- Preserve verified HLS format hints on extensionless media URLs in both adapters.
- Keep the Python and drpy API signing identity and client-version headers aligned with the current iOS client. The 2026-12-12 reference is [Rex DSX client](https://github.com/ifflagged/Neverflagged/blob/7660268e5b6056152958f88d594429ab976d4eb2/Rex/cheyong-Rex.js).
- Accept the upstream drpy flat-header response shape in the JS media probe.

Validation on 2026-11-13:
- Online native navigation and home endpoints returned data (30 home videos).
- Python and JavaScript independently resolved video ID 1127416, including parser response and media-header verification.
- FFmpeg decoded two seconds of the selected audio/video successfully (exit 0).
- ffprobe identified H.264 1920x1080 video and AAC audio in the selected MP4.
- Fixture tests exercise the production Python Spider loader and generated JavaScript runtime, including opaque HLS, signed query parameters, Referer preservation and error-body rejection.
- iPhone device playback requires device acceptance; Linux network/media checks do not establish AVFoundation device behavior.

## 2026-12-13 playback regression

- Request raw bytes for the drpy media probe. HostSyncRequest can return an empty text field for a valid binary response. Keep the MP4, TS or FLV hint after probing.
- Honor short drpy request timeouts in the synchronous native bridge. Bound the Python secret parser by the remaining playback budget and eight seconds per attempt.
- FFmpeg rejected opaque loopback HLS segment paths with `not in allowed_segment_extensions`. Use local extensions for HLS segments and initialization maps while keeping upstream signatures intact. For opaque media paths assume TS, or fragmented MP4 after an initialization map. Other opaque formats may require additional hints.
- Linux network smoke test with 云初令 episode 1 (1222187), lines 独家1, 大师兄 and 大师兄·解析备用. Each adapter returned MP4, HLS and HLS respectively. FFmpeg decoded two seconds per case through the Python service relay. The JS test ran the built bundle in Node with curl as the synchronous transport. This does not cover iOS JavaScriptCore, device playback, seeking or sustained viewing. Signed URLs and responses are not stored in the repository.

## 2026-12-31 V7 秒播 rewrite (Python adapter)

- `Resources/BuiltinMedia/dsx-python.py` replaces the legacy local-AES spider with the For-ADM data-branch `dashixiong.py` v2 (AppV7Dsx 参考包重写)。请求加密、响应解密、解析结果解密全部改由 wex 站 `appv7/crypto.php` 服务端完成，本地不再维护 AES 密钥与偏移；业务接口走 `{config.host}/v7/logs`，`video_detail` 携带 `sign_md5 / apk_path / apk_length` 防破解校验；加密解析结果经 `crypto.php?action=parse_decrypt` 解码。
- 播放令牌仍为 `dsxplay:` 前缀的不透明描述符（`_pack_play`/`_unpack_play`），带基础校验与长度上限；直链媒体保持 `_probe_media` 探测后再交给播放器，签名请求头原样透传。
- Linux 复测（香港出口）：home 18 分类 20 推荐；电影/剧集/综艺分类各 21 条；搜索“仙逆” 20 条；详情与播放解析正常，首个 m3u8 由本机出口 403 拦（CDN 地域限制，需 iPhone 复验）。V7 接口首个请求偶发 999「请求验证失败」，重试即恢复，属上游抖动。
- drpy JS 规则版（`dsx-drpy.js`）保持不变。
