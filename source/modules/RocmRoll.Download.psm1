#Requires -Version 5.1
<#
.SYNOPSIS
    RocmRoll.Download - Cached file downloads with checksum verification, resume, and retry.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'RocmRoll.Logging.psm1')

function Get-CachedFilePath {
    param([string]$Url, [string]$DestFolder)
    $filename = Split-Path ([uri]$Url).LocalPath -Leaf
    return Join-Path $DestFolder $filename
}

function Test-FileIntegrity {
    param(
        [string]$FilePath,
        [string]$ExpectedSha256 = '',
        [long]$ExpectedSize     = 0
    )
    if (-not (Test-Path $FilePath)) { return $false }
    if ($ExpectedSize -gt 0) {
        $actual = (Get-Item $FilePath).Length
        if ($actual -ne $ExpectedSize) { return $false }
    }
    if ($ExpectedSha256) {
        $hash = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash
        if ($hash.ToUpper() -ne $ExpectedSha256.ToUpper()) { return $false }
    }
    return $true
}

function Invoke-CachedDownload {
    param(
        [string]$Url,
        [string]$DestFolder,
        [string]$ExpectedSha256 = '',
        [long]$ExpectedSize     = 0,
        [switch]$Force
    )

    if (-not (Test-Path $DestFolder)) {
        New-Item -ItemType Directory -Path $DestFolder -Force | Out-Null
    }

    $destFile    = Get-CachedFilePath -Url $Url -DestFolder $DestFolder
    $partialFile = "$destFile.partial"
    $fileName    = Split-Path $destFile -Leaf

    if (-not $Force -and (Test-Path $destFile)) {
        if (Test-FileIntegrity -FilePath $destFile -ExpectedSha256 $ExpectedSha256 -ExpectedSize $ExpectedSize) {
            Write-LogInfo "Cache hit: $fileName" -Comp 'RocmRoll.Download'
            return $destFile
        }
        Write-LogWarn "Cached file failed integrity check, redownloading: $destFile" -Comp 'RocmRoll.Download'
        Remove-Item $destFile -Force
    }

    Write-LogInfo "Downloading: $Url" -Comp 'RocmRoll.Download'

    $overallStart = Get-Date
    $maxAttempts  = 3
    $attempt      = 0
    $lastError    = $null

    while ($attempt -lt $maxAttempts) {
        $attempt++
        if ($attempt -gt 1) {
            $delay = [math]::Pow(2, $attempt - 1)
            Write-LogWarn "Retrying download (attempt $attempt/$maxAttempts) after ${delay}s..." -Comp 'RocmRoll.Download'
            Start-Sleep -Seconds $delay
        }

        $response = $null
        $stream   = $null
        $fs       = $null

        try {
            $wr                  = [System.Net.HttpWebRequest]::Create($Url)
            $wr.UserAgent        = 'ROCmRoll/1.0'
            $wr.ReadWriteTimeout = 300000

            $resumeFrom = 0
            if (Test-Path $partialFile) {
                $resumeFrom = (Get-Item $partialFile).Length
                if ($resumeFrom -gt 0) {
                    $wr.AddRange([long]$resumeFrom)
                    Write-LogDebug "Resuming from byte $resumeFrom" -Comp 'RocmRoll.Download'
                }
            }

            $response    = $wr.GetResponse()
            $totalLength = $response.ContentLength
            $stream      = $response.GetResponseStream()
            $fileMode    = if ($resumeFrom -gt 0) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
            $fs          = [System.IO.FileStream]::new($partialFile, $fileMode, [System.IO.FileAccess]::Write)

            $buffer    = New-Object byte[] 131072
            $read      = 0
            $bytesRead = $resumeFrom
            do {
                $read = $stream.Read($buffer, 0, $buffer.Length)
                if ($read -gt 0) {
                    $fs.Write($buffer, 0, $read)
                    $bytesRead += $read
                    if ($totalLength -gt 0) {
                        $totalBytes = $totalLength + $resumeFrom
                        $pct = [int](($bytesRead / $totalBytes) * 100)
                        Write-Progress -Activity "Downloading $fileName" `
                            -Status "$([math]::Round($bytesRead/1MB,1)) MB / $([math]::Round($totalBytes/1MB,1)) MB" `
                            -PercentComplete $pct
                    }
                }
            } while ($read -gt 0)

            try { $fs.Close() }       catch {} ; $fs       = $null
            try { $stream.Close() }   catch {} ; $stream   = $null
            try { $response.Close() } catch {} ; $response = $null
            Write-Progress -Activity "Downloading $fileName" -Completed
            $lastError = $null
            break
        } catch {
            if ($null -ne $fs)       { try { $fs.Close()       } catch {} }
            if ($null -ne $stream)   { try { $stream.Close()   } catch {} }
            if ($null -ne $response) { try { $response.Close() } catch {} }
            Write-Progress -Activity "Downloading $fileName" -Completed
            $lastError = $_
            Write-LogWarn "Download attempt $attempt failed: $lastError" -Comp 'RocmRoll.Download'
        }
    }

    if ($lastError) {
        throw "ROCMROLL-DOWNLOAD-001: Failed to download '$Url' after $maxAttempts attempts: $lastError"
    }

    if (-not (Test-FileIntegrity -FilePath $partialFile -ExpectedSha256 $ExpectedSha256 -ExpectedSize $ExpectedSize)) {
        Remove-Item $partialFile -Force
        throw "ROCMROLL-DOWNLOAD-002: Integrity check failed after download: $Url"
    }

    Move-Item -Path $partialFile -Destination $destFile -Force
    $elapsed = ((Get-Date) - $overallStart).TotalSeconds
    Write-LogSuccess "Downloaded $fileName in $([math]::Round($elapsed,1))s" -Comp 'RocmRoll.Download'
    return $destFile
}

Export-ModuleMember -Function Get-CachedFilePath, Test-FileIntegrity, Invoke-CachedDownload
