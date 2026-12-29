# Run in a child scope even when piped to Invoke-Expression.
param(
    [string] $Version = $env:LACCOLITH_VERSION,
    [switch] $NoModifyPath,
    [switch] $Force
)

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $cpu = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($env:OS -ne 'Windows_NT' -or $cpu -ne 'AMD64') {
        throw 'This installer requires x64 Windows. See docs/install.md for other platforms.'
    }
    if (!$env:LOCALAPPDATA -or ![IO.Path]::IsPathRooted($env:LOCALAPPDATA)) {
        throw 'Missing LOCALAPPDATA. Run as the user who will use Laccolith.'
    }

    function Get-ReleaseFile($Uri, $OutputFile, $Limit) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $OutputFile -TimeoutSec 300
        } catch {
            throw "Cannot download $Uri. Check the network and that the release is published. $_"
        }
        $length = (Get-Item -LiteralPath $OutputFile).Length
        if (!$length -or $length -gt $Limit) { throw "Invalid download size for $Uri." }
    }

    function Expand-Laccolith($Archive, $Prefix, $Folder) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
        try {
            $names = @{}
            $remaining = 256MB
            $buffer = [byte[]]::new(65536)
            foreach ($entry in $zip.Entries) {
                $name = $entry.Name
                if ($entry.FullName -cne "$Prefix/$name" -or $names.ContainsKey($name) -or
                    $entry.Length -le 0 -or $entry.Length -gt 128MB -or $names.Count -ge 128) {
                    throw "Invalid zip member: $($entry.FullName)"
                }
                $names[$name] = $true
                if ($name -cin 'README.md', 'BUILD.json') { continue }
                if ($name -cnotin 'laccolith.exe', 'THIRD_PARTY.txt' -and $name -notmatch '\A[a-z0-9_+.-]+\.dll\z') {
                    throw "Unexpected zip member: $name"
                }
                # Write regular files into a fresh directory, never use archive paths.
                $inputStream = $entry.Open()
                try {
                    $outputStream = [IO.File]::Open((Join-Path $Folder $name), 'CreateNew')
                    try {
                        while (($count = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $remaining -= $count
                            if ($remaining -lt 0 -or $outputStream.Length + $count -gt $entry.Length) {
                                throw 'Zip contents exceed the expected size.'
                            }
                            $outputStream.Write($buffer, 0, $count)
                        }
                        if ($outputStream.Length -ne $entry.Length) { throw "Incomplete zip member: $name" }
                    } finally { $outputStream.Dispose() }
                } finally { $inputStream.Dispose() }
            }
            foreach ($required in 'laccolith.exe', 'libcurl-x64.dll', 'THIRD_PARTY.txt', 'README.md', 'BUILD.json') {
                if (!$names.ContainsKey($required)) { throw "Missing zip member: $required" }
            }
        } finally { $zip.Dispose() }
    }

    function Get-InstallManifest($Folder) {
        foreach ($file in Get-ChildItem -LiteralPath $Folder -Force | Sort-Object Name) {
            if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Unexpected directory or link in $Folder. Move it first."
            }
            if ($file.Name -ne '.laccolith.sha256') {
                "$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)  $($file.Name)"
            }
        }
    }

    $number = '(?:0|[1-9][0-9]*)'
    $identifier = "(?:$number|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    $stable = "$number\.$number\.$number"
    $releases = 'https://github.com/AnzoBenjamin/laccolith/releases'
    $channel = 'latest/download'
    if ($Version) {
        $Version = $Version -creplace '^v', ''
        if ($Version.Length -gt 64 -or $Version -cnotmatch "\A$stable(?:-$identifier(?:\.$identifier)*)?\z") {
            throw 'Invalid version. Use v1.2.3 or v1.2.3-rc.1.'
        }
        $channel = "download/v$Version"
    }

    $parent = Join-Path $env:LOCALAPPDATA 'Programs'
    if ((Test-Path -LiteralPath $parent) -and
        ((Get-Item -LiteralPath $parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a linked installation directory at $parent."
    }
    $dest = Join-Path $parent 'Laccolith'
    $work = Join-Path $parent ('.laccolith-' + [guid]::NewGuid())
    $stage = Join-Path $work 'stage'
    [void][IO.Directory]::CreateDirectory($stage)
    try {
        $sums = Join-Path $work 'SHA256SUMS'
        Get-ReleaseFile "$releases/$channel/SHA256SUMS" $sums 64KB
        $records = @(Get-Content -LiteralPath $sums | Where-Object { $_ -cmatch '-windows-x86_64\.zip(?:\s|$)' })
        if ($records.Count -ne 1 -or $records[0] -cnotmatch '\A([a-f0-9]{64})  laccolith-(\S{1,64})-windows-x86_64\.zip\z') {
            throw 'Missing, duplicate or malformed Windows checksum.'
        }
        $digest = $Matches[1]
        $found = $Matches[2]
        if (!$Version -and $found -cmatch "\A$stable\z") { $Version = $found }
        if ($found -cne $Version) { throw 'Unexpected release version in SHA256SUMS.' }

        $prefix = "laccolith-$Version-windows-x86_64"
        $archive = Join-Path $work "$prefix.zip"
        Get-ReleaseFile "$releases/download/v$Version/$prefix.zip" $archive 256MB
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $digest) {
            throw "SHA-256 mismatch for $prefix.zip."
        }
        Expand-Laccolith $archive $prefix $stage
        $cli = Join-Path $stage 'laccolith.exe'
        $reported = & $cli --version
        if ($LASTEXITCODE -ne 0 -or "$reported" -cne "laccolith $Version (sys-abi 6)") {
            throw "Cannot run Laccolith $Version. Check the package and runtime libraries."
        }

        # Keep the previous installation outside the temporary directory until the swap succeeds.
        $marker = '.laccolith.sha256'
        Get-InstallManifest $stage | Set-Content -LiteralPath (Join-Path $stage $marker) -Encoding Ascii
        $backup = $null
        if (Test-Path -LiteralPath $dest) {
            $old = Get-Item -LiteralPath $dest -Force
            if (!$old.PSIsContainer -or ($old.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Move the existing file or link at $dest first."
            }
            $receipt = Join-Path $dest $marker
            $actual = @(Get-InstallManifest $dest)
            $managed = (Test-Path -LiteralPath $receipt -PathType Leaf) -and
                ($actual.Count -gt 0) -and (($actual -join "`n") -ceq ((Get-Content -LiteralPath $receipt) -join "`n"))
            if (!$managed -and !$Force) {
                throw "Refusing to replace an unmanaged or changed $dest. Use -Force to back it up and replace it."
            }
            $backup = "$dest.backup-$([guid]::NewGuid())"
            [IO.Directory]::Move($dest, $backup)
        }
        try {
            [IO.Directory]::Move($stage, $dest)
        } catch {
            if ($backup) { [IO.Directory]::Move($backup, $dest) }
            throw
        }
        if ($backup) {
            if ($managed) { Remove-Item -LiteralPath $backup -Recurse -Force }
            else { Write-Host "Previous files preserved in $backup" }
        }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force
    }

    Write-Host "Installed $reported at $dest"
    if (!$NoModifyPath) {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if (($userPath -split ';') -notcontains $dest) {
            $updated = if ($userPath) { "$dest;$userPath" } else { $dest }
            [Environment]::SetEnvironmentVariable('Path', $updated, 'User')
        }
        if (($env:Path -split ';') -notcontains $dest) { $env:Path = "$dest;$env:Path" }
    } else {
        Write-Host "To use laccolith now, run: `$env:Path = `"$dest;`$env:Path`""
    }
    Write-Host 'Run laccolith in a terminal to start.'
}
