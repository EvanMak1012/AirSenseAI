$ip = "192.168.50.86"
$script:lastLive = ""
$script:lastLiveAt = [datetime]::MinValue
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$secretsFile = Join-Path $root "secrets.ps1"
$promptFile = Join-Path $root "ai-prompt.txt"
$chatPromptFile = Join-Path $root "ai-chat-prompt.txt"
$logFile = Join-Path $root "air-log.json"
$tipFile = Join-Path $root "class-tip.json"
$tipScript = Join-Path $root "class-tip.ps1"
$reviewFile = Join-Path $root "class-review.json"
$reviewScript = Join-Path $root "class-review.ps1"
$script:lastSampleAt = [datetime]::MinValue
$script:tipBusy = $false
$script:tipPs = $null
$script:tipHandle = $null
$script:reviewBusy = $false
$script:reviewPs = $null
$script:reviewHandle = $null
$dutyFile = Join-Path $root "duty.json"
$dutyIpFile = Join-Path $root "duty-ip.txt"
$dutyForceFile = Join-Path $root "duty-force.txt"
$dutyScript = Join-Path $root "duty-agent.ps1"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:hkoCache = @{}
$script:hkoCacheAt = @{}
$script:placeCache = @{}
$script:placeCacheAt = @{}

function Read-Body($request) {
  $reader = New-Object System.IO.StreamReader($request.InputStream, [System.Text.Encoding]::UTF8)
  try { return $reader.ReadToEnd() } finally { $reader.Close() }
}

function Write-Bytes($ctx, $status, $type, $bytes) {
  $ctx.Response.StatusCode = $status
  $ctx.Response.ContentType = $type
  $ctx.Response.Headers.Add("Access-Control-Allow-Origin", "*")
  if ($bytes -and $bytes.Length -gt 0) {
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  }
}

function Write-Text($ctx, $status, $type, $text) {
  Write-Bytes $ctx $status $type ([System.Text.Encoding]::UTF8.GetBytes([string]$text))
}

function Write-JsonObj($ctx, $status, $obj) {
  Write-Text $ctx $status "application/json; charset=utf-8" ($obj | ConvertTo-Json -Depth 8 -Compress)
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

function Get-ThingSpeakKey {
  $header = Join-Path (Split-Path -Parent $root) "src\secrets.h"
  if (-not (Test-Path $header)) { return "" }
  $text = [System.IO.File]::ReadAllText($header)
  if ($text -match 'THINGSPEAK_KEY\s*=\s*"([^"]+)"') { return $Matches[1] }
  return ""
}

function Get-FieldWhole([string]$raw) {
  if (-not $raw) { return $null }
  $dot = $raw.IndexOf(".")
  $part = $(if ($dot -ge 0) { $raw.Substring(0, $dot) } else { $raw })
  $n = 0
  if ([int]::TryParse($part, [ref]$n)) { return $n }
  return $null
}

function Get-FieldFrac([string]$raw, [int]$width) {
  if (-not $raw) { return "" }
  $dot = $raw.IndexOf(".")
  if ($dot -lt 0) { return "" }
  $frac = $raw.Substring($dot + 1)
  if ($frac.Length -lt $width) { $frac = $frac.PadRight($width, [char]"0") }
  return $frac
}

function Get-FracInt([string]$frac, [int]$start, [int]$len) {
  if (-not $frac -or $frac.Length -lt ($start + $len)) { return $null }
  $n = 0
  if ([int]::TryParse($frac.Substring($start, $len), [ref]$n)) { return $n }
  return $null
}

function Convert-Feed($feed) {
  if (-not $feed) { return $null }
  $light = Get-FieldWhole ([string]$feed.field1)
  $tvoc = Get-FieldWhole ([string]$feed.field2)
  $hcho = Get-FieldWhole ([string]$feed.field3)
  $co2 = Get-FieldWhole ([string]$feed.field4)
  if ($null -eq $light -and $null -eq $co2) { return $null }
  $f1 = Get-FieldFrac ([string]$feed.field1) 6
  $f2 = Get-FieldFrac ([string]$feed.field2) 4
  $f3 = Get-FieldFrac ([string]$feed.field3) 6
  $f4 = Get-FieldFrac ([string]$feed.field4) 7
  $packed = [bool]$f1 -and [bool]$f2 -and [bool]$f3 -and [bool]$f4
  $pm1 = $(if ($packed) { Get-FracInt $f1 0 3 } else { $null })
  $pmok = $(if ($packed) { Get-FracInt $f1 3 1 } else { 0 })
  $rssiAbs = $(if ($packed) { Get-FracInt $f1 4 2 } else { $null })
  $pm25 = $(if ($packed) { Get-FracInt $f2 0 3 } else { $null })
  $air = $(if ($packed) { Get-FracInt $f2 3 1 } else { $(if ($null -ne $tvoc -and $null -ne $hcho -and $null -ne $co2) { 1 } else { 0 }) })
  $pm10 = $(if ($packed) { Get-FracInt $f3 0 3 } else { $null })
  $sats = $(if ($packed) { Get-FracInt $f3 3 2 } else { 0 })
  $fix = $(if ($packed) { Get-FracInt $f3 5 1 } else { 0 })
  $tempEnc = $(if ($packed) { Get-FracInt $f4 0 3 } else { $null })
  $hum = $(if ($packed) { Get-FracInt $f4 3 3 } else { $null })
  $dht = $(if ($packed) { Get-FracInt $f4 6 1 } else { 0 })
  $temp = $(if ($dht -eq 1 -and $null -ne $tempEnc) { $tempEnc - 100 } else { $null })
  if ($dht -ne 1) { $hum = $null }
  $rssi = $(if ($null -ne $rssiAbs -and $rssiAbs -gt 0) { -1 * $rssiAbs } else { "--" })
  $live = [ordered]@{
    light = $(if ($null -eq $light) { 0 } else { $light })
    tvoc = $(if ($null -eq $tvoc) { 0 } else { $tvoc })
    hcho = $(if ($null -eq $hcho) { 0 } else { $hcho })
    co2 = $(if ($null -eq $co2) { 0 } else { $co2 })
    pm1 = $(if ($null -eq $pm1) { 0 } else { $pm1 })
    pm25 = $(if ($null -eq $pm25) { 0 } else { $pm25 })
    pm10 = $(if ($null -eq $pm10) { 0 } else { $pm10 })
    air = $(if ($air -eq 1) { 1 } else { 0 })
    pmok = $(if ($pmok -eq 1) { 1 } else { 0 })
    temp = $temp
    hum = $hum
    dht = $(if ($dht -eq 1) { 1 } else { 0 })
    sats = $(if ($null -eq $sats) { 0 } else { $sats })
    fix = $(if ($fix -eq 1) { 1 } else { 0 })
    lat = $null
    lng = $null
    rssi = $rssi
    ip = "AirSense"
    ssid = "AirSense"
    updated = [string]$feed.created_at
  }
  $over = (($live.air -eq 1) -and ($live.tvoc -gt 600 -or $live.hcho -gt 100 -or $live.co2 -gt 1000)) -or (($live.pmok -eq 1) -and ($live.pm25 -gt 35))
  $warn = (($live.air -eq 1) -and ($live.tvoc -gt 420 -or $live.hcho -gt 70 -or $live.co2 -gt 700)) -or (($live.pmok -eq 1) -and ($live.pm25 -gt 24))
  if ($over) { $live.lamp = "RED" }
  elseif ((-not $live.air) -or (-not $live.pmok) -or $warn) { $live.lamp = "YELLOW" }
  else { $live.lamp = "GREEN" }
  return ($live | ConvertTo-Json -Compress)
}

function Get-ThingSpeakFeeds([int]$count) {
  $key = Get-ThingSpeakKey
  if (-not $key) { throw "missing key" }
  $url = "https://api.thingspeak.com/channels/3574694/feeds.json?api_key=$([uri]::EscapeDataString($key))&results=$count"
  $req = [System.Net.HttpWebRequest]::Create($url)
  $req.Method = "GET"
  $req.Timeout = 8000
  $req.ReadWriteTimeout = 8000
  $req.UserAgent = "AirsenceAI"
  $resp = $req.GetResponse()
  $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
  try { $text = $reader.ReadToEnd() } finally { $reader.Close(); $resp.Close() }
  $key = $null
  return ($text | ConvertFrom-Json)
}

function Get-LiveSensor([string]$deviceIp, [int]$timeoutSec = 3) {
  $body = Get-ThingSpeakFeeds 1
  $feeds = @($body.feeds)
  if ($feeds.Count -lt 1) { throw "empty feed" }
  $json = Convert-Feed $feeds[$feeds.Count - 1]
  if (-not $json) { throw "bad feed" }
  return $json
}

function Get-LiveHistory {
  $body = Get-ThingSpeakFeeds 30
  $rows = New-Object System.Collections.Generic.List[object]
  foreach ($feed in @($body.feeds)) {
    $json = Convert-Feed $feed
    if (-not $json) { continue }
    $row = $json | ConvertFrom-Json
    [void]$rows.Add([ordered]@{
      co2 = $(if ($row.air) { $row.co2 } else { 0 })
      hcho = $(if ($row.air) { $row.hcho } else { 0 })
      light = $row.light
      updated = $row.updated
    })
  }
  return ($rows | ConvertTo-Json -Compress)
}

function Get-SensorSnapshot([string]$deviceIp) {
  try { return Get-LiveSensor $deviceIp 3 } catch { return '{"ok":false}' }
}

function Get-HkoReport([string]$lang) {
  if ($lang -ne "tc" -and $lang -ne "sc" -and $lang -ne "en") { $lang = "tc" }
  $cachedAt = $script:hkoCacheAt[$lang]
  if ($script:hkoCache[$lang] -and $cachedAt -and (((Get-Date) - $cachedAt).TotalSeconds -lt 600)) {
    return $script:hkoCache[$lang]
  }
  $url = "https://data.weather.gov.hk/weatherAPI/opendata/weather.php?dataType=rhrread&lang=$lang"
  $req = [System.Net.HttpWebRequest]::Create($url)
  $req.Method = "GET"
  $req.Timeout = 8000
  $req.ReadWriteTimeout = 8000
  $req.UserAgent = "AirsenceAI"
  $resp = $req.GetResponse()
  $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
  try { $text = $reader.ReadToEnd() } finally { $reader.Close(); $resp.Close() }
  $script:hkoCache[$lang] = $text
  $script:hkoCacheAt[$lang] = Get-Date
  return $text
}

function Get-PlaceReport([string]$lat, [string]$lon, [string]$lang) {
  $latN = 0.0
  $lonN = 0.0
  if (-not [double]::TryParse($lat, [ref]$latN) -or -not [double]::TryParse($lon, [ref]$lonN)) {
    throw "bad coordinates"
  }
  if ($latN -lt -90 -or $latN -gt 90 -or $lonN -lt -180 -or $lonN -gt 180) { throw "bad coordinates" }
  if ($lang -ne "zh-Hant" -and $lang -ne "zh-Hans" -and $lang -ne "en") { $lang = "zh-Hant" }
  $key = ("{0:0.000},{1:0.000},{2}" -f $latN, $lonN, $lang)
  $cachedAt = $script:placeCacheAt[$key]
  if ($script:placeCache[$key] -and $cachedAt -and (((Get-Date) - $cachedAt).TotalSeconds -lt 600)) {
    return $script:placeCache[$key]
  }
  $url = "https://nominatim.openstreetmap.org/reverse?format=jsonv2&zoom=18&lat=$latN&lon=$lonN&accept-language=$lang"
  $req = [System.Net.HttpWebRequest]::Create($url)
  $req.Method = "GET"
  $req.Timeout = 8000
  $req.ReadWriteTimeout = 8000
  $req.UserAgent = "AirsenceAI classroom dashboard"
  $resp = $req.GetResponse()
  $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
  try { $text = $reader.ReadToEnd() } finally { $reader.Close(); $resp.Close() }
  $script:placeCache[$key] = $text
  $script:placeCacheAt[$key] = Get-Date
  return $text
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

function Get-Advice([string]$sensorJson, [string]$samplesJson, [string]$key, [string]$model) {
  $system = [System.IO.File]::ReadAllText($promptFile, [System.Text.Encoding]::UTF8)
  $parsed = Get-ModelJson @{
    model = $model
    temperature = 0.2
    response_format = @{ type = "json_object" }
    messages = @(
      @{ role = "system"; content = $system },
      @{ role = "user"; content = "current=$sensorJson`nsamples=$samplesJson" }
    )
  } $key
  $advice = @()
  if ($parsed.advice) { $advice = @($parsed.advice) }
  return @{ verdict = [string]$parsed.verdict; summary = [string]$parsed.summary; advice = $advice }
}

function Add-AirSample([string]$json) {
  try {
    $now = Get-Date
    if (($now - $script:lastSampleAt).TotalSeconds -lt 60) { return }
    $row = $json | ConvertFrom-Json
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
  } catch {}
}

function Read-ClassTip {
  if (-not (Test-Path $tipFile)) { return $null }
  $raw = [System.IO.File]::ReadAllText($tipFile, [System.Text.Encoding]::UTF8)
  if (-not $raw.Trim()) { return $null }
  return ($raw | ConvertFrom-Json)
}

function Test-TipDue {
  $tip = Read-ClassTip
  if (-not $tip -or -not $tip.at) { return $true }
  try { return ((Get-Date) - [datetime]::Parse([string]$tip.at)).TotalHours -ge 3 }
  catch { return $true }
}

function Update-TipJob {
  if ($script:tipHandle -and $script:tipHandle.IsCompleted) {
    try { $script:tipPs.EndInvoke($script:tipHandle) | Out-Null } catch {}
    try { $script:tipPs.Dispose() } catch {}
    $script:tipPs = $null
    $script:tipHandle = $null
    $script:tipBusy = $false
  }
}

function Start-ClassTip([string]$deviceIp) {
  Update-TipJob
  if ($script:tipBusy) { return $false }
  if (-not (Test-TipDue)) { return $false }
  $script:tipBusy = $true
  $errorFile = Join-Path $root "class-tip-error.txt"
  if ((Test-Path $errorFile) -and ((Get-Date) - (Get-Item $errorFile).LastWriteTime).TotalSeconds -lt 120) {
    $script:tipBusy = $false
    return $false
  }
  $ps = [powershell]::Create()
  $null = $ps.AddScript({
    param($file, $deviceIp)
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
    try {
      & $file -ip $deviceIp
    } catch {
      $note = Join-Path (Split-Path -Parent $file) "class-tip-error.txt"
      [System.IO.File]::WriteAllText($note, $_.Exception.Message)
      throw
    }
  }).AddArgument($tipScript).AddArgument($deviceIp)
  $script:tipPs = $ps
  $script:tipHandle = $ps.BeginInvoke()
  return $true
}

function Write-TipState($ctx) {
  Update-TipJob
  $tip = Read-ClassTip
  $pending = [bool]$script:tipBusy
  $due = (-not $pending) -and (Test-TipDue)
  if (-not $tip) {
    Write-JsonObj $ctx 200 @{ empty = $true; pending = $pending; due = $due }
    return
  }
  Write-JsonObj $ctx 200 @{
    at = [string]$tip.at
    headline = [string]$tip.headline
    actions = @($tip.actions)
    pending = $pending
    due = $due
  }
}

function Read-ClassReview {
  if (-not (Test-Path $reviewFile)) { return $null }
  $raw = [System.IO.File]::ReadAllText($reviewFile, [System.Text.Encoding]::UTF8)
  if (-not $raw.Trim()) { return $null }
  return ($raw | ConvertFrom-Json)
}

function Test-ReviewDue {
  $review = Read-ClassReview
  if (-not $review -or -not $review.at) { return $true }
  try { return ((Get-Date) - [datetime]::Parse([string]$review.at)).TotalHours -ge 4 }
  catch { return $true }
}

function Update-ReviewJob {
  if ($script:reviewHandle -and $script:reviewHandle.IsCompleted) {
    try { $script:reviewPs.EndInvoke($script:reviewHandle) | Out-Null } catch {}
    try { $script:reviewPs.Dispose() } catch {}
    $script:reviewPs = $null
    $script:reviewHandle = $null
    $script:reviewBusy = $false
  }
}

function Start-ClassReview([string]$deviceIp, [bool]$force) {
  Update-ReviewJob
  if ($script:reviewBusy) { return $false }
  if ((-not $force) -and (-not (Test-ReviewDue))) { return $false }
  $script:reviewBusy = $true
  $errorFile = Join-Path $root "class-review-error.txt"
  if ((-not $force) -and (Test-Path $errorFile) -and ((Get-Date) - (Get-Item $errorFile).LastWriteTime).TotalSeconds -lt 120) {
    $script:reviewBusy = $false
    return $false
  }
  $ps = [powershell]::Create()
  $null = $ps.AddScript({
    param($file, $deviceIp)
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
    try {
      & $file -ip $deviceIp
    } catch {
      $note = Join-Path (Split-Path -Parent $file) "class-review-error.txt"
      [System.IO.File]::WriteAllText($note, $_.Exception.Message)
      throw
    }
  }).AddArgument($reviewScript).AddArgument($deviceIp)
  $script:reviewPs = $ps
  $script:reviewHandle = $ps.BeginInvoke()
  return $true
}

function Write-ReviewState($ctx) {
  Update-ReviewJob
  $review = Read-ClassReview
  $pending = [bool]$script:reviewBusy
  $due = (-not $pending) -and (Test-ReviewDue)
  if (-not $review) {
    Write-JsonObj $ctx 200 @{ empty = $true; pending = $pending; due = $due }
    return
  }
  Write-JsonObj $ctx 200 @{
    at = [string]$review.at
    verdict = [string]$review.verdict
    summary = [string]$review.summary
    advice = @($review.advice)
    pending = $pending
    due = $due
  }
}

function Get-ChatReply([string]$sensorJson, [string]$samplesJson, [string]$historyJson, [string]$message, [string]$key, [string]$model) {
  $system = [System.IO.File]::ReadAllText($chatPromptFile, [System.Text.Encoding]::UTF8)
  $parsed = Get-ModelJson @{
    model = $model
    temperature = 0.4
    response_format = @{ type = "json_object" }
    messages = @(
      @{ role = "system"; content = $system },
      @{ role = "user"; content = "model_name=$model`ncurrent=$sensorJson`nsamples=$samplesJson`nhistory=$historyJson`nduty=$(Get-DutyBrief)`nquestion=$message" }
    )
  } $key
  return @{ reply = [string]$parsed.reply }
}

function Publish-DeviceIp([string]$deviceIp) {
  if (-not $deviceIp) { return }
  $now = $deviceIp.Trim()
  $prev = ""
  if (Test-Path $dutyIpFile) { $prev = [System.IO.File]::ReadAllText($dutyIpFile).Trim() }
  if ($prev -eq $now) { return }
  [System.IO.File]::WriteAllText($dutyIpFile, $now)
}

function Get-DutyBrief {
  if (-not (Test-Path $dutyFile)) { return "none" }
  try {
    $raw = [System.IO.File]::ReadAllText($dutyFile, [System.Text.Encoding]::UTF8)
    if (-not $raw.Trim()) { return "none" }
    $duty = $raw | ConvertFrom-Json
    return "verdict=$($duty.verdict); summary=$($duty.summary); headline=$($duty.headline); changes=$($duty.changes); reason=$($duty.reason); at=$($duty.at)"
  } catch { return "none" }
}

function Read-DutyObject {
  if (-not (Test-Path $dutyFile)) { return $null }
  $raw = [System.IO.File]::ReadAllText($dutyFile, [System.Text.Encoding]::UTF8)
  if (-not $raw.Trim()) { return $null }
  return ($raw | ConvertFrom-Json)
}

function Write-DutyState($ctx) {
  $duty = $null
  try { $duty = Read-DutyObject } catch {}
  $pending = (Test-Path $dutyForceFile)
  if ($duty -and [string]$duty.status -eq "thinking") { $pending = $true }
  $advice = @()
  $actions = @()
  if ($duty -and $duty.advice) { $advice = @($duty.advice) }
  if ($duty -and $duty.actions) { $actions = @($duty.actions) }
  if (-not $duty) {
    $review = $null
    $tip = $null
    try { $review = Read-ClassReview } catch {}
    try { $tip = Read-ClassTip } catch {}
    if ($review -and $review.advice) { $advice = @($review.advice) }
    if ($tip -and $tip.actions) { $actions = @($tip.actions) }
    Write-JsonObj $ctx 200 @{
      empty = $true
      pending = $pending
      status = "watching"
      verdict = $(if ($review) { [string]$review.verdict } else { "" })
      summary = $(if ($review) { [string]$review.summary } else { "" })
      advice = $advice
      at = $(if ($review) { [string]$review.at } else { "" })
      headline = $(if ($tip) { [string]$tip.headline } else { "" })
      actions = $actions
      changes = ""
      reason = ""
      checkedAt = ""
    }
    return
  }
  Write-JsonObj $ctx 200 @{
    pending = $pending
    status = [string]$duty.status
    verdict = [string]$duty.verdict
    summary = [string]$duty.summary
    advice = $advice
    at = [string]$duty.at
    headline = [string]$duty.headline
    actions = $actions
    changes = [string]$duty.changes
    reason = [string]$duty.reason
    checkedAt = [string]$duty.checkedAt
  }
}

function Request-Duty([bool]$force) {
  if ($force) { [System.IO.File]::WriteAllText($dutyForceFile, "1") }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:8765/")
$listener.Start()
Publish-DeviceIp $ip
$script:dutyPs = [powershell]::Create()
$null = $script:dutyPs.AddScript({
  param($file)
  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
  & $file
}).AddArgument($dutyScript)
$script:dutyHandle = $script:dutyPs.BeginInvoke()
Write-Output "READY http://127.0.0.1:8765/"
while ($listener.IsListening) {
  $ctx = $listener.GetContext()
  try {
    $path = $ctx.Request.Url.AbsolutePath
    if ($ctx.Request.HttpMethod -eq "OPTIONS") {
      $ctx.Response.Headers.Add("Access-Control-Allow-Origin", "*")
      $ctx.Response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
      $ctx.Response.Headers.Add("Access-Control-Allow-Headers", "Content-Type")
      $ctx.Response.StatusCode = 204
    } elseif ($path -eq "/api/place") {
      $plat = [string]$ctx.Request.QueryString["lat"]
      $plon = [string]$ctx.Request.QueryString["lon"]
      $plang = [string]$ctx.Request.QueryString["lang"]
      try {
        Write-Text $ctx 200 "application/json; charset=utf-8" (Get-PlaceReport $plat $plon $plang)
      } catch {
        Write-Text $ctx 400 "application/json; charset=utf-8" '{"ok":false}'
      }
    } elseif ($path -eq "/api/weather") {
      $wlang = [string]$ctx.Request.QueryString["lang"]
      try {
        Write-Text $ctx 200 "application/json; charset=utf-8" (Get-HkoReport $wlang)
      } catch {
        Write-Text $ctx 502 "application/json; charset=utf-8" '{"ok":false}'
      }
    } elseif ($path -eq "/api/live") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      $age = ((Get-Date) - $script:lastLiveAt).TotalSeconds
      if ($script:lastLive -and $age -lt 2) {
        Write-Text $ctx 200 "application/json; charset=utf-8" $script:lastLive
      } else {
        try {
          $json = Get-LiveSensor $ip 4
          $script:lastLive = $json
          $script:lastLiveAt = Get-Date
          Write-Text $ctx 200 "application/json; charset=utf-8" $json
        } catch {
          if ($script:lastLive -and $age -lt 30) {
            Write-Text $ctx 200 "application/json; charset=utf-8" $script:lastLive
          } else {
            Write-Text $ctx 502 "application/json; charset=utf-8" '{"ok":false}'
          }
        }
      }
    } elseif ($path -eq "/api/history") {
      try {
        Write-Text $ctx 200 "application/json; charset=utf-8" (Get-LiveHistory)
      } catch {
        Write-Text $ctx 502 "application/json; charset=utf-8" "[]"
      }
    } elseif ($path -eq "/api/duty" -and $ctx.Request.HttpMethod -eq "GET") {
      Write-DutyState $ctx
    } elseif ($path -eq "/api/duty" -and $ctx.Request.HttpMethod -eq "POST") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      Read-Body $ctx.Request | Out-Null
      Request-Duty ($ctx.Request.QueryString["force"] -eq "1")
      Write-DutyState $ctx
    } elseif ($path -eq "/api/ai" -and $ctx.Request.HttpMethod -eq "POST") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      $posted = Read-Body $ctx.Request
      $cfg = Get-DeepSeekConfig
      if (-not $cfg.key) {
        Write-JsonObj $ctx 400 @{ error = "missing_key" }
      } else {
        try {
          $samplesJson = "[]"
          if ($posted) {
            $postedObj = $posted | ConvertFrom-Json
            if ($postedObj.samples) { $samplesJson = ($postedObj.samples | ConvertTo-Json -Depth 6 -Compress) }
          }
          $sensorJson = Get-SensorSnapshot $ip
          $advice = Get-Advice $sensorJson $samplesJson $cfg.key $cfg.model
          Write-JsonObj $ctx 200 $advice
        } catch {
          Write-JsonObj $ctx 502 @{ error = $_.Exception.Message }
        }
      }
    } elseif ($path -eq "/api/chat" -and $ctx.Request.HttpMethod -eq "POST") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      $posted = Read-Body $ctx.Request
      $cfg = Get-DeepSeekConfig
      if (-not $cfg.key) {
        Write-JsonObj $ctx 400 @{ error = "missing_key" }
      } else {
        try {
          $samplesJson = "[]"
          $historyJson = "[]"
          $message = ""
          if ($posted) {
            $postedObj = $posted | ConvertFrom-Json
            if ($postedObj.samples) { $samplesJson = ($postedObj.samples | ConvertTo-Json -Depth 6 -Compress) }
            if ($postedObj.history) {
              $historyJson = (@($postedObj.history) | Select-Object -First 8 | ConvertTo-Json -Depth 5 -Compress)
              if ($historyJson.StartsWith('{')) { $historyJson = "[$historyJson]" }
            }
            if ($postedObj.message) { $message = [string]$postedObj.message }
          }
          if ($message.Length -gt 500) { $message = $message.Substring(0, 500) }
          $message = $message.Trim()
          if (-not $message) {
            Write-JsonObj $ctx 400 @{ error = "empty" }
          } else {
            $sensorJson = Get-SensorSnapshot $ip
            $reply = Get-ChatReply $sensorJson $samplesJson $historyJson $message $cfg.key $cfg.model
            Write-JsonObj $ctx 200 $reply
          }
        } catch {
          Write-JsonObj $ctx 502 @{ error = $_.Exception.Message }
        }
      }
    } elseif ($path -eq "/api/class-review" -and $ctx.Request.HttpMethod -eq "GET") {
      Write-ReviewState $ctx
    } elseif ($path -eq "/api/class-review" -and $ctx.Request.HttpMethod -eq "POST") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      Read-Body $ctx.Request | Out-Null
      Request-Duty ($ctx.Request.QueryString["force"] -eq "1")
      Write-ReviewState $ctx
    } elseif ($path -eq "/api/class-tip" -and $ctx.Request.HttpMethod -eq "GET") {
      Write-TipState $ctx
    } elseif ($path -eq "/api/class-tip" -and $ctx.Request.HttpMethod -eq "POST") {
      $q = $ctx.Request.QueryString["ip"]
      if ($q) { $ip = $q }
      Publish-DeviceIp $ip
      Read-Body $ctx.Request | Out-Null
      Write-TipState $ctx
    } elseif ($path -eq "/logo.png") {
      $file = Join-Path $root "logo.png"
      Write-Bytes $ctx 200 "image/png" ([System.IO.File]::ReadAllBytes($file))
    } else {
      $file = Join-Path $root "index.html"
      $ctx.Response.Headers.Add("Cache-Control", "no-cache")
      Write-Bytes $ctx 200 "text/html; charset=utf-8" ([System.IO.File]::ReadAllBytes($file))
    }
  } catch {
    try { Write-Text $ctx 500 "application/json; charset=utf-8" '{"error":"server"}' } catch {}
  } finally {
    try { $ctx.Response.Close() } catch {}
  }
}
