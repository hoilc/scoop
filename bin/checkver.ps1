<#
.SYNOPSIS
    Check manifest for a newer version.
.DESCRIPTION
    Checks websites for newer versions using an (optional) regular expression defined in the manifest.
.PARAMETER App
    Manifest name(s) to search.
    Placeholders and comma-separated values are supported.
.PARAMETER Dir
    Where to search for manifest(s).
.PARAMETER Update
    Update given manifest
.PARAMETER ForceUpdate
    Update given manifest(s) even when there is no new version.
    Useful for hash updates.
.PARAMETER SkipUpdated
    Updated manifests will not be shown.
.PARAMETER Version
    Update manifest to specific version.
.PARAMETER ThrowError
    Throw error as exception instead of just printing it.
.NOTES
    SCOOP_CHECKVER_SKIP_FILE optionally points to a text file with one skip key per line:
    a lowercase manifest name, or a lowercase manifest name followed by @ and the exact version.
    SCOOP_CHECKVER_ERRORS_FILE receives a checkver-started JSON object per invocation,
    type=failure objects with a reason, type=update-succeeded objects after a successful
    autoupdate, and type=acknowledged-skip objects when an ACK skips a manifest or version.
    An empty failure version means checkver failed before finding a usable target version.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1
    Check all manifest inside default directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -SkipUpdated
    Check all manifest inside default directory (list only outdated manifests).
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -Update
    Check all manifests and update All outdated manifests.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP
    Check manifest APP.json inside default directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -Update
    Check manifest APP.json and update, if there is newer version.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -ForceUpdate
    Check manifest APP.json and update, even if there is no new version.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -Update -Version VER
    Check manifest APP.json and update, using version VER
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP DIR
    Check manifest APP.json inside ./DIR directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -Dir DIR
    Check all manifests inside ./DIR directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP DIR -Update
    Check manifest APP.json inside ./DIR directory and update if there is newer version.
#>
param(
    [String[]] $App = @('*'),
    [ValidateScript( {
        if (!(Test-Path $_ -Type Container)) {
            throw "$_ is not a directory!"
        } else {
            $true
        }
    })]
    [String] $Dir,
    [Switch] $Update,
    [Switch] $ForceUpdate,
    [Switch] $SkipUpdated,
    [String] $Version = '',
    [Switch] $ThrowError
)

. "$PSScriptRoot\..\lib\core.ps1"
. "$PSScriptRoot\..\lib\autoupdate.ps1"
. "$PSScriptRoot\..\lib\manifest.ps1"
. "$PSScriptRoot\..\lib\buckets.ps1"
. "$PSScriptRoot\..\lib\json.ps1"
. "$PSScriptRoot\..\lib\versions.ps1"
. "$PSScriptRoot\..\lib\install.ps1" # needed for hash generation

$apps = @($App | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($apps.Count -eq 1 -and $apps[0] -ne '*' -and (Test-Path $apps[0] -PathType Leaf)) {
    $Dir = Split-Path $apps[0]
    $files = Get-ChildItem $Dir -Filter (Split-Path $apps[0] -Leaf)
} elseif ($Dir) {
    $Dir = Convert-Path $Dir
    $seenFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $files = @(foreach ($appPattern in $apps) {
        Get-ChildItem $Dir -Filter "$appPattern.json" -Recurse | Where-Object { $seenFiles.Add($_.FullName) }
    })
} else {
    throw "'-Dir' parameter required if '-App' is not a filepath!"
}

$GitHubToken = Get-GitHubToken

# don't use $Version with multiple apps or wildcard
if (($apps.Count -ne 1 -or $apps[0] -eq '*') -and $Version -ne '') {
    throw "Don't use '-Version' with multiple apps or '-App *'!"
}

$checkverSkips = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
if ($env:SCOOP_CHECKVER_SKIP_FILE) {
    foreach ($skipKey in [System.IO.File]::ReadLines($env:SCOOP_CHECKVER_SKIP_FILE)) {
        $null = $checkverSkips.Add($skipKey)
    }
}

$checkverErrorsFile = $env:SCOOP_CHECKVER_ERRORS_FILE
if ($checkverErrorsFile) {
    $startRecord = @{ type = 'checkver-started'; app = ($apps -join ',') } | ConvertTo-Json -Compress
    [System.IO.File]::AppendAllText($checkverErrorsFile, $startRecord + "`n")
}

function Write-CheckverFailure([string] $Name, [string] $Message, [string] $TargetVersion) {
    Write-Host "${Name}: $Message" -ForegroundColor DarkRed
    if ($checkverErrorsFile) {
        $record = @{ type = 'failure'; app = $Name; version = $TargetVersion; message = $Message } | ConvertTo-Json -Compress
        [System.IO.File]::AppendAllText($checkverErrorsFile, $record + "`n")
    }
}

function Write-CheckverAcknowledgedSkip([string] $Name, [string] $SkippedVersion) {
    if ($checkverErrorsFile) {
        $record = @{ type = 'acknowledged-skip'; app = $Name; version = $SkippedVersion } | ConvertTo-Json -Compress
        [System.IO.File]::AppendAllText($checkverErrorsFile, $record + "`n")
    }
}

function Write-CheckverUpdateSuccess([string] $Name, [string] $UpdatedVersion) {
    if ($checkverErrorsFile) {
        $record = @{ type = 'update-succeeded'; app = $Name; version = $UpdatedVersion } | ConvertTo-Json -Compress
        [System.IO.File]::AppendAllText($checkverErrorsFile, $record + "`n")
    }
}

# get apps to check
$Queue = @()
$json = ''
$files | ForEach-Object {
    $file = $_.FullName
    $name = $_.BaseName
    if ($checkverSkips.Contains($name.ToLowerInvariant())) {
        Write-Host "Skipping $name (acknowledged)"
        Write-CheckverAcknowledgedSkip $name ([string]::Empty)
        return
    }
    $json = parse_json $file
    if ($null -eq $json) {
        Write-CheckverFailure $name 'Could not read manifest'
    } elseif ($json.checkver -eq 'github' -and $json.homepage -notlike 'https://github.com/*') {
        Write-CheckverFailure $name 'checkver expects the homepage to be a GitHub repository'
    } elseif ($json.checkver) {
        $Queue += , @($name, $json, $file)
    }
}

# clear any existing events
Get-Event | Remove-Event
Get-EventSubscriber | Unregister-Event

# start all downloads
$in_progress = 0
$Queue | ForEach-Object {
    $name, $json, $file = $_
    $wc = $null
    $downloadEventId = $null
    try {
        $substitutions = Get-VersionSubstitution $json.version # 'autoupdate.ps1'

        $wc = New-Object Net.Webclient
        if ($json.checkver.useragent) {
            $wc.Headers.Add('User-Agent', (substitute $json.checkver.useragent $substitutions))
        } else {
            $wc.Headers.Add('User-Agent', (Get-UserAgent))
        }
        $downloadEventId = 'Scoop.Checkver.' + [guid]::NewGuid()
        Register-ObjectEvent $wc DownloadDataCompleted -MaxTriggerCount 1 -SourceIdentifier $downloadEventId -ErrorAction Stop | Out-Null

        # Not Specified
        if ($json.checkver.url) {
            $url = $json.checkver.url
        } else {
            $url = $json.homepage
        }

        if ($json.checkver.re) {
            $regex = $json.checkver.re
        } elseif ($json.checkver.regex) {
            $regex = $json.checkver.regex
        } else {
            $regex = ''
        }

        $jsonpath = ''
        $xpath = ''
        $replace = ''
        $useGithubAPI = $false

        # GitHub
        if ($regex) {
            $githubRegex = $regex
        } else {
            $githubRegex = '/releases/tag/(?:v|V)?([\d.]+)'
        }
        if ($json.checkver -eq 'github') {
            $url = $json.homepage.TrimEnd('/') + '/releases/latest'
            $regex = $githubRegex
            $useGithubAPI = $true
        }

        if ($json.checkver.github) {
            $url = $json.checkver.github.TrimEnd('/') + '/releases/latest'
            $regex = $githubRegex
            if ($json.checkver.PSObject.Properties.Count -eq 1) { $useGithubAPI = $true }
        }

        # SourceForge
        if ($regex) {
            $sourceforgeRegex = $regex
        } else {
            $sourceforgeRegex = '(?!\.)([\d.]+)(?<=\d)'
        }
        if ($json.checkver -eq 'sourceforge') {
            if ($json.homepage -match '//(sourceforge|sf)\.net/projects/(?<project>[^/]+)(/files/(?<path>[^/]+))?|//(?<project>[^.]+)\.(sourceforge\.(net|io)|sf\.net)') {
                $project = $Matches['project']
                $path = $Matches['path']
            } else {
                $project = strip_ext $name
            }
            $url = "https://sourceforge.net/projects/$project/rss"
            if ($path) {
                $url = $url + '?path=/' + $path.TrimStart('/')
            }
            $regex = "CDATA\[/$path/.*?$sourceforgeRegex.*?\]".Replace('//', '/')
        }
        if ($json.checkver.sourceforge) {
            if ($json.checkver.sourceforge -is [System.String] -and $json.checkver.sourceforge -match '(?<project>[\w-]*)(/(?<path>.*))?') {
                $project = $Matches['project']
                $path = $Matches['path']
            } else {
                $project = $json.checkver.sourceforge.project
                $path = $json.checkver.sourceforge.path
            }
            $url = "https://sourceforge.net/projects/$project/rss"
            if ($path) {
                $url = $url + '?path=/' + $path.TrimStart('/')
            }
            $regex = "CDATA\[/$path/.*?$sourceforgeRegex.*?\]".Replace('//', '/')
        }

        if ($json.checkver.jp) {
            $jsonpath = $json.checkver.jp
        }
        if ($json.checkver.jsonpath) {
            $jsonpath = $json.checkver.jsonpath
        }
        if ($json.checkver.xpath) {
            $xpath = $json.checkver.xpath
        }

        if ($json.checkver.replace -is [System.String]) { # If `checkver` is [System.String], it has a method called `Replace`
            $replace = $json.checkver.replace
        }

        if (!$jsonpath -and !$regex -and !$xpath) {
            $regex = $json.checkver
        }

        $reverse = $json.checkver.reverse -and $json.checkver.reverse -eq 'true'

        if ($url -like '*api.github.com/*') { $useGithubAPI = $true }

        if ($useGithubAPI -and ($null -ne $GitHubToken)) {
            $url = $url -replace '//(www\.)?github.com/', '//api.github.com/repos/'
            $wc.Headers.Add('Authorization', "token $GitHubToken")
        }

        $url = substitute $url $substitutions

        $state = New-Object psobject @{
            app      = $name
            file     = $file
            url      = $url
            regex    = $regex
            json     = $json
            jsonpath = $jsonpath
            xpath    = $xpath
            reverse  = $reverse
            replace  = $replace
        }

        get_config PRIVATE_HOSTS | Where-Object { $_ -ne $null -and $url -match $_.match } | ForEach-Object {
            (ConvertFrom-StringData -StringData $_.Headers).GetEnumerator() | ForEach-Object {
                $wc.Headers[$_.Key] = $_.Value
            }
        }

        $wc.Headers.Add('Referer', (strip_filename $url))
        Wait-HostToken $url
        $wc.DownloadDataAsync($url, $state)
        $in_progress++
    } catch {
        if ($downloadEventId) { Unregister-Event -SourceIdentifier $downloadEventId -ErrorAction Ignore }
        if ($wc) { $wc.Dispose() }
        Write-CheckverFailure $name $_.Exception.Message
    }
}

# wait for all to complete
while ($in_progress -gt 0) {
    $ev = Wait-Event
    Remove-Event $ev.SourceIdentifier
    $in_progress--

    $state = $ev.SourceEventArgs.UserState
    $app = $state.app
    $file = $state.file
    $json = $state.json
    $url = $state.url
    $regexp = $state.regex
    $jsonpath = $state.jsonpath
    $xpath = $state.xpath
    $script = $json.checkver.script
    $reverse = $state.reverse
    $replace = $state.replace
    $expected_ver = $json.version
    $ver = $Version
    $page = $null
    $matchesHashtable = @{}
    $targetVersion = ''

    try {
        if (!$ver) {
            if (!$regexp -and $replace) {
                throw "'replace' requires 're' or 'regex'"
            }
            $err = $ev.SourceEventArgs.Error
            if ($err) {
                if ($err -is [System.Net.WebException] -and $err.Response -and (([int]$err.Response.StatusCode -eq 403) -or ([int]$err.Response.StatusCode -eq 429))) {
                    $RetryAfter = 60
                    if ($err.Response.Headers['Retry-After'] -match '^\d+$') { $RetryAfter = [int]$err.Response.Headers['Retry-After'] }
                    Set-HostCooldown $url $RetryAfter
                }
                throw "$($err.message)`r`nURL $url is not valid"
            }
            if ($ev.SourceEventArgs.Cancelled) { throw 'Version lookup was cancelled' }

            if ($url) {
                $result = $ev.SourceEventArgs.Result
                $ms = New-Object System.IO.MemoryStream
                $ms.Write($result, 0, $result.Length)
                $ms.Seek(0, 0) | Out-Null
                if ($result[0] -eq 0x1F -and $result[1] -eq 0x8B) {
                    $ms = [System.IO.Compression.GZipStream]::new($ms, [System.IO.Compression.CompressionMode]::Decompress)
                }
                $reader = [System.IO.StreamReader]::new($ms, (Get-Encoding $ev.Sender))
                try { $page = $reader.ReadToEnd() } finally { $reader.Dispose() }
            }
            $source = $url
            if ($script) {
                $page = Invoke-Command -ScriptBlock ([scriptblock]::Create($script -join "`r`n")) -ErrorAction Stop
                $source = 'the output of script'
            }

            if ($jsonpath) {
                # Return only a single value if regex is absent
                $noregex = [String]::IsNullOrEmpty($regexp)
                # If reverse is ON and regex is ON,
                # Then reverse would have no effect because regex handles reverse
                # on its own
                # So in this case we have to disable reverse
                $ver = json_path $page $jsonpath $null ($reverse -and $noregex) $noregex
                if (!$ver) {
                    $ver = json_path_legacy $page $jsonpath
                }
                if (!$ver) {
                    throw "couldn't find '$jsonpath' in $source"
                }
            }

            if ($xpath) {
                $xml = [xml]$page
                # Find all `significant namespace declarations` from the XML file
                $nsList = $xml.SelectNodes("//namespace::*[not(. = ../../namespace::*)]")
                # Then add them into the NamespaceManager
                $nsmgr = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
                $nsList | ForEach-Object {
                    if ($_.LocalName -eq 'xmlns') {
                        $nsmgr.AddNamespace('ns', $_.Value)
                        $xpath = $xpath -replace '/([^:/]+)((?=/)|(?=$))', '/ns:$1'
                    } else {
                        $nsmgr.AddNamespace($_.LocalName, $_.Value)
                    }
                }
                # Getting version from XML, using XPath
                $ver = $xml.SelectSingleNode($xpath, $nsmgr).'#text'
                if (!$ver) {
                    throw "couldn't find '$($xpath -replace 'ns:', '')' in $source"
                }
            }

            if ($jsonpath -and $regexp) {
                $page = $ver
                $ver = ''
            }

            if ($xpath -and $regexp) {
                $page = $ver
                $ver = ''
            }

            if ($regexp) {
                $re = New-Object System.Text.RegularExpressions.Regex($regexp)
                if ($reverse) {
                    $match = $re.Matches($page) | Select-Object -Last 1
                } else {
                    $match = $re.Matches($page) | Select-Object -First 1
                }

                if ($match -and $match.Success) {
                    $matchesHashtable = @{}
                    $re.GetGroupNames() | ForEach-Object { $matchesHashtable.Add($_, $match.Groups[$_].Value) }
                    $ver = $matchesHashtable['1']
                    if ($replace) {
                        $ver = $re.Replace($match.Value, $replace)
                    }
                    if (!$ver) {
                        $ver = $matchesHashtable['version']
                    }
                } else {
                    throw "couldn't match '$regexp' in $source"
                }
            }

            if (!$ver) {
                throw "couldn't find new version in $source"
            }
        }

        $ver = [string] $ver
        if ($ver -notmatch '\A[A-Za-z0-9_.+\-]+\z') { throw "invalid version '$ver'" }

        $canUpdate = ($Update -or $ForceUpdate) -and $json.autoupdate
        if ($canUpdate -and ($ForceUpdate -or $ver -ne $expected_ver)) {
            $targetVersion = $ver
            $skipKey = $app.ToLowerInvariant() + '@' + $targetVersion
            if ($checkverSkips.Contains($skipKey)) {
                Write-Host "Skipping $app@$targetVersion (acknowledged)"
                Write-CheckverAcknowledgedSkip $app $targetVersion
                continue
            }
        }

        # Skip actual only if versions are same and there is no -f
        if (($ver -eq $expected_ver) -and !$ForceUpdate -and $SkipUpdated) { continue }

        Write-Host "$app`: " -NoNewline

        # version hasn't changed (step over if forced update)
        if ($ver -eq $expected_ver -and !$ForceUpdate) {
            Write-Host $ver -ForegroundColor DarkGreen
            continue
        }

        Write-Host $ver -ForegroundColor DarkRed -NoNewline
        Write-Host " (scoop version is $expected_ver)" -NoNewline
        $update_available = (Compare-Version -ReferenceVersion $ver -DifferenceVersion $expected_ver) -ne 0

        if ($json.autoupdate -and $update_available) {
            Write-Host ' autoupdate available' -ForegroundColor Cyan
        } else {
            Write-Host ''
        }

        if ($canUpdate) {
            if ($ForceUpdate) {
                Write-Host 'Forcing autoupdate!' -ForegroundColor DarkMagenta
            }
            Invoke-AutoUpdate $app $file $json $ver $matchesHashtable # 'autoupdate.ps1'
            Write-CheckverUpdateSuccess $app $ver
        }
    } catch {
        Write-CheckverFailure $app $_.Exception.Message $targetVersion
        if ($targetVersion -and $ThrowError) { throw }
    } finally {
        $ev.Sender.Dispose()
    }
}
