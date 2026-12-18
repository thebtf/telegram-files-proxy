"""Exercise a built image without credentials, external traffic or published ports."""
import json
import subprocess
import sys
import time
from contextlib import contextmanager

IMAGE = sys.argv[1]
TOKEN = "12345:Test_Key-1"


def docker(*args, data=None):
    return subprocess.check_output(["docker", *args], input=data, timeout=45)


def request(container, path, port=8081, upload_size=0):
    method = "POST" if upload_size else "GET"
    headers = f"{method} {path} HTTP/1.0\r\nHost: localhost\r\n"
    if upload_size:
        headers += f"Content-Type: application/octet-stream\r\nContent-Length: {upload_size}\r\n"
    # Keep the write side open while nginx finishes sending the upload upstream.
    client = '{ cat; head -c "$1" /dev/zero; if [ "$1" -gt 0 ]; then sleep 1; fi; } | nc -w 10 127.0.0.1 "$2"'
    response = docker("exec", "-i", container, "sh", "-c", client, "sh", str(upload_size),
                      str(port), data=(headers + "\r\n").encode())
    head, _, body = response.partition(b"\r\n\r\n")
    assert head.startswith(b"HTTP/"), (path, head[:100])
    return int(head.split()[1]), body


# Use a separate static HTTP origin only for successful responses needing a live bot.
FIXTURE = """
cat > /docker-entrypoint.sh <<'SH'
#!/bin/sh
cat >/tmp/origin.conf <<EOF
pid /tmp/origin.pid;
events {}
http {
    default_type application/json;
    server {
        listen 127.0.0.1:$TELEGRAM_HTTP_PORT;
        location ~ getUpdates { alias /tmp/updates; }
        location / { root /tmp; try_files /file =404; }
    }
}
EOF
exec nginx -c /tmp/origin.conf -g 'daemon off;'
SH
exec /wrapper-entrypoint.sh
"""


@contextmanager
def running(fixture=False, **env):
    args = ["run", "-d", "--network", "none", "-e", "TELEGRAM_API_ID=12345",
            "-e", "TELEGRAM_API_HASH=" + "0" * 32]
    for key, value in env.items():
        args.extend(["-e", f"{key}={value}"])
    args.extend(["--entrypoint", "sh", IMAGE, "-c", FIXTURE] if fixture else [IMAGE])
    container = docker(*args).decode().strip()
    try:
        for _ in range(40):
            if subprocess.run(["docker", "exec", container, "nc", "-z", "127.0.0.1",
                               "8083" if "TELEGRAM_LOCAL" in env else "8081"]).returncode == 0:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("HTTP listener did not start")
        yield container
    except BaseException:
        subprocess.run(["docker", "logs", "--tail", "30", container])
        raise
    finally:
        docker("rm", "-f", container)


def check_identity(container, uid, gid):
    status = docker("exec", container, "cat", "/proc/1/status").decode()
    for key, expected in (("Uid", uid), ("Gid", gid)):
        line = next(line for line in status.splitlines() if line.startswith(key + ":"))
        assert int(line.split()[2]) == expected, line
    args = docker("exec", container, "cat", "/proc/1/cmdline").split(b"\0")
    assert b"--local" in args
    return args


print("Real Bot API: direct mode, remapped IDs and stats disabled", flush=True)
with running(PUID="1234", PGID="5678", TELEGRAM_STAT="false") as c:
    args = check_identity(c, 1234, 5678)
    assert b"--http-port=8081" in args and b"--http-stat-port=8082" not in args
    code, body = request(c, "/botBAD/getMe")
    assert code == 401 and json.loads(body)["error_code"] == 401, (code, body)


print("Real Bot API: proxy, stats, upload buffering and default deny", flush=True)
with running(TELEGRAM_LOCAL="false", TELEGRAM_STAT="true") as c:
    args = check_identity(c, 1026, 100)
    assert b"--http-ip-address=127.0.0.1" in args
    assert b"bot_count" in request(c, "/", 8082)[1]
    assert request(c, f"/file/bot{TOKEN}/{TOKEN}/photos/1.jpg")[0] == 403
    # Cross nginx's 16 MiB in-memory threshold and reach the real API.
    code, body = request(c, "/botBAD/sendDocument", upload_size=17 * 1024 * 1024)
    assert code == 401 and json.loads(body)["error_code"] == 401, (code, body[:200])


print("Fixture upstream: getFile -> HTTP download and unmodified long updates", flush=True)
with running(fixture=True, TELEGRAM_LOCAL="0", TELEGRAM_HTTP_PORT="8090",
             ALLOWED_IPS="127.0.0.0/8, 192.168.1.7", TELEGRAM_WORK_DIR="/data") as c:
    path = f"{TOKEN}/photos/file_1.jpg"
    payload = {"ok": True, "result": {"file_path": f"/data/{path}"}}
    docker("exec", "-i", c, "sh", "-c", "cat >/tmp/file", data=json.dumps(payload).encode())
    docker("exec", c, "sh", "-ec",
           f"mkdir -p /data/{TOKEN}/photos; printf download > /data/{path}")
    code, body = request(c, f"/bot{TOKEN}/getFile?file_id=abc", 8090)
    relative = json.loads(body)["result"]["file_path"]
    assert code == 200 and relative == path, body
    assert request(c, f"/file/bot{TOKEN}/{relative}", 8090) == (200, b"download")
    assert request(c, f"/file/bot{TOKEN}/{relative}.db", 8090)[0] == 404
    assert request(c, f"/file/bot{TOKEN}/{TOKEN}/.hidden/file", 8090)[0] == 404
    assert request(c, f"/file/bot12345:Other/{relative}", 8090)[0] == 404
    text = "/data/" + "Длинный абзац. " * 1500 + "Конец."
    paragraph = {"type": "paragraph", "text": text}
    details = {"type": "details", "summary": "More", "blocks": [paragraph]}
    message = {"message_id": 1, "rich_message": {"blocks": [details]}}
    updates = {"ok": True, "result": [{"update_id": 1, "message": message}]}
    raw = json.dumps(updates, ensure_ascii=False).encode()
    docker("exec", "-i", c, "sh", "-c", "cat >/tmp/updates", data=raw)
    code, body = request(c, f"/bot{TOKEN}/getUpdates", 8090)
    assert code == 200 and body == raw, (code, len(body), len(raw))

print("All container tests passed")
