# Rendered by the fleet bootstrap service. Re-run to update omp and its managed settings.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:OS -ne 'Windows_NT') { throw 'Run this installer in Windows PowerShell or PowerShell on Windows.' }
# PS 5.1's .NET Framework may still default to TLS 1.0 on a fresh Windows; every
# download here is HTTPS-only, so force the modern protocol for both hosts.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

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
    $desktopCommit = $fleet.desktop.commit
    $desktopRoot = Join-Path $installDir "windows-mcp-$desktopCommit"
    $desktopExe = Join-Path $desktopRoot '.venv/Scripts/windows-mcp.exe'
    $python = Join-Path $desktopRoot '.venv/Scripts/python.exe'
    # Stamp-guard: omp's sessions RUN windows-mcp.exe from this venv, and Windows
    # locks running exes - a re-run that re-synced (or reinstalled the wheel) died on
    # `uv sync` with os error 32 (measured on the VM 2026-12-21). The stamp holds the
    # fleet wheel version; re-install only on a version change (the pin bump), when
    # killing the old server is exactly right - the updated one starts next launch.
    $desktopStampFile = Join-Path $desktopRoot '.omp-wheel-version'
    $desktopStamp = if (Test-Path -LiteralPath $desktopStampFile) { (Get-Content -Raw $desktopStampFile).Trim() } else { '' }
    if ($desktopStamp -ne $fleet.desktop.version) {
        if (Test-Path -LiteralPath $desktopExe) {
            Get-Process -Name 'windows-mcp' -ErrorAction SilentlyContinue | Stop-Process -Force
            Start-Sleep -Seconds 1
        }
        if (!(Test-Path -LiteralPath (Join-Path $desktopRoot 'uv.lock'))) {
            $archive = Join-Path $tempDir 'desktop.zip'
            Get-OmpAsset "https://codeload.github.com/CursorTouch/Windows-MCP/zip/$desktopCommit" `
                $archive '7c17601b225ccc45ad95de34688bc925911c83f8309631568e38c49908039505'
            Expand-Archive -LiteralPath $archive -DestinationPath $tempDir
            [IO.Directory]::Move((Join-Path $tempDir "Windows-MCP-$desktopCommit"), $desktopRoot)
        }
        Write-Host "Installing Windows-MCP $($fleet.desktop.version) and its locked dependencies..."
        Invoke-OmpNative $uv @('--no-config', 'sync', '--project', $desktopRoot, '--locked', '--no-dev', '--no-install-project', '--no-build', '--managed-python', '--python', $fleet.desktop.python)
        $wheel = Join-Path $tempDir "windows_mcp-$($fleet.desktop.version)-py3-none-any.whl"
        Get-OmpAsset "https://github.com/CursorTouch/Windows-MCP/releases/download/v$($fleet.desktop.version)/windows_mcp-$($fleet.desktop.version)-py3-none-any.whl" `
            $wheel $fleet.desktop.sha256
        Invoke-OmpNative $uv @('--no-config', 'pip', 'install', '--python', $python, '--no-deps', $wheel)
        Invoke-OmpNative $desktopExe @('serve', '--help') | Out-Null
        Set-Content -Path $desktopStampFile -Value $fleet.desktop.version -Encoding ascii
    }
    $desktopConfig = Join-Path $desktopRoot 'omp.toml'
    # consent_countdown_seconds (fleet-rendered, default 0): 0 skips the "AI is about
    # to take control" modal and its wait (owner ruling 2026-12-21). The remaining
    # safety nets are upstream's and untouched: a call never runs while the person is
    # physically holding key/mouse (PHYSICAL_INPUT_HELD), and moving the mouse
    # mid-call triggers the takeover (the next call fails USER_CONTROL until the
    # desktop idles out) - so the agent only ever acts on a free desktop.
    Write-OmpFile $desktopConfig "[control]`nenabled = true`npolicy = 'strict'`nconsent_countdown_seconds = $($fleet.desktopControl.consentCountdownSeconds)`n"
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

    # --- 3. herdr-core (hc): the cross-machine agent bus -------------------------------
    # Upstream's installer layout (%LOCALAPPDATA%\Programs\herdr-core, hc.exe hardlink,
    # ConPTY beside it) so a later `hc update` or `irm install.ps1 | iex` swaps in place;
    # the FETCH is pinned (version + sha256, fleet-rendered) - the fleet box speaks the
    # same hc as nixpkgs' herdr-core (modules/services/herdr.nix), so a version bump
    # lands as one option here. Agents on this PC reach every other herdr machine, and
    # hub machines reach this one, over plain ssh (`hc machine add`).
    $hcDir = Join-Path $env:LOCALAPPDATA 'Programs\herdr-core'
    $hcExe = Join-Path $hcDir 'herdr-core.exe'
    if ($arch -ne 'x86_64') {
        Write-Warning 'herdr-core ships no Windows ARM64 build yet - skipping hc.'
    } else {
        $have = $null
        if (Test-Path $hcExe) { $have = (& $hcExe --version 2>$null) -replace '^hc ', '' }
        if ($have -ne $fleet.herdrCore.version) {
            Write-Host "Installing herdr-core $($fleet.herdrCore.version)..."
            $hcZip = Join-Path $tempDir 'hc.zip'
            Get-OmpAsset $fleet.herdrCore.url $hcZip $fleet.herdrCore.sha256
            $hcExtract = Join-Path $tempDir 'hc'
            Expand-Archive -LiteralPath $hcZip -DestinationPath $hcExtract -Force
            if (!(Test-Path (Join-Path $hcExtract 'conpty\conpty.dll'))) { throw 'the herdr-core archive holds no complete hc' }
            if (Test-Path $hcExe) {
                # The planned swap: running terminals keep running (upstream install.ps1).
                Invoke-OmpNative $hcExe @('update', '--from', (Join-Path $hcExtract 'herdr-core.exe'))
            } else {
                [IO.Directory]::CreateDirectory($hcDir) | Out-Null
                Copy-Item -Recurse -Force (Join-Path $hcExtract 'herdr-core.exe'), (Join-Path $hcExtract 'conpty') $hcDir
                if (!(Get-Command hc -ErrorAction SilentlyContinue) -and !(Test-Path (Join-Path $hcDir 'hc.exe'))) {
                    try { New-Item -ItemType HardLink -Path (Join-Path $hcDir 'hc.exe') -Target $hcExe | Out-Null }
                    catch { Copy-Item $hcExe (Join-Path $hcDir 'hc.exe') }   # PS 5.1 has no HardLink item type
                }
            }
        }
    }

    # --- 4. the ssh server (elevated runs only) ----------------------------------------
    # One line should turn ANY Windows box into a machine the fleet can ssh and the
    # herdr hub can dial - but the OpenSSH.Server capability needs admin, so an
    # unprivileged run installs user-scope only and SAYS what is missing instead of
    # failing (owner ran the agent install first, ssh second, from the same URL).
    # administrators_authorized_keys: on a workgroup box sshd IGNORES the per-user
    # authorized_keys for Administrators members and requires this file, strict-ACLed;
    # an existing one is the operator's, never overwritten.
    $isAdmin = try {
        ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
            ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
    if ($isAdmin) {
        $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
        if ($cap.State -ne 'Installed') {
            Write-Host 'Installing the OpenSSH server (needs the Windows component store)...'
            Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
        }
        $keyFile = 'C:\ProgramData\ssh\administrators_authorized_keys'
        if (!(Test-Path $keyFile)) {
            [IO.File]::WriteAllText($keyFile, $fleet.operatorKeys, $utf8)
            icacls $keyFile /inheritance:r /grant 'SYSTEM:F' /grant 'Administrators:F' | Out-Null
            Write-Host 'fleet operator keys written to administrators_authorized_keys'
        } else {
            Write-Host "$keyFile already exists - left untouched"
        }
        Set-Service sshd -StartupType Automatic
        if ((Get-Service sshd).Status -ne 'Running') { Start-Service sshd }
    } else {
        Write-Warning 'not elevated: sshd was NOT enabled. Re-run this one-liner from an Administrator PowerShell to add it.'
    }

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

    foreach ($dir in @($installDir, $hcDir)) {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if (($userPath -split ';') -notcontains $dir) {
            [Environment]::SetEnvironmentVariable('Path', "$dir;$userPath".TrimEnd(';'), 'User')
        }
        if (($env:Path -split ';') -notcontains $dir) { $env:Path = "$dir;$env:Path" }
    }
    if ((Get-Command omp -ErrorAction SilentlyContinue).Source -ne $binary) {
        Write-Warning "Another omp command takes precedence. Run: & '$binary'"
    }
    Write-Host "Installed omp $($fleet.version) + hc. Run omp from your unlocked desktop; rerun this installer to update."
    Write-Host 'Cross-machine agents: hc machine add <user@host> from here, or hc run --on <machine> --bg --name worker omp.'
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force
}
