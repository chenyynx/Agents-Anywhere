from __future__ import annotations

import mimetypes
import hashlib
import os
import sys
import time
from typing import Any

from connector.local.common import (
    MAX_DIR_ENTRIES,
    MAX_READ_TEXT_BYTES,
    StaleFileError,
    encoding,
    nearest_existing_dir,
    required_string,
    required_text,
    resolve_path,
    workspace_root,
)


MAX_WALK_FILES = 20_000
SKIPPED_WALK_DIRS = {"node_modules"}


class FileOps:
    def _windows_drive_entries(self) -> list[dict[str, Any]]:
        if sys.platform != "win32":
            return []

        entries: list[dict[str, Any]] = []
        from pathlib import Path

        for code in range(ord("A"), ord("Z") + 1):
            letter = chr(code)
            path = Path(f"{letter}:\\")
            try:
                exists = path.exists()
            except OSError:
                exists = False
            if not exists:
                continue
            entries.append({"name": f"{letter}:", "path": str(path), "type": "directory", "size": None})
        return entries

    async def prepare_download(self, params: dict[str, Any]) -> dict[str, Any]:
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        if not path.is_file():
            raise FileNotFoundError(f"file not found: {path}")
        data = path.read_bytes()
        return {
            "path": str(path),
            "name": path.name,
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
            "mediaType": mimetypes.guess_type(path.name)[0] or "application/octet-stream",
        }

    def prepared_download_path(self, params: dict[str, Any]) -> str:
        root = workspace_root(params)
        return str(resolve_path(root, required_string(params, "path")))

    async def write_file(self, params: dict[str, Any]) -> dict[str, Any]:
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        content_encoding = encoding(params)
        content = required_text(params, "content")
        if_match = params.get("ifMatch")
        if not path.parent.is_dir():
            raise FileNotFoundError(f"parent directory not found: {path.parent}")
        if if_match is not None:
            if not isinstance(if_match, str):
                raise ValueError("ifMatch must be a sha256 hex string or empty")
            if if_match == "":
                # Create-only write: the caller expects the file not to exist.
                if path.is_file():
                    raise StaleFileError("file already exists (create-only write)")
            else:
                if not path.is_file():
                    raise StaleFileError(
                        f"file disappeared (expected sha256={if_match})"
                    )
                current_hash = hashlib.sha256(path.read_bytes()).hexdigest()
                if current_hash != if_match:
                    raise StaleFileError(
                        f"file changed on disk (expected sha256={if_match}, found sha256={current_hash})"
                    )
        data = content.encode(content_encoding)
        path.write_bytes(data)
        return {
            "path": str(path),
            "encoding": "utf8",
            "bytesWritten": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        }

    async def read_text(self, params: dict[str, Any]) -> dict[str, Any]:
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        if not path.is_file():
            raise FileNotFoundError(f"file not found: {path}")
        raw_max = params.get("maxBytes", 1_048_576)
        if not isinstance(raw_max, int):
            raise ValueError("maxBytes must be an integer")
        max_bytes = min(max(raw_max, 1), MAX_READ_TEXT_BYTES)
        full = path.read_bytes()
        clipped = full[:max_bytes]
        truncated = len(full) > max_bytes
        binary = b"\x00" in clipped
        content = "" if binary else clipped.decode("utf-8", errors="replace")
        return {
            "path": str(path),
            "name": path.name,
            "size": len(full),
            "sha256": hashlib.sha256(full).hexdigest(),
            "encoding": "utf8",
            "content": content,
            "truncated": truncated,
            "binary": binary,
        }

    async def read_dir(self, params: dict[str, Any]) -> dict[str, Any]:
        root = workspace_root(params)
        raw_path = params.get("path")
        if sys.platform == "win32" and raw_path == "":
            return {
                "path": "",
                "entries": self._windows_drive_entries(),
                "truncated": False,
                "targetPath": "",
                "targetType": "directory",
            }

        target = root if raw_path is None else resolve_path(root, required_string(params, "path"))
        if target.is_dir():
            target_type = "directory"
        elif target.is_file():
            target_type = "file"
        elif target.exists():
            target_type = "other"
        else:
            target_type = "missing"
        path = nearest_existing_dir(target, fallback=root)

        children = sorted(path.iterdir(), key=lambda item: item.name)
        visible_children = children[:MAX_DIR_ENTRIES]
        if (
            target_type == "file"
            and target.parent == path
            and target not in visible_children
            and visible_children
        ):
            visible_children[-1] = target

        entries: list[dict[str, Any]] = []
        for child in visible_children:
            try:
                stat = child.stat()
            except OSError:
                stat = None
            entries.append(
                {
                    "name": child.name,
                    "path": str(child),
                    "type": "directory" if child.is_dir() else "file" if child.is_file() else "other",
                    "size": stat.st_size if stat is not None and child.is_file() else None,
                }
            )

        return {
            "path": str(path),
            "entries": entries,
            "truncated": len(children) > MAX_DIR_ENTRIES,
            "targetPath": str(target),
            "targetType": target_type,
        }

    async def walk(self, params: dict[str, Any]) -> dict[str, Any]:
        """Recursive file listing under one root.

        Built for the Wiki scan: one call instead of a readDir round trip per
        directory. Hidden directories and node_modules are skipped by default,
        symlinks are never followed, and the result is capped so a runaway
        folder cannot stall the connector event loop.
        """
        root = workspace_root(params)
        raw_path = params.get("path", ".")
        if not isinstance(raw_path, str):
            raise ValueError("path must be a string")
        target = root if raw_path in ("", ".") else resolve_path(root, raw_path)
        if not target.is_dir():
            raise FileNotFoundError(f"directory not found: {target}")

        raw_extensions = params.get("extensions")
        extensions: set[str] | None = None
        if raw_extensions is not None:
            if not isinstance(raw_extensions, list) or any(
                not isinstance(item, str) for item in raw_extensions
            ):
                raise ValueError("extensions must be a list of strings")
            extensions = {item.lower().lstrip(".") for item in raw_extensions}

        raw_max = params.get("maxFiles", MAX_WALK_FILES)
        if not isinstance(raw_max, int):
            raise ValueError("maxFiles must be an integer")
        max_files = min(max(raw_max, 1), MAX_WALK_FILES)

        skip_hidden = params.get("skipHidden", True)
        if not isinstance(skip_hidden, bool):
            raise ValueError("skipHidden must be a boolean")

        files: list[dict[str, Any]] = []
        truncated = False
        for dirpath, dirnames, filenames in os.walk(target, followlinks=False):
            dirnames[:] = sorted(
                name
                for name in dirnames
                if name not in SKIPPED_WALK_DIRS
                and not (skip_hidden and name.startswith("."))
                and not os.path.islink(os.path.join(dirpath, name))
            )
            for name in sorted(filenames):
                if skip_hidden and name.startswith("."):
                    continue
                if extensions is not None and name.rsplit(".", 1)[-1].lower() not in extensions:
                    continue
                full = os.path.join(dirpath, name)
                if os.path.islink(full):
                    continue
                try:
                    stat = os.stat(full)
                except OSError:
                    continue
                if not os.path.isfile(full):
                    continue
                files.append(
                    {
                        "path": full,
                        "relativePath": os.path.relpath(full, target),
                        "name": name,
                        "size": stat.st_size,
                        "modifiedMs": int(stat.st_mtime * 1000),
                    }
                )
                if len(files) >= max_files:
                    truncated = True
                    break
            if truncated:
                break

        return {"path": str(target), "files": files, "truncated": truncated}

    async def mkdir(self, params: dict[str, Any]) -> dict[str, Any]:
        """Create one directory (parents included); existing directories are fine."""
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        path.mkdir(parents=True, exist_ok=True)
        return {"path": str(path), "created": True}

    async def move(self, params: dict[str, Any]) -> dict[str, Any]:
        """Rename/move one file without overwriting an existing destination."""
        root = workspace_root(params)
        source = resolve_path(root, required_string(params, "path"))
        destination = resolve_path(root, required_string(params, "destination"))
        if not source.is_file():
            raise FileNotFoundError(f"file not found: {source}")
        if destination.exists():
            raise FileExistsError(f"destination already exists: {destination}")
        if not destination.parent.is_dir():
            raise FileNotFoundError(f"parent directory not found: {destination.parent}")
        source.rename(destination)
        return {"path": str(destination), "previousPath": str(source)}

    async def trash(self, params: dict[str, Any]) -> dict[str, Any]:
        """Move one file into `<root>/.trash/` instead of deleting it."""
        root = workspace_root(params)
        source = resolve_path(root, required_string(params, "path"))
        if not source.is_file():
            raise FileNotFoundError(f"file not found: {source}")
        trash_dir = root / ".trash"
        if trash_dir == source.parent or trash_dir in source.parents:
            raise ValueError("file is already in .trash")
        trash_dir.mkdir(parents=True, exist_ok=True)
        stamp = time.strftime("%Y%m%d-%H%M%S")
        destination = trash_dir / f"{stamp}-{source.name}"
        counter = 2
        while destination.exists():
            destination = trash_dir / f"{stamp}-{counter}-{source.name}"
            counter += 1
        source.rename(destination)
        return {"path": str(destination), "previousPath": str(source)}
