<#
.SYNOPSIS
    Azure Files Share Performance Testing Script
    
.DESCRIPTION
    This script performs comprehensive performance testing on an Azure Files share using:
    - Robocopy for throughput measurement
    - Large file copy tests (sequential I/O)
    - Small file stress tests (metadata operations)
    - Random I/O patterns
    - Concurrent multi-threaded operations
    - IOPS measurement
    
    Results are logged with timestamps and throughput calculations.
    
.PARAMETER TargetShare
    The mounted Azure Files share path (default: Z:\)
    
.PARAMETER LocalTestPath
    Local path for staging test files (default: $env:TEMP\AzFilesTest)
    
.PARAMETER LargeFileSizeMB
    Size of large test files in MB (default: 1024 = 1GB)
    
.PARAMETER SmallFileCount
    Number of small files to create (default: 1000)
    
.PARAMETER SmallFileSizeKB
    Size of small test files in KB (default: 64)
    
.PARAMETER CleanupAfterTest
    Remove test files after completion (default: $true)

.EXAMPLE
    .\Test-AzureFilesPerformance.ps1 -TargetShare "Z:\" -LargeFileSizeMB 512
    
.EXAMPLE
    .\Test-AzureFilesPerformance.ps1 -TargetShare "\\storageaccount.file.core.windows.net\fileshare" -CleanupAfterTest $false

.NOTES
    Author: Azure Files PoC Team
    Date: January 2026
    Requires: PowerShell 5.1+, Robocopy (built into Windows)
    
.LINK
    https://learn.microsoft.com/azure/storage/files/storage-files-planning
    https://learn.microsoft.com/azure/storage/files/storage-troubleshooting-files-performance
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$TargetShare = "Z:\",
    
    [Parameter(Mandatory = $false)]
    [string]$LocalTestPath = "$env:TEMP\AzFilesTest",
    
    [Parameter(Mandatory = $false)]
    [int]$LargeFileSizeMB = 1024,
    
    [Parameter(Mandatory = $false)]
    [int]$SmallFileCount = 1000,
    
    [Parameter(Mandatory = $false)]
    [int]$SmallFileSizeKB = 64,
    
    [Parameter(Mandatory = $false)]
    [bool]$CleanupAfterTest = $true
)

# ============================================================
# INITIALIZATION
# ============================================================

$ErrorActionPreference = "Stop"
$script:TestResults = @()

# Generate unique test folder name
$TestId = "PerfTest_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "_" + ([System.Guid]::NewGuid().ToString().Substring(0, 8))
$LocalTestFolder = Join-Path $LocalTestPath $TestId
$RemoteTestFolder = Join-Path $TargetShare $TestId

# Log file for results
$LogFile = Join-Path $PSScriptRoot "PerformanceTest_$TestId.log"

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry = "[$timestamp] [$Level] $Message"
    Write-Host $logEntry -ForegroundColor $(switch ($Level) { "ERROR" { "Red" } "WARN" { "Yellow" } "SUCCESS" { "Green" } "TEST" { "Cyan" } default { "White" } })
    Add-Content -Path $LogFile -Value $logEntry
}

function Write-TestHeader {
    param([string]$TestName)
    Write-Host ""
    Write-Host ("=" * 70) -ForegroundColor Magenta
    Write-Host " TEST: $TestName" -ForegroundColor Magenta
    Write-Host ("=" * 70) -ForegroundColor Magenta
    Write-Log "Starting test: $TestName" -Level "TEST"
}

function Add-TestResult {
    param(
        [string]$TestName,
        [string]$Metric,
        [double]$Value,
        [string]$Unit
    )
    $result = [PSCustomObject]@{
        TestName  = $TestName
        Metric    = $Metric
        Value     = [math]::Round($Value, 2)
        Unit      = $Unit
        Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    }
    $script:TestResults += $result
    Write-Log "$TestName - $Metric : $([math]::Round($Value, 2)) $Unit" -Level "SUCCESS"
}

function Get-RandomBytes {
    param([int]$SizeBytes)
    $bytes = New-Object byte[] $SizeBytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    return $bytes
}

function New-RandomFile {
    param(
        [string]$Path,
        [long]$SizeBytes
    )
    
    $bufferSize = 1MB
    $remaining = $SizeBytes
    
    $fileStream = [System.IO.File]::Create($Path)
    try {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $buffer = New-Object byte[] $bufferSize
        
        while ($remaining -gt 0) {
            $writeSize = [math]::Min($remaining, $bufferSize)
            if ($writeSize -lt $bufferSize) {
                $buffer = New-Object byte[] $writeSize
            }
            $rng.GetBytes($buffer)
            $fileStream.Write($buffer, 0, $writeSize)
            $remaining -= $writeSize
        }
    }
    finally {
        $fileStream.Close()
        $fileStream.Dispose()
    }
}

function Parse-RobocopyLog {
    param([string]$LogContent)
    
    $result = @{
        BytesCopied = 0
        FilesCopied = 0
        SpeedBytesPerSec = 0
        Duration = [TimeSpan]::Zero
    }
    
    # Parse speed (e.g., "Speed : 125.456 MegaBytes/min")
    if ($LogContent -match "Speed\s*:\s*([\d.]+)\s*MegaBytes/min") {
        $mbPerMin = [double]$Matches[1]
        $result.SpeedBytesPerSec = ($mbPerMin * 1MB) / 60
    }
    elseif ($LogContent -match "Speed\s*:\s*([\d.]+)\s*Bytes/sec") {
        $result.SpeedBytesPerSec = [double]$Matches[1]
    }
    
    # Parse bytes copied
    if ($LogContent -match "Bytes\s*:\s*([\d.]+)\s*[mgk]?\s") {
        $result.BytesCopied = [long]$Matches[1]
    }
    
    # Parse files copied
    if ($LogContent -match "Files\s*:\s*(\d+)") {
        $result.FilesCopied = [int]$Matches[1]
    }
    
    return $result
}

# ============================================================
# PRE-FLIGHT CHECKS
# ============================================================

Write-Host ""
Write-Host ("=" * 70) -ForegroundColor Cyan
Write-Host " AZURE FILES PERFORMANCE TEST SUITE" -ForegroundColor Cyan
Write-Host " Test ID: $TestId" -ForegroundColor Cyan
Write-Host ("=" * 70) -ForegroundColor Cyan
Write-Host ""

Write-Log "Performance test started - Test ID: $TestId"
Write-Log "Target Share: $TargetShare"
Write-Log "Local Test Path: $LocalTestFolder"
Write-Log "Large File Size: $LargeFileSizeMB MB"
Write-Log "Small File Count: $SmallFileCount"
Write-Log "Small File Size: $SmallFileSizeKB KB"

# Verify target share is accessible
Write-Host "Verifying target share accessibility..." -ForegroundColor Yellow
if (-not (Test-Path $TargetShare)) {
    Write-Log "ERROR: Target share '$TargetShare' is not accessible" -Level "ERROR"
    Write-Host "Please ensure the Azure Files share is mounted to $TargetShare" -ForegroundColor Red
    exit 1
}
Write-Log "Target share verified: $TargetShare" -Level "SUCCESS"

# Create test directories
Write-Host "Creating test directories..."
New-Item -Path $LocalTestFolder -ItemType Directory -Force | Out-Null
New-Item -Path $RemoteTestFolder -ItemType Directory -Force | Out-Null
Write-Log "Test directories created"

# Get share info
try {
    $shareInfo = Get-PSDrive -Name ($TargetShare.Substring(0,1)) -ErrorAction SilentlyContinue
    if ($shareInfo) {
        Write-Log "Share Free Space: $([math]::Round($shareInfo.Free / 1GB, 2)) GB"
    }
} catch { }

# ============================================================
# TEST 1: LARGE FILE SEQUENTIAL WRITE (Upload)
# ============================================================

Write-TestHeader "Large File Sequential Write ($LargeFileSizeMB MB)"

$largeFileName = "LargeTestFile_${LargeFileSizeMB}MB.bin"
$localLargeFile = Join-Path $LocalTestFolder $largeFileName

Write-Host "Creating $LargeFileSizeMB MB test file locally..." -ForegroundColor Yellow
$createStart = Get-Date
New-RandomFile -Path $localLargeFile -SizeBytes ($LargeFileSizeMB * 1MB)
$createDuration = (Get-Date) - $createStart
Write-Log "Local file created in $([math]::Round($createDuration.TotalSeconds, 2)) seconds"

# Robocopy upload with detailed logging
Write-Host "Uploading large file to Azure Files share..." -ForegroundColor Yellow
$robocopyLog = Join-Path $LocalTestFolder "robocopy_largeupload.log"

$uploadStart = Get-Date
$robocopyArgs = @(
    $LocalTestFolder,
    $RemoteTestFolder,
    $largeFileName,
    "/Z",           # Restartable mode
    "/J",           # Unbuffered I/O (better for large files)
    "/MT:8",        # 8 threads
    "/NP",          # No progress
    "/NDL",         # No directory list
    "/LOG:$robocopyLog"
)
$robocopyResult = & robocopy @robocopyArgs
$uploadDuration = (Get-Date) - $uploadStart

$uploadMBps = $LargeFileSizeMB / $uploadDuration.TotalSeconds
Add-TestResult -TestName "Large File Upload" -Metric "Throughput" -Value $uploadMBps -Unit "MB/s"
Add-TestResult -TestName "Large File Upload" -Metric "Duration" -Value $uploadDuration.TotalSeconds -Unit "seconds"

# ============================================================
# TEST 2: LARGE FILE SEQUENTIAL READ (Download)
# ============================================================

Write-TestHeader "Large File Sequential Read ($LargeFileSizeMB MB)"

$downloadFolder = Join-Path $LocalTestFolder "Download"
New-Item -Path $downloadFolder -ItemType Directory -Force | Out-Null

$robocopyLog = Join-Path $LocalTestFolder "robocopy_largedownload.log"

Write-Host "Downloading large file from Azure Files share..." -ForegroundColor Yellow
$downloadStart = Get-Date
$robocopyArgs = @(
    $RemoteTestFolder,
    $downloadFolder,
    $largeFileName,
    "/Z",
    "/J",
    "/MT:8",
    "/NP",
    "/NDL",
    "/LOG:$robocopyLog"
)
$robocopyResult = & robocopy @robocopyArgs
$downloadDuration = (Get-Date) - $downloadStart

$downloadMBps = $LargeFileSizeMB / $downloadDuration.TotalSeconds
Add-TestResult -TestName "Large File Download" -Metric "Throughput" -Value $downloadMBps -Unit "MB/s"
Add-TestResult -TestName "Large File Download" -Metric "Duration" -Value $downloadDuration.TotalSeconds -Unit "seconds"

# ============================================================
# TEST 3: SMALL FILES STRESS TEST (Metadata Operations)
# ============================================================

Write-TestHeader "Small Files Stress Test ($SmallFileCount files x $SmallFileSizeKB KB)"

$smallFilesFolder = Join-Path $LocalTestFolder "SmallFiles"
New-Item -Path $smallFilesFolder -ItemType Directory -Force | Out-Null

# Create small files locally
Write-Host "Creating $SmallFileCount small files locally..." -ForegroundColor Yellow
$smallFileCreateStart = Get-Date

$smallFileData = Get-RandomBytes -SizeBytes ($SmallFileSizeKB * 1KB)
for ($i = 1; $i -le $SmallFileCount; $i++) {
    $fileName = "SmallFile_$($i.ToString('D5')).bin"
    $filePath = Join-Path $smallFilesFolder $fileName
    [System.IO.File]::WriteAllBytes($filePath, $smallFileData)
    
    if ($i % 100 -eq 0) {
        Write-Host "  Created $i / $SmallFileCount files..." -ForegroundColor Gray
    }
}
$smallFileCreateDuration = (Get-Date) - $smallFileCreateStart
Write-Log "Created $SmallFileCount small files locally in $([math]::Round($smallFileCreateDuration.TotalSeconds, 2)) seconds"

# Upload small files with Robocopy
$remoteSmallFilesFolder = Join-Path $RemoteTestFolder "SmallFiles"
$robocopyLog = Join-Path $LocalTestFolder "robocopy_smallupload.log"

Write-Host "Uploading $SmallFileCount small files to Azure Files share..." -ForegroundColor Yellow
$smallUploadStart = Get-Date
$robocopyArgs = @(
    $smallFilesFolder,
    $remoteSmallFilesFolder,
    "/E",           # Include subdirectories
    "/MT:16",       # 16 threads for small files
    "/NP",
    "/NDL",
    "/LOG:$robocopyLog"
)
$robocopyResult = & robocopy @robocopyArgs
$smallUploadDuration = (Get-Date) - $smallUploadStart

$filesPerSecUpload = $SmallFileCount / $smallUploadDuration.TotalSeconds
$totalSmallDataMB = ($SmallFileCount * $SmallFileSizeKB) / 1024
$smallUploadMBps = $totalSmallDataMB / $smallUploadDuration.TotalSeconds

Add-TestResult -TestName "Small Files Upload" -Metric "Files/Second" -Value $filesPerSecUpload -Unit "files/s"
Add-TestResult -TestName "Small Files Upload" -Metric "Throughput" -Value $smallUploadMBps -Unit "MB/s"
Add-TestResult -TestName "Small Files Upload" -Metric "Duration" -Value $smallUploadDuration.TotalSeconds -Unit "seconds"

# ============================================================
# TEST 4: SMALL FILES DOWNLOAD
# ============================================================

Write-TestHeader "Small Files Download Test"

$smallDownloadFolder = Join-Path $LocalTestFolder "SmallFilesDownload"
New-Item -Path $smallDownloadFolder -ItemType Directory -Force | Out-Null

$robocopyLog = Join-Path $LocalTestFolder "robocopy_smalldownload.log"

Write-Host "Downloading $SmallFileCount small files from Azure Files share..." -ForegroundColor Yellow
$smallDownloadStart = Get-Date
$robocopyArgs = @(
    $remoteSmallFilesFolder,
    $smallDownloadFolder,
    "/E",
    "/MT:16",
    "/NP",
    "/NDL",
    "/LOG:$robocopyLog"
)
$robocopyResult = & robocopy @robocopyArgs
$smallDownloadDuration = (Get-Date) - $smallDownloadStart

$filesPerSecDownload = $SmallFileCount / $smallDownloadDuration.TotalSeconds
$smallDownloadMBps = $totalSmallDataMB / $smallDownloadDuration.TotalSeconds

Add-TestResult -TestName "Small Files Download" -Metric "Files/Second" -Value $filesPerSecDownload -Unit "files/s"
Add-TestResult -TestName "Small Files Download" -Metric "Throughput" -Value $smallDownloadMBps -Unit "MB/s"
Add-TestResult -TestName "Small Files Download" -Metric "Duration" -Value $smallDownloadDuration.TotalSeconds -Unit "seconds"

# ============================================================
# TEST 5: FILE CREATION LATENCY (IOPS)
# ============================================================

Write-TestHeader "File Creation Latency Test (100 files)"

$latencyTestFolder = Join-Path $RemoteTestFolder "LatencyTest"
New-Item -Path $latencyTestFolder -ItemType Directory -Force | Out-Null

$createLatencies = @()
$testFileCount = 100

Write-Host "Measuring file creation latency on remote share..." -ForegroundColor Yellow
for ($i = 1; $i -le $testFileCount; $i++) {
    $fileName = Join-Path $latencyTestFolder "LatencyFile_$i.txt"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllText($fileName, "Latency test content - $(Get-Date)")
    $sw.Stop()
    $createLatencies += $sw.Elapsed.TotalMilliseconds
}

$avgCreateLatency = ($createLatencies | Measure-Object -Average).Average
$minCreateLatency = ($createLatencies | Measure-Object -Minimum).Minimum
$maxCreateLatency = ($createLatencies | Measure-Object -Maximum).Maximum
$p95CreateLatency = ($createLatencies | Sort-Object)[[int]($testFileCount * 0.95)]

Add-TestResult -TestName "File Creation Latency" -Metric "Average" -Value $avgCreateLatency -Unit "ms"
Add-TestResult -TestName "File Creation Latency" -Metric "Min" -Value $minCreateLatency -Unit "ms"
Add-TestResult -TestName "File Creation Latency" -Metric "Max" -Value $maxCreateLatency -Unit "ms"
Add-TestResult -TestName "File Creation Latency" -Metric "P95" -Value $p95CreateLatency -Unit "ms"

$createIOPS = 1000 / $avgCreateLatency
Add-TestResult -TestName "File Creation" -Metric "IOPS" -Value $createIOPS -Unit "ops/s"

# ============================================================
# TEST 6: FILE READ LATENCY
# ============================================================

Write-TestHeader "File Read Latency Test"

$readLatencies = @()

Write-Host "Measuring file read latency on remote share..." -ForegroundColor Yellow
$testFiles = Get-ChildItem -Path $latencyTestFolder -File | Select-Object -First $testFileCount

foreach ($file in $testFiles) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $content = [System.IO.File]::ReadAllText($file.FullName)
    $sw.Stop()
    $readLatencies += $sw.Elapsed.TotalMilliseconds
}

$avgReadLatency = ($readLatencies | Measure-Object -Average).Average
$minReadLatency = ($readLatencies | Measure-Object -Minimum).Minimum
$maxReadLatency = ($readLatencies | Measure-Object -Maximum).Maximum
$p95ReadLatency = ($readLatencies | Sort-Object)[[int]($testFileCount * 0.95)]

Add-TestResult -TestName "File Read Latency" -Metric "Average" -Value $avgReadLatency -Unit "ms"
Add-TestResult -TestName "File Read Latency" -Metric "Min" -Value $minReadLatency -Unit "ms"
Add-TestResult -TestName "File Read Latency" -Metric "Max" -Value $maxReadLatency -Unit "ms"
Add-TestResult -TestName "File Read Latency" -Metric "P95" -Value $p95ReadLatency -Unit "ms"

$readIOPS = 1000 / $avgReadLatency
Add-TestResult -TestName "File Read" -Metric "IOPS" -Value $readIOPS -Unit "ops/s"

# ============================================================
# TEST 7: DIRECTORY ENUMERATION
# ============================================================

Write-TestHeader "Directory Enumeration Test"

Write-Host "Measuring directory enumeration performance..." -ForegroundColor Yellow

# List small files directory
$enumStart = Get-Date
$fileList = Get-ChildItem -Path $remoteSmallFilesFolder -File
$enumDuration = (Get-Date) - $enumStart

$enumFilesPerSec = $fileList.Count / $enumDuration.TotalSeconds

Add-TestResult -TestName "Directory Enumeration" -Metric "Files Listed" -Value $fileList.Count -Unit "files"
Add-TestResult -TestName "Directory Enumeration" -Metric "Duration" -Value ($enumDuration.TotalMilliseconds) -Unit "ms"
Add-TestResult -TestName "Directory Enumeration" -Metric "Rate" -Value $enumFilesPerSec -Unit "files/s"

# ============================================================
# TEST 8: RANDOM I/O PATTERN
# ============================================================

Write-TestHeader "Random I/O Pattern Test"

$randomIOFile = Join-Path $RemoteTestFolder "RandomIO_Test.bin"
$randomIOSize = 100MB
$blockSize = 64KB
$randomOps = 100

Write-Host "Creating $([math]::Round($randomIOSize / 1MB, 0)) MB file for random I/O..." -ForegroundColor Yellow

# Create file for random I/O
$fs = [System.IO.File]::Create($randomIOFile)
$buffer = New-Object byte[] $blockSize
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$blocksToWrite = $randomIOSize / $blockSize

for ($i = 0; $i -lt $blocksToWrite; $i++) {
    $rng.GetBytes($buffer)
    $fs.Write($buffer, 0, $blockSize)
}
$fs.Close()
$fs.Dispose()

# Random read test
Write-Host "Performing $randomOps random read operations..." -ForegroundColor Yellow
$randomReadLatencies = @()
$maxPosition = $randomIOSize - $blockSize

$fs = [System.IO.File]::Open($randomIOFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read)
$random = New-Object System.Random

for ($i = 0; $i -lt $randomOps; $i++) {
    $position = $random.Next(0, [int]($maxPosition / $blockSize)) * $blockSize
    
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $fs.Seek($position, [System.IO.SeekOrigin]::Begin) | Out-Null
    $bytesRead = $fs.Read($buffer, 0, $blockSize)
    $sw.Stop()
    
    $randomReadLatencies += $sw.Elapsed.TotalMilliseconds
}
$fs.Close()
$fs.Dispose()

$avgRandomReadLatency = ($randomReadLatencies | Measure-Object -Average).Average
$randomReadIOPS = 1000 / $avgRandomReadLatency

Add-TestResult -TestName "Random Read (64KB)" -Metric "Average Latency" -Value $avgRandomReadLatency -Unit "ms"
Add-TestResult -TestName "Random Read (64KB)" -Metric "IOPS" -Value $randomReadIOPS -Unit "ops/s"

# Random write test
Write-Host "Performing $randomOps random write operations..." -ForegroundColor Yellow
$randomWriteLatencies = @()

$fs = [System.IO.File]::Open($randomIOFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write)

for ($i = 0; $i -lt $randomOps; $i++) {
    $position = $random.Next(0, [int]($maxPosition / $blockSize)) * $blockSize
    $rng.GetBytes($buffer)
    
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $fs.Seek($position, [System.IO.SeekOrigin]::Begin) | Out-Null
    $fs.Write($buffer, 0, $blockSize)
    $fs.Flush()
    $sw.Stop()
    
    $randomWriteLatencies += $sw.Elapsed.TotalMilliseconds
}
$fs.Close()
$fs.Dispose()

$avgRandomWriteLatency = ($randomWriteLatencies | Measure-Object -Average).Average
$randomWriteIOPS = 1000 / $avgRandomWriteLatency

Add-TestResult -TestName "Random Write (64KB)" -Metric "Average Latency" -Value $avgRandomWriteLatency -Unit "ms"
Add-TestResult -TestName "Random Write (64KB)" -Metric "IOPS" -Value $randomWriteIOPS -Unit "ops/s"

# ============================================================
# TEST 9: CONCURRENT OPERATIONS
# ============================================================

Write-TestHeader "Concurrent Operations Test (Multi-threaded)"

$concurrentFolder = Join-Path $RemoteTestFolder "ConcurrentTest"
New-Item -Path $concurrentFolder -ItemType Directory -Force | Out-Null

$threadCount = 8
$filesPerThread = 50
$fileSize = 1MB

Write-Host "Running $threadCount concurrent threads, $filesPerThread files each..." -ForegroundColor Yellow

$concurrentStart = Get-Date

$jobs = 1..$threadCount | ForEach-Object {
    $threadId = $_
    Start-Job -ScriptBlock {
        param($folder, $threadId, $filesPerThread, $fileSize)
        
        $buffer = New-Object byte[] $fileSize
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        
        for ($i = 1; $i -le $filesPerThread; $i++) {
            $fileName = Join-Path $folder "Thread${threadId}_File${i}.bin"
            $rng.GetBytes($buffer)
            [System.IO.File]::WriteAllBytes($fileName, $buffer)
        }
        
        return @{
            ThreadId = $threadId
            FilesWritten = $filesPerThread
        }
    } -ArgumentList $concurrentFolder, $threadId, $filesPerThread, $fileSize
}

$results = $jobs | Wait-Job | Receive-Job
$jobs | Remove-Job

$concurrentDuration = (Get-Date) - $concurrentStart
$totalConcurrentFiles = $threadCount * $filesPerThread
$totalConcurrentMB = ($totalConcurrentFiles * $fileSize) / 1MB
$concurrentMBps = $totalConcurrentMB / $concurrentDuration.TotalSeconds
$concurrentFilesPerSec = $totalConcurrentFiles / $concurrentDuration.TotalSeconds

Add-TestResult -TestName "Concurrent Write ($threadCount threads)" -Metric "Throughput" -Value $concurrentMBps -Unit "MB/s"
Add-TestResult -TestName "Concurrent Write ($threadCount threads)" -Metric "Files/Second" -Value $concurrentFilesPerSec -Unit "files/s"
Add-TestResult -TestName "Concurrent Write ($threadCount threads)" -Metric "Total Duration" -Value $concurrentDuration.TotalSeconds -Unit "seconds"

# ============================================================
# TEST 10: FILE APPEND OPERATIONS
# ============================================================

Write-TestHeader "File Append Operations Test"

$appendFile = Join-Path $RemoteTestFolder "AppendTest.log"
$appendIterations = 100
$appendData = "Log entry: $(Get-Date -Format 'o') - This is a test log entry with some content to simulate real-world append operations.`r`n"

Write-Host "Performing $appendIterations append operations..." -ForegroundColor Yellow

$appendLatencies = @()
for ($i = 1; $i -le $appendIterations; $i++) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Add-Content -Path $appendFile -Value $appendData
    $sw.Stop()
    $appendLatencies += $sw.Elapsed.TotalMilliseconds
}

$avgAppendLatency = ($appendLatencies | Measure-Object -Average).Average
$appendIOPS = 1000 / $avgAppendLatency

Add-TestResult -TestName "File Append" -Metric "Average Latency" -Value $avgAppendLatency -Unit "ms"
Add-TestResult -TestName "File Append" -Metric "IOPS" -Value $appendIOPS -Unit "ops/s"

# ============================================================
# TEST 11: FILE RENAME/MOVE OPERATIONS
# ============================================================

Write-TestHeader "File Rename Operations Test"

$renameFolder = Join-Path $RemoteTestFolder "RenameTest"
New-Item -Path $renameFolder -ItemType Directory -Force | Out-Null

$renameCount = 50
$renameLatencies = @()

# Create files to rename
Write-Host "Creating and renaming $renameCount files..." -ForegroundColor Yellow
for ($i = 1; $i -le $renameCount; $i++) {
    $originalName = Join-Path $renameFolder "Original_$i.txt"
    $newName = Join-Path $renameFolder "Renamed_$i.txt"
    
    [System.IO.File]::WriteAllText($originalName, "Rename test content")
    
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Move-Item -Path $originalName -Destination $newName
    $sw.Stop()
    
    $renameLatencies += $sw.Elapsed.TotalMilliseconds
}

$avgRenameLatency = ($renameLatencies | Measure-Object -Average).Average
$renameIOPS = 1000 / $avgRenameLatency

Add-TestResult -TestName "File Rename" -Metric "Average Latency" -Value $avgRenameLatency -Unit "ms"
Add-TestResult -TestName "File Rename" -Metric "IOPS" -Value $renameIOPS -Unit "ops/s"

# ============================================================
# TEST 12: FILE DELETE OPERATIONS
# ============================================================

Write-TestHeader "File Delete Operations Test"

$deleteLatencies = @()
$filesToDelete = Get-ChildItem -Path $renameFolder -File

Write-Host "Deleting $($filesToDelete.Count) files..." -ForegroundColor Yellow
foreach ($file in $filesToDelete) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Remove-Item -Path $file.FullName -Force
    $sw.Stop()
    $deleteLatencies += $sw.Elapsed.TotalMilliseconds
}

$avgDeleteLatency = ($deleteLatencies | Measure-Object -Average).Average
$deleteIOPS = 1000 / $avgDeleteLatency

Add-TestResult -TestName "File Delete" -Metric "Average Latency" -Value $avgDeleteLatency -Unit "ms"
Add-TestResult -TestName "File Delete" -Metric "IOPS" -Value $deleteIOPS -Unit "ops/s"

# ============================================================
# RESULTS SUMMARY
# ============================================================

Write-Host ""
Write-Host ("=" * 70) -ForegroundColor Green
Write-Host " PERFORMANCE TEST RESULTS SUMMARY" -ForegroundColor Green
Write-Host " Test ID: $TestId" -ForegroundColor Green
Write-Host ("=" * 70) -ForegroundColor Green
Write-Host ""

# Group and display results
$groupedResults = $script:TestResults | Group-Object -Property TestName

foreach ($group in $groupedResults) {
    Write-Host "[$($group.Name)]" -ForegroundColor Cyan
    foreach ($result in $group.Group) {
        Write-Host "  $($result.Metric): $($result.Value) $($result.Unit)"
    }
    Write-Host ""
}

# Export results to CSV
$csvFile = Join-Path $PSScriptRoot "PerformanceResults_$TestId.csv"
$script:TestResults | Export-Csv -Path $csvFile -NoTypeInformation
Write-Host "Results exported to: $csvFile" -ForegroundColor Yellow

# Performance recommendations
Write-Host ("=" * 70) -ForegroundColor Yellow
Write-Host " PERFORMANCE ANALYSIS" -ForegroundColor Yellow
Write-Host ("=" * 70) -ForegroundColor Yellow
Write-Host ""

# Analyze results and provide recommendations
$largeUploadResult = $script:TestResults | Where-Object { $_.TestName -eq "Large File Upload" -and $_.Metric -eq "Throughput" }
$smallUploadResult = $script:TestResults | Where-Object { $_.TestName -eq "Small Files Upload" -and $_.Metric -eq "Files/Second" }
$createLatencyResult = $script:TestResults | Where-Object { $_.TestName -eq "File Creation Latency" -and $_.Metric -eq "Average" }

if ($largeUploadResult.Value -lt 50) {
    Write-Host "WARNING: Large file throughput is below 50 MB/s" -ForegroundColor Yellow
    Write-Host "  Consider: Premium tier, or check network bandwidth" -ForegroundColor Gray
} else {
    Write-Host "GOOD: Large file throughput is acceptable ($($largeUploadResult.Value) MB/s)" -ForegroundColor Green
}

if ($smallUploadResult.Value -lt 50) {
    Write-Host "WARNING: Small file operations may be slow" -ForegroundColor Yellow
    Write-Host "  Consider: Batching operations, or Premium tier for lower latency" -ForegroundColor Gray
} else {
    Write-Host "GOOD: Small file operations are acceptable ($($smallUploadResult.Value) files/s)" -ForegroundColor Green
}

if ($createLatencyResult.Value -gt 50) {
    Write-Host "WARNING: High file creation latency ($($createLatencyResult.Value) ms)" -ForegroundColor Yellow
    Write-Host "  Consider: Premium tier for lower latency, or check VPN performance" -ForegroundColor Gray
} else {
    Write-Host "GOOD: File creation latency is acceptable ($($createLatencyResult.Value) ms)" -ForegroundColor Green
}

Write-Host ""
Write-Host "Reference: https://learn.microsoft.com/azure/storage/files/storage-troubleshooting-files-performance" -ForegroundColor Gray
Write-Host ""

# ============================================================
# CLEANUP
# ============================================================

if ($CleanupAfterTest) {
    Write-Host "Cleaning up test files..." -ForegroundColor Yellow
    
    try {
        Remove-Item -Path $RemoteTestFolder -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $LocalTestFolder -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Cleanup completed" -ForegroundColor Green
    } catch {
        Write-Host "Warning: Some test files may remain. Manual cleanup recommended." -ForegroundColor Yellow
    }
} else {
    Write-Host "Cleanup skipped. Test files remain at:" -ForegroundColor Yellow
    Write-Host "  Local:  $LocalTestFolder" -ForegroundColor Gray
    Write-Host "  Remote: $RemoteTestFolder" -ForegroundColor Gray
}

Write-Host ""
Write-Host ("=" * 70) -ForegroundColor Green
Write-Host " TEST COMPLETE" -ForegroundColor Green
Write-Host " Log file: $LogFile" -ForegroundColor Green
Write-Host " CSV results: $csvFile" -ForegroundColor Green
Write-Host ("=" * 70) -ForegroundColor Green
