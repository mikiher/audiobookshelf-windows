# Start the packaged Windows server and confirm which client it serves.
# Releases that packaged the React runtime are checked twice. Releases that did
# not are checked once, with CLIENT=vue. Both runs that have the runtime set
# REACT_CLIENT_PATH. CLIENT selects the client, so the Vue run stays on Vue
# when that is no longer the server default. One GET / is both the readiness
# check and the assertion. /healthcheck stays unused.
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

function Start-ClientCase {
  param(
    [string]$Label,
    [int]$Port,
    [string]$Marker,
    [Parameter(Mandatory = $true)]
    [ValidateSet('vue', 'react')]
    [string]$Client
  )

  $work = Join-Path ([System.IO.Path]::GetTempPath()) ("abs-smoke-" + [guid]::NewGuid().ToString('n'))
  $config = Join-Path $work 'config'
  $metadata = Join-Path $work 'metadata'
  New-Item -ItemType Directory -Path $config, $metadata -Force | Out-Null

  Write-Host ">>> $Label"
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  # Config and metadata are absolute. REACT_CLIENT_PATH is the packaged runtime.
  # CLIENT selects which client is served.
  $psi.WorkingDirectory = Split-Path -Parent $Exe
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.EnvironmentVariables['HOST'] = '127.0.0.1'
  $psi.EnvironmentVariables['PORT'] = "$Port"
  $psi.EnvironmentVariables['CONFIG_PATH'] = $config
  $psi.EnvironmentVariables['METADATA_PATH'] = $metadata
  if ($hasReactClient) {
    $psi.EnvironmentVariables['REACT_CLIENT_PATH'] = $ReactClient
  } elseif ($psi.EnvironmentVariables.ContainsKey('REACT_CLIENT_PATH')) {
    $psi.EnvironmentVariables.Remove('REACT_CLIENT_PATH')
  }
  $psi.EnvironmentVariables['CLIENT'] = $Client

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  if (-not $proc.Start()) {
    throw "$Label did not start"
  }
  $script:Processes.Add($proc)
  $stdout = $proc.StandardOutput.ReadToEndAsync()
  $stderr = $proc.StandardError.ReadToEndAsync()

  $page = $null
  for ($attempt = 0; $attempt -lt 240; $attempt++) {
    if ($proc.HasExited) {
      Write-ProcessLog $stdout $stderr
      throw "$Label exited before it served a page"
    }
    $wrongPage = $null
    try {
      $response = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/" -UseBasicParsing -MaximumRedirection 5 -TimeoutSec 30
      $body = [string]$response.Content
      if ($body.Contains($Marker)) {
        $page = $body
        break
      }
      $wrongPage = $body
    } catch {
      Start-Sleep -Seconds 2
      continue
    }
    if ($null -ne $wrongPage) {
      Write-Host "$Label page did not contain $Marker"
      $preview = ($wrongPage -split "`r?`n" | Select-Object -First 40) -join "`n"
      Write-Host $preview
      Stop-ClientProcess $proc
      Write-ProcessLog $stdout $stderr
      throw "$Label served the wrong client"
    }
  }

  if ($null -eq $page) {
    Stop-ClientProcess $proc
    Write-ProcessLog $stdout $stderr
    throw "$Label did not serve $Marker"
  }

  if (-not $proc.HasExited) {
    $proc.Kill()
  }
  Write-Host "$Label ok"
}

$failed = $false
try {
  Start-ClientCase -Label 'Vue client' -Port 18080 -Marker '/_nuxt/' -Client vue
  if ($hasReactClient) {
    Start-ClientCase -Label 'React client' -Port 18081 -Marker '/_next/' -Client react
  } else {
    Write-Host "React client runtime was not packaged ($nextPackage); skipping the React client check"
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
