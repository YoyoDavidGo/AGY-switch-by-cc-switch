$agyFiveHourThreshold = 15
$agyWeeklyThreshold = 5

function New-AgyQuota {
    [ordered]@{
        status = 'unknown'; group = 'gemini'; checkedAt = [DateTimeOffset]::UtcNow.ToString('o')
        fiveHourRemainingPct = $null; fiveHourResetAt = $null
        weeklyRemainingPct = $null; weeklyResetAt = $null
    }
}

function Get-AgyQuota {
    $quota = New-AgyQuota
    $agyPath = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini\bin\agy.exe'
    if (-not (Test-Path -LiteralPath $agyPath -PathType Leaf)) { return $quota }

    $info = [System.Diagnostics.ProcessStartInfo]::new($agyPath)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    foreach ($argument in '--print', '/usage', '--output-format', 'json') { $info.ArgumentList.Add($argument) }
    foreach ($variable in 'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_GEMINI_BASE_URL') {
        [void]$info.Environment.Remove($variable)
    }

    $process = $null
    try {
        $process = [System.Diagnostics.Process]::Start($info)
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) {
            $process.Kill($true)
            [void]$process.WaitForExit(3000)
            return $quota
        }
        if ($process.ExitCode -ne 0) { return $quota }
        $payload = $stdout.GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable
        if ($payload.status -ne 'SUCCESS' -or $payload.command.name -ne 'usage') { return $quota }
        $buckets = @($payload.command.data.groups | ForEach-Object { $_.buckets })
        foreach ($window in @(@('gemini-5h', 'fiveHour'), @('gemini-weekly', 'weekly'))) {
            $matching = @($buckets | Where-Object id -EQ $window[0])
            if ($matching.Count -ne 1) { continue }
            $fraction = $matching[0].remaining_fraction
            if ($fraction -isnot [ValueType] -or $fraction -is [bool] -or
                -not [double]::IsFinite($fraction) -or $fraction -lt 0 -or $fraction -gt 1) { continue }
            $quota[$window[1] + 'RemainingPct'] = [double]$fraction * 100
            $rawReset = $matching[0].reset_time
            $reset = [DateTimeOffset]::MinValue
            if ($rawReset -is [DateTime] -or $rawReset -is [DateTimeOffset]) {
                $reset = [DateTimeOffset]$rawReset
            } else {
                [void][DateTimeOffset]::TryParse([string]$rawReset, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$reset)
            }
            if ($reset -ne [DateTimeOffset]::MinValue) {
                $quota[$window[1] + 'ResetAt'] = $reset.ToUniversalTime().ToString('o')
            }
        }
        $quota.status = Get-AgyQuotaStatus $quota
    } catch {
        return $quota
    } finally {
        if ($process) { $process.Dispose() }
    }
    $quota
}

function Get-AgyQuotaStatus($Quota) {
    if (($null -ne $Quota.fiveHourRemainingPct -and $Quota.fiveHourRemainingPct -lt $agyFiveHourThreshold) -or
        ($null -ne $Quota.weeklyRemainingPct -and $Quota.weeklyRemainingPct -lt $agyWeeklyThreshold)) { return 'low' }
    if ($null -eq $Quota.fiveHourRemainingPct -or $null -eq $Quota.weeklyRemainingPct) { return 'unknown' }
    'ready'
}

function Read-AgyPool([string]$Path, [string]$EmailPattern) {
    $accounts = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -NoEnumerate
    if ($accounts -isnot [array] -or $accounts.Count -eq 0) { throw '账号池配置必须是非空的邮箱 JSON 数组。' }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($account in $accounts) {
        if ($account -isnot [string] -or $account.Trim() -notmatch $EmailPattern) { throw '账号池含无效邮箱。' }
        if (-not $seen.Add($account.Trim())) { throw '账号池含重复邮箱。' }
    }
    $accounts | ForEach-Object { $_.Trim().ToLowerInvariant() }
}

function Read-AgyPoolState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        return @{ schema = 1; generation = 0; account = $null; pendingTarget = $null; nextAttemptAt = $null; records = @{} }
    }
    $state = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($state.schema -ne 1 -or $state.records -isnot [System.Collections.IDictionary] -or
        $state.generation -isnot [ValueType] -or $state.generation -lt 0) { throw '账号池状态格式无效，已停止切号。' }
    $state
}

function Save-AgyPoolState([string]$Path, $State) {
    # 同目录写入再替换，让其他调用看到完整记录。
    $temporaryPath = "$Path.$PID.tmp"
    try {
        [System.IO.File]::WriteAllText($temporaryPath, ($State | ConvertTo-Json -Depth 8 -Compress))
        [System.IO.File]::Move($temporaryPath, $Path, $true)
    } finally {
        if ([System.IO.File]::Exists($temporaryPath)) { [System.IO.File]::Delete($temporaryPath) }
    }
}

function Test-AgyQuotaFresh($Quota, [DateTimeOffset]$Now) {
    $Quota -and $Quota.status -ne 'unknown' -and $Quota.fiveHourResetAt -and $Quota.weeklyResetAt -and
        ([DateTimeOffset]$Quota.fiveHourResetAt -gt $Now) -and ([DateTimeOffset]$Quota.weeklyResetAt -gt $Now)
}

function Get-AgyQuotaRetryAt($Quota, [DateTimeOffset]$Now) {
    if (-not $Quota) { return }

    $retryAt = $null
    if ($null -ne $Quota.fiveHourRemainingPct -and $Quota.fiveHourRemainingPct -lt $agyFiveHourThreshold -and
        $Quota.fiveHourResetAt -and [DateTimeOffset]$Quota.fiveHourResetAt -gt $Now) {
        $retryAt = [DateTimeOffset]$Quota.fiveHourResetAt
    }
    if ($null -ne $Quota.weeklyRemainingPct -and $Quota.weeklyRemainingPct -lt $agyWeeklyThreshold -and
        $Quota.weeklyResetAt -and [DateTimeOffset]$Quota.weeklyResetAt -gt $Now -and
        (-not $retryAt -or [DateTimeOffset]$Quota.weeklyResetAt -gt $retryAt)) {
        $retryAt = [DateTimeOffset]$Quota.weeklyResetAt
    }
    $retryAt
}

function Test-AgyQuotaReusable($Quota, [DateTimeOffset]$Now, [DateTimeOffset]$FailureAt) {
    if (-not $Quota) { return $false }
    # 仍有一个额度窗口明确不足时，提前查也不会改变派单决定。
    if ($Quota.status -eq 'low' -and (Get-AgyQuotaRetryAt $Quota $Now)) { return $true }
    if ([DateTimeOffset]$Quota.checkedAt -lt $FailureAt -or
        [DateTimeOffset]$Quota.checkedAt -le $Now.AddMinutes(-15)) { return $false }
    $Quota.status -eq 'unknown' -or (Test-AgyQuotaFresh $Quota $Now)
}

function Select-AgyPoolCandidate($Accounts, $Records, [string]$Current, [DateTimeOffset]$Now, $SkipUntil = @{}) {
    $candidates = @($Accounts | Where-Object {
        $_ -ne $Current -and (-not $SkipUntil[$_] -or [DateTimeOffset]$SkipUntil[$_] -le $Now)
    })
    foreach ($account in $candidates) {
        if (-not $Records[$account]) { return $account }
    }

    $selected = $null
    $earliest = [DateTimeOffset]::MaxValue
    foreach ($account in $candidates) {
        $quota = $Records[$account]
        if ($quota.status -eq 'ready' -and (Test-AgyQuotaFresh $quota $Now)) {
            $reset = [DateTimeOffset]$quota.fiveHourResetAt
            if ($reset -lt $earliest) { $selected = $account; $earliest = $reset }
        }
    }
    if ($selected) { return $selected }

    $oldest = [DateTimeOffset]::MaxValue
    foreach ($account in $candidates) {
        $quota = $Records[$account]
        if (-not (Test-AgyQuotaFresh $quota $Now) -and -not (Get-AgyQuotaRetryAt $quota $Now) -and
            [DateTimeOffset]$quota.checkedAt -lt $oldest) {
            $selected = $account
            $oldest = [DateTimeOffset]$quota.checkedAt
        }
    }
    $selected
}
