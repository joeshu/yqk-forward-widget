# 播放连接与起播准备排查

基于 eb5239b，保留 PR #30 的全屏进度条、竖屏首屏修复。

## 已复现的问题与修复

1. HTTPS 经过 HTTP CONNECT 代理时，连接池只按代理地址分组，未区分隧道目标和代理凭据；第二次使用同一连接还会调用 `set_tunnel`，触发 `Can't set up tunnel for established connection`。现在按目标与凭据摘要隔离，已有隧道直接复用，配置失败也会关闭连接。失效复用连接仅对 GET/HEAD 自动重试，避免重发非幂等请求。
2. HLS 密钥、初始化片段和首片预热由一个任务串行执行，密钥慢时后两项无法开始。现在独立调度，总计最多四项进行中或排队任务；同一 URL、请求头和资源种类只保留一个预热任务，直播清单重载不会堆积重复下载。现有缓存上限、回收、请求头和 Range 处理保留。
3. CENC/Spider 配置识别没有 HTTP 请求，却返回 HTTP 200、1ms 并写入播放成功统计。现在只显示格式识别结果，明确提示连通速度未测量，不再把它写成网络或播放成功样本。批量巡检中没有 HTTP 地址的本地 Spider 也不再作为 2ms 成功样本参与平均响应统计。实际 HTTP 探测继续记录有界样本耗时。

## 测量结果

`PYTHONPATH=/workspace/ios-test-deps python3 Scripts/benchmark_playback_startup.py`

对照复用同一传输实现，仅切换原串行/新并行调度。真实 loopback HTTP 服务器对三项资源各延迟 120ms，重复三次：

| 调度 | 三项准备完成中位耗时 | 上游 GET 次数 |
| --- | ---: | ---: |
| 原串行方式 | 366.17ms | 3 |
| 有界并行方式 | 124.54ms | 3 |

原始样本见 `PLAYBACK-SPEED-VALIDATION.json`。此结果只证明受控条件下减少串行等待，不能代表 iPhone 解码、首帧或生产 CDN 的提速。

可加 `--probe-url '实际 HTTP(S) 地址'` 进行三次有界响应采样。脚本保持 TLS 验证，输出仅包含域名、状态、采样字节数和耗时，不记录签名路径、查询参数或媒体内容。需要来源 Referer/Cookie 的链接应通过播放器的实际请求和诊断测量，不能把缺少请求头导致的拒绝误判为线路慢。

公开 HLS 样例 `test-streams.mux.dev` 在本次云环境中的三次实际请求均为 HTTP 200，采样清单 752 字节；首次新连接建立 64.37ms、清单采样就绪 216.77ms；后续复用连接的采样就绪为 67.25ms、20.72ms。生产代码未关闭 TLS 验证。这些样本只检验当前云网络的 HTTPS 请求与连接复用，不代表用户的影片线路或手机首帧。

## 如何区分慢在哪里

首个 key/map/media 的 relay 诊断增加：

- `connection_reused`：最终上游请求是否复用了连接。
- `upstream_connect_ms`：新连接的 DNS、TCP、TLS/CONNECT 合计耗时；复用为零，没有声称单独测量 DNS/TLS。
- `upstream_headers_ms`：该上游请求从连接池获取到收到响应头的耗时。
- 现有 `elapsed_ms`、`response_bytes`：从当前 relay 请求开始，到响应头、首字节或完成的时间和字节数。

发生重定向时，新字段对应最终那一跳，relay 的 `elapsed_ms` 包含完整请求流程。预热响应的新字段记录原始预热请求；前台 relay 耗时另算。缓存命中没有新上游连接耗时，不能解释成 CDN 零延迟。

播放器的 `episode_resolve_requested`/`episode_resolve_succeeded`、`playback_first_frame_ready` 等原有事件仍用于关联解析与首帧。连接速度、采样耗时与视频倍速是不同指标；没有通过增大视频倍速或清零缓冲伪造起播提速。

## 验证边界

新增 loopback 测试覆盖真实 CONNECT 的连续复用、目标/凭据隔离、连接耗时字段，以及慢密钥时 init/media 可同时启动、重复清单不重复排队。原有 relay 传输测试覆盖 Range、响应字节、HTTP keep-alive 与预热缓存。

新增原生 XCTest 检查 CENC 格式识别不产生 HTTP 状态或耗时；需 Xcode 执行。此 Linux 环境没有测量 iPhone 实际首帧或具体影片线路。

最终本地回归：`PYTHONPATH=/workspace/ios-test-deps python3 -m unittest discover -s Tests -p "test_*.py"` 共 2306 项，OK，71 项跳过；`Scripts/source_audit.py` 零错误；`git diff --check` 通过。
