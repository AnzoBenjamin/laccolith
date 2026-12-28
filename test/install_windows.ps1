# Offline Windows installer checks. Invoke in a disposable PowerShell process.
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ("laccolith test " + [guid]::NewGuid())
$windows = [IO.Path]::DirectorySeparatorChar -eq '\'
$installer = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../install.ps1')

# Redirect both persistent PATH calls. Never touch the user's registry.
class FixtureEnvironment {
    static [string] $UserPath = 'C:\Existing'
    static [string] GetEnvironmentVariable([string]$key, [string]$scope) {
        return [FixtureEnvironment]::UserPath
    }
    static [void] SetEnvironmentVariable([string]$key, [string]$value, [string]$scope) {
        [FixtureEnvironment]::UserPath = $value
    }
}
$installer = $installer.Replace('[Environment]::', '[FixtureEnvironment]::')
if (!$windows) {
    # Unix development hosts use a shell fixture. Windows CI runs the unmodified EXE launch.
    $installer = $installer.Replace('$reported = & $cli', '& /bin/chmod +x $cli; $reported = & $cli')
}
$url = 'https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.ps1'
function Invoke-RestMethod([string]$Uri, [switch]$UseBasicParsing) {
    if ($Uri -ne $url) { throw "Unexpected script URL: $Uri" }
    return $installer
}
$run = [scriptblock]::Create((Invoke-RestMethod -UseBasicParsing $url))
$requests = [Collections.Generic.List[string]]::new()
function Invoke-WebRequest([switch]$UseBasicParsing, $Uri, $OutFile, $TimeoutSec) {
    $requests.Add($Uri)
    Copy-Item -LiteralPath (Join-Path $root ($Uri -split '/')[-1]) -Destination $OutFile
}

function Assert-True($Condition, $Message) {
    if (!$Condition) { throw $Message }
}

function Assert-Failure($Message, [scriptblock]$Action) {
    try { & $Action }
    catch {
        if ("$_" -notlike "*$Message*") { throw }
        return
    }
    throw "Expected failure containing $Message"
}

function New-Fixture($Release, $Reported = $Release, $Extra = '', $Omit = '') {
    $prefix = "laccolith-$Release-windows-x86_64"
    $dir = Join-Path $root $prefix
    [void][IO.Directory]::CreateDirectory($dir)
    $exe = Join-Path $dir 'laccolith.exe'
    if ($windows) {
        $source = Join-Path $root 'fixture.cs'
        @"
class Fixture {
    static int Main(string[] args) {
        if (args.Length != 1 || args[0] != "--version") return 1;
        System.Console.WriteLine("laccolith $Reported (sys-abi 5)");
        return 0;
    }
}
"@ | Set-Content -LiteralPath $source -Encoding Ascii
        & "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo "/out:$exe" $source
        if ($LASTEXITCODE) { throw 'Failed to compile the fixture' }
    } else {
        [IO.File]::WriteAllText($exe, "#!/bin/sh`necho 'laccolith $Reported (sys-abi 5)'`n")
    }
    foreach ($file in 'README.md', 'BUILD.json', 'libcurl-x64.dll', 'libstdc++-6.dll', 'THIRD_PARTY.txt') {
        [IO.File]::WriteAllText((Join-Path $dir $file), 'fixture')
    }
    $archive = "$dir.zip"
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive }
    # Use explicit forward slashes on every .NET version, matching release.py.
    $zip = [IO.Compression.ZipFile]::Open($archive, 'Create')
    try {
        foreach ($file in Get-ChildItem -LiteralPath $dir) {
            if ($file.Name -ceq $Omit) { continue }
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file.FullName, "$prefix/$($file.Name)")
        }
        if ($Extra) { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $exe, "$prefix/$Extra") }
    } finally { $zip.Dispose() }
    $digest = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    "$digest  $prefix.zip" | Set-Content -LiteralPath $sums -Encoding Ascii
    foreach ($file in "laccolith-$Release-linux-arm64.tar.gz", 'install.sh', 'install.ps1') {
        "$digest  $file" | Add-Content -LiteralPath $sums -Encoding Ascii
    }
}

function Test-BuiltPackage($Folder) {
    $files = @(Get-ChildItem -LiteralPath $Folder -Force)
    $archive = @($files | Where-Object Name -like '*.zip')
    Assert-True ($files.Count -eq 2 -and $archive.Count -eq 1) 'Expected one ZIP and checksum'
    $archive = $archive[0]
    if ($archive.Name -cnotmatch '\Alaccolith-(.+)-windows-x86_64\.zip\z') { throw 'Unexpected package name' }
    $release = $Matches[1]
    Copy-Item -LiteralPath $archive.FullName -Destination $root -Force
    Copy-Item -LiteralPath ($archive.FullName + '.sha256') -Destination $sums -Force
    $env:LOCALAPPDATA = Join-Path $root 'native release'
    $env:LACCOLITH_VERSION = $null
    $oldPath = $env:Path
    Push-Location -LiteralPath $root
    try {
        # Keep compilers and their DLL directories out of the runtime search path.
        if ($windows) { $env:Path = "$env:SystemRoot\System32;$env:SystemRoot" }
        & ([scriptblock]::Create((Invoke-RestMethod -UseBasicParsing $url))) -Version "v$release" -NoModifyPath
        $installed = Join-Path $env:LOCALAPPDATA 'Programs/Laccolith'
        foreach ($file in 'THIRD_PARTY.txt', 'libcurl-x64.dll', 'laccolith.exe') {
            Assert-True ((Get-Item -LiteralPath (Join-Path $installed $file)).Length -gt 0) "Missing installed $file"
        }
        $caps = & (Join-Path $installed 'laccolith.exe') --capabilities --json | ConvertFrom-Json
        Assert-True ($LASTEXITCODE -eq 0 -and $caps.version -ceq $release -and $caps.sys_abi_version -eq 5) 'Wrong CLI'
        Write-Host "Installed and ran $($archive.Name) with a clean PATH"
    } finally {
        Pop-Location
        $env:Path = $oldPath
    }
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$env:LOCALAPPDATA = $root
$env:OS = 'Windows_NT'
$env:PROCESSOR_ARCHITECTURE = 'AMD64'
$env:PROCESSOR_ARCHITEW6432 = $null
$env:LACCOLITH_VERSION = $null
$sums = Join-Path $root 'SHA256SUMS'
$dest = Join-Path $root 'Programs/Laccolith'
$cli = Join-Path $dest 'laccolith.exe'
$releases = 'https://github.com/AnzoBenjamin/laccolith/releases'
[void][IO.Directory]::CreateDirectory($root)
try {
    $env:PROCESSOR_ARCHITECTURE = 'ARM64'
    Assert-Failure 'x64 Windows' { & $run }
    $env:PROCESSOR_ARCHITECTURE = 'AMD64'
    Assert-Failure 'Invalid version' { & $run -Version '../1.2.3' }
    Assert-True ($requests.Count -eq 0) 'Unexpected download'
    Assert-Failure 'Cannot download' { & $run }
    $requests.Clear()
    New-Fixture '1.2.3'
    & $run -NoModifyPath
    Assert-True ([FixtureEnvironment]::UserPath -eq 'C:\Existing') 'Modified PATH against request'
    Assert-True ($requests[0] -eq "$releases/latest/download/SHA256SUMS") 'Incorrect checksum URL'
    Assert-True ($requests[1] -eq "$releases/download/v1.2.3/laccolith-1.2.3-windows-x86_64.zip") 'Incorrect archive URL'
    Assert-True (Test-Path -LiteralPath (Join-Path $dest 'libcurl-x64.dll')) 'Runtime DLL missing'
    Invoke-RestMethod -UseBasicParsing $url | Invoke-Expression
    New-Fixture '1.2.4-rc.1'
    & $run -Version v1.2.4-rc.1
    Assert-True ($requests[-2] -eq "$releases/download/v1.2.4-rc.1/SHA256SUMS") 'Pin ignored'
    Assert-True ([FixtureEnvironment]::UserPath -eq "$dest;C:\Existing") 'Wrong user PATH'
    Assert-True (($env:Path -split ';') -contains $dest) 'Missing current PATH'
    Assert-True ((Get-Content -LiteralPath (Join-Path $dest 'THIRD_PARTY.txt')) -ceq 'fixture') 'License missing'
    $installed = (Get-FileHash -LiteralPath $cli).Hash
    Assert-Failure 'Unexpected release version' { & $run }
    New-Fixture '2.0.0' -Reported '1.0.0'
    Assert-Failure 'Cannot run' { & $run }
    foreach ($file in 'THIRD_PARTY.txt', 'libcurl-x64.dll') {
        New-Fixture '2.0.0' -Omit $file
        Assert-Failure 'Missing zip member' { & $run }
    }
    New-Fixture '2.0.0' -Extra '../other.dll'
    Assert-Failure 'Invalid zip member' { & $run }
    $record = Get-Content -LiteralPath $sums -TotalCount 1
    Add-Content -LiteralPath $sums -Value $record -Encoding Ascii
    Assert-Failure 'malformed Windows checksum' { & $run }
    Set-Content -LiteralPath $sums -Value (('0' * 64) + $record.Substring(64)) -Encoding Ascii
    Assert-Failure 'SHA-256 mismatch' { & $run }
    Assert-True ((Get-FileHash -LiteralPath $cli).Hash -eq $installed) 'Failed upgrade damaged the CLI'
    New-Fixture '2.0.0'
    [IO.File]::WriteAllText($cli, 'foreign')
    Assert-Failure 'unmanaged' { & $run }
    $env:LACCOLITH_VERSION = 'v2.0.0'
    & $run -Force
    Assert-True ($requests[-2] -eq "$releases/download/v2.0.0/SHA256SUMS") 'Environment pin ignored'
    $backups = @(Get-ChildItem -LiteralPath (Join-Path $root 'Programs') -Filter 'Laccolith.backup-*')
    Assert-True ($backups.Count -eq 1) 'Missing backup of unmanaged files'
    if ($env:LACCOLITH_TEST_PACKAGE_DIR) { Test-BuiltPackage $env:LACCOLITH_TEST_PACKAGE_DIR }
    Write-Host 'Windows installer fixture passed'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
