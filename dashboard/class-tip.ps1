param([Parameter(Mandatory = $true)][string]$ip)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$secretsFile = Join-Path $root "secrets.ps1"
$promptFile = Join-Path $root "ai-class-tip.txt"
$logFile = Join-Path $root "air-log.json"
$tipFile = Join-Path $root "class-tip.json"
$errorFile = Join-Path $root "class-tip-error.txt"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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

$cfg = Get-DeepSeekConfig
if (-not $cfg.key) { throw "missing_key" }

$sensorJson = '{"ok":false}'
try {
  $sensorJson = (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:8765/api/live" -TimeoutSec 8).Content
} catch {}

$items = @()
if (Test-Path $logFile) {
  $rawLog = [System.IO.File]::ReadAllText($logFile, [System.Text.Encoding]::UTF8)
  if ($rawLog.Trim()) { $items = @($rawLog | ConvertFrom-Json) }
}
$picked = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $items.Count; $i += 10) { $picked.Add($items[$i]) }
if ($items.Count -gt 0) {
  $last = $items[$items.Count - 1]
  if ($picked.Count -eq 0 -or [string]$picked[$picked.Count - 1].t -ne [string]$last.t) { $picked.Add($last) }
}
$samplesJson = "[]"
if ($picked.Count -gt 0) {
  $samplesJson = ($picked | ConvertTo-Json -Depth 4 -Compress)
  if ($samplesJson.StartsWith('{')) { $samplesJson = "[$samplesJson]" }
}
$span = 0
if ($items.Count -ge 2) {
  $span = [int](([datetime]::Parse([string]$items[$items.Count - 1].t) - [datetime]::Parse([string]$items[0].t)).TotalMinutes)
}

$system = [System.IO.File]::ReadAllText($promptFile, [System.Text.Encoding]::UTF8)
$parsed = Get-ModelJson @{
  model = $cfg.model
  temperature = 0.3
  response_format = @{ type = "json_object" }
  messages = @(
    @{ role = "system"; content = $system },
    @{ role = "user"; content = "current=$sensorJson`nsamples=$samplesJson`nspan_minutes=$span`nsample_count=$($items.Count)" }
  )
} $cfg.key

$actions = @()
if ($parsed.actions) { $actions = @($parsed.actions | Select-Object -First 4) }
$saved = [pscustomobject]@{
  at = (Get-Date).ToString("o")
  headline = [string]$parsed.headline
  actions = $actions
}
[System.IO.File]::WriteAllText($tipFile, ($saved | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding $false))
if (Test-Path $errorFile) { Remove-Item $errorFile -Force }
