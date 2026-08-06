# TLS 证书管理与 2026-07-11 过期事故记录

matrix.example.com 等 `*.example.com` 域名的 HTTPS 证书由集群内 cert-manager 管理。
本文记录证书架构、2026-07-11 证书过期的根因与修复，以及自动续期的保障措施。

## 证书架构（修复后）

| Certificate | Namespace | Secret | Issuer | 验证方式 | 覆盖域名 |
|-------------|-----------|--------|--------|---------|---------|
| `tls-wildcard` | envoy-gateway-system | `tls-wildcard` | `letsencrypt-wildcard` | DNS-01（Cloudflare） | `*.example.com` |
| `ga-cert` | envoy-gateway-system | `ga-https-cert` | `letsencrypt-gateway` | HTTP-01（经 Gateway） | `a512d98c47c3295f7...awsglobalaccelerator.com` |
| `tls-wildcard` | base | `tls-wildcard` | `letsencrypt-wildcard` | DNS-01（Cloudflare） | `*.example.com`（其他服务使用，一直正常） |

`eg` Gateway 的 443 监听引用 `ga-https-cert` + `tls-wildcard` 两个 Secret。
Let's Encrypt 证书有效期 90 天，cert-manager 在到期前 30 天自动续期。

## 2026-07-11 事故根因

`envoy-gateway-system` 里的两张证书从 4 月底起就**卡死无法续期**，
6 月 11 日的自动续期窗口静默失败，7 月 11 日证书过期导致所有 `*.example.com`
HTTPS 报 `SSL certificate problem: certificate has expired`。

卡死原因是 **cert-manager gateway-shim 的两个配置缺陷**：

1. **Issuer 与验证方式不匹配**：Gateway 上的注解
   `cert-manager.io/cluster-issuer: letsencrypt-gateway` 让 shim 用
   HTTP-01 issuer 生成所有证书，但 `*.example.com` 通配符**只能用 DNS-01**
   验证。`tls-wildcard` Secret 里的旧证书是 `letsencrypt-wildcard`
   （DNS-01）签的，shim 生成的 Certificate 却指向 `letsencrypt-gateway`，
   cert-manager 检测到 issuer 不一致，报 `IncorrectIssuer` 死锁。
2. **两个 Certificate 争用同一个 Secret**：shim 按监听生成了 `ga-cert`
   和 `ga-https-cert` 两个 Certificate，都写 `ga-https-cert` Secret，
   互相覆盖，报 `IncorrectCertificate` 死锁。

另有一个次要问题：Gateway 的 80 端口监听曾限定 `hostname: *.example.com`，
HTTP-01 校验 accelerator 域名时 solver 路由无法匹配（404）。

## 修复内容

1. **移除 Gateway 上的 `cert-manager.io/cluster-issuer` 注解**——禁用
   gateway-shim 自动生成（它无法对不同监听用不同 issuer，是根因）。
2. **删除 shim 生成的死锁 Certificate/CertificateRequest/Order/Challenge**。
3. **显式创建两张 Certificate**（见上表；YAML 已 `kubectl apply`，
   与 shim 不同，它们没有 ownerReference，不会被 Gateway 变更重置）：
   通配符用 DNS-01 issuer，accelerator 域名用 HTTP-01 issuer。
4. **放开 80 端口监听的 hostname 限制**（`kubectl patch` 移除
   `hostname: *.example.com`），让 HTTP-01 solver 路由能服务 accelerator 域名。
5. 两张证书均已签发（有效期至 2026-10-09），全部 `*.example.com` 站点恢复。

## 自动续期为何现在可靠

- 两张 Certificate 的 issuer 与其域名的验证方式匹配，不再有死锁条件；
  cert-manager 将在 **2026-09-09**（到期前 30 天）自动续期。
- 证书不再由 shim 管理，Gateway 注解/变更不会再生成冲突对象。
- DNS-01 依赖 `cert-manager` namespace 的 `cloudflare-api-token` Secret
  （已验证存在）；HTTP-01 依赖 80 端口监听保持无 hostname 限制。

## 巡检命令

```bash
# 证书状态与下次续期时间（READY 应为 True）
kubectl get certificate -A
kubectl get certificate -n envoy-gateway-system \
  -o custom-columns='NAME:.metadata.name,READY:.status.conditions[0].status,RENEWAL:.status.renewalTime'

# 线上证书实际有效期
echo | openssl s_client -connect matrix.example.com:443 -servername matrix.example.com 2>/dev/null \
  | openssl x509 -noout -dates

# 若续期再次卡住,先看这两处：
kubectl describe certificate -n envoy-gateway-system   # Conditions 里的 Reason
kubectl get challenge -A                                # ACME 校验卡在哪一步
```

## 注意事项

- **不要**再给 `eg` Gateway 加 `cert-manager.io/cluster-issuer` 注解，
  会重新触发 shim 生成冲突证书。
- **不要**给 80 端口监听恢复 hostname 限制，HTTP-01 续期需要它开放。
- 若更换 Cloudflare API token，更新 `cert-manager` namespace 的
  `cloudflare-api-token` Secret 即可，无需改 Certificate。
