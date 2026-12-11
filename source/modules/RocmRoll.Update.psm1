#Requires -Version 5.1
<#
.SYNOPSIS
    RocmRoll.Update - Component-scoped update operations for 'instance update'.

.DESCRIPTION
    Update moves an instance forward; repair (RocmRoll.Repair) rebuilds an instance at the versions
    it already has. The two never share a code path: 'instance update' calls only this module
    (and the full install pipeline), 'instance repair' calls only RocmRoll.Repair.

    Update semantics per channel:
      - floating channels (preview, nightly, next, legacy, legacy-staging) install unpinned
        packages from a moving index, so update upgrades torch/torchvision/torchaudio (and the
        ROCm packages torch pins) to the newest builds on that index;
      - pinned channels (stable) install fixed direct URLs, so update only changes versions when
        the pins in channels.json change.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-UpdateEnvironment {
    <#
    .SYNOPSIS
        Updates the packaging tools (pip, setuptools, wheel) inside an existing environment.
        Installed packages are left alone; use 'instance repair --environment' to rebuild it.
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceName
    )

    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Config.psm1')      -Force -Global
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.State.psm1')       -Force -Global
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Environment.psm1') -Force -Global
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Logging.psm1')

    $cfg = Get-Config
    $state = Get-InstanceState -Name $InstanceName
    if (-not $state) { throw "ROCMROLL-UPDATE-001: Instance '$InstanceName' not found in state." }

    $pythonExe = Get-EnvironmentPython -Name $state.environment
    if (-not (Test-Path -LiteralPath $pythonExe)) {
        throw "ROCMROLL-UPDATE-002: Python environment '$($state.environment)' not found at $pythonExe. Run 'instance repair --name $InstanceName --environment' to rebuild it."
    }

    Write-LogInfo "Updating pip / setuptools / wheel for instance '$InstanceName'" -Comp 'RocmRoll.Update' -Op 'UpdateEnvironment' -Inst $InstanceName
    $env:PYTHONHOME                    = ''
    $env:PYTHONPATH                    = ''
    $env:PIP_CACHE_DIR                 = $cfg.PipCacheFolder
    $env:PIP_DISABLE_PIP_VERSION_CHECK = '1'
    $env:PIP_NO_INPUT                  = '1'
    $env:PIP_REQUIRE_VIRTUALENV        = 'false'
    $pipArgs = @('-m', 'pip', 'install', '--upgrade', '--cache-dir', $cfg.PipCacheFolder, 'pip', 'setuptools', 'wheel')
    $exitCode = Invoke-LoggedNativeCommand -FilePath $pythonExe -Arguments $pipArgs -Comp 'RocmRoll.Update' -Op 'UpdateEnvironment' -Inst $InstanceName
    if ($exitCode -ne 0) { throw "ROCMROLL-UPDATE-003: Failed to update pip/setuptools/wheel (exit $exitCode)" }
    Write-LogSuccess "Environment tooling updated for '$InstanceName'" -Comp 'RocmRoll.Update'
}

function Invoke-UpdateRocm {
    <#
    .SYNOPSIS
        Updates ROCm/PyTorch for an instance according to its channel (see module description).
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceName
    )

    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Config.psm1') -Force -Global
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.State.psm1')  -Force -Global
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Logging.psm1')
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Repair.psm1') -Force   # GPU state/chip resolvers only
    Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Rocm.psm1')   -Force

    $cfg = Get-Config
    $state = Get-InstanceState -Name $InstanceName
    if (-not $state) { throw "ROCMROLL-UPDATE-001: Instance '$InstanceName' not found in state." }

    $channelProperty = $state.PSObject.Properties['channel']
    $channel = if ($channelProperty -and $channelProperty.Value) { [string]$channelProperty.Value } else { 'stable' }
    $rocmProfile = Get-RocmProfileForChannel -Channel $channel

    $envState = Get-EnvironmentState -Name $state.environment
    $gpu = ConvertTo-StateHashtable -InputObject $(if ($envState) { $envState.gpu } else { $null })
    $runtimeVersion = Get-RepairRuntimeVersion -EnvironmentState $envState -Config $cfg

    $rocmIndex = Resolve-RepairRocmIndex -InstanceName $InstanceName -EnvironmentName $state.environment -PreRepairGpu $gpu
    $deviceChip = if ($rocmProfile.source -eq 'multiArch') {
        Resolve-RepairMultiArchChip -InstanceName $InstanceName -EnvironmentName $state.environment -PreRepairGpu $gpu
    } else { '' }

    Write-LogInfo "Updating ROCm/PyTorch for instance '$InstanceName' (channel: $channel)" -Comp 'RocmRoll.Update' -Op 'UpdateRocm' -Inst $InstanceName
    Invoke-InstallRocm -EnvironmentName $state.environment -RocmIndex $rocmIndex -DeviceChip $deviceChip `
        -RocmProfile $rocmProfile -Channel $channel -PythonVersion $runtimeVersion -Upgrade | Out-Null
    Write-LogSuccess "ROCm/PyTorch update complete for '$InstanceName'" -Comp 'RocmRoll.Update'
}

Export-ModuleMember -Function Invoke-UpdateEnvironment, Invoke-UpdateRocm
