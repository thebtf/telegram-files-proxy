# telegram-files-proxy

Drop-in replacement for [aiogram/telegram-bot-api](https://hub.docker.com/r/aiogram/telegram-bot-api) that adds HTTP file serving in local mode.

## Problem

In local mode (`--local`), the Bot API server returns absolute file paths instead of serving files via HTTP.
Bots on other machines cannot open those paths. This is still the
[documented behavior of the local server](https://github.com/tdlib/telegram-bot-api#usage).
The image wraps the upstream binary without maintaining a Telegram source fork.

## Solution

This image embeds nginx as a reverse proxy inside the telegram-bot-api container.
`--local` mode is **always enabled** (2GB uploads, local webhooks). The `TELEGRAM_LOCAL` variable
controls whether nginx is active — not the `--local` flag itself.

### TELEGRAM_LOCAL behavior

| Value | nginx | bot-api | File access |
|-------|-------|---------|-------------|
| `true` / `1` (default) | OFF | :8081 direct | Absolute paths (original behavior) |
| `false` / `0` | ON (:8081) | :8083 internal | HTTP via nginx (remote-like) |

### Proxy mode architecture (`TELEGRAM_LOCAL=false`)

```
Bot (remote) → nginx:8081 → /bot{token}/*       → bot-api:8083 (API + path rewriting)
                           → /file/bot{token}/*  → disk via sendfile (zero-copy + IP whitelist)
                           → /*                  → bot-api:8083 (fallback)
```

- **Only getFile** responses have the work directory prefix removed. Updates including
  [rich messages](https://core.telegram.org/bots/api#richmessage) pass through unchanged.
- **File downloads** (`/file/*`) are served directly from disk via nginx `sendfile` (zero-copy, no userspace buffering) with IP whitelist
- **IP whitelist** restricts who can download files (deny-all by default)
- Local mode allows downloads without a size limit. Uploads through nginx are capped
  at `20m` by default. Raise `CLIENT_MAX_BODY_SIZE` to allow larger multipart requests.

## Usage

### Default mode (original behavior)

```bash
docker run -d \
  --name telegram-bot-api \
  -p 8081:8081 \
  -v /path/to/data:/var/lib/telegram-bot-api \
  -e TELEGRAM_API_ID=12345 \
  -e TELEGRAM_API_HASH=abcdef \
  thebtf/telegram-files-proxy:latest
```

### Proxy mode (HTTP file serving)

```bash
docker run -d \
  --name telegram-bot-api \
  -p 8081:8081 \
  -v /path/to/data:/var/lib/telegram-bot-api \
  -e TELEGRAM_API_ID=12345 \
  -e TELEGRAM_API_HASH=abcdef \
  -e TELEGRAM_LOCAL=false \
  -e ALLOWED_IPS="192.168.1.100,10.0.0.0/24" \
  thebtf/telegram-files-proxy:latest
```

### Environment Variables

The image passes configuration to [aiogram/telegram-bot-api](https://github.com/aiogram/telegram-bot-api).
The following settings control the wrapper.

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `TELEGRAM_LOCAL` | No | `true` | `true` = direct mode (no nginx), `false` = proxy mode (nginx reverse proxy) |
| `ALLOWED_IPS` | When proxy mode | *(empty — deny all)* | Comma-separated IPs/CIDRs for file download access |
| `PUID` | No | `1026` | User ID for file ownership (host volume mapping) |
| `PGID` | No | `100` | Group ID for file ownership (host volume mapping) |
| `CLIENT_MAX_BODY_SIZE` | No | `20m` | Max upload size through nginx (proxy mode only, e.g. `2000m`) |

### How Proxy Mode Works

1. Bot calls `getFile` → nginx proxies to bot-api → response rewritten to strip path prefix
2. Bot library constructs download URL: `http://host:8081/file/bot{TOKEN}/{file_path}`
3. nginx serves the file directly from disk via `sendfile` (zero-copy: disk → kernel → network), enforcing IP whitelist

### Security

- **Deny-all by default** for file downloads — `ALLOWED_IPS` is mandatory in proxy mode
- Keep the API and stats ports on a trusted network. The download allowlist does
  not apply to Bot API calls or statistics. Stats can include bot tokens.
- In proxy mode the backend listens on loopback. Download paths must match the
  bot's directory. nginx also rejects symlinks.
- `.binlog`, `.db`, `.sqlite` files are blocked
- Hidden files (dotfiles) are blocked
- Path traversal (`..`) is blocked
- IP/CIDR values in `ALLOWED_IPS` are validated at startup (rejects malformed input)
- `TELEGRAM_HTTP_PORT` is validated as integer 1-65535

## Updates and verification

Use `thebtf/telegram-files-proxy:latest` for Watchtower or the upstream version
tag (for example, `thebtf/telegram-files-proxy:10.5`) to follow a specific Bot API release.

[GitHub Actions](https://github.com/thebtf/telegram-files-proxy/actions/workflows/build.yml)
checks the [official Telegram version](https://github.com/tdlib/telegram-bot-api/blob/master/CMakeLists.txt)
and the published Docker Hub digest at 06:23 and 18:23 UTC. If those and the
image source files are unchanged, the check ends before pulling layers,
building, testing or signing in to Docker Hub. The [published branch](https://github.com/thebtf/telegram-files-proxy/blob/published/build.json)
records each release and refreshes its verification date after 35 quiet days.

A new Telegram version waits for the corresponding
[aiogram tag](https://hub.docker.com/r/aiogram/telegram-bot-api/tags).
The workflow pins that tag by digest, checks the actual binary version and
tests the linux/amd64 image before publishing. Changes to the Dockerfile,
entrypoint or Docker build exclusions also trigger a check. To pick up
changes under an existing upstream version, run the workflow with **force**.

Each release also has a `bot-api-<version>` alias and a unique
`bot-api-<version>-<run-id>-<attempt>` tag in
[Docker Hub](https://hub.docker.com/r/thebtf/telegram-files-proxy/tags).
Pin a unique tag or digest to stay on a specific build. Back up the data
directory before a downgrade because Telegram may change its on-disk format.

Run `sh test.sh` with Docker and Python 3, or pass a local image to
`python3 test.py IMAGE`. Tests start the real server without network access.
Successful Telegram responses for file and rich message tests use a local fixture.

## License

MIT
