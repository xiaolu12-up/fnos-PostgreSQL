<#
.SYNOPSIS
    下载 PostgreSQL 官方源码构建的二进制（theseus-rs/postgresql-binaries），
    以 postgresql.tar.xz 放入应用包目录 fnpostgresql/app。

.DESCRIPTION
    飞牛 fnOS 官方没有提供 PostgreSQL 运行时或中间件服务，因此本应用把 PostgreSQL
    二进制一并打包。PostgreSQL 官方不发布 Linux 通用二进制（EDB 公开下载页仅提供
    9.x 时代的旧版），本工程选用 theseus-rs/postgresql-binaries：在公开 CI 中自
    PostgreSQL 官方源码构建（GitHub Actions，附 SBOM 与 provenance 证明），
    gnu 变体自带全部运行库（ICU/OpenSSL/libxml2/readline/zstd/lz4/libpq 等，均通过
    $ORIGIN/../lib RUNPATH 自包含），且包含完整客户端工具（psql/pg_dump/pg_basebackup
    /pg_upgrade/pg_isready 等），一个归档即可运行。

.PARAMETER Version
    PostgreSQL 版本号（形如 18.7.0）。可用版本见
    https://github.com/theseus-rs/postgresql-binaries/releases

.PARAMETER Arch
    x86 对应 x86_64，arm 对应 aarch64。一个应用包只能包含一种架构，
    脚本会同步修改 manifest 的 platform 与 version 字段。

.PARAMETER Tarball
    可选。指定本地已下载的 .tar.gz，跳过下载（适用于内网构建）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/fetch-postgresql.ps1 -Version 18.7.0 -Arch x86
#>
[CmdletBinding()]
param(
    [string]$Version = "18.7.0",
    [ValidateSet("x86", "arm")]
    [string]$Arch = "x86",
    [string]$Tarball = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$vendorDir = Join-Path $root "_vendor"
$packApp = Join-Path $root "fnpostgresql\app"
$platform = if ($Arch -eq "arm") { "aarch64" } else { "x86_64" }
$target = "$platform-unknown-linux-gnu"

New-Item -ItemType Directory -Force -Path $vendorDir | Out-Null

# 返回下载后的文件路径；下载失败抛错
function Get-PgArchive([string[]]$Urls, [string]$FileName) {
    $outFile = Join-Path $vendorDir $FileName
    foreach ($url in @($Urls)) {
        Write-Host "下载 $url"
        # -C - 支持断点续传；--retry 处理网络偶发重置
        & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 `
            --connect-timeout 20 -C - -o $outFile $url
        if ($LASTEXITCODE -eq 0 -and (Test-Path $outFile)) {
            $len = (Get-Item $outFile).Length
            if ($len -gt 1MB) {
                Write-Host "完成：$([math]::Round($len / 1MB, 1)) MB"
                return $outFile
            }
        }
        Write-Warning "下载失败或文件过小，尝试下一个地址"
    }
    throw "无法下载 PostgreSQL $Version（$target）。请确认版本号存在，或用 -Tarball 指定本地文件。"
}

if ($Tarball -ne "") {
    if (-not (Test-Path $Tarball)) { throw "指定的 tarball 不存在：$Tarball" }
    $archive = (Resolve-Path $Tarball).Path
}
else {
    $releaseUrl = "https://github.com/theseus-rs/postgresql-binaries/releases/download/$Version"
    $fileName = "postgresql-$Version-$target.tar.gz"
    $urls = @(
        "$releaseUrl/$fileName",
        # ghproxy 等镜像，供直连 GitHub 失败时兜底
        "https://ghproxy.cn/$releaseUrl/$fileName"
        "https://gh-proxy.com/$releaseUrl/$fileName"
    )
    $archive = Get-PgArchive -Urls $urls -FileName $fileName

    # 校验 SHA-256：发布物附 .sha256，与下载文件逐一比对
    $shaFile = Join-Path $vendorDir "$fileName.sha256"
    Write-Host "下载校验文件 $releaseUrl/$fileName.sha256"
    & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 `
        --connect-timeout 20 -o $shaFile "$releaseUrl/$fileName.sha256"
    if ($LASTEXITCODE -eq 0 -and (Test-Path $shaFile)) {
        $expected = ((Get-Content $shaFile -TotalCount 1) -split '\s+')[0].ToLowerInvariant()
        $actual = (Get-FileHash -Algorithm SHA256 $archive).Hash.ToLowerInvariant()
        if ($expected -ne $actual) {
            throw "SHA-256 校验失败：期望 $expected，实际 $actual"
        }
        Write-Host "SHA-256 校验通过：$expected"
    }
    else {
        Write-Warning "无法下载 .sha256 校验文件，跳过哈希校验（请自行确认来源可信）"
    }
}

# 转换为 tar.xz 以减小应用包体积：xz 比 gzip 小约 35%（25MB vs 40MB），
# fnOS 端解压由 install_callback 完成（系统自带 xz-utils）。用 Python tarfile
# 流式重打包：不经过磁盘解包，权限位、符号链接等元数据原样保留。
$archiveOut = Join-Path $packApp "postgresql.tar.xz"
New-Item -ItemType Directory -Force -Path $packApp | Out-Null
$pythonExe = Get-Command python -ErrorAction SilentlyContinue
if ($null -eq $pythonExe) {
    throw "需要 Python（用于 gz -> xz 流式重打包）。请安装 Python 后重试。"
}
& $pythonExe.Source -I -c @"
import tarfile
with tarfile.open(r'$archive', 'r|gz') as fin, tarfile.open(r'$archiveOut', 'w|xz', preset=9) as fout:
    for member in fin:
        if member.isfile():
            fout.addfile(member, fin.extractfile(member))
        else:
            fout.addfile(member)
"@
if ($LASTEXITCODE -ne 0) { throw "gz 转 xz 重打包失败" }

# 校验归档可读且确实包含 postgres、psql 与 COPYRIGHT（PostgreSQL 许可证文本）
# 用 Windows 自带的 bsdtar（System32），避免 PATH 里的 GNU tar 把 "C:\..." 当远程主机
$tarExe = Join-Path $env:SystemRoot "System32\tar.exe"
if (-not (Test-Path $tarExe)) { $tarExe = "tar.exe" }
$listing = & $tarExe -tf $archiveOut 2>&1
if ($LASTEXITCODE -ne 0) { throw "PostgreSQL 归档无法读取：$archiveOut" }
if (-not ($listing | Where-Object { $_ -match '/bin/postgres$' })) {
    throw "PostgreSQL 归档中未找到 bin/postgres：$archiveOut"
}
if (-not ($listing | Where-Object { $_ -match '/bin/psql$' })) {
    throw "PostgreSQL 归档中未找到 bin/psql：$archiveOut"
}
if (-not ($listing | Where-Object { $_ -match '/COPYRIGHT$' })) {
    Write-Warning "未在压缩包中找到 COPYRIGHT 文件，发布前请手动补充 PostgreSQL 许可证文本"
}

# 同步 manifest 的 platform 与 version，避免声明与二进制不一致；用无 BOM 写入
$manifestPath = Join-Path $root "fnpostgresql\manifest"
$manifest = [System.IO.File]::ReadAllText($manifestPath)
$manifest = [regex]::Replace($manifest, "(?m)^platform=.*$", "platform=$Arch")
$manifest = [regex]::Replace($manifest, "(?m)^version=.*$", "version=$Version-1")
[System.IO.File]::WriteAllText($manifestPath, $manifest, (New-Object System.Text.UTF8Encoding($false)))

$archiveMb = [math]::Round((Get-Item $archiveOut).Length / 1MB, 1)
Write-Host ""
Write-Host "完成：$archiveOut"
Write-Host "归档体积约 $archiveMb MB，manifest.platform 已设为 $Arch，version 已设为 $Version-1"
Write-Host "安装时由 cmd/install_callback 解压到 APPDEST/pgsql"
Write-Host "下一步：powershell -ExecutionPolicy Bypass -File scripts/build.ps1"