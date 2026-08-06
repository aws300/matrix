#!/usr/bin/env python3
"""matrix-gc — clean up single-member rooms on the Synapse homeserver.

For every room whose joined-member count is exactly 1, this:
  1. removes (kicks) the remaining members, then
  2. deletes and purges the room,

using the Synapse admin API. The DELETE /_synapse/admin/v1/rooms/<id> call
performs both steps server-side (it kicks all members, then purges), so one
call per room satisfies "先移除成员，再删除房间".

Admin access: no admin password is stored. The script uses ONE fixed service
account (@matrix-gc-runner), created on first run via the registration shared
secret and reused thereafter — so runs do not accumulate deactivated accounts.
Its password is deterministically derived from REGISTRATION_SHARED_SECRET (so
it is reproducible without being stored), and a fixed device_id is reused on
every login so devices/tokens do not pile up either. The account is left
active (not deactivated) between runs.

Environment:
  SYNAPSE_URL                 e.g. http://matrix-synapse:8008 (in-cluster)
  REGISTRATION_SHARED_SECRET  Synapse registration_shared_secret
  GC_DRY_RUN                  "true" → list targets, do not delete (default false)
  GC_MEMBER_THRESHOLD         member count to treat as "empty" (default 1)
  GC_BLOCK                    "true" → block the room after deletion (default false)
"""
import hashlib
import hmac
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SYNAPSE_URL = os.environ["SYNAPSE_URL"].rstrip("/")
SECRET = os.environ["REGISTRATION_SHARED_SECRET"]
DRY_RUN = os.environ.get("GC_DRY_RUN", "false").lower() == "true"
THRESHOLD = int(os.environ.get("GC_MEMBER_THRESHOLD", "1"))
BLOCK = os.environ.get("GC_BLOCK", "false").lower() == "true"

# One fixed, reused service account — no per-run accounts, no accumulation.
# The password is derived from the shared secret (reproducible, never stored).
# Each run logs in with a fresh device, then deletes every OTHER device, so the
# account always ends with exactly one device + one token (see
# collapse_to_single_session) — device/token counts never grow across runs.
ADMIN_USER = "matrix-gc-runner"
ADMIN_PASS = hashlib.sha256(
    ("matrix-gc-runner-password:" + SECRET).encode()).hexdigest()[:32] + "aA1!"


def api(path, data=None, method="GET", token=None, timeout=120):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(
        SYNAPSE_URL + path,
        data=json.dumps(data).encode() if data is not None else None,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
            try:
                return resp.status, json.loads(body or b"{}")
            except json.JSONDecodeError:
                return resp.status, {"text": body.decode(errors="replace")}
    except urllib.error.HTTPError as e:
        body = e.read()
        try:
            return e.code, json.loads(body)
        except json.JSONDecodeError:
            return e.code, {"error": body.decode(errors="replace")}
    except Exception as e:  # noqa: BLE001 - network/DNS transient
        return 0, {"error": str(e)}


def wait_for_synapse():
    # /_matrix/client/versions is routed both in-cluster and through the public
    # gateway (unlike /health, which the public HTTPRoute does not expose), so
    # this readiness check works for the CronJob and for manual `deploy.sh gc`.
    print("Waiting for Synapse to be ready...", flush=True)
    for _ in range(120):
        status, _ = api("/_matrix/client/versions")
        if status == 200:
            print("Synapse is ready", flush=True)
            return
        time.sleep(5)
    sys.exit("ERROR: Synapse did not become ready in time")


def login(user, password):
    """Log in (fresh device each call), retrying past rate limits.

    Returns (access_token, device_id) on success, (None, None) only on a
    genuine auth failure (M_FORBIDDEN → account/password wrong). Rate limiting
    (429) is retried so it is never mistaken for "account does not exist".
    No device_id is sent, so Synapse mints a fresh device; the caller then
    deletes every OTHER device to keep exactly one.
    """
    for attempt in range(10):
        status, resp = api(
            "/_matrix/client/v3/login",
            {"type": "m.login.password",
             "identifier": {"type": "m.id.user", "user": user},
             "password": password},
            "POST",
        )
        if status == 200:
            return resp["access_token"], resp["device_id"]
        if resp.get("errcode") == "M_LIMIT_EXCEEDED":
            # Honour the server's backoff (capped) so we actually clear the
            # limit instead of hammering it; +1s margin.
            wait = min(resp.get("retry_after_ms", 3000) / 1000.0, 60.0) + 1
            print(f"  login rate-limited, retry in {wait:.0f}s "
                  f"({attempt + 1}/10)", flush=True)
            time.sleep(wait)
            continue
        return None, None  # M_FORBIDDEN etc. → account genuinely not usable
    return None, None


def get_admin_token():
    """Return a token for the fixed @matrix-gc-runner service account.

    Reuse the account if it already exists (log in); otherwise create it once
    via the registration shared secret, then log in. The account is left active
    between runs; each run collapses to a single device + token so nothing
    accumulates.
    """
    token, device_id = login(ADMIN_USER, ADMIN_PASS)
    if token:
        print(f"Reusing service account @{ADMIN_USER}", flush=True)
        return collapse_to_single_session(token, device_id)

    # First run (or password rotated with the shared secret): register it.
    status, resp = api("/_synapse/admin/v1/register")
    if status != 200:
        sys.exit(f"ERROR getting register nonce: {status} {resp}")
    nonce = resp["nonce"]
    mac = hmac.new(
        SECRET.encode(),
        f"{nonce}\x00{ADMIN_USER}\x00{ADMIN_PASS}\x00admin".encode(),
        hashlib.sha1,
    ).hexdigest()
    status, resp = api(
        "/_synapse/admin/v1/register",
        {"nonce": nonce, "username": ADMIN_USER, "password": ADMIN_PASS,
         "admin": True, "mac": mac},
        "POST",
    )
    if status == 200:
        print(f"Created service account @{ADMIN_USER}", flush=True)
        # Log in fresh (own device), then drop the register device.
        token, device_id = login(ADMIN_USER, ADMIN_PASS)
        if token:
            return collapse_to_single_session(token, device_id)
        return resp["access_token"]  # fall back to register token
    if resp.get("errcode") == "M_USER_IN_USE":
        # Account exists but login didn't succeed (e.g. transient rate limit).
        # Do NOT create anything new; back off and retry login rather than
        # spawning duplicate accounts.
        print("Account exists; login was rate-limited — backing off "
              "and retrying login...", flush=True)
        time.sleep(30)
        token, device_id = login(ADMIN_USER, ADMIN_PASS)
        if token:
            return collapse_to_single_session(token, device_id)
        sys.exit("ERROR: service account exists but login keeps being "
                 "rate-limited; retry later")
    sys.exit(f"ERROR registering service account: {status} {resp}")


def collapse_to_single_session(token, keep_device_id):
    """Delete every device EXCEPT the one we just logged in with.

    We logged in without a device_id, so `keep_device_id` is a fresh device
    holding `token`. Deleting all others (via the admin API) invalidates their
    tokens, leaving the account with exactly one device + one token after every
    run — counts never grow. `token` stays valid because its device is kept.
    """
    server = whoami_server(token)
    uid = urllib.parse.quote(f"@{ADMIN_USER}:{server}")
    status, resp = api(f"/_synapse/admin/v2/users/{uid}/devices", token=token)
    stale = [d.get("device_id") for d in resp.get("devices", [])
             if d.get("device_id") and d.get("device_id") != keep_device_id]
    if stale:
        api(f"/_synapse/admin/v2/users/{uid}/delete_devices",
            {"devices": stale}, "POST", token)
        print(f"  pruned {len(stale)} stale device(s)/token(s)", flush=True)
    return token


def whoami_server(token):
    _, resp = api("/_matrix/client/v3/account/whoami", token=token)
    uid = resp.get("user_id", "@x:unknown")
    return uid.split(":", 1)[1]


def list_rooms(token):
    rooms, frm = [], 0
    while True:
        status, resp = api(
            f"/_synapse/admin/v1/rooms?limit=500&from={frm}", token=token)
        if status != 200:
            sys.exit(f"ERROR listing rooms: {status} {resp}")
        batch = resp.get("rooms", [])
        rooms.extend(batch)
        nxt = resp.get("next_batch")
        if nxt is None or not batch:
            break
        frm = nxt
    return rooms


def delete_room(token, room_id):
    # DELETE /_synapse/admin/v1/rooms/<id> kicks every member, then purges.
    return api(
        f"/_synapse/admin/v1/rooms/{urllib.parse.quote(room_id)}",
        {"block": BLOCK, "purge": True},
        "DELETE",
        token,
        timeout=300,
    )


def main():
    wait_for_synapse()
    token = get_admin_token()

    rooms = list_rooms(token)
    targets = [r for r in rooms
               if r.get("joined_members", 0) <= THRESHOLD]
    print(f"Scanned {len(rooms)} rooms; "
          f"{len(targets)} with <= {THRESHOLD} member(s)"
          f"{' [DRY RUN]' if DRY_RUN else ''}", flush=True)

    deleted = failed = 0
    for r in targets:
        rid = r["room_id"]
        name = r.get("name") or "(no name)"
        members = r.get("joined_members", 0)
        if DRY_RUN:
            print(f"  would delete: {rid} members={members} name={name}",
                  flush=True)
            continue
        status, resp = delete_room(token, rid)
        if status == 200:
            kicked = resp.get("kicked_users", [])
            print(f"  deleted: {rid} name={name} kicked={kicked}", flush=True)
            deleted += 1
        else:
            print(f"  FAILED:  {rid} -> {status} {resp}", flush=True)
            failed += 1

    if DRY_RUN:
        print(f"Dry run complete: {len(targets)} room(s) would be deleted")
    else:
        print(f"GC complete: deleted={deleted} failed={failed}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
