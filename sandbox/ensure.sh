#!/usr/bin/env bash
# sandbox/ensure.sh — 存活检查（每 5 分钟跑一次，见 wechat-bridge-ensure.timer，
# 或在 Muse 里由等价的 cron 跑；健康时只打一行 OK，需要人干预时才打印原因）。
#
# 做三件事（顺序不可换）：
#   1. 刷新代理凭证（sandbox/proxy-refresh.py，探测通过才替换）；
#      新旧凭证均不通 -> 打印 PROXY_DEAD，退出 2。
#   2. 跑 ilink.py health 看桥的状态；未登录 -> 打印 NOT_LOGGED_IN，退出 3
#      （不要自行重新扫码，等用户扫）；其余不健康 -> 打印原因，退出 1。
#   3. 恢复被虚拟机更换清空的 systemd 单元与提醒定时器：本沙箱约每 2 小时
#      换一次虚拟机，/etc/systemd/system 会被清空，规范副本在
#      sandbox/systemd/。只恢复同时满足三条的提醒定时器：①触发时间在未来；
#      ②无已发送标记；③ /etc 下缺失。已过期、有标记、或已存在的不动——
#      已过期的绝不恢复（Persistent=true 会立即补发，可能是用户已明确
#      不要补发的旧提醒）。
#
# 注意：合并后长轮询由 Muse hook（examples/muse-hook/ilink-watch.sh）
# 承担，不再有 bridge.py serve 那样的常驻进程，所以这里没有 serve 单元
# 要恢复；VM 更换后需要恢复的只有 ensure 定时器本身与提醒定时器。
# 恢复 /etc 下的单元需要 root；没有权限时跳过单元恢复并打印警告，
# 其余检查照常做。
#
# 退出码：0 健康或已恢复；2 代理凭证新旧均不通；3 未登录（需重新扫码）；
# 1 恢复后仍不健康，或单元恢复需要权限而未完成。
#
# 环境变量：
#   ILINK_HOME      部署目录（仓库根），默认本脚本所在仓库的根
#   ILINK_DATA_DIR  数据目录，默认 $ILINK_HOME/data
#   ILINK_CLIENT    ilink.py 路径，默认 $ILINK_HOME/ilink.py
#   SYSTEMD_DIR     单元规范副本目录，默认 $ILINK_HOME/sandbox/systemd
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ILINK_HOME="${ILINK_HOME:-$(dirname "$SCRIPT_DIR")}"
ILINK_DATA_DIR="${ILINK_DATA_DIR:-$ILINK_HOME/data}"
ILINK_CLIENT="${ILINK_CLIENT:-$ILINK_HOME/ilink.py}"
SYSTEMD_DIR="${SYSTEMD_DIR:-$ILINK_HOME/sandbox/systemd}"
PY="${PYTHON:-python3}"

log() { echo "[ensure $(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# 1. 代理凭证刷新（失败不阻塞后续检查，只有新旧均不通才退出）。
proxy_rc=0
"$PY" "$ILINK_HOME/sandbox/proxy-refresh.py" 2>&1 | while IFS= read -r line; do log "proxy: $line"; done
proxy_rc=${PIPESTATUS[0]:-0}
if [ "$proxy_rc" -eq 2 ]; then
  log "PROXY_DEAD: new and old proxy credentials both failed, WeChat sends may fail"
  exit 2
fi

# 2. 健康检查（live probe；--offline 只看本地状态，ensure 用 live 版）。
health_out="$("$PY" "$ILINK_CLIENT" health 2>&1)"
health_rc=$?
if [ "$health_rc" -eq 1 ]; then
  # 1 = warn（比如队列积压）：只记一行，不当成故障。
  log "HEALTH_WARN: ilink.py health exit 1"
  printf '%s\n' "$health_out" | while IFS= read -r line; do log "health: $line"; done
elif [ "$health_rc" -ne 0 ]; then
  if [ ! -s "$ILINK_DATA_DIR/session.json" ] \
     || ! ILINK_DATA_DIR="$ILINK_DATA_DIR" "$PY" -c "import json,os,sys; d=json.load(open(os.path.join(os.environ['ILINK_DATA_DIR'],'session.json'))); sys.exit(0 if d.get('bot_token') else 1)" 2>/dev/null; then
    log "NOT_LOGGED_IN: session missing or has no bot_token, user needs to re-scan"
    exit 3
  fi
  log "HEALTH_BAD: ilink.py health exit $health_rc"
  printf '%s\n' "$health_out" | while IFS= read -r line; do log "health: $line"; done
  # 不在这里反复重启：hook/daemon 自带重启与看门狗，ensure 只负责上报。
  exit 1
fi

# 3a. 恢复 ensure 自身的单元（/etc 被虚拟机更换清空时）。
restored=0
if [ -w /etc/systemd/system ]; then
  for unit in wechat-bridge-ensure.service wechat-bridge-ensure.timer; do
    if [ -f "$SYSTEMD_DIR/$unit" ] && [ ! -f "/etc/systemd/system/$unit" ]; then
      cp "$SYSTEMD_DIR/$unit" "/etc/systemd/system/$unit"
      restored=1
      log "restored /etc/systemd/system/$unit"
    fi
  done
  if [ "$restored" -eq 1 ]; then
    systemctl daemon-reload
    systemctl enable --now wechat-bridge-ensure.timer 2>/dev/null || true
  fi
else
  log "WARN: /etc/systemd/system not writable, unit restore skipped (run as root to restore)"
fi

# 3b. 恢复未来触发、未发送、且缺失的提醒定时器。
now_epoch=$(date +%s)
for timer in "$SYSTEMD_DIR"/wechat-reminder-*.timer; do
  [ -e "$timer" ] || continue
  base="$(basename "$timer")"
  stamp="${base#wechat-reminder-}"
  stamp="${stamp%.timer}"
  oncal="$(grep -m1 '^OnCalendar=' "$timer" | cut -d= -f2-)"
  [ -n "$oncal" ] || continue
  # OnCalendar 末尾可能带时区名（如 "2026-12-08 19:30:00 Asia/Shanghai"），
  # date -d 解析不了这种形式，会失败并返回 0，导致未来提醒被误判为过期
  # 而跳过恢复（2026-12-08 实测）。先原样试，失败则拆出时区名用 TZ 重试。
  target_epoch=$(date -d "$oncal" +%s 2>/dev/null || echo 0)
  if [ "$target_epoch" -eq 0 ]; then
    oncal_tz="${oncal##* }"
    oncal_dt="${oncal% *}"
    case "$oncal_tz" in
      */*) target_epoch=$(TZ="$oncal_tz" date -d "$oncal_dt" +%s 2>/dev/null || echo 0) ;;
    esac
  fi
  if [ "$target_epoch" -le "$now_epoch" ]; then
    continue  # 已过期，绝不恢复
  fi
  if [ -f "$ILINK_DATA_DIR/reminder-$stamp.sent" ]; then
    continue  # 已发送
  fi
  if [ -f "/etc/systemd/system/$base" ]; then
    continue  # 已存在
  fi
  if [ -w /etc/systemd/system ]; then
    svc="${base%.timer}.service"
    cp "$timer" "/etc/systemd/system/$base"
    [ -f "$SYSTEMD_DIR/$svc" ] && cp "$SYSTEMD_DIR/$svc" "/etc/systemd/system/$svc"
    systemctl daemon-reload
    systemctl enable --now "$base" 2>/dev/null || true
    next="$(systemctl list-timers --all "$base" --no-legend 2>/dev/null | awk '{print $1, $2}')"
    log "restored reminder timer $base (next: ${next:-unknown})"
  else
    log "WARN: cannot restore reminder timer $base without write access to /etc/systemd/system"
  fi
done

log "OK: proxy refreshed, health ok, units/timers checked"
exit 0
