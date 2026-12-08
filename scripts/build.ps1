<#
.SYNOPSIS
    规范化文本文件行尾并调用 fnpack 打包飞牛 fnOS 应用。

.DESCRIPTION
    在 Windows 上编辑时，cmd/ 下的 bash 脚本很容易带上 CRLF 行尾，装到 fnOS 上会报
    "bad interpreter" 或莫名其妙的语法错误。本脚本在打包前统一转成 LF 并去掉 UTF-8 BOM。

    PostgreSQL 二进制以 postgresql.tar.xz 形式随包分发，安装时由 cmd/install_callback 解压。

    默认生成不签名包（--nosign），仅用于本地调试。正式上架前需按文档
    https://developer.fnnas.com/docs/quick-started/app-signing 申请证书，并改用 -Signed。

.PARAMETER Signed
    使用开发者证书签名（需先执行 fnpack cert import）。

.PARAMETER Fnpack
    fnpack 可执行文件路径，默认使用仓库内 _vendor/fnpack.exe，找不到时再查 PATH。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/build.ps1
#>
[CmdletBinding()]
param(
    [switch]$Signed,
    [string]$Fnpack = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$packDir = Join-Path $root "fnpostgresql"

function Convert-ToLf([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $bytes = $bytes[3..($bytes.Length - 1)]
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $text = $text -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Assert-Exists([string]$Path, [string]$Hint) {
    if (-not (Test-Path $Path)) { throw "缺少必需文件或目录：$Path $Hint" }
}

# ---- 1. 打包前检查（对齐文档中的 fnpack 打包检查表） ----
Assert-Exists (Join-Path $packDir "manifest") ""
Assert-Exists (Join-Path $packDir "config\privilege") ""
Assert-Exists (Join-Path $packDir "config\resource") ""
Assert-Exists (Join-Path $packDir "ICON.PNG") "（可执行 scripts/make-icons.ps1 生成）"
Assert-Exists (Join-Path $packDir "ICON_256.PNG") "（可执行 scripts/make-icons.ps1 生成）"
foreach ($dir in @("app", "cmd", "wizard")) {
    Assert-Exists (Join-Path $packDir $dir) ""
}
Assert-Exists (Join-Path $packDir "app\postgresql.tar.xz") "（请先执行 scripts/fetch-postgresql.ps1）"

# ---- 2. 行尾与 BOM 规范化 ----
$textFiles = @()
foreach ($sub in @("cmd", "config", "wizard", "app\scripts", "app\bin")) {
    $dir = Join-Path $packDir $sub
    if (Test-Path $dir) {
        $textFiles += @(Get-ChildItem -Path $dir -File | ForEach-Object { $_.FullName })
    }
}
$textFiles += @((Join-Path $packDir "manifest"), (Join-Path $packDir "LICENSE"))

$converted = 0
foreach ($file in $textFiles) {
    if (Test-Path $file -PathType Leaf) {
        Convert-ToLf $file
        $converted++
    }
}
Write-Host "已规范化 $converted 个文本文件的行尾（LF）"

# ---- 3. 定位 fnpack ----
if ($Fnpack -eq "") {
    $local = Join-Path $root "_vendor\fnpack.exe"
    if (Test-Path $local) {
        $Fnpack = $local
    }
    else {
        $cmd = Get-Command fnpack -ErrorAction SilentlyContinue
        if ($null -eq $cmd) {
            throw "未找到 fnpack。请从 https://developer.fnnas.com/docs/cli/fnpack 下载后放到 _vendor\fnpack.exe"
        }
        $Fnpack = $cmd.Source
    }
}

# ---- 4. 打包 ----
Push-Location $packDir
try {
    if ($Signed) {
        Write-Host "使用开发者证书签名打包"
        & $Fnpack build
    }
    else {
        Write-Host "生成未签名调试包（--nosign）"
        & $Fnpack build --nosign
    }
    if ($LASTEXITCODE -ne 0) { throw "fnpack build 失败，退出码 $LASTEXITCODE" }

    $fpks = @(Get-ChildItem -Path $packDir -Filter "*.fpk" | Sort-Object LastWriteTime -Descending)
    if ($fpks.Count -eq 0) { throw "未找到生成的 .fpk 文件" }
    $fpk = $fpks[0]

    # Windows 不保存 Unix 权限位，fnpack 打出的包里 cmd/* 没有可执行位。
    # 签名包不能重新打包（会破坏签名），只改 tar 头部的 mode 字段：
    # 文件内容一个字节不动，checksums.json 与签名因此仍然有效。
    # 未签名包直接按内容重写，并同步 manifest.checksum。
    $python = Get-Command python -ErrorAction SilentlyContinue
    if ($null -eq $python) {
        Write-Warning "未找到 Python，跳过权限位修正。cmd/* 在 fnOS 上可能无法直接执行。"
    }
    elseif ($Signed) {
        & $python.Source -I (Join-Path $root "scripts\patch-signed-modes.py") $fpk.FullName
        if ($LASTEXITCODE -ne 0) { throw "签名包权限位修正失败，退出码 $LASTEXITCODE" }
    }
    else {
        & $python.Source -I (Join-Path $root "scripts\fix-fpk-modes.py") $fpk.FullName
        if ($LASTEXITCODE -ne 0) { throw "权限位修正失败，退出码 $LASTEXITCODE" }
    }

    $sizeMb = [math]::Round($fpk.Length / 1MB, 1)
    Write-Host ""
    Write-Host "生成：$($fpk.FullName) ($sizeMb MB)"
    Write-Host "安装测试：appcenter-cli install-fpk $($fpk.Name)"
}
finally {
    Pop-Location
}