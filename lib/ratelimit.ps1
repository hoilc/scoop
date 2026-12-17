# HTTP helpers: per-host token bucket rate limiting and download timeouts.
# Each host has an independent burst capacity and token refill rate.
# One token is consumed for every HTTP request; callers wait when the bucket is empty.

# A download gets at least 60 seconds, with a size allowance of five minutes
# per GiB. The larger of the two values is used, so slow but healthy large
# downloads are allowed to finish while stalled transfers are still aborted.
$script:DownloadTimeoutBaseSeconds = 60
$script:DownloadTimeoutBytesPerSecond = 1GB / 300

$script:HostBuckets = @{}
$script:DefaultRate = @{ Burst = 20.0; PerSecond = 20.0 }
$script:HostRates = @{
    # GitHub REST API: keep well below the 900 requests/minute secondary limit.
    'api.github.com' = @{ Burst = 10.0; PerSecond = 7.0 }
    # GitHub release pages and asset downloads.
    'github.com'     = @{ Burst = 10.0; PerSecond = 3.0 }
}

function Get-HostBucket([string] $Url) {
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    try { $HostName = ([System.Uri] $Url).Host.ToLowerInvariant() } catch { return $null }
    if ([string]::IsNullOrWhiteSpace($HostName)) { return $null }
    if ($HostName.StartsWith('www.')) { $HostName = $HostName.Substring(4) }

    if (!$script:HostBuckets.ContainsKey($HostName)) {
        $Rate = $script:HostRates[$HostName]
        if (!$Rate) {
            if ($HostName -like '*.github.com' -or $HostName -like '*.githubusercontent.com') {
                $Rate = @{ Burst = 10.0; PerSecond = 5.0 }
            } else {
                $Rate = $script:DefaultRate
            }
        }

        $script:HostBuckets[$HostName] = [pscustomobject]@{
            Burst        = [double] $Rate.Burst
            PerSecond    = [double] $Rate.PerSecond
            Tokens       = [double] $Rate.Burst
            Last         = [DateTime]::UtcNow
            BlockedUntil = [DateTime]::MinValue
        }
    }
    return $script:HostBuckets[$HostName]
}

function Wait-HostToken([string] $Url) {
    $Bucket = Get-HostBucket $Url
    if ($null -eq $Bucket) { return }

    while ($true) {
        $Now = [DateTime]::UtcNow
        if ($Bucket.BlockedUntil -gt $Now) {
            $WaitMs = [int][Math]::Ceiling(($Bucket.BlockedUntil - $Now).TotalMilliseconds)
            Start-Sleep -Milliseconds ([Math]::Max(1, $WaitMs))
            continue
        }
        if ($Bucket.BlockedUntil -ne [DateTime]::MinValue) {
            $Bucket.BlockedUntil = [DateTime]::MinValue
        }

        $Elapsed = ($Now - $Bucket.Last).TotalSeconds
        $Bucket.Tokens = [Math]::Min($Bucket.Burst, $Bucket.Tokens + $Elapsed * $Bucket.PerSecond)
        $Bucket.Last = $Now

        if ($Bucket.Tokens -ge 1.0) {
            $Bucket.Tokens -= 1.0
            return
        }

        $WaitMs = [int][Math]::Ceiling((1.0 - $Bucket.Tokens) / $Bucket.PerSecond * 1000)
        Start-Sleep -Milliseconds ([Math]::Max(1, $WaitMs))
    }
}

function Set-HostCooldown([string] $Url, [int] $Seconds) {
    $Bucket = Get-HostBucket $Url
    if ($null -eq $Bucket) { return }
    if ($Seconds -lt 1) { $Seconds = 1 }
    $Now = [DateTime]::UtcNow
    $Bucket.Tokens = 0.0
    $Bucket.Last = $Now
    $Bucket.BlockedUntil = $Now.AddSeconds($Seconds)
}

function Get-DownloadTimeoutMilliseconds([long] $ContentLength) {
    $Timeout = [long] $script:DownloadTimeoutBaseSeconds * 1000
    if ($ContentLength -gt 0) {
        $SizeTimeout = [long] [Math]::Ceiling($ContentLength / [double] $script:DownloadTimeoutBytesPerSecond) * 1000
        if ($SizeTimeout -gt $Timeout) { $Timeout = $SizeTimeout }
    }
    if ($Timeout -gt [int]::MaxValue) { $Timeout = [int]::MaxValue }
    return [int] $Timeout
}

function New-DownloadTimeoutException([int] $TimeoutMilliseconds) {
    $Seconds = [Math]::Ceiling($TimeoutMilliseconds / 1000.0)
    return New-Object System.Net.WebException -ArgumentList @(
        "Download timed out after $Seconds seconds.",
        [System.Net.WebExceptionStatus]::Timeout
    )
}

function Read-StreamWithTimeout($Stream, [byte[]] $Buffer, [DateTime] $Deadline, [int] $TimeoutMilliseconds) {
    $Remaining = [int] [Math]::Ceiling(($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
    if ($Remaining -le 0) { throw (New-DownloadTimeoutException $TimeoutMilliseconds) }

    $ReadTask = $Stream.ReadAsync($Buffer, 0, $Buffer.Length)
    if (-not $ReadTask.Wait($Remaining)) {
        throw (New-DownloadTimeoutException $TimeoutMilliseconds)
    }
    return $ReadTask.Result
}

function Invoke-WebDownload([string] $Url, [string] $Referer, [string] $UserAgent) {
    $Request = [System.Net.WebRequest]::Create($Url)
    if ($Request -is [System.Net.HttpWebRequest]) {
        $Request.Timeout = Get-DownloadTimeoutMilliseconds 0
        # The read loop below enforces the actual, content-length-aware timeout.
        $Request.ReadWriteTimeout = [int]::MaxValue
        if ($UserAgent) { $Request.UserAgent = $UserAgent }
        if ($Referer) { $Request.Referer = $Referer }
    }

    try {
        $Response = $Request.GetResponse()
    } catch [System.Net.WebException] {
        $Exception = $_.Exception
        if ($Exception.Response -and (([int]$Exception.Response.StatusCode -eq 403) -or ([int]$Exception.Response.StatusCode -eq 429))) {
            $RetryAfter = 60
            if ($Exception.Response.Headers['Retry-After'] -match '^\d+$') { $RetryAfter = [int]$Exception.Response.Headers['Retry-After'] }
            Set-HostCooldown $Url $RetryAfter
        }
        throw
    }

    $Stream = $null
    $Memory = New-Object System.IO.MemoryStream
    try {
        $Timeout = Get-DownloadTimeoutMilliseconds $Response.ContentLength
        $Deadline = [DateTime]::UtcNow.AddMilliseconds($Timeout)
        $Stream = $Response.GetResponseStream()
        $Buffer = New-Object byte[] 81920

        while (($Read = Read-StreamWithTimeout $Stream $Buffer $Deadline $Timeout) -gt 0) {
            $Memory.Write($Buffer, 0, $Read)
        }

        return [pscustomobject] @{
            Content         = $Memory.ToArray()
            ResponseHeaders = $Response.Headers
        }
    } finally {
        if ($null -ne $Stream) { $Stream.Dispose() }
        $Memory.Dispose()
        $Response.Dispose()
    }
}
