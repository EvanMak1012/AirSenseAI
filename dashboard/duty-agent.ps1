$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$secretsFile = Join-Path $root "secrets.ps1"
$promptFile = Join-Path $root "ai-duty.txt"
$logFile = Join-Path $root "air-log.json"
$reviewFile = Join-Path $root "class-review.json"
$tipFile = Join-Path $root "class-tip.json"
$dutyFile = Join-Path $root "duty.json"
$ipFile = Join-Path $root "duty-ip.txt"
$forceFile = Join-Path $root "duty-force.txt"
$errorFile = Join-Path $root "duty-error.txt"
$defaultIp = "192.168.50.86"
$script:lastSampleAt = [datetime]::MinValue
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Read-JsonFile([string]$path) {
  if (-not (Test-Path $path)) { return $null }
  $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
  if (-not $raw.Trim()) { return $null }
  return ($raw | ConvertFrom-Json)
}

function Write-JsonFile([string]$path, $obj) {
  $text = $obj | ConvertTo-Json -Depth 6
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding $false))
}

function Read-Duty {
  return Read-JsonFile $dutyFile
}

function Save-Duty([hashtable]$patch) {
  $obj = Read-Duty
  if (-not $obj) { $obj = New-Object PSObject }
  foreach ($key in @($patch.Keys)) {
    $obj | Add-Member -NotePropertyName $key -NotePropertyValue $patch[$key] -Force
  }
  Write-JsonFile $dutyFile $obj
}

function Get-DeepSeekConfig {
  $DEEPSEEK_API_KEY = ""
  $DEEPSEEK_MODEL = "deepseek-v4-pro"
  if (Test-Path $secretsFile) { . $secretsFile }
  if ($env:DEEPSEEK_API_KEY) { $DEEPSEEK_API_KEY = $env:DEEPSEEK_API_KEY.Trim() }
  $model = ([string]$DEEPSEEK_MODEL).Trim()
  if (-not $model) { $model = "deepseek-v4-pro" }
  return @{ key = ([string]$DEEPSEEK_API_KEY).Trim(); model = $model }
}

function Get-ModelJson([hashtable]$payload, [string]$key) {
  $body = $payload | ConvertTo-Json -Depth 8
  $req = [System.Net.HttpWebRequest]::Create("https://api.deepseek.com/chat/completions")
  $req.Method = "POST"
  $req.ContentType = "application/json; charset=utf-8"
  $req.Timeout = 90000
  $req.ReadWriteTimeout = 90000
  $req.Headers.Add("Authorization", "Bearer $key")
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
  $req.ContentLength = $bytes.Length
  $out = $req.GetRequestStream()
  $out.Write($bytes, 0, $bytes.Length)
  $out.Close()
  $resp = $req.GetResponse()
  $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
  $raw = $reader.ReadToEnd()
  $reader.Close()
  $resp.Close()
  $outer = $raw | ConvertFrom-Json
  $trimmed = ([string]$outer.choices[0].message.content).Trim()
  if ($trimmed.StartsWith('```')) {
    $trimmed = $trimmed -replace '(?s)^```json\s*', '' -replace '(?s)^```\s*', '' -replace '(?s)\s*```$', ''
  }
  return ($trimmed | ConvertFrom-Json)
}

function Read-DeviceIp {
  if (Test-Path $ipFile) {
    $text = [System.IO.File]::ReadAllText($ipFile).Trim()
    if ($text) { return $text }
  }
  return $defaultIp
}

function Get-Band($value, [double]$warn, [double]$limit, [bool]$valid) {
  if (-not $valid -or $null -eq $value -or [string]$value -eq "") { return "wait" }
  $n = [double]$value
  if ($n -gt $limit) { return "bad" }
  if ($n -gt $warn) { return "mid" }
  return "ok"
}

function Get-Rank([string]$band) {
  switch ($band) {
    "bad" { return 3 }
    "mid" { return 2 }
    "wait" { return 1 }
    default { return 0 }
  }
}

function Get-Signature($row) {
  $airOk = $true
  $pmOk = $true
  if ($null -ne $row.air) { $airOk = ([int]$row.air -ne 0) }
  if ($null -ne $row.pmok) { $pmOk = ([int]$row.pmok -ne 0) }
  $co2 = Get-Band $row.co2 700 1000 $airOk
  $tvoc = Get-Band $row.tvoc 420 600 $airOk
  $hcho = Get-Band $row.hcho 70 100 $airOk
  $pm25 = Get-Band $row.pm25 24 35 $pmOk
  return "co2=$co2,tvoc=$tvoc,hcho=$hcho,pm25=$pm25"
}

function Split-Sig([string]$sig) {
  $map = @{}
  foreach ($part in ($sig -split ',')) {
    $kv = $part -split '=', 2
    if ($kv.Count -eq 2) { $map[$kv[0]] = $kv[1] }
  }
  return $map
}

function Get-Changes([string]$prev, [string]$next) {
  $left = Split-Sig $prev
  $right = Split-Sig $next
  $parts = New-Object System.Collections.Generic.List[string]
  foreach ($name in @("co2", "tvoc", "hcho", "pm25")) {
    $from = [string]$left[$name]
    $to = [string]$right[$name]
    if ($from -and $to -and $from -ne $to) { $parts.Add("${name}:${from}>${to}") }
  }
  return ($parts -join ",")
}

function Test-Worse([string]$changes) {
  if (-not $changes) { return $false }
  foreach ($part in ($changes -split ',')) {
    $match = [regex]::Match($part, ':(\w+)>(\w+)$')
    if (-not $match.Success) { continue }
    if ((Get-Rank $match.Groups[2].Value) -gt (Get-Rank $match.Groups[1].Value)) { return $true }
  }
  return $false
}

function Add-AirSample($row) {
  $now = Get-Date
  if (($now - $script:lastSampleAt).TotalSeconds -lt 60) { return }
  if ($null -eq $row.light -and $null -eq $row.co2) { return }
  $script:lastSampleAt = $now
  $items = @()
  if (Test-Path $logFile) {
    $raw = [System.IO.File]::ReadAllText($logFile, [System.Text.Encoding]::UTF8)
    if ($raw.Trim()) { $items = @($raw | ConvertFrom-Json) }
  }
  $cut = $now.AddHours(-4)
  $kept = New-Object System.Collections.Generic.List[object]
  foreach ($item in $items) {
    try {
      if ([datetime]::Parse([string]$item.t) -ge $cut) { [void]$kept.Add($item) }
    } catch {}
  }
  [void]$kept.Add([pscustomobject]@{
    t = $now.ToString("o")
    co2 = $row.co2; tvoc = $row.tvoc; hcho = $row.hcho
    pm1 = $row.pm1; pm25 = $row.pm25; pm10 = $row.pm10
    light = $row.light; air = $row.air; pmok = $row.pmok
  })
  $text = $kept | ConvertTo-Json -Depth 4
  if ($kept.Count -eq 1) { $text = "[$text]" }
  [System.IO.File]::WriteAllText($logFile, $text, (New-Object System.Text.UTF8Encoding $false))
}

function Get-TrendText {
  $items = @()
  if (Test-Path $logFile) {
    $raw = [System.IO.File]::ReadAllText($logFile, [System.Text.Encoding]::UTF8)
    if ($raw.Trim()) { $items = @($raw | ConvertFrom-Json) }
  }
  if ($items.Count -eq 0) { return "sample_count=0 span_minutes=0" }
  $first = $items[0]
  $last = $items[$items.Count - 1]
  $span = 0
  try { $span = [int](([datetime]::Parse([string]$last.t) - [datetime]::Parse([string]$first.t)).TotalMinutes) } catch {}
  return "sample_count=$($items.Count) span_minutes=$span co2_first=$($first.co2) co2_last=$($last.co2) pm25_first=$($first.pm25) pm25_last=$($last.pm25) tvoc_first=$($first.tvoc) tvoc_last=$($last.tvoc) hcho_first=$($first.hcho) hcho_last=$($last.hcho)"
}

function Test-Recent([string]$stamp, [double]$seconds) {
  if (-not $stamp) { return $false }
  try { return ((Get-Date) - [datetime]::Parse($stamp)).TotalSeconds -lt $seconds }
  catch { return $false }
}

function Invoke-DutyTick {
  $now = (Get-Date).ToString("o")
  $deviceIp = Read-DeviceIp
  $sensorJson = ""
  try {
    $sensorJson = (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:8765/api/live" -TimeoutSec 8).Content
  } catch {
    Save-Duty @{ status = "offline"; checkedAt = $now; reason = "offline" }
    return
  }
  $row = $null
  try { $row = $sensorJson | ConvertFrom-Json } catch {
    Save-Duty @{ status = "offline"; checkedAt = $now; reason = "offline" }
    return
  }
  if ($null -eq $row.light -and $null -eq $row.co2) {
    Save-Duty @{ status = "offline"; checkedAt = $now; reason = "offline" }
    return
  }
  Add-AirSample $row
  $sig = Get-Signature $row
  $duty = Read-Duty
  $prevSig = ""
  $lastAt = ""
  $lastErrorAt = ""
  if ($duty) {
    $prevSig = [string]$duty.signature
    $lastAt = [string]$duty.at
    $lastErrorAt = [string]$duty.lastErrorAt
  }
  $changes = ""
  if ($prevSig) { $changes = Get-Changes $prevSig $sig }
  $force = Test-Path $forceFile
  $worse = Test-Worse $changes
  $recent = Test-Recent $lastAt 180
  $due = -not (Test-Recent $lastAt (4 * 3600))
  $reason = "watch"
  $should = $false
  if (-not $prevSig) { $should = $true; $reason = "boot" }
  elseif ($force) { $should = $true; $reason = "force" }
  elseif ($changes -and ((-not $recent) -or $worse)) { $should = $true; $reason = "change" }
  elseif ($due -and -not $recent) { $should = $true; $reason = "refresh" }
  if (-not $should) {
    Save-Duty @{ status = "watching"; checkedAt = $now; signature = $prevSig }
    return
  }
  if ((Test-Recent $lastErrorAt 120) -and -not $force) {
    Save-Duty @{ status = "watching"; checkedAt = $now; changes = $changes; reason = "error" }
    return
  }
  if ($force) { Remove-Item $forceFile -Force -ErrorAction SilentlyContinue }
  Save-Duty @{ status = "thinking"; checkedAt = $now; changes = $changes; reason = $reason }
  $cfg = Get-DeepSeekConfig
  if (-not $cfg.key) {
    Save-Duty @{ status = "need_key"; checkedAt = (Get-Date).ToString("o"); reason = $reason }
    return
  }
  try {
    $parsed = Get-ModelJson @{
      model = $cfg.model
      temperature = 0.2
      response_format = @{ type = "json_object" }
      messages = @(
        @{ role = "system"; content = [System.IO.File]::ReadAllText($promptFile, [System.Text.Encoding]::UTF8) },
        @{ role = "user"; content = "reason=$reason`nchanges=$changes`ntrend=$(Get-TrendText)`ncurrent=$sensorJson" }
      )
    } $cfg.key
    $advice = @()
    $actions = @()
    if ($parsed.advice) { $advice = @($parsed.advice | Select-Object -First 4) }
    if ($parsed.actions) { $actions = @($parsed.actions | Select-Object -First 4) }
    $at = (Get-Date).ToString("o")
    $savedReview = [pscustomobject]@{
      at = $at
      verdict = [string]$parsed.verdict
      summary = [string]$parsed.summary
      advice = $advice
    }
    $savedTip = [pscustomobject]@{
      at = $at
      headline = [string]$parsed.headline
      actions = $actions
    }
    Write-JsonFile $reviewFile $savedReview
    Write-JsonFile $tipFile $savedTip
    Save-Duty @{
      status = "watching"
      at = $at
      checkedAt = $at
      signature = $sig
      changes = $changes
      reason = $reason
      verdict = [string]$parsed.verdict
      summary = [string]$parsed.summary
      advice = $advice
      headline = [string]$parsed.headline
      actions = $actions
      lastErrorAt = ""
    }
    if (Test-Path $errorFile) { Remove-Item $errorFile -Force }
  } catch {
    $failed = (Get-Date).ToString("o")
    Save-Duty @{ status = "watching"; checkedAt = $failed; lastErrorAt = $failed; reason = "error" }
    [System.IO.File]::WriteAllText($errorFile, $_.Exception.Message)
  }
}

while ($true) {
  try { Invoke-DutyTick } catch {
    try { [System.IO.File]::WriteAllText($errorFile, $_.Exception.Message) } catch {}
  }
  $until = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $until) {
    if (Test-Path $forceFile) { break }
    Start-Sleep -Seconds 2
  }
}
