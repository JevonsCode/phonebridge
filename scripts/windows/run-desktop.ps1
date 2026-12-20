#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigurationPath = (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.phonebridge\desktop.json'),
    [switch]$ValidateOnly,
    [switch]$LoadHelpers
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PhoneBridgeUserSid {
    return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Get-PhoneBridgeTaskArguments([string]$LauncherPath, [string]$ConfigPath) {
    foreach ($path in @($LauncherPath, $ConfigPath)) {
        if ($path -match '["\r\n]') { throw 'Desktop paths must not contain quotes or line breaks.' }
    }
    return '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -ConfigurationPath "{1}"' -f $LauncherPath, $ConfigPath
}

function Assert-PhoneBridgeAddress([string]$Address, [int]$ListenPort) {
    $parsedAddress = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsedAddress) -or
        $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
        $parsedAddress.ToString() -cne $Address) {
        throw 'HostAddress must be a canonical private LAN or VPN IPv4 address.'
    }
    $ip = $parsedAddress.GetAddressBytes()
    $allowed = $ip[0] -eq 10 -or ($ip[0] -eq 172 -and $ip[1] -ge 16 -and $ip[1] -le 31) -or
        ($ip[0] -eq 192 -and $ip[1] -eq 168) -or ($ip[0] -eq 100 -and $ip[1] -ge 64 -and $ip[1] -le 127)
    if (-not $allowed -and -not ($env:PHONEBRIDGE_DESKTOP_TEST -eq '1' -and $Address -ceq '127.0.0.1')) {
        throw 'HostAddress must be a private LAN or VPN IPv4 address.'
    }
    if ($ListenPort -lt 1 -or $ListenPort -gt 65535) { throw 'Port must be between 1 and 65535.' }
    return $parsedAddress
}

function Read-PhoneBridgeDesktopConfiguration([string]$Path) {
    $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($field in @('schema', 'ownerSid', 'projectRoot', 'nodePath', 'hostAddress', 'port', 'launcherPath', 'powershellPath')) {
        if (-not ($config.PSObject.Properties.Name -contains $field)) { throw "Desktop configuration is missing '$field'." }
    }
    if ($config.schema -ne 'phonebridge-desktop-v1' -or $config.ownerSid -ne (Get-PhoneBridgeUserSid)) {
        throw 'Refusing desktop configuration not owned by the current PhoneBridge user.'
    }
    if ($config.port -isnot [int] -and $config.port -isnot [long]) { throw 'Desktop configuration port must be an integer.' }
    [void](Assert-PhoneBridgeAddress $config.hostAddress $config.port)
    foreach ($field in @('projectRoot', 'nodePath', 'launcherPath', 'powershellPath')) {
        if (-not [IO.Path]::IsPathRooted($config.$field) -or $config.$field -match '["\r\n]') {
            throw "Desktop configuration '$field' must be a safe absolute path."
        }
    }
    return $config
}

function Get-PhoneBridgeConhostPath {
    if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        throw 'SystemRoot environment variable is unavailable.'
    }
    return [IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32\conhost.exe'))
}

function Test-PhoneBridgeTaskAction($Action, $Config, [string]$ConfigPath) {
    if ($null -eq $Action -or $null -eq $Config -or [string]::IsNullOrWhiteSpace($ConfigPath)) { return $false }
    foreach ($property in @('Execute', 'Arguments', 'WorkingDirectory')) {
        if (-not ($Action.PSObject.Properties.Name -contains $property) -or $Action.$property -isnot [string]) {
            return $false
        }
    }
    foreach ($field in @('powershellPath', 'launcherPath', 'projectRoot')) {
        if (-not ($Config.PSObject.Properties.Name -contains $field) -or
            $Config.$field -isnot [string] -or
            [string]::IsNullOrWhiteSpace($Config.$field) -or
            -not [IO.Path]::IsPathRooted($Config.$field) -or
            $Config.$field -match '["\r\n]') {
            return $false
        }
    }
    if ($Action.WorkingDirectory -ne $Config.projectRoot) { return $false }
    $expectedArguments = Get-PhoneBridgeTaskArguments $Config.launcherPath $ConfigPath
    if ($Action.Execute -eq $Config.powershellPath -and $Action.Arguments -eq $expectedArguments) {
        return $true
    }
    $conhostPath = Get-PhoneBridgeConhostPath
    if ($Action.Execute -ne $conhostPath) { return $false }
    if (-not $Action.Arguments.StartsWith('--headless ', [StringComparison]::Ordinal)) { return $false }
    $wrappedArguments = $Action.Arguments.Substring('--headless '.Length)
    $allowedWrappedArguments = @(
        ('"{0}" {1}' -f $Config.powershellPath, $expectedArguments)
    )
    if ($Config.powershellPath -notmatch '\s') {
        $allowedWrappedArguments += ('{0} {1}' -f $Config.powershellPath, $expectedArguments)
    }
    return ($wrappedArguments -in $allowedWrappedArguments)
}

function Assert-PhoneBridgeTaskOwnership($Task, $Config, [string]$ConfigPath) {
    $sid = Get-PhoneBridgeUserSid
    if ($null -eq $Task -or $null -eq $Config -or $Task.Description -ne "PhoneBridge Desktop managed task v1; owner=$sid") {
        throw 'Refusing to overwrite or remove a foreign PhoneBridge Desktop scheduled task.'
    }
    $principalSid = $Task.Principal.UserId
    if ($principalSid -ne $sid) {
        try { $principalSid = ([Security.Principal.NTAccount]$principalSid).Translate([Security.Principal.SecurityIdentifier]).Value }
        catch { throw 'Cannot establish scheduled-task user ownership.' }
    }
    $actions = @($Task.Actions)
    if ($principalSid -ne $sid -or [string]$Task.Principal.RunLevel -notin @('Limited', '0') -or
        [string]$Task.Principal.LogonType -notin @('Interactive', '3') -or
        $actions.Count -ne 1 -or -not (Test-PhoneBridgeTaskAction $actions[0] $Config $ConfigPath)) {
        throw 'Refusing a scheduled task whose user, privilege, or launch action is not owned by PhoneBridge.'
    }
}

if ($LoadHelpers) { return }

$ConfigurationPath = [IO.Path]::GetFullPath($ConfigurationPath)
$config = Read-PhoneBridgeDesktopConfiguration $ConfigurationPath
$shortcutHelper = Join-Path $config.projectRoot 'desktop\shortcut.ps1'
if (-not $ValidateOnly -and -not $WhatIfPreference -and (Test-Path -LiteralPath $shortcutHelper -PathType Leaf)) {
    # An unpackaged scheduled-task process repairs Start-menu visibility after an MSIX Agent install.
    # Old developer checkouts have no helper; shortcut failures must not stop the paired service.
    try { & $shortcutHelper -PackageRoot $config.projectRoot -StartupRepair } catch { Write-Warning 'PhoneBridge could not repair its current-user shortcut.' }
}
$entryPoint = Join-Path $config.projectRoot 'bridge\dist\supervisor-cli.js'
$jobHelper = Join-Path $PSScriptRoot 'desktop-job.cs'
foreach ($file in @($config.nodePath, $entryPoint, $jobHelper)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing desktop runtime file: $file. Build bridge and reinstall the desktop task." }
}
$nodeVersion = & $config.nodePath -p 'process.versions.node'
if ($LASTEXITCODE -ne 0 -or [int]($nodeVersion -split '\.')[0] -lt 22) { throw 'PhoneBridge requires Node.js 22 or newer.' }
if ($ValidateOnly -or $WhatIfPreference) {
    [pscustomobject]@{ ConfigurationPath = $ConfigurationPath; NodePath = $config.nodePath; EntryPoint = $entryPoint; HostAddress = $config.hostAddress; Port = $config.port }
    return
}
if (-not $PSCmdlet.ShouldProcess("$($config.hostAddress):$($config.port)", 'Run PhoneBridge Supervisor as current user')) { return }

$mutex = New-Object Threading.Mutex($false, "Local\PhoneBridgeDesktop-$(Get-PhoneBridgeUserSid)")
$ownsMutex = $false
$job = $null
try {
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'PhoneBridge Desktop is already running for this user. Stop its scheduled task before launching another instance.' }
    # The supervisor validates the live address and binds the exact selected IP.
    # A preflight bind to the saved IP would prevent recovery after DHCP changes.

    if (-not ('PhoneBridge.Desktop.KillOnCloseJob' -as [type])) { Add-Type -Path $jobHelper }
    $job = New-Object PhoneBridge.Desktop.KillOnCloseJob

    $previousHost = [Environment]::GetEnvironmentVariable('PHONEBRIDGE_HOST', 'Process')
    $previousPort = [Environment]::GetEnvironmentVariable('PHONEBRIDGE_PORT', 'Process')
    $previousConfig = [Environment]::GetEnvironmentVariable('PHONEBRIDGE_DESKTOP_CONFIG', 'Process')
    try {
        $env:PHONEBRIDGE_HOST = [string]$config.hostAddress
        $env:PHONEBRIDGE_PORT = [string]$config.port
        $env:PHONEBRIDGE_DESKTOP_CONFIG = $ConfigurationPath
        Push-Location -LiteralPath $config.projectRoot
        try {
            # Keep ownership across crashes; Task Scheduler remains a fallback for wrapper failures.
            # A deliberate task stop kills this wrapper, including any pending retry.
            $retryDelaySeconds = 2
            while ($true) {
                $runDuration = [Diagnostics.Stopwatch]::StartNew()
                $supervisor = $null
                try {
                    $supervisor = $job.StartSupervisor($config.nodePath, $entryPoint, $config.projectRoot)
                    $supervisorExitCode = $supervisor.WaitForExit()
                } catch [PhoneBridge.Desktop.JobAssignmentException] {
                    # The native helper already terminated its suspended child. Fail closed.
                    throw
                } catch {
                    if ($null -ne $supervisor) { throw }
                    # A failed process launch is recoverable too; never log pairing data.
                    $supervisorExitCode = -1
                } finally {
                    if ($null -ne $supervisor) { $supervisor.Dispose() }
                    $runDuration.Stop()
                }
                if ($supervisorExitCode -eq 0) { break }
                if ($runDuration.Elapsed.TotalSeconds -ge 30) { $retryDelaySeconds = 2 }
                Write-Warning "PhoneBridge Supervisor exited ($supervisorExitCode); retrying in $retryDelaySeconds seconds."
                Start-Sleep -Seconds $retryDelaySeconds
                $retryDelaySeconds = [Math]::Min(30, $retryDelaySeconds * 2)
            }
        } finally { Pop-Location }
    } finally {
        [Environment]::SetEnvironmentVariable('PHONEBRIDGE_HOST', $previousHost, 'Process')
        [Environment]::SetEnvironmentVariable('PHONEBRIDGE_PORT', $previousPort, 'Process')
        [Environment]::SetEnvironmentVariable('PHONEBRIDGE_DESKTOP_CONFIG', $previousConfig, 'Process')
    }
    exit $supervisorExitCode
} finally {
    if ($null -ne $job) { $job.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
