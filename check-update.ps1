$ErrorActionPreference = 'Stop'
$installRoot = (Get-Item -LiteralPath $PSScriptRoot).FullName
$repository = 'a1durs/fear-v1.0'
$mirrorHosts = @('ghfast.top', 'gh-proxy.com')
$managedFiles = @(
    'DoorLoopHorror.exe', 'DoorLoopHorror.pck', 'assets\lock_game\LockHost',
    'LICENSES.txt', 'check-update.ps1', 'version.json'
)

function Receive-Archive($url, $archivePath, $expectedHash) {
    & curl.exe --silent --fail --location --proto '=https' --proto-redir '=https' `
        --connect-timeout 8 --speed-limit 32768 --speed-time 20 --max-time 1800 `
        --output $archivePath $url
    if ($LASTEXITCODE -ne 0) { return $false }
    return (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash -eq $expectedHash
}

$lock = $null
$stageRoot = $null
$keepBackup = $false
$exitCode = 0
try {
    $lockPath = Join-Path $installRoot '.fear-update.lock'
    $lock = [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)

    $current = Get-Content -LiteralPath (Join-Path $installRoot 'version.json') -Raw | ConvertFrom-Json
    $installedVersion = [version]$current.version
    Write-Host "正在检查更新，当前版本 v$installedVersion…"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repository/releases/latest" `
        -UserAgent "FearGameUpdater/$installedVersion" -TimeoutSec 15 -Headers @{ Accept = 'application/vnd.github+json' }
    $tag = [string]$release.tag_name
    if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw 'GitHub 未返回有效的发行版本。' }
    $latestVersion = [version]$tag.Substring(1)
    if ($latestVersion -le $installedVersion) {
        Write-Host "已经是最新版本 v$installedVersion。"
        exit 0
    }

    $packageName = "Fear-Windows-$tag.zip"
    $asset = $release.assets | Where-Object { $_.name -eq $packageName -and $_.state -eq 'uploaded' } |
        Select-Object -First 1
    if ($asset.digest -notmatch '^sha256:[a-f0-9]{64}$') { throw '该版本缺少可验证的 Windows 安装包。' }
    $expectedHash = $asset.digest.Substring(7)
    $downloadUrl = "https://github.com/$repository/releases/download/$tag/$packageName"

    $stageRoot = Join-Path $installRoot ('.fear-update-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stageRoot)
    $archive = Join-Path $stageRoot $packageName
    Write-Host "发现 $tag，正在从 GitHub 下载…"
    if (-not (Receive-Archive $downloadUrl $archive $expectedHash)) {
        Write-Host '正在寻找镜像网站链接下载……'
        $downloaded = $false
        foreach ($mirrorHost in $mirrorHosts) {
            Write-Host "正在尝试镜像 $mirrorHost…"
            if (Receive-Archive "https://$mirrorHost/$downloadUrl" $archive $expectedHash) {
                $downloaded = $true
                break
            }
        }
        if (-not $downloaded) { throw '下载失败，未取得校验通过的安装包。' }
    }

    Write-Host '下载校验通过，正在解包…'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $unpacked = Join-Path $stageRoot 'unpacked'
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $unpacked)
    $payloadName = 'fear-v{0}.{1}' -f $latestVersion.Major, $latestVersion.Minor
    $payload = Join-Path $unpacked $payloadName
    foreach ($item in $managedFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $payload $item))) {
            throw "安装包缺少 $item。"
        }
    }
    $incoming = Get-Content -LiteralPath (Join-Path $payload 'version.json') -Raw | ConvertFrom-Json
    if ($incoming.version -ne $latestVersion.ToString() -or $incoming.tag -ne $tag) {
        throw '安装包内的版本与发行标签不一致。'
    }

    $gamePaths = @(
        (Join-Path $installRoot 'DoorLoopHorror.exe'),
        (Join-Path $installRoot 'assets\lock_game\LockHost\LockHost.exe')
    )
    $running = Get-Process -Name DoorLoopHorror,LockHost -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -in $gamePaths }
    if ($running) { throw '请先退出游戏，再运行检查更新。' }

    $backup = Join-Path $stageRoot 'backup'
    [void][IO.Directory]::CreateDirectory($backup)
    $backedUp = [Collections.Generic.List[string]]::new()
    $installed = [Collections.Generic.List[string]]::new()
    try {
        foreach ($item in $managedFiles) {
            $target = Join-Path $installRoot $item
            $original = Join-Path $backup (Split-Path -Leaf $item)
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            if (Test-Path -LiteralPath $target) {
                Move-Item -LiteralPath $target -Destination $original
                $backedUp.Add($item)
            }
            Move-Item -LiteralPath (Join-Path $payload $item) -Destination $target
            $installed.Add($item)
        }
    } catch {
        $keepBackup = $true
        foreach ($item in $installed) {
            Move-Item -LiteralPath (Join-Path $installRoot $item) -Destination (Join-Path $payload $item)
        }
        foreach ($item in $backedUp) {
            $original = Join-Path $backup (Split-Path -Leaf $item)
            Move-Item -LiteralPath $original -Destination (Join-Path $installRoot $item)
        }
        $keepBackup = $false
        throw
    }
    Write-Host "已更新到 $tag。"
} catch {
    Write-Host "更新失败。$($_.Exception.Message)" -ForegroundColor Yellow
    if ($keepBackup) { Write-Host "备份位于 $stageRoot" }
    $exitCode = 1
} finally {
    if ($stageRoot -and -not $keepBackup -and (Test-Path -LiteralPath $stageRoot)) {
        $resolvedStage = (Resolve-Path -LiteralPath $stageRoot).ProviderPath
        if ((Split-Path -Parent $resolvedStage) -eq $installRoot) {
            Remove-Item -LiteralPath $resolvedStage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($lock) { $lock.Dispose() }
}
exit $exitCode
