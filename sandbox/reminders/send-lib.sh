#!/usr/bin/env bash
# sandbox/reminders/send-lib.sh — 定时提醒的共享发送逻辑（ilink.py 版），
# 供各 send-reminder-*.sh 引用。由上游仓库之外的沙箱适配移植而来，
# 对应原 bridge.py 版的 reminders/send-lib.sh，语义相同，命令改成 ilink.py。
#
# 与上游 ilink.py 的发送语义对照（见 ilink.py cmd_send / cmd_proactive）：
# - ilink.py 只返回 0/1/2/3，没有 bridge.py 的 exit 3 = 不确定：网络异常
#   时它在内部已用同一 client_id 重试过一次，再盲目重发可能重复。
#   所以这里按输出文本分类，不只看退出码。
# - proactive 优先用缓存的 context_token；没有缓存会报 NO_CONTEXT_TOKEN，
#   此时改走 send <owner> ""（空 context_token，即不带 token 发），
#   与原来 bridge.py 不带 token 也能发的行为一致。
# - --key 用提醒自己的编号（reminder-<YYYYMMDD-HHMM>），上游的发送账本
#   会按 key 去重：同一 key 重复调用直接回 SEND_ALREADY_SENT 不重发，
#   重试复用同一 client_id，服务端去重兜底。
#
# 规则：
# - 幂等：已发送标记存在时直接跳过；只有成功才写标记。
# - 互斥：flock 非阻塞锁；另一实例正在发送时本实例直接退出（由对方负责），
#   避免定时器与 cron 备份同时发送造成重复。
# - 重试：只对两类情况重试，最多 3 次，间隔 ${SEND_RETRY_SLEEP:-90} 秒，
#   每次重试前重查标记：
#   (a) 服务端明确拒绝：输出里有 SEND_FAILED / PROACTIVE_FAILED 且含
#       'ret':（服务端回了明确的错误，如 ret -2 prepare failed）；
#   (b) TOKEN_STALE：-14 退避窗口内，token 可能自愈，上游也要求当作
#       暂态、稍后重试；不要因此要求用户重新扫码。
#   以下绝不重试：SEND_ERROR（网络异常，上游已内部重试一次，结果不明确，
#   返回 3）、LEDGER_WRITE_FAILED（可能已送达但账本没确认，返回 3）、
#   NO_TOKEN / TOKEN_EXPIRED / LEDGER_CORRUPT / LEDGER_ERROR、以及
#   SEND_FAILED 但不含服务端 ret 的情况（返回 1）。
# - 返回值：0=已发/已发过/另一实例在发；3=结果不明确；1=明确失败（重试耗尽
#   或不可重试的失败）。
# - 调用方 systemd service 的 TimeoutStartSec 须为 600（3 次重试约需 4 分钟）。
#
# 环境变量：
#   ILINK_HOME      部署目录（仓库根），默认本脚本所在仓库的根
#   ILINK_CLIENT    ilink.py 路径，默认 $ILINK_HOME/ilink.py
#   ILINK_DATA_DIR  数据目录，默认 $ILINK_HOME/data
#
# 测试：设 ILINK_CLIENT 指向模拟 ilink、SEND_RETRY_SLEEP=1 可加速；不发真实微信。

send_reminder() {
  local marker="$1" log="$2" owner_id="$3" text="$4"
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local ilink_home="${ILINK_HOME:-$(dirname "$(dirname "$script_dir")")}"
  local ilink_client="${ILINK_CLIENT:-$ilink_home/ilink.py}"
  local data_dir="${ILINK_DATA_DIR:-$ilink_home/data}"
  local lock_file="$data_dir/.reminder-send.lock"
  local sleep_secs="${SEND_RETRY_SLEEP:-90}"
  local max_attempts=3
  local attempt=1 out rc
  local stamp key
  stamp="$(basename "$marker" .sent)"
  stamp="${stamp#reminder-}"
  key="reminder-$stamp"

  mkdir -p "$ilink_home/logs" "$data_dir"
  echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') reminder run started" >> "$log"

  if [ -f "$marker" ]; then
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') already sent, skip" >> "$log"
    return 0
  fi

  # 互斥锁：非阻塞；拿不到说明另一实例正在发送，本实例直接退出。
  exec 9>"$lock_file"
  if ! flock -n 9; then
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') another sender active, skip" >> "$log"
    exec 9>&-
    return 0
  fi

  # 出口代理凭证：优先用本会话的活凭证；会话里没有才读 data/proxy.env。
  # 发送前顺手用活凭证刷新一次文件（失败不阻塞发送）。
  if [ -z "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
    if [ -f "$data_dir/proxy.env" ]; then
      set -a
      # shellcheck disable=SC1091
      . "$data_dir/proxy.env"
      set +a
    fi
  fi
  python3 "$ilink_home/sandbox/proxy-refresh.py" >/dev/null 2>&1 || true

  # 一次发送尝试：先 proactive（缓存 token），无缓存时改走无 token 的 send。
  # 输出进 $out，退出码进 rc；调用方只看这两个值。
  send_once() {
    local o r
    o="$(printf '%s' "$text" | python3 "$ilink_client" proactive "$owner_id" - --key "$key" 2>&1)"
    r=$?
    if printf '%s' "$o" | grep -q "NO_CONTEXT_TOKEN"; then
      o="$(printf '%s' "$text" | python3 "$ilink_client" send "$owner_id" "" - --key "$key" 2>&1)"
      r=$?
    fi
    printf '%s' "$o"
    return "$r"
  }

  while [ "$attempt" -le "$max_attempts" ]; do
    if [ -f "$marker" ]; then
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') already sent, skip" >> "$log"
      exec 9>&-
      return 0
    fi
    out="$(send_once)"
    rc=$?
    echo "$out" >> "$log"
    if [ "$rc" -eq 0 ]; then
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') sent ok" >> "$log"
      : > "$marker"
      chmod 600 "$marker"
      exec 9>&-
      return 0
    elif printf '%s' "$out" | grep -q "SEND_ERROR\|LEDGER_WRITE_FAILED"; then
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') send uncertain ($out), NOT marked sent, do not blindly resend" >> "$log"
      exec 9>&-
      return 3
    elif printf '%s' "$out" | grep -q "TOKEN_STALE"; then
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') token stale (attempt $attempt/$max_attempts), will retry" >> "$log"
      if [ "$attempt" -lt "$max_attempts" ]; then
        sleep "$sleep_secs"
      fi
      attempt=$((attempt + 1))
    elif printf '%s' "$out" | grep -qE "SEND_FAILED|PROACTIVE_FAILED" \
      && printf '%s' "$out" | grep -qE "['\"]ret['\"]:"; then
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') definite server refusal (attempt $attempt/$max_attempts), will retry" >> "$log"
      if [ "$attempt" -lt "$max_attempts" ]; then
        sleep "$sleep_secs"
      fi
      attempt=$((attempt + 1))
    else
      echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') send failed (exit $rc), NOT marked sent, not retryable, no retry" >> "$log"
      exec 9>&-
      return 1
    fi
  done
  echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') send failed after $max_attempts attempts, NOT marked sent" >> "$log"
  exec 9>&-
  return 1
}
