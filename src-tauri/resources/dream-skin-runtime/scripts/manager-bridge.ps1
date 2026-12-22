[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('ensure-session', 'apply-image', 'set-opacity', 'restore', 'status')]
  [string]$Action,
  [string]$ImagePath,
  [ValidateRange(0.1, 1.0)]
  [double]$Opacity = 0.8,
  [ValidateRange(1024, 65535)]
  [int]$Port = 9335
)

$ErrorActionPreference = 'Stop'
# 原生子进程和 Rust 按 UTF-8 交换输出，避免中文异常被系统代码页解码成乱码。
$utf8 = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
[Console]::InputEncoding = $utf8
$OutputEncoding = $utf8
$SkillRoot = Split-Path -Parent $PSScriptRoot
$StateRoot = Join-Path $env:LOCALAPPDATA 'CodexDreamSkin'
$StatePath = Join-Path $StateRoot 'state.json'
$Injector = Join-Path $PSScriptRoot 'injector.mjs'
$PowerShell = (Get-Command powershell.exe -ErrorAction Stop).Source

. (Join-Path $PSScriptRoot 'common-windows.ps1')
. (Join-Path $PSScriptRoot 'theme-windows.ps1')
. (Join-Path $PSScriptRoot 'localization-windows.ps1')

function Get-ManagerSession {
  $state = Read-DreamSkinState -Path $StatePath
  if ($null -eq $state -or -not $state.port -or -not $state.browserId) { return $null }
  $codex = Get-DreamSkinCodexInstall
  $statePort = [int]$state.port
  $identity = Get-DreamSkinVerifiedCdpIdentity -Port $statePort -Codex $codex
  if ($null -eq $identity) {
    # Store 更新后，正在运行的旧版官方进程仍可能持有可用的 CDP 会话。
    $registered = Get-DreamSkinVerifiedCdpIdentityForAnyRegistered -Port $statePort
    if ($null -ne $registered) {
      $codex = $registered.Codex
      $identity = $registered.Identity
    }
  }
  if ($null -eq $identity) { return $null }
  return [pscustomobject]@{
    Codex = $codex
    Identity = $identity
    Port = $statePort
    State = $state
  }
}

function Start-ManagerSession {
  # 独立启动并只等待启动脚本，避免常驻监听进程继承输出管道，导致界面一直等待。
  $startScript = Join-Path $PSScriptRoot 'start-dream-skin.ps1'
  $token = [guid]::NewGuid().ToString('N')
  $errorPath = Join-Path $StateRoot ".manager-$token.err"
  $lockTimeoutMs = 120000
  $arguments = ConvertTo-DreamSkinArgumentLine -Arguments @(
    '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned',
    '-File', $startScript, '-Port', "$Port", '-OperationLockTimeoutMilliseconds', "$lockTimeoutMs",
    '-ManagerErrorToken', $token
  )
  $startup = Start-Process -FilePath $PowerShell -ArgumentList $arguments -WindowStyle Hidden -PassThru
  try {
    # 与社区主题启动流程一致，为显示校验及失败回滚额外预留五分钟。
    if (-not $startup.WaitForExit($lockTimeoutMs + 300000)) { throw 'Dream Skin startup timed out.' }
    if ($startup.ExitCode -ne 0) {
      if (-not (Test-Path -LiteralPath $errorPath -PathType Leaf)) { throw 'Dream Skin startup failed.' }
      Assert-DreamSkinNoReparseComponents -Path $errorPath
      try { $details = Read-DreamSkinUtf8File -Path $errorPath }
      finally { Remove-Item -LiteralPath $errorPath -Force -ErrorAction SilentlyContinue }
      if ($details -like '*Codex is open without a verified Dream Skin CDP endpoint*') {
        throw 'ChatGPT is already open without a verified skin connection. To avoid restarting it, close ChatGPT yourself and open it once from Skin Studio. Later Apply actions will update the running window.'
      }
      throw $details
    }
  } finally {
    $startup.Dispose()
  }
  $session = Get-ManagerSession
  if ($null -eq $session) {
    throw 'ChatGPT started, but no verified local CDP session was found. Check whether the Windows Store version permits CDP.'
  }
  return $session
}

function Test-ManagerWatcher {
  param([Parameter(Mandatory = $true)][object]$Session)
  $state = $Session.State
  if (-not $state.injectorPid -or $state.browserId -cne $Session.Identity.BrowserId) { return $false }
  $started = Get-DreamSkinProcessStartedAt -ProcessId $state.injectorPid
  return ($started -and $started -eq (ConvertTo-DreamSkinUtcTimestamp -Value $state.injectorStartedAt))
}

function Ensure-ManagerSession {
  $session = Get-ManagerSession
  if ($null -eq $session -or
      (-not (Test-DreamSkinPaused -StateRoot $StateRoot) -and -not (Test-ManagerWatcher -Session $session))) {
    $session = Start-ManagerSession
  }
  return $session
}

function Invoke-ManagerInjection {
  param([Parameter(Mandatory = $true)][object]$Session)
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  $node = Get-DreamSkinNodeRuntime
  # 监听进程会同步主题变更，管理器只等待目标版本生效，避免并发传输两次视频。
  $mode = if (Test-ManagerWatcher -Session $Session) { '--verify' } else { '--once' }
  $result = Invoke-DreamSkinNative -FilePath $node.Path -ArgumentList @(
    $Injector, $mode, '--port', "$($Session.Port)", '--browser-id', $Session.Identity.BrowserId,
    '--theme-dir', $paths.Active, '--timeout-ms', '30000'
  )
  if ($result.ExitCode -ne 0) {
    $details = (($result.Output | Select-Object -Last 8) -join "`n").Trim()
    if (-not $details) { $details = 'Theme injection failed.' }
    throw $details
  }
}

function Ensure-ManagerAutoReapply {
  param([Parameter(Mandatory = $true)][object]$Session)
  # 换肤主窗口退出后，独立守护进程仍可在 ChatGPT 下一次启动时恢复已保存的主题。
  if (Test-DreamSkinPaused -StateRoot $StateRoot) { return }
  $autoReapplyScript = Join-Path $PSScriptRoot 'auto-reapply-dream-skin.ps1'
  if (-not (Test-Path -LiteralPath $autoReapplyScript -PathType Leaf)) {
    throw 'Dream Skin automatic reapply helper is missing from the runtime.'
  }
  $arguments = ConvertTo-DreamSkinArgumentLine -Arguments @(
    '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned',
    '-File', $autoReapplyScript, '-Port', "$($Session.Port)"
  )
  Start-Process -FilePath $PowerShell -ArgumentList $arguments -WindowStyle Hidden | Out-Null
}

function Invoke-ManagerRestore {
  # 保持官方应用运行，通过原有 CDP 连接移除皮肤并恢复外观配置。
  $restoreScript = Join-Path $PSScriptRoot 'restore-dream-skin.ps1'
  $result = Invoke-DreamSkinNative -FilePath $PowerShell -ArgumentList @(
    '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned',
    '-File', $restoreScript, '-RestoreBaseTheme', '-KeepRunning'
  )
  if ($result.ExitCode -ne 0) {
    $details = (($result.Output | Select-Object -Last 8) -join "`n").Trim()
    if (-not $details) { $details = 'Restoring the official appearance failed.' }
    throw $details
  }
}

  function Set-ManagerOpacity {
    param([Parameter(Mandatory = $true)][object]$Session)
    if (Test-DreamSkinPaused -StateRoot $StateRoot) {
      return [pscustomobject]@{ active = $false; opacity = $Opacity; port = $Session.Port }
    }
    $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  $themePath = Join-Path $paths.Active 'theme.json'
  if (-not (Test-Path -LiteralPath $themePath -PathType Leaf)) {
    return [pscustomobject]@{ active = $false; opacity = $Opacity; port = $Session.Port }
  }
  $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active -SkipImageMetadata
  $theme = $active.Theme | ConvertTo-Json -Depth 16 | ConvertFrom-Json
  $theme | Add-Member -NotePropertyName imageOpacity -NotePropertyValue ([math]::Round($Opacity, 3)) -Force
  Write-DreamSkinTheme -ThemeDirectory $paths.Active -Theme $theme
  Set-DreamSkinPaused -Paused $false -StateRoot $StateRoot | Out-Null
  Invoke-ManagerInjection -Session $Session
  return [pscustomobject]@{ active = $true; opacity = [math]::Round($Opacity, 3); port = $Session.Port }
}

try {
  switch ($Action) {
    'ensure-session' {
      $session = Ensure-ManagerSession
      Ensure-ManagerAutoReapply -Session $session
      [pscustomobject]@{ active = -not (Test-DreamSkinPaused -StateRoot $StateRoot); port = $session.Port } |
        ConvertTo-Json -Compress
    }
    'apply-image' {
      if ([string]::IsNullOrWhiteSpace($ImagePath)) { throw 'No theme image path was provided.' }
      Assert-DreamSkinImageFile -Path $ImagePath
      $session = Ensure-ManagerSession
      Set-DreamSkinPaused -Paused $false -StateRoot $StateRoot | Out-Null
      $themePaths = Get-DreamSkinThemePaths -StateRoot $StateRoot
      if (Test-Path -LiteralPath (Join-Path $themePaths.Active 'theme.json') -PathType Leaf) {
        # 预设只在首次建库时初始化；每次应用仍先恢复未完成的主题替换事务。
        Invoke-DreamSkinThemeReplacementRecovery -Paths $themePaths
      } else {
        $null = Initialize-DreamSkinThemeStore -SkillRoot $SkillRoot -StateRoot $StateRoot
      }
      $theme = [pscustomobject]@{
        schemaVersion = 1
        id = 'custom'
        name = 'Custom Image Theme'
        appearance = 'auto'
        imageOpacity = [math]::Round($Opacity, 3)
        art = [pscustomobject]@{ focusX = $null; focusY = $null; safeArea = 'auto'; taskMode = 'auto' }
      }
      $null = Set-DreamSkinActiveTheme -ImagePath $ImagePath -Theme $theme -StateRoot $StateRoot
      Invoke-ManagerInjection -Session $session
      Ensure-ManagerAutoReapply -Session $session
      [pscustomobject]@{ active = $true; imagePath = [System.IO.Path]::GetFullPath($ImagePath); opacity = [math]::Round($Opacity, 3); port = $session.Port } |
        ConvertTo-Json -Compress
    }
    'set-opacity' {
      $session = Get-ManagerSession
      if ($null -eq $session) {
        [pscustomobject]@{ active = $false; opacity = [math]::Round($Opacity, 3); port = $null } |
          ConvertTo-Json -Compress
        break
      }
      $opacityResult = Set-ManagerOpacity -Session $session
      if ($opacityResult.active) { Ensure-ManagerAutoReapply -Session $session }
      $opacityResult | ConvertTo-Json -Compress
    }
    'restore' {
      Invoke-ManagerRestore
      [pscustomobject]@{ active = $false } | ConvertTo-Json -Compress
    }
    'status' {
      $session = Get-ManagerSession
      $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
      $active = $null
      try { $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active -SkipImageMetadata } catch {}
      $opacity = 0.8
      if ($active -and $active.Theme.PSObject.Properties['imageOpacity']) {
        $opacity = [math]::Max(0.1, [math]::Min(1.0, [double]$active.Theme.imageOpacity))
      }
      [pscustomobject]@{
        active = ($null -ne $session -and -not (Test-DreamSkinPaused -StateRoot $StateRoot))
        imagePath = if ($active) { "$($active.ImagePath)" } else { $null }
        opacity = [math]::Round($opacity, 3)
        port = if ($session) { $session.Port } else { $null }
      } | ConvertTo-Json -Compress
    }
  }
} catch {
  # 直接输出原始异常，避免 Write-Error 包装信息挤掉真正的失败原因。
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
}
