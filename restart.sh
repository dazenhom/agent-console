#!/usr/bin/env bash
# ============================================================
#  Agent Console 一键重启（双端口：80 HTTP + 8800 HTTPS）
#  用法：bash restart.sh          正常重启（有在途交接直接中止；有 running 会话会提示确认）
#        bash restart.sh -f       强制重启（跳过在途交接 / running 检查）
#  说明：走 start_dual.py，不要用 run.sh（run.sh 是单端口会打乱端口布局）。
# ============================================================
set -uo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd)"

TOKEN="${AUTH_TOKEN:-123}"
FORCE=0
[ "${1:-}" = "-f" ] && FORCE=1

echo "▶ 0/4 检查是否有在途交接（handoff）…"
# 在途交接 = handoffs.status ∈ (generating, starting)。此时重启会：老进程被杀 → 新进程
# 启动自愈把这次交接判 failed 并回滚，但继任会话的首回合 CLI 已成孤儿（继续跑、不进库、
# 页面看不到），留下「交接显示失败 + 继任会话被归档 + 孤儿回合白干」的半截现场
# （2026-10-23 21:27 实测，见 docs/INCIDENT_HANDOFF_RESTART_RACE_20261023.md）。
# 这不是 running 会话能覆盖的情况：交接中的老会话是锁住的、继任会话的首回合可能刚起。
INFLIGHT=$(python3 - <<'PY' 2>/dev/null || echo "?"
import sqlite3
try:
    db = sqlite3.connect("data/console.db", timeout=2)
    print(db.execute("SELECT count(*) FROM handoffs WHERE status IN ('generating','starting')").fetchone()[0])
except Exception:
    print("?")
PY
)
echo "   在途交接数：$INFLIGHT"
if [ "$INFLIGHT" != "0" ] && [ "$FORCE" != "1" ]; then
  echo "   ✗ 有 $INFLIGHT 条交接正在进行，重启会把它们判死并回滚、且继任会话的回合会变孤儿。"
  echo "     等这次交接结束（新会话首回合完成）再重启；确实要强行中断请用 bash restart.sh -f"
  exit 1
fi
echo "   自动交接开关：HANDOFF_AUTO_ENABLED=${HANDOFF_AUTO_ENABLED:-未设置(默认开=1)}"

echo "▶ 1/4 检查是否有正在运行的会话…"
# 用本机 80 端口查（起不来/查不到就当作 0，不阻塞重启）
RUNNING=$(curl -s --max-time 5 "http://127.0.0.1:80/api/sessions" -H "Authorization: Bearer $TOKEN" 2>/dev/null \
  | python3 -c "import sys,json; print(len([s for s in json.load(sys.stdin) if s.get('status')=='running']))" 2>/dev/null || echo "0")
echo "   running 会话数：$RUNNING"
if [ "$RUNNING" != "0" ] && [ "$FORCE" != "1" ]; then
  echo "   ⚠️  有 $RUNNING 个会话正在运行，重启会中断它们。"
  read -r -p "   确认重启？(y/N) " ans
  case "$ans" in
    y|Y) ;;
    *) echo "   已取消。"; exit 0 ;;
  esac
fi

echo "▶ 2/4 校验代码语法…"
if command -v node >/dev/null 2>&1; then
  node -c web/app.js && echo "   ✓ app.js 语法 OK" || { echo "   ✗ app.js 语法错误，已中止重启"; exit 1; }
fi
python3 -c "import ast; ast.parse(open('server/main.py').read())" \
  && echo "   ✓ main.py 语法 OK" || { echo "   ✗ main.py 语法错误，已中止重启"; exit 1; }

echo "▶ 3/4 停止旧进程并拉起新进程…"
pkill -f "uvicorn server.main:app" 2>/dev/null
sleep 2
LEFT=$(ps aux | grep "uvicorn server.main" | grep -v grep | wc -l | tr -d ' ')
echo "   旧进程剩余：$LEFT"
python3 start_dual.py || { echo "   ✗ start_dual.py 启动失败，已中止"; exit 1; }

echo "▶ 4/4 验证双端口…"
# 轮询最多 60s，而不是固定 sleep 5：库大/网络盘慢时 init_db 常要十几秒，固定 5s 会误报 ✗
# （2026-12-03 实测：服务其实已起来，脚本却报端口未就绪）。用根路径 / 验证（无需鉴权）。
H80=000; H8800=000
for _ in $(seq 1 30); do
  sleep 2
  H80=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://127.0.0.1:80/" 2>/dev/null)
  H8800=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 3 "https://127.0.0.1:8800/" 2>/dev/null)
  [ "$H80" = "200" ] && [ "$H8800" = "200" ] && break
  # 启动已失败就别干等：直接把真正原因（通常是 init_db 的异常）打出来
  if grep -q "Application startup failed" console.log console_http.log 2>/dev/null; then
    echo "   ✗ 服务启动失败，日志中的错误："
    grep -h -E "Error|error:" console.log console_http.log | sort -u | tail -5 | sed 's/^/     /'
    if grep -q "database disk image is malformed" console.log console_http.log 2>/dev/null; then
      echo "     → data/console.db 已损坏，重启无法自愈，需要先修复/恢复数据库。"
    fi
    break
  fi
done
echo "   80  (HTTP)  → $H80  $([ "$H80" = "200" ] && echo '✓' || echo '✗')"
echo "   8800(HTTPS) → $H8800  $([ "$H8800" = "200" ] && echo '✓' || echo '✗')"
if [ "$H80" = "200" ] && [ "$H8800" = "200" ]; then
  echo "✅ 重启完成，双端口正常。刷新页面即可。"
  # Ensure watchdog is running after restart
  WATCHDOG_PID_FILE="/tmp/agent-console-watchdog.pid"
  if [ -f "$WATCHDOG_PID_FILE" ] && kill -0 "$(cat "$WATCHDOG_PID_FILE")" 2>/dev/null; then
      echo "[restart] watchdog already running (pid $(cat $WATCHDOG_PID_FILE))"
  else
      echo "[restart] starting watchdog..."
      nohup bash "$ROOT/watchdog.sh" >/dev/null 2>&1 &
  fi
else
  echo "⚠️  有端口未就绪，看日志：tail -20 console.log / console_http.log"
  exit 1
fi
