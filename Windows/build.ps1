[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
$oldRoot = $env:DOTNET_ROOT
try {
    $local = Join-Path $env:LOCALAPPDATA 'WhaleDock-Dev\dotnet'
    if (!(Test-Path -LiteralPath "$local\dotnet.exe")) {
        $local = Join-Path $env:LOCALAPPDATA 'NarwhalMenu-Dev\dotnet'
    }
    $dotnet = 'dotnet'
    if (Test-Path -LiteralPath "$local\dotnet.exe") {
        $env:DOTNET_ROOT = $local
        $dotnet = Join-Path $local 'dotnet.exe'
    }

    & $dotnet test WhaleDock.slnx -c Release
    if ($LASTEXITCODE -ne 0) { throw 'Tests failed.' }

    $output = Join-Path $PSScriptRoot 'dist\WhaleDock'
    & $dotnet publish App\App.csproj -c Release -r win-x64 --self-contained true -o $output -p:DebugSymbols=false -p:DebugType=None
    if ($LASTEXITCODE -ne 0) { throw 'Publish failed. Close the local build and try again.' }

    $version = ([xml](Get-Content -LiteralPath 'Directory.Build.props' -Raw)).Project.PropertyGroup.Version
    $zip = Join-Path $PSScriptRoot "dist\WhaleDock-Windows-x64-v$version.zip"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $temporary = Join-Path $PSScriptRoot "dist\$([guid]::NewGuid()).zip"
    [IO.Compression.ZipFile]::CreateFromDirectory($output,$temporary,[IO.Compression.CompressionLevel]::Optimal,$true)
    Move-Item -LiteralPath $temporary -Destination $zip -Force
    Get-Item -LiteralPath $zip | Select-Object FullName, Length
} finally {
    $env:DOTNET_ROOT = $oldRoot
    Pop-Location
}
