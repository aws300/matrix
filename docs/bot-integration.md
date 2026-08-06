# Bot 接入指南（matrix.example.com）

面向程序（bot/agent/服务）接入本 Matrix 服务器的指南：如何用专用 key
认证、如何自动创建多个房间（独立 name/topic）、如何把单聊房间随时扩展
成群聊。

所有示例基于纯 HTTP（curl / 任意语言均可），无 SDK 依赖。生产程序建议用
[matrix-nio](https://github.com/matrix-nio/matrix-nio)（Python）或
[matrix-bot-sdk](https://github.com/turt2live/matrix-bot-sdk)（Node.js），
它们额外处理端到端加密和断线重连。

---

## 1. 程序接入 Key（access token）

每个非 admin 账号都签发了一个**程序专用 access token**（bot key）。
token 由 Synapse Admin API 签发（`POST /_synapse/admin/v1/users/<user_id>/login`），
**不需要密码、不会过期**，与网页登录会话互不影响。

签发后请妥善保存 token 值（切勿提交到代码仓库）。程序侧请通过环境变量或
K8s Secret 注入：

```bash
export MATRIX_URL="https://matrix.example.com"
export MATRIX_TOKEN="syt_..."   # 对应账号的 bot token
```

所有 API 调用只需带上：

```
Authorization: Bearer $MATRIX_TOKEN
```

验证 token / 确认身份：

```bash
curl -s "$MATRIX_URL/_matrix/client/v3/account/whoami" \
  -H "Authorization: Bearer $MATRIX_TOKEN"
# → {"user_id": "@agent:matrix.example.com", ...}
```

### Token 管理

| 操作 | 方法 |
|------|------|
| 重新签发 | 管理员执行 `curl -X POST $MATRIX_URL/_synapse/admin/v1/users/@agent:matrix.example.com/login -H "Authorization: Bearer <admin_token>" -d '{}'` |
| 带过期时间签发 | 同上，body 传 `{"valid_until_ms": <epoch毫秒>}` |
| 作废单个 token | 用该 token 调 `POST /_matrix/client/v3/logout` |
| 作废该用户全部 token | 管理员调 `DELETE /_synapse/admin/v2/users/<user_id>/devices/<device_id>`（先 GET devices 列出） |

**注意**：不要让程序每次启动都用密码 login——会累积大量 device 记录。
一个 token 长期复用即可。

---

## 2. 程序自动创建多个房间

Matrix 中房间是独立实体：**同一对用户之间可以创建任意多个房间**，互不
冲突。每个房间创建时即可指定独立的 `name` 和 `topic`。

### 2.1 创建一个带名字和主题的房间（agent 拉 admin）

```bash
curl -s -X POST "$MATRIX_URL/_matrix/client/v3/createRoom" \
  -H "Authorization: Bearer $AGENT_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{
    "name":   "任务通知",
    "topic":  "agent→admin 的自动任务状态推送",
    "preset": "private_chat",
    "invite": ["@admin:matrix.example.com"]
  }'
# → {"room_id": "!EXAMPLEROOMID:matrix.example.com"}
```

关键参数说明：

| 参数 | 说明 |
|------|------|
| `name` / `topic` | 房间名和主题，每个房间独立 |
| `preset: private_chat` | 邀请制私有房间。**不要传 `is_direct: true`** —— 那是"私聊"标记，会被客户端归到"人员"分组且倾向复用；不带它就是普通命名房间，天然适合之后扩展成群聊 |
| `invite` | 创建时同时邀请的用户列表，可多个 |
| `preset: trusted_private_chat` | 变体：所有受邀者获得与创建者同级权限（适合对等协作房） |

循环调用即可批量建房——下例用 agent 和 admin 创建 N 个用途独立的房间：

```python
import json, urllib.request

BASE, TOKEN = "https://matrix.example.com", "syt_..."  # agent 的 bot token

def api(path, data=None, method="GET"):
    req = urllib.request.Request(BASE + path, method=method,
        headers={"Authorization": f"Bearer {TOKEN}",
                 "Content-Type": "application/json"},
        data=json.dumps(data).encode() if data is not None else None)
    with urllib.request.urlopen(req) as r:
        return json.loads(r.read() or b"{}")

CHANNELS = [
    ("任务通知", "agent→admin 的自动任务状态推送"),
    ("告警通道", "系统告警,严重级别 P0-P2"),
    ("日报",     "每日运行摘要"),
]

for name, topic in CHANNELS:
    room_id = api("/_matrix/client/v3/createRoom", {
        "name": name, "topic": topic,
        "preset": "private_chat",
        "invite": ["@admin:matrix.example.com"],
    }, "POST")["room_id"]
    print(name, "→", room_id)
```

### 2.2 对方接受邀请（join）

被邀请的账号调用（用它自己的 token）：

```bash
curl -s -X POST "$MATRIX_URL/_matrix/client/v3/join/!EXAMPLEROOMID%3Amatrix.example.com" \
  -H "Authorization: Bearer $ADMIN_TOKEN" -d '{}'
```

> room_id 出现在 URL 路径中时必须 URL-encode（`!` → `%21`，`:` → `%3A`）。
> 人类用户也可以直接在 Element 界面点接受，无需 API。

### 2.3 发消息

```bash
# txnId（URL 最后一段）用唯一字符串，重复的 txnId 会被服务端去重
curl -s -X PUT \
  "$MATRIX_URL/_matrix/client/v3/rooms/<encoded_room_id>/send/m.room.message/$(date +%s%N)" \
  -H "Authorization: Bearer $AGENT_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"msgtype":"m.text","body":"部署完成 ✅"}'
```

### 2.4 修改已有房间的 name / topic

name 和 topic 是房间的 state event，随时可改（需要相应权限，创建者默认有）：

```bash
curl -s -X PUT "$MATRIX_URL/_matrix/client/v3/rooms/<encoded_room_id>/state/m.room.name" \
  -H "Authorization: Bearer $AGENT_TOKEN" \
  -d '{"name": "任务通知（新）"}'

curl -s -X PUT "$MATRIX_URL/_matrix/client/v3/rooms/<encoded_room_id>/state/m.room.topic" \
  -H "Authorization: Bearer $AGENT_TOKEN" \
  -d '{"topic": "更新后的主题"}'
```

---

## 3. 从单聊到群聊：随时加人

按第 2 节方式创建的房间没有"单聊/群聊"的本质区别——**往房间里邀请更多
用户，它就是群聊**，无需迁移或重建：

```bash
# agent 把 listener 和 user1 拉进"告警通道"
for uid in "@listener:matrix.example.com" "@user1:matrix.example.com"; do
  curl -s -X POST "$MATRIX_URL/_matrix/client/v3/rooms/<encoded_room_id>/invite" \
    -H "Authorization: Bearer $AGENT_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "{\"user_id\": \"$uid\"}"
done
```

被邀请方 join 后即可查看成员列表确认：

```bash
curl -s "$MATRIX_URL/_matrix/client/v3/rooms/<encoded_room_id>/joined_members" \
  -H "Authorization: Bearer $AGENT_TOKEN"
```

相关管理操作（房间创建者默认有权限）：

| 操作 | API |
|------|-----|
| 邀请 | `POST /rooms/<id>/invite` `{"user_id": "@x:..."}` |
| 移出 | `POST /rooms/<id>/kick` `{"user_id": "@x:...", "reason": "..."}` |
| 封禁 | `POST /rooms/<id>/ban` |
| 调整成员权限 | `PUT /rooms/<id>/state/m.room.power_levels`（修改 `users` 映射） |

> **是否设为 DM 的选择**：如果确实想让某房间在 Element 里显示为"人员"
> 分组的私聊，创建时传 `is_direct: true` 并更新双方的 `m.direct` account
> data。但对 bot 场景**推荐不这么做**——用命名房间（本指南方式），
> 显示在"房间"分组、名字清晰、加人自然。

---

## 4. 接收消息（bot 监听）

轮询 `/sync` 长轮询接口（listener 账号的典型用法）：

```python
import json, urllib.request, urllib.parse

BASE, TOKEN = "https://matrix.example.com", "syt_..."  # listener 的 bot token

def api(path):
    req = urllib.request.Request(BASE + path,
        headers={"Authorization": f"Bearer {TOKEN}"})
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.loads(r.read())

since = None
while True:
    qs = "timeout=30000" + (f"&since={urllib.parse.quote(since)}" if since else "")
    resp = api(f"/_matrix/client/v3/sync?{qs}")
    since = resp["next_batch"]
    for room_id, room in resp.get("rooms", {}).get("join", {}).items():
        for ev in room.get("timeline", {}).get("events", []):
            if ev["type"] == "m.room.message":
                print(f"[{room_id}] {ev['sender']}: {ev['content'].get('body')}")
    # 自动接受邀请
    for room_id in resp.get("rooms", {}).get("invite", {}):
        enc = urllib.parse.quote(room_id)
        urllib.request.urlopen(urllib.request.Request(
            f"{BASE}/_matrix/client/v3/join/{enc}", method="POST", data=b"{}",
            headers={"Authorization": f"Bearer {TOKEN}",
                     "Content-Type": "application/json"}))
```

`timeout=30000` 表示服务端最多挂起 30 秒等新事件（长轮询），空闲时不会
频繁打点。网关已配置 `requestTimeout: 0`，长轮询不会被 Envoy 截断。

---

## 5. 加密房间注意事项

裸 HTTP API **不处理端到端加密**。本指南创建的房间（`private_chat`
preset、未开启加密）中消息为服务端明文，bot 可直接收发。

- Element 里手动创建的私聊默认**开启加密**，裸 API 发的消息在这类房间
  里无法被正常解密显示。
- bot 需要参与加密房间时，用支持 E2EE 的 SDK（matrix-nio 装
  `pip install "matrix-nio[e2e]"`）。
- 纯通知类房间建议保持不加密（bot 简单、服务端可搜索）。

---

## 6. 已验证的实例

本文档所有流程已在 matrix.example.com 实际执行验证（2026-07-08）：

| 房间 | room_id | 成员 |
|------|---------|------|
| 任务通知 | `!EXAMPLEROOMID:matrix.example.com` | agent, admin |
| 告警通道 | `!EXAMPLEROOMID:matrix.example.com` | agent, admin, listener, user1（单聊→群聊验证） |
