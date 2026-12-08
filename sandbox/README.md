# sandbox/ — 沙箱适配（fork 新增）

这是本 fork 在上游 `wechat-ilink-muse-bridge` 之外加的东西：为一个
**直连腾讯不通、约每 2 小时换一次虚拟机、靠 Muse hook 驱动**的沙箱
环境做的适配。上游的 `ilink.py`、`daemon.py`、`examples/muse-hook/`、
`AGENTS.md` 保持原样（`AGENTS.md` 是上游的部署契约，故意不动，
改了它上游的自动更新也覆盖不了）；所有新增只放在 `sandbox/` 里，
与上游同步时冲突面最小。

```
sandbox/
  proxy-refresh.py        出口代理凭证刷新（探测通过才替换）
  ensure.sh               存活检查（代理、健康、恢复单元与提醒定时器）
  systemd/                ensure 定时器 + 提醒定时器/服务模板
  reminders/              提醒发送共享逻辑 + 新提醒模板
  README.md               本文件
```

## 部署

```bash
# 1. 把占位符换成仓库根目录的绝对路径（systemd 单元与提醒模板里都有）
sed -i "s|__ILINK_HOME__|$PWD|g; s|<REPO>|$PWD|g" \
  sandbox/systemd/* sandbox/reminders/_template-send-reminder.sh

# 2. 按上游 AGENTS.md 登录并绑定主人（扫码一次），数据目录默认 ./data
python3 ilink.py qrcode
python3 ilink.py login <qrcode-id>
python3 ilink.py bind

# 3. 装 ensure 定时器（需要 root；恢复 /etc 单元也要 root）
sudo cp sandbox/systemd/wechat-bridge-ensure.service \
        sandbox/systemd/wechat-bridge-ensure.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now wechat-bridge-ensure.timer
```

第 3 步只装了 systemd 定时器，它自己也在 `/etc` 里，虚拟机更换时
会被一起清掉（见下节）。所以还要再加一个**不在 `/etc` 里的调度器**
定期跑 `ensure.sh` 兜底，本部署用 Muse 定时任务每 5 分钟跑一次。

## 出口代理

本沙箱直连 `ilinkai.weixin.qq.com` 会被拦截
（`SSL: WRONG_VERSION_NUMBER`），只有带认证的出口代理能连通。
`ilink.py` 本身不管理代理，靠 urllib 默认读环境变量，所以凭证要靠
`sandbox/proxy-refresh.py` 维护：

- 用本会话的活凭证写唯一临时文件，值经 `shlex.quote`（口令含 `$`、
  空格、反引号等特殊字符时，不加引号写进 env 文件会被 shell 截断，
  表现为假的 407/000）。
- `curl` 探测通过才原子替换 `data/proxy.env`（0600）；新凭证不通则
  保留旧文件并再探测一次旧文件。
- 退出码：0 = 文件当前可用；2 = 新旧凭证均不通；1 = 无凭证或内部错误。
  只打印状态与 http 码，绝不打印凭证内容。

`systemd` 服务与提醒脚本从 `data/proxy.env` 读凭证
（`EnvironmentFile` / `source`）；服务只在启动时读一次文件，
换凭证后要重启服务才生效。发送前脚本会顺手用活凭证刷新一次文件
（失败不阻塞发送）。

## 虚拟机更换与存活检查

本沙箱约每 2 小时换一次虚拟机，`/etc/systemd/system/` 会被清空。
`sandbox/ensure.sh`（每 5 分钟跑一次）做三件事：

1. 刷新代理凭证（见上节）；新旧均不通 -> 退出 2。
2. 跑 `ilink.py health`：未登录 -> 退出 3（等用户重新扫码，
   不要自行重扫）；warn（退出 1）只记一行；其余不健康 -> 退出 1。
3. 恢复被清空的单元与提醒定时器（规范副本在 `sandbox/systemd/`）：
   只恢复同时满足三条的提醒定时器——①触发时间在未来；
   ②无已发送标记；③ `/etc` 下缺失。已过期、有标记、或已存在的不动；
   **已过期的绝不恢复**（`Persistent=true` 会立即补发，可能是用户
   已明确不要补发的旧提醒）。

注意：合并后长轮询由 Muse hook（`examples/muse-hook/ilink-watch.sh`）
承担，不再有 `bridge.py serve` 那样的常驻进程，所以这里没有 serve
单元要恢复；VM 更换后需要恢复的只有 ensure 定时器本身与提醒定时器。
自托管部署走仓库自带的 `docker-compose.yml` / `daemon.py`，不在
`ensure.sh` 的管辖范围。

### 注意：ensure 定时器恢复不了自己

`ensure.sh` 平时由 `/etc` 下的 `wechat-bridge-ensure.timer`（每 5 分钟）
驱动，但这个定时器自己也在 `/etc` 里。虚拟机更换清空 `/etc` 时，
它自己也被清掉——恢复者本身没了，就没人再来跑 `ensure.sh`。
2026-12-08 早上就发生过一次：05:39 换虚拟机后 ensure 定时器消失，
直到当天下午手动跑了一次 `ensure.sh` 才回来。期间消息收发不受影响
（轮询是 hook 驱动的，住在 home 目录里），但新设的提醒定时器若在
下一次更换前没被恢复，就会丢。

所以不要只依赖 systemd 定时器：再加一个**在 `/etc` 之外的调度器**
定期跑同一份 `ensure.sh`。本部署用 Muse 定时任务（存在运行时里，
换虚拟机也不丢），每 5 分钟跑一次：

```bash
bash sandbox/ensure.sh   # 退出码 0 = 健康或已恢复，保持安静
```

退出码 2（代理新旧凭证均不通）或 3（未登录）时再通知用户；
退出码 1（恢复后仍不健康）如实汇报。其它调度器（cron、systemd
用户级定时器等）只要不在 `/etc` 里、虚拟机更换后还在，都可以。

## 定时提醒

每条提醒三件套（规范来自 2026-12-04 一次提醒两次发送失败后的改进）：

- `sandbox/reminders/send-reminder-<YYYYMMDD-HHMM>.sh`：从
  `_template-send-reminder.sh` 复制，只填时间与提醒全文；提醒脚本
  只放在部署目录里，**不要提交到仓库**（提醒全文是私人内容）。
- systemd 定时器 + 服务：模板在 `sandbox/systemd/`，主通道，在提醒
  时刻 T 触发；**服务的 `TimeoutStartSec` 须为 600**（3 次重试约需
  4 分钟，120 秒会被 systemd 中途杀掉）。
- runonce cron 备份：在 **T+8 分钟**触发（季度对齐的 cron 最多提前
  5 分钟派发，T+8 能保证在定时器触发之后）。

### 发送逻辑（`sandbox/reminders/send-lib.sh`，ilink.py 版）

- 幂等：只有成功才写 `data/reminder-<YYYYMMDD-HHMM>.sent` 标记；
  有标记直接跳过。另有 `--key reminder-<YYYYMMDD-HHMM>` 的上游
  发送账本兜底：同一 key 重复调用直接回 `SEND_ALREADY_SENT`。
- 互斥：`flock` 非阻塞锁；定时器与 cron 备份同时跑时，只有一个
  实例真正发送，另一个直接退出，不会重复发送。
- 发送路径：先 `ilink.py proactive`（缓存的 context_token）；没有
  缓存会报 `NO_CONTEXT_TOKEN`，此时改走
  `ilink.py send <owner> ""`（空 context_token，即不带 token 发）。
- 重试：只对两类情况重试，最多 3 次，间隔 90 秒，每次重试前重查标记：
  (a) 服务端明确拒绝——输出里有 `SEND_FAILED` / `PROACTIVE_FAILED`
  且含 `ret:`（如 ret -2 prepare failed）；(b) `TOKEN_STALE`
  （-14 退避窗口内，token 可能自愈，上游也要求当作暂态、稍后重试）。
  以下绝不重试：`SEND_ERROR`（网络异常，上游已在内部用同一
  client_id 重试过一次，结果不明确）、`LEDGER_WRITE_FAILED`
  （可能已送达但账本没确认）、`NO_TOKEN` / `TOKEN_EXPIRED` /
  账本损坏、以及不含服务端 ret 的失败。
- 返回值：0 = 已发/已发过/另一实例在发；3 = 结果不明确；
  1 = 明确失败（重试耗尽或不可重试的失败）。

### 备份 cron 的核查与兜底（T+8）

1. 运行提醒脚本。
2. 检查已发送标记：存在 -> 在主聊天简短告知提醒已发出。
3. 不存在 -> 等 120 秒再查一次（定时器可能还在重试且持有锁）。
4. 仍不存在 -> **把提醒全文发到主聊天兜底**，并如实说微信两个通道
   都没发出去、不要自行往微信重发。
5. 脚本返回 exit 3（结果不明确）时同样把全文贴到主聊天，并说明
   微信送达不确定、请用户以微信实际所见为准；不盲目往微信重发。
6. cron 正文里必须包含提醒全文，否则兜底时无内容可贴。

## 送达语义（实测教训）

- **`ret=0` 不等于送达**：2026-11-27 一次 1131 字的回答三次返回
  ret=0，用户微信只收到服务端代回的“请稍后再试”。**只以用户微信
  实际所见为准**。
- **结果不明确不等于没送到**：同一次拆分重发里，返回网络超时
  （exit 3）的那条反而到了；返回 ret=0 的两条反而没到。
  不要凭退出码盲目补发。
- **ret -2 明确拒绝**：2026-12-04 18:25–22:29，服务端持续拒绝发送
  （`{"ok": false, "ret": -2, "errmsg": "prepare failed"}`），22:30
  用户从微信发来一条消息后恢复。最可能的原因是会话过期——此前
  最后一条收到微信消息是 11 月 30 日，隔了约 4 天，是第一次这么长
  的间隔；此前每次成功的主动发送都跟在数小时到十几小时内的一条
  收到消息之后。**这只是推断**：约 4 小时的服务端故障恰好在 22:30
  结束也不能完全排除。能做的：提醒当天保持微信互动、重试、主聊天兜底。
- 上游的回执确认（`delivery_pending.json`，120 秒内没回显报
  `no_echo`）能部分发现静默丢消息，但**不能替代用户实际确认**。

## 有意没移植的东西

- `bridge.py serve` 的常驻长轮询循环：合并后长轮询由 hook 驱动
  （`examples/muse-hook/ilink-watch.sh`），`tasks.json` 队列由上游
  的 pending 队列取代。
- `bridge.py` 的命令行（`claim` / `complete` / `status`）：对应功能
  在上游是 `ilink.py poll` / `commit` / `health`，不要两套并存。
- `bridge.py` 的 0/1/3 退出码契约：上游 `send` / `proactive` 只
  返回 0/1/2/3（其中 3 是 `TOKEN_STALE`，不是“不确定”），
  `send-lib.sh` 改按输出文本分类，见上节。

## 与上游同步

```bash
git remote add upstream https://github.com/gfydfhcf/wechat-ilink-muse-bridge.git
git fetch upstream
git merge upstream/main   # 或 rebase；sandbox/ 独立成目录，冲突面小
```

`AGENTS.md` 是上游的部署契约，本 fork 故意不动它；如果上游改了
`AGENTS.md`，更新程序会把新版下到 `AGENTS.md.new`，按上游 README
的说明手动对照。订阅更新提醒（`ilink.py version-check --notify`）
只通知上游 Release，不包含本 fork 的沙箱改动。
