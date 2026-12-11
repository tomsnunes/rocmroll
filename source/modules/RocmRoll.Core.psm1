#Requires -Version 5.1
<#
.SYNOPSIS
    RocmRoll.Core - High-level install orchestration (full install pipeline).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Config.psm1')      -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Logging.psm1')     -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.UI.psm1')          -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Locking.psm1')     -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Download.psm1')    -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Runtime.psm1')     -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Environment.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Hardware.psm1')    -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Rocm.psm1')        -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.ComfyUI.psm1')     -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.ModelPaths.psm1')  -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.CustomNodes.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Packages.psm1')    -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Launcher.psm1')    -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.State.psm1')       -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Validation.psm1')  -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.ComfyDesktop.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Profiles.psm1')     -Global
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.ComfyPatch.psm1')  -Global

function Get-CachedGpuForInstall {
    param([string]$EnvironmentName)

    $envState = Get-EnvironmentState -Name $EnvironmentName
    $gpu = ConvertTo-StateHashtable -InputObject $(if ($envState) { $envState.gpu } else { $null })
    if ($gpu.ContainsKey('gfx') -and $gpu['gfx'] -and $gpu.ContainsKey('rocmIndex') -and $gpu['rocmIndex']) {
        return $gpu
    }

    $cfg = Get-Config
    if (-not (Test-Path $cfg.EnvStateFolder)) {
        return @{}
    }

    $stateFiles = Get-ChildItem -LiteralPath $cfg.EnvStateFolder -Filter 'environment-*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending

    foreach ($stateFile in $stateFiles) {
        $state = Read-StateFile -Path $stateFile.FullName
        $gpu = ConvertTo-StateHashtable -InputObject $(if ($state) { $state.gpu } else { $null })
        if ($gpu.ContainsKey('gfx') -and $gpu['gfx'] -and $gpu.ContainsKey('rocmIndex') -and $gpu['rocmIndex']) {
            return $gpu
        }
    }

    return @{}
}

function Invoke-FullInstall {
    param(
        [string]$InstanceName,
        [string]$Channel          = 'stable',
        [string]$PythonVersion    = '3.12.10',
        [string]$GfxOverride      = '',
        [string]$ProfileName      = '',
        [string]$PackageProfile   = '',
        [string]$CustomNodeSet    = '',
        [switch]$Force,
        [switch]$SharedWorkflows,
        [switch]$IsUpdate,
        [switch]$Upgrade
    )

    $cfg = Get-Config
    $now = (Get-Date).ToString('yyyy-MM-dd_HHmmss')

    # Logging setup
    $logPrefix = Join-Path $cfg.LogsInstallFolder "${now}_${InstanceName}_install"
    Initialize-Logging -Level 'INFO' -LogFile "$logPrefix.log" -JsonlFile "$logPrefix.jsonl"
    Initialize-UI -TotalSteps 10

    # Channel manifest (resolve removed-channel aliases from old instance state first)
    $Channel         = Resolve-ChannelName -Channel $Channel
    $channelManifest = Get-Content (Join-Path $cfg.ManifestsFolder 'channels.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $channelCfg      = $channelManifest.$Channel
    if (-not $channelCfg) { throw "Unknown channel '$Channel'" }

    $envName = "$InstanceName-py$($PythonVersion.Split('.')[0])$($PythonVersion.Split('.')[1])"

    # Capture any existing ComfyUI Desktop registration ID before overwriting state
    $priorState        = Get-InstanceState -Name $InstanceName
    $existingDesktopId = if ($priorState -and $priorState.PSObject.Properties['comfyDesktopId']) { [string]$priorState.comfyDesktopId } else { '' }

    # Package profile: explicit request > profile recorded for this instance > default.
    # Validated up front so a typo fails before anything is downloaded or built.
    if (-not $PackageProfile) {
        $recorded = if ($priorState -and $priorState.PSObject.Properties['packageProfile']) { [string]$priorState.packageProfile } else { '' }
        $PackageProfile = if ($recorded) { $recorded } else { Get-DefaultPackageProfileName }
    }
    Assert-PackageProfileName -ProfileName $PackageProfile

    # Custom node set: explicit request > set recorded for this instance > 'default'.
    if (-not $CustomNodeSet) {
        $recordedSet = if ($priorState -and $priorState.PSObject.Properties['customNodeSet']) { [string]$priorState.customNodeSet } else { '' }
        $CustomNodeSet = if ($recordedSet) { $recordedSet } else { 'default' }
    }
    $CustomNodeSet = $CustomNodeSet.ToLowerInvariant()
    Assert-CustomNodeSet -CustomNodeSet $CustomNodeSet

    Invoke-WithLock -LockName "instance-$InstanceName" -Force:$Force -ScriptBlock {

        # Step 1 - Platform check
        Write-Step "Checking platform"
        Initialize-FolderStructure
        Write-StepOk "Folder structure ready"

        # Step 2 - Cache
        Write-Step "Preparing cache"
        Write-StepOk "Cache directories ready"

        # Step 3 - Python runtime
        Write-Step "Resolving Python runtime $PythonVersion"
        Invoke-CreatePythonRuntime -Version $PythonVersion -Force:$Force | Out-Null
        Write-StepOk "Runtime ready: $(Join-Path $cfg.RuntimesFolder "python-$PythonVersion")"

        # Step 4 - Python environment
        Write-Step "Creating Python environment"
        Invoke-CreateEnvironment -Name $envName -RuntimeVersion $PythonVersion -Force:$Force | Out-Null
        Write-StepOk "Environment ready: $envName"

        # Step 5 - GPU detection
        Write-Step "Detecting AMD GPU"
        $gpu = Invoke-GpuDetect -PythonExe (Get-EnvironmentPython -Name $envName) -GfxOverride $GfxOverride -Quiet
        if ((-not $gpu.detected) -or (-not $gpu.gfx) -or (-not $gpu.rocmIndex)) {
            $cachedGpu = Get-CachedGpuForInstall -EnvironmentName $envName

            if ($cachedGpu.ContainsKey('gfx') -and $cachedGpu['gfx'] -and
                $cachedGpu.ContainsKey('rocmIndex') -and $cachedGpu['rocmIndex']) {
                $cachedName = if ($cachedGpu.ContainsKey('name') -and $cachedGpu['name']) { $cachedGpu['name'] } else { "Cached AMD GPU" }
                $cachedArchitecture = if ($cachedGpu.ContainsKey('architectureName') -and $cachedGpu['architectureName']) { $cachedGpu['architectureName'] } else { "Unknown" }
                $cachedRequiresPreRelease = $false
                if ($cachedGpu.ContainsKey('requiresPreRelease')) {
                    $cachedRequiresPreRelease = [bool]$cachedGpu['requiresPreRelease']
                }

                Write-StepWarn "Live GPU detection unavailable; using cached GPU: $cachedName / $($cachedGpu['gfx']) / $cachedArchitecture"
                $cachedChip = if ($cachedGpu.ContainsKey('multiArchChip')) { $cachedGpu['multiArchChip'] } else { $null }
                $gpu = [pscustomobject]@{
                    detected           = $true
                    supported          = $true
                    name               = $cachedName
                    vendor             = 'AMD'
                    architecture       = $cachedArchitecture
                    gfx                = $cachedGpu['gfx']
                    rocmIndex          = $cachedGpu['rocmIndex']
                    multiArchChip      = $cachedChip
                    requiresPreRelease = $cachedRequiresPreRelease
                    detectionMethod    = 'state'
                }
            } else {
                throw "ROCMROLL-GPU-005: No AMD GPU detected. Use --gfx to override."
            }
        }
        Write-StepOk "GPU: $($gpu.name) / $($gpu.gfx) / $($gpu.architecture)"
        Write-StepInfo "ROCm index: $($gpu.rocmIndex)"

        # Manifest-driven channel switching. Family entries in
        # rocm-architectures.json can opt out of specific channel sources:
        #   stableSupported=false    -> no official AMD stable release wheels
        #                               (RDNA 1/2); reroute stable to preview.
        #   multiArchSupported=false -> AMD does not publish multi-arch Windows
        #                               wheels for this family yet (gfx94X,
        #                               gfx950); reroute multiArch channels to
        #                               the per-family legacy-staging index.
        $archEntry = $null
        if ($gpu.gfx) {
            $archManifestTable = Get-ArchitectureManifest
            $archProperty = $archManifestTable.PSObject.Properties[$gpu.gfx]
            if ($archProperty) { $archEntry = $archProperty.Value }
        }
        $stableSupported = $true
        $multiArchSupported = $true
        if ($archEntry) {
            if ($archEntry.PSObject.Properties['stableSupported']) { $stableSupported = [bool]$archEntry.stableSupported }
            if ($archEntry.PSObject.Properties['multiArchSupported']) { $multiArchSupported = [bool]$archEntry.multiArchSupported }
        }

        if ($Channel -eq 'stable' -and -not $stableSupported) {
            Write-StepWarn "GPU family $($gpu.gfx) is not supported by the AMD stable release wheels."
            Write-StepInfo "Automatically selecting channel 'preview' (AMD whl-multi-arch index)."
            $Channel    = 'preview'
            $channelCfg = $channelManifest.$Channel
        }

        if ($channelCfg.rocm.source -eq 'multiArch' -and -not $multiArchSupported) {
            Write-StepWarn "GPU family $($gpu.gfx) is not yet published on the AMD multi-arch index."
            Write-StepInfo "Automatically selecting channel 'legacy-staging' (per-family v2-staging index)."
            $Channel    = 'legacy-staging'
            $channelCfg = $channelManifest.$Channel
        }

        # Update environment state with GPU info
        $envState = Get-EnvironmentState -Name $envName
        Set-EnvironmentState -Name $envName -Path $envState.path -RuntimeVersion $PythonVersion `
            -Status 'installing' -Gpu @{
                name              = $gpu.name
                gfx               = $gpu.gfx
                rocmIndex         = $gpu.rocmIndex
                multiArchChip     = $gpu.multiArchChip
                architectureName  = $gpu.architecture
                requiresPreRelease= $gpu.requiresPreRelease
            }

        # Step 6 - ROCm/PyTorch
        Write-Step "Installing ROCm/PyTorch"
        if ($channelCfg.rocm.source -eq 'multiArch') {
            Write-StepInfo "Chip: $($gpu.multiArchChip)"
        } elseif ($channelCfg.rocm.source -eq 'index') {
            Write-StepInfo "Index: $($gpu.rocmIndex)"
        } else {
            Write-StepInfo "Source: AMD ROCm $($channelCfg.rocm.version) direct URLs"
        }
        Invoke-InstallRocm -EnvironmentName $envName -RocmIndex $gpu.rocmIndex -DeviceChip $gpu.multiArchChip `
            -RocmProfile $channelCfg.rocm -Channel $Channel -PythonVersion $PythonVersion -Upgrade:$Upgrade
        Write-StepOk "torch installed and validated"

        # Step 7 - ComfyUI
        Write-Step "Downloading ComfyUI"
        $cloneResult = Invoke-CloneComfyUIInstance -InstanceName $InstanceName `
            -Repo $channelCfg.comfyui.repo -Ref $channelCfg.comfyui.ref -Force:$Force
        Invoke-InstallComfyDeps -InstanceName $InstanceName -EnvironmentName $envName
        # Discard return values so they don't leak into Invoke-FullInstall's own output.
        Invoke-ApplyExtraModelPaths -InstanceName $InstanceName -Mode $(if ($IsUpdate) { 'Update' } else { 'Install' }) -Force:$Force | Out-Null
        if ($SharedWorkflows) {
            Invoke-LinkSharedWorkflows -InstanceName $InstanceName | Out-Null
        }
        Write-StepOk "ComfyUI ready (commit: $($cloneResult.commit))"

        # Step 8 - Custom nodes
        Write-Step "Installing custom nodes"
        Invoke-InstallCustomNodes -InstanceName $InstanceName -EnvironmentName $envName -CustomNodeSet $CustomNodeSet
        Write-StepOk "Custom nodes installed"

        # Step 9 - ROCm performance packages (triton, sageattention+patches, bitsandbytes, flash-attn)
        Write-Step "Installing ROCm performance packages"
        Write-StepInfo "Package profile: $PackageProfile"
        Invoke-InstallPackageProfile -ProfileName $PackageProfile -EnvironmentName $envName -GfxVersion $gpu.gfx
        Write-StepOk "Performance packages installed"

        # Apply ComfyUI source patches (non-fatal: patch failures log warnings and do not abort install)
        try {
            Invoke-ApplyAllComfyPatches -InstanceName $InstanceName -GfxOverride $gpu.gfx
        } catch {
            Write-LogWarn "ComfyUI patch pass had errors (install continues): $_" -Comp 'RocmRoll.Core'
        }

        # Generate launchers
        $launcherRocmIndex = if ($channelCfg.rocm.source -eq 'multiArch') { $gpu.multiArchChip } else { $gpu.rocmIndex }
        Invoke-GenerateLaunchers -InstanceName $InstanceName -EnvironmentName $envName `
            -GfxVersion $gpu.gfx -RocmIndex $launcherRocmIndex -Port 8188 -Channel $Channel -ProfileName $ProfileName

        # Bind the instance path into the environment's python312._pth so ComfyUI Desktop imports work
        Set-EnvironmentInstancePath -EnvironmentName $envName -InstanceName $InstanceName

        # Write instance state
        $instanceFolder = Join-Path $cfg.InstancesFolder $InstanceName
        Set-InstanceState -Name $InstanceName -Path $instanceFolder -Channel $Channel `
            -Environment $envName -Status 'ready' -PackageProfile $PackageProfile -CustomNodeSet $CustomNodeSet `
            -ExecutionProfile $ProfileName `
            -ComfyUI @{ repo=$channelCfg.comfyui.repo; ref=$channelCfg.comfyui.ref; commit=$cloneResult.commit } `
            -Paths @{
                input  = $cfg.InputFolder
                output = $cfg.OutputFolder
                temp   = $cfg.TempDataFolder
                models = $cfg.SharedModelsFolder
            }

        # Register (or update) in ComfyUI Desktop
        $instanceState = Get-InstanceState -Name $InstanceName
        $envState      = Get-EnvironmentState -Name $envName
        # Keep the Desktop entry on the instance's chosen profile (explicit, or recorded earlier);
        # with none chosen it keeps the built-in defaults, as before.
        $desktopProfileName = Get-InstanceExecutionProfile -Name $InstanceName
        $desktopProfileObject = $null
        if ($desktopProfileName) {
            try { $desktopProfileObject = Get-ProfileObject -Name $desktopProfileName -Config $cfg }
            catch { Write-LogWarn "Profile '$desktopProfileName' could not be loaded for ComfyUI Desktop registration: $_" -Comp 'RocmRoll.Core' }
        }
        $desktopId     = Register-ComfyDesktopInstance -InstanceName $InstanceName `
                            -InstanceState $instanceState -EnvironmentState $envState `
                            -GfxFamily $gpu.gfx -ExistingId $existingDesktopId -ProfileObject $desktopProfileObject
        if ($desktopId) {
            Set-InstanceComfyDesktopId -Name $InstanceName -ComfyDesktopId $desktopId
        }

        # Step 10 - Validation
        Write-Step "Running validation"
        $val = Invoke-ValidateInstance -InstanceName $InstanceName
        if ($val.passed) {
            Write-StepOk "All checks passed"
        } else {
            $failed = $val.checks | Where-Object { -not $_.passed } | ForEach-Object { $_.check }
            Write-StepWarn "Some checks failed: $($failed -join ', ')"
        }

        Write-Banner -InstanceName $InstanceName -Channel $Channel -PythonVersion $PythonVersion `
            -GpuName $gpu.name -GfxFamily $gpu.gfx -Architecture $gpu.architecture
        Write-Summary
    }
}

Export-ModuleMember -Function Invoke-FullInstall
