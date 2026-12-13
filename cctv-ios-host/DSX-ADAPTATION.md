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
