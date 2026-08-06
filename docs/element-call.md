# Element Call (MatrixRTC) — 配置与改动记录

matrix.example.com 的视频通话架构、问题排查过程,以及为支持 Element Call 对
matrix / livekit 两个服务所做的全部改动。

## 背景:两套通话协议

| 协议 | 使用方 | 媒体路径 |
|------|--------|---------|
| 旧式 1:1 WebRTC(m.call.invite) | Element Web 默认(仅限 2 人 DM 房间) | P2P,经 TURN(turn.example.com)中转 |
| MatrixRTC / Element Call(MSC4143) | Element X 手机端(唯一方式)、群组通话 | LiveKit SFU(livekit.example.com) |

**两套协议互不兼容。**这是"手机能打通、电脑加入不了"的根本原因:
手机(Element X)在 DM 房间里发起的是 MatrixRTC 通话,而 Element Web
在 2 人 DM 房间默认走旧式 1:1 协议,看得到通话却加入不进去。修复方式
是让 Element Web 也强制使用 Element Call(见下文 `use_exclusively`)。

## 通话建立流程

```
客户端 ──1──► Synapse:POST /openid/request_token(拿 OpenID token)
客户端 ──2──► matrix-rtc.example.com:POST /sfu/get(OpenID token 换 LiveKit JWT)
客户端 ──3──► wss://livekit.example.com(信令,WebSocket)
客户端 ──4──► <node-public-ip>:7000/UDP 或 8000/TCP(媒体流,LiveKit SFU)
通话成员状态 = 房间 state event org.matrix.msc3401.call.member
加密通话的媒体密钥经 to-device 消息(m.room.encrypted)在成员间分发
```

客户端如何发现这套设施:`GET https://matrix.example.com/.well-known/matrix/client`
返回 `org.matrix.msc4143.rtc_foci` → `livekit_service_url: https://matrix-rtc.example.com`。
缺少这个字段时 Element X 报 `MISSING_MATRIX_RTC_TRANSPORT`。

## 对 matrix 服务的改动(本 chart,namespace `matrix`)

### 新增组件 matrix-rtc(charts/templates/rtc.yaml)

- **Deployment/Service `matrix-rtc`**:`ghcr.io/element-hq/lk-jwt-service:0.3.0`
  (Element 官方镜像),8080 端口,healthz 探针
- **Secret `matrix-rtc-livekit`**:LiveKit API key/secret(与共享 LiveKit
  服务器的 `livekit-config` 一致,见"遗留事项")
- **HTTPRoute `matrix-rtc`**:`matrix-rtc.example.com` → matrix-rtc:8080
  (走 `*.example.com` 通配符 DNS + 证书,无需新增 DNS 记录)
- values 开关:`matrix.rtc.{enabled,image,livekitUrl,livekitKey,livekitSecret}`,
  `matrix.host.rtc`

### Synapse 配置(charts/templates/configmap.yaml → homeserver.yaml)

`matrix.rtc.enabled=true` 时追加:

```yaml
serve_server_wellknown: true
extra_well_known_client_content:
  org.matrix.msc4143.rtc_foci:
    - type: livekit
      livekit_service_url: https://matrix-rtc.example.com
experimental_features:
  msc3266_enabled: true    # 房间摘要 API(Element Call 加入前预览)
  msc4222_enabled: true    # sync 返回 state_after(通话成员状态一致性)
max_event_delay_duration: 24h   # MSC4140 延迟事件(成员掉线后自动清理 call.member)
rc_message:                 # 通话信令是小事件突发,放宽限流
  per_second: 0.5
  burst_count: 30
rc_delayed_event_mgmt:
  per_second: 1
  burst_count: 20
```

### Element Web 配置(configmap.yaml → element-config.json)

```json
"features": {
  "feature_group_calls": true,             // 启用 MatrixRTC 群组通话
  "feature_video_rooms": true,             // 视频房间
  "feature_element_call_video_rooms": true // 视频房间用 Element Call
},
"element_call": {
  "use_exclusively": true   // 关键:DM 房间的 1:1 通话也走 Element Call,
                            // 与 Element X 手机端协议一致(否则手机发起的
                            // 通话电脑端无法加入)
}
```

## 对 livekit 服务的改动(namespace `livekit`)

**无任何改动。**复用现有部署的全部设施:

- LiveKit SFU `livekit/livekit-server:v1.12`,信令 `wss://livekit.example.com`
  (HTTPRoute `livekit-wss`),媒体 UDP 7000 / TCP 8000(节点公网 IP 需可达)
- API 密钥沿用其 `livekit-config` 中现有的 key(matrix-rtc 的
  Secret 与之匹配)

matrix 侧只是新增了一个**消费者**(lk-jwt-service 用该密钥签发房间
JWT),LiveKit 本身的配置、部署、路由均保持原样。

## 排查记录(2026-07-08)

现象:手机(Element X)能进视频通话,电脑(Element Web,Chrome)加入不了。

1. lk-jwt-service 日志:手机与电脑都成功换到了 LiveKit JWT ✓
2. LiveKit 日志:电脑端 Chrome **实际连上了 SFU 并发布了音视频轨**
   (session 10 秒,`CLIENT_REQUEST_LEAVE` 主动离开)——说明网络、JWT、
   媒体端口全部正常
3. 关键线索:两台设备**从未同时出现在同一个 LiveKit 房间**;手机侧的
   call.member state event 是 MatrixRTC 格式,而 Element Web 在 DM 房间
   默认走旧式 1:1 协议 → 协议不匹配,电脑端要么看不到可加入的通话,
   要么加入后对不上手机的会话
4. 修复:`element_call.use_exclusively: true` 强制 Element Web 全部通话
   走 Element Call;同时补上 `feature_group_calls` 等 labs 开关
5. 顺带清理了一个"幽灵"通话成员(state event 声称在通话中但从未连上
   SFU 的设备),避免房间一直显示"通话进行中"

注:Element Web v1.12.23 控制台会打印 `ReferenceError: Cannot access 'B'
before initialization`(WidgetStore),为上游已知的无害报错,新旧配置下
都存在,不影响页面与通话功能。

## 遗留事项

1. **务必更换 LiveKit 默认密钥**:LiveKit 的示例配置常带默认 key/secret,
   知道该 secret 的人可以自行签发 JWT 加入任意房间。请在 livekit 部署中
   设置强随机密钥后,同步更新本 chart 的
   `matrix.rtc.livekitKey/livekitSecret` 并重新部署。
2. 加密 DM 房间中的通话依赖设备间密钥分发;若某设备未验证,可能出现
   黑屏/无声,属客户端加密体验问题,与服务端配置无关。

## 验证方法

```bash
# 1. RTC 传输已通告
curl -s https://matrix.example.com/.well-known/matrix/client | jq '."org.matrix.msc4143.rtc_foci"'
# 2. 授权服务健康
curl -s -o /dev/null -w '%{http_code}\n' https://matrix-rtc.example.com/healthz   # 200
# 3. Element Web 通话配置
curl -s https://matrix.example.com/config.json | jq '.features, .element_call'
# 4. 完整令牌链路(需某用户的 access token)
#    POST /openid/request_token → POST matrix-rtc.example.com/sfu/get → 返回 LiveKit JWT
```
