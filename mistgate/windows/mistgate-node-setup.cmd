@echo off
setlocal
chcp 65001 >nul
set "MG_SELF=%~f0"
set "MG_ARGS=%*"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$s = [System.IO.File]::ReadAllText($env:MG_SELF); $i = $s.LastIndexOf('#@@PS@@'); if ($i -lt 0) { Write-Host 'marker missing'; exit 9 }; Invoke-Expression $s.Substring($i + 7)"
set "RC=%ERRORLEVEL%"
if "%~1"=="" pause
endlocal & exit /b %RC%
#@@PS@@
<#
.SYNOPSIS
  Быстрая подготовка сервера Mistgate-ноды из Windows.

.DESCRIPTION
  Скрипт спрашивает IPv4, текущий пароль root и порт, берёт публичный ключ
  из .pub-файла, буфера обмена или вставленной строки, генерирует новые пароли
  и новый SSH-порт, загружает ubuntu/setup-ubuntu.sh на сервер, запускает его
  с профилем MISTGATE_ROLE=node и сохраняет готовый env-файл с доступом.

  После запуска root-сессия не закрывается: скрипт ждёт ключ панели, который
  Mistgate показывает только после проверки нового SSH. Ключ ставится в этой
  же root-сессии, без второго входа и без пароля sudo.

  Всё, что меняется на сервере, делает существующий ubuntu/setup-ubuntu.sh.
  Этот скрипт только собирает значения, передаёт их по SSH и проверяет вход.

.NOTES
  Один файл: mistgate-node-setup.cmd. PowerShell-часть лежит после служебного маркера.
  Нужен PuTTY plink.exe; если его нет, скрипт предложит скачать официальный.
  Флаги: -SelfTest (проверка самого скрипта), -AssumeYes (без подтверждения).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:SelfTest = $false
$script:AssumeYes = $false
$cliArgs = @()
if ($env:MG_ARGS) {
  $cliArgs += @($env:MG_ARGS -split '\s+' | Where-Object { $_ })
}
if ($args) { $cliArgs += @($args) }
$script:SelfTest = $cliArgs -contains '-SelfTest'
$script:AssumeYes = $cliArgs -contains '-AssumeYes'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
# chcp 65001 даёт Console.InputEncoding с BOM; Process.StandardInput пишет его в stdin.
try {
  [Console]::InputEncoding = $script:Utf8NoBom
  [Console]::OutputEncoding = $script:Utf8NoBom
  $OutputEncoding = $script:Utf8NoBom
} catch { }
$script:SelfPath = $env:MG_SELF
if ([string]::IsNullOrWhiteSpace($script:SelfPath)) { $script:SelfPath = $PSCommandPath }
if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {
  throw 'Не удалось определить путь к скрипту. Запускайте mistgate-node-setup.cmd.'
}
$script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:SelfPath))
$script:SetupScript = Join-Path $script:RepoRoot 'ubuntu\setup-ubuntu.sh'
$script:CheckScript = Join-Path $script:RepoRoot 'ubuntu\check-setup.sh'
$script:UserName = 'deploy'
$script:LogFile = $null
$script:EnvFile = $null
$script:PanelKeyApplied = ''
$script:PostKeyScript = ''
$script:LastOutput = New-Object System.Collections.Generic.List[string]

$desktop = [Environment]::GetFolderPath('Desktop')
if ([string]::IsNullOrWhiteSpace($desktop)) { $desktop = $env:USERPROFILE }
$script:OutDir = Join-Path $desktop 'mistgate-nodes'

function Add-LogLine {
  param([string]$Line)
  if ($script:LogFile) {
    try {
      [IO.File]::AppendAllText($script:LogFile, $Line + "`n", $script:Utf8NoBom)
    } catch {
      # Лог не должен ломать установку.
    }
  }
}

function Write-Log {
  param(
    [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'STEP')]
    [string]$Level,
    [string]$Message
  )
  $line = "[{0}] {1} {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.PadRight(5), $Message
  switch ($Level) {
    'ERROR' { Write-Host $line -ForegroundColor Red }
    'WARN' { Write-Host $line -ForegroundColor Yellow }
    'OK' { Write-Host $line -ForegroundColor Green }
    'STEP' {
      Write-Host ''
      Write-Host $line -ForegroundColor Cyan
    }
    default { Write-Host $line }
  }
  Add-LogLine $line
}

function Fail {
  param([string]$Message)
  throw $Message
}

function New-RandomPassword {
  param([int]$Length = 16)
  $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    for ($attempt = 0; $attempt -lt 100; $attempt++) {
      $bytes = New-Object byte[] $Length
      $rng.GetBytes($bytes)
      $builder = New-Object System.Text.StringBuilder
      foreach ($byte in $bytes) {
        [void]$builder.Append($alphabet[$byte % $alphabet.Length])
      }
      $candidate = $builder.ToString()
      if ($candidate -cmatch '[A-Z]' -and $candidate -cmatch '[a-z]' -and $candidate -cmatch '[0-9]') {
        return $candidate
      }
    }
  } finally {
    $rng.Dispose()
  }
  Fail 'Не удалось сгенерировать пароль.'
}

function Test-IPv4 {
  param([string]$Value)
  # IPAddress.TryParse accepts shorthand such as "1"; require four octets.
  if ($Value -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
    return $false
  }
  $ip = $null
  if (-not [System.Net.IPAddress]::TryParse($Value, [ref]$ip)) {
    return $false
  }
  return $ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork
}

function Test-ServerName {
  param([string]$Value)
  if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
  if ($Value.Length -gt 253) { return $false }
  foreach ($label in $Value.Split('.')) {
    if ($label.Length -lt 1 -or $label.Length -gt 63) { return $false }
    if ($label -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$') { return $false }
  }
  return $true
}

function Test-PublicKey {
  param([string]$Value)
  if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
  $pattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|' +
    'sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)' +
    '\s+AAAA[A-Za-z0-9+/=]+(\s+.*)?$'
  return $Value -match $pattern
}

function Get-KeyBody {
  param([string]$KeyLine)
  $parts = $KeyLine -split '\s+'
  if ($parts.Count -lt 2) { return $KeyLine.Trim() }
  return ($parts[0] + ' ' + $parts[1])
}

function Quote-Arg {
  param([string]$Value)
  if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
    return $Value
  }
  $builder = New-Object System.Text.StringBuilder
  [void]$builder.Append('"')
  $backslashes = 0
  foreach ($character in $Value.ToCharArray()) {
    if ($character -eq [char]'\') {
      $backslashes++
      continue
    }
    if ($character -eq [char]'"') {
      [void]$builder.Append(('\' * ($backslashes * 2 + 1)))
      [void]$builder.Append('"')
      $backslashes = 0
      continue
    }
    if ($backslashes -gt 0) {
      [void]$builder.Append(('\' * $backslashes))
      $backslashes = 0
    }
    [void]$builder.Append($character)
  }
  if ($backslashes -gt 0) {
    [void]$builder.Append(('\' * ($backslashes * 2)))
  }
  [void]$builder.Append('"')
  return $builder.ToString()
}

function ConvertTo-EnvValue {
  param([string]$Value)
  $escaped = $Value.Replace('\', '\\').Replace('"', '\"').Replace('$', '\$').Replace('`', '\`')
  return '"' + $escaped + '"'
}

function Invoke-Logged {
  param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [string]$Arguments = '',
    [string]$StdIn = $null,
    [string]$WaitMarker = '',
    [scriptblock]$OnMarker,
    [switch]$KeepStdinOpen,
    [switch]$Quiet
  )

  $startInfo = New-Object System.Diagnostics.ProcessStartInfo
  $startInfo.FileName = $Exe
  $startInfo.Arguments = $Arguments
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.RedirectStandardError = $true
  $startInfo.StandardOutputEncoding = $script:Utf8NoBom
  $startInfo.StandardErrorEncoding = $script:Utf8NoBom
  if ($null -ne $StdIn) {
    $startInfo.RedirectStandardInput = $true
  }

  $script:LastOutput.Clear()
  $process = New-Object System.Diagnostics.Process
  $process.StartInfo = $startInfo
  $stdinClosed = $false
  try {
    if (-not $process.Start()) {
      Fail "Не удалось запустить: $Exe"
    }
    if ($null -ne $StdIn) {
      # Пишем UTF-8 байтами: у .NET Framework нет StandardInputEncoding.
      try {
        $bytes = $script:Utf8NoBom.GetBytes($StdIn)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.BaseStream.Flush()
      } catch {
        # Процесс мог уже завершиться (например, неверный пароль). Ошибку покажет его stderr.
        Add-LogLine "[stdin] $($_.Exception.Message)"
      }
      if (-not $KeepStdinOpen) {
        try { $process.StandardInput.Close() } catch { }
        $stdinClosed = $true
      }
    }

    $errorTask = $process.StandardError.ReadToEndAsync()
    $markerSeen = $false
    while ($true) {
      $line = $process.StandardOutput.ReadLine()
      if ($null -eq $line) { break }
      $script:LastOutput.Add($line)
      if (-not $Quiet) { Write-Host $line }
      Add-LogLine $line

      if (-not $markerSeen -and -not [string]::IsNullOrEmpty($WaitMarker) -and
        $line.Trim() -eq $WaitMarker) {
        $markerSeen = $true
        $response = ''
        if ($OnMarker) {
          try {
            $response = ([string](& $OnMarker)).TrimStart([char]0xFEFF)
          } catch {
            Add-LogLine "[marker] $($_.Exception.Message)"
          }
        }
        if ($null -ne $StdIn -and -not $stdinClosed) {
          try {
            $bytes = $script:Utf8NoBom.GetBytes($response + "`n")
            $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $process.StandardInput.BaseStream.Flush()
          } catch {
            Add-LogLine "[stdin] $($_.Exception.Message)"
          }
          try { $process.StandardInput.Close() } catch { }
          $stdinClosed = $true
        }
      }
    }
    $process.WaitForExit()

    $errorText = $errorTask.Result
    if (-not [string]::IsNullOrWhiteSpace($errorText)) {
      foreach ($line in ($errorText -split "`r?`n")) {
        if ($line.Length -eq 0) { continue }
        $script:LastOutput.Add($line)
        if (-not $Quiet) { Write-Host $line -ForegroundColor DarkGray }
        Add-LogLine $line
      }
    }
    return $process.ExitCode
  } finally {
    if (-not $stdinClosed -and $null -ne $StdIn) {
      try { $process.StandardInput.Close() } catch { }
    }
    $process.Dispose()
  }
}

function Invoke-Plink {
  param(
    [string]$Plink,
    [string]$Target,
    [int]$Port,
    [string]$Password,
    [string]$RemoteCommand,
    [string]$StdIn,
    [string]$WaitMarker,
    [scriptblock]$OnMarker,
    [switch]$KeepStdinOpen,
    [string]$HostKey,
    [switch]$Quiet
  )

  $parts = New-Object System.Collections.Generic.List[string]
  $parts.Add('-batch')
  $parts.Add('-T')
  if (-not [string]::IsNullOrWhiteSpace($HostKey)) {
    $parts.Add('-hostkey')
    $parts.Add((Quote-Arg $HostKey))
  }
  $parts.Add('-P')
  $parts.Add((Quote-Arg ([string]$Port)))
  $parts.Add('-pw')
  $parts.Add((Quote-Arg $Password))
  $parts.Add((Quote-Arg $Target))
  $parts.Add($RemoteCommand)

  return Invoke-Logged -Exe $Plink -Arguments ($parts -join ' ') -StdIn $StdIn `
    -WaitMarker $WaitMarker -OnMarker $OnMarker -KeepStdinOpen:$KeepStdinOpen -Quiet:$Quiet
}

function Find-Plink {
  $candidates = New-Object System.Collections.Generic.List[string]
  $command = Get-Command plink.exe -ErrorAction SilentlyContinue
  if ($command) { $candidates.Add($command.Source) }
  $selfDirectory = Split-Path -Parent $script:SelfPath
  if (-not [string]::IsNullOrWhiteSpace($selfDirectory)) {
    $candidates.Add((Join-Path $selfDirectory 'plink.exe'))
  }
  if ($env:ProgramFiles) { $candidates.Add((Join-Path $env:ProgramFiles 'PuTTY\plink.exe')) }
  $programFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
  if ($programFilesX86) { $candidates.Add((Join-Path $programFilesX86 'PuTTY\plink.exe')) }

  foreach ($candidate in $candidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      return (Resolve-Path -LiteralPath $candidate).Path
    }
  }

  $local = Join-Path $env:LOCALAPPDATA 'mistgate-node-setup\plink.exe'
  if (Test-Path -LiteralPath $local -PathType Leaf) {
    return $local
  }

  Write-Log WARN 'plink.exe (PuTTY) не найден.'
  $answer = Read-Host 'Скачать официальный plink.exe в LocalAppData? [Y/n]'
  if ($answer -match '^(n|no|нет|н)$') {
    Fail 'Установите PuTTY (winget install --id PuTTY.PuTTY -e) и запустите снова.'
  }

  $directory = Split-Path -Parent $local
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
  $url = 'https://the.earth.li/~sgtatham/putty/latest/w64/plink.exe'
  Write-Log INFO "Скачивание $url"
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $temporary = $local + '.download'
  try {
    Invoke-WebRequest -Uri $url -OutFile $temporary -UseBasicParsing
  } catch {
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    Fail "Не удалось скачать plink.exe: $($_.Exception.Message)"
  }

  $signature = Get-AuthenticodeSignature -FilePath $temporary
  $signer = ''
  if ($signature.SignerCertificate) { $signer = $signature.SignerCertificate.Subject }
  if ($signature.Status -ne 'Valid' -or $signer -notmatch 'Simon Tatham') {
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    Fail 'Скачанный plink.exe не прошёл проверку цифровой подписи PuTTY.'
  }

  Move-Item -LiteralPath $temporary -Destination $local -Force
  Write-Log OK "plink.exe сохранён: $local"
  return $local
}

function New-KeyObjectFromFile {
  param([string]$Path)
  $line = Get-Content -LiteralPath $Path -TotalCount 1
  if ($null -eq $line) { return $null }
  $line = ([string]$line).Trim().Trim([char]0xFEFF).Trim()
  if (-not (Test-PublicKey $line)) { return $null }
  return [pscustomobject]@{
    Line = $line
    SourceFile = (Resolve-Path -LiteralPath $Path).Path
  }
}

function New-KeyObjectFromText {
  param([string]$Text)
  $value = $Text.Trim().Trim([char]0xFEFF).Trim('"').Trim()
  if (Test-PublicKey $value) {
    return [pscustomobject]@{ Line = $value; SourceFile = $null }
  }
  if (Test-Path -LiteralPath $value -PathType Leaf) {
    return (New-KeyObjectFromFile $value)
  }
  return $null
}

function Read-KeyFromClipboard {
  try {
    $text = Get-Clipboard -Raw -ErrorAction Stop
  } catch {
    return $null
  }
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }

  $trimmed = $text.Trim().Trim('"')
  if ($trimmed -notmatch "[`r`n]" -and (Test-Path -LiteralPath $trimmed -PathType Leaf)) {
    $fromFile = New-KeyObjectFromFile $trimmed
    if ($fromFile) { return $fromFile }
  }

  foreach ($line in ($text -split "`r?`n")) {
    $candidate = $line.Trim().Trim([char]0xFEFF).Trim()
    if (Test-PublicKey $candidate) {
      return [pscustomobject]@{ Line = $candidate; SourceFile = $null }
    }
  }
  return $null
}

function Select-KeyFromDirectory {
  param([string]$Directory)
  $files = @(Get-ChildItem -LiteralPath $Directory -Filter '*.pub' -File -ErrorAction SilentlyContinue |
    Sort-Object Name)
  if ($files.Count -eq 0) {
    Write-Log WARN "В папке нет *.pub: $Directory"
    return $null
  }

  Write-Host "SSH-ключи в $Directory`:"
  for ($index = 0; $index -lt $files.Count; $index++) {
    Write-Host ("  [{0}] {1}" -f ($index + 1), $files[$index].Name)
  }
  $answer = Read-Host 'Номер ключа (Enter = отмена)'
  if ($null -eq $answer -or $answer -notmatch '^\d+$') { return $null }
  $number = [int]$answer
  if ($number -lt 1 -or $number -gt $files.Count) { return $null }
  return $files[$number - 1].FullName
}

function Read-KeyObject {
  param(
    [string]$HintPath,
    [string]$Prompt
  )

  if (-not [string]::IsNullOrWhiteSpace($HintPath)) {
    if (Test-Path -LiteralPath $HintPath -PathType Leaf) {
      $fromFile = New-KeyObjectFromFile $HintPath
      if ($fromFile) { return $fromFile }
      Fail "В $HintPath нет OpenSSH public key."
    }
    if (Test-Path -LiteralPath $HintPath -PathType Container) {
      $selected = Select-KeyFromDirectory $HintPath
      if ($selected) { return (New-KeyObjectFromFile $selected) }
    }
  }

  while ($true) {
    $answer = Read-Host $Prompt
    if ($null -eq $answer) { Fail 'Нет ввода ключа: запустите .cmd в обычном окне консоли.' }
    if ([string]::IsNullOrWhiteSpace($answer)) {
      $fromClipboard = Read-KeyFromClipboard
      if ($fromClipboard) {
        Write-Log OK 'Ключ взят из буфера обмена.'
        return $fromClipboard
      }
      Write-Log WARN 'В буфере обмена нет ключа. Вставьте строку ssh-... или укажите путь к .pub.'
      continue
    }

    $answer = $answer.Trim().Trim('"')
    if (Test-Path -LiteralPath $answer -PathType Container) {
      $selected = Select-KeyFromDirectory $answer
      if ($selected) { return (New-KeyObjectFromFile $selected) }
      continue
    }

    $fromText = New-KeyObjectFromText $answer
    if ($fromText) { return $fromText }
    Write-Log WARN "Ключ не найден: $answer"
  }
}

function Find-PrivateKey {
  param(
    [string]$KeyLine,
    [string]$SourceFile,
    [string]$HintPath
  )

  if ($SourceFile -and $SourceFile.EndsWith('.pub', [StringComparison]::OrdinalIgnoreCase)) {
    $candidate = $SourceFile.Substring(0, $SourceFile.Length - 4)
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
  }

  $directories = New-Object System.Collections.Generic.List[string]
  if ($SourceFile) {
    $directories.Add((Split-Path -Parent $SourceFile))
  }
  if (-not [string]::IsNullOrWhiteSpace($HintPath)) {
    if (Test-Path -LiteralPath $HintPath -PathType Container) {
      $directories.Add($HintPath)
    } elseif (Test-Path -LiteralPath $HintPath -PathType Leaf) {
      $directories.Add((Split-Path -Parent $HintPath))
    }
  }
  if ($env:USERPROFILE) {
    $sshDirectory = Join-Path $env:USERPROFILE '.ssh'
    if (Test-Path -LiteralPath $sshDirectory -PathType Container) {
      $directories.Add($sshDirectory)
    }
  }

  $wanted = Get-KeyBody $KeyLine
  foreach ($directory in @($directories | Select-Object -Unique)) {
    foreach ($publicFile in @(Get-ChildItem -LiteralPath $directory -Filter '*.pub' -File -ErrorAction SilentlyContinue)) {
      $line = Get-Content -LiteralPath $publicFile.FullName -TotalCount 1
      if ($null -eq $line) { continue }
      $lineText = ([string]$line).Trim().Trim([char]0xFEFF).Trim()
      if ((Get-KeyBody $lineText) -ne $wanted) { continue }
      $candidate = $publicFile.FullName.Substring(0, $publicFile.FullName.Length - 4)
      if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
  }
  return $null
}

function Test-TcpPort {
  param(
    [string]$Target,
    [int]$Port,
    [int]$TimeoutMilliseconds = 3000
  )
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $async = $client.BeginConnect($Target, $Port, $null, $null)
    if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMilliseconds)) { return $false }
    $client.EndConnect($async)
    return $true
  } catch {
    return $false
  } finally {
    $client.Close()
  }
}

function Wait-TcpPort {
  param(
    [string]$Target,
    [int]$Port,
    [int]$TimeoutSeconds = 90
  )
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    if (Test-TcpPort -Target $Target -Port $Port) { return $true }
    Start-Sleep -Seconds 2
  }
  return $false
}

function Build-Payload {
  param([string]$EnvText)

  $setupText = [IO.File]::ReadAllText($script:SetupScript).Replace("`r`n", "`n").TrimEnd("`n")
  $checkText = [IO.File]::ReadAllText($script:CheckScript).Replace("`r`n", "`n").TrimEnd("`n")
  $envBody = $EnvText.TrimEnd("`n")

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('#!/usr/bin/env bash')
  $lines.Add('set -Eeuo pipefail')
  $lines.Add('umask 077')
  $lines.Add('mkdir -p /root/mistgate-node-setup')
  $lines.Add("cat > /root/mistgate-node-setup/ubuntu.env <<'MG_ENV_EOF'")
  foreach ($line in ($envBody -split "`n")) { $lines.Add($line) }
  $lines.Add('MG_ENV_EOF')
  $lines.Add("cat > /root/mistgate-node-setup/setup-ubuntu.sh <<'MG_SETUP_EOF'")
  foreach ($line in ($setupText -split "`n")) { $lines.Add($line) }
  $lines.Add('MG_SETUP_EOF')
  $lines.Add("cat > /root/mistgate-node-setup/check-setup.sh <<'MG_CHECK_EOF'")
  foreach ($line in ($checkText -split "`n")) { $lines.Add($line) }
  $lines.Add('MG_CHECK_EOF')
  $lines.Add('chmod 600 /root/mistgate-node-setup/ubuntu.env')
  $lines.Add('chmod 700 /root/mistgate-node-setup/setup-ubuntu.sh ' +
    '/root/mistgate-node-setup/check-setup.sh')
  $lines.Add('cd /root/mistgate-node-setup')
  $lines.Add('echo')
  $lines.Add("echo '=== setup-ubuntu.sh ==='")
  $lines.Add('bash setup-ubuntu.sh ubuntu.env')
  $lines.Add('set -a')
  $lines.Add('. /root/mistgate-node-setup/ubuntu.env')
  $lines.Add('set +a')
  $lines.Add('echo')
  $lines.Add("echo 'MG_PANEL_KEY_PROMPT'")
  $lines.Add("IFS= read -r MG_PANEL_KEY || MG_PANEL_KEY=''")
  return (($lines -join "`n") + "`n")
}

function Build-PostKeyScript {
  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('MG_PANEL_KEY="${MG_PANEL_KEY%$''\r''}"')
  $lines.Add('if [ -n "$MG_PANEL_KEY" ]; then')
  $lines.Add('  install -d -m 0700 -o "$USER_NAME" -g "$USER_NAME" "/home/$USER_NAME/.ssh"')
  $lines.Add('  touch "/home/$USER_NAME/.ssh/authorized_keys"')
  $lines.Add('  chmod 600 "/home/$USER_NAME/.ssh/authorized_keys"')
  $lines.Add('  chown "$USER_NAME:$USER_NAME" "/home/$USER_NAME/.ssh/authorized_keys"')
  $lines.Add('  if ! grep -Fqx -- "$MG_PANEL_KEY" "/home/$USER_NAME/.ssh/authorized_keys"; then')
  $lines.Add('    printf ''%s\n'' "$MG_PANEL_KEY" >> "/home/$USER_NAME/.ssh/authorized_keys"')
  $lines.Add('  fi')
  $lines.Add('  mg_sudoers_temp="$(mktemp)"')
  $lines.Add('  chmod 0440 "$mg_sudoers_temp"')
  $lines.Add('  printf ''%s\n'' \')
  $lines.Add('    ''# Managed by ubuntu-scripts: Mistgate panel SSH installer'' \')
  $lines.Add('    "$USER_NAME ALL=(ALL) NOPASSWD:ALL" > "$mg_sudoers_temp"')
  $lines.Add('  if visudo -cf "$mg_sudoers_temp" >/dev/null 2>&1; then')
  $lines.Add('    install -m 0440 "$mg_sudoers_temp" /etc/sudoers.d/90-mistgate-panel')
  $lines.Add('    printf ''MISTGATE_PANEL_SSH_PUB=%s\n'' "$(printf ''%q'' "$MG_PANEL_KEY")" >> /root/mistgate-node-setup/ubuntu.env')
  $lines.Add('    printf ''%s\n'' ''MISTGATE_PANEL_SSH_NOPASSWD=true'' >> /root/mistgate-node-setup/ubuntu.env')
  $lines.Add("    echo 'MG_PANEL_KEY=installed'")
  $lines.Add('  else')
  $lines.Add("    echo 'MG_PANEL_KEY=invalid_sudoers'")
  $lines.Add('  fi')
  $lines.Add('  rm -f "$mg_sudoers_temp"')
  $lines.Add('else')
  $lines.Add("  echo 'MG_PANEL_KEY=skipped'")
  $lines.Add('fi')
  $lines.Add('echo')
  $lines.Add("echo '=== check-setup.sh (read-only) ==='")
  $lines.Add("bash check-setup.sh ubuntu.env || echo 'check-setup.sh reported problems'")
  $lines.Add('echo')
  $lines.Add("echo '=== node profile ready ==='")
  return (($lines -join "`n") + "`n")
}

function Get-Preflight {
  param(
    [string]$Plink,
    [string]$Target,
    [int]$Port,
    [string]$Password
  )

  $preflightScript = @'
set -u
if [ "$(id -u)" != "0" ]; then
  echo "PF_FAIL=not_root"
  exit 3
fi
. /etc/os-release 2>/dev/null || true
echo "PF_HOST=$(hostname 2>/dev/null || echo unknown)"
echo "PF_OS_ID=${ID:-unknown}"
echo "PF_OS_VERSION=${VERSION_ID:-unknown}"
echo "PF_ARCH=$(uname -m 2>/dev/null || echo unknown)"
echo "PF_MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
echo "PF_DISK_MB=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
echo "PF_TUN=$([ -c /dev/net/tun ] && echo yes || echo no)"
echo "PF_NFT=$(command -v nft >/dev/null 2>&1 && echo yes || echo no)"
echo "PF_IPV6=$([ -f /proc/net/if_inet6 ] && echo yes || echo no)"
'@

  $preflightBody = ($preflightScript + "`n").Replace("`r`n", "`n").Replace("`r", "`n")

  $hostKey = ''
  $code = Invoke-Plink -Plink $Plink -Target $Target -Port $Port -Password $Password `
    -RemoteCommand 'bash -s' -StdIn $preflightBody -Quiet
  if ($code -ne 0) {
    $joined = $script:LastOutput -join "`n"
    if ($joined -match 'POTENTIAL SECURITY BREACH|does not match the one|host key does not match') {
      Fail ('SSH host key сервера не совпал с сохранённым в PuTTY. ' +
        'Возможен MITM; проверьте сервер и кеш PuTTY.')
    }
    if ($joined -match 'not cached') {
      foreach ($line in $script:LastOutput) {
        if ($line -match '(SHA256:[A-Za-z0-9+/]+=*)') {
          $hostKey = $Matches[1]
          break
        }
      }
    }
    if ([string]::IsNullOrWhiteSpace($hostKey)) {
      Fail "Предварительная проверка не удалась (код $code). Проверьте пароль root и порт."
    }
    Write-Log INFO "SSH host key сервера: $hostKey"
    $code = Invoke-Plink -Plink $Plink -Target $Target -Port $Port -Password $Password `
      -HostKey $hostKey -RemoteCommand 'bash -s' -StdIn $preflightBody
    if ($code -ne 0) {
      Fail "SSH-вход не удался (код $code). Проверьте пароль root и порт."
    }
  }

  $data = @{}
  foreach ($line in $script:LastOutput) {
    if ($line -match '^PF_([A-Z0-9_]+)=(.*)$') {
      $data[$Matches[1]] = $Matches[2]
    }
  }
  if ($data.ContainsKey('FAIL')) {
    Fail 'SSH-вход выполнен, но пользователь не root. Нужен root.'
  }
  $data['__HostKey'] = $hostKey
  return $data
}

function Test-KeyLogin {
  param(
    [string]$Address,
    [int]$Port,
    [string]$PrivateKey,
    [string]$KnownHosts
  )

  $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
  if (-not $ssh) {
    Write-Log WARN 'ssh.exe не найден, проверка входа по ключу пропущена.'
    return $null
  }
  if ($PrivateKey.EndsWith('.ppk', [StringComparison]::OrdinalIgnoreCase)) {
    Write-Log WARN 'Приватный ключ в формате PuTTY .ppk; проверка через ssh.exe пропущена.'
    return $null
  }
  if (-not (Test-Path -LiteralPath $PrivateKey -PathType Leaf)) {
    Write-Log WARN "Приватный ключ не найден: $PrivateKey"
    return $null
  }

  $remote = 'id -un; hostname; ' +
    'if sudo -n true 2>/dev/null; then echo SUDO_NOPASSWD=yes; else echo SUDO_NOPASSWD=no; fi'
  $parts = New-Object System.Collections.Generic.List[string]
  $parts.Add('-i'); $parts.Add((Quote-Arg $PrivateKey))
  $parts.Add('-p'); $parts.Add((Quote-Arg ([string]$Port)))
  $parts.Add('-o'); $parts.Add('BatchMode=yes')
  $parts.Add('-o'); $parts.Add('IdentitiesOnly=yes')
  $parts.Add('-o'); $parts.Add('StrictHostKeyChecking=accept-new')
  $knownHostsValue = $KnownHosts
  if ($KnownHosts -match '\s') {
    $knownHostsValue = '"' + $KnownHosts + '"'
  }
  $parts.Add('-o'); $parts.Add((Quote-Arg ('UserKnownHostsFile=' + $knownHostsValue)))
  $parts.Add('-o'); $parts.Add('ConnectTimeout=15')
  $parts.Add('-o'); $parts.Add('LogLevel=ERROR')
  $parts.Add((Quote-Arg ("{0}@{1}" -f $script:UserName, $Address)))
  $parts.Add((Quote-Arg $remote))

  $code = Invoke-Logged -Exe $ssh.Source -Arguments ($parts -join ' ')
  if ($code -ne 0) { return $false }
  return $true
}

function New-NodeEnvText {
  param(
    [string]$RootPassword,
    [string]$UserPassword,
    [int]$Port,
    [string]$PublicKey,
    [string]$Name,
    [string]$PanelKey
  )

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add("ROOT_PASSWORD=$RootPassword")
  $lines.Add("USER_NAME=$($script:UserName)")
  $lines.Add("USER_PASSWORD=$UserPassword")
  $lines.Add("PORT_SSH=$Port")
  $lines.Add('SSH_PUB=' + (ConvertTo-EnvValue $PublicKey))
  $lines.Add("SERVER_NAME=$Name")
  $lines.Add('')
  $lines.Add('MISTGATE_ROLE=node')
  if ([string]::IsNullOrWhiteSpace($PanelKey)) {
    $lines.Add('MISTGATE_PANEL_SSH_PUB=')
    $lines.Add('MISTGATE_PANEL_SSH_NOPASSWD=false')
  } else {
    $lines.Add('MISTGATE_PANEL_SSH_PUB=' + (ConvertTo-EnvValue $PanelKey))
    $lines.Add('MISTGATE_PANEL_SSH_NOPASSWD=true')
  }
  $lines.Add('DISABLE_IPV6=false')
  $lines.Add('IPV6_INTERFACE=')
  return (($lines -join "`n") + "`n")
}

function Show-Recovery {
  Write-Host ''
  Write-Host 'Что делать при проблемах:' -ForegroundColor Yellow
  if ($script:EnvFile -and (Test-Path -LiteralPath $script:EnvFile)) {
    Write-Host "  Пароли уже сохранены: $script:EnvFile"
    Write-Host '  Если root-пароль успел измениться, берите ROOT_PASSWORD оттуда.'
  }
  Write-Host '  Если пропала связь после смены порта — проверьте PORT_SSH и firewall провайдера.'
  Write-Host '  Аварийный доступ остаётся через консоль/VNC в панели провайдера.'
  if ($script:LogFile) {
    Write-Host "  Полный лог: $script:LogFile"
  }
}

function Invoke-Main {
  New-Item -ItemType Directory -Force -Path $script:OutDir | Out-Null
  $script:LogFile = Join-Path $script:OutDir ('mistgate-node-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
  # BOM один раз, чтобы Блокнот и Get-Content видели UTF-8.
  [IO.File]::WriteAllText($script:LogFile, '', (New-Object System.Text.UTF8Encoding($true)))

  Write-Log STEP 'Mistgate node setup'
  Write-Log INFO "Лог: $script:LogFile"
  Write-Log INFO "Env-файл будет сохранён в: $script:OutDir"
  Write-Log INFO "Скрипт: $script:SelfPath"
  Write-Log INFO "Репозиторий: $script:RepoRoot"

  if (-not (Test-Path -LiteralPath $script:SetupScript -PathType Leaf)) {
    Fail "Не найден $script:SetupScript. Запускайте скрипт из репозитория ubuntu-scripts."
  }
  if (-not (Test-Path -LiteralPath $script:CheckScript -PathType Leaf)) {
    Fail "Не найден $script:CheckScript. Запускайте скрипт из репозитория ubuntu-scripts."
  }

  $Address = ''
  $InitialPort = 22
  $ServerName = ''
  $KeyPath = ''
  $script:PanelKeyApplied = ''

  $plink = Find-Plink

  Write-Log STEP 'Параметры сервера'
  do {
    $answer = Read-Host 'IPv4 сервера'
    if ($null -eq $answer) { Fail 'Нет ввода IPv4: запустите .cmd в обычном окне консоли.' }
    $Address = $answer.Trim()
    if (-not (Test-IPv4 $Address)) { Write-Log WARN 'Это не IPv4-адрес.' }
  } while (-not (Test-IPv4 $Address))

  $portText = Read-Host ("Текущий SSH-порт [{0}]" -f $InitialPort)
  if (-not [string]::IsNullOrWhiteSpace($portText)) {
    $parsed = 0
    if (-not [int]::TryParse($portText.Trim(), [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 65535) {
      Fail 'Текущий SSH-порт должен быть числом 1-65535.'
    }
    $InitialPort = $parsed
  }

  $secure = Read-Host 'Текущий пароль root (ввод скрыт)' -AsSecureString
  if ($null -eq $secure) { Fail 'Нет ввода пароля root.' }
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
  try {
    $rootPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
  } finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
  }
  if ([string]::IsNullOrEmpty($rootPassword)) { Fail 'Пароль root пустой.' }
  if ($rootPassword -match "[`r`n]") { Fail 'Пароль root не должен содержать перевод строки.' }

  Write-Log STEP 'Ключ для пользователя deploy'
  $deployKey = Read-KeyObject -HintPath $KeyPath `
    -Prompt 'Ключ deploy: путь к .pub, папка с ключами или строка ssh-... (Enter = буфер обмена)'
  Write-Log OK ("Ключ принят: {0}..." -f $deployKey.Line.Substring(0, [Math]::Min(32, $deployKey.Line.Length)))
  $privateKey = Find-PrivateKey -KeyLine $deployKey.Line -SourceFile $deployKey.SourceFile -HintPath $KeyPath
  if ($privateKey) {
    Write-Log INFO "Приватный ключ для проверки: $privateKey"
  } else {
    Write-Log WARN 'Приватный ключ рядом не найден; вход по ключу проверю только если он есть.'
  }

  Write-Log STEP 'Имена и порты'
  $suggestedName = 'node-' + $Address.Replace('.', '-')
  do {
    $answer = Read-Host ("Имя сервера [{0}]" -f $suggestedName)
    if ($null -eq $answer) { Fail 'Нет ввода имени сервера.' }
    $ServerName = $answer.Trim()
    if ([string]::IsNullOrWhiteSpace($ServerName)) { $ServerName = $suggestedName }
    if (-not (Test-ServerName $ServerName)) { Write-Log WARN 'Имя должно быть корректным hostname.' }
  } while (-not (Test-ServerName $ServerName))

  $suggestedPort = Get-Random -Minimum 10001 -Maximum 65535
  $newPortText = Read-Host ("Новый SSH-порт [Enter = {0}]" -f $suggestedPort)
  $newPort = $suggestedPort
  if (-not [string]::IsNullOrWhiteSpace($newPortText)) {
    $parsed = 0
    if (-not [int]::TryParse($newPortText.Trim(), [ref]$parsed) -or $parsed -lt 10001 -or $parsed -gt 65535) {
      Fail 'Новый SSH-порт должен быть числом 10001-65535 (требование ubuntu/setup-ubuntu.sh).'
    }
    $newPort = $parsed
  }

  $rootPasswordNew = New-RandomPassword 16
  $userPassword = New-RandomPassword 16
  $envText = New-NodeEnvText -RootPassword $rootPasswordNew -UserPassword $userPassword `
    -Port $newPort -PublicKey $deployKey.Line -Name $ServerName -PanelKey ''

  Write-Log STEP 'Подключение и проверка сервера'
  Write-Log INFO "Первый вход: root@$Address`:$InitialPort"
  Write-Log INFO 'Первый SSH-отпечаток принимается по TOFU и пишется в лог.'

  $pre = Get-Preflight -Plink $plink -Target ("root@{0}" -f $Address) -Port $InitialPort -Password $rootPassword
  $hostKey = ''
  if ($pre.ContainsKey('__HostKey')) { $hostKey = [string]$pre['__HostKey'] }
  $osId = $pre['OS_ID']
  $osVersion = $pre['OS_VERSION']
  $architecture = $pre['ARCH']
  $memoryMb = [int]$pre['MEM_MB']
  $diskMb = [int]$pre['DISK_MB']

  if ($osId -ne 'ubuntu') {
    Fail "Модуль ubuntu/ рассчитан на Ubuntu, а на сервере: $osId $osVersion."
  }
  if ($osVersion -notmatch '^(22\.04|24\.04|26\.04)') {
    Write-Log WARN "Проверялся Ubuntu 24.04, на сервере $osId $osVersion. Продолжаю."
  }
  if ($architecture -notmatch '^(x86_64|aarch64)$') {
    Write-Log WARN "Необычная архитектура: $architecture"
  }
  if ($memoryMb -lt 512) { Write-Log WARN "Мало RAM: $memoryMb MB" }
  if ($diskMb -lt 2048) { Write-Log WARN "Мало свободного места: $diskMb MB" }
  if ($pre['TUN'] -ne 'yes') { Write-Log WARN '/dev/net/tun нет: AmneziaWG userspace и WARP не заработают.' }
  if ($pre['IPV6'] -ne 'yes') {
    Fail ('IPv6 отключён в ядре (ipv6.disable=1), а env требует DISABLE_IPV6=false. ' +
      'Включите IPv6 у провайдера или поправьте ubuntu/.env вручную.')
  }

  Write-Host ''
  Write-Host 'Сводка:' -ForegroundColor Cyan
  Write-Host ("  Сервер      : {0} ({1})" -f $Address, $pre['HOST'])
  Write-Host ("  ОС          : {0} {1}, {2}" -f $osId, $osVersion, $architecture)
  Write-Host ("  RAM / диск  : {0} MB / {1} MB свободно" -f $memoryMb, $diskMb)
  Write-Host ("  Имя сервера : {0}" -f $ServerName)
  Write-Host ("  SSH сейчас  : {0}, станет {1}" -f $InitialPort, $newPort)
  Write-Host ("  Пользователь: {0} + ключ, root по паролю закроется" -f $script:UserName)
  Write-Host '  Панель      : ключ запросим после запуска ноды'
  Write-Host ''
  Write-Host ("ВАЖНО: откройте {0}/tcp в firewall провайдера до продолжения." -f $newPort) -ForegroundColor Yellow
  Write-Host '        Иначе после смены порта сервер станет недоступен по SSH.' -ForegroundColor Yellow
  Write-Host ''

  if (-not $script:AssumeYes) {
    $confirm = Read-Host 'Введите yes, чтобы изменить сервер'
    if ($confirm -notmatch '^(yes|y|да)$') {
      Write-Log WARN 'Отменено пользователем. Сервер не изменялся.'
      return 0
    }
  }

  $script:EnvFile = Join-Path $script:OutDir ("{0}.env" -f $ServerName)
  if (Test-Path -LiteralPath $script:EnvFile) {
    $overwrite = Read-Host "Файл $script:EnvFile уже есть. Перезаписать? [y/N]"
    if ($overwrite -notmatch '^(y|yes|да)$') {
      Fail 'Остановлено: выберите другое имя сервера или удалите старый env.'
    }
  }
  [IO.File]::WriteAllText($script:EnvFile, $envText, $script:Utf8NoBom)
  try {
    & icacls.exe $script:EnvFile /inheritance:r /grant:r ("{0}:F" -f $env:USERNAME) | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Write-Log WARN 'Не удалось ограничить права на env-файл через icacls.'
    }
  } catch {
    Write-Log WARN 'Не удалось ограничить права на env-файл через icacls.'
  }
  Write-Log OK "Env-файл сохранён: $script:EnvFile"

  $payload = Build-Payload -EnvText $envText
  $script:PostKeyScript = Build-PostKeyScript

  $script:NodeAddress = $Address
  $script:NodePort = $newPort
  $script:NodeUser = $script:UserName
  $panelKeyPrompt = {
    Write-Host ''
    Write-Host 'Нода уже слушает новый SSH-порт.' -ForegroundColor Cyan
    Write-Host ("В панели: Nodes -> Add node, адрес {0}, порт {1}, логин {2}." -f `
        $script:NodeAddress, $script:NodePort, $script:NodeUser)
    Write-Host 'Панель проверит SSH и покажет свой ключ. Вставьте его сюда.'
    Write-Host 'Если панель не видит порт, проверьте firewall провайдера.' -ForegroundColor DarkGray
    Write-Host 'Enter = пропустить и поставить агент ручной командой.' -ForegroundColor DarkGray
    while ($true) {
      $answer = Read-Host 'Ключ панели'
      if ([string]::IsNullOrWhiteSpace($answer)) {
        return ("`n" + $script:PostKeyScript)
      }
      $answer = $answer.Trim().Trim('"')
      if (Test-PublicKey $answer) {
        $script:PanelKeyApplied = $answer
        return ($answer + "`n" + $script:PostKeyScript)
      }
      Write-Log WARN 'Не похоже на OpenSSH public key. Скопируйте строку из панели.'
    }
  }

  Write-Log STEP 'Установка (это может занять несколько минут)'
  $code = Invoke-Plink -Plink $plink -Target ("root@{0}" -f $Address) -Port $InitialPort `
    -Password $rootPassword -HostKey $hostKey -RemoteCommand 'bash -s' -StdIn $payload `
    -WaitMarker 'MG_PANEL_KEY_PROMPT' -OnMarker $panelKeyPrompt -KeepStdinOpen
  if ($script:PanelKeyApplied) {
    if ($script:LastOutput -contains 'MG_PANEL_KEY=installed') {
      $envText = New-NodeEnvText -RootPassword $rootPasswordNew -UserPassword $userPassword `
        -Port $newPort -PublicKey $deployKey.Line -Name $ServerName -PanelKey $script:PanelKeyApplied
      [IO.File]::WriteAllText($script:EnvFile, $envText, $script:Utf8NoBom)
      Write-Log OK 'Ключ панели установлен; env-файл обновлён.'
    } else {
      $script:PanelKeyApplied = ''
      Write-Log WARN 'Ключ панели не установлен. Используйте ручную команду из панели.'
    }
  }

  if ($code -ne 0) {
    Fail "setup-ubuntu.sh завершился с кодом $code. Смотрите лог: $script:LogFile"
  }

  Write-Log OK 'setup-ubuntu.sh завершён.'

  Write-Log STEP 'Проверка нового SSH'
  if (-not (Wait-TcpPort -Target $Address -Port $newPort -TimeoutSeconds 90)) {
    Fail (("Порт {0} не открывается. Скорее всего, его блокирует firewall провайдера. " +
        'Откройте порт и проверьте вход вручную.') -f $newPort)
  }
  Write-Log OK "Порт $newPort отвечает."

  $knownHosts = Join-Path $script:OutDir 'known_hosts'
  if ($privateKey) {
    $keyLogin = Test-KeyLogin -Address $Address -Port $newPort -PrivateKey $privateKey -KnownHosts $knownHosts
    if ($keyLogin -eq $false) {
      Write-Log WARN 'Автоматическая проверка входа по ключу не удалась.'
      Write-Log WARN ('Возможен пароль на ключе или ограничения Windows на файл ключа. ' +
        "Проверьте вручную: ssh -i `"$privateKey`" -p $newPort $($script:UserName)@$Address")
    }
    if ($keyLogin -eq $true) {
      Write-Log OK "Вход $($script:UserName)@$Address`:$newPort по ключу работает."
    }
  } else {
    Write-Log WARN 'Проверка входа по ключу пропущена: приватный ключ не найден.'
  }

  Write-Log STEP 'Готово'
  Write-Host ''
  Write-Host "=== $script:EnvFile ===" -ForegroundColor Cyan
  Write-Host $envText
  Write-Host 'Что дальше:' -ForegroundColor Cyan
  Write-Host ("  1. Провайдер: откройте {0}/tcp, 80/tcp, 443/tcp и 443/udp." -f $newPort)
  Write-Host ("  2. Панель: Nodes -> Add node, адрес {0}, порт {1}, логин {2}." -f $Address, $newPort, $script:UserName)
  if ($script:PanelKeyApplied) {
    Write-Host '     Ключ панели установлен; агент ставится из панели.'
  } else {
    Write-Host '     Ключ панели не установлен: используйте ручную команду из панели.'
  }
  Write-Host '  3. Сайт-ширма: нода -> Сервер -> Сайт-ширма -> загрузить ZIP.'
  Write-Host "  4. Сохраните env-файл: в нём пароли root и $($script:UserName)."
  Write-Host ''
  return 0
}

function Invoke-SelfTest {
  Write-Host 'Self-test' -ForegroundColor Cyan

  function Assert-Equal {
    param([string]$Name, [string]$Expected, [string]$Actual)
    if ($Expected -ceq $Actual) {
      Write-Host "  OK   $Name"
    } else {
      Write-Host ("  FAIL {0}: expected [{1}], got [{2}]" -f $Name, $Expected, $Actual) -ForegroundColor Red
      $script:SelfTestFailures++
    }
  }

  $script:SelfTestFailures = 0
  Assert-Equal 'quote simple' 'simple' (Quote-Arg 'simple')
  Assert-Equal 'quote space' '"a b"' (Quote-Arg 'a b')
  Assert-Equal 'quote inner' '"a\"b"' (Quote-Arg 'a"b')
  Assert-Equal 'quote trailing slash' '"C:\dir with space\\"' (Quote-Arg 'C:\dir with space\')
  Assert-Equal 'env escape' '"a\"b\$c\\d"' (ConvertTo-EnvValue 'a"b$c\d')
  Assert-Equal 'ipv4 yes' ([string]$true) ([string](Test-IPv4 '203.0.113.10'))
  Assert-Equal 'ipv4 no' ([string]$false) ([string](Test-IPv4 '203.0.113.999'))
  Assert-Equal 'ipv4 shorthand no' ([string]$false) ([string](Test-IPv4 '1'))
  Assert-Equal 'hostname yes' ([string]$true) ([string](Test-ServerName 'node-spb-1'))
  Assert-Equal 'hostname no' ([string]$false) ([string](Test-ServerName '-node'))
  Assert-Equal 'key yes' ([string]$true) ([string](Test-PublicKey 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample user@host'))
  Assert-Equal 'key no' ([string]$false) ([string](Test-PublicKey 'not-a-key'))
  $keyObject = New-KeyObjectFromText 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample user@host'
  Assert-Equal 'key object' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample user@host' $keyObject.Line
  Assert-Equal 'key object has no file' ([string]$null) ([string]$keyObject.SourceFile)
  $password = New-RandomPassword 16
  Assert-Equal 'password length' '16' ([string]$password.Length)
  Assert-Equal 'password charset' ([string]$true) ([string]($password -cmatch '^[A-Za-z0-9]+$'))

  $sampleEnv = "ROOT_PASSWORD=test`nUSER_NAME=deploy`nSSH_PUB=`"ssh-ed25519 AAAA test`"`n"
  $payload = Build-Payload -EnvText $sampleEnv
  Assert-Equal 'payload shebang' ([string]$true) ([string]$payload.StartsWith('#!/usr/bin/env bash' + "`n"))
  Assert-Equal 'payload env' ([string]$true) ([string]$payload.Contains('ROOT_PASSWORD=test'))
  Assert-Equal 'payload setup marker' ([string]$true) ([string]$payload.Contains('MG_SETUP_EOF'))
  Assert-Equal 'payload check marker' ([string]$true) ([string]$payload.Contains('MG_CHECK_EOF'))
  Assert-Equal 'payload lf only' ([string]$false) ([string]$payload.Contains("`r"))
  $postKeyScript = Build-PostKeyScript
  Assert-Equal 'post-key script' ([string]$true) ([string]$postKeyScript.Contains('MG_PANEL_KEY=installed'))
  Assert-Equal 'post-key lf only' ([string]$false) ([string]$postKeyScript.Contains("`r"))
  $payloadPath = Join-Path $env:TEMP 'mistgate-payload-selftest.sh'
  [IO.File]::WriteAllText($payloadPath, $payload, $script:Utf8NoBom)
  Write-Host "  payload: $payloadPath"
  $postKeyPath = Join-Path $env:TEMP 'mistgate-postkey-selftest.sh'
  [IO.File]::WriteAllText($postKeyPath, $postKeyScript, $script:Utf8NoBom)
  Write-Host "  post-key: $postKeyPath"

  $processCode = Invoke-Logged -Exe $env:ComSpec -Arguments '/d /c "echo mg-selftest"' -Quiet
  Assert-Equal 'process exit' '0' ([string]$processCode)
  Assert-Equal 'process stdout' ([string]$true) ([string]($script:LastOutput -contains 'mg-selftest'))
  $null = Invoke-Logged -Exe $env:ComSpec -Arguments '/d /c findstr .' -StdIn "mg-stdin`n" -Quiet
  Assert-Equal 'process stdin' ([string]$true) ([string]($script:LastOutput -contains 'mg-stdin'))
  $null = Invoke-Logged -Exe $env:ComSpec -Arguments '/d /c "echo mg-stderr 1>&2"' -Quiet
  Assert-Equal 'process stderr' ([string]$true) ([string](($script:LastOutput -join "`n") -match 'mg-stderr'))
  $null = Invoke-Logged -Exe $env:ComSpec `
    -Arguments '/d /c "echo MG_READY & findstr ."' `
    -StdIn '' -WaitMarker 'MG_READY' -OnMarker { 'hello' } -KeepStdinOpen -Quiet
  Assert-Equal 'marker flow' ([string]$true) ([string](($script:LastOutput -join "`n") -match 'hello'))

  if ($script:SelfTestFailures -gt 0) {
    Write-Host ("Self-test failed: {0}" -f $script:SelfTestFailures) -ForegroundColor Red
    return 1
  }
  Write-Host 'Self-test passed.' -ForegroundColor Green
  return 0
}

if ($script:SelfTest) {
  exit (Invoke-SelfTest)
}

$exitCode = 0
try {
  $exitCode = Invoke-Main
} catch {
  Write-Log ERROR $_.Exception.Message
  if ($_.ScriptStackTrace) { Add-LogLine $_.ScriptStackTrace }
  Show-Recovery
  $exitCode = 1
}
exit $exitCode
