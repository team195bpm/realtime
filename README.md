# EventTracker

A lightweight Elixir/Phoenix API and WebSocket service for tracking real-time event registration counts, backed by disk-persisted Mnesia and deployed as a Mix release on EC2 behind Caddy.

## Architecture Overview

- **HTTP & WebSockets:** Phoenix 1.7 (`Plug.Cowboy`) serving JSON endpoints under `/api` and Phoenix Channels under `/socket/websocket`.
- **Storage:** Embedded Mnesia (`:registrations` table) using `disc_copies`, persisting data to `/var/lib/event_tracker/mnesia` on the host.
- **Reverse Proxy:** Caddy terminates TLS for `realtime.team195bpm.com` and reverse-proxies HTTP and WebSocket traffic to `127.0.0.1:4000`.
- **Deployment:** GitHub Actions compiles a self-contained Mix release, transfers it to EC2 via SCP, and manages it with `systemd`.

---

## Project Structure

```text
.
├── .github/workflows/deploy.yml   # CI/CD build and EC2 deploy workflow
├── config/
│   ├── config.exs                 # Shared endpoint & logger config
│   ├── dev.exs                    # Local dev Mnesia directory
│   ├── test.exs                   # Test Mnesia directory
│   ├── prod.exs                   # Prod compile-time config
│   └── runtime.exs                # Prod runtime env vars (Mnesia dir, port, host, secret)
├── lib/
│   └── event_tracker.ex           # Application, DBInit, DB, Router, Controller, Channel, Endpoint
├── mix.exs
└── mix.lock
```

---

## Local Development

### Prerequisites

- Elixir `~> 1.14` (CI builds with Elixir `1.20.4` / Erlang OTP `29.1`)

### Running Locally

```bash
mix deps.get
mix phx.server
```

In development, Mnesia stores its files locally in `./mnesia_dev_data` (gitignored) and the server listens on `http://127.0.0.1:4000`.

### Testing a Production Release Locally

```bash
export MIX_ENV=prod
export SECRET_KEY_BASE=$(mix phx.gen.secret)
export MNESIA_DIR=/tmp/test_mnesia
export RELEASE_DISTRIBUTION=name
export RELEASE_NODE=tracker@127.0.0.1

mix deps.get --only prod
mix release --overwrite
_build/prod/rel/event_tracker/bin/event_tracker start
```

---

## API Reference

Production base URL: `https://realtime.team195bpm.com`  
Local base URL: `http://127.0.0.1:4000`

> **Type note:** Mnesia keys are strictly typed (`28 !== "28"`), while Phoenix URL path params and channel topics are always strings. `EventTracker.DB` normalizes `event_id` and `category_id` with `to_string/1`, and clients should send IDs as strings and `count` as an integer.

### Endpoints

| Method | Path | Body / Params | Description |
| --- | --- | --- | --- |
| `POST` | `/api/register` | `{"event_id": "28", "category_id": "137"}` | Increments count by `1` and broadcasts `"update"` |
| `GET` | `/api/events/:event_id/counts` | Path param `event_id` | Returns all categories and counts for the event |
| `POST` | `/api/set` | `{"event_id": "28", "category_id": "137", "count": 25}` | Sets count to an integer value and broadcasts `"update"` |
| `POST` | `/api/reset` | `{"event_id": "28", "category_id": "137"}` | Resets count to `0` and broadcasts `"update"` |
| `WS` | `/socket/websocket?vsn=2.0.0` | Topic `event:<event_id>` | Pushes `"initial_state"` on join and `"update"` on mutations |

### Production `curl` Examples

**Increment registration count:**
```bash
curl -X POST [https://realtime.team195bpm.com/api/register](https://realtime.team195bpm.com/api/register) \
  -H "Content-Type: application/json" \
  -d '{"event_id": "event-1", "category_id": "vip"}'
```
Response: `{"count":1,"status":"ok"}`

**Get counts for an event:**
```bash
curl [https://realtime.team195bpm.com/api/events/event-1/counts](https://realtime.team195bpm.com/api/events/event-1/counts)
```
Response: `{"counts":[{"category":"vip","count":1}],"status":"ok"}`

**Set a specific count:**
```bash
curl -X POST [https://realtime.team195bpm.com/api/set](https://realtime.team195bpm.com/api/set) \
  -H "Content-Type: application/json" \
  -d '{"event_id": "event-1", "category_id": "vip", "count": 25}'
```
Response: `{"count":25,"status":"ok"}`

**Reset a category count to 0:**
```bash
curl -X POST [https://realtime.team195bpm.com/api/reset](https://realtime.team195bpm.com/api/reset) \
  -H "Content-Type: application/json" \
  -d '{"event_id": "event-1", "category_id": "vip"}'
```
Response: `{"count":0,"status":"ok"}`

### WebSocket Verification

**Check WebSocket upgrade handshake (`101 Switching Protocols`):**
```bash
curl -i -N \
  -H "Connection: Upgrade" \
  -H "Upgrade: websocket" \
  -H "Sec-WebSocket-Version: 13" \
  -H "Sec-WebSocket-Key: SGVsbG8sIHdvcmxkIQ==" \
  "[https://realtime.team195bpm.com/socket/websocket?vsn=2.0.0](https://realtime.team195bpm.com/socket/websocket?vsn=2.0.0)"
```

**Join a channel and stream live updates with `websocat`:**
```bash
websocat "wss://[realtime.team195bpm.com/socket/websocket?vsn=2.0.0](https://realtime.team195bpm.com/socket/websocket?vsn=2.0.0)"
```
Send this Phoenix V2 join frame after connecting:
```json
["1","1","event:event-1","phx_join",{}]
```

---

## Mnesia Persistence Design

For Mnesia data to survive deploys, service restarts, and server reboots, four invariants are enforced:

1. **External data directory:** Mnesia writes to `/var/lib/event_tracker/mnesia` (configured via `MNESIA_DIR` in `config/runtime.exs`), completely outside `/home/ubuntu/app` so deploys can wipe and unpack releases safely.
2. **Fixed Erlang node name:** `RELEASE_DISTRIBUTION=name` and `RELEASE_NODE=tracker@127.0.0.1` are pinned in `/home/ubuntu/app/.env`. Mnesia embeds the node name in `schema.DAT`—**never change `RELEASE_NODE`** once the database exists.
3. **Controlled boot sequence:** `:mnesia` is listed under `included_applications` (not `extra_applications`) in `mix.exs`. On boot, `EventTracker.DBInit.init!/0` creates the on-disk schema once, starts Mnesia, ensures `:registrations` exists with `disc_copies: [node()]`, and blocks on `:mnesia.wait_for_tables/2` before starting the Endpoint. If the on-disk schema mismatches `RELEASE_NODE`, startup raises an error instead of deleting data.
4. **Graceful shutdown:** `EventTracker.Application.stop/1` calls `:mnesia.dump_log()` after the supervision tree drains, and the deploy script runs `systemctl stop event_tracker` *before* overwriting `/home/ubuntu/app`.

### Caveats

- `disc_copies` keeps all records in RAM as well as on disk; this is designed for small datasets (tens to hundreds of MBs).
- Adding or removing table attributes later requires `:mnesia.transform_table/3` rather than `create_table/2`.

---

## Deployment (GitHub Actions to EC2)

Pushing to `main` triggers `.github/workflows/deploy.yml`.

### 1. Match Runner Architecture to EC2

Mix releases bundle native ERTS binaries. Verify your EC2 architecture and OS version:

```bash
uname -m && lsb_release -ds
```

Set `runs-on` in `.github/workflows/deploy.yml` accordingly:
- `aarch64` + Ubuntu 24.04 -> `ubuntu-24.04-arm`
- `x86_64` + Ubuntu 24.04 -> `ubuntu-24.04`
- `x86_64` + Ubuntu 22.04 -> `ubuntu-22.04`

### 2. Configure GitHub Repository Secrets

Add the following under **Settings -> Secrets and variables -> Actions**:

| Secret | Description |
| --- | --- |
| `EC2_HOST` | EC2 public IP or hostname |
| `EC2_USERNAME` | SSH user (e.g., `ubuntu`) |
| `EC2_SSH_KEY` | Private SSH key for EC2 |
| `PHX_HOST` | Public domain (`realtime.team195bpm.com`) |
| `SECRET_KEY_BASE` | Generated via `mix phx.gen.secret` |
| `RELEASE_COOKIE` | Fixed Erlang cookie generated via `openssl rand -hex 32` |

### 3. Caddy Configuration

Ensure your host Caddyfile proxies both WebSockets and `/api/*` to `localhost:4000`:

```caddy
realtime.team195bpm.com {
    @websockets {
        header Connection *Upgrade*
        header Upgrade    *websocket*
    }
    reverse_proxy @websockets localhost:4000
    reverse_proxy /api/* localhost:4000
}
```

### 4. What the Deploy Script Provisions on EC2

- Persistent data directory: `/var/lib/event_tracker/mnesia` (owned by `ubuntu:ubuntu`, mode `750`)
- Release directory: `/home/ubuntu/app`
- Runtime env file: `/home/ubuntu/app/.env` (mode `600`)
- Systemd unit: `/etc/systemd/system/event_tracker.service` with `LimitNOFILE=200000`, `TimeoutStopSec=30`, `Restart=on-failure`, and enabled under `multi-user.target` for automatic start on reboot

> If deploying multiple Phoenix apps on the same EC2 host, use a distinct release directory (e.g., `/home/ubuntu/event_tracker`) and port instead of `/home/ubuntu/app` and `4000`.

---

## Operations & Maintenance

### Service Status & Logs

```bash
sudo systemctl status event_tracker
sudo journalctl -u event_tracker -n 50 --no-pager
sudo journalctl -u event_tracker -f
```

### Verify Persistence (Restart & Reboot Test)

```bash
# Confirm Mnesia files exist on disk (schema.DAT, registrations.DCD, LATEST.LOG)
ls -la /var/lib/event_tracker/mnesia

# Write, restart, and verify
curl -X POST [http://127.0.0.1:4000/api/register](http://127.0.0.1:4000/api/register) \
  -H "Content-Type: application/json" \
  -d '{"event_id":"smoke-test","category_id":"cat1"}'

sudo systemctl restart event_tracker && sleep 2
curl [http://127.0.0.1:4000/api/events/smoke-test/counts](http://127.0.0.1:4000/api/events/smoke-test/counts)
```

To verify reboot persistence, run `sudo reboot` and re-query `GET /api/events/smoke-test/counts` once the instance is back up.

### Migrating Existing Docker Mnesia Data

If migrating from an older Docker deployment using `RELEASE_NODE=tracker@127.0.0.1`:

1. Stop the old container cleanly (`docker compose stop app`).
2. Stop the systemd service on EC2: `sudo systemctl stop event_tracker`.
3. Copy the old `./mnesia_data/*` files into `/var/lib/event_tracker/mnesia/`.
4. Fix ownership and start the service:
   ```bash
   sudo chown -R ubuntu:ubuntu /var/lib/event_tracker/mnesia
   sudo systemctl start event_tracker
   ```

### Online Backups & RPC Commands

**Create a live Mnesia backup (safe while running; copy to S3 via cron/systemd timer):**
```bash
/home/ubuntu/app/bin/event_tracker rpc ':mnesia.backup(~c"/var/lib/event_tracker/backup.mnesia")'
```

**Delete a specific record via RPC:**
```bash
/home/ubuntu/app/bin/event_tracker rpc ':mnesia.transaction(fn -> :mnesia.delete({:registrations, {"event-1", "vip"}}) end)'
```
