#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""修正 .fpk 内的文件权限位，并同步更新 manifest 的校验和。

为什么需要这个脚本：
    fnpack 在 Windows 上打包时，NTFS 不保存 Unix 权限位，tar 内所有文件都会变成
    0666 / 目录 0777。装到 fnOS 后 cmd/main 等脚本没有可执行位，应用无法启动。
    本脚本把包按约定重写权限位：

        cmd/*               -> 0755（生命周期脚本）
        app.tgz/bin/*       -> 0755（fnpsql 等包装脚本）
        app.tgz/pgsql/bin/* -> 0755（postgres 等二进制，归档解压后生成）
        其余文件             -> 0644
        所有目录             -> 0755

两个必须遵守的格式约束（否则 fnOS 会提示"不是有效的 fpk 文件"）：
    1. fpk 本身是 **gzip 压缩的 tar**，重写后必须仍然是 gzip；
    2. manifest 的 checksum 字段是 app.tgz 的 MD5，重写 app.tgz 后必须同步。

注意：签名包内的签名文件会因此失效。**正式发布必须在 Linux 上打包并签名**，
本脚本只用于 Windows 本地调试包（fnpack build --nosign）。

用法：
    python -I scripts/fix-fpk-modes.py fnpostgresql/asia.xiaoxaio.postgresql.fpk
"""

import gzip
import hashlib
import io
import os
import re
import sys
import tarfile
import tempfile

MODE_FILE = 0o644
MODE_EXEC = 0o755
MODE_DIR = 0o755

# fpk 顶层需要可执行位的路径前缀
TOP_EXEC_PREFIXES = ("cmd/",)

# app.tgz 内需要可执行位的路径前缀
APP_EXEC_PREFIXES = ("bin/", "pgsql/bin/")

APP_TAR_NAME = "app.tgz"
MANIFEST_NAME = "manifest"

# 与 fnpack（Go archive/tar）保持一致：USTAR + gzip(mtime=0, 无文件名)
TAR_FORMAT = tarfile.USTAR_FORMAT
GZIP_LEVEL = 9
GZIP_MTIME = 0

# manifest 中的校验和行，例如：checksum                   = ec11cd6d...
CHECKSUM_PATTERN = re.compile(r"(?m)^(checksum\s*=\s*)([0-9a-fA-F]{32})\s*$")


def _mode_for(name: str, exec_prefixes) -> int:
    if name.endswith("/"):
        return MODE_DIR
    if name.startswith(tuple(exec_prefixes)):
        return MODE_EXEC
    return MODE_FILE


def _write_tar_gz(path: str, entries, exec_prefixes) -> None:
    """按 USTAR + gzip 写出一份 tar.gz。"""
    with open(path, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=GZIP_LEVEL, mtime=GZIP_MTIME) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=TAR_FORMAT) as tf_out:
                for member, payload in entries:
                    new_info = tarfile.TarInfo(member.name)
                    new_info.mtime = member.mtime
                    new_info.uid = 0
                    new_info.gid = 0
                    new_info.uname = ""
                    new_info.gname = ""
                    if member.isdir():
                        new_info.type = tarfile.DIRTYPE
                        new_info.mode = MODE_DIR
                        tf_out.addfile(new_info)
                    elif member.isfile():
                        data_bytes = payload if payload is not None else b""
                        new_info.type = tarfile.REGTYPE
                        new_info.size = len(data_bytes)
                        new_info.mode = _mode_for(member.name, exec_prefixes)
                        tf_out.addfile(new_info, io.BytesIO(data_bytes))
                    elif member.issym():
                        new_info.type = tarfile.SYMTYPE
                        new_info.linkname = member.linkname
                        new_info.mode = MODE_FILE
                        tf_out.addfile(new_info)
                    elif member.islnk():
                        new_info.type = tarfile.LNKTYPE
                        new_info.linkname = member.linkname
                        new_info.mode = MODE_FILE
                        tf_out.addfile(new_info)
                    # 其余类型（设备文件等）忽略


def _read_entries(path: str):
    """读取 tar.gz，返回 [[TarInfo, bytes|None], ...]。"""
    entries = []
    with tarfile.open(path, "r:*") as tf:
        for member in tf.getmembers():
            payload = None
            if member.isfile():
                handle = tf.extractfile(member)
                payload = handle.read() if handle is not None else b""
            entries.append([member, payload])
    return entries


def _rewrite_app_tar(data: bytes) -> bytes:
    """重写 app.tgz（权限位），返回新的 gzip 字节流。"""
    with tempfile.NamedTemporaryFile(delete=False, suffix=".tgz") as tmp:
        tmp.write(data)
        src_path = tmp.name

    out_path = ""
    try:
        entries = _read_entries(src_path)
        with tempfile.NamedTemporaryFile(delete=False, suffix=".tgz") as out:
            out_path = out.name
        _write_tar_gz(out_path, entries, APP_EXEC_PREFIXES)
        with open(out_path, "rb") as fp:
            return fp.read()
    finally:
        os.remove(src_path)
        if out_path and os.path.exists(out_path):
            os.remove(out_path)


def _patch_checksum(manifest_bytes: bytes, digest: str) -> bytes:
    """把 manifest 的 checksum 换成新的 MD5。"""
    text = manifest_bytes.decode("utf-8")
    if not CHECKSUM_PATTERN.search(text):
        return manifest_bytes
    patched = CHECKSUM_PATTERN.sub(lambda m: f"{m.group(1)}{digest}", text, count=1)
    return patched.encode("utf-8")


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: python -I scripts/fix-fpk-modes.py <package.fpk>", file=sys.stderr)
        return 2

    fpk_path = sys.argv[1]
    if not os.path.isfile(fpk_path):
        print(f"文件不存在: {fpk_path}", file=sys.stderr)
        return 1

    entries = _read_entries(fpk_path)

    # 第一遍：重写 app.tgz 并记录新的 MD5
    app_tar_digest = ""
    for item in entries:
        member, payload = item
        if member.isfile() and member.name == APP_TAR_NAME and payload is not None:
            new_bytes = _rewrite_app_tar(payload)
            app_tar_digest = hashlib.md5(new_bytes).hexdigest()
            item[1] = new_bytes

    # 第二遍：同步 manifest 内的 checksum
    if app_tar_digest:
        for item in entries:
            member, payload = item
            if member.isfile() and member.name == MANIFEST_NAME and payload is not None:
                item[1] = _patch_checksum(payload, app_tar_digest)

    fd, tmp_path = tempfile.mkstemp(suffix=".fpk", dir=os.path.dirname(os.path.abspath(fpk_path)))
    os.close(fd)

    try:
        _write_tar_gz(tmp_path, entries, TOP_EXEC_PREFIXES)
        os.replace(tmp_path, fpk_path)
    except Exception:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise

    print(f"已修正权限位: {fpk_path}")
    if app_tar_digest:
        print(f"app.tgz MD5: {app_tar_digest}（manifest.checksum 已同步）")
    return 0


if __name__ == "__main__":
    sys.exit(main())