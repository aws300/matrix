# Matrix IM

Private Matrix chat server on Kubernetes — Synapse homeserver, Element Web
client and Synapse Admin panel, deployed with Helm using **official upstream
images only** (no custom builds).

## Features

- **Server**: Synapse v1.156.0 (`matrixdotorg/synapse`)
- **Client**: Element Web v1.12.23 (`vectorim/element-web`)
- **Admin Panel**: Synapse Admin v1.3.0 (`etkecc/synapse-admin`)
- **Authentication**: username/password AND OIDC/SSO (account.example.com) side by side
- **Video Calling**: Element Call (MatrixRTC / LiveKit) for mobile + group
  calls; legacy TURN at turn.example.com for old-style 1:1 calls
- **Federation**: disabled (private deployment)

## URLs

| Service | URL | Description |
|---------|-----|-------------|
| Matrix Client | https://matrix.example.com | Element Web chat interface |
| Admin Panel | https://matrix-admin.example.com | Synapse Admin management UI |
| MatrixRTC | https://matrix-rtc.example.com | Element Call auth service (lk-jwt-service) |

## Quick Start

```bash
# Deploy everything to the current kube context (namespace: matrix)
./scripts/deploy.sh deploy

# Smoke-test the deployment
./scripts/deploy.sh test
```

Login at https://matrix.example.com with one of the provisioned accounts.
Usernames and their passwords are defined under `matrix.users` in
[`charts/values.yaml`](./charts/values.yaml).

## Project Structure

```
matrix/
├── charts/                     # Helm chart (the single deployment source)
│   ├── Chart.yaml
│   ├── values.yaml             # images, hosts, users, secrets
│   ├── values.schema.json
│   └── templates/
│       ├── configmap.yaml      # homeserver.yaml + Element + Admin configs
│       ├── synapse.yaml        # Synapse Deployment/Service/PVC + db init
│       ├── element.yaml        # Element Web Deployment/Service
│       ├── admin.yaml          # Synapse Admin Deployment/Service
│       ├── httproute.yaml      # Envoy Gateway routing + traffic policy
│       ├── rtc.yaml            # MatrixRTC auth service (Element Call)
│       ├── gc-cronjob.yaml     # scheduled single-member room cleanup
│       └── users-job.yaml      # post-install user provisioning job
├── docker/
│   └── gc/                     # matrix-gc image (single-member room GC)
│       ├── Dockerfile
│       └── gc.py
├── scripts/
│   ├── deploy.sh               # chart/image push + helm deploy + smoke test + gc
│   ├── render-values.sh        # CI values renderer
│   ├── set-avatars.sh          # upload + set user avatars
│   └── update_password.sh      # bulk password reset (optional separate admin password)
├── .github/workflows/
│   ├── lint.yml                # helm lint + shellcheck
│   ├── release.yml             # publish chart to ghcr.io (OCI)
│   └── aws_eks.yml             # deploy to EKS
├── docs/
│   └── architecture.md
└── README.md
```

## Users & Login

The Element login page offers **two methods side by side** (open registration
is disabled):

- **Username/password** — six accounts are provisioned automatically by a
  Helm post-install job: `admin` (server admin), `listener`, `agent`,
  `user1`, `user2`, `user3` — all on the `matrix.example.com` domain
  (e.g. `@admin:matrix.example.com`). Passwords are set under `matrix.users`
  in [`charts/values.yaml`](./charts/values.yaml).
- **SSO (OIDC)** — "Continue with SSO" authenticates via account.example.com.
  On first SSO login, if no Matrix user matches the email prefix
  (`alice@example.com` → `@alice:matrix.example.com`) one is **created automatically**;
  if a user with that localpart already exists, the OIDC account is
  **linked to it** (`allow_existing_users: true`) — afterwards that user can
  log in either way.

To add or change password users, edit `matrix.users` in `charts/values.yaml`
and run `./scripts/deploy.sh deploy` (the job never modifies existing
accounts).

### OIDC configuration

OIDC is configured by a single connection string in `charts/values.yaml`
(same format as the scaffold chart):

```yaml
matrix:
  auth:
    oidcEnabled: true   # false → password login only
  config:
    auth: "oidc://YOUR_OIDC_CLIENT_ID:@account.example.com?scope=offline%20profile%20email%20openid"
```

Format: `oidc://CLIENT_ID:CLIENT_SECRET@ISSUER_HOST?scope=...`. An empty
CLIENT_SECRET (as above) means a public client — Synapse then relies on
PKCE (S256) for the code exchange.

## Deployment Commands

| Command | Description |
|---------|-------------|
| `./scripts/deploy.sh deploy` | Deploy the chart to the current cluster |
| `./scripts/deploy.sh chart` | Package + push the chart to ghcr.io (OCI) |
| `./scripts/deploy.sh all` | Push chart + deploy |
| `./scripts/deploy.sh test` | Smoke-test the deployment |
| `./scripts/deploy.sh image` | Build+push matrix-gc to `ghcr.io/aws300/matrix:gc` (arm64 + amd64) |
| `./scripts/deploy.sh gc` | Build+push matrix-gc, then run the room GC once |
| `./scripts/deploy.sh delete` | Uninstall the Helm release |

Defaults: release `matrix`, namespace `matrix`. Override with
`HELM_RELEASE_NAME` / `HELM_NAMESPACE`.

## Empty-room garbage collection

A CronJob (`matrix-gc`) runs every day at **04:00 Beijing time**
(`Asia/Shanghai`) and cleans up rooms whose joined-member count is `1` (or
`0`): it kicks the remaining member and purges the room via the Synapse admin
API. The cleaner (`docker/gc`) authenticates as one fixed, reused service
account (`@matrix-gc-runner`, password derived from the registration shared
secret — never stored). Each run collapses the account to a single device +
token, so repeated runs never pile up accounts/devices/tokens. Configure under
`matrix.gc` in `charts/values.yaml`
(`enabled`, `schedule`, `timeZone`, `memberThreshold`, `dryRun`, `block`).

The image is public at `ghcr.io/aws300/matrix:gc` (linux/arm64 + linux/amd64,
no pull secret needed). Manual run (builds+pushes the image, then runs once
against the live server):

```bash
./scripts/deploy.sh gc                 # build, push, delete solo rooms
./scripts/deploy.sh gc --dry-run       # build, push, list targets only
./scripts/deploy.sh gc --dry-run --no-build   # just list, skip the image build
```

## Architecture

See [docs/architecture.md](./docs/architecture.md).

## Troubleshooting

### Login fails with M_FORBIDDEN

Check the username/password against `matrix.users` in `charts/values.yaml`; the user provisioning job
logs are available via
`kubectl logs job/matrix-provision-users -n matrix`.

### Video calls not connecting

Mobile (Element X) and group calls use **Element Call via MatrixRTC**:

1. `curl https://matrix.example.com/.well-known/matrix/client` must list
   `org.matrix.msc4143.rtc_foci` — otherwise clients fail with
   `MISSING_MATRIX_RTC_TRANSPORT`
2. `curl https://matrix-rtc.example.com/healthz` must return 200
3. The LiveKit key/secret in `matrix.rtc.*` must match the LiveKit server
   (`livekit` namespace, `livekit-config` ConfigMap)

Element Web uses Element Call for ALL calls (`element_call.use_exclusively`),
so web and mobile share one protocol. Full details: [docs/element-call.md](./docs/element-call.md).

### Admin panel cannot connect

The panel is locked to https://matrix.example.com via `restrictBaseUrl`. Login as
`admin` (a server admin account) — regular users get "not an admin" errors.

## License

MIT — see [LICENSE](./LICENSE).
