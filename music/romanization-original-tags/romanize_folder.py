#!/usr/bin/env python3
"""Romanize Japanese in file/folder names and MP3/Opus text tags."""

from __future__ import annotations

import argparse
import csv
import os
import re
import shutil
import sys
import unicodedata
from collections import defaultdict
from datetime import datetime
from pathlib import Path

from mutagen.id3 import Encoding
from mutagen.mp3 import MP3
from mutagen.oggopus import OggOpus
from pykakasi import kakasi


JAPANESE_RE = re.compile(
    "["
    "\u3040-\u30ff"
    "\u3400-\u4dbf"
    "\u4e00-\u9fff"
    "\uf900-\ufaff"
    "\u3000-\u303f"
    "\uff00-\uffef"
    "\U00020000-\U0002FA1F"
    "]"
)
INVALID_WINDOWS_CHARS = set('<>:"/\\|?*')
BACKUP_PREFIX = ".romanize-backup-"
CONVERTER = kakasi()


def has_japanese(text: str) -> bool:
    return bool(JAPANESE_RE.search(text))


def ascii_hepburn(text: str) -> str:
    """Convert Japanese runs and leave all non-Japanese text untouched."""
    pieces: list[str] = []
    for item in CONVERTER.convert(text):
        original = item["orig"]
        if has_japanese(original):
            converted = unicodedata.normalize("NFKD", item["hepburn"])
            pieces.append("".join(char for char in converted if not unicodedata.combining(char)))
        else:
            pieces.append(original)
    result = "".join(pieces)
    if has_japanese(result):
        raise ValueError(f"Japanese characters remain after conversion: {text!r}")
    return result


def capitalize_initial(text: str) -> str:
    for index, character in enumerate(text):
        if character.isalpha():
            return text[:index] + character.upper() + text[index + 1 :]
    return text


def romanize_tag_value(value: str, is_title: bool) -> str:
    updated = ascii_hepburn(value) if has_japanese(value) else value
    return capitalize_initial(updated) if is_title else updated


def romanize_name(name: str) -> str:
    return ascii_hepburn(name)


def walk_entries(root: Path) -> tuple[list[Path], list[Path]]:
    directories: list[Path] = []
    files: list[Path] = []

    def raise_walk_error(error: OSError) -> None:
        raise error

    for current, dirnames, filenames in os.walk(
        root, topdown=True, onerror=raise_walk_error, followlinks=False
    ):
        current_path = Path(current)
        dirnames[:] = sorted(
            name
            for name in dirnames
            if name.casefold() not in {".venv", "venv"}
            and not name.startswith(".romanize-")
            and not (current_path / name).is_symlink()
        )
        directories.extend(current_path / name for name in dirnames)
        files.extend(
            current_path / name
            for name in filenames
            if not (current_path / name).is_symlink()
        )
    return directories, files


def read_mp3_changes(path: Path) -> list[tuple[str, str, str]]:
    try:
        audio = MP3(path)
    except Exception as error:
        raise RuntimeError(f"Could not read MP3 tags: {error}") from error

    changes: list[tuple[str, str, str]] = []
    if audio.tags is None:
        return changes

    for frame in audio.tags.values():
        is_title = frame.FrameID == "TIT2"
        if hasattr(frame, "text"):
            value = frame.text
            if isinstance(value, str):
                updated = romanize_tag_value(value, is_title)
                if updated != value:
                    changes.append((frame.HashKey, value, updated))
            elif isinstance(value, list):
                updated_values = [
                    romanize_tag_value(entry, is_title) if isinstance(entry, str) else entry
                    for entry in value
                ]
                for before, after in zip(value, updated_values):
                    if before != after:
                        changes.append((frame.HashKey, str(before), str(after)))
        if hasattr(frame, "desc") and isinstance(frame.desc, str) and has_japanese(frame.desc):
            updated_desc = ascii_hepburn(frame.desc)
            if updated_desc != frame.desc:
                changes.append((frame.HashKey, frame.desc, updated_desc))
    return changes


def apply_mp3_changes(path: Path) -> list[tuple[str, str, str]]:
    audio = MP3(path)
    if audio.tags is None:
        return []
    changes: list[tuple[str, str, str]] = []
    for frame in audio.tags.values():
        changed = False
        is_title = frame.FrameID == "TIT2"
        if hasattr(frame, "text"):
            value = frame.text
            if isinstance(value, str):
                updated = romanize_tag_value(value, is_title)
                if updated != value:
                    frame.text = updated
                    changes.append((frame.HashKey, value, updated))
                    changed = True
            elif isinstance(value, list):
                updated_values = [
                    romanize_tag_value(entry, is_title) if isinstance(entry, str) else entry
                    for entry in value
                ]
                if updated_values != value:
                    for before, after in zip(value, updated_values):
                        if before != after:
                            changes.append((frame.HashKey, str(before), str(after)))
                    frame.text = updated_values
                    changed = True
        if hasattr(frame, "desc") and isinstance(frame.desc, str) and has_japanese(frame.desc):
            updated_desc = ascii_hepburn(frame.desc)
            if updated_desc != frame.desc:
                changes.append((frame.HashKey, frame.desc, updated_desc))
                frame.desc = updated_desc
                changed = True
        if changed and hasattr(frame, "encoding"):
            frame.encoding = Encoding.UTF16
    if changes:
        audio.save(v2_version=3, v1=0)
    return changes


def read_opus_changes(path: Path) -> list[tuple[str, str, str]]:
    try:
        audio = OggOpus(path)
    except Exception as error:
        raise RuntimeError(f"Could not read Opus tags: {error}") from error

    changes: list[tuple[str, str, str]] = []
    if audio.tags is None:
        return changes
    for field, values in audio.tags.items():
        is_title = field.casefold() == "title"
        for value in values:
            updated = romanize_tag_value(value, is_title)
            if updated != value:
                changes.append((field, value, updated))
    return changes


def apply_opus_changes(path: Path) -> list[tuple[str, str, str]]:
    audio = OggOpus(path)
    if audio.tags is None:
        return []

    changes: list[tuple[str, str, str]] = []
    for field, values in list(audio.tags.items()):
        is_title = field.casefold() == "title"
        updated_values = [romanize_tag_value(value, is_title) for value in values]
        if updated_values != values:
            changes.extend(
                (field, before, after)
                for before, after in zip(values, updated_values)
                if before != after
            )
            audio.tags[field] = updated_values
    if changes:
        audio.save()
    return changes


def validate_component(name: str, path: Path) -> None:
    if any(char in INVALID_WINDOWS_CHARS for char in name):
        raise ValueError(f"Invalid Windows filename character in {path}: {name!r}")
    if name.endswith((" ", ".")):
        raise ValueError(f"Windows names cannot end in a space or dot: {path}")
    base = name.split(".", 1)[0].upper()
    if base in {"CON", "PRN", "AUX", "NUL"} or re.fullmatch(r"(COM|LPT)[1-9]", base):
        raise ValueError(f"Reserved Windows filename: {path}")


def plan_paths(root: Path, directories: list[Path], files: list[Path]) -> list[tuple[Path, Path]]:
    directory_map: dict[Path, Path] = {}
    for path in directories:
        renamed = romanize_name(path.name)
        validate_component(renamed, path)
        if renamed != path.name:
            directory_map[path] = path.with_name(renamed)

    file_map: dict[Path, str] = {}
    for path in files:
        renamed = romanize_name(path.name)
        validate_component(renamed, path)
        if renamed == path.name:
            continue

        file_map[path] = renamed

    def project_path(path: Path) -> Path:
        relative = path.relative_to(root)
        projected = root
        original_prefix = root
        for index, part in enumerate(relative.parts):
            original_prefix /= part
            if index == len(relative.parts) - 1 and path in file_map:
                projected /= file_map[path]
            else:
                projected /= directory_map.get(original_prefix, original_prefix).name
        return projected

    operations = [
        (path, project_path(path))
        for path in [*directories, *files]
        if project_path(path) != path
    ]
    planned = dict(operations)
    projected: dict[str, Path] = {}
    for path in [root, *directories, *files]:
        destination = root if path == root else planned.get(path, project_path(path))
        key = os.path.normcase(str(destination)).casefold()
        previous = projected.get(key)
        if previous is not None and previous != path:
            raise ValueError(f"Rename collision: {previous} and {path} both map to {destination}")
        projected[key] = path
    return operations


def grouped_rename(
    operations: list[tuple[Path, Path]],
    completed: list[list[tuple[Path, Path, Path]]],
) -> None:
    groups: dict[Path, list[tuple[Path, Path]]] = defaultdict(list)
    for source, destination in operations:
        groups[source.parent].append((source, destination))
    for group in groups.values():
        staged: list[tuple[Path, Path, Path]] = []
        for index, (source, destination) in enumerate(group):
            temporary = source.parent / f".__rnm_{os.getpid()}_{index}"
            if temporary.exists():
                raise FileExistsError(f"Temporary rename target already exists: {temporary}")
            staged.append((source, temporary, source.with_name(destination.name)))
        try:
            for source, temporary, _ in staged:
                source.rename(temporary)
            for _, temporary, destination in staged:
                if destination.exists():
                    raise FileExistsError(f"Rename destination already exists: {destination}")
                temporary.rename(destination)
        except Exception:
            restore_group(staged)
            raise
        completed.append(staged)


def restore_group(group: list[tuple[Path, Path, Path]]) -> None:
    parked: list[tuple[Path, Path]] = []
    for index, (source, temporary, destination) in enumerate(group):
        current = next((item for item in (temporary, destination, source) if item.exists()), None)
        if current is not None:
            rollback = current.parent / f".__romanize_rollback_{index}_{os.getpid()}"
            current.rename(rollback)
            parked.append((rollback, source))
    for rollback, source in parked:
        rollback.rename(source)


def write_report(backup_dir: Path, rows: list[dict[str, str]]) -> None:
    report = backup_dir / "romanization-report.csv"
    with report.open("w", encoding="utf-8-sig", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=["kind", "old_path", "new_path", "field", "before", "after"])
        writer.writeheader()
        writer.writerows(rows)


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="backslashreplace")
    if hasattr(sys.stderr, "reconfigure"):
        sys.stderr.reconfigure(errors="backslashreplace")
    parser = argparse.ArgumentParser(
        description="Preview or apply automatic Hepburn ASCII romanization to names and MP3/Opus tags."
    )
    parser.add_argument(
        "folder",
        nargs="?",
        default=".",
        help="Folder to process recursively (default: current working directory).",
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help="Apply the changes. Without this flag, only a preview is shown.",
    )
    args = parser.parse_args()
    root = Path(args.folder).expanduser().resolve()
    if not root.is_dir():
        parser.error(f"Not a directory: {root}")

    directories, files = walk_entries(root)
    rows: list[dict[str, str]] = []
    errors = 0
    for path in [*directories, *files]:
        try:
            new_name = romanize_name(path.name)
            if new_name != path.name:
                rows.append(
                    {
                        "kind": "directory" if path.is_dir() else "filename",
                        "old_path": str(path.relative_to(root)),
                        "new_path": str(path.relative_to(root).with_name(new_name)),
                        "field": "",
                        "before": path.name,
                        "after": new_name,
                    }
                )
        except Exception as error:
            errors += 1
            print(f"ERROR name {path}: {error}", file=sys.stderr)

    audio_files = [
        path for path in files if path.suffix.casefold() in {".mp3", ".opus"}
    ]
    tag_changes: dict[Path, list[tuple[str, str, str]]] = {}
    for path in audio_files:
        try:
            is_opus = path.suffix.casefold() == ".opus"
            changes = read_opus_changes(path) if is_opus else read_mp3_changes(path)
            if changes:
                tag_changes[path] = changes
                for field, before, after in changes:
                    rows.append(
                        {
                            "kind": f"{'opus' if is_opus else 'mp3'}-tag",
                            "old_path": str(path.relative_to(root)),
                            "new_path": "",
                            "field": field,
                            "before": before,
                            "after": after,
                        }
                    )
        except Exception as error:
            errors += 1
            print(f"ERROR tags {path}: {error}", file=sys.stderr)

    try:
        path_operations = plan_paths(root, directories, files)
    except Exception as error:
        print(f"ERROR validating rename plan: {error}", file=sys.stderr)
        return 2

    operation_map = dict(path_operations)
    for row in rows:
        if row["kind"] not in {"mp3-tag", "opus-tag"}:
            source = root / row["old_path"]
            row["new_path"] = str(operation_map[source].relative_to(root))

    rename_count = sum(1 for source, destination in path_operations if source.name != destination.name)
    print(
        f"Found {len(directories)} folders, {len(files)} files, {len(audio_files)} MP3/Opus files; "
        f"{rename_count} name changes and {len(tag_changes)} audio tag changes."
    )
    for row in rows:
        if row["kind"] in {"mp3-tag", "opus-tag"}:
            print(f"TAG {row['old_path']} [{row['field']}]: {row['before']} -> {row['after']}")
        else:
            print(f"{row['kind'].upper()} {row['old_path']} -> {row['new_path']}")

    if not args.apply:
        print("Preview only. Re-run with --apply to make changes.")
        return 2 if errors else 0
    if errors:
        print(f"ERROR refusing to apply with {errors} item(s) that could not be inspected.", file=sys.stderr)
        return 2
    if not rows:
        print("Nothing to change.")
        return 0

    backup_dir = root / f"{BACKUP_PREFIX}{datetime.now():%Y%m%d-%H%M%S}"
    if backup_dir.exists():
        print(f"ERROR backup folder already exists: {backup_dir}", file=sys.stderr)
        return 2

    backup_files: dict[Path, Path] = {}
    completed_groups: list[list[tuple[Path, Path, Path]]] = []
    touched_tags: list[Path] = []
    try:
        backup_dir.mkdir()
        for path in tag_changes:
            backup_path = backup_dir / "audio" / path.relative_to(root)
            backup_path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, backup_path)
            backup_files[path] = backup_path

        for path in tag_changes:
            touched_tags.append(path)
            if path.suffix.casefold() == ".opus":
                apply_opus_changes(path)
            else:
                apply_mp3_changes(path)

        file_operations = [
            (source, destination)
            for source, destination in path_operations
            if source.is_file() and source.name != destination.name
        ]
        directory_operations = sorted(
            (
                (source, destination)
                for source, destination in path_operations
                if source.is_dir() and source.name != destination.name
            ),
            key=lambda pair: len(pair[0].parts),
            reverse=True,
        )
        grouped_rename(file_operations, completed_groups)
        grouped_rename(directory_operations, completed_groups)
        write_report(backup_dir, rows)
    except Exception as error:
        print(f"ERROR applying changes: {error}", file=sys.stderr)
        rollback_error: Exception | None = None
        for group in reversed(completed_groups):
            try:
                restore_group([(destination, temporary, source) for source, temporary, destination in group])
            except Exception as restore_exception:
                rollback_error = restore_exception
                break
        for path in reversed(touched_tags):
            try:
                shutil.copy2(backup_files[path], path)
            except Exception as restore_exception:
                rollback_error = restore_exception
                break
        if rollback_error is not None:
            print(f"ERROR rollback incomplete: {rollback_error}", file=sys.stderr)
            print(f"Keep the backup folder for manual recovery: {backup_dir}", file=sys.stderr)
        else:
            print(f"Changes rolled back. Backup retained at: {backup_dir}", file=sys.stderr)
        return 1

    print(f"Changes applied. Original copies and CSV report are in: {backup_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
