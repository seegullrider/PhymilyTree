$ErrorActionPreference = 'Stop'
$automation = $PSScriptRoot
$graph = Split-Path -Parent $automation
$statePath = Join-Path $automation 'Claude Code运行状态.json'
$lock = [Threading.Mutex]::new($false, 'Local\PhymilyTreeClaudeReview')
$acquired = $false

try {
    try { $acquired = $lock.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) { throw '另一轮检查正在启动 Claude。' }

    $state = Get-Content -LiteralPath $statePath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable -DateKind String
    $now = [DateTimeOffset]::UtcNow
    if ($state.ResumeAfter -and $now -lt [DateTimeOffset]::Parse($state.ResumeAfter)) {
        [pscustomobject]@{ status = 'cooldown'; resumeAfter = $state.ResumeAfter } | ConvertTo-Json -Compress
        return
    }

    $workers = @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'")
    $tracked = $workers | Where-Object {
        $_.ProcessId -eq $state.ProcessId -and $_.CommandLine -like "*$($state.SessionId)*"
    }
    if ($tracked) {
        [pscustomobject]@{ status = 'running'; pid = $tracked.ProcessId; session = $state.SessionId } | ConvertTo-Json -Compress
        return
    }
    if ($workers | Where-Object { $_.CommandLine -match 'phymilytree-claude-' }) {
        throw '发现另一 PI 核查进程，须先核对其会话。'
    }

    $exe = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "找不到 Claude Code：$exe" }
    $logPath = Join-Path $automation 'AcademicTree-2026-04-Claude核查.jsonl'
    $events = @(Get-Content -LiteralPath $logPath -Encoding utf8 | Where-Object { $_.Trim() })
    $reviewed = [Collections.Generic.HashSet[string]]::new()
    $reviewedAgain = [Collections.Generic.HashSet[string]]::new()
    for ($i = 5036; $i -lt $events.Count; $i++) {
        $event = $events[$i] | ConvertFrom-Json
        $key = "$($event.record_id)|$($event.connection_id)"
        [void]$reviewed.Add($key)
        if ($event.batch -eq 'P003') { [void]$reviewedAgain.Add($key) }
    }
    $queue = @(Import-Csv -LiteralPath (Join-Path $automation 'AcademicTree-2026-04-Claude待补证.tsv') -Delimiter "`t" -Encoding utf8)
    $remaining = @($queue | Where-Object { -not $reviewed.Contains("$($_.record_id)|$($_.connection_id)") })
    $batch = 'P002'
    if ($remaining.Count -eq 0) {
        $batch = 'P003'
        $remaining = @($queue | Where-Object { -not $reviewedAgain.Contains("$($_.record_id)|$($_.connection_id)") })
    }
    $general = @()
    if ($remaining.Count -eq 0) {
        $node = (Get-Command node -ErrorAction Stop).Source
        $selection = & $node --no-warnings (Join-Path $automation '全库Claude补证选取.cjs')
        if ($LASTEXITCODE -ne 0) { throw '无法从 SQLite 读取全库待补证条目。' }
        $general = @($selection | ConvertFrom-Json)
        if ($general.Count -eq 0) {
            [pscustomobject]@{ status = 'no-eligible-review-items'; seq = $events.Count; unresolved = $queue.Count } | ConvertTo-Json -Compress
            return
        }
        $batch = '全库'
    }
    $nextRows = ($remaining | Select-Object -First 32 | ForEach-Object {
        "$($_.row) | $($_.record_id) | $($_.connection_id) | $($_.mentor)"
    }) -join "`n"
    $session = [guid]::NewGuid().ToString()
    $stem = Join-Path ([IO.Path]::GetTempPath()) "phymilytree-claude-$session"
    $promptPath = "$stem.prompt"
    $mcpPath = "$stem.mcp.json"
    if ($general.Count) {
        $rowsJson = ConvertTo-Json -InputObject $general -Depth 10 -Compress
        $receipt = "自动化/Claude全库回执-$session.json"
        $prompt = @"
在 C:/note/PhD/PI关系图 核查从 SQLite 待补证记录选取的下列条目，一次核查一个人物的一个阶段：
$rowsJson

查看指定人物页和既有来源。按身份、机构、时期和研究方向核对原件，优先看论文、学校档案、本人履历、正式组名单。只用明确表述确认正式导师；分清阶段研究师长、课题组负责人、候选与排除。沿用已有站点退避。优先使用 queued_sources，避免重复访问人物页已记为已读、退避、不可访问或排除的地址。访问失败记录原因，429 后本会话不再访问该站点。论文合著、搜索摘要和组员名单不可单独确认为正式导师。

只写 $receipt，不改人物页、索引、SQLite、现有回执或候选队列。每完成一人即保存完整 JSON 对象，包括 items 数组。每项包含 record_id、name、stage、status（已确认、证据不足、暂不可访问或已排除）、kind（advisor、stage_mentor、group_leader、candidate 或 excluded）、mentor（有证据时）、sources（网址数组）、evidence（实际读到的原文或失败信息及身份核验结果）、next（下一可行档案或最终受阻原因），以及可选的 retry_at（有明确重查时间时填 UTC）。来源只有摘要时明写，正文未读不得编造引文。保留未完成条目，Codex 会独立复核可写回的关系。处理完本批即可退出。禁止推送 GitHub 或修改 .obsidian。
"@
    } else {
        $prompt = @"
在 C:/note/PhD/PI关系图 从第 $($events.Count) 条日志继续待补证核查。本轮批次为 $batch，所有新回执的 batch 字段都用这个批次。读 自动化/Claude Code核对交接.md、Claude Code运行状态.json 和现有 TSV、JSONL。已有 5,025 个初审键全部覆盖。以下是本批尚无回执的首批键，未处理总数 $($remaining.Count)。每 5 至 8 项落盘后继续，跳过已有本批回执的键。如果批次为 P003，先读取上次的来源、失败和下一步，仅沿尚未实读的独立原件追查，例如学位馆藏、本人履历、同一机构的任用档。已足额重试或仍在退避的网址不得再次访问。若无可行新原件，记录具体查找途径、访问缺口或真实需要的后续条件。
$nextRows

核对本人、阶段、院系、研究方向及公开学术原件。使用学位论文、学校档、CV 和课题组原档。区分正式导师、阶段研究师长、课题组负责人、候选与排除。论文合著、摘要和组员名单仅作正式导师的追查线索。保存确切网址、简短原文、失败原因和下次路径。尊重现有页面退避和 HTTP 429。追加 JSONL 事件，保持 seq 连续和 supersedes；旧事件及已全量初审的键不重复写。如无新证据保留候选。现有拟写回批次由 Codex 审校，勿编辑它们，新的提案沿用待应用结构。只写本项目的候选日志、待补证清单、复核进度和新拟写回提案。人物页、导师反链、校表、索引和 SQLite 由 Codex 写回。禁止发布和推送 GitHub、修改 .obsidian 或发送消息。遇到 Claude 五小时限额按现成断点退出。若该轮待补证已覆盖，汇总仍开放的候选及下一原档路径。
"@
    }
    Set-Content -LiteralPath $promptPath -Value $prompt -Encoding utf8NoBOM
    Set-Content -LiteralPath $mcpPath -Value '{"mcpServers":{}}' -Encoding utf8NoBOM
    $tools = 'Read,Glob,Grep,WebFetch,WebSearch,Edit,Write'
    $arguments = @(
        '--print', '--verbose', '--output-format', 'stream-json', '--model', 'sonnet',
        '--session-id', $session, '--permission-mode', 'acceptEdits',
        '--tools', $tools, '--allowedTools', $tools, '--strict-mcp-config', '--mcp-config', ('"' + $mcpPath + '"')
    )
    $worker = Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $graph -WindowStyle Hidden -PassThru `
        -RedirectStandardInput $promptPath -RedirectStandardOutput "$stem.out" -RedirectStandardError "$stem.err"

    $state.PreviousSession = $state.SessionId
    $state.SessionId = $session
    $state.ProcessId = $worker.Id
    $state.StartedAt = $worker.StartTime.ToUniversalTime().ToString('o')
    $state.Stdout = "$stem.out"
    $state.Stderr = "$stem.err"
    $state.Model = 'sonnet'
    $state.ResumeReason = "从尚无 $batch 回执的键续查"
    $state.ResumeBatch = $batch
    $state.ResumeSeq = $events.Count
    if ($general.Count) { $state.GeneralReviewReceipt = $receipt }
    else { $state.Remove('GeneralReviewReceipt') }
    $state.Remove('ConfirmedAt')
    $tempState = "$statePath.launch-$session.tmp"
    try {
        $state | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $tempState -Encoding utf8NoBOM
        [IO.File]::Move($tempState, $statePath, $true)
    }
    finally { if (Test-Path -LiteralPath $tempState) { Remove-Item -LiteralPath $tempState } }
    [pscustomobject]@{ status = 'started'; pid = $worker.Id; session = $session; seq = $events.Count; batch = $batch; remaining = $remaining.Count; generalCount = $general.Count; stdout = $state.Stdout } | ConvertTo-Json -Compress
}
finally {
    if ($acquired) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
