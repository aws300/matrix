# Contributing to Matrix IM

Thank you for your interest in contributing to the Matrix IM project!

## Project Overview

This project deploys a private Matrix chat server (Synapse) with Element Web frontend and OIDC authentication on Kubernetes.

## Development Setup

### Prerequisites

- Docker (for building images)
- kubectl (configured for the target cluster)
- AWS CLI (for ECR access)
- Python 3 with bcrypt module (for password scripts)
- PostgreSQL client (psql) for database operations

### Local Development

1. Clone the repository:
```bash
git clone <repository-url>
cd matrix-im
```

2. Ensure kubectl is configured:
```bash
kubectl config current-context
```

3. Login to ECR:
```bash
aws ecr get-login-password --region us-west-2 | \
  docker login --username AWS --password-stdin 123456789012.dkr.ecr.us-west-2.amazonaws.com
```

## Project Structure

```
matrix-im/
├── backend/           # Synapse Docker image
├── frontend/          # Element Web Docker image
├── k8s/               # Kubernetes manifests
├── scripts/           # Utility scripts
└── *.sh               # Deployment and admin scripts
```

## Making Changes

### Synapse Configuration

The main Synapse configuration is in `k8s/configmap.yaml` under `homeserver.yaml`. Key sections:

- `server_name`: The Matrix server domain
- `database`: PostgreSQL connection settings
- `oidc_providers`: SSO configuration
- `turn_uris`: Video calling settings

After modifying:
```bash
kubectl apply -f k8s/configmap.yaml
kubectl rollout restart deployment/matrix-backend -n dev
```

### Element Web Configuration

Element config is in `k8s/configmap.yaml` under `element-config.json` and `frontend/config.json`.

After modifying:
```bash
kubectl apply -f k8s/configmap.yaml
kubectl rollout restart deployment/matrix-frontend -n dev
```

### Admin Panel Configuration

The Synapse Admin panel configuration is in `k8s/admin.yaml`. The nginx config handles routing.

**Important**: Nginx must listen on IPv6 for the IPv6-only cluster:
```nginx
listen 80;
listen [::]:80;
```

### Building Images

```bash
# Build backend (Synapse)
cd backend
docker build --platform linux/arm64 -t 123456789012.dkr.ecr.us-west-2.amazonaws.com/dev/dev:backend .
docker push 123456789012.dkr.ecr.us-west-2.amazonaws.com/dev/dev:backend

# Build frontend (Element Web)
cd frontend
docker build --platform linux/arm64 -t 123456789012.dkr.ecr.us-west-2.amazonaws.com/dev/dev:frontend .
docker push 123456789012.dkr.ecr.us-west-2.amazonaws.com/dev/dev:frontend
```

Or use the deploy script:
```bash
./deploy.sh backend   # Build and deploy backend
./deploy.sh frontend  # Build and deploy frontend
./deploy.sh all       # Build and deploy everything
```

## Code Guidelines

### Shell Scripts

- Use `set -e` at the beginning
- Quote variables: `"$VAR"` not `$VAR`
- Use meaningful variable names
- Add comments for complex operations
- Include usage information

Example:
```bash
#!/bin/bash
set -e

# Description of what the script does
# Usage: ./script.sh [args]

VARIABLE="${1:-default_value}"
echo "Processing: $VARIABLE"
```

### Kubernetes Manifests

- Use consistent indentation (2 spaces)
- Add labels for all resources: `app: matrix-*`
- Include resource limits
- Add comments for non-obvious configurations

Example:
```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: matrix-component
  namespace: dev
  labels:
    app: matrix-component
spec:
  # ...
```

### YAML Configuration

- Use `|` for multi-line strings
- Quote strings that might be interpreted as other types
- Add comments for configuration options

## Testing Changes

### Before Committing

1. Validate Kubernetes manifests:
```bash
kubectl apply --dry-run=client -f k8s/
```

2. Test deployment:
```bash
./deploy.sh test
```

3. Check logs for errors:
```bash
./deploy.sh logs backend
./deploy.sh logs frontend
./deploy.sh logs admin
```

### Health Checks

```bash
# Backend health
curl -s https://matrix.example.com/health

# Matrix API
curl -s https://matrix.example.com/_matrix/client/versions

# Admin panel
curl -s https://matrix-admin.example.com/
```

## Database Operations

### Direct Database Access

The PostgreSQL database is accessible at:
- Host: `postgres.matrix.svc.cluster.local`
- Port: `5432`
- Database: `synapse`
- User: `admin`
- Password: `CHANGE_ME_DB_PASSWORD` (matches `matrix.database.password` in values.yaml)

```bash
PGPASSWORD=CHANGE_ME_DB_PASSWORD psql -h postgres.matrix.svc.cluster.local -U admin -d synapse
```

### Common Queries

```sql
-- List all users
SELECT name, admin, deactivated FROM users WHERE name LIKE '@%';

-- Check user count
SELECT COUNT(*) FROM users WHERE deactivated = 0;

-- List rooms
SELECT room_id, name FROM room_stats_state LIMIT 10;
```

## Commit Guidelines

### Commit Message Format

```
<type>: <short description>

[optional body]

[optional footer]
```

Types:
- `feat`: New feature
- `fix`: Bug fix
- `docs`: Documentation changes
- `chore`: Maintenance tasks
- `refactor`: Code refactoring
- `config`: Configuration changes

Examples:
```
feat: add Synapse Admin panel deployment

- Add admin.yaml with nginx IPv6 support
- Add admin-route.yaml for matrix-admin.example.com
- Update deploy.sh to include admin deployment

fix: resolve IPv6 connectivity for admin panel

Add listen [::]:80 to nginx config to support
IPv6-only cluster networking.
```

### Before Pushing

1. Review your changes:
```bash
git diff
git status
```

2. Run tests:
```bash
./deploy.sh test
```

3. Commit with descriptive message:
```bash
git add .
git commit -m "type: description"
```

## Gateway Configuration

### Adding New Subdomains

1. Add listener to Gateway (in matrix namespace):
```bash
kubectl patch gateway eg -n matrix --type='json' -p='[
  {
    "op": "add",
    "path": "/spec/listeners/-",
    "value": {
      "name": "https-new-subdomain",
      "hostname": "new-subdomain.example.com",
      "port": 443,
      "protocol": "HTTPS",
      "tls": {
        "mode": "Terminate",
        "certificateRefs": [{"kind": "Secret", "name": "tls-new-subdomain"}]
      },
      "allowedRoutes": {"namespaces": {"from": "All"}}
    }
  }
]'
```

2. Certificate will be auto-generated by cert-manager

3. Add DNS record pointing to Global Accelerator

4. Create HTTPRoute in the dev namespace

## Getting Help

- Check existing documentation in the project
- Review Synapse documentation: https://element-hq.github.io/synapse/latest/
- Review Element documentation: https://element.io/docs/

## Security Notes

- Never commit secrets or credentials to the repository — the values in
  `charts/values.yaml` are placeholders (`CHANGE_ME_*`); supply real values via
  a private override file or Kubernetes Secrets, never by committing them
- Use Kubernetes Secrets for sensitive data
- Review OIDC configuration changes carefully
