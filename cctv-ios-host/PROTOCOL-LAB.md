# CCTVHost 播放协议实验

在 Linux 使用带 SRT 的 FFmpeg、系统 libsrt 和 Python 虚拟环境执行。仅绑定回环地址，使用临时生成的 MPEG-TS 视频和只读访客共享，勿在设置了 CCTVHOST_CONTROL_TOKEN 的应用环境运行。

```sh
python -m pip install impacket==0.13.1
export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1
python Scripts/benchmark_protocol_playback.py --pause 0 > normal.jsonl
python Scripts/benchmark_protocol_playback.py --pause 0.8 > interrupted.jsonl
```

可在命令末尾追加 hls、udp、rtsp、rtsp-udp、srt 或 smb 单独运行。检查退出码和行数，失败的路径会写入标准错误。每条路径独立启动 FFmpeg，目标解码 88 帧，少于 80 帧或未跨过故障点视为失败。

## 如何读数据

- connection_ms 从启动解码进程计到 HLS 源站收到清单请求、RTSP 服务端响应 PLAY、SRT accept 或 SMB 共享连接完成，包含启动成本。UDP 无连接。旧样本固定等 200 ms 发包，新版在 Linux 通过 procfs 核对接收进程持有的 UDP 套接字后发包。
- first_packet_ms 和 first_frame_ms 同样从启动进程计时，分别取 FFmpeg 首个视频解复用包和 showinfo 解码帧日志。日志调度会引入误差，不能据此推断网络首字节或 iOS 上屏时间。
- stall_ratio 按 25 fps 消耗已解码帧，队列耗尽超过 250 ms 的间隔累计占播放时间的比例。未模拟播放器预缓冲。
- 每秒限速 50000 字节，发送约 100000 字节后暂停。recovery_ms 计恢复供数至下一解码帧，不含中断本身，缓存中仍有数据时也可能很短。SMB 额外断开 TCP，其他路径只暂停供数，不能等同于断网重连。
- HLS 经过实际 Python 中继，使用带 ENDLIST 的点播清单，首段源站请求必须仅一次。滑动直播窗口及密钥轮换另有单元测试。SMB 经过应用的访客客户端和 Range 网关，先验证 HEAD、顺读、向前跳读、回读共用一次连接，再独立计时。中断测试要求出现第二次连接。
- RTSP 两种传输、UDP 单播和 SRT caller 用 FFmpeg 直连本地服务。未运行 iOS MPV 桥接、AVPlayer、真实公网丢包、组播和需要账号的 NAS。HTTP/3 需单独验证服务端协商及回落，本轮未强制启用。

## 单次样本

毫秒取整。正常与中断样本分开，避免把不同运行拼成同一次起播。主机负载与进程启动会影响结果，发布前需在设备上分网络重复测量。

|协议|中断 ms|连接|首包|首帧|估算卡顿率|恢复|
|---|---:|---:|---:|---:|---:|---:|
|hls|0|240|897|898|8.68%|—|
|udp|0|—|576|1178|0.00%|—|
|rtsp|0|635|955|960|0.00%|—|
|rtsp-udp|0|368|687|689|0.00%|—|
|srt|0|210|648|649|0.00%|—|
|smb|0|255|588|590|0.00%|—|
|hls|800|229|896|897|22.51%|185|
|udp|800|—|524|524|17.58%|55|
|rtsp|800|146|464|464|17.48%|52|
|rtsp-udp|800|271|598|600|16.98%|52|
|srt|800|584|1029|1032|16.90%|195|
|smb|800|1023|1480|1572|16.93%|67|

HLS 的首段已确认仅一次 GET，正常样本仍有一次队列耗尽。需要对照分段瞬时码率和真机缓冲事件继续定位。

## P1 复测

每组独立执行三次，HLS 和 UDP 使用同一视频。两项参数分别作用于两个独立的解码进程。默认 HLS 串行读取并打开 HTTP 持久连接选项，UDP 探测 8192 字节、100 ms。对照组 HLS 并发读取，UDP 探测 32768 字节、150 ms。额外记录一次默认配置中断。

```sh
for i in 1 2 3; do python Scripts/benchmark_protocol_playback.py hls udp --pause 0 --parallel-hls --deep-udp; done
for i in 1 2 3; do python Scripts/benchmark_protocol_playback.py hls udp --pause 0; done
python Scripts/benchmark_protocol_playback.py hls udp --pause 0.8
```

| 观测项 | 对照组 | 默认组 |
|---|---:|---:|
| HLS 解码首帧中位数 | 1424 ms | 981 ms |
| HLS 无预缓冲时的队列耗尽轮次 | 2/3 | 3/3 |
| UDP 绑定至解码首帧 | 582–600 ms | 321–323 ms |
| UDP 进程启动至解码首帧 | 863–1161 ms | 566–768 ms |

HLS 分片并发时首段可能与后续分片竞争限速带宽。默认组三轮原始 stall_ratio 为 7.35%、6.93%、7.44%。把首帧之后的播放起点延后 500 ms 再模拟消费，三轮 modeled_500ms_stall_ratio 均为零。中断轮从 22.16% 降至模型中的 12.49%。这会增加等待时间，MPV 的 cache-pause-wait 基于媒体缓存，不能直接等价于固定等待 500 ms。保留原始指标以便真机对照。

UDP 的 bind_ms 含进程启动及轮询开销。bind_to_frame_ms 从首次观察到绑定开始。测试由视频起始包开始发送，尚未覆盖加入正在进行的直播后等待关键帧、稀疏节目表或多音轨。首次短探测失败后，MPV 重试放开分析限制。稳定模式从首次就保留默认分析策略。
