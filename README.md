# AGY Switch by CC Switch

通过 CC Switch 官方界面，为 Antigravity CLI（agy）提供命令行切号和额度探测。适合让 Claude Code、脚本或其他本地工具在额度不足时请求一个可用账号。

## 工作原理

工具运行在 Windows 当前桌面会话中，通过 Windows UI Automation 读取 CC Switch 授权中心，展开目标账号的菜单并调用切换按钮。切换后再次读取界面的当前账号标记，确认结果。

- **复用官方切号流程**。不修改 CC Switch 的源码或安装文件，账号授权交给 CC Switch 和 agy。
- **支持白名单**。只在本地配置的账号间轮换，CC Switch 中的其他账号可以继续保留。
- **按额度选择**。通过 agy 自带的 `/usage` 获取 Gemini 额度，优先保留当前可用账号。需要换号时优先探索未查过的账号，然后选择达标且 5 小时窗口刷新最早的账号。
- **减少无谓的查询和切换**。复用有效额度记录，距离当前账号刷新不足 15 分钟时等待，自动切号之间至少间隔 15 分钟。
- **并发保护**。并行探测共用互斥锁和状态文件，记录待确认的切换及切号版本，避免多个调用同时切号。
- **适合命令行接入**。标准输出是一行 JSON，探测结果分为 `ready`、`wait` 和 `error`，调用方只需处理结果。

## 环境要求

- Windows 10 或 Windows 11，当前桌面会话可用
- PowerShell 7（`pwsh`）
- 已安装并运行 CC Switch，授权中心已添加 Antigravity 账号
- 查询额度时需要用户目录下的 `.gemini\bin\agy.exe`

在 Windows 11 上已验证 CC Switch 4.0.44、4.0.45 的界面入口，并在 4.0.46 上实际完成过一次账号切换。Win10、英文界面和不同版本组合尚待验证。

## 配置账号池

在脚本目录创建 `accounts.json`，填入允许自动轮换的完整邮箱。支持任意数量，按列表顺序探索还没有记录的账号。

```json
[
  "first@example.invalid",
  "second@example.invalid"
]
```

这些邮箱是格式示例，使用时替换成 CC Switch 授权中心里已经添加的账号。免费账号等不希望自动使用的账号，可以留在 CC Switch 中，不写入名单。

`accounts.json` 和相邻的 `accounts.json.state.json` 保存在本机，已被 Git 忽略。状态文件记录账号、额度和下次可切换时间，包含个人信息。

## 使用

在 PowerShell 7 进入脚本目录。切到指定账号时，可以允许脚本临时操作 CC Switch 窗口。

```powershell
pwsh -NoProfile -NonInteractive -File .\Switch-AgyAccount.ps1 -Account 'first@example.invalid' -AllowWindowInteraction
```

给自动化工具提供探测入口时，传入原任务额度失败的时间。对同一次失败的后续探测使用相同时间，格式为 ISO 8601。

```powershell
pwsh -NoProfile -NonInteractive -File .\Switch-AgyAccount.ps1 -Probe -QuotaFailureAt '2026-01-01T08:00:00Z'
```

需要使用其他账号池文件时，增加 `-AccountPool '路径\accounts.json'`。同一组并行任务应使用同一个账号池文件。指定邮箱时可加 `-CheckQuota`，切换后查询当前账号额度。

`-Probe` 会按需打开授权中心。如果主窗口在托盘或最小化，完成后会尝试恢复窗口状态。操作可能短暂影响焦点。CC Switch 必须已运行，轻量模式销毁主窗口时需要先打开主窗口。

## 额度和选择规则

当前使用 Gemini 额度判断。5 小时剩余至少 **15%**，且每周剩余至少 **5%** 才返回达标。刚好等于阈值视为达标。

1. 当前账号达标时继续使用。
2. 当前账号不足且阻塞的额度窗口将在 15 分钟内刷新时，等待刷新后复查。
3. 需要换号时，先选未查询的账号，再选已知达标且 5 小时窗口最早刷新的账号。
4. 切换后重新查询目标账号。查询失败或缺少必要数据时返回额度未知。
5. 切换菜单不可用的账号会被临时跳过。切换结果未确认时保留待确认状态。

额度记录只是上次查询时的结果。已到刷新时间的旧记录需要重新确认。实际模型请求是否成功由调用方的后续任务判断。

## 接口结果

`-Probe` 输出一行 JSON。

```json
{
  "status": "already_active",
  "message": "授权中心显示目标账号已在使用。",
  "window": "tray",
  "temporaryRestore": true,
  "foregroundChanged": false,
  "account": "first@example.invalid",
  "generation": 1,
  "quota": {
    "status": "ready",
    "group": "gemini",
    "fiveHourRemainingPct": 80,
    "weeklyRemainingPct": 30
  },
  "probe": "ready"
}
```

| `probe` | 退出码 | 调用方处理 |
| --- | --- | --- |
| `ready` | 0 | 当前账号的 Gemini 额度达到阈值，可以继续原任务 |
| `wait` | 2 | 保留任务，稍后探测。有 `retryAt` 时可等到该时间 |
| `error` | 1 | 查看 `message`，处理配置或本地执行问题 |

`status` 提供更细的结果，例如 `switched`、`already_active`、`agy_running`、`busy`、`pool_wait` 和 `unverified`。`unverified` 表示已经尝试切换但未确认结果，应先核对授权中心。

## 运行边界

检测到本机有 agy 或 Antigravity 进程时，桥接会暂缓切号。运行中的 agy 可能继续使用原账号，已有进程续期时也可能写回原登录。其他进程可以独立运行。

CC Switch 开启自动额度查询时，打开授权中心也可能触发其自身的刷新。CC Switch 界面或 agy 输出格式升级后，需要重新核对兼容性。

本项目依赖 [CC Switch](https://github.com/farion1231/cc-switch) 和本机安装的 Antigravity CLI。
