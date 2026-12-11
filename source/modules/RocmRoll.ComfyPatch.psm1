#Requires -Version 5.1
<#
.SYNOPSIS
    RocmRoll.ComfyPatch - Apply, track and remove text patches on ComfyUI instance files.

    ComfyUI patches are stored in source\patches\comfyui\ as individual JSON files.
    Which of them are available is controlled by source\manifests\comfyui-patches.json:
    only listed patches with enabled != false are offered or applied, in manifest order,
    and optional minComfyUI / fixedIn gates skip a patch for ComfyUI versions that do not
    need it (for example once the change has been merged upstream).
    Each patch targets files inside the ComfyUI checkout with named operations:
      comment-line  - comment out every line that contains a match string
      comment-block - comment out a function/block starting from a match string
      replace-text  - string replacement across the full file content

    Patch state per instance is stored in .state\patches\comfyui\{instanceName}.json.
    Original files are backed up in .state\patches\comfyui\{instanceName}\{patchId}\ before
    modification, enabling full rollback via Invoke-RemoveComfyPatch.

    This module is separate from the package patch system (RocmRoll.Packages) which
    replaces whole files inside Python site-packages.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:_ComfyPatchDir = $PSScriptRoot
$script:_ComfyCfg      = $null

# ============================================================
# Dependency import
# ============================================================

function Import-ComfyPatchDeps {
    # Do NOT use -Force: forcing a module reload from inside a module scope removes the
    # existing global export (Get-Config, etc.) without reliably restoring it.  Only
    # import modules that are not yet present in the session; they are always pre-loaded
    # by the install flow (Core) or the 'patch' CLI handler in rocmroll.ps1.
    if (-not (Get-Module -Name 'RocmRoll.Config'))   { Import-Module (Join-Path $script:_ComfyPatchDir 'RocmRoll.Config.psm1')   -Global }
    if (-not (Get-Module -Name 'RocmRoll.Logging'))  { Import-Module (Join-Path $script:_ComfyPatchDir 'RocmRoll.Logging.psm1')  -Global }
    if (-not (Get-Module -Name 'RocmRoll.Encoding')) { Import-Module (Join-Path $script:_ComfyPatchDir 'RocmRoll.Encoding.psm1') -Global }
    if (-not (Get-Module -Name 'RocmRoll.State'))    { Import-Module (Join-Path $script:_ComfyPatchDir 'RocmRoll.State.psm1')    -Global }
    # Cache config here while Get-Config is guaranteed in scope (same function as the import).
    $script:_ComfyCfg = Get-Config
}

# ============================================================
# Path helpers
# ============================================================

function Get-ComfyPatchesDir {
    if (-not $script:_ComfyCfg) { Import-ComfyPatchDeps }
    return Join-Path $script:_ComfyCfg.SourceFolder 'patches\comfyui'
}

function Get-ComfyPatchStateDir {
    if (-not $script:_ComfyCfg) { Import-ComfyPatchDeps }
    return Join-Path $script:_ComfyCfg.PatchStateFolder 'comfyui'
}

function Get-ComfyPatchStatePath {
    param([Parameter(Mandatory)][string]$InstanceName)
    return Join-Path (Get-ComfyPatchStateDir) "$InstanceName.json"
}

# ============================================================
# Patch manifest loading
# ============================================================

function Get-ComfyPatchDefinitions {
    <#
    .SYNOPSIS
        Returns every patch definition file in source\patches\comfyui\ sorted by filename,
        regardless of the patch manifest. Use Get-ComfyPatchList for the managed set.
    #>
    Import-ComfyPatchDeps
    $dir = Get-ComfyPatchesDir
    if (-not (Test-Path $dir)) { return @() }
    $patches = @()
    foreach ($f in (Get-ChildItem $dir -Filter '*.json' | Sort-Object Name)) {
        try {
            $patches += (Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {
            Write-LogWarn "Failed to load patch file '$($f.Name)': $_" -Comp 'RocmRoll.ComfyPatch'
        }
    }
    return $patches
}

function Get-ComfyPatchManifest {
    <#
    .SYNOPSIS
        Reads source\manifests\comfyui-patches.json. Returns an object with:
          Exists  - $false when the manifest file is absent
          Entries - the manifest patch entries (always an array, possibly empty)
        Throws ROCMROLL-CPATCH-006 when the file exists but is not valid JSON, because
        silently ignoring a broken control file would apply every patch.
    #>
    Import-ComfyPatchDeps
    $path = Join-Path $script:_ComfyCfg.ManifestsFolder 'comfyui-patches.json'
    if (-not (Test-Path -LiteralPath $path)) {
        return [PSCustomObject]@{ Exists = $false; Entries = [object[]]@() }
    }
    try {
        $manifest = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        throw "ROCMROLL-CPATCH-006: comfyui-patches.json is not valid JSON ($path): $_"
    }
    $entries = @()
    $prop = $manifest.PSObject.Properties['patches']
    if ($prop -and $prop.Value) {
        foreach ($e in @($prop.Value)) {
            if ($e -and (Get-ComfyPatchEntryId -Entry $e)) { $entries += $e }
        }
    }
    return [PSCustomObject]@{ Exists = $true; Entries = [object[]]$entries }
}

function Get-ComfyPatchManifestField {
    param([object]$Entry, [Parameter(Mandatory)][string]$Name)
    if (-not $Entry) { return $null }
    $prop = $Entry.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') { return $prop.Value }
    return $null
}

function Test-ComfyPatchManifestEntryEnabled {
    param([object]$Entry)
    $enabled = Get-ComfyPatchManifestField -Entry $Entry -Name 'enabled'
    if ($null -eq $enabled) { return $true }
    return [bool]$enabled
}

function Get-ComfyPatchList {
    <#
    .SYNOPSIS
        Returns the ComfyUI patch definitions that are available, in manifest order.
        A patch is available when comfyui-patches.json lists it with enabled != false and a
        definition file exists for it. Definition files that are not listed are ignored.
        If the manifest file does not exist, every definition file is returned (legacy
        behaviour). -All bypasses the manifest and returns every definition file.
    #>
    param([switch]$All)
    Import-ComfyPatchDeps
    $definitions = @(Get-ComfyPatchDefinitions)
    if ($All) { return $definitions }

    $manifest = Get-ComfyPatchManifest
    if (-not $manifest.Exists) {
        Write-LogWarn "comfyui-patches.json not found - treating every file in source/patches/comfyui/ as available" -Comp 'RocmRoll.ComfyPatch'
        return $definitions
    }

    $result = @()
    foreach ($entry in @($manifest.Entries)) {
        if (-not (Test-ComfyPatchManifestEntryEnabled -Entry $entry)) { continue }
        $id  = Get-ComfyPatchEntryId -Entry $entry
        $def = $definitions | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $id } | Select-Object -First 1
        if (-not $def) {
            Write-LogWarn "comfyui-patches.json lists '$id' but source/patches/comfyui/ has no definition with that id - skipping" -Comp 'RocmRoll.ComfyPatch'
            continue
        }
        $result += $def
    }
    return $result
}

function Get-ComfyPatchManifestEntry {
    <#
    .SYNOPSIS
        Returns the manifest entry for a patch id, or $null when there is no manifest or
        the id is not listed.
    #>
    param([Parameter(Mandatory)][string]$PatchId)
    $manifest = Get-ComfyPatchManifest
    if (-not $manifest.Exists) { return $null }
    return ($manifest.Entries | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $PatchId } | Select-Object -First 1)
}

function Get-ComfyPatchObject {
    <#
    .SYNOPSIS
        Returns a single available patch definition by ID. Throws if the patch is unknown,
        or if it exists but is not enabled in comfyui-patches.json.
    #>
    param([Parameter(Mandatory)][string]$PatchId)
    Import-ComfyPatchDeps
    $patches = @(Get-ComfyPatchList)
    $patch = $patches | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $PatchId } | Select-Object -First 1
    if (-not $patch) {
        $known = @(Get-ComfyPatchList -All) | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $PatchId } | Select-Object -First 1
        if ($known) {
            throw "ROCMROLL-CPATCH-007: ComfyUI patch '$PatchId' exists but is not enabled in source/manifests/comfyui-patches.json"
        }
        throw "ROCMROLL-CPATCH-001: ComfyUI patch '$PatchId' not found in source/patches/comfyui/"
    }
    return $patch
}

# ============================================================
# ComfyUI version gating
# ============================================================

function ConvertTo-ComfyVersion {
    <#
    .SYNOPSIS
        Parses '0.48.0', 'v0.48.0' or '0.48' into [version]. Returns $null for anything
        else (branch names, commit hashes).
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    if ($Text -match '^\s*v?(\d+)\.(\d+)(?:\.(\d+))?') {
        $build = 0
        if ($Matches.ContainsKey(3)) { $build = [int]$Matches[3] }
        return [version]::new([int]$Matches[1], [int]$Matches[2], $build)
    }
    return $null
}

function Get-ComfyUIInstanceVersion {
    <#
    .SYNOPSIS
        Returns the ComfyUI version of an instance checkout as [version], or $null when it
        cannot be determined. Reads comfyui_version.py from the checkout (works for tags,
        master and pinned commits alike) and falls back to the ref recorded in instance state.
    #>
    param([Parameter(Mandatory)][string]$InstanceName)
    Import-ComfyPatchDeps

    $versionFile = Join-Path (Join-Path $script:_ComfyCfg.InstancesFolder $InstanceName) 'comfyui_version.py'
    if (Test-Path -LiteralPath $versionFile) {
        $text = Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8
        if ($text -match '__version__\s*=\s*["'']([^"'']+)["'']') {
            $v = ConvertTo-ComfyVersion -Text $Matches[1]
            if ($v) { return $v }
        }
    }

    try {
        $instState = Get-InstanceState -Name $InstanceName
        if ($instState) {
            $comfyProp = $instState.PSObject.Properties['comfyui']
            if ($comfyProp -and $comfyProp.Value) {
                $refProp = $comfyProp.Value.PSObject.Properties['ref']
                if ($refProp -and $refProp.Value) { return (ConvertTo-ComfyVersion -Text ([string]$refProp.Value)) }
            }
        }
    } catch {
        Write-LogWarn "Could not read instance state for '$InstanceName' while detecting ComfyUI version: $_" -Comp 'RocmRoll.ComfyPatch'
    }
    return $null
}

function Get-ComfyPatchSkipReason {
    <#
    .SYNOPSIS
        Returns a human-readable reason when the manifest's version gates (minComfyUI /
        fixedIn) exclude this patch for the instance's ComfyUI version, else ''.
        An undeterminable ComfyUI version never excludes a patch.
    #>
    param(
        [Parameter(Mandatory)][object]$Patch,
        [Parameter(Mandatory)][string]$InstanceName
    )
    $entry = Get-ComfyPatchManifestEntry -PatchId (Get-ComfyPatchEntryId -Entry $Patch)
    $minText   = Get-ComfyPatchManifestField -Entry $entry -Name 'minComfyUI'
    $fixedText = Get-ComfyPatchManifestField -Entry $entry -Name 'fixedIn'
    if ($null -eq $minText -and $null -eq $fixedText) { return '' }

    $current = Get-ComfyUIInstanceVersion -InstanceName $InstanceName
    if (-not $current) { return '' }

    if ($null -ne $minText) {
        $min = ConvertTo-ComfyVersion -Text ([string]$minText)
        if ($min -and $current -lt $min) {
            return "ComfyUI $current is older than minComfyUI $min"
        }
    }
    if ($null -ne $fixedText) {
        $fixed = ConvertTo-ComfyVersion -Text ([string]$fixedText)
        if ($fixed -and $current -ge $fixed) {
            return "ComfyUI $current already includes this change upstream (fixedIn $fixed)"
        }
    }
    return ''
}

# ============================================================
# Patch state (per-instance applied-patch tracking)
# ============================================================

function Get-ComfyPatchState {
    <#
    .SYNOPSIS
        Reads the applied-patch state for an instance. Returns empty state if not present.
    #>
    param([Parameter(Mandatory)][string]$InstanceName)
    Import-ComfyPatchDeps
    $path = Get-ComfyPatchStatePath -InstanceName $InstanceName
    if (-not (Test-Path $path)) {
        return [PSCustomObject]@{
            type     = 'comfyui-patch-state'
            instance = $InstanceName
            patches  = @()
        }
    }
    try {
        return Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-LogWarn "Failed to read patch state for '$InstanceName': $_" -Comp 'RocmRoll.ComfyPatch'
        return [PSCustomObject]@{
            type     = 'comfyui-patch-state'
            instance = $InstanceName
            patches  = @()
        }
    }
}

function Set-ComfyPatchState {
    <#
    .SYNOPSIS
        Writes the applied-patch state for an instance atomically.
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceName,
        [Parameter(Mandatory)][object]$State
    )
    Import-ComfyPatchDeps
    $dir = Get-ComfyPatchStateDir
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $path = Get-ComfyPatchStatePath -InstanceName $InstanceName
    $tmp  = "$path.tmp"
    $json = $State | ConvertTo-Json -Depth 10
    Write-RocmRollTextFile -Path $tmp -Content $json
    Move-Item -Path $tmp -Destination $path -Force
}

function Get-ComfyPatchEntryId {
    param([object]$Entry)
    if (-not $Entry) { return '' }
    $prop = $Entry.PSObject.Properties['id']
    if ($prop -and $prop.Value) { return [string]$prop.Value }
    return ''
}

function Get-ComfyPatchStateEntries {
    param([object]$State)
    if (-not $State) { return @() }
    $prop = $State.PSObject.Properties['patches']
    if (-not $prop -or -not $prop.Value) { return @() }

    $value = $prop.Value
    if ($value -is [System.Array] -or $value -is [System.Collections.IList]) {
        return @($value | Where-Object { $_ -and (Get-ComfyPatchEntryId -Entry $_) })
    }
    if (Get-ComfyPatchEntryId -Entry $value) {
        return @($value)
    }
    return @()
}

# ============================================================
# Architecture applicability check
# ============================================================

function Test-ComfyPatchApplicable {
    <#
    .SYNOPSIS
        Returns $true if the patch's architectures field matches the instance GPU.
        If architectures is the string "all", always returns $true.
        GfxOverride lets the caller supply the gfx family directly (used during install
        before instance state is written) to avoid reading state files that don't exist yet.
    #>
    param(
        [Parameter(Mandatory)][object]$Patch,
        [Parameter(Mandatory)][string]$InstanceName,
        [string]$GfxOverride = ''
    )
    Import-ComfyPatchDeps
    $arch = $Patch.architectures
    if ($arch -is [string] -and $arch -eq 'all') {
        return $true
    }

    if ($GfxOverride) {
        return (@($arch) -contains $GfxOverride)
    }

    $instState = Get-InstanceState -Name $InstanceName
    if (-not $instState) {
        Write-LogWarn "Instance state not found for '$InstanceName' - cannot check architecture" -Comp 'RocmRoll.ComfyPatch'
        return $false
    }
    $envState = Get-EnvironmentState -Name ([string]$instState.environment)
    $gpuProp  = if ($envState) { $envState.PSObject.Properties['gpu'] } else { $null }
    $gfxProp  = if ($gpuProp -and $gpuProp.Value) { $gpuProp.Value.PSObject.Properties['gfx'] } else { $null }
    if (-not $gfxProp -or -not $gfxProp.Value) {
        Write-LogWarn "GPU info not found in environment state for '$($instState.environment)'" -Comp 'RocmRoll.ComfyPatch'
        return $false
    }
    $gfx = [string]$gfxProp.Value
    return (@($arch) -contains $gfx)
}

# ============================================================
# File operation handlers
# ============================================================

function Invoke-CommentLine {
    <#
    .SYNOPSIS
        Comments out every line that contains the match string.
        Preserves existing indentation: "    foo()" becomes "    # foo()"
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines,
        [Parameter(Mandatory)][string]$Match
    )
    $result = [string[]]::new($Lines.Length)
    for ($i = 0; $i -lt $Lines.Length; $i++) {
        $line = $Lines[$i]
        if ($line.Contains($Match)) {
            $stripped  = $line.TrimStart()
            $indent    = $line.Length - $stripped.Length
            $result[$i] = $line.Substring(0, $indent) + '# ' + $stripped
        } else {
            $result[$i] = $line
        }
    }
    return $result
}

function Invoke-CommentBlock {
    <#
    .SYNOPSIS
        Comments out a function/block starting from the first line that contains match.
        Comments the match line and all subsequent lines with greater indentation.
        Stops at the first non-blank line that returns to the same or lesser indentation.
        Blank lines within the block are left as-is to preserve readability.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines,
        [Parameter(Mandatory)][string]$Match
    )
    $result    = [System.Collections.Generic.List[string]]::new()
    $defIndent = -1
    # state: 0=searching  1=inBlock  2=done
    $state     = 0

    for ($i = 0; $i -lt $Lines.Length; $i++) {
        $line = $Lines[$i]
        if ($state -eq 0) {
            if ($line.Contains($Match)) {
                $state     = 1
                $stripped  = $line.TrimStart()
                $defIndent = $line.Length - $stripped.Length
                $result.Add($line.Substring(0, $defIndent) + '# ' + $stripped)
            } else {
                $result.Add($line)
            }
        } elseif ($state -eq 1) {
            if ($line.Trim() -eq '') {
                # blank lines inside function kept as-is
                $result.Add($line)
            } else {
                $stripped      = $line.TrimStart()
                $currentIndent = $line.Length - $stripped.Length
                if ($currentIndent -gt $defIndent) {
                    $result.Add($line.Substring(0, $currentIndent) + '# ' + $stripped)
                } else {
                    # dedented - end of block
                    $state = 2
                    $result.Add($line)
                }
            }
        } else {
            $result.Add($line)
        }
    }

    return ,$result.ToArray()
}

function Invoke-ReplaceText {
    <#
    .SYNOPSIS
        Replaces all occurrences of find with replace in file content.
    #>
    param(
        [Parameter(Mandatory)][string]$Content,
        [Parameter(Mandatory)][string]$Find,
        [Parameter(Mandatory)][string]$Replace
    )
    return $Content.Replace($Find, $Replace)
}

function Invoke-PatchFileOperation {
    <#
    .SYNOPSIS
        Applies a single operation to a file on disk.
    #>
    param(
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][object]$Operation
    )
    $enc    = New-Object System.Text.UTF8Encoding $false
    $opType = [string]$Operation.type
    switch ($opType) {
        'replace-text' {
            $content    = [System.IO.File]::ReadAllText($TargetPath, $enc)
            $newContent = Invoke-ReplaceText -Content $content -Find ([string]$Operation.find) -Replace ([string]$Operation.replace)
            [System.IO.File]::WriteAllText($TargetPath, $newContent, $enc)
        }
        'comment-line' {
            $lines    = [System.IO.File]::ReadAllLines($TargetPath, $enc)
            $newLines = Invoke-CommentLine -Lines ([string[]]$lines) -Match ([string]$Operation.match)
            [System.IO.File]::WriteAllLines($TargetPath, ([string[]]$newLines), $enc)
        }
        'comment-block' {
            $lines    = [System.IO.File]::ReadAllLines($TargetPath, $enc)
            $newLines = Invoke-CommentBlock -Lines ([string[]]$lines) -Match ([string]$Operation.match)
            [System.IO.File]::WriteAllLines($TargetPath, ([string[]]$newLines), $enc)
        }
        default {
            throw "ROCMROLL-CPATCH-002: Unknown patch operation type '$opType'"
        }
    }
}

# ============================================================
# Apply / Remove
# ============================================================

function Invoke-ApplyComfyPatch {
    <#
    .SYNOPSIS
        Applies a single ComfyUI patch to an instance.
        Backs up each target file before modification.
        Skips if already applied (idempotent). Skips if architecture does not match.
        Returns $true when the patch was applied, $false when skipped.
        GfxOverride lets the caller supply the gfx family directly so this function
        works during install before instance state is written.
    #>
    param(
        [Parameter(Mandatory)][string]$PatchId,
        [Parameter(Mandatory)][string]$InstanceName,
        [string]$GfxOverride = ''
    )
    Import-ComfyPatchDeps

    $patchState = Get-ComfyPatchState -InstanceName $InstanceName
    $alreadyApplied = @(Get-ComfyPatchStateEntries -State $patchState) | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $PatchId }
    if ($alreadyApplied) {
        Write-LogInfo "Patch '$PatchId' already applied to '$InstanceName' - skipping" -Comp 'RocmRoll.ComfyPatch'
        return $false
    }

    $patch = Get-ComfyPatchObject -PatchId $PatchId

    if (-not (Test-ComfyPatchApplicable -Patch $patch -InstanceName $InstanceName -GfxOverride $GfxOverride)) {
        Write-LogInfo "Patch '$PatchId' is not applicable to '$InstanceName' (architecture mismatch) - skipping" -Comp 'RocmRoll.ComfyPatch'
        return $false
    }

    if (-not $script:_ComfyCfg) { Import-ComfyPatchDeps }
    $instanceFolder = Join-Path $script:_ComfyCfg.InstancesFolder $InstanceName
    if (-not (Test-Path $instanceFolder)) {
        throw "ROCMROLL-CPATCH-003: ComfyUI instance folder not found for '$InstanceName': $instanceFolder"
    }

    $skipReason = Get-ComfyPatchSkipReason -Patch $patch -InstanceName $InstanceName
    if ($skipReason) {
        Write-LogInfo "Patch '$PatchId' skipped for '$InstanceName': $skipReason" -Comp 'RocmRoll.ComfyPatch'
        return $false
    }

    $backupRoot     =Join-Path (Get-ComfyPatchStateDir) "$InstanceName\$PatchId"
    if (-not (Test-Path $backupRoot)) {
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
    }

    Write-LogInfo "Applying ComfyUI patch '$PatchId': $($patch.title)" -Comp 'RocmRoll.ComfyPatch' -Op 'ApplyPatch' -Inst $InstanceName

    $patchedFiles = @()
    foreach ($fileSpec in $patch.files) {
        $relativePath = [string]$fileSpec.path
        $targetPath   = Join-Path $instanceFolder ($relativePath -replace '/', '\')

        if (-not (Test-Path $targetPath)) {
            throw "ROCMROLL-CPATCH-004: Target file not found for patch '$PatchId': $targetPath"
        }

        $encodedName = $relativePath -replace '[/\\]', '---'
        $backupPath  = Join-Path $backupRoot $encodedName
        if (-not (Test-Path $backupPath)) {
            Copy-Item -LiteralPath $targetPath -Destination $backupPath -Force
            Write-LogInfo "  Backed up: $relativePath" -Comp 'RocmRoll.ComfyPatch'
        }

        foreach ($op in $fileSpec.operations) {
            Write-LogInfo "  [$($op.type)] $relativePath" -Comp 'RocmRoll.ComfyPatch'
            Invoke-PatchFileOperation -TargetPath $targetPath -Operation $op
        }

        $patchedFiles += $relativePath
        Write-LogSuccess "  Patched: $relativePath" -Comp 'RocmRoll.ComfyPatch'
    }

    $existingPatches = @(Get-ComfyPatchStateEntries -State $patchState)
    $newEntry = [PSCustomObject]@{
        id        = $PatchId
        version   = [string]$patch.version
        appliedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        files     = $patchedFiles
    }
    $updatedState = [PSCustomObject]@{
        type      = 'comfyui-patch-state'
        instance  = $InstanceName
        updatedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        patches   = [object[]](@($existingPatches) + @($newEntry))
    }
    Set-ComfyPatchState -InstanceName $InstanceName -State $updatedState
    Write-LogSuccess "Patch '$PatchId' applied to '$InstanceName'" -Comp 'RocmRoll.ComfyPatch' -Op 'ApplyPatch' -Inst $InstanceName
    return $true
}

function Invoke-RemoveComfyPatch {
    <#
    .SYNOPSIS
        Removes a ComfyUI patch by restoring the backed-up originals.
        Warns if patch is not in the applied list.
        Throws if the backup folder is missing.
    #>
    param(
        [Parameter(Mandatory)][string]$PatchId,
        [Parameter(Mandatory)][string]$InstanceName
    )
    Import-ComfyPatchDeps

    $patchState   = Get-ComfyPatchState -InstanceName $InstanceName
    $stateEntries = @(Get-ComfyPatchStateEntries -State $patchState)
    $appliedEntry = $stateEntries | Where-Object { (Get-ComfyPatchEntryId -Entry $_) -eq $PatchId } | Select-Object -First 1
    if (-not $appliedEntry) {
        Write-LogWarn "Patch '$PatchId' is not applied to '$InstanceName'" -Comp 'RocmRoll.ComfyPatch'
        return
    }

    $backupRoot = Join-Path (Get-ComfyPatchStateDir) "$InstanceName\$PatchId"
    if (-not (Test-Path $backupRoot)) {
        throw "ROCMROLL-CPATCH-005: Backup folder not found for '$PatchId' on '$InstanceName'. Cannot restore. Suggested: rocmroll instance repair --name $InstanceName"
    }

    $instState      = Get-InstanceState -Name $InstanceName
    $instanceFolder = [string]$instState.path

    Write-LogInfo "Removing ComfyUI patch '$PatchId' from '$InstanceName'" -Comp 'RocmRoll.ComfyPatch' -Op 'RemovePatch' -Inst $InstanceName

    foreach ($backupFile in (Get-ChildItem $backupRoot -File)) {
        $relativePath = $backupFile.Name -replace '---', '/'
        $targetPath   = Join-Path $instanceFolder ($relativePath -replace '/', '\')
        $targetDir    = Split-Path $targetPath -Parent
        if (-not (Test-Path $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $backupFile.FullName -Destination $targetPath -Force
        Write-LogSuccess "  Restored: $relativePath" -Comp 'RocmRoll.ComfyPatch'
    }

    $remainingPatches = $stateEntries | Where-Object {
        $entryId = Get-ComfyPatchEntryId -Entry $_
        $_ -and $entryId -and $entryId -ne $PatchId
    }
    $updatedState = [PSCustomObject]@{
        type      = 'comfyui-patch-state'
        instance  = $InstanceName
        updatedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        patches   = [object[]]@($remainingPatches)
    }
    Set-ComfyPatchState -InstanceName $InstanceName -State $updatedState
    Write-LogSuccess "Patch '$PatchId' removed from '$InstanceName'" -Comp 'RocmRoll.ComfyPatch' -Op 'RemovePatch' -Inst $InstanceName
}

function Invoke-ApplyAllComfyPatches {
    <#
    .SYNOPSIS
        Applies all ComfyUI patches to an instance in file order.
        Skips already-applied patches (idempotent) and architecture-mismatched patches.
        Non-fatal: logs warnings on individual patch failures rather than aborting.
        GfxOverride lets the caller supply the gfx family directly so arch checks work
        during install before instance state is written.
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceName,
        [string]$GfxOverride = ''
    )
    Import-ComfyPatchDeps

    $patches = @(Get-ComfyPatchList)
    if (-not $patches -or $patches.Count -eq 0) {
        Write-LogInfo "No ComfyUI patches defined" -Comp 'RocmRoll.ComfyPatch'
        return
    }

    $patched = 0
    $skipped = 0
    foreach ($patch in $patches) {
        try {
            $patchId = Get-ComfyPatchEntryId -Entry $patch
            if (-not $patchId) {
                Write-LogWarn 'Skipping malformed ComfyUI patch without id.' -Comp 'RocmRoll.ComfyPatch' -Inst $InstanceName
                $skipped++
                continue
            }
            if (Invoke-ApplyComfyPatch -PatchId $patchId -InstanceName $InstanceName -GfxOverride $GfxOverride) {
                $patched++
            } else {
                $skipped++
            }
        } catch {
            $patchId = Get-ComfyPatchEntryId -Entry $patch
            if (-not $patchId) { $patchId = '<unknown>' }
            $skipped++
            Write-LogWarn "Patch '$patchId' failed and was skipped: $_" -Comp 'RocmRoll.ComfyPatch' -Inst $InstanceName
        }
    }
    Write-LogInfo "ComfyUI patch pass complete ($patched applied, $skipped skipped)" -Comp 'RocmRoll.ComfyPatch' -Inst $InstanceName
}

# ============================================================
# Display
# ============================================================

function Show-ComfyPatchList {
    <#
    .SYNOPSIS
        Without --instance: lists all available patches.
        With --instance: shows applied/pending status for each patch.
    #>
    param([string]$InstanceName = '')
    Import-ComfyPatchDeps

    $patches = @(Get-ComfyPatchList)
    $allDefs = @(Get-ComfyPatchList -All)
    $availableIds = @($patches | ForEach-Object { Get-ComfyPatchEntryId -Entry $_ })
    $unavailable  = @($allDefs | Where-Object { $availableIds -notcontains (Get-ComfyPatchEntryId -Entry $_) })

    if ($patches.Count -eq 0 -and $unavailable.Count -eq 0) {
        Write-Host "No ComfyUI patches defined in source/patches/comfyui/"
        return
    }
    if ($patches.Count -eq 0) {
        Write-Host "No ComfyUI patches are enabled in source/manifests/comfyui-patches.json" -ForegroundColor Yellow
        Write-Host ''
    }

    if ($InstanceName) {
        $patchState = Get-ComfyPatchState -InstanceName $InstanceName
        $appliedIds = @((Get-ComfyPatchStateEntries -State $patchState) | ForEach-Object { Get-ComfyPatchEntryId -Entry $_ } | Where-Object { $_ })
        Write-Host "ComfyUI patches for instance '$InstanceName':" -ForegroundColor Cyan
        Write-Host ''
        foreach ($p in $patches) {
            $isApplied  = $appliedIds -contains $p.id
            $skipReason = if ($isApplied) { '' } else { Get-ComfyPatchSkipReason -Patch $p -InstanceName $InstanceName }
            $status     = if ($isApplied) { '[applied]' } elseif ($skipReason) { '[skipped]' } else { '[pending]' }
            $color      = if ($isApplied) { 'Green' } elseif ($skipReason) { 'DarkGray' } else { 'Yellow' }
            $arch       = if ($p.architectures -is [string]) { $p.architectures } else { ($p.architectures -join ', ') }
            Write-Host ("  {0,-11} {1}" -f $status, $p.id) -ForegroundColor $color
            Write-Host ("               {0}" -f $p.title)
            Write-Host ("               arch: {0}" -f $arch)
            if ($skipReason) { Write-Host ("               reason: {0}" -f $skipReason) }
            Write-Host ''
        }
        $orphans = @($appliedIds | Where-Object { $availableIds -notcontains $_ })
        foreach ($orphanId in $orphans) {
            Write-Host ("  {0,-11} {1}" -f '[applied]', $orphanId) -ForegroundColor DarkYellow
            Write-Host "               no longer enabled in comfyui-patches.json; 'patch remove --patch-id $orphanId' restores the backed-up files"
            Write-Host ''
        }
    } else {
        Write-Host "Available ComfyUI patches:" -ForegroundColor Cyan
        Write-Host ''
        foreach ($p in $patches) {
            $arch = if ($p.architectures -is [string]) { $p.architectures } else { ($p.architectures -join ', ') }
            Write-Host ("  {0}" -f $p.id) -ForegroundColor White
            Write-Host ("    {0}" -f $p.title)
            Write-Host ("    arch: {0}" -f $arch)
            Write-Host ("    issue: {0}" -f $p.issue)
            Write-Host ''
        }
    }

    if ($unavailable.Count -gt 0) {
        Write-Host "Not enabled in comfyui-patches.json (ignored):" -ForegroundColor DarkGray
        foreach ($p in $unavailable) {
            Write-Host ("  {0}" -f (Get-ComfyPatchEntryId -Entry $p)) -ForegroundColor DarkGray
        }
        Write-Host ''
    }
}

# ============================================================
# Exports
# ============================================================

Export-ModuleMember -Function `
    Get-ComfyPatchList, Get-ComfyPatchObject, Get-ComfyPatchManifest, `
    Get-ComfyUIInstanceVersion, Get-ComfyPatchSkipReason, `
    Get-ComfyPatchState, Set-ComfyPatchState, `
    Get-ComfyPatchEntryId, Get-ComfyPatchStateEntries, `
    Test-ComfyPatchApplicable, `
    Invoke-CommentLine, Invoke-CommentBlock, Invoke-ReplaceText, `
    Invoke-ApplyComfyPatch, Invoke-RemoveComfyPatch, Invoke-ApplyAllComfyPatches, `
    Show-ComfyPatchList
