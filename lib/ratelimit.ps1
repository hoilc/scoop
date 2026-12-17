# Per-host token bucket rate limiter.
# Each host has an independent burst capacity and token refill rate.
# One token is consumed for every HTTP request; callers wait when the bucket is empty.

$script:HostBuckets = @{}
$script:DefaultRate = @{ Burst = 20.0; PerSecond = 20.0 }
$script:HostRates = @{
    # GitHub REST API: keep well below the 900 requests/minute secondary limit.
    'api.github.com' = @{ Burst = 10.0; PerSecond = 8.0 }
    # GitHub release pages and asset downloads.
    'github.com'     = @{ Burst = 10.0; PerSecond = 5.0 }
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
