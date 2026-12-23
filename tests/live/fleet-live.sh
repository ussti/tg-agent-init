#!/usr/bin/env bash
# fleet-live.sh -- run install-fleet.sh for real on a throwaway Ubuntu machine:
# apt, Postgres, systemd, the embedding model, two agents, then a memory
# round trip and a task between agents. Needs root. NEVER run it on a server
# that holds real agents or a real brain: it is meant for a CI runner.
set -euo pipefail
[ "${CI:-}" = true ] || { echo "CI only: this installs a brain on the machine" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly OWNER=111222333
H=/home/agent

echo "== prepare: a user without root, two agents, webhook listeners"
id agent >/dev/null 2>&1 || useradd -m -s /bin/bash agent
cp -a "$SRC" "$H/tg-agent-init"
port=18089
for a in alpha beta; do
  ws="$H/agents/$a/.claude"; sec="$H/.config/tg-agent/$a"
  mkdir -p "$ws/core" "$ws/plugin" "$sec"
  cat > "$ws/agent.conf" <<C
AGENT_NAME="$a"
OWNER_CHAT_ID="$OWNER"
OPERATOR_NAME="Test Owner"
TELEGRAM_WEBHOOK_PORT="$port"
SECRETS_DIR="$sec"
PLUGIN_DIR="$ws/plugin"
AGENT_WS="$ws"
C
  printf 'TELEGRAM_WEBHOOK_TOKEN="hook-%s"\n' "$a" > "$sec/channel.conf"
  chmod 600 "$sec/channel.conf"
  echo '{"mcpServers":{}}' > "$ws/plugin/.mcp.json"
  echo '# rules' > "$ws/core/rules.md"
  echo "# $a — test agent" > "$ws/CLAUDE.md"
  port=$((port + 1))
done
chown -R agent:agent "$H"
cat > /tmp/hooks.py <<'P'
import http.server, sys, threading
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0))).decode()
        with open("/tmp/hooks.log", "a") as f:
            auth = self.headers.get("authorization") == "Bearer " + self.server.tok
            f.write(f"{self.server.server_port} auth={auth} {self.path} {body}\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
    def log_message(self, *a): pass
for p, t in ((18089, "hook-alpha"), (18090, "hook-beta")):
    s = http.server.ThreadingHTTPServer(("127.0.0.1", p), H); s.tok = t
    threading.Thread(target=s.serve_forever).start()
P
nohup python3 /tmp/hooks.py >/tmp/hooks.out 2>&1 &

echo "== the exact commands from the guide"
apt-get install -y patch >/dev/null
echo 'agent ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/agent-fleet && chmod 440 /etc/sudoers.d/agent-fleet
echo "== an install that breaks half-way, then a plain re-run"
printf '[global]\nindex-url = http://127.0.0.1:9/simple\nretries = 0\n' > /etc/pip.conf
if echo | su - agent -c 'cd ~/tg-agent-init && ./install-fleet.sh' > /tmp/broken.log 2>&1; then
  echo "RESULT broken install did not fail"; exit 1
fi
tail -3 /tmp/broken.log
rm /etc/pip.conf
start=$SECONDS
echo | su - agent -c 'cd ~/tg-agent-init && ./install-fleet.sh'
echo "RESULT install seconds: $((SECONDS - start))"

echo "== a second run keeps everything"
echo | su - agent -c 'cd ~/tg-agent-init && ./install-fleet.sh' | tail -12
rm /etc/sudoers.d/agent-fleet

echo "== memory round trip and a task from alpha to beta"
cat > /tmp/call.py <<'P'
import asyncio, re, sys, json
from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client
def tok(a):
    return re.search(r'GBRAIN_BEARER="(.+)"', open(f"/home/agent/.config/tg-agent/{a}/channel.conf").read())[1]
async def call(a, port, tool, args):
    async with streamablehttp_client(f"http://127.0.0.1:{port}/mcp", headers={"Authorization": "Bearer " + tok(a)}) as (r, w, _):
        async with ClientSession(r, w) as s:
            await s.initialize()
            if tool == "names":
                return " ".join(t.name for t in (await s.list_tools()).tools)
            res = await s.call_tool(tool, args)
            return " ".join(getattr(c, "text", "") for c in res.content)
async def main():
    for port, need in ((8767, {"create_decision_note", "create_runbook_note", "create_error_pattern_note"}),
                       (8768, {"recall"}), (8766, {"notify", "ack", "escalate", "list_my_pending"})):
        missing = need - set((await call("alpha", port, "names", {})).split())
        print("RESULT tools on", port, "missing: " + " ".join(sorted(missing)) if missing else "ok")
        if missing: sys.exit(1)
    print("WRITE", (await call("alpha", 8767, "create_decision_note", {"title": "Проверка общей памяти", "body": "Кодовое слово проверки общей памяти: ананас. Живая проверка установки: второй агент должен видеть эту запись.", "tags": ["проверка"]}))[:400])
    # Two Russian titles must stay two notes: they used to share one path.
    paths = [await call("alpha", 8767, "create_runbook_note", {"title": t, "body": t, "tags": ["проверка"]})
             for t in ("Перезапуск сервера", "Обновление панели")]
    ok = len(set(paths)) == 2 and all(p.startswith("created: ") for p in paths)
    print("RESULT Russian titles", "ok" if ok else "COLLIDE", paths)
    if not ok: sys.exit(1)
    print("NOTIFY", (await call("alpha", 8766, "notify", {"to_agent": "beta", "payload": {"title": "Проверка связи", "body": "привет от alpha"}}))[:400])
    for i in range(24):
        out = await call("beta", 8768, "recall", {"query": "кодовое слово проверки общей памяти"})
        if "ананас" in out: print("RESULT recall by beta ok after", i * 5, "s"); return
        await asyncio.sleep(5)
    print("RESULT recall by beta FAILED", out[:400]); sys.exit(1)
asyncio.run(main())
P
rc=0
/opt/gbrain/.venv/bin/python /tmp/call.py || rc=1
sleep 5
if grep -q '^18090 auth=True' /tmp/hooks.log 2>/dev/null; then echo "RESULT task reached beta"; else echo "RESULT task did NOT reach beta"; rc=1; fi
cat /tmp/hooks.log 2>/dev/null || true
systemctl is-active gbrain-memory-mcp gbrain-recall-mcp gbrain-swarm-mcp gbrain-swarm-worker gbrain-ingest-worker || rc=1
bash /usr/local/lib/tg-agent/gbrain-backup.sh && echo "RESULT backup ok" || rc=1
for u in memory-mcp recall-mcp swarm-mcp swarm-worker ingest-worker; do
  echo "MEM $u $(( $(systemctl show -p MemoryPeak --value gbrain-$u 2>/dev/null | grep -E '^[0-9]+$' || echo 0) / 1048576 )) MB peak, restarts $(systemctl show -p NRestarts --value gbrain-$u)"
done
du -sh /opt/gbrain /var/lib/gbrain
ss -tlnp | grep -E ':(80|443|8766|8767|8768|5432) ' || true
# Nothing of the brain may listen outside this machine.
if ss -tlnpH | awk '$4 !~ /^(127\.|\[::1\])/' | grep -E 'caddy|postgres|:(8766|8767|8768|5432) '; then
  echo "RESULT brain port is open to the network"; rc=1
else
  echo "RESULT no public ports"
fi
exit "$rc"
