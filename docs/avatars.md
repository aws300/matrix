# User Avatars

Cyberpunk-style avatars for the six provisioned accounts, generated with
Gemini image generation (via the `gemini-image` skill) and stored in
[`docs/avatars/`](./avatars/) (512×512 PNG).

| User | File | mxc URI |
|------|------|---------|
| @admin:matrix.example.com | [admin.png](./avatars/admin.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |
| @listener:matrix.example.com | [listener.png](./avatars/listener.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |
| @agent:matrix.example.com | [agent.png](./avatars/agent.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |
| @user1:matrix.example.com | [user1.png](./avatars/user1.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |
| @user2:matrix.example.com | [user2.png](./avatars/user2.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |
| @user3:matrix.example.com | [user3.png](./avatars/user3.png) | `mxc://matrix.example.com/EXAMPLE_MEDIA_ID` |

## How avatars are set (the API flow)

Setting a Matrix avatar is a two-step client-server API call, done **as the
target user** (any logged-in account can set its own avatar):

```bash
TOKEN="<the user's access token>"

# 1. Upload the image to the media repository → returns an mxc:// URI
MXC=$(curl -s -X POST "https://matrix.example.com/_matrix/media/v3/upload?filename=me.png" \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: image/png' \
  --data-binary @avatar.png | jq -r .content_uri)

# 2. Point the profile's avatar_url at the mxc URI
curl -s -X PUT "https://matrix.example.com/_matrix/client/v3/profile/@user1:matrix.example.com/avatar_url" \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"avatar_url\":\"$MXC\"}"
```

Notes:

- The `mxc://server/mediaId` URI is Matrix's internal media reference;
  clients resolve it through the authenticated media endpoints
  (`/_matrix/client/v1/media/download|thumbnail/...`).
- A user can only change **their own** `avatar_url` — hence one token per
  user. To avoid needing every user's password, the automation uses the
  Synapse admin ["login as user" API](https://element-hq.github.io/synapse/latest/admin_api/user_admin_api.html#login-as-a-user)
  (`POST /_synapse/admin/v1/users/<user_id>/login`) to mint a temporary
  token for each account, and logs it out afterwards.
- Recommended size: square, ≤ 1 MB. Synapse thumbnails it automatically;
  these avatars are 512×512 PNGs.

## Automation

All of the above is wrapped in [`scripts/set-avatars.sh`](../scripts/set-avatars.sh),
which iterates over `docs/avatars/*.png` (filename = localpart) and is
idempotent — re-running just uploads fresh media and repoints the profile:

```bash
ADMIN_PASSWORD='<admin password>' ./scripts/set-avatars.sh
```

To change one user's avatar: replace their PNG in `docs/avatars/` and re-run
the script (or run the two curl calls above manually).

## Generation prompts

Images were generated with prompts of the form
*"square avatar, cyberpunk style portrait of …, neon lighting, digital art,
centered face, high detail"*, themed per account:

- **admin** — wise system administrator, glowing circuit tattoos, purple/cyan
- **listener** — surveillance operator with glowing headphones, green/blue sound waves
- **agent** — chrome-plated android AI agent, orange optical sensors
- **user1** — female hacker, pink hair, AR glasses reflecting code
- **user2** — street samurai, cybernetic jaw, red eye augmentation
- **user3** — cheerful East Asian teenage girl (~15), black hair with blue
  highlights, futuristic school jacket, neon market street
