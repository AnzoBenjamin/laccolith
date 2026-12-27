#!/usr/bin/env python3
"""Create and compare a deterministic, non-following source-tree manifest."""

from __future__ import annotations

import hashlib
import json
import os
import stat
import sys
from typing import Any

EXCLUDED_DIRECTORIES = {".git", "_build"}
CHUNK_SIZE = 1024 * 1024


class SourceManifestError(Exception):
    """The source tree could not be qualified safely."""


def _path_error(action: str, path: str, error: OSError) -> SourceManifestError:
    return SourceManifestError(f"{action} {path}: {error.strerror or error}")


def _same_file(left: os.stat_result, right: os.stat_result) -> bool:
    return (left.st_dev, left.st_ino, left.st_mode, left.st_size, left.st_mtime_ns, left.st_ctime_ns) == (
        right.st_dev,
        right.st_ino,
        right.st_mode,
        right.st_size,
        right.st_mtime_ns,
        right.st_ctime_ns,
    )


def _read_regular(directory_fd: int, name: str, relative: str, initial: os.stat_result) -> tuple[int, bytes]:
    digest = hashlib.sha256()
    size = 0
    # A replacement FIFO must not block the crawl between stat and open.
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        file_fd = os.open(name, flags, dir_fd=directory_fd)
    except OSError as error:
        raise _path_error("open source", relative, error) from error
    try:
        opened = os.fstat(file_fd)
        if not stat.S_ISREG(opened.st_mode) or not _same_file(initial, opened):
            raise SourceManifestError(f"source changed while being opened: {relative}")
        with os.fdopen(file_fd, "rb", closefd=False) as source:
            while True:
                chunk = source.read(CHUNK_SIZE)
                if not chunk:
                    break
                digest.update(chunk)
                size += len(chunk)
        final = os.fstat(file_fd)
        final_path = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
    except OSError as error:
        raise _path_error("read source", relative, error) from error
    finally:
        os.close(file_fd)

    if not _same_file(opened, final) or not _same_file(initial, final_path) or size != initial.st_size:
        raise SourceManifestError(f"source changed while being read: {relative}")
    return size, digest.digest()


def _add_entry(
    tree: Any,
    relative: str,
    kind: bytes,
    mode: int,
    size: int,
    digest: bytes,
) -> None:
    encoded = relative.encode("utf-8", "surrogateescape")
    tree.update(len(encoded).to_bytes(8, "big"))
    tree.update(encoded)
    tree.update(kind)
    tree.update((mode & 0o7777).to_bytes(4, "big"))
    tree.update(size.to_bytes(8, "big"))
    tree.update(digest)


def manifest(root_argument: str, revision: str | None) -> dict[str, Any]:
    root = os.path.realpath(root_argument)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        root_fd = os.open(root, flags)
    except OSError as error:
        raise _path_error("open source root", root, error) from error
    tree = hashlib.sha256()
    files = 0
    bytes_seen = 0

    def visit(directory_fd: int, relative_directory: str) -> None:
        nonlocal files, bytes_seen
        try:
            with os.scandir(directory_fd) as iterator:
                entries = sorted(iterator, key=lambda entry: os.fsencode(entry.name))
        except OSError as error:
            path = relative_directory or root
            raise _path_error("list source directory", path, error) from error

        for entry in entries:
            relative = entry.name if not relative_directory else f"{relative_directory}/{entry.name}"
            try:
                info = os.stat(entry.name, dir_fd=directory_fd, follow_symlinks=False)
            except OSError as error:
                raise _path_error("stat source entry", relative, error) from error

            if stat.S_ISLNK(info.st_mode):
                try:
                    target = os.readlink(entry.name, dir_fd=directory_fd)
                    after = os.stat(entry.name, dir_fd=directory_fd, follow_symlinks=False)
                except OSError as error:
                    raise _path_error("read source symlink", relative, error) from error
                if not _same_file(info, after):
                    raise SourceManifestError(f"source symlink changed while being read: {relative}")
                data = target.encode("utf-8", "surrogateescape")
                _add_entry(tree, relative, b"symlink", info.st_mode, len(data), hashlib.sha256(data).digest())
                files += 1
                bytes_seen += len(data)
            elif stat.S_ISREG(info.st_mode):
                size, digest = _read_regular(directory_fd, entry.name, relative, info)
                _add_entry(tree, relative, b"file", info.st_mode, size, digest)
                files += 1
                bytes_seen += size
            elif stat.S_ISDIR(info.st_mode):
                if entry.name not in EXCLUDED_DIRECTORIES:
                    try:
                        child_fd = os.open(entry.name, flags, dir_fd=directory_fd)
                    except OSError as error:
                        raise _path_error("open source directory", relative, error) from error
                    try:
                        child_info = os.fstat(child_fd)
                        if not _same_file(info, child_info):
                            raise SourceManifestError(f"source directory changed while being opened: {relative}")
                        visit(child_fd, relative)
                        final_child = os.stat(entry.name, dir_fd=directory_fd, follow_symlinks=False)
                        if not _same_file(info, final_child):
                            raise SourceManifestError(f"source directory changed while being read: {relative}")
                    finally:
                        os.close(child_fd)
            else:
                raise SourceManifestError(f"unexpected source entry type: {relative}")

    try:
        root_info = os.fstat(root_fd)
        visit(root_fd, "")
        if not _same_file(root_info, os.stat(root, follow_symlinks=False)):
            raise SourceManifestError("source root changed during scan")
    except OSError as error:
        raise _path_error("scan source root", root, error) from error
    finally:
        os.close(root_fd)
    return {
        "root": root,
        "revision": revision,
        "tree_sha256": tree.hexdigest(),
        "files": files,
        "bytes": bytes_seen,
    }


def load_manifest(path: str) -> dict[str, Any]:
    try:
        with open(path, "r", encoding="utf-8") as source:
            value = json.load(source)
    except (OSError, json.JSONDecodeError) as error:
        raise SourceManifestError(f"read manifest {path}: {error}") from error
    if not isinstance(value, dict) or not isinstance(value.get("root"), str) or not value["root"]:
        raise SourceManifestError(f"missing source root: {path}")
    digest = value.get("tree_sha256")
    if (not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest)
            or any(type(value.get(key)) is not int or value[key] < 0 for key in ("files", "bytes"))
            or "revision" not in value or not isinstance(value["revision"], (str, type(None)))):
        raise SourceManifestError(f"invalid source manifest: {path}")
    return value


def compare(before_path: str, after_path: str) -> int:
    before = load_manifest(before_path)
    after = load_manifest(after_path)
    unchanged = before == after
    result = {
        "result": "source_tree_unchanged" if unchanged else "source_tree_changed",
        "status": "unchanged" if unchanged else "changed",
        "root": after.get("root"),
        "revision": after.get("revision"),
        "before_digest": before.get("tree_sha256"),
        "after_digest": after.get("tree_sha256"),
    }
    print(json.dumps(result, sort_keys=True))
    return 0 if unchanged else 1


def main(argv: list[str]) -> int:
    try:
        if len(argv) == 4 and argv[1] == "--compare":
            return compare(argv[2], argv[3])
        if len(argv) not in {2, 3}:
            print(f"usage: {argv[0]} ROOT [REVISION] | {argv[0]} --compare BEFORE AFTER", file=sys.stderr)
            return 2
        revision = argv[2] if len(argv) == 3 else None
        value = manifest(argv[1], revision)
        print(json.dumps(value, sort_keys=True))
        return 0
    except SourceManifestError as error:
        print(f"source manifest error: {error}", file=sys.stderr)
        return 1
    except (OverflowError, ValueError) as error:
        print(f"source manifest error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
