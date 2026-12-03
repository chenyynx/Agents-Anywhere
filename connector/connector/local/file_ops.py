from __future__ import annotations

import asyncio
import base64
import binascii
import json
import mimetypes
import hashlib
import os
import shutil
import sys
import time
import unicodedata
from bisect import bisect_left
from collections.abc import Iterator
from pathlib import Path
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
MAX_WIKI_LINK_BYTES = 8 * 1024 * 1024
MAX_UPLOAD_CHUNK_BYTES = 512 * 1024
MAX_UPLOAD_BYTES = 100 * 1024 * 1024
# Must stay in sync with iOS WikiTrashParser.manifestName and
# WikiUploadLimits.sidecarPrefix (docs/api/wiki.md has the same note).
TRASH_MANIFEST_NAME = ".aa-trash.json"
UPLOAD_SIDECAR_PREFIX = ".aa-upload-"

# The same set as Swift's `CharacterSet.whitespaces`; Python's default strip()
# also eats vertical tab / form feed, which flips fence detection.
_WIKI_WHITESPACE = (
    "\t \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007"
    "\u2008\u2009\u200a\u202f\u205f\u3000"
)
SKIPPED_WALK_DIRS = {"node_modules"}


def _timestamp() -> str:
    """Trash batch stamp in the connector host's local time.

    Kept as a module function so tests can pin it; the batch suffix loop makes
    two deletions inside the same second land in separate batch folders.
    """
    return time.strftime("%Y%m%d-%H%M%S")


def _record_trash_root(batch_dir: Path, relative: Path) -> None:
    """Append one deleted root (file or directory) to the batch manifest.

    The walk alone cannot tell a trashed directory from a file deleted deep
    inside a folder; the manifest records the path that was actually moved so
    the trash UI can show the original item as one row. A failed write only
    means clients fall back to the leaf listing for this batch, so it must not
    fail a delete that already happened.
    """
    manifest = batch_dir / TRASH_MANIFEST_NAME
    roots: list[str] = []
    if manifest.is_file():
        try:
            payload = json.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            payload = None
        if isinstance(payload, dict):
            raw_roots = payload.get("roots")
            if isinstance(raw_roots, list):
                roots = [item for item in raw_roots if isinstance(item, str)]
    value = relative.as_posix()
    if value not in roots:
        roots.append(value)
    try:
        manifest.parent.mkdir(parents=True, exist_ok=True)
        manifest.write_text(
            json.dumps({"version": 1, "roots": roots}, ensure_ascii=False),
            encoding="utf-8",
        )
    except OSError:
        pass


def _attaches_to_previous(char: str) -> bool:
    """True when `char` fuses with the preceding character into one grapheme."""
    codepoint = ord(char)
    if unicodedata.category(char) in ("Mn", "Mc", "Me"):
        return True
    if 0xFE00 <= codepoint <= 0xFE0F or 0xE0100 <= codepoint <= 0xE01EF:
        return True
    return (
        codepoint == 0x200D
        or 0x1F3FB <= codepoint <= 0x1F3FF
        or 0xE0020 <= codepoint <= 0xE007F
    )


def _is_standalone(text: str, index: int) -> bool:
    """Whether `text[index]` is its own grapheme, like Swift's Character."""
    return index + 1 >= len(text) or not _attaches_to_previous(text[index + 1])


def _normalize_wiki_target(target: str) -> str:
    """Normalize one `[[wikilink]]` target for dedupe.

    Mirrors `WikiLinkParser.normalizeTarget` on iOS: trim, backslash to slash,
    strip leading `./` segments, drop a trailing `.md`, lowercase.
    """
    value = target.strip(_WIKI_WHITESPACE)
    value = value.replace("\\", "/")
    while value.startswith("./"):
        value = value[2:]
    if value.lower().endswith(".md"):
        value = value[:-3]
    return value.lower()


def _parse_wiki_link(inner: str) -> str | None:
    """Target part of `[[inner]]`, or None when it is empty.

    `target|alias` and `target#heading` keep only the trimmed target, matching
    `WikiLinkParser.parse` on iOS.
    """
    head = inner.split("|", 1)[0]
    target = head.split("#", 1)[0].strip(_WIKI_WHITESPACE)
    if not target:
        return None
    return target


def _iter_wiki_targets(text: str) -> Iterator[str]:
    """Yield raw `[[target]]` spellings in document order.

    Line-for-line port of `WikiLinkParser.forEachLink` on iOS: fenced code
    blocks are tracked per line (``` or ~~~ markers), inline code spans are
    skipped by matching backtick-run length, and anything that is not a
    closed `[[...]]` is plain text.
    """
    fence: str | None = None
    for line in text.split("\n"):
        trimmed = line.strip(_WIKI_WHITESPACE)
        if fence is not None:
            if trimmed.startswith(fence):
                fence = None
            continue
        if trimmed.startswith(("```", "~~~")):
            fence = trimmed[:3]
            continue
        closings = [
            i for i in range(len(line) - 1)
            if line[i] == "]" and line[i + 1] == "]" and _is_standalone(line, i + 1)
        ]
        index = 0
        while index < len(line):
            if line[index] == "`" and _is_standalone(line, index):
                run = 1
                while (
                    index + run < len(line)
                    and line[index + run] == "`"
                    and _is_standalone(line, index + run)
                ):
                    run += 1
                cursor = index + run
                while cursor < len(line):
                    if line[cursor] == "`" and _is_standalone(line, cursor):
                        closing_run = 1
                        while (
                            cursor + closing_run < len(line)
                            and line[cursor + closing_run] == "`"
                            and _is_standalone(line, cursor + closing_run)
                        ):
                            closing_run += 1
                        if closing_run == run:
                            cursor += closing_run
                            break
                        cursor += closing_run
                    else:
                        cursor += 1
                index = max(cursor, index + run)
                continue
            if (
                line[index] == "["
                and index + 1 < len(line)
                and line[index + 1] == "["
                and _is_standalone(line, index + 1)
            ):
                slot = bisect_left(closings, index + 2)
                close = closings[slot] if slot < len(closings) else None
                if close is not None:
                    target = _parse_wiki_link(line[index + 2 : close])
                    if target is not None:
                        yield target
                    index = close + 2
                    continue
            index += 1


def _wiki_link_targets(text: str) -> list[str]:
    """Deduped raw targets of every wikilink in one note.

    Same contract as `WikiLinkParser.targets(in:)`: dedupe by normalized form
    and keep the first raw spelling.
    """
    targets: list[str] = []
    seen: set[str] = set()
    for target in _iter_wiki_targets(text):
        normalized = _normalize_wiki_target(target)
        if not normalized or normalized in seen:
            continue
        seen.add(normalized)
        targets.append(target)
    return targets


def _read_wiki_links_batch(paths: list[str]) -> list[list[str] | None]:
    """Read/parse many notes in one worker thread (kept off the event loop)."""
    return [_file_wiki_links(path) for path in paths]


def _file_wiki_links(path: str) -> list[str] | None:
    """Links for one `.md` file, or None when it cannot be read.

    Decoding never raises (invalid UTF-8 is replaced), so a broken note can
    only fail the walk through I/O errors; those skip its links but keep the
    file listed.
    """
    try:
        if os.path.getsize(path) > MAX_WIKI_LINK_BYTES:
            return None   # a giant note must not stall or exhaust the walk
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return None
    return _wiki_link_targets(text)


class FileOps:
    def _windows_drive_entries(self) -> list[dict[str, Any]]:
        if sys.platform != "win32":
            return []

        entries: list[dict[str, Any]] = []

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

        Two opt-in extras, both off by default so callers keep the old shape:

        - `includeLinks`: every returned `.md` file (extension matched
          case-insensitively) also carries `links`, the raw `[[target]]`
          spellings found in the note, deduped by normalized target like the
          iOS `WikiLinkParser`. Non-`.md` files and files that cannot be read
          omit the key entirely; a failed read never drops the file.
        - `includeDirs`: the result carries top-level `dirs`, one
          `{"path", "relativePath"}` entry for every visited directory except
          the walk root (empty directories included), in walk order.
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

        include_links = params.get("includeLinks", False)
        if not isinstance(include_links, bool):
            raise ValueError("includeLinks must be a boolean")
        include_dirs = params.get("includeDirs", False)
        if not isinstance(include_dirs, bool):
            raise ValueError("includeDirs must be a boolean")

        walk_root = str(target)
        files: list[dict[str, Any]] = []
        link_entries: list[dict[str, Any]] = []
        dirs: list[dict[str, Any]] = []
        truncated = False
        for dirpath, dirnames, filenames in os.walk(target, followlinks=False):
            dirnames[:] = sorted(
                name
                for name in dirnames
                if name not in SKIPPED_WALK_DIRS
                and not (skip_hidden and name.startswith("."))
                and not os.path.islink(os.path.join(dirpath, name))
            )
            if include_dirs and dirpath != walk_root:
                dirs.append(
                    {
                        "path": dirpath,
                        "relativePath": os.path.relpath(dirpath, target),
                    }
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
                entry: dict[str, Any] = {
                    "path": full,
                    "relativePath": os.path.relpath(full, target),
                    "name": name,
                    "size": stat.st_size,
                    "modifiedMs": int(stat.st_mtime * 1000),
                }
                if include_links and os.path.splitext(name)[1].lower() == ".md":
                    link_entries.append(entry)
                files.append(entry)
                if len(files) >= max_files:
                    truncated = True
                    break
            if truncated:
                break

        # Reading note bodies is the expensive part of a link-aware walk; run it
        # off the event loop so sessions and RPCs keep flowing while it runs.
        if include_links and link_entries:
            links_by_file = await asyncio.to_thread(
                _read_wiki_links_batch, [entry["path"] for entry in link_entries]
            )
            for entry, links in zip(link_entries, links_by_file, strict=True):
                if links is not None:
                    entry["links"] = links

        result: dict[str, Any] = {
            "path": walk_root,
            "files": files,
            "truncated": truncated,
        }
        if include_dirs:
            result["dirs"] = dirs
        return result

    async def mkdir(self, params: dict[str, Any]) -> dict[str, Any]:
        """Create one directory (parents included); existing directories are fine."""
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        path.mkdir(parents=True, exist_ok=True)
        return {"path": str(path), "created": True}

    async def move(self, params: dict[str, Any]) -> dict[str, Any]:
        """Rename/move a file or directory without overwriting the destination.

        Both sides must stay inside the workspace root; moving a path out of
        `.trash` is allowed so the trash UI can restore an entry, but the trash
        folder itself and new destinations inside it are refused. The parent of
        the destination must already exist.
        """
        root = workspace_root(params)
        source = resolve_path(root, required_string(params, "path"))
        destination = resolve_path(root, required_string(params, "destination"))
        trash_dir = (root / ".trash").resolve(strict=False)
        if source == root:
            raise ValueError("the workspace root cannot be moved")
        if source == trash_dir:
            raise ValueError("the .trash directory cannot be moved")
        if not source.is_relative_to(root):
            raise ValueError("source must be inside the workspace root")
        if destination == root or destination.is_relative_to(trash_dir):
            raise ValueError("destination cannot be the workspace root or inside .trash")
        if not destination.is_relative_to(root):
            raise ValueError("destination must be inside the workspace root")
        if not source.exists():
            raise FileNotFoundError(f"path not found: {source}")
        if destination.exists():
            raise FileExistsError(f"destination already exists: {destination}")
        if not destination.parent.is_dir():
            raise FileNotFoundError(f"parent directory not found: {destination.parent}")
        if source.is_dir() and destination.is_relative_to(source):
            raise ValueError("destination must not be inside the source directory")
        source.rename(destination)
        return {"path": str(destination), "previousPath": str(source)}

    async def trash(self, params: dict[str, Any]) -> dict[str, Any]:
        """Move a file or directory into `<root>/.trash/<batch>/`.

        The batch folder is named from the local time (`yyyyMMdd-HHmmss`, with
        `-2`, `-3`, … when that second already has a batch) and mirrors the
        original relative path, so a restore is a plain move back. Moving a
        path that is already inside `.trash` is refused.
        """
        root = workspace_root(params)
        source = resolve_path(root, required_string(params, "path"))
        if source == root:
            raise ValueError("the workspace root cannot be trashed")
        trash_dir = (root / ".trash").resolve(strict=False)
        if source == trash_dir or trash_dir in source.parents:
            raise ValueError("path is already in .trash")
        if not source.exists():
            raise FileNotFoundError(f"path not found: {source}")
        try:
            relative = source.relative_to(root)
        except ValueError as exc:
            raise ValueError("path must be inside the workspace root") from exc
        if relative == Path(TRASH_MANIFEST_NAME):
            raise ValueError("the trash manifest name is reserved")

        trash_dir.mkdir(parents=True, exist_ok=True)
        stamp = _timestamp()
        # Claim the batch atomically: two connector processes on the same
        # vault can hit the same second, and a plain exists-then-mkdir would
        # let them share a batch (and race the manifest).
        counter = 1
        while True:
            batch = stamp if counter == 1 else f"{stamp}-{counter}"
            batch_dir = trash_dir / batch
            try:
                batch_dir.mkdir(exist_ok=False)
            except FileExistsError:
                counter += 1
                continue
            break
        destination = batch_dir / relative
        try:
            destination.parent.mkdir(parents=True, exist_ok=True)
            source.rename(destination)
        except OSError:
            # Remove the empty scaffolding the failed move created (deepest
            # parent first, up to and including the claimed batch) so the
            # trash never shows a phantom empty folder row.
            current = destination.parent
            while True:
                try:
                    current.rmdir()
                except OSError:
                    break
                if current == batch_dir:
                    break
                current = current.parent
            raise
        _record_trash_root(batch_dir, relative)
        return {
            "path": str(destination),
            "previousPath": str(source),
            "relativePath": relative.as_posix(),
            "batch": batch,
        }

    async def delete(self, params: dict[str, Any]) -> dict[str, Any]:
        """Permanently delete a file or directory, but only inside `.trash`.

        The path is resolved first, so `../` and symlinks cannot escape the
        trash folder; a symlink inside the trash is therefore handled as its
        target. A directory with many files is removed on a worker thread so a
        purge never stalls the connector event loop.
        """
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        trash_dir = (root / ".trash").resolve(strict=False)
        if path == trash_dir or trash_dir not in path.parents:
            raise ValueError("only paths inside .trash can be deleted")
        if path.is_dir():
            await asyncio.to_thread(shutil.rmtree, path)
        elif path.exists():
            await asyncio.to_thread(path.unlink)
        else:
            raise FileNotFoundError(f"path not found: {path}")
        return {"path": str(path), "deleted": True}

    async def search(self, params: dict[str, Any]) -> dict[str, Any]:
        """Full-text search a vault; the index is local to this connector."""
        from connector.local.search_index import search_notes

        root = workspace_root(params)
        raw_path = params.get("path")
        target = (
            root
            if raw_path in (None, "", ".")
            else resolve_path(root, required_string(params, "path"))
        )
        if not target.is_dir():
            raise FileNotFoundError(f"directory not found: {target}")
        if not target.is_relative_to(root):
            raise ValueError("path must stay inside the workspace root")
        query = required_string(params, "query")
        raw_limit = params.get("limit", 20)
        if not isinstance(raw_limit, int) or isinstance(raw_limit, bool):
            raise ValueError("limit must be an integer")
        raw_offset = params.get("offset", 0)
        if not isinstance(raw_offset, int) or isinstance(raw_offset, bool):
            raise ValueError("offset must be an integer")
        raw_snippet = params.get("snippetChars", 200)
        if not isinstance(raw_snippet, int) or isinstance(raw_snippet, bool):
            raise ValueError("snippetChars must be an integer")
        mode = params.get("mode", "all")
        if mode not in ("all", "any", "phrase"):
            raise ValueError("mode must be all, any or phrase")
        folder = "" if target == root else target.relative_to(root).as_posix()
        return await asyncio.to_thread(
            search_notes,
            root=root,
            folder=folder,
            query=query,
            limit=min(max(raw_limit, 1), 50),
            offset=max(raw_offset, 0),
            snippet_chars=min(max(raw_snippet, 40), 300),
            mode=mode,
        )

    async def read_bytes(self, params: dict[str, Any]) -> dict[str, Any]:
        """Read one file as base64 for a client-side preview (10 MB cap)."""
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        if not path.is_file():
            raise FileNotFoundError(f"file not found: {path}")
        raw_max = params.get("maxBytes", 10 * 1024 * 1024)
        if not isinstance(raw_max, int) or isinstance(raw_max, bool):
            raise ValueError("maxBytes must be an integer")
        max_bytes = min(max(raw_max, 1), 10 * 1024 * 1024)
        size = path.stat().st_size
        if size > max_bytes:
            raise ValueError(f"file exceeds maxBytes ({size} > {max_bytes})")
        data = path.read_bytes()
        return {
            "path": str(path),
            "name": path.name,
            "size": size,
            "mediaType": mimetypes.guess_type(path.name)[0] or "application/octet-stream",
            "sha256": hashlib.sha256(data).hexdigest(),
            "dataBase64": base64.b64encode(data).decode("ascii"),
        }

    async def upload(self, params: dict[str, Any]) -> dict[str, Any]:
        """Append one base64 chunk to a binary upload.

        The caller streams the file in order: block 0 uses `offset: 0`, every
        later block must match the current on-disk size. `overwrite` only
        applies to block 0, where it allows replacing an existing file instead
        of failing with `FileExistsError`. The connector accepts chunks up to
        512 KiB and refuses to grow a file past 100 MB, removing the partial
        file so a failed upload never lingers.
        """
        root = workspace_root(params)
        path = resolve_path(root, required_string(params, "path"))
        offset = params.get("offset")
        if not isinstance(offset, int) or isinstance(offset, bool) or offset < 0:
            raise ValueError("offset must be a non-negative integer")
        raw_data = params.get("dataBase64")
        if not isinstance(raw_data, str):
            raise ValueError("dataBase64 is required")
        eof = params.get("eof", False)
        if not isinstance(eof, bool):
            raise ValueError("eof must be a boolean")
        overwrite = params.get("overwrite", False)
        if not isinstance(overwrite, bool):
            raise ValueError("overwrite must be a boolean")
        try:
            chunk = base64.b64decode(raw_data, validate=True)
        except (binascii.Error, ValueError) as exc:
            raise ValueError("dataBase64 must be valid base64") from exc
        if len(chunk) > MAX_UPLOAD_CHUNK_BYTES:
            raise ValueError("chunk exceeds 512 KiB")
        if path.is_dir():
            raise ValueError(f"path is a directory: {path}")
        if not path.parent.is_dir():
            raise FileNotFoundError(f"parent directory not found: {path.parent}")

        # Appending is only for an upload's own hidden sidecar; a client must
        # not extend an arbitrary note or attachment by guessing its size.
        if offset > 0 and not path.name.startswith(UPLOAD_SIDECAR_PREFIX):
            raise ValueError("offset > 0 is only allowed for upload sidecars")

        exists = path.is_file()
        if offset == 0:
            if exists and not overwrite:
                raise FileExistsError(f"file already exists: {path}")
            mode = "wb"
        else:
            if not exists:
                raise ValueError(f"offset {offset} does not match an existing upload")
            current_size = path.stat().st_size
            if current_size != offset:
                raise ValueError(
                    f"offset mismatch (expected {current_size}, got {offset})"
                )
            mode = "ab"

        if offset + len(chunk) > MAX_UPLOAD_BYTES:
            if offset > 0:
                path.unlink(missing_ok=True)
            raise ValueError("upload exceeds 100 MB")

        with open(path, mode) as handle:
            handle.write(chunk)
        return {"path": str(path), "size": path.stat().st_size, "done": eof}
