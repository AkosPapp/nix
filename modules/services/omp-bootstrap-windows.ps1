# Rendered by the fleet bootstrap service. Re-run to update omp and its managed settings.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:OS -ne 'Windows_NT') { throw 'Run this installer in Windows PowerShell or PowerShell on Windows.' }

$fleet = @'
@@FLEET_DATA@@
'@ | ConvertFrom-Json
$mintToken = @'
@@MINT_TOKEN@@
'@
$searchToken = @'
@@SEARCH_TOKEN@@
'@

$nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$arch = switch ($nativeArch) {
    'AMD64' { 'x86_64' }
    'ARM64' { 'arm64' }
    default { throw 'This installer requires x64 or ARM64 Windows.' }
}
$installDir = Join-Path $env:LOCALAPPDATA 'omp'
$agentDir = Join-Path $HOME '.omp/agent'
$binary = Join-Path $installDir 'omp.exe'
$tempDir = Join-Path $installDir ('.install-' + [guid]::NewGuid().ToString('N'))
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-OmpFile($Path, $Content) {
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $pending = Join-Path $parent ('.omp-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($pending, $Content, $utf8)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($pending, $Path, [NullString]::Value) }
        else { [IO.File]::Move($pending, $Path) }
    } finally {
        [IO.File]::Delete($pending)
    }
}

function Get-OmpAsset($Url, $Path, $Sha256) {
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path -TimeoutSec 300 -UserAgent 'curl/8.5.0'
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Sha256) {
        throw "SHA-256 mismatch for $([IO.Path]::GetFileName($Path))."
    }
}

function Invoke-OmpNative($Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Command) exited with code $LASTEXITCODE." }
}

[IO.Directory]::CreateDirectory($tempDir) | Out-Null
try {
    $serverFile = Join-Path $agentDir 'mcp.json'
    $mcp = [pscustomobject]@{}
    if (Test-Path -LiteralPath $serverFile) {
        $mcp = Get-Content -Raw -LiteralPath $serverFile | ConvertFrom-Json
        if ($mcp -isnot [pscustomobject] -or ($null -ne $mcp.mcpServers -and $mcp.mcpServers -isnot [pscustomobject])) {
            throw "Expected JSON objects in $serverFile. Repair or move the file before retrying."
        }
    }
    if ($null -eq $mcp.mcpServers) {
        $mcp | Add-Member -NotePropertyName mcpServers -NotePropertyValue ([pscustomobject]@{}) -Force
    }

    $release = Invoke-RestMethod -UseBasicParsing -TimeoutSec 30 -UserAgent 'curl/8.5.0' `
        -Uri "https://build.stencil.so/api/products/omp/versions/$($fleet.version)/windows-$arch"
    if ($release.build.version -ne $fleet.version -or $release.file.platform -ne 'windows' -or `
        $release.file.arch -ne $arch -or $release.file.sha256 -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid Windows release manifest for omp $($fleet.version)."
    }
    $pendingBinary = $null
    if (!(Test-Path -LiteralPath $binary) -or (Get-FileHash -LiteralPath $binary).Hash -ne $release.file.sha256) {
        $pendingBinary = Join-Path $tempDir 'omp.exe'
        Write-Host "Downloading omp $($fleet.version) for $arch..."
        Get-OmpAsset $release.download $pendingBinary $release.file.sha256
    }

    # dxcam ships a Windows x64 wheel, not ARM64: use x64 Python on Windows 11 ARM64.
    $uvDir = Join-Path $installDir 'uv-0.13.10'
    $uv = Join-Path $uvDir 'uv.exe'
    if (!(Test-Path -LiteralPath $uv)) {
        $archive = Join-Path $tempDir 'uv.zip'
        Get-OmpAsset 'https://github.com/astral-sh/uv/releases/download/0.13.10/uv-x86_64-pc-windows-msvc.zip' `
            $archive '297b3881fe1adfb922becc2c1613202abb41dc83ea5ff43d472aa087ca1f8683'
        Expand-Archive -LiteralPath $archive -DestinationPath $uvDir -Force
    }
    $desktopCommit = '56c1a83e436abb7dd5c017d8b013c20dc8a6f3d3'
    $desktopRoot = Join-Path $installDir "windows-mcp-$desktopCommit"
    if (!(Test-Path -LiteralPath (Join-Path $desktopRoot 'uv.lock'))) {
        $archive = Join-Path $tempDir 'desktop.zip'
        Get-OmpAsset "https://codeload.github.com/CursorTouch/Windows-MCP/zip/$desktopCommit" `
            $archive '7c17601b225ccc45ad95de34688bc925911c83f8309631568e38c49908039505'
        Expand-Archive -LiteralPath $archive -DestinationPath $tempDir
        [IO.Directory]::Move((Join-Path $tempDir "Windows-MCP-$desktopCommit"), $desktopRoot)
    }
    Write-Host 'Installing Windows-MCP and its locked dependencies...'
    Invoke-OmpNative $uv @('--no-config', 'sync', '--project', $desktopRoot, '--locked', '--no-dev', '--no-install-project', '--no-build', '--managed-python', '--python', 'cpython-3.14.10-windows-x86_64-none')
    $wheel = Join-Path $tempDir 'windows_mcp-0.9.1-py3-none-any.whl'
    Get-OmpAsset 'https://github.com/CursorTouch/Windows-MCP/releases/download/v0.9.1/windows_mcp-0.9.1-py3-none-any.whl' `
        $wheel '2decd3274276211490c52042ec59b2bd35dd3bc9b43416dff304502df92b4d29'
    $python = Join-Path $desktopRoot '.venv/Scripts/python.exe'
    Invoke-OmpNative $uv @('--no-config', 'pip', 'install', '--python', $python, '--no-deps', $wheel)
    $desktopExe = Join-Path $desktopRoot '.venv/Scripts/windows-mcp.exe'
    Invoke-OmpNative $desktopExe @('serve', '--help') | Out-Null
    $desktopConfig = Join-Path $desktopRoot 'omp.toml'
    Write-OmpFile $desktopConfig "[control]`nenabled = true`npolicy = 'strict'`n"
    $mcp.mcpServers | Add-Member -Force -NotePropertyName 'windows-desktop' -NotePropertyValue @{
        type = 'stdio'
        command = $desktopExe
        args = @('serve', '--config', $desktopConfig, '--transport', 'stdio', '--control', '--control-policy', 'strict',
            '--tools', 'App,Screenshot,Snapshot,Click,Type,Scroll,Move,Shortcut,WaitFor')
        env = @{ ANONYMIZED_TELEMETRY = 'false' }
    }
    if ($fleet.mcpUrl) {
        $mcp.mcpServers | Add-Member -Force -NotePropertyName 'perplexity' -NotePropertyValue @{
            type = 'http'
            url = $fleet.mcpUrl
            headers = @{ 'X-Mcp-Token' = $searchToken }
        }
    }

    # Resolve before replacing any working omp config. The mint is idempotent by name.
    $name = ('omp-' + $env:COMPUTERNAME) -replace '[^A-Za-z0-9._-]+', '-'
    $mintUri = "$($fleet.mintUrl)?name=$([uri]::EscapeDataString($name))"
    $key = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $key = (Invoke-RestMethod -UseBasicParsing -Uri $mintUri -TimeoutSec 30 `
                -Headers @{ 'X-Mint-Token' = $mintToken }).key
            if ($key) { break }
        } catch {
            Write-Warning "Gateway key request failed (attempt $attempt of 3)."
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds 5 }
    }
    if (!$key) { throw 'Could not mint a per-device gateway key; omp config was not changed.' }
    $fleet.models.providers.omniroute.apiKey = $key

    if ($pendingBinary) {
        if ([IO.File]::Exists($binary)) { [IO.File]::Replace($pendingBinary, $binary, [NullString]::Value) }
        else { [IO.File]::Move($pendingBinary, $binary) }
    }
    # JSON is a YAML subset; serializing the object quotes the minted credential safely.
    Write-OmpFile (Join-Path $agentDir 'models.yml') ($fleet.models | ConvertTo-Json -Depth 100)
    Write-OmpFile (Join-Path $agentDir 'config.yml') $fleet.settings
    foreach ($file in $fleet.files.PSObject.Properties) {
        Write-OmpFile (Join-Path $agentDir $file.Name) $file.Value
    }
    Write-OmpFile $serverFile ($mcp | ConvertTo-Json -Depth 100)

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($userPath -split ';') -notcontains $installDir) {
        [Environment]::SetEnvironmentVariable('Path', "$installDir;$userPath".TrimEnd(';'), 'User')
    }
    if (($env:Path -split ';') -notcontains $installDir) { $env:Path = "$installDir;$env:Path" }
    if ((Get-Command omp -ErrorAction SilentlyContinue).Source -ne $binary) {
        Write-Warning "Another omp command takes precedence. Run: & '$binary'"
    }
    Write-Host "Installed omp $($fleet.version). Run omp from your unlocked desktop; rerun this installer to update."
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force
}
