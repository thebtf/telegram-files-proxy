#!/bin/sh
set -e

# =============================================================================
# telegram-files-proxy wrapper entrypoint
#
# TELEGRAM_LOCAL controls nginx proxy, NOT the --local flag:
#   true/1  (default) = nginx OFF, bot-api serves directly (original behavior)
#   false/0           = nginx ON,  bot-api behind reverse proxy with file serving
#
# --local is ALWAYS enabled regardless of TELEGRAM_LOCAL value.
# =============================================================================

# --- Validation helpers ---
validate_port() {
    echo "$1" | grep -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

validate_cidr() {
    # Accept IPv4, IPv4/CIDR, IPv6, IPv6/CIDR — reject everything else
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$|^[0-9a-fA-F:]+(/[0-9]{1,3})?$'
}

# --- 1. Remap user to match host PUID/PGID ---
PUID="${PUID:-1026}"
PGID="${PGID:-100}"
# aiogram selects the group by name. Alpine already assigns GID 100 to users.
if [ "$(id -g telegram-bot-api)" != "$PGID" ]; then
    groupmod -o -g "$PGID" telegram-bot-api
fi
if [ "$(id -u telegram-bot-api)" != "$PUID" ]; then
    usermod -u "$PUID" telegram-bot-api
fi
mkdir -p "$TELEGRAM_WORK_DIR" "$TELEGRAM_TEMP_DIR"
chown telegram-bot-api:telegram-bot-api "$TELEGRAM_WORK_DIR" "$TELEGRAM_TEMP_DIR"

# --- 2. Normalize boolean env vars for base image compatibility ---
# Base image uses append_flag_from_env (non-empty = enabled), so
# false/0/no/off must become empty to actually disable features.
case "${TELEGRAM_STAT:-}" in
    false|0|no|off) unset TELEGRAM_STAT ;;
esac

# --- 3. Determine proxy mode from user's TELEGRAM_LOCAL ---
USER_LOCAL="${TELEGRAM_LOCAL:-true}"

case "$USER_LOCAL" in
    false|0|no|off)
        PROXY_MODE=true
        ;;
    *)
        PROXY_MODE=false
        ;;
esac

# Force --local ON for the aiogram entrypoint (always)
export TELEGRAM_LOCAL=1

# --- 4. If no proxy mode, just run the original entrypoint ---
if [ "$PROXY_MODE" = "false" ]; then
    echo "telegram-files-proxy: proxy OFF (TELEGRAM_LOCAL=true), direct mode"
    exec /docker-entrypoint.sh
fi

# =============================================================================
# PROXY MODE: nginx reverse proxy + sendfile for file downloads
# =============================================================================

echo "telegram-files-proxy: proxy ON (TELEGRAM_LOCAL=false)"

# --- 5. Validate ALLOWED_IPS ---
if [ -z "$ALLOWED_IPS" ]; then
    echo "WARNING: ALLOWED_IPS is empty. File downloads will be denied for all IPs."
    echo "Set ALLOWED_IPS to a comma-separated list of IPs/CIDRs (e.g. '192.168.1.100,10.0.0.0/24')"
fi

# --- 6. Generate IP whitelist block for /file/ location ---
ALLOW_BLOCK=""
if [ -n "$ALLOWED_IPS" ]; then
    OLD_IFS="$IFS"
    IFS=','
    for ip in $ALLOWED_IPS; do
        ip=$(echo "$ip" | tr -d ' ')
        if [ -n "$ip" ]; then
            if ! validate_cidr "$ip"; then
                echo "ERROR: Invalid IP/CIDR in ALLOWED_IPS: '$ip'" >&2
                exit 1
            fi
            ALLOW_BLOCK="${ALLOW_BLOCK}
        allow ${ip};"
        fi
    done
    IFS="$OLD_IFS"
fi

# --- 7. Validate and override TELEGRAM_HTTP_PORT to internal port ---
# nginx will listen on the original port (8081), bot-api on internal 8083
ORIGINAL_PORT="${TELEGRAM_HTTP_PORT:-8081}"
if ! validate_port "$ORIGINAL_PORT"; then
    echo "ERROR: Invalid TELEGRAM_HTTP_PORT value: '$ORIGINAL_PORT'" >&2
    exit 1
fi
LISTEN="$ORIGINAL_PORT"
if [ -n "${TELEGRAM_HTTP_IP_ADDRESS:-}" ]; then
    LISTEN="${TELEGRAM_HTTP_IP_ADDRESS}:$ORIGINAL_PORT"
fi
export TELEGRAM_HTTP_IP_ADDRESS=127.0.0.1
export TELEGRAM_HTTP_PORT=8083
if [ "$ORIGINAL_PORT" -eq 8083 ]; then
    export TELEGRAM_HTTP_PORT=8081
fi
WORK_DIR=${TELEGRAM_WORK_DIR%/}

# --- 8. Generate complete nginx.conf ---
# Write the entire nginx.conf to avoid Alpine include-path differences.
# Different Alpine versions use conf.d vs http.d at different nesting levels,
# so we bypass includes entirely and write a self-contained config.
mkdir -p /var/log/nginx /run/nginx "$WORK_DIR/.nginx_temp"
chown telegram-bot-api:telegram-bot-api "$WORK_DIR/.nginx_temp"
cat > /etc/nginx/nginx.conf << NGINX_EOF
user telegram-bot-api telegram-bot-api;
worker_processes auto;
error_log /var/log/nginx/error.log warn;
pid /run/nginx/nginx.pid;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log off;

    # Temp paths on mounted volume (not container overlay fs)
    # Dot-prefix directory is blocked by nginx location ~ /\. rule
    client_body_temp_path ${WORK_DIR}/.nginx_temp/client_body;
    proxy_temp_path ${WORK_DIR}/.nginx_temp/proxy;

    server {
        listen ${LISTEN};
        server_name _;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Accept-Encoding "";

        client_max_body_size ${CLIENT_MAX_BODY_SIZE:-20m};
        client_body_buffer_size 16m;

        sendfile on;
        tcp_nopush on;
        tcp_nodelay on;

        # --- Defense-in-depth: block path traversal ---
        location ~ \.\. {
            return 403;
        }

        # --- Block hidden files ---
        location ~ /\. {
            return 404;
        }

        # --- Block database/internal files ---
        location ~* \.(binlog|db|sqlite|log)\$ {
            return 404;
        }

        # Never rewrite text in getUpdates, including nested rich messages.
        location ~* ^/bot[^/]+/(?:test/)?getfile/?\$ {
            proxy_pass http://127.0.0.1:${TELEGRAM_HTTP_PORT};
            sub_filter_types application/json;
            sub_filter '"${WORK_DIR}/' '"';
        }

        # Match the bot's own directory, including TDLib's colon fallback
        # on filesystems that require "~", and the test DC suffix.
        location ~ ^/file/bot([0-9]+):([A-Za-z0-9_-]+)/(?:test/)?(\1[:~]\2(?:[:~]T)?/[^/]+/.+)\$ {${ALLOW_BLOCK}
            deny all;
            disable_symlinks on;
            alias ${WORK_DIR}/\$3;
        }
        location /file/ {
            return 404;
        }

        # --- Fallback: proxy everything else to bot-api ---
        location / {
            proxy_pass http://127.0.0.1:${TELEGRAM_HTTP_PORT};
        }
    }
}
NGINX_EOF

# --- 9. Validate and start nginx ---
echo "telegram-files-proxy: nginx on ${LISTEN} -> bot-api on 127.0.0.1:${TELEGRAM_HTTP_PORT}"
echo "telegram-files-proxy: file downloads allowed for: ${ALLOWED_IPS:-NONE}"
nginx -t 2>&1 || { echo "ERROR: nginx config validation failed" >&2; exit 1; }
nginx 2>&1 || { echo "ERROR: nginx failed to start" >&2; exit 1; }

# --- 10. Run original entrypoint (foreground, PID 1) ---
exec /docker-entrypoint.sh
