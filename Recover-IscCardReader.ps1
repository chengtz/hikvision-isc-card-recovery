param([switch]$Manual)
$ErrorActionPreference = 'Stop'
$sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
$programs = [Environment]::GetFolderPath('ProgramFilesX86')
$framePath = Join-Path $programs 'FrameWebControl\CMFWebControl.exe'
$cardPath = Join-Path $programs 'WebBrowser-Plugin\ServiceManager\CardService.exe'
$idleMarker = Join-Path $PSScriptRoot "idle-$sessionId.txt"
$logPath = Join-Path $PSScriptRoot "recovery-$sessionId.log"

function Write-RecoveryEvent([string]$Message) {
    if ([IO.File]::Exists($logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 65536) {
        [IO.File]::WriteAllLines($logPath, [string[]](Get-Content -LiteralPath $logPath -Tail 80 -Encoding UTF8))
    }
    [IO.File]::AppendAllText($logPath, "$(Get-Date -Format s) $Message" + [Environment]::NewLine)
}

function Get-Frames {
    Get-CimInstance Win32_Process -Filter "Name='CMFWebControl.exe' AND SessionId=$sessionId"
}

function Get-FrameState($Frame) {
    $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($Frame.ProcessId)")
    $sockets = @(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetTCPConnection -Filter "OwningProcess=$($Frame.ProcessId)")
    $workers = @($children | Where-Object { $_.ExecutablePath -eq $cardPath -and $_.SessionId -eq $sessionId } | Sort-Object ProcessId)
    $signature = @($Frame) + $workers | ForEach-Object { "$($_.ProcessId)/$($_.CreationDate.ToUniversalTime().Ticks)" }
    $listen = @($sockets | Where-Object { $_.State -eq 2 -and $_.LocalPort -ge 19960 -and $_.LocalPort -le 19969 -and $_.LocalAddress -in '127.0.0.1','::1' }).Count -gt 0
    [pscustomobject]@{
        Listening = $listen
        Connected = @($sockets | Where-Object { $_.RemotePort -ne 0 }).Count -gt 0
        OtherChildren = $children.Count -ne $workers.Count
        Workers = $workers
        Signature = ($signature -join ',') + "/listen=$listen"
    }
}

function Stop-VerifiedProcess($Record, [string]$ExpectedPath) {
    $p = Get-Process -Id $Record.ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return }
    try {
        if ($p.HasExited) { return }
        if ($p.SessionId -ne $sessionId -or $p.Path -ne $ExpectedPath -or [Math]::Abs(($p.StartTime - $Record.CreationDate).TotalMilliseconds) -ge 25) {
            throw '进程身份已变化，本次恢复已停止。'
        }
        $p.Kill()
        if (-not $p.WaitForExit(4000)) { throw '控件进程没有正常退出。' }
    } finally { $p.Dispose() }
}

function Start-Frame {
    if (-not [IO.File]::Exists($framePath)) { throw '未找到已安装的海康网页控件。' }
    if (-not @(Get-Frames).Count) {
        Start-Process -FilePath $framePath -WorkingDirectory (Split-Path -Parent $framePath) -WindowStyle Hidden
    }
    for ($i = 0; $i -lt 8; $i++) {
        $frames = @(Get-Frames)
        if ($frames.Count -eq 1 -and $frames[0].ExecutablePath -eq $framePath -and (Get-FrameState $frames[0]).Listening) { return }
        Start-Sleep -Milliseconds 350
    }
    throw '控件尚未在本机端口开始监听。'
}

function Invoke-Recovery {
    $frames = @(Get-Frames)
    if ($frames.Count -eq 0) {
        [IO.File]::Delete($idleMarker)
        Start-Frame
        Write-RecoveryEvent 'Started missing web control.'
        return
    }
    if ($frames.Count -ne 1 -or $frames[0].ExecutablePath -ne $framePath) {
        [IO.File]::Delete($idleMarker)
        if ($Manual) { throw '无法确认控件进程的路径或数量。' }
        return
    }
    $frame = $frames[0]
    $state = Get-FrameState $frame
    if ($state.OtherChildren) {
        [IO.File]::Delete($idleMarker)
        if ($Manual) { throw '还有其他海康功能在使用控件，请先结束这些操作。' }
        return
    }
    if (-not $Manual) {
        if ($state.Connected -or ($state.Listening -and $state.Workers.Count -eq 0)) {
            [IO.File]::Delete($idleMarker)
            return
        }
        if (-not [IO.File]::Exists($idleMarker) -or [IO.File]::ReadAllText($idleMarker) -ne $state.Signature) {
            [IO.File]::WriteAllText($idleMarker, $state.Signature)
            return
        }
        if (([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($idleMarker)).TotalMinutes -lt 4) { return }
        $recheck = Get-FrameState $frame
        if ($recheck.Connected -or $recheck.OtherChildren -or $recheck.Signature -ne $state.Signature) {
            [IO.File]::Delete($idleMarker)
            return
        }
    }
    [IO.File]::Delete($idleMarker)
    $restart = $Manual -or -not $state.Listening
    if ($restart) { Stop-VerifiedProcess $frame $framePath }
    foreach ($worker in $state.Workers) { Stop-VerifiedProcess $worker $cardPath }
    if ($restart) { Start-Frame }
    Write-RecoveryEvent "Mode=$(if ($Manual) {'manual'} else {'idle'}) PreviousWorkers=$($state.Workers.Count) RestartedFrame=$restart"
}

if ($Manual) {
    Add-Type -AssemblyName System.Windows.Forms
    $question = '请先移开卡片，并结束本机正在进行的发卡或其他网页控件操作。现在重新连接海康控件吗？'
    if ([Windows.Forms.MessageBox]::Show($question, '海康发卡器恢复', 'YesNo', 'Question', 'Button2') -ne 'Yes') { exit 0 }
}
$mutex = [Threading.Mutex]::new($false, "Local\Hikvision-iSC-Recovery-$sessionId")
$locked = $false
$code = 0
try {
    try { $locked = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if ($locked) { Invoke-Recovery } elseif ($Manual) { throw '另一次恢复正在运行，请稍后再试。' }
} catch {
    $code = 1
    $failure = $_.Exception.Message
    Write-RecoveryEvent "Error: $failure"
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
if ($Manual) {
    if ($code -eq 0) {
        [void][Windows.Forms.MessageBox]::Show('控件已就绪。回到发卡页，重新打开卡号录入并刷卡。', '海康发卡器恢复')
    } else {
        [void][Windows.Forms.MessageBox]::Show($failure, '海康发卡器恢复')
    }
}
exit $code
