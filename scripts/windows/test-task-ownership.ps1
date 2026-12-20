#requires -Version 5.1
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath
    if ($LASTEXITCODE -ne 0) { throw 'Windows PowerShell 5.1 task ownership checks failed.' }
    return
}

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'run-desktop.ps1') -LoadHelpers

function Assert-Condition([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Rejected([scriptblock]$Operation, [string]$Message) {
    $rejected = $false
    try { & $Operation | Out-Null }
    catch { $rejected = $true }
    Assert-Condition $rejected $Message
}

$sid = Get-PhoneBridgeUserSid
$currentAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$shortUserName = ($currentAccount -split '\\')[-1]
$powershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$conhostPath = Get-PhoneBridgeConhostPath
$projectRoot = 'C:\Users\example\.phonebridge\app\versions\0.9.3\bundle-c221c9ea67de'
$launcherPath = Join-Path $projectRoot 'scripts\windows\run-desktop.ps1'
$configPath = 'C:\Users\example\.phonebridge\desktop.json'
$expectedArgs = Get-PhoneBridgeTaskArguments $launcherPath $configPath
$validDescription = "PhoneBridge Desktop managed task v1; owner=$sid"

$config = [pscustomobject]@{
    schema = 'phonebridge-desktop-v1'
    ownerSid = $sid
    projectRoot = $projectRoot
    nodePath = Join-Path $projectRoot 'runtime\node.exe'
    hostAddress = '192.168.1.20'
    port = 8767
    launcherPath = $launcherPath
    powershellPath = $powershellPath
}

function New-MockTask(
    [string]$Execute = $powershellPath,
    [string]$Arguments = $expectedArgs,
    [string]$WorkingDirectory = $projectRoot,
    [string]$Description = $validDescription,
    [string]$UserId = $sid,
    $RunLevel = 'Limited',
    $LogonType = 'Interactive',
    $Actions = $null
) {
    if ($null -eq $Actions) {
        $Actions = @(
            [pscustomobject]@{
                Execute = $Execute
                Arguments = $Arguments
                WorkingDirectory = $WorkingDirectory
            }
        )
    }
    return [pscustomobject]@{
        TaskName = 'PhoneBridge Desktop'
        TaskPath = '\'
        Description = $Description
        Principal = [pscustomobject]@{
            UserId = $UserId
            RunLevel = $RunLevel
            LogonType = $LogonType
        }
        Actions = $Actions
    }
}

# 1. Direct powershell.exe execution (in-memory CIM ScheduledTask and custom mock).
$cimDirectTask = New-ScheduledTask `
    -Action (New-ScheduledTaskAction -Execute $powershellPath -Argument $expectedArgs -WorkingDirectory $projectRoot) `
    -Principal (New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited) `
    -Description $validDescription
Assert-PhoneBridgeTaskOwnership $cimDirectTask $config $configPath
Assert-PhoneBridgeTaskOwnership (New-MockTask -RunLevel '0' -LogonType '3') $config $configPath

# 2. Legitimate conhost.exe --headless wrapper (unquoted and quoted powershellPath),
# including both SID and Windows account names (DOMAIN\user and bare username).
$conhostUnquotedArgs = "--headless $powershellPath $expectedArgs"
$conhostQuotedArgs = "--headless `"$powershellPath`" $expectedArgs"

$cimConhostTask = New-ScheduledTask `
    -Action (New-ScheduledTaskAction -Execute $conhostPath -Argument $conhostUnquotedArgs -WorkingDirectory $projectRoot) `
    -Principal (New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited) `
    -Description $validDescription
Assert-PhoneBridgeTaskOwnership $cimConhostTask $config $configPath
Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -UserId $currentAccount) $config $configPath
Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -UserId $shortUserName) $config $configPath
Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostQuotedArgs) $config $configPath
Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath.ToUpperInvariant() -Arguments $conhostQuotedArgs) $config $configPath

# If powershellPath contains spaces, only the quoted conhost form is unambiguous.
$spacedConfig = $config.PSObject.Copy()
$spacedConfig.powershellPath = 'C:\Program Files\PowerShell\7\pwsh.exe'
Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments "--headless `"$($spacedConfig.powershellPath)`" $expectedArgs") $spacedConfig $configPath
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments "--headless $($spacedConfig.powershellPath) $expectedArgs") $spacedConfig $configPath } 'Unquoted spaced powershellPath under conhost must be rejected.'

# 3. Foreign / tampered conhost.exe arguments must be rejected.
$badConhostArguments = @(
    '--headless cmd.exe /c whoami',
    "--headless $powershellPath -Command `"Start-Process calc`"",
    "--headless C:\Temp\powershell.exe $expectedArgs",
    "--headless `"C:\Temp\powershell.exe`" $expectedArgs",
    "--width 80 --headless $powershellPath $expectedArgs",
    "--headless --width 80 $powershellPath $expectedArgs",
    "--headless $powershellPath $expectedArgs -ExtraFlag",
    "--headless `"$powershellPath`" $expectedArgs -ExtraFlag",
    "--headless  $powershellPath $expectedArgs",
    "--HEADLESS $powershellPath $expectedArgs",
    "$powershellPath $expectedArgs",
    '--headless',
    ''
)
foreach ($badArgs in $badConhostArguments) {
    Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $badArgs) $config $configPath } "Foreign conhost arguments were accepted: $badArgs"
}
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $powershellPath -Arguments $conhostUnquotedArgs) $config $configPath } 'Direct powershell.exe with conhost --headless arguments must be rejected.'

# 4. Non-canonical or foreign executables must be rejected.
$badExecutables = @(
    'conhost.exe',
    'C:\Temp\conhost.exe',
    (Join-Path $env:SystemRoot 'SysWOW64\conhost.exe'),
    (Join-Path $env:SystemRoot 'System32\..\System32\conhost.exe'),
    (Join-Path $env:SystemRoot 'System32\cmd.exe'),
    'powershell.exe',
    ''
)
foreach ($badExe in $badExecutables) {
    Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $badExe -Arguments $conhostUnquotedArgs) $config $configPath } "Foreign executable with conhost arguments was accepted: $badExe"
    Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $badExe -Arguments $expectedArgs) $config $configPath } "Foreign executable with direct arguments was accepted: $badExe"
}

# 5. Wrong launcher path, wrong config path, or wrong working directory must be rejected.
$wrongLauncherArgs = Get-PhoneBridgeTaskArguments 'C:\Temp\evil.ps1' $configPath
$wrongConfigArgs = Get-PhoneBridgeTaskArguments $launcherPath 'C:\Temp\other-desktop.json'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $powershellPath -Arguments $wrongLauncherArgs) $config $configPath } 'Wrong launcher path (direct) was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments "--headless $powershellPath $wrongLauncherArgs") $config $configPath } 'Wrong launcher path (conhost) was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments "--headless $powershellPath $wrongConfigArgs") $config $configPath } 'Wrong config path (conhost) was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $powershellPath -Arguments $expectedArgs -WorkingDirectory 'C:\Temp') $config $configPath } 'Wrong working directory (direct) was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -WorkingDirectory 'C:\Temp') $config $configPath } 'Wrong working directory (conhost) was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -WorkingDirectory '') $config $configPath } 'Empty working directory (conhost) was accepted.'

# 6. Wrong user, privilege, description, config, or action count must be rejected.
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -Description 'Foreign task') $config $configPath } 'Foreign description was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs) $null $configPath } 'Null config was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -UserId 'NT AUTHORITY\SYSTEM') $config $configPath } 'SYSTEM principal was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -UserId 'S-1-5-21-0-0-0-9999') $config $configPath } 'Foreign SID principal was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -RunLevel 'Highest') $config $configPath } 'Highest RunLevel was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -RunLevel '1') $config $configPath } 'Numeric Highest RunLevel was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -LogonType 'ServiceAccount') $config $configPath } 'ServiceAccount LogonType was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Execute $conhostPath -Arguments $conhostUnquotedArgs -LogonType 'Password') $config $configPath } 'Password LogonType was accepted.'
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Actions @()) $config $configPath } 'Zero-action task was accepted.'
$validConhostAction = [pscustomobject]@{ Execute = $conhostPath; Arguments = $conhostUnquotedArgs; WorkingDirectory = $projectRoot }
Assert-Rejected { Assert-PhoneBridgeTaskOwnership (New-MockTask -Actions @($validConhostAction, $validConhostAction)) $config $configPath } 'Multi-action task was accepted.'

# 7. Caller dry-run / mocked integration checks with an existing conhost --headless task.
$fixture = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('phonebridge-task-ownership-' + [Guid]::NewGuid().ToString('N'))))
$previousDesktopConfigEnv = [Environment]::GetEnvironmentVariable('PHONEBRIDGE_DESKTOP_CONFIG', 'Process')
try {
    New-Item -ItemType Directory -Path (Join-Path $fixture 'old-pkg\scripts\windows'), (Join-Path $fixture 'new-pkg\scripts\windows'), (Join-Path $fixture 'new-pkg\desktop'), (Join-Path $fixture 'new-pkg\bridge\dist') | Out-Null
    foreach ($file in @('run-desktop.ps1', 'atomic-config.ps1', 'install-desktop.ps1', 'uninstall-desktop.ps1', 'desktop-job.cs')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination (Join-Path $fixture "new-pkg\scripts\windows\$file")
    }
    foreach ($file in @('setup.ps1', 'setup-transaction.ps1', 'install-mcp-launcher.ps1', 'task-control.ps1')) {
        Copy-Item -LiteralPath (Join-Path $repoRoot "desktop\$file") -Destination (Join-Path $fixture "new-pkg\desktop\$file")
    }
    Set-Content -LiteralPath (Join-Path $fixture 'new-pkg\bridge\dist\supervisor-cli.js') -Value '// dry-run fixture' -Encoding UTF8

    $oldRoot = Join-Path $fixture 'old-pkg'
    $newRoot = Join-Path $fixture 'new-pkg'
    $isolatedConfigPath = Join-Path $fixture 'desktop.json'
    $nodePath = (Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $oldLauncher = Join-Path $oldRoot 'scripts\windows\run-desktop.ps1'
    $isolatedConfig = [ordered]@{
        schema = 'phonebridge-desktop-v1'
        ownerSid = $sid
        projectRoot = $oldRoot
        nodePath = $nodePath
        hostAddress = '192.168.1.20'
        port = 8767
        launcherPath = $oldLauncher
        powershellPath = $powershellPath
    }
    [IO.File]::WriteAllText($isolatedConfigPath, ($isolatedConfig | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))

    $isolatedExpectedArgs = Get-PhoneBridgeTaskArguments $oldLauncher $isolatedConfigPath
    $mockState = @{
        Task = New-MockTask `
            -Execute $conhostPath `
            -Arguments "--headless $powershellPath $isolatedExpectedArgs" `
            -WorkingDirectory $oldRoot `
            -UserId $shortUserName
        Started = New-Object 'System.Collections.Generic.List[string]'
    }

    function Get-ScheduledTask {
        param([string]$TaskPath, [string]$TaskName)
        return @($mockState.Task)
    }
    function Start-ScheduledTask {
        param([string]$TaskName, [string]$TaskPath)
        $mockState.Started.Add("$TaskPath$TaskName")
    }
    function Register-ScheduledTask { throw 'Dry-run test must never register a live task.' }
    function Unregister-ScheduledTask { throw 'Dry-run test must never unregister a live task.' }
    function Stop-ScheduledTask { throw 'Dry-run test must never stop a live task.' }

    # desktop/setup.ps1 -ValidateOnly
    $env:PHONEBRIDGE_DESKTOP_CONFIG = $isolatedConfigPath
    $setupResult = & (Join-Path $newRoot 'desktop\setup.ps1') -PackageRoot $newRoot -ValidateOnly
    Assert-Condition ($setupResult.DryRun -and $setupResult.ExistingOwnedConfig -and $setupResult.ExistingOwnedTask) 'desktop/setup.ps1 -ValidateOnly did not accept existing conhost --headless task.'

    # scripts/windows/install-desktop.ps1 -ValidateOnly
    $installResult = & (Join-Path $newRoot 'scripts\windows\install-desktop.ps1') -ProjectRoot $newRoot -HostAddress '192.168.1.20' -Port 8767 -NodePath $nodePath -ConfigurationPath $isolatedConfigPath -ValidateOnly
    Assert-Condition ($installResult.ExistingOwnedTask -and $installResult.Configuration.projectRoot -eq $newRoot) 'install-desktop.ps1 -ValidateOnly did not accept existing conhost --headless task.'

    # scripts/windows/uninstall-desktop.ps1 -ValidateOnly
    $uninstallResult = & (Join-Path $newRoot 'scripts\windows\uninstall-desktop.ps1') -ConfigurationPath $isolatedConfigPath -ValidateOnly
    Assert-Condition ($uninstallResult.ExistingOwnedTask -and $uninstallResult.ConfigurationPath -eq $isolatedConfigPath) 'uninstall-desktop.ps1 -ValidateOnly did not accept existing conhost --headless task.'

    # desktop/task-control.ps1 (accepts conhost --headless task and preserves custom ConfigurationPath)
    & (Join-Path $newRoot 'desktop\task-control.ps1') -ConfigurationPath $isolatedConfigPath
    Assert-Condition ($LASTEXITCODE -eq 0 -and $mockState.Started.Count -eq 1 -and $mockState.Started[0] -eq '\PhoneBridge Desktop') 'desktop/task-control.ps1 did not start an owned conhost --headless task.'

    # desktop/task-control.ps1 must still reject a foreign conhost task without starting it.
    $mockState.Started.Clear()
    $mockState.Task = New-MockTask `
        -Execute $conhostPath `
        -Arguments '--headless cmd.exe /c whoami' `
        -WorkingDirectory $oldRoot `
        -UserId $shortUserName
    Assert-Rejected { & (Join-Path $newRoot 'desktop\task-control.ps1') -ConfigurationPath $isolatedConfigPath } 'desktop/task-control.ps1 accepted a foreign conhost task.'
    Assert-Condition ($mockState.Started.Count -eq 0) 'desktop/task-control.ps1 started a rejected foreign task.'
} finally {
    [Environment]::SetEnvironmentVariable('PHONEBRIDGE_DESKTOP_CONFIG', $previousDesktopConfigEnv, 'Process')
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $fixture.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($fixture) -notlike 'phonebridge-task-ownership-*') {
        throw 'Unsafe test cleanup target.'
    }
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}

Write-Output "PowerShell $($PSVersionTable.PSVersion): task ownership validation (direct, conhost --headless unquoted/quoted, foreign rejection, and caller dry-runs) passed. No live tasks or configuration changed."
