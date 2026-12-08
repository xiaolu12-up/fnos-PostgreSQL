<#
.SYNOPSIS
    生成应用包图标 ICON.PNG (64x64) 与 ICON_256.PNG (256x256)。

.DESCRIPTION
    采用 PostgreSQL 官方标志（assets/postgresql-logo.png，大象 + PostgreSQL 字标，
    白底），自动裁掉白边后等比缩放居中到白色圆角卡片上。符合飞牛 fnOS 图标要求：
    sRGB、正方形画布、圆角矩形主体、四周留白。

    商标提示：PostgreSQL 大象标识（Slonik）与名称是 PostgreSQL Global Development
    Group 的注册商标，用于指示 PostgreSQL 数据库的衍生应用通常属于可接受范围，但
    公开发布前请确认符合其商标使用政策
    （https://www.postgresql.org/about/policies/trademarks/）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/make-icons.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Drawing

$root = Split-Path -Parent $PSScriptRoot
$packDir = Join-Path $root "fnpostgresql"
$sourcePath = Join-Path $root "assets\postgresql-logo.png"

if (-not (Test-Path $sourcePath)) {
    throw "找不到标志源图：$sourcePath"
}

$source = @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

public static class PgIcon
{
    // 判断像素是否属于"非白"内容，用于自动裁边
    private static bool IsContent(Color c)
    {
        return c.A > 8 && (c.R < 245 || c.G < 245 || c.B < 245);
    }

    private static RectangleF ContentBox(Bitmap img)
    {
        int minX = img.Width, minY = img.Height, maxX = -1, maxY = -1;
        for (int y = 0; y < img.Height; y++)
        {
            for (int x = 0; x < img.Width; x++)
            {
                if (!IsContent(img.GetPixel(x, y))) continue;
                if (x < minX) minX = x;
                if (y < minY) minY = y;
                if (x > maxX) maxX = x;
                if (y > maxY) maxY = y;
            }
        }
        if (maxX < 0) return new RectangleF(0, 0, img.Width, img.Height);
        return new RectangleF(minX, minY, maxX - minX + 1, maxY - minY + 1);
    }

    private static GraphicsPath RoundRect(float x, float y, float w, float h, float r)
    {
        var p = new GraphicsPath();
        float d = r * 2;
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    // 绘制图标：白色圆角卡片 + 官方标志（大象 + PostgreSQL 字标）居中
    public static void Draw(string srcPath, string dstPath, int size)
    {
        float s = size / 256f;

        using (var img = new Bitmap(srcPath))
        {
            RectangleF box = ContentBox(img);

            using (var bmp = new Bitmap(size, size, PixelFormat.Format32bppArgb))
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.Clear(Color.Transparent);

                // 白色圆角卡片主体（留白 8px，圆角半径 52px，与系统图标风格一致）
                using (var body = RoundRect(8 * s, 8 * s, 240 * s, 240 * s, 52 * s))
                using (var white = new SolidBrush(Color.White))
                using (var edge = new Pen(Color.FromArgb(22, 0, 0, 0), 1 * s))
                {
                    g.FillPath(white, body);
                    g.DrawPath(edge, body);
                }

                // 标志等比缩放进 200x200 的内容区并居中
                float maxSide = 200 * s;
                float scale = Math.Min(maxSide / box.Width, maxSide / box.Height);
                float w = box.Width * scale;
                float h = box.Height * scale;
                float x = (size - w) / 2f;
                float y = (size - h) / 2f;
                g.DrawImage(img, new RectangleF(x, y, w, h), box, GraphicsUnit.Pixel);

                bmp.Save(dstPath, ImageFormat.Png);
            }
        }
    }
}
"@

if (-not ("PgIcon" -as [type])) {
    Add-Type -TypeDefinition $source -ReferencedAssemblies System.Drawing
}

foreach ($spec in @(
        @{ Name = "ICON.PNG"; Size = 64 },
        @{ Name = "ICON_256.PNG"; Size = 256 }
    )) {
    $outPath = Join-Path $packDir $spec.Name
    [PgIcon]::Draw((Resolve-Path $sourcePath).Path, $outPath, [int]$spec.Size)
    if (-not (Test-Path $outPath)) { throw "图标生成失败：$outPath" }
    Write-Host "已生成 $outPath ($($spec.Size)x$($spec.Size))"
}