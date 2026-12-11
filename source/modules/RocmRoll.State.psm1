#Requires -Version 5.1
<#
.SYNOPSIS
    RocmRoll.State - Read/write JSON state files for runtimes, environments and instances.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Encoding.psm1')
Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Config.psm1') -Global

function ConvertTo-StateHashtable {
    param([object]$InputObject)

    if ($null -eq $InputObject) {
        return @{}
    }

    if ($InputObject -is [hashtable]) {
        $copy = @{}
        foreach ($key in $InputObject.Keys) {
            $copy[$key] = $InputObject[$key]
        }
        return $copy
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $copy = @{}
        foreach ($key in $InputObject.Keys) {
            $copy[$key] = $InputObject[$key]
        }
        return $copy
    }

    $properties = $InputObject.PSObject.Properties |
        Where-Object { $_.MemberType -in @('NoteProperty', 'Property') }

    $result = @{}
    foreach ($property in $properties) {
        $result[$property.Name] = $property.Value
    }

    return $result
}

function Get-StateFilePath {
    param(
        [ValidateSet('runtime','environment','instance','global')]
        [string]$Type,
        [string]$Name = ''
    )
    $cfg = Get-Config
    switch ($Type) {
        'runtime'     { return Join-Path $cfg.RuntimeStateFolder "runtime-$Name.json" }
        'environment' { return Join-Path $cfg.EnvStateFolder "environment-$Name.json" }
        'instance'    { return Join-Path $cfg.InstanceStateFolder "instance-$Name.json" }
        'global'      { return Join-Path $cfg.StateFolder 'global.json' }
    }
}

function Read-StateFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try {
        $json = Get-Content -Path $Path -Raw -Encoding UTF8
        return $json | ConvertFrom-Json
    } catch {
        throw "ROCMROLL-STATE-003: Corrupt state file '$Path': $_"
    }
}

function Write-StateFile {
    param(
        [string]$Path,
        [hashtable]$State
    )
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmp = "$Path.tmp"
    Write-RocmRollTextFile -Path $tmp -Content (Format-RocmRollJson -Data $State)
    Move-Item -Path $tmp -Destination $Path -Force
}

function Get-RuntimeState {
    param([string]$Version)
    $cfg = Get-Config
    $path = Join-Path $cfg.RuntimeStateFolder "runtime-$Version.json"
    return Read-StateFile -Path $path
}

function Set-RuntimeState {
    param(
        [string]$Version,
        [string]$Path,
        [string]$Status = 'ready',
        [hashtable]$Source = @{}
    )
    $cfg = Get-Config
    $filePath = Join-Path $cfg.RuntimeStateFolder "runtime-$Version.json"
    $state = @{
        type       = 'python-runtime'
        version    = $Version
        path       = $Path
        createdAt  = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        source     = $Source
        status     = $Status
    }
    Write-StateFile -Path $filePath -State $state
}

function Get-EnvironmentState {
    param([string]$Name)
    $cfg = Get-Config
    $path = Join-Path $cfg.EnvStateFolder "environment-$Name.json"
    return Read-StateFile -Path $path
}

function Set-EnvironmentState {
    param(
        [string]$Name,
        [string]$Path,
        [string]$RuntimeVersion,
        [string]$Status = 'ready',
        [hashtable]$Gpu = @{},
        [hashtable]$Packages = @{}
    )
    $cfg = Get-Config
    $filePath = Join-Path $cfg.EnvStateFolder "environment-$Name.json"
    $state = @{
        type           = 'python-environment'
        name           = $Name
        runtimeVersion = $RuntimeVersion
        path           = $Path
        gpu            = $Gpu
        packages       = $Packages
        status         = $Status
        updatedAt      = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    }
    Write-StateFile -Path $filePath -State $state
}

function Get-InstanceState {
    param([string]$Name)
    $cfg = Get-Config
    $path = Join-Path $cfg.InstanceStateFolder "instance-$Name.json"
    return Read-StateFile -Path $path
}

function Set-InstanceState {
    param(
        [string]$Name,
        [string]$Path,
        [string]$Channel,
        [string]$Environment,
        [string]$Status = 'ready',
        [hashtable]$ComfyUI = @{},
        [hashtable]$Paths = @{},
        [string[]]$CustomNodes = @(),
        [string]$PackageProfile = '',
        [string]$CustomNodeSet = '',
        [string]$ExecutionProfile = ''
    )
    $cfg = Get-Config
    $filePath = Join-Path $cfg.InstanceStateFolder "instance-$Name.json"
    $state = @{
        type        = 'comfyui-instance'
        name        = $Name
        channel     = $Channel
        packageProfile = $PackageProfile
        customNodeSet  = $CustomNodeSet
        executionProfile = $ExecutionProfile
        path        = $Path
        environment = $Environment
        comfyui     = $ComfyUI
        paths       = $Paths
        customNodes = $CustomNodes
        status      = $Status
        updatedAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    }

    # Carry forward additive metadata this function doesn't own (managed-file
    # tracking, declarative-definition record, last plan) so a full-install or
    # full-update pass doesn't erase it. These fields are only ever written by
    # Set-InstanceManagedFile / Set-InstanceDefinitionRecord / Set-InstanceLastPlan
    # / Set-InstanceComfyDesktopId.
    $existing = Read-StateFile -Path $filePath
    if ($existing) {
        foreach ($carryKey in @('managedFiles', 'definition', 'lastPlan', 'comfyDesktopId')) {
            $prop = $existing.PSObject.Properties[$carryKey]
            if ($prop -and $null -ne $prop.Value) { $state[$carryKey] = $prop.Value }
        }

        # The execution (launch) profile chosen with 'profile apply' / 'instance install --profile'
        # is kept unless this call names a new one, so update and repair don't reset it to the
        # channel default.
        if (-not $ExecutionProfile) {
            $profileProp = $existing.PSObject.Properties['executionProfile']
            if ($profileProp -and $profileProp.Value) { $state['executionProfile'] = [string]$profileProp.Value }
        }
    }

    Write-StateFile -Path $filePath -State $state
}

function Get-InstanceExecutionProfile {
    <#
    Returns the execution (launch) profile recorded for an instance, or '' when none was
    chosen explicitly (the channel default applies).
    #>
    param([string]$Name)
    $state = Get-InstanceState -Name $Name
    if ($state -and $state.PSObject.Properties['executionProfile'] -and $state.executionProfile) {
        return [string]$state.executionProfile
    }
    return ''
}

function Set-InstanceExecutionProfile {
    <#
    Patches only the executionProfile field of an existing instance state file. An empty value
    clears the recorded profile so the channel default applies again.
    #>
    param(
        [string]$Name,
        [string]$ExecutionProfile = ''
    )
    $cfg      = Get-Config
    $filePath = Join-Path $cfg.InstanceStateFolder "instance-$Name.json"
    $existing = Read-StateFile -Path $filePath
    if (-not $existing) { throw "ROCMROLL-STATE-001: Instance state not found for '$Name'" }
    $ht = ConvertTo-StateHashtable -InputObject $existing
    $ht['executionProfile'] = $ExecutionProfile
    Write-StateFile -Path $filePath -State $ht
}

function Set-InstanceComfyDesktopId {
    <#
    Patches only the comfyDesktopId field of an existing instance state file.
    Used after ComfyUI Desktop registration so we don't have to re-supply all
    the other Set-InstanceState parameters.
    #>
    param(
        [string]$Name,
        [string]$ComfyDesktopId
    )
    $cfg      = Get-Config
    $filePath = Join-Path $cfg.InstanceStateFolder "instance-$Name.json"
    $existing = Read-StateFile -Path $filePath
    if (-not $existing) { throw "ROCMROLL-STATE-001: Instance state not found for '$Name'" }
    $ht = ConvertTo-StateHashtable -InputObject $existing
    $ht['comfyDesktopId'] = $ComfyDesktopId
    Write-StateFile -Path $filePath -State $ht
}

function Read-RocmRollInstanceStateHashtable {
    <#
    Shared read-modify helper: loads instance state as a plain hashtable so
    callers can patch a single field and write it back without clobbering
    unrelated properties.
    #>
    param([string]$Name)

    $cfg = Get-Config
    $filePath = Join-Path $cfg.InstanceStateFolder "instance-$Name.json"
    $existing = Read-StateFile -Path $filePath
    # Tolerate a missing state file: model-paths logic runs during a fresh
    # install before Set-InstanceState writes the instance record for the
    # first time. Set-InstanceState carries these additive fields forward.
    $state = if ($existing) { ConvertTo-StateHashtable -InputObject $existing } else { @{ type = 'comfyui-instance'; name = $Name } }
    return @{ Path = $filePath; State = $state }
}

function Set-InstanceManagedFile {
    <#
    Records or updates one entry under state.managedFiles.<Key>, used to tell
    ROCmRoll-generated files (e.g. extra_model_paths.yaml) apart from files a
    user has created or edited by hand.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][hashtable]$Info
    )

    $loaded = Read-RocmRollInstanceStateHashtable -Name $Name
    $managedFiles = if ($loaded.State.ContainsKey('managedFiles')) {
        ConvertTo-StateHashtable -InputObject $loaded.State['managedFiles']
    } else {
        @{}
    }
    $managedFiles[$Key] = $Info
    $loaded.State['managedFiles'] = $managedFiles
    $loaded.State['updatedAt'] = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    Write-StateFile -Path $loaded.Path -State $loaded.State
}

function Get-InstanceManagedFile {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Key
    )

    $state = Get-InstanceState -Name $Name
    if (-not $state -or -not $state.PSObject.Properties['managedFiles'] -or -not $state.managedFiles) { return $null }
    $prop = $state.managedFiles.PSObject.Properties[$Key]
    if (-not $prop) { return $null }
    return $prop.Value
}

function Set-InstanceDefinitionRecord {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$ContentHash
    )

    $loaded = Read-RocmRollInstanceStateHashtable -Name $Name
    $loaded.State['definition'] = @{
        sourcePath    = $SourcePath
        contentHash   = $ContentHash
        lastAppliedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    }
    $loaded.State['updatedAt'] = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    Write-StateFile -Path $loaded.Path -State $loaded.State
}

function Set-InstanceLastPlan {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ContentHash
    )

    $loaded = Read-RocmRollInstanceStateHashtable -Name $Name
    $loaded.State['lastPlan'] = @{
        path        = $Path
        contentHash = $ContentHash
        createdAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    }
    $loaded.State['updatedAt'] = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    Write-StateFile -Path $loaded.Path -State $loaded.State
}

function Get-GlobalState {
    $cfg = Get-Config
    $path = Join-Path $cfg.StateFolder 'global.json'
    return Read-StateFile -Path $path
}

function Set-GlobalState {
    param([hashtable]$State)
    $cfg = Get-Config
    $path = Join-Path $cfg.StateFolder 'global.json'
    Write-StateFile -Path $path -State $State
}

Export-ModuleMember -Function Get-StateFilePath, Read-StateFile, Write-StateFile,
    ConvertTo-StateHashtable,
    Get-RuntimeState, Set-RuntimeState,
    Get-EnvironmentState, Set-EnvironmentState,
    Get-InstanceState, Set-InstanceState, Set-InstanceComfyDesktopId,
    Get-InstanceExecutionProfile, Set-InstanceExecutionProfile,
    Set-InstanceManagedFile, Get-InstanceManagedFile,
    Set-InstanceDefinitionRecord, Set-InstanceLastPlan,
    Get-GlobalState, Set-GlobalState
