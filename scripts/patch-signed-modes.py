#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给已签名的 .fpk 修正 cmd/* 的可执行位，且不破坏签名。

背景：
    fnpack 在 Windows 上打包时所有文件都是 0666，cmd/ 下的生命周期脚本没有可执行位。
    但签名包不能重新打包，否则 META-INF/signature.json 与 checksums.json 全部失效。

思路：
    fpk 是 gzip 压缩的 tar，文件权限只存在于 **tar 头部的 mode 字段**，不属于文件内容。
    checksums.json 记录的是每个文件内容的 SHA256，签名覆盖的是 checksums.json。
    因此只改 tar 头部的 mode（并重算该头部的校验和），文件内容一个字节都不动，
    所有 SHA256 仍然成立，签名依旧有效。

    注意：只处理外层 tar 里的 cmd/*。app.tgz 内的二进制（pgsql/bin/*）不做处理——
    改动它会改变 app.tgz 的内容哈希。这些文件由 install_callback 在安装时 chmod。

用法：
    python -I scripts/patch-signed-modes.py fnpostgresql/asia.xiaoxaio.postgresql.fpk
"""

import gzip
import os
import sys
import tempfile

BLOCK = 512
MODE_OFFSET = 100
MODE_LEN = 8
CHKSUM_OFFSET = 148
CHKSUM_LEN = 8
SIZE_OFFSET = 124
SIZE_LEN = 12
TYPE_OFFSET = 156
MAGIC_OFFSET = 257

MODE_EXEC = b"0000755\x00"

# 需要补可执行位的顶层前缀（目录名本身也一并处理）
EXEC_PREFIXES = ("cmd/",)
EXEC_DIRS = ("cmd",)


def _parse_octal(field: bytes) -> int:
    text = field.split(b"\x00", 1)[0].strip()
    if not text:
        return 0
    try:
        return int(text, 8)
    except ValueError:
        return 0


def _format_mode(mode: int) -> bytes:
    return ("%07o" % mode).encode("ascii") + b"\x00"


def _recalc_checksum(header: bytearray) -> None:
    header[CHKSUM_OFFSET:CHKSUM_OFFSET + CHKSUM_LEN] = b" " * CHKSUM_LEN
    total = sum(header)
    header[CHKSUM_OFFSET:CHKSUM_OFFSET + CHKSUM_LEN] = ("%06o" % total).encode("ascii") + b"\x00 "


def _entry_name(header: bytes) -> str:
    name = header[0:100].split(b"\x00", 1)[0]
    prefix = header[345:500].split(b"\x00", 1)[0]
    if prefix:
        return (prefix + b"/" + name).decode("utf-8", "replace")
    return name.decode("utf-8", "replace")


def _needs_exec(name: str, is_dir: bool) -> bool:
    if is_dir:
        return name.rstrip("/") in EXEC_DIRS
    return name.startswith(tuple(EXEC_PREFIXES))


def patch_tar(data: bytes) -> tuple:
    """返回 (新 tar 字节, 被修改的条目数)。"""
    buf = bytearray(data)
    pos = 0
    changed = 0
    total = len(buf)

    while pos + BLOCK <= total:
        header = buf[pos:pos + BLOCK]
        if header == b"\x00" * BLOCK:
            break
        if header[MAGIC_OFFSET:MAGIC_OFFSET + 5] != b"ustar":
            # 不是标准 ustar 头，停止处理，避免误改
            break

        size = _parse_octal(bytes(header[SIZE_OFFSET:SIZE_OFFSET + SIZE_LEN]))
        is_dir = header[TYPE_OFFSET:TYPE_OFFSET + 1] == b"5"
        name = _entry_name(bytes(header))

        if _needs_exec(name, is_dir) and bytes(header[MODE_OFFSET:MODE_OFFSET + MODE_LEN]) != MODE_EXEC:
            block = bytearray(header)
            block[MODE_OFFSET:MODE_OFFSET + MODE_LEN] = MODE_EXEC
            _recalc_checksum(block)
            buf[pos:pos + BLOCK] = block
            changed += 1

        pos += BLOCK + ((size + BLOCK - 1) // BLOCK) * BLOCK

    return bytes(buf), changed


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: python -I scripts/patch-signed-modes.py <package.fpk>", file=sys.stderr)
        return 2

    fpk_path = sys.argv[1]
    if not os.path.isfile(fpk_path):
        print(f"文件不存在: {fpk_path}", file=sys.stderr)
        return 1

    with gzip.open(fpk_path, "rb") as fp:
        raw = fp.read()

    patched, changed = patch_tar(raw)
    if changed == 0:
        print("无需修改：cmd/* 已是可执行位")
        return 0

    fd, tmp_path = tempfile.mkstemp(suffix=".fpk", dir=os.path.dirname(os.path.abspath(fpk_path)))
    os.close(fd)
    try:
        with open(tmp_path, "wb") as raw_out:
            with gzip.GzipFile(filename="", mode="wb", fileobj=raw_out, compresslevel=9, mtime=0) as gz:
                gz.write(patched)
        os.replace(tmp_path, fpk_path)
    except Exception:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise

    print(f"已修正 {changed} 个 tar 条目的可执行位（文件内容未改动，签名保持有效）")
    return 0


if __name__ == "__main__":
    sys.exit(main())