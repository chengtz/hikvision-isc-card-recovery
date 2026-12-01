#requires -Version 5.1
[CmdletBinding()]
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'

$folder = Join-Path $env:LOCALAPPDATA 'Hikvision-iSC-Recovery'
$filename = 'Recover-IscCardReader.ps1'
$source = Join-Path $PSScriptRoot $filename
$target = Join-Path $folder $filename
$linkPath = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) '海康发卡器恢复.lnk'
$engine = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$sid = $identity.User.Value
$baseName = 'Hikvision iSC - FrameWebControl recovery'
$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$root = $scheduler.GetFolder('\')
$shell = New-Object -ComObject WScript.Shell

function Find-Task([string]$Name) {
    try { $root.GetTask($Name) } catch {
        if ($_.Exception.GetBaseException().HResult -ne -2147024894) { throw }
    }
}

function Test-TaskOwner($Task) {
    if (-not $Task) { return $false }
    $definition = $Task.Definition
    $user = $definition.Principal.UserId
    if ($user -ne $sid) {
        try { $user = ([Security.Principal.NTAccount]$user).Translate([Security.Principal.SecurityIdentifier]).Value }
        catch { return $false }
    }
    if ($user -ne $sid -or $definition.Principal.LogonType -ne 3 -or $definition.Principal.RunLevel -ne 0 -or $definition.Actions.Count -ne 1) { return $false }
    $action = $definition.Actions.Item(1)
    return $action.Path -eq $engine -and $action.Arguments.EndsWith('-File "' + $target + '"', [StringComparison]::OrdinalIgnoreCase)
}

# Adopt the previously deployed task only when it belongs to this account and calls this script.
$name = "$baseName - $sid"
$legacy = Find-Task $baseName
if (Test-TaskOwner $legacy) { $name = $baseName }
$previous = Find-Task $name
if ($previous -and -not (Test-TaskOwner $previous)) { throw '同名任务属于其他程序或账户，安装已停止。' }
$linkExists = Test-Path -LiteralPath $linkPath
if ($linkExists) {
    $link = $shell.CreateShortcut($linkPath)
    if ($link.TargetPath -ne $engine -or -not $link.Arguments.EndsWith('-File "' + $target + '" -Manual', [StringComparison]::OrdinalIgnoreCase)) {
        throw '桌面已有其他同名快捷方式，请先重命名。'
    }
}

if ($Uninstall) {
    if ($previous) { $root.DeleteTask($name, 0) }
    if ($linkExists) { Remove-Item -LiteralPath $linkPath }
    if ([IO.File]::Exists($target)) {
        if (!(Test-Path -LiteralPath $source -PathType Leaf) -or $source -eq $target -or (Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $source).Hash) {
            Write-Output "已保留脚本以供核对：$target"
        } else {
            Remove-Item -LiteralPath $target
        }
    }
    Write-Output '已取消自动检查并移除恢复快捷方式。已有诊断日志保留在当前用户目录。'
    return
}

$programs = [Environment]::GetFolderPath('ProgramFilesX86')
if (-not $programs -or -not [Environment]::Is64BitOperatingSystem) { throw '此发布包面向 64 位 Windows。' }
$frame = Join-Path $programs 'FrameWebControl\CMFWebControl.exe'
$worker = Join-Path $programs 'WebBrowser-Plugin\ServiceManager\CardService.exe'
foreach ($file in $frame, $worker, $source) {
    if (-not [IO.File]::Exists($file)) { throw "未找到所需文件：$file" }
}
$argsText = '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $target + '"'
$task = $scheduler.NewTask(0)
$task.RegistrationInfo.Description = '启动海康网页控件，每两分钟检查端口和读卡会话，在持续空闲时恢复。'
$task.Principal.UserId = $sid
$task.Principal.LogonType = 3
$task.Principal.RunLevel = 0
$task.Settings.MultipleInstances = 2
$task.Settings.DisallowStartIfOnBatteries = $false
$task.Settings.StopIfGoingOnBatteries = $false
$task.Settings.StartWhenAvailable = $true
$task.Settings.ExecutionTimeLimit = 'PT0S'
$login = $task.Triggers.Create(9)
$login.UserId = $sid
$timer = $task.Triggers.Create(1)
$timer.StartBoundary = [DateTime]::Now.AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ss')
$timer.Repetition.Interval = 'PT2M'
$action = $task.Actions.Create(0)
$action.Path = $engine
$action.WorkingDirectory = $folder
$action.Arguments = $argsText

$existingScript = [IO.File]::Exists($target)
if ($existingScript -and (Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $target).Hash) {
    throw "目标目录已有内容不同的恢复脚本，请先备份并移开该文件：$target"
}
$previousXml = if ($previous) { $previous.Xml }
$installedTask = $false
$copied = $false
try {
    [void][IO.Directory]::CreateDirectory($folder)
    if (-not $existingScript) { [IO.File]::Copy($source, $target, $false); $copied = $true }
    $flags = if ($previous) { 4 } else { 2 }
    [void]$root.RegisterTaskDefinition($name, $task, $flags, $sid, $null, 3, $null)
    $installedTask = $true
    $link = $shell.CreateShortcut($linkPath)
    $link.TargetPath = $engine
    $link.Arguments = $argsText + ' -Manual'
    $link.WorkingDirectory = $folder
    $link.IconLocation = $frame + ',0'
    $link.WindowStyle = 7
    $link.Description = '重新连接当前用户的海康网页发卡控件。'
    $link.Save()
} catch {
    if ($installedTask) {
        if ($previous) { [void]$root.RegisterTask($name, $previousXml, 4, $sid, $null, 3, $null) }
        else { $root.DeleteTask($name, 0) }
    }
    if (-not $linkExists -and [IO.File]::Exists($linkPath)) { [IO.File]::Delete($linkPath) }
    if ($copied) { [IO.File]::Delete($target) }
    throw
}
Write-Output '安装完成。自动检查将在一分钟后首次运行，也可双击桌面的「海康发卡器恢复」。'
