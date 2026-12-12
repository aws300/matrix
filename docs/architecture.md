# Matrix IM Architecture

Private Matrix chat deployment on Kubernetes (EKS) behind Envoy Gateway,
built entirely from **official upstream images** — no custom builds.

## Components

| Component | Image | Role |
|-----------|-------|------|
| Synapse | `matrixdotorg/synapse:v1.156.0` | Matrix homeserver (client API on :8008) |
| Element Web | `vectorim/element-web:v1.12.23` | Web chat client (:80) |
| Synapse Admin | `etkecc/synapse-admin:v1.3.0` | Server management UI (:8080) |
| MatrixRTC auth | `ghcr.io/element-hq/lk-jwt-service:0.3.0` | OpenID→LiveKit JWT exchange for Element Call (:8080) |
| PostgreSQL | shared `postgres.base.svc.cluster.local` | Synapse database (`synapse`) |
| LiveKit SFU | shared deployment in `livekit` namespace (`wss://livekit.example.com`) | Element Call media |
| TURN | `turn.example.com:3478` | Legacy 1:1 call relay |

## Traffic flow

```
                         Envoy Gateway (eg, envoy-gateway-system)
                          HTTPS :443, wildcard *.example.com cert
                                     │
        ┌────────────────────────────┼──────────────────────────┐
        │  matrix.example.com             │        matrix-admin.example.com
        │                            │                  │
  /_matrix, /_synapse,          all other paths         all paths
  /.well-known/matrix                │                  │
        │                            │                  │
        ▼                            ▼                  ▼
  matrix-synapse:8008        matrix-element:80    matrix-admin:80→8080
        │
        ├──► postgres.base.svc.cluster.local:5432 (database "synapse")
        └──► PVC matrix-data (signing key + media store, EFS)
```

Routing is defined in `charts/templates/httproute.yaml`:

- `matrix.example.com` — `/_matrix`, `/_synapse` and `/.well-known/matrix` go to
  Synapse; everything else serves Element Web.
- `matrix-admin.example.com` — everything goes to the Synapse Admin panel.
- A `BackendTrafficPolicy` disables the request timeout for the frontend
  route so Matrix `/sync` long-polling works.

## Authentication

Two login methods are offered side by side on the Element login page:

- **Username/password** (`password_config.enabled: true`) — accounts are
  provisioned by the `matrix-provision-users` Helm post-install/post-upgrade
  job using the Synapse shared-secret register API. The job is idempotent:
  existing users are never modified.
- **OIDC/SSO** via account.example.com (`matrix.auth.oidcEnabled=true`), configured
  by the `oidc://` connection string in `matrix.config.auth` (public client +
  PKCE S256). User mapping is by email prefix: on first SSO login a Matrix
  user `@<email-prefix>:matrix.example.com` is auto-created if missing; when that
  localpart already exists, the OIDC identity is linked to the existing user
  (`allow_existing_users: true`), so the same account works with both login
  methods.

Open registration is closed. Provisioned accounts are defined under
`matrix.users` in [`charts/values.yaml`](../charts/values.yaml); to disable SSO
set `matrix.auth.oidcEnabled: false` (password login is unaffected).

## Bootstrap sequence

1. `init-db` init container creates the `synapse` PostgreSQL database if
   missing.
2. `init-signing-key` init container generates `/data/signing.key` on the PVC
   on first run.
3. Synapse starts with the ConfigMap-rendered `homeserver.yaml` (secrets are
   templated straight from Helm values — no placeholder substitution).
4. The post-install job waits for `/health` and registers the configured
   users.

## Video calling (MatrixRTC / Element Call)

Element X (mobile) and group calls require a MatrixRTC transport. The chart
deploys `matrix-rtc` (lk-jwt-service) at `matrix-rtc.example.com` and advertises
it via `/.well-known/matrix/client` → `org.matrix.msc4143.rtc_foci`; without
this, mobile clients fail with `MISSING_MATRIX_RTC_TRANSPORT`.

Call flow: the client requests a Matrix OpenID token from Synapse, POSTs it
to `matrix-rtc.example.com/sfu/get`, receives a LiveKit JWT, and connects to the
shared LiveKit SFU (`wss://livekit.example.com`, deployed in the `livekit`
namespace — not part of this chart). Synapse enables MSC3266/MSC4222 and
delayed events (MSC4140) for reliable call membership.

Element Web is configured with `element_call.use_exclusively: true`, so ALL
calls — including 1:1 in DM rooms — go through Element Call/LiveKit, keeping
web and mobile on the same protocol. The legacy TURN config (`turn.example.com`)
remains in homeserver.yaml only as a fallback for third-party clients.

Full change log and troubleshooting notes: [element-call.md](./element-call.md).

## Empty-room garbage collection

The `matrix-gc` CronJob (`charts/templates/gc-cronjob.yaml`) runs daily at
04:00 `Asia/Shanghai`. It lists every room via the Synapse admin API and, for
each room with `joined_members <= matrix.gc.memberThreshold` (1 by default),
calls `DELETE /_synapse/admin/v1/rooms/<id>` — which kicks the remaining
member and then purges the room (satisfying "remove members, then delete").

The cleaner image (`docker/gc`, published as `ghcr.io/aws300/matrix:gc`) is pure
stdlib Python. It authenticates as one fixed service account,
`@matrix-gc-runner`, created on first run via `registration_shared_secret` and
reused thereafter — its password is derived deterministically from the shared
secret (reproducible, never stored). Each run logs in fresh and then deletes
every other device via the admin API, so the account always ends with exactly
one device + one token: repeated runs never accumulate accounts, devices, or
tokens. Login is retried past Synapse rate limiting. `scripts/deploy.sh gc`
builds/pushes the image and runs the same process once for manual testing
(`--dry-run`, `--no-build` flags).

## Federation

Disabled (`federation_domain_whitelist: []`) — this is a private deployment.
