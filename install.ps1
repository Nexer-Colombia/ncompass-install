<#
.SYNOPSIS
    Installs Nexer Compass (ncompass) for the current user.

.DESCRIPTION
    Downloads ncompass.exe and its SHA-256 from the public release repository,
    saying the size of each file before it downloads it and when it is done
    (with a progress bar in a console), stops unless the checksum matches, places the program in
    %LOCALAPPDATA%\Programs\ncompass with a gentle-ai.exe copy, puts that folder
    first in the user PATH and runs `ncompass install --agent claude-code`.
    Needs no administrator rights, GitHub account or git credentials.
    Running it again replaces the program and keeps one PATH entry.
    Without -Channel it downloads stable and ncompass keeps the saved channel;
    -Channel stable or -Channel early also moves the person to that channel.
    Without -Role ncompass keeps the saved role, or asks for it in a console;
    -Role developer, qa or po sets it, so an install with no console finishes
    without asking.

.EXAMPLE
    irm https://raw.githubusercontent.com/Nexer-Colombia/ncompass-install/main/install.ps1 | iex

.EXAMPLE
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Nexer-Colombia/ncompass-install/main/install.ps1))) -Channel early

.EXAMPLE
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Nexer-Colombia/ncompass-install/main/install.ps1))) -Role developer
#>
param(
    # stable, early, or empty: stable without changing the saved channel. Checked in the
    # body, not with ValidateSet: `irm | iex` runs param() as plain assignments, and a
    # ValidateSet attribute there rejects the empty default before the script starts.
    [string]$Channel = '',
    # developer, qa, po, or empty: ncompass keeps the saved role or asks for it.
    # Checked in the body, not with ValidateSet, for the same reason as -Channel.
    [string]$Role = '',
    [string]$Repo = 'Nexer-Colombia/ncompass-install',
    # Test-only overrides (install_windows_test.go); keep the defaults.
    [string]$DownloadBase = 'https://github.com',
    [string]$ApiBase = 'https://api.github.com',
    [string]$EnvKey = 'HKCU:\Environment'
)

# Runs in a child scope so `irm | iex` leaves the caller's session settings alone.
& {
    $ErrorActionPreference = 'Stop'
    $showBar = $ProgressPreference -ne 'SilentlyContinue' -and -not [Console]::IsOutputRedirected # a console that shows progress
    $ProgressPreference = 'SilentlyContinue' # Invoke-RestMethod is very slow with a progress bar in PowerShell 5.1
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    if ($Channel -and $Channel -notin 'stable', 'early') {
        throw "-Channel must be stable or early, not '$Channel'. Nothing was downloaded or installed."
    }
    $Channel = "$Channel".ToLowerInvariant() # ncompass install accepts only lower case
    # The roles of state.Roles in ncompass; TestRoleReachesNcompass fails when ncompass has one this list lacks.
    if ($Role -and $Role -notin 'developer', 'qa', 'po') {
        throw "-Role must be developer, qa or po, not '$Role'. Nothing was downloaded or installed."
    }
    $Role = "$Role".ToLowerInvariant()

    function Format-Size([long]$Bytes) {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        if ($Bytes -ge 1MB) { ($Bytes / 1MB).ToString('0.0', $inv) + ' MB' } else { ($Bytes / 1KB).ToString('0.0', $inv) + ' KB' }
    }

    # Downloads with the script's own loop, so it can say the size before and when it is done:
    # a slow download must not look hung. In a console it also shows a progress bar, updated
    # at most four times a second, which Invoke-WebRequest cannot do without slowing down.
    function Save-Download([string]$Uri, [string]$Path) {
        $name = Split-Path -Leaf $Path
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $bar = $false
        try {
            $request = [Net.WebRequest]::Create($Uri)
            $request.UserAgent = 'ncompass-install'
            $response = $request.GetResponse() # follows the latest-release redirect
            try {
                $total = $response.ContentLength # -1 when the server does not send the size
                Write-Host "  ${name}: $(if ($total -ge 0) { Format-Size $total } else { 'size unknown' })"
                $bar = $showBar -and $total -gt 0
                if ($bar) { $ProgressPreference = 'Continue' }
                $in = $response.GetResponseStream()
                $out = [IO.File]::Create($Path)
                try {
                    $buffer = New-Object byte[] 81920
                    $done = 0L
                    $shown = 0L
                    while (($n = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $out.Write($buffer, 0, $n)
                        $done += $n
                        if ($bar -and $clock.ElapsedMilliseconds -ge $shown + 250) {
                            $shown = $clock.ElapsedMilliseconds
                            Write-Progress -Activity "Downloading $name" -Status "$(Format-Size $done) of $(Format-Size $total)" -PercentComplete ([Math]::Min(100, [int](100 * $done / $total)))
                        }
                    }
                } finally {
                    $out.Dispose()
                    $in.Dispose()
                }
            } finally {
                $response.Close()
            }
            # A closed connection ends the stream without an error in .NET Framework.
            if ($total -ge 0 -and $done -ne $total) { throw "the connection closed after $(Format-Size $done) of $(Format-Size $total)" }
        } catch {
            throw "Could not download ${name}: $($_.Exception.GetBaseException().Message.TrimEnd('.')). Nothing was installed."
        } finally {
            if ($bar) { Write-Progress -Activity "Downloading $name" -Completed }
        }
        Write-Host "  ${name}: done, $(Format-Size $done) in $([int]$clock.Elapsed.TotalSeconds) s"
    }

    $dir = Join-Path $env:LOCALAPPDATA 'Programs\ncompass'
    $tmp = Join-Path $env:TEMP ('ncompass-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        # Download. Stable uses the latest-release redirect, which is not rate limited like the API.
        if ($Channel -ne 'early') {
            $exeUrl = "$DownloadBase/$Repo/releases/latest/download/ncompass.exe"
            $shaUrl = "$exeUrl.sha256"
        } else {
            $releases = Invoke-RestMethod -UseBasicParsing -Uri "$ApiBase/repos/$Repo/releases?per_page=20" -Headers @{ 'User-Agent' = 'ncompass-install'; 'Accept' = 'application/vnd.github+json' }
            # The same rule as self-update (latestEarly in internal/nexer/selfupdate/release.go): the
            # highest vX.Y.Z that is not a draft and has both files. A promotion turns the newest
            # pre-release into a normal release, so both kinds count.
            $newest = $null
            foreach ($r in @($releases)) {
                if ($r.draft -or $r.tag_name -cnotmatch '^v\d+\.\d+\.\d+$') { continue }
                $version = $r.tag_name.Substring(1) -as [version]
                if (-not $version -or ($newest -and $version -le $newest)) { continue }
                $exeAsset = $r.assets | Where-Object { $_.name -eq 'ncompass.exe' }
                $shaAsset = $r.assets | Where-Object { $_.name -eq 'ncompass.exe.sha256' }
                if (-not $exeAsset -or -not $shaAsset) { continue }
                $newest = $version
                $exeUrl = $exeAsset.browser_download_url
                $shaUrl = $shaAsset.browser_download_url
            }
            if (-not $newest) { throw "No published release with ncompass.exe and ncompass.exe.sha256 was found in $Repo. Nothing was downloaded or installed." }
        }
        $exe = Join-Path $tmp 'ncompass.exe'
        $sha = Join-Path $tmp 'ncompass.exe.sha256'
        Write-Host ('Downloading ncompass ({0}) from {1}' -f $(if ($Channel) { $Channel } else { 'stable' }), $Repo)
        Save-Download $exeUrl $exe
        Save-Download $shaUrl $sha

        # Check. Nothing is installed unless the published checksum matches.
        $line = ([IO.File]::ReadAllText($sha)).Trim()
        if ($line -cnotmatch '^([0-9a-f]{64})  ncompass\.exe$') { throw "ncompass.exe.sha256 is not in the expected format; nothing was installed." }
        $want = $Matches[1]
        $got = (Get-FileHash -Algorithm SHA256 -Path $exe).Hash.ToLowerInvariant()
        if ($got -ne $want) { throw "ncompass.exe checksum mismatch (expected $want, got $got); nothing was installed." }

        # Place. A running copy (a Claude Code hook may be running gentle-ai.exe) cannot be
        # overwritten but can be renamed, so the old file moves aside first.
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Get-ChildItem -Path $dir -Filter '*.old' | Remove-Item -Force -ErrorAction SilentlyContinue
        foreach ($name in 'ncompass.exe', 'gentle-ai.exe') {
            $final = Join-Path $dir $name
            Copy-Item -Path $exe -Destination "$final.new" -Force
            if (Test-Path $final) {
                $old = "$final.$([guid]::NewGuid().ToString('N')).old"
                Move-Item -Path $final -Destination $old
                Remove-Item -Path $old -Force -ErrorAction SilentlyContinue
            }
            Move-Item -Path "$final.new" -Destination $final
        }
    } finally {
        Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
    }

    # PATH. The folder goes first in the user PATH so the gentle-ai.exe copy wins over an
    # upstream Gentle AI install. Other entries keep their %VARS% unexpanded.
    $raw = (Get-Item -Path $EnvKey).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $same = $dir.TrimEnd('\')
    $rest = @($raw -split ';' | Where-Object { $_ -and ([Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') -ne $same) })
    $userPath = (@($dir) + $rest) -join ';'
    if ($userPath -cne $raw) {
        Set-ItemProperty -Path $EnvKey -Name Path -Value $userPath -Type ExpandString
        if ($EnvKey -eq 'HKCU:\Environment') {
            # Setting a user variable tells running programs (Explorer) that the environment changed.
            [Environment]::SetEnvironmentVariable('NCOMPASS_PATH_REFRESH', '1', 'User')
            [Environment]::SetEnvironmentVariable('NCOMPASS_PATH_REFRESH', $null, 'User')
        }
    }
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::ExpandEnvironmentVariables($userPath)

    $alias = Join-Path $dir 'gentle-ai.exe'
    $first = Get-Command -Name gentle-ai -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $first -or $first.Source -ne $alias) {
        Write-Warning "Another gentle-ai comes first in PATH: $($first.Source). Claude Code hooks will run it instead of ncompass. Remove it (see the Compass guide for teams already using Gentle AI)."
    }

    # Run.
    # Continue: in PowerShell ISE a native program's stderr line is an error record and Stop would abort.
    # try/catch: a program that cannot start (AppLocker, antivirus) leaves $LASTEXITCODE
    # unchanged, and under `irm | iex` that is the caller's value, often 0.
    $ErrorActionPreference = 'Continue'
    $installArgs = @('install', '--agent', 'claude-code')
    if ($Channel) { $installArgs += '--channel', $Channel }
    if ($Role) { $installArgs += '--role', $Role }
    try {
        & (Join-Path $dir 'ncompass.exe') @installArgs
        $code = $LASTEXITCODE
    } catch {
        throw "ncompass could not start, so ncompass install did not run: $_"
    }
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) { throw "ncompass install failed with exit code $code." }
    Write-Host ''
    Write-Host "ncompass is installed in $dir. Restart Claude Code, VS Code and open terminals so they see the new PATH."
}
