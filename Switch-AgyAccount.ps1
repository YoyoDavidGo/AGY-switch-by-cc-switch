#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Account = '',

    [string]$AccountPool,

    [switch]$Probe,

    [string]$QuotaFailureAt,

    [switch]$CheckQuota,

    [ValidateRange(3, 60)]
    [int]$TimeoutSeconds = 12,

    [switch]$AllowWindowInteraction
)

$ErrorActionPreference = 'Stop'
# 标准输出固定为 UTF-8（不带 BOM），调用方读管道时不受系统代码页影响
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Find-Controls($Root, [string]$Name, $Type) {
    $conditions = [System.Windows.Automation.Condition[]]@(
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::NameProperty, $Name,
            [System.Windows.Automation.PropertyConditionFlags]::IgnoreCase),
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $Type)
    )
    $Root.FindAll('Descendants', [System.Windows.Automation.AndCondition]::new($conditions))
}

function Get-AgyGroup($Window) {
    $groups = @(Find-Controls $Window 'Antigravity' ([System.Windows.Automation.ControlType]::Group))
    if ($groups.Count -eq 1) { $groups[0] }
}

function Get-AgyRows($Group) {
    # WebView2 将账号行的容器折叠到组内。使用邮箱和同名菜单按钮划定账号行。
    $login = $null
    $active = $false
    foreach ($element in $Group.FindAll('Descendants', [System.Windows.Automation.Condition]::TrueCondition)) {
        $control = $element.Current
        if ($control.ControlType -eq [System.Windows.Automation.ControlType]::Text) {
            if ($control.Name -match $emailPattern) {
                $login = $control.Name
                $active = $false
            } elseif ($control.Name -in 'agy 在用', 'In use by agy', 'Antigravity 在用', 'In use by Antigravity') {
                $active = $true
            }
        } elseif ($login -and $control.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
            $control.Name -in "$login 的更多操作", "More actions for $login") {
            [pscustomobject]@{ Login = $login; Active = $active; Menu = $element; MenuName = $control.Name }
            $login = $null
            $active = $false
        }
    }
}

function Wait-Ui([scriptblock]$Read, [int]$Milliseconds) {
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        try { $value = & $Read } catch [System.Windows.Automation.ElementNotAvailableException] { $value = $null }
        if ($null -ne $value) { return $value }
        Start-Sleep -Milliseconds 150
    } while ($clock.ElapsedMilliseconds -lt $Milliseconds)
}

function Get-Invoke($Element) {
    $pattern = $null
    if ($Element.Current.IsEnabled -and $Element.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern
    }
}

function Test-AgyRunning {
    [bool](Get-Process | Where-Object ProcessName -Match '^(agy|antigravity)([._ -]|$)' | Select-Object -First 1)
}

function Set-AccountMenuUnavailable {
    # 跳过一个完整的 15 分钟探测周期，下一轮可选其他账号。
    $poolState.skipUntil[$Account] = [DateTimeOffset]::UtcNow.AddMinutes(30).ToString('o')
    Save-AgyPoolState $poolStatePath $poolState
    $result.status = 'pool_wait'
}

function Test-MinimizedBackground {
    [AgyBridgeWindow]::IsIconic($handle) -and [AgyBridgeWindow]::IsWindowVisible($handle) -and
        [AgyBridgeWindow]::GetForegroundWindow() -eq $foreground -and $foreground -ne $handle
}

function Show-BridgeWindow([int]$Command) {
    if (-not [AgyBridgeWindow]::ShowWindowAsync($handle, $Command)) { throw '无法临时打开 CC Switch 主窗口。' }
    $result.temporaryRestore = $true
    if (-not (Wait-Ui {
        if ([AgyBridgeWindow]::IsWindowVisible($handle) -and -not [AgyBridgeWindow]::IsIconic($handle)) { $true }
    } 2500)) { throw '等待 CC Switch 主窗口显示超时。' }
}

function Read-VerifiedAgyQuota([string]$ExpectedAccount) {
    $quota = Get-AgyQuota
    $group = Get-AgyGroup $window
    $active = if ($group) { @(Get-AgyRows $group | Where-Object Active) }
    if (@($active).Count -ne 1 -or $active[0].Login -ne $ExpectedAccount) {
        $quota.status = 'unknown'
        $quota.fiveHourRemainingPct = $quota.fiveHourResetAt = $null
        $quota.weeklyRemainingPct = $quota.weeklyResetAt = $null
    }
    $quota
}

$emailPattern = '^[^\s@]+@[^\s@]+\.[^\s@]+$'
$Account = $Account.Trim()
$exitCode = 1
$result = [ordered]@{ status = 'error'; message = ''; window = $null; temporaryRestore = $false; foregroundChanged = $false }
$handle = [IntPtr]::Zero
$locked = $false
$invoked = $false
$mutex = $null
$poolState = $null
$failureAt = [DateTimeOffset]::MinValue

try {
    if (-not $IsWindows) { throw '请在 Windows 中运行桥接脚本。' }
    if ($Probe) { $AllowWindowInteraction = $true }
    if ($Probe -and -not $AccountPool) { $AccountPool = Join-Path $PSScriptRoot 'accounts.json' }
    if ($QuotaFailureAt -and (-not $AccountPool -or -not [DateTimeOffset]::TryParse($QuotaFailureAt,
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$failureAt))) {
        throw '额度失败时间需要与账号池一起使用，并传入有效的 ISO 8601 时间。'
    }
    if (($AccountPool -and $Account) -or (-not $AccountPool -and $Account -notmatch $emailPattern)) {
        throw '请传入完整邮箱，或用 -AccountPool 指定账号池 JSON 文件。'
    }
    if ($AccountPool -or $CheckQuota) { . (Join-Path $PSScriptRoot 'AgyQuotaPool.ps1') }
    if ($AccountPool) {
        if (-not (Test-Path -LiteralPath $AccountPool -PathType Leaf)) { throw '找不到账号池配置，请检查 accounts.json 的路径。' }
        $poolPath = (Resolve-Path -LiteralPath $AccountPool).ProviderPath
        $poolAccounts = @(Read-AgyPool $poolPath $emailPattern)
        $poolStatePath = "$poolPath.state.json"
    }

    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class AgyBridgeWindow {
    private const int WindowStyleIndex = -16;
    private const int MinimizeBox = 0x00020000;
    private delegate bool WindowCallback(IntPtr handle, IntPtr parameter);
    [DllImport("user32.dll")] private static extern bool EnumWindows(WindowCallback callback, IntPtr parameter);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint id);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr handle, StringBuilder output, int capacity);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr handle, StringBuilder output, int capacity);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] private static extern int GetWindowLong(IntPtr handle, int index);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr handle);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr handle);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr handle);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr handle, int command);

    public static IntPtr FindMain(uint process) {
        IntPtr result = IntPtr.Zero;
        EnumWindows((handle, parameter) => {
            GetWindowThreadProcessId(handle, out uint owner);
            if (owner != process) return true;
            // 主窗口和托盘弹窗共用标题和窗口类。主窗口带最小化样式。
            if ((GetWindowLong(handle, WindowStyleIndex) & MinimizeBox) == 0) return true;
            var name = new StringBuilder(128);
            GetClassName(handle, name, name.Capacity);
            if (name.ToString() != "Tauri Window") return true;
            GetWindowText(handle, name, name.Capacity);
            if (name.ToString() != "CC Switch") return true;
            if (result != IntPtr.Zero) {
                result = IntPtr.Zero;
                return false;
            }
            result = handle;
            return true;
        }, IntPtr.Zero);
        return result;
    }
}
'@

    $mutex = [System.Threading.Mutex]::new($false, 'Local\CCSwitch-AgyAccount-Bridge')
    try { $locked = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) {
        $result.status = 'busy'
        $exitCode = 2
        throw '另一个桥接命令正在运行。'
    }

    $session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $processes = @(Get-Process -Name cc-switch -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)
    if ($processes.Count -ne 1) {
        if ($Probe) { $result.status = 'window_interaction_required'; $exitCode = 2 }
        throw '请在当前 Windows 桌面会话中打开一个 CC Switch 实例。'
    }
    $handle = [AgyBridgeWindow]::FindMain($processes[0].Id)
    if ($handle -eq [IntPtr]::Zero) {
        if ($Probe) { $result.status = 'window_interaction_required'; $exitCode = 2 }
        throw '找不到 CC Switch 主窗口，请通过托盘打开主界面后重试。'
    }

    $foreground = [AgyBridgeWindow]::GetForegroundWindow()
    $result.window = if (-not [AgyBridgeWindow]::IsWindowVisible($handle)) { 'tray' }
        elseif ([AgyBridgeWindow]::IsIconic($handle)) { 'minimized' } else { 'visible' }
    if ($result.window -eq 'tray') {
        if (-not $AllowWindowInteraction) {
            $result.status = 'window_interaction_required'
            $exitCode = 2
            throw 'CC Switch 主窗口已隐藏。请从托盘打开主窗口后重试。'
        }
        Show-BridgeWindow 4 # SW_SHOWNOACTIVATE
    }
    if (-not $AllowWindowInteraction -and -not (Test-MinimizedBackground)) {
        $result.status = 'window_interaction_required'
        $exitCode = 2
        throw '后台模式需要把 CC Switch 停在授权中心并最小化到任务栏。'
    }

    $window = [System.Windows.Automation.AutomationElement]::FromHandle($handle)
    $buttonType = [System.Windows.Automation.ControlType]::Button
    $menuType = [System.Windows.Automation.ControlType]::Menu
    $switchType = [System.Windows.Automation.ControlType]::MenuItem

    $group = Get-AgyGroup $window
    if (-not $group) {
        if (-not $AllowWindowInteraction) {
            $result.status = 'window_interaction_required'
            $exitCode = 2
            throw '最小化窗口的授权中心不可访问。请先打开授权中心，再最小化到任务栏。'
        }
        if ([AgyBridgeWindow]::IsIconic($handle)) { Show-BridgeWindow 9 } # SW_RESTORE
        # 从托盘恢复后，主窗口先显示，WebView2 的控件稍后才出现。
        $openAccounts = Wait-Ui {
            $navigation = @(Find-Controls $window '授权中心' $buttonType; Find-Controls $window 'Accounts' $buttonType)
            if ($navigation.Count -eq 1) { Get-Invoke $navigation[0] }
        } 3500
        if (-not $openAccounts) {
            throw '找不到可调用的授权中心入口。'
        }
        if (-not (Get-AgyGroup $window)) { $openAccounts.Invoke() }
    }
    $rows = @(Wait-Ui {
        $group = Get-AgyGroup $window
        if ($group) { Get-AgyRows $group }
    } 3500)
    $current = @($rows | Where-Object Active)
    if ($current.Count -ne 1) { throw '授权中心未显示唯一的 agy 当前账号，无法安全确认切换结果。' }

    if ($AccountPool) {
        $availableLogins = @($rows | Group-Object Login | Where-Object Count -EQ 1 | ForEach-Object Name)
        $missingAccounts = @($poolAccounts | Where-Object { $_ -notin $availableLogins })
        if ($missingAccounts.Count) { throw '账号池含未在授权中心唯一匹配的邮箱，请核对配置。' }

        $poolState = Read-AgyPoolState $poolStatePath
        if (-not $poolState.Contains('skipUntil')) { $poolState.skipUntil = @{} }
        $currentLogin = $current[0].Login.ToLowerInvariant()
        $accountChanged = $poolState.account -ne $currentLogin
        if ($accountChanged) {
            if ($poolState.account) {
                $poolState.generation++
                # 换下来的号可能已被用掉一截（例如手动提前切号），“够用”的旧记录改成需要复查，数字保留
                $previous = $poolState.records[$poolState.account]
                if ($previous -and $previous.status -eq 'ready') { $previous.status = 'unknown' }
            }
            $poolState.account = $currentLogin
            # 当前账号已变（自动切号到位或用户手动换号），上次未确认的切号作废；nextAttemptAt 保留，自动切号间隔照旧
            $poolState.pendingTarget = $null
            Save-AgyPoolState $poolStatePath $poolState
        }
        $result.account = $currentLogin
        $result.generation = $poolState.generation
        $result.quota = $null
        $now = [DateTimeOffset]::UtcNow
        if ($poolState.pendingTarget -and $poolState.nextAttemptAt -and [DateTimeOffset]$poolState.nextAttemptAt -gt $now) {
            $result.status = 'pool_wait'
            $result.retryAt = $poolState.nextAttemptAt
            $exitCode = 2
            throw '上次切号未确认，等待下次探测前不会再尝试切号。'
        }
        $lastQuota = $poolState.records[$currentLogin]
        if ($currentLogin -in $poolAccounts) {
            if (-not $accountChanged -and (Test-AgyQuotaReusable $lastQuota $now $failureAt)) {
                $result.quota = $lastQuota
            } else {
                if (Test-AgyRunning) {
                    $result.status = 'agy_running'
                    $exitCode = 2
                    throw '检测到 Antigravity 或 agy 进程在运行，本次不查询额度或切换。'
                }
                $result.quota = Read-VerifiedAgyQuota $currentLogin
                $poolState.records[$currentLogin] = $result.quota
                Save-AgyPoolState $poolStatePath $poolState
            }
        }

        if ($result.quota.status -eq 'ready') {
            $Account = $currentLogin
        } else {
            $result.status = 'pool_wait'
            $exitCode = 2
            if ($poolState.nextAttemptAt -and [DateTimeOffset]$poolState.nextAttemptAt -gt $now) {
                $result.retryAt = $poolState.nextAttemptAt
                throw '本轮已经尝试过切号，等待下次额度探测。'
            }
            if ($result.quota.status -eq 'unknown') { throw '当前账号额度未知，本轮不尝试换号。' }
            $currentRetryAt = Get-AgyQuotaRetryAt $result.quota $now
            if ($currentRetryAt -and $currentRetryAt -le $now.AddMinutes(15)) {
                $result.retryAt = $currentRetryAt.ToUniversalTime().ToString('o')
                throw '当前账号的不足额度将在 15 分钟内刷新，等待刷新后复查。'
            }
            $Account = Select-AgyPoolCandidate $poolAccounts $poolState.records $currentLogin $now $poolState.skipUntil
            if (-not $Account) {
                $retryAt = $poolAccounts | ForEach-Object { Get-AgyQuotaRetryAt $poolState.records[$_] $now } |
                    Sort-Object | Select-Object -First 1
                $skipExpiry = $poolAccounts | ForEach-Object {
                    if ($poolState.skipUntil[$_] -and [DateTimeOffset]$poolState.skipUntil[$_] -gt $now) { [DateTimeOffset]$poolState.skipUntil[$_] }
                } | Sort-Object | Select-Object -First 1
                if ($skipExpiry -and (-not $retryAt -or $skipExpiry -lt $retryAt)) { $retryAt = $skipExpiry }
                if ($retryAt) { $result.retryAt = $retryAt.ToUniversalTime().ToString('o') }
                throw '账号池暂时没有达标或待复查的账号。'
            }
            $result.status = 'error'
            $exitCode = 1
        }
    }

    $target = @($rows | Where-Object Login -EQ $Account)
    if ($target.Count -ne 1) { throw '授权中心未找到唯一匹配的 Antigravity 账号。请核对已保存的邮箱。' }

    if ($target[0].Active) {
        $result.status = 'already_active'
        $result.message = '授权中心显示目标账号已在使用。'
        $exitCode = 0
    } else {
        if (Test-AgyRunning) {
            $result.status = 'agy_running'
            $exitCode = 2
            throw '检测到 Antigravity 或 agy 进程在运行，本次没有切换。'
        }

        $menus = @(Find-Controls $window $target[0].MenuName $menuType)
        if ($menus.Count -eq 0) {
            if (-not $AllowWindowInteraction -and -not (Test-MinimizedBackground)) {
                $result.status = 'window_interaction_required'
                $exitCode = 2
                throw '展开菜单前窗口或焦点发生变化，本次没有切换。'
            }
            $expand = $null
            if (-not $target[0].Menu.Current.IsEnabled -or -not $target[0].Menu.TryGetCurrentPattern(
                    [System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$expand)) {
                if ($poolState) { Set-AccountMenuUnavailable }
                throw '目标账号菜单无法展开。'
            }
            $expand.Expand()
        }

        $switch = Wait-Ui {
            $menus = @(Find-Controls $window $target[0].MenuName $menuType)
            if ($menus.Count -eq 1) {
                $actions = @(Find-Controls $menus[0] '切换 agy 到这个账号' $switchType
                    Find-Controls $menus[0] 'Switch agy to this account' $switchType
                    Find-Controls $menus[0] '切换 Antigravity 到这个账号' $switchType
                    Find-Controls $menus[0] 'Switch Antigravity to this account' $switchType)
                if ($actions.Count -eq 1) { Get-Invoke $actions[0] }
            }
        } 2500
        if (-not $switch) {
            if ($poolState) { Set-AccountMenuUnavailable }
            throw '目标账号没有可调用的切换项，账号可能需要重新登录。'
        }

        if (Test-AgyRunning) {
            $result.status = 'agy_running'
            $exitCode = 2
            throw '准备切换时检测到 Antigravity 或 agy 进程，本次没有切换。'
        }
        if (-not $AllowWindowInteraction -and -not (Test-MinimizedBackground)) {
            $result.status = 'window_interaction_required'
            $exitCode = 2
            throw '准备切换时窗口或焦点发生变化，本次没有切换。'
        }

        if ($poolState) {
            $poolState.pendingTarget = $Account
            $poolState.nextAttemptAt = [DateTimeOffset]::UtcNow.AddMinutes(15).ToString('o')
            Save-AgyPoolState $poolStatePath $poolState
        }
        $invoked = $true
        $switch.Invoke()
        $verified = Wait-Ui {
            $group = Get-AgyGroup $window
            if ($group) {
                $active = @(Get-AgyRows $group | Where-Object Active)
                if ($active.Count -eq 1 -and $active[0].Login -eq $Account) { $true }
            }
        } ($TimeoutSeconds * 1000)
        if (-not $verified) { throw '已调用切换，但未能确认目标账号变为 agy 当前账号。请核对授权中心。' }

        $result.status = 'switched'
        $result.message = '授权中心已确认 agy 当前账号为目标账号。'
        $exitCode = 0

        if ($poolState) {
            $poolState.account = $Account
            $poolState.pendingTarget = $null
            $poolState.generation++
            [void]$poolState.records.Remove($Account)
            $result.account = $Account
            $result.generation = $poolState.generation
            $result.quota = $null
            Save-AgyPoolState $poolStatePath $poolState
        }
    }

    if (($CheckQuota -and -not $poolState) -or ($poolState -and $result.status -eq 'switched')) {
        if (-not (Test-AgyRunning)) {
            $result.quota = Read-VerifiedAgyQuota $Account
        } else {
            $result.quota = New-AgyQuota
        }
        if ($poolState) {
            $poolState.records[$Account] = $result.quota
            Save-AgyPoolState $poolStatePath $poolState
            if ($result.quota.status -ne 'ready') { $result.retryAt = $poolState.nextAttemptAt }
        }
    }
} catch {
    if ($result.status -eq 'pool_wait') { $exitCode = 2 }
    if ($invoked -and $result.status -ne 'switched') {
        $result.status = 'unverified'
        $exitCode = 3
    } elseif ($result.status -eq 'switched') {
        $exitCode = 1
    }
    $result.message = $_.Exception.Message
} finally {
    if ($handle -ne [IntPtr]::Zero) {
        if ($AllowWindowInteraction -and [AgyBridgeWindow]::FindMain($processes[0].Id) -eq $handle) {
            if ($foreground -ne [IntPtr]::Zero -and $foreground -ne $handle -and
                [AgyBridgeWindow]::GetForegroundWindow() -eq $handle) {
                [void][AgyBridgeWindow]::SetForegroundWindow($foreground)
            }
            if ($result.window -eq 'tray' -and $result.temporaryRestore) {
                [void][AgyBridgeWindow]::ShowWindowAsync($handle, 0) # SW_HIDE
                if (-not (Wait-Ui { if (-not [AgyBridgeWindow]::IsWindowVisible($handle)) { $true } } 1500)) {
                    $result.windowRestoreWarning = '未能确认 CC Switch 已隐藏到托盘。'
                }
            } elseif ($result.window -eq 'minimized' -and -not [AgyBridgeWindow]::IsIconic($handle)) {
                [void][AgyBridgeWindow]::ShowWindowAsync($handle, 7) # SW_SHOWMINNOACTIVE
                if (-not (Wait-Ui { if ([AgyBridgeWindow]::IsIconic($handle)) { $true } } 1500)) {
                    $result.windowRestoreWarning = '未能确认 CC Switch 已重新最小化。'
                }
            }
        }
        $result.foregroundChanged = [AgyBridgeWindow]::GetForegroundWindow() -ne $foreground
    }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}

if ($Probe) {
    $result.probe = if ($exitCode -eq 0 -and $result.quota.status -eq 'ready') { 'ready' }
        elseif ($exitCode -eq 1) { 'error' }
        else { 'wait' }
    $exitCode = switch ($result.probe) { 'ready' { 0 }; 'wait' { 2 }; default { 1 } }
    if ($result.probe -eq 'wait' -and $result.quota.status -eq 'low' -and $result.status -eq 'switched') {
        $result.message = '已切换账号，但 Gemini 剩余额度未达到派单阈值。'
    } elseif ($result.probe -eq 'wait' -and $result.quota.status -eq 'unknown' -and $result.status -eq 'switched') {
        $result.message = '已切换账号，暂时无法确认 Gemini 剩余额度。'
    }
}

$result | ConvertTo-Json -Depth 8 -Compress
exit $exitCode
