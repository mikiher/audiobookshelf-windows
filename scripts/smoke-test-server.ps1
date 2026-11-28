# Start the packaged Windows server and confirm /healthcheck responds.
# A build that packaged client-react is a v3 server: starting without
# REACT_CLIENT_PATH must exit, and starting with it must respond on /healthcheck.
# A build without client-react is a v2 server: leave REACT_CLIENT_PATH unset
# and confirm /healthcheck responds.
param(
  [Parameter(Mandatory = $true)]
  [string]$Exe,
  [Parameter(Mandatory = $true)]
  [string]$ReactClient
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Exe)) {
  Write-Error "Server executable not found: $Exe"
  exit 1
}
$nextPackage = Join-Path $ReactClient 'node_modules\next\package.json'
$hasReactClient = Test-Path -LiteralPath $nextPackage

$Exe = (Resolve-Path -LiteralPath $Exe).Path
if ($hasReactClient) {
  $ReactClient = (Resolve-Path -LiteralPath $ReactClient).Path
}
$script:Processes = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'

function Stop-SmokeProcesses {
  foreach ($proc in $script:Processes) {
    if ($null -eq $proc) {
      continue
    }
    try {
      if (-not $proc.HasExited) {
        $proc.Kill()
      }
    } catch {
      # The process already exited.
    }
  }
}

function Stop-ClientProcess {
  param($Proc)
  if ($null -eq $Proc) {
    return
  }
  try {
    if (-not $Proc.HasExited) {
      $Proc.Kill()
    }
  } catch {
    # The process already exited.
  }
}

function Write-ProcessLog {
  param($Stdout, $Stderr)
  $chunks = @()
  foreach ($task in @($Stdout, $Stderr)) {
    if ($null -eq $task) {
      continue
    }
    if (-not $task.Wait(5000)) {
      continue
    }
    try { $chunks += $task.Result } catch { }
  }
  $text = ($chunks -join "`n")
  if ([string]::IsNullOrEmpty($text)) {
    return
  }
  $lines = $text -split "`r?`n"
  $start = 0
  if ($lines.Length -gt 120) {
    $start = $lines.Length - 120
  }
  for ($i = $start; $i -lt $lines.Length; $i++) {
    Write-Host $lines[$i]
  }
}

function New-SmokeStartInfo {
  param(
    [int]$Port,
    [string]$Config,
    [string]$Metadata
  )

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.WorkingDirectory = Split-Path -Parent $Exe
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.EnvironmentVariables['HOST'] = '127.0.0.1'
  $psi.EnvironmentVariables['PORT'] = "$Port"
  $psi.EnvironmentVariables['CONFIG_PATH'] = $Config
  $psi.EnvironmentVariables['METADATA_PATH'] = $Metadata
  if ($psi.EnvironmentVariables.ContainsKey('REACT_CLIENT_PATH')) {
    $psi.EnvironmentVariables.Remove('REACT_CLIENT_PATH')
  }
  if ($psi.EnvironmentVariables.ContainsKey('CLIENT')) {
    $psi.EnvironmentVariables.Remove('CLIENT')
  }
  return $psi
}

function Assert-MissingReactPath {
  $work = Join-Path ([System.IO.Path]::GetTempPath()) ("abs-smoke-" + [guid]::NewGuid().ToString('n'))
  $config = Join-Path $work 'config'
  $metadata = Join-Path $work 'metadata'
  New-Item -ItemType Directory -Path $config, $metadata -Force | Out-Null

  Write-Host '>>> Missing REACT_CLIENT_PATH'
  $psi = New-SmokeStartInfo -Port 18080 -Config $config -Metadata $metadata
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  if (-not $proc.Start()) {
    throw 'Missing REACT_CLIENT_PATH did not start'
  }
  $script:Processes.Add($proc)
  $stdout = $proc.StandardOutput.ReadToEndAsync()
  $stderr = $proc.StandardError.ReadToEndAsync()

  if (-not $proc.WaitForExit(20000)) {
    Stop-ClientProcess $proc
    Write-ProcessLog $stdout $stderr
    throw 'Server stayed up without REACT_CLIENT_PATH'
  }
  $stdout.Wait(5000) | Out-Null
  $stderr.Wait(5000) | Out-Null
  $text = ''
  try { $text = [string]$stdout.Result + [string]$stderr.Result } catch { }
  if ($proc.ExitCode -eq 0) {
    Write-Host $text
    throw 'Server exited 0 without REACT_CLIENT_PATH'
  }
  if ($text -notmatch 'REACT_CLIENT_PATH is required') {
    Write-Host $text
    throw 'Missing-path run did not report that REACT_CLIENT_PATH is required'
  }
  Write-Host 'Missing REACT_CLIENT_PATH ok'
}

function Assert-Healthcheck {
  param(
    [string]$Label,
    [int]$Port,
    [string]$ReactClientPath
  )

  $work = Join-Path ([System.IO.Path]::GetTempPath()) ("abs-smoke-" + [guid]::NewGuid().ToString('n'))
  $config = Join-Path $work 'config'
  $metadata = Join-Path $work 'metadata'
  New-Item -ItemType Directory -Path $config, $metadata -Force | Out-Null

  Write-Host ">>> $Label"
  $psi = New-SmokeStartInfo -Port $Port -Config $config -Metadata $metadata
  if ($ReactClientPath) {
    $psi.EnvironmentVariables['REACT_CLIENT_PATH'] = $ReactClientPath
  }

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  if (-not $proc.Start()) {
    throw "$Label did not start"
  }
  $script:Processes.Add($proc)
  $stdout = $proc.StandardOutput.ReadToEndAsync()
  $stderr = $proc.StandardError.ReadToEndAsync()

  $healthy = $false
  for ($attempt = 0; $attempt -lt 60; $attempt++) {
    if ($proc.HasExited) {
      Write-ProcessLog $stdout $stderr
      throw "$Label exited before /healthcheck responded"
    }
    try {
      $response = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/healthcheck" -UseBasicParsing -TimeoutSec 10
      if ($response.StatusCode -eq 200) {
        $healthy = $true
        break
      }
    } catch {
      # Server is still starting.
    }
    Start-Sleep -Seconds 2
  }

  if (-not $healthy) {
    Stop-ClientProcess $proc
    Write-ProcessLog $stdout $stderr
    throw "$Label did not respond to /healthcheck"
  }

  Stop-ClientProcess $proc
  Write-Host "$Label ok"
}

$failed = $false
try {
  if ($hasReactClient) {
    Assert-MissingReactPath
    Assert-Healthcheck -Label 'React client' -Port 18081 -ReactClientPath $ReactClient
  } else {
    Write-Host "React client runtime was not packaged ($nextPackage); checking the Vue client"
    Assert-Healthcheck -Label 'Vue client' -Port 18080
  }
  Write-Host 'Smoke test passed'
} catch {
  Write-Host $_.Exception.Message
  $failed = $true
} finally {
  Stop-SmokeProcesses
}

if ($failed) {
  exit 1
}
