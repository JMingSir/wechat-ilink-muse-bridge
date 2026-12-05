#!/usr/bin/env bash
# 模板：新建一次性提醒时复制为 sandbox/reminders/send-reminder-<YYYYMMDD-HHMM>.sh，
# 把下面 4 处占位符换成实际值即可。其余逻辑（幂等、互斥、重试）都在
# sandbox/reminders/send-lib.sh 里，见 sandbox/README.md “定时提醒”一节。
# 注意：配套的 .service 里 TimeoutStartSec 须为 600（3 次重试约需 4 分钟）。
# 提醒脚本与定时器只放在部署目录里，不要提交到仓库（提醒全文是私人内容）。
set -uo pipefail

ILINK_HOME="<REPO>"
MARKER="$ILINK_HOME/data/reminder-<YYYYMMDD-HHMM>.sent"
LOG="$ILINK_HOME/logs/reminder-<YYYYMMDD-HHMM>.log"
OWNER_ID="<主人微信号，如 xxxx@im.wechat>"
TEXT="<提醒全文>"

# shellcheck disable=SC1091
. "$ILINK_HOME/sandbox/reminders/send-lib.sh"
send_reminder "$MARKER" "$LOG" "$OWNER_ID" "$TEXT"
