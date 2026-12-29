#!/usr/bin/env python3
"""Load, validate, and materialize TLA+ TLC configs from standalone .cfg files or configs.json manifests.

Each spec module folder (specs/<area>/<module>/) may hold either standalone `*.cfg` files
or a single `configs.json` manifest with shared `defaults` (and optional `presets`) plus
per-config deltas under `configs`.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import platform
import re
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Iterator

MANIFEST_NAME = "configs.json"

CFG_KEYWORDS = {
    "CONSTANT", "CONSTANTS", "INIT", "NEXT", "SPECIFICATION",
    "INVARIANT", "INVARIANTS", "PROPERTY", "PROPERTIES",
    "SYMMETRY", "CONSTRAINT", "CONSTRAINTS", "ACTION_CONSTRAINT",
    "ACTION_CONSTRAINTS", "VIEW", "CHECK_DEADLOCK", "POSTCONDITION", "ALIAS",
}

VALID_CONFIG_NAME = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9_-]*\Z")
VALID_MODULE_NAME = re.compile(r"\A[A-Za-z_][A-Za-z0-9_]*\Z")

TOP_LEVEL_KEYS = {"defaults", "presets", "configs"}
BASE_KEYS = {
    "spec", "specification", "check_deadlock", "symmetry", "constraints",
    "constants", "overrides", "invariants", "properties", "tier", "note",
}
ENTRY_KEYS = BASE_KEYS | {"expect", "preset", "invariants_add", "invariants_remove"}


class ConfigError(Exception):
    """Invalid TLA+ config or manifest."""


def module_file(folder: PurePosixPath, name: str, exists: Callable[[str], bool]) -> str:
    """Resolve modules the same way in a checkout and in a historical Git tree."""
    local = (folder / f"{name}.tla").as_posix()
    shared = (folder.parent / "base" / f"{name}.tla").as_posix()
    return shared if not exists(local) and exists(shared) else local


@dataclass(frozen=True)
class ResolvedConfig:
    name: str
    folder: Path
    spec: str
    expect: str
    tier: str
    specification: str | None
    check_deadlock: bool | None
    symmetry: str | None
    constraints: tuple[str, ...]
    constants: tuple[tuple[str, str], ...]
    overrides: tuple[tuple[str, str], ...]
    invariants: tuple[str, ...]
    properties: tuple[str, ...]
    standalone_path: Path | None = None
    has_explicit_spec: bool = True

    @property
    def logical_path(self) -> Path:
        return self.standalone_path if self.standalone_path is not None else self.folder / f"{self.name}.cfg"

    def module_path(self) -> Path:
        return Path(module_file(self.folder, self.spec, lambda path: Path(path).is_file()))

    def render_cfg(self) -> str:
        lines = [
            f"\\* SPEC: {self.spec}",
            f"\\* EXPECT: {self.expect}",
        ]
        if self.tier and self.tier != "default":
            lines.append(f"\\* TIER: {self.tier}")
        if self.specification is not None:
            lines.append(f"SPECIFICATION {self.specification}")
        if self.check_deadlock is not None:
            lines.append(f"CHECK_DEADLOCK {'TRUE' if self.check_deadlock else 'FALSE'}")
        if self.symmetry:
            lines.append(f"SYMMETRY {self.symmetry}")
        if self.constraints:
            for item in self.constraints:
                lines.append(f"CONSTRAINT {item}")
        if self.constants or self.overrides:
            lines.append("CONSTANTS")
            for k, v in self.constants:
                lines.append(f"    {k} = {v}")
            for k, v in self.overrides:
                lines.append(f"    {k} <- {v}")
        if self.invariants:
            if len(self.invariants) == 1:
                lines.append(f"INVARIANT {self.invariants[0]}")
            else:
                lines.append("INVARIANTS")
                for inv in self.invariants:
                    lines.append(f"    {inv}")
        if self.properties:
            if len(self.properties) == 1:
                lines.append(f"PROPERTY {self.properties[0]}")
            else:
                lines.append("PROPERTIES")
                for prop in self.properties:
                    lines.append(f"    {prop}")
        return "\n".join(lines) + "\n"


def _loads_strict_json(text: str, source: str) -> Any:
    def no_duplicates(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        obj: dict[str, Any] = {}
        for k, v in pairs:
            if k in obj:
                raise ConfigError(f"{source}: duplicate JSON key {k!r}")
            obj[k] = v
        return obj

    try:
        return json.loads(text, object_pairs_hook=no_duplicates)
    except json.JSONDecodeError as exc:
        raise ConfigError(f"{source}: invalid JSON: {exc}") from exc


def _require_str(val: Any, ctx: str, *, nullable: bool = False) -> str | None:
    if val is None and nullable:
        return None
    if not isinstance(val, str):
        raise ConfigError(f"{ctx}: expected string, got {type(val).__name__}")
    return val


def _require_bool(val: Any, ctx: str, *, nullable: bool = False) -> bool | None:
    if val is None and nullable:
        return None
    if not isinstance(val, bool):
        raise ConfigError(f"{ctx}: expected boolean, got {type(val).__name__}")
    return val


def _require_str_list(val: Any, ctx: str) -> list[str]:
    if not isinstance(val, list) or not all(isinstance(x, str) and x.strip() for x in val):
        raise ConfigError(f"{ctx}: expected list of non-empty strings")
    return list(val)


def _require_str_map(val: Any, ctx: str, *, allow_null_values: bool = False) -> dict[str, str | None]:
    if not isinstance(val, dict):
        raise ConfigError(f"{ctx}: expected object")
    out: dict[str, str | None] = {}
    for k, v in val.items():
        if not isinstance(k, str) or not VALID_MODULE_NAME.fullmatch(k):
            raise ConfigError(f"{ctx}: invalid identifier key {k!r}")
        if v is None:
            if not allow_null_values:
                raise ConfigError(f"{ctx}.{k}: null is not allowed here")
            out[k] = None
        elif isinstance(v, str) and v.strip():
            out[k] = v
        else:
            raise ConfigError(f"{ctx}.{k}: expected non-empty string, got {type(v).__name__}")
    return out


def _validate_base_block(block: Any, ctx: str) -> dict[str, Any]:
    if not isinstance(block, dict):
        raise ConfigError(f"{ctx}: expected object")
    unknown = sorted(set(block) - BASE_KEYS)
    if unknown:
        raise ConfigError(f"{ctx}: unknown field(s): {', '.join(unknown)}")
    out: dict[str, Any] = {}
    if "spec" in block:
        spec = _require_str(block["spec"], f"{ctx}.spec")
        if not spec or not VALID_MODULE_NAME.fullmatch(spec):
            raise ConfigError(f"{ctx}.spec: invalid module name {spec!r}")
        out["spec"] = spec
    if "specification" in block:
        out["specification"] = _require_str(block["specification"], f"{ctx}.specification", nullable=True)
    if "check_deadlock" in block:
        out["check_deadlock"] = _require_bool(block["check_deadlock"], f"{ctx}.check_deadlock", nullable=True)
    if "symmetry" in block:
        out["symmetry"] = _require_str(block["symmetry"], f"{ctx}.symmetry", nullable=True)
    if "tier" in block:
        tier = _require_str(block["tier"], f"{ctx}.tier", nullable=True)
        if tier is not None and tier not in {"default", "deep"}:
            raise ConfigError(f"{ctx}: unrecognized TIER header: {tier}")
        out["tier"] = tier
    if "note" in block:
        out["note"] = _require_str(block["note"], f"{ctx}.note", nullable=True)
    for list_key in ("constraints", "invariants", "properties"):
        if list_key in block:
            out[list_key] = _require_str_list(block[list_key], f"{ctx}.{list_key}")
    for map_key in ("constants", "overrides"):
        if map_key in block:
            out[map_key] = _require_str_map(block[map_key], f"{ctx}.{map_key}", allow_null_values=False)
    return out


def _merge_mapping(base: dict[str, str] | None, overlay: dict[str, str | None] | None) -> dict[str, str]:
    merged = dict(base or {})
    for k, v in (overlay or {}).items():
        if v is None:
            merged.pop(k, None)
        else:
            merged[k] = v
    return merged


def _resolve_manifest_entry(folder: Path, source: str, name: str, entry: Any,
                            defaults: dict[str, Any], presets: dict[str, dict[str, Any]]) -> ResolvedConfig:
    if not isinstance(name, str) or not VALID_CONFIG_NAME.fullmatch(name):
        raise ConfigError(f"{source}: invalid config name {name!r}")
    ctx = f"{source}: config {name!r}"
    if not isinstance(entry, dict):
        raise ConfigError(f"{ctx}: expected object")
    unknown = sorted(set(entry) - ENTRY_KEYS)
    if unknown:
        raise ConfigError(f"{ctx}: unknown field(s): {', '.join(unknown)}")

    if "preset" in entry:
        preset_name = _require_str(entry["preset"], f"{ctx}.preset")
        if preset_name not in presets:
            raise ConfigError(f"{ctx}: unknown preset {preset_name!r}")
        base = presets[preset_name]
    elif "spec" in entry and entry["spec"] != defaults.get("spec"):
        base = {}
    else:
        base = defaults

    if "spec" in entry:
        spec = _require_str(entry["spec"], f"{ctx}.spec")
    else:
        spec = base.get("spec")
    if not spec or not VALID_MODULE_NAME.match(spec):
        raise ConfigError(f"{ctx}: invalid or missing spec {spec!r}")

    expect = _require_str(entry.get("expect"), f"{ctx}.expect")
    if not expect or not expect.strip():
        raise ConfigError(f"{ctx}: missing or empty expect")

    if "tier" in entry:
        tier = _require_str(entry["tier"], f"{ctx}.tier", nullable=True) or "default"
    else:
        tier = base.get("tier") or "default"
    if tier not in {"default", "deep"}:
        raise ConfigError(f"{ctx}: unrecognized TIER header: {tier}")

    specification = (
        _require_str(entry["specification"], f"{ctx}.specification", nullable=True)
        if "specification" in entry else base.get("specification")
    )
    check_deadlock = (
        _require_bool(entry["check_deadlock"], f"{ctx}.check_deadlock", nullable=True)
        if "check_deadlock" in entry else base.get("check_deadlock")
    )
    symmetry = (
        _require_str(entry["symmetry"], f"{ctx}.symmetry", nullable=True)
        if "symmetry" in entry else base.get("symmetry")
    )
    if "note" in entry:
        _require_str(entry["note"], f"{ctx}.note", nullable=True)

    constraints = tuple(
        _require_str_list(entry["constraints"], f"{ctx}.constraints")
        if "constraints" in entry else base.get("constraints", [])
    )
    entry_constants = (
        _require_str_map(entry["constants"], f"{ctx}.constants", allow_null_values=True)
        if "constants" in entry else None
    )
    entry_overrides = (
        _require_str_map(entry["overrides"], f"{ctx}.overrides", allow_null_values=True)
        if "overrides" in entry else None
    )
    constants = tuple(_merge_mapping(base.get("constants"), entry_constants).items())
    overrides = tuple(_merge_mapping(base.get("overrides"), entry_overrides).items())

    if "invariants" in entry:
        if "invariants_add" in entry or "invariants_remove" in entry:
            raise ConfigError(f"{ctx}: mixes invariants with invariants_add/remove")
        invariants = tuple(_require_str_list(entry["invariants"], f"{ctx}.invariants"))
    else:
        inv_list = list(base.get("invariants", []))
        if "invariants_remove" in entry:
            for rem in _require_str_list(entry["invariants_remove"], f"{ctx}.invariants_remove"):
                if rem not in inv_list:
                    raise ConfigError(f"{ctx}: removes absent invariant {rem!r}")
                inv_list.remove(rem)
        if "invariants_add" in entry:
            for add in _require_str_list(entry["invariants_add"], f"{ctx}.invariants_add"):
                if add not in inv_list:
                    inv_list.append(add)
        invariants = tuple(inv_list)

    properties = tuple(
        _require_str_list(entry["properties"], f"{ctx}.properties")
        if "properties" in entry else base.get("properties", [])
    )

    return ResolvedConfig(
        name=name,
        folder=folder,
        spec=spec,
        expect=expect,
        tier=tier,
        specification=specification,
        check_deadlock=check_deadlock,
        symmetry=symmetry,
        constraints=constraints,
        constants=constants,
        overrides=overrides,
        invariants=invariants,
        properties=properties,
        standalone_path=None,
        has_explicit_spec=True,
    )


def load_manifest_text(folder: Path, text: str, source: str) -> list[ResolvedConfig]:
    data = _loads_strict_json(text, source)
    if not isinstance(data, dict):
        raise ConfigError(f"{source}: root must be an object")
    unknown = sorted(set(data) - TOP_LEVEL_KEYS)
    if unknown:
        raise ConfigError(f"{source}: unknown top-level key(s): {', '.join(unknown)}")
    if "configs" not in data or not isinstance(data["configs"], dict):
        raise ConfigError(f"{source}: 'configs' must be an object")
    defaults = _validate_base_block(data.get("defaults", {}), f"{source}: defaults")
    raw_presets = data.get("presets", {})
    if not isinstance(raw_presets, dict):
        raise ConfigError(f"{source}: 'presets' must be an object")
    presets = {
        pname: _validate_base_block(pblock, f"{source}: presets.{pname}")
        for pname, pblock in raw_presets.items()
    }
    resolved = [
        _resolve_manifest_entry(folder, source, name, entry, defaults, presets)
        for name, entry in sorted(data["configs"].items())
    ]
    seen_folded: dict[str, str] = {}
    for cfg in resolved:
        folded = cfg.name.casefold()
        if folded in seen_folded:
            raise ConfigError(
                f"{source}: case-colliding config names {seen_folded[folded]!r} and {cfg.name!r}"
            )
        seen_folded[folded] = cfg.name
    return resolved


def load_manifest(manifest_path: Path) -> list[ResolvedConfig]:
    return load_manifest_text(manifest_path.parent, manifest_path.read_text(encoding="utf-8"), str(manifest_path))


def parse_standalone_cfg(path: Path) -> ResolvedConfig:
    """Lightweight header/directive parser for standalone .cfg files.

    Matches check-tla-specs.sh's own rules without restricting valid TLC body syntax
    (standalone files are passed unchanged to TLC).
    """
    text = path.read_text(encoding="utf-8")
    spec: str | None = None
    expect: str | None = None
    seen_expect = False
    tier: str | None = None
    specification: str | None = None
    symmetry: str | None = None
    properties: list[str] = []

    section: str | None = None
    for raw in text.splitlines():
        s = raw.strip()
        if not s:
            continue
        if s.startswith(r"\*"):
            body = re.sub(r"^\\\*[ \t]*", "", s)
            for key in ("SPEC", "EXPECT", "TIER"):
                if body.startswith(f"{key}:"):
                    val = body[len(key) + 1:].strip()
                    if key == "EXPECT":
                        if seen_expect or not val:
                            raise ConfigError(f"{path}: duplicate or empty EXPECT header")
                        seen_expect = True
                        expect = val
                    elif key == "SPEC" and spec is None:
                        spec = val
                    elif key == "TIER" and tier is None:
                        tier = val
                    break
            continue
        code = s.split(r"\*", 1)[0].strip()
        if not code:
            continue
        parts = code.split()
        if parts[0] in CFG_KEYWORDS:
            section = parts[0]
            rest = code[len(section):].strip()
            if section == "SPECIFICATION" and specification is None:
                specification = rest
            elif section == "SYMMETRY" and symmetry is None:
                symmetry = rest
            elif section in ("PROPERTY", "PROPERTIES") and rest:
                properties.extend(rest.split())
            continue
        if section in ("PROPERTY", "PROPERTIES"):
            properties.extend(code.split())

    resolved_tier = tier or "default"
    if resolved_tier not in {"default", "deep"}:
        raise ConfigError(f"{path}: unrecognized TIER header: {resolved_tier}")
    return ResolvedConfig(
        name=path.stem,
        folder=path.parent,
        spec=spec or path.stem,
        expect=expect or "",
        tier=resolved_tier,
        specification=specification,
        check_deadlock=None,
        symmetry=symmetry,
        constraints=(),
        constants=(),
        overrides=(),
        invariants=(),
        properties=tuple(properties),
        standalone_path=path,
        has_explicit_spec=bool(spec),
    )


def iter_folder_configs(folder: Path) -> list[ResolvedConfig]:
    """Return direct configs in `folder` (non-recursive), rejecting standalone/manifest name collisions."""
    manifest = folder / MANIFEST_NAME
    manifest_cfgs = load_manifest(manifest) if manifest.is_file() else []
    standalone_cfgs = [parse_standalone_cfg(p) for p in sorted(folder.glob("*.cfg"))]
    by_name: dict[str, ResolvedConfig] = {}
    by_folded: dict[str, str] = {}
    for cfg in manifest_cfgs:
        by_name[cfg.name] = cfg
        by_folded[cfg.name.casefold()] = cfg.name
    for cfg in standalone_cfgs:
        folded = cfg.name.casefold()
        if cfg.name in by_name or folded in by_folded:
            raise ConfigError(
                f"{folder}: conflicting standalone {cfg.name}.cfg and {MANIFEST_NAME} entry {by_folded[folded]!r}"
            )
        by_name[cfg.name] = cfg
        by_folded[folded] = cfg.name
    return [by_name[k] for k in sorted(by_name)]


def iter_configs(root: Path) -> list[ResolvedConfig]:
    """Return every ResolvedConfig under `root` (standalone .cfg files and configs.json manifests)."""
    if root.is_file():
        if root.name == MANIFEST_NAME:
            return load_manifest(root)
        if root.suffix == ".cfg":
            return [parse_standalone_cfg(root)]
        raise ConfigError(f"not a .cfg or {MANIFEST_NAME}: {root}")

    folders: set[Path] = set()
    for p in root.rglob(MANIFEST_NAME):
        if p.is_file():
            folders.add(p.parent)
    for p in root.rglob("*.cfg"):
        if p.is_file():
            folders.add(p.parent)
    results: list[ResolvedConfig] = []
    for folder in sorted(folders):
        results.extend(iter_folder_configs(folder))
    results.sort(key=lambda c: c.logical_path.as_posix())
    return results


def _tier_selected(tier: str, tier_mode: str, explicitly_named: bool) -> bool:
    if explicitly_named:
        return True
    if tier_mode == "default":
        return tier == "default"
    if tier_mode == "deep":
        return True
    if tier_mode == "deep-only":
        return tier == "deep"
    raise ConfigError(f"unknown tier: {tier_mode} (expected default, deep or deep-only)")


def _configs_for_module(module_path: Path) -> list[ResolvedConfig]:
    search = module_path.parent.parent if module_path.parent.name == "base" else module_path.parent
    target = module_path.resolve()
    return [cfg for cfg in iter_configs(search) if cfg.module_path().resolve() == target]


def resolve_targets(
    targets: list[str], specs_root: Path, tier_mode: str
) -> tuple[list[Path], list[ResolvedConfig], list[ResolvedConfig]]:
    """Resolve CLI targets into (modules, selected_configs, skipped_configs)."""
    if tier_mode not in {"default", "deep", "deep-only"}:
        raise ConfigError(f"unknown tier: {tier_mode} (expected default, deep or deep-only)")

    modules: list[Path] = []
    configs: list[ResolvedConfig] = []
    named_logical: set[Path] = set()

    for raw in targets:
        path = Path(raw)
        if not path.is_absolute():
            candidate = (Path.cwd() / path).resolve()
            if not candidate.exists() and not (
                candidate.suffix == ".cfg" and (candidate.parent / MANIFEST_NAME).is_file()
            ):
                alt = (specs_root / path).resolve()
                if alt.exists() or (alt.suffix == ".cfg" and (alt.parent / MANIFEST_NAME).is_file()):
                    candidate = alt
            path = candidate
        else:
            path = path.resolve()

        if path.is_dir():
            dir_modules = sorted(path.rglob("*.tla"))
            modules.extend(dir_modules)
            configs.extend(iter_configs(path))
            # An area scan already includes sibling configs. Only a directly selected
            # base/ directory needs to look outside the tree we just read.
            for mod in dir_modules:
                if mod.parent == path and path.name == "base":
                    configs.extend(_configs_for_module(mod))
        elif path.is_file() and path.name == MANIFEST_NAME:
            configs.extend(iter_folder_configs(path.parent))
        elif path.suffix == ".cfg" and (path.is_file() or (path.parent / MANIFEST_NAME).is_file()):
            # Resolve both standalone and manifest entries together to catch name conflicts.
            folder_cfgs = {c.name: c for c in iter_folder_configs(path.parent)}
            if path.stem not in folder_cfgs:
                raise ConfigError(f"no such spec, config or directory: {raw}")
            cfg = folder_cfgs[path.stem]
            configs.append(cfg)
            named_logical.add(cfg.logical_path)
        elif path.is_file() and path.suffix == ".tla":
            modules.append(path)
            configs.extend(_configs_for_module(path))
        else:
            raise ConfigError(f"no such spec, config or directory: {raw}")

    unique_cfgs: dict[str, ResolvedConfig] = {}
    for cfg in configs:
        unique_cfgs.setdefault(cfg.logical_path.as_posix(), cfg)

    # Collect referenced modules BEFORE tier filtering so e.g. --deep-only on a folder or
    # manifest with zero deep configs still parses its module and succeeds with empty list.
    unique_mods: dict[str, Path] = {m.as_posix(): m for m in modules}
    for cfg in unique_cfgs.values():
        mod = cfg.module_path().resolve()
        unique_mods.setdefault(mod.as_posix(), mod)

    selected_cfgs: list[ResolvedConfig] = []
    skipped_cfgs: list[ResolvedConfig] = []
    for _, cfg in sorted(unique_cfgs.items()):
        if _tier_selected(cfg.tier, tier_mode, cfg.logical_path in named_logical):
            selected_cfgs.append(cfg)
        else:
            skipped_cfgs.append(cfg)

    return [unique_mods[k] for k in sorted(unique_mods)], selected_cfgs, skipped_cfgs


def _atomic_write_if_changed(dest: Path, content: str) -> None:
    if dest.is_file() and dest.read_text(encoding="utf-8") == content:
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{dest.name}.", suffix=".tmp", dir=dest.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.replace(tmp_name, dest)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def materialize_configs(
    configs: list[ResolvedConfig], out_dir: Path, specs_root: Path
) -> list[tuple[ResolvedConfig, Path]]:
    """Atomically write materialized .cfg files for manifest entries inside `out_dir`."""
    out_root = out_dir.resolve()
    specs_resolved = specs_root.resolve()
    out: list[tuple[ResolvedConfig, Path]] = []
    seen_dest_folded: dict[str, Path] = {}
    for cfg in configs:
        if cfg.standalone_path is not None:
            out.append((cfg, cfg.standalone_path))
            continue
        if not VALID_CONFIG_NAME.fullmatch(cfg.name):
            raise ConfigError(f"invalid config name {cfg.name!r}")
        folder_resolved = cfg.folder.resolve()
        try:
            rel = folder_resolved.relative_to(specs_resolved)
        except ValueError:
            digest = hashlib.sha256(folder_resolved.as_posix().encode("utf-8")).hexdigest()[:12]
            rel = Path(f"ext-{digest}-{folder_resolved.name}")
        dest = (out_root / rel / f"{cfg.name}.cfg").resolve()
        try:
            dest.relative_to(out_root)
        except ValueError as exc:
            raise ConfigError(f"generated path escapes output directory: {dest}") from exc
        folded_dest = dest.as_posix().casefold()
        if folded_dest in seen_dest_folded:
            raise ConfigError(
                f"case-colliding materialized paths: {seen_dest_folded[folded_dest]} and {dest}"
            )
        seen_dest_folded[folded_dest] = dest
        _atomic_write_if_changed(dest, cfg.render_cfg())
        out.append((cfg, dest))
    return out


def manifest_effective_entries(
    manifest_rel: str, manifest_text: str, exists_fn: Callable[[str], bool]
) -> dict[str, tuple[str, str]]:
    """Map logical config path -> (target_module_rel, canonical_rendered_cfg) for check-tla-drift.py."""
    folder = PurePosixPath(manifest_rel).parent
    resolved = load_manifest_text(Path(folder.as_posix()), manifest_text, manifest_rel)
    entries: dict[str, tuple[str, str]] = {}
    for cfg in resolved:
        module = module_file(folder, cfg.spec, exists_fn)
        logical = (folder / f"{cfg.name}.cfg").as_posix()
        entries[logical] = (module, cfg.render_cfg())
    return entries


_NON_CODE = re.compile(r'\\\*|\(\*|"(?:\\.|[^"\\])*"')
_BLOCK_DELIMITER = re.compile(r'\(\*|\*\)')


def module_lines(source: str) -> Iterator[tuple[str, str]]:
    """Yield code for imports and standalone line comments for MODELS declarations.

    TLA+ block comments nest. Only block delimiters matter until the outer
    comment closes. Keep whitespace between tokens separated by a comment.
    """
    depth = 0
    for line in source.splitlines():
        code = []
        comment = ""
        pos = 0
        while token := (_BLOCK_DELIMITER if depth else _NON_CODE).search(line, pos):
            if not depth:
                code.append(line[pos:token.start()])
                if token[0] == r"\*":
                    if not line[:token.start()].strip():
                        comment = line[token.start():]
                    break
            if token[0] == "(*":
                depth += 1
            elif token[0] == "*)":
                depth -= 1
            pos = token.end()
        else:
            if not depth:
                code.append(line[pos:])
        yield " ".join(code), comment


def module_dependencies(
    modules: list[str], exists: Callable[[str], bool], read: Callable[[str], str]
) -> tuple[set[str], set[str]]:
    """Return reachable source paths (including roots) and all imported names.

    Generated tables and standard modules have names but no tracked source path.
    """
    imports: set[str] = set()
    seen: set[str] = set()
    pending = list(modules)
    while pending:
        path = pending.pop()
        if path in seen or not exists(path):
            continue
        seen.add(path)
        # EXTENDS lists can span lines. INSTANCE can be named (M == INSTANCE ...).
        code = "\n".join(line for line, _ in module_lines(read(path)))
        names = re.findall(r"\bINSTANCE\s+(\w+)", code)
        for clause in re.findall(r"\bEXTENDS\s+(\w+(?:\s*,\s*\w+)*)", code):
            names.extend(re.findall(r"\w+", clause))
        imports.update(names)
        folder = PurePosixPath(path).parent
        pending.extend(module_file(folder, name, exists) for name in names)
    return seen, imports


def module_imports(modules: list[Path]) -> set[str]:
    """Find imports for on-demand fixtures, including through local or base helpers."""
    _, names = module_dependencies(
        [p.as_posix() for p in modules], lambda path: Path(path).is_file(),
        lambda path: Path(path).read_text(encoding="utf-8"))
    return names


# --- Reusing a check that already passed (TLC_PASSED_DIR in check-tla-specs.sh). ---
# A wrong reuse is worse than a repeated check, so every doubt raises NotReusable and TLC runs.

# Modules inside tla2tools.jar whose results depend only on the model.
STANDARD_MODULES = {"Bags", "FiniteSets", "Integers", "Naturals", "Reals", "Sequences", "TLC"}
# The jar's other modules. TLC runs its own code for them even when the model has a copy.
UNSAFE_MODULES = {"Randomization", "RealTime", "Toolbox"}
# Operators of the TLC module that can differ between two runs of the same model.
VARIABLE_OPERATORS = re.compile(rb"\b(RandomElement|JavaTime|TLCGet|TLCSet)\b")
# Java reads extra options, including agents and class paths, from these.
JAVA_OPTION_VARIABLES = ("JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "OPENJ9_JAVA_OPTIONS",
                         "IBM_JAVA_OPTIONS")
LOCALE_VARIABLES = ("LC_ALL", "LC_CTYPE", "LANG")
PARSED_FILE = re.compile(r"^Parsing file (.+\.tla)$", re.MULTILINE)


class NotReusable(Exception):
    """This check's inputs or result can't be trusted for reuse."""


def checks_one_thing(config: str) -> bool:
    """Whether a TLC config has exactly one invariant, property or deadlock check to violate."""
    names: list[str] = []
    section = ""
    deadlock = True
    for code, _ in module_lines(config):
        for word in code.split():
            if word in CFG_KEYWORDS:
                section = word
            elif section == "CHECK_DEADLOCK":
                deadlock = word != "FALSE"
            elif section in ("INVARIANT", "INVARIANTS", "PROPERTY", "PROPERTIES"):
                names.append(word)
    return len(names) + deadlock == 1


def fingerprint(config: Path, spec: str, expect: str, search: list[Path], jar: Path, files: list[Path],
                values: list[str]) -> tuple[str, str, dict[str, list[Path]]]:
    """(key, stamp, files that could be read for each module name) of one check.

    The key covers the content of every input and no location. `search` lists the folders TLC looks
    in, in its order. The stamp also covers each file's identity and change time, to notice a file
    that changed during a run and was then changed back.
    """
    for name in JAVA_OPTION_VARIABLES:
        if os.environ.get(name):
            raise NotReusable(f"{name} is set")
    # The jar's manifest puts this file on the class path, where it can replace operators.
    if os.path.lexists(jar.parent / "CommunityModules.jar"):
        raise NotReusable("CommunityModules.jar is beside tla2tools.jar")
    # TLC runs a class with a module's name in place of its operators.
    for folder in search:
        if any(folder.glob("*.class")):
            raise NotReusable("a .class file is beside the modules")

    inputs: list[list[Any]] = [["values", spec, expect, *values], ["system", platform.system(), platform.machine()]]
    inputs += [[name, os.environ.get(name)] for name in LOCALE_VARIABLES]
    stamps = []

    def content(label: str, path: Path) -> bytes:
        with path.open("rb") as handle:
            data = handle.read()
            info = os.fstat(handle.fileno())
        inputs.append([label, hashlib.sha256(data).hexdigest()])
        stamps.append([label, info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns])
        return data

    # TLC tries the config's own folder first, even for a name imported by a module in base/, so
    # follow names, not module_file()'s paths. Every file that could answer to a name counts, in
    # search order. That includes one that would hide a standard module.
    def candidates(name: str) -> list[tuple[int, Path]]:
        found = [(index, folder / f"{name}.tla") for index, folder in enumerate(search)]
        return [(index, path) for index, path in found if os.path.lexists(path)]

    try:
        for index, path in enumerate([jar, *files]):
            content(f"file {index}", path)
        texts = [content("config", config)]
        # TLC stops at the first violation it meets. With several things to violate, that can depend
        # on thread timing, so one pass doesn't settle the next run. A pass explores every state.
        if expect != "pass" and not checks_one_thing(texts[0].decode("utf-8")):
            raise NotReusable("it expects a violation but checks several things, "
                              "and TLC can report a different one each time")
        _, imports = module_dependencies(
            [f"{spec}.tla"], lambda path: bool(candidates(Path(path).stem)),
            lambda path: "\n".join(file.read_text(encoding="utf-8")
                                   for _, file in candidates(Path(path).stem)))
        modules: dict[str, list[Path]] = {}
        for name in sorted(imports | {spec} | STANDARD_MODULES):
            if name in UNSAFE_MODULES:
                raise NotReusable(f"module {name} can differ between runs")
            found = candidates(name)
            modules[name] = [path.resolve() for _, path in found]
            if not found and name not in STANDARD_MODULES:
                raise NotReusable(f"module {name} was not found")
            texts += [content(f"module {index} {name}", path) for index, path in found]
    except (OSError, UnicodeError) as exc:
        raise NotReusable(f"an input could not be read: {exc}") from exc
    for text in texts:
        if match := VARIABLE_OPERATORS.search(text):
            raise NotReusable(f"it mentions {match[0].decode()}, which can differ between runs")

    def digest(value: Any) -> str:
        return hashlib.sha256(json.dumps(value).encode("utf-8")).hexdigest()

    return digest(inputs), digest(stamps), modules


def read_passed(folder: Path, key: str) -> dict[str, str] | None:
    """The saved pass for `key`, or None when there is none or the file is damaged."""
    try:
        record = json.loads((folder / f"{key}.json").read_text(encoding="utf-8"))
        if set(record) != {"key", "passed", "got", "states"} or record["key"] != key:
            return None
        if not all(isinstance(value, str) and value.isprintable() for value in record.values()):
            return None
        datetime.datetime.strptime(record["passed"], "%Y-%m-%d %H:%M:%S UTC")
        return record
    except (OSError, ValueError, TypeError):
        return None


def save_passed(folder: Path, key: str, modules: dict[str, list[Path]], search: list[Path], log: Path,
                got: str, states: str) -> None:
    """Save a pass, once TLC's own log confirms that the fingerprint covers every file it read."""
    parsed = [Path(path).resolve() for path in
              PARSED_FILE.findall(log.read_text(encoding="utf-8", errors="replace"))]
    if not parsed:
        raise NotReusable("TLC's log does not list the modules it read")
    folders = {path.resolve() for path in search}
    for path in parsed:
        # TLC unpacks its own copy of a standard module into a temporary folder.
        standard = path.stem in STANDARD_MODULES and path.parent not in folders
        if not standard and path not in modules.get(path.stem, []):
            raise NotReusable(f"TLC also read {path}")
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    dest = folder / f"{key}.json"
    dest.unlink(missing_ok=True)  # Only a damaged file can be here, or the same pass from another run.
    _atomic_write_if_changed(dest, json.dumps(
        {"key": key, "passed": now, "got": got, "states": states}) + "\n")


def passed_command(args: argparse.Namespace) -> int:
    """`lookup` prints the fingerprint, then any saved pass. `save` needs that same fingerprint."""
    try:
        key, stamp, modules = fingerprint(args.config, args.spec, args.expect, args.search, args.jar,
                                          args.file, args.value)
        if args.cmd == "lookup":
            record = read_passed(args.folder, key)
            print(f"{key}:{stamp}")
            if record:
                print("\t".join((record["passed"], record["got"], record["states"])))
        elif f"{key}:{stamp}" != args.before:
            raise NotReusable("an input changed during the check")
        else:
            save_passed(args.folder, key, modules, args.search, args.log, args.got, args.states)
    except (NotReusable, OSError, ValueError) as exc:
        print(f"check-tla-specs: {'not reusing' if args.cmd == 'lookup' else 'not saving'} "
              f"a result for {args.name}: {exc}", file=sys.stderr)
        return 3
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_resolve = sub.add_parser("resolve", help="Resolve targets into modules and materialized configs")
    p_resolve.add_argument("--specs-root", type=Path, required=True)
    p_resolve.add_argument("--tier", default="default")
    p_resolve.add_argument("--out-dir", type=Path, help="Materialize manifest configs into this directory")
    p_resolve.add_argument("targets", nargs="+")

    for command in ("lookup", "save"):
        p_passed = sub.add_parser(command, help=f"{command} a saved pass of one TLC check")
        p_passed.add_argument("--folder", type=Path, required=True, help="where passes are saved")
        p_passed.add_argument("--name", required=True, help="the config, for messages only")
        p_passed.add_argument("--config", type=Path, required=True)
        p_passed.add_argument("--spec", required=True)
        p_passed.add_argument("--expect", required=True)
        p_passed.add_argument("--jar", type=Path, required=True)
        p_passed.add_argument("--search", type=Path, action="append", required=True)
        p_passed.add_argument("--file", type=Path, action="append", default=[])
        p_passed.add_argument("--value", action="append", default=[])
        if command == "save":
            p_passed.add_argument("--before", required=True, help="what lookup printed before the run")
            p_passed.add_argument("--log", type=Path, required=True)
            p_passed.add_argument("--got", required=True)
            p_passed.add_argument("--states", required=True)

    args = parser.parse_args(argv)
    if args.cmd in ("lookup", "save"):
        return passed_command(args)
    try:
        modules, configs, skipped = resolve_targets(args.targets, args.specs_root, args.tier)
        if args.out_dir is not None:
            pairs = materialize_configs(configs, args.out_dir, args.specs_root)
        else:
            pairs = [(c, c.logical_path) for c in configs]
    except ConfigError as exc:
        print(f"check-tla-specs: {exc}", file=sys.stderr)
        return 2

    if args.out_dir is not None:
        for name in sorted(module_imports(modules)):
            print(f"IMPORT\t{name}")
    for mod in modules:
        print(f"MOD\t{mod}")
    for cfg, actual in pairs:
        print(f"CFG\t{actual}\t{cfg.logical_path}\t{cfg.folder}\t{cfg.module_path().resolve()}")
    for cfg in skipped:
        print(f"SKIP\t{cfg.logical_path}\t{cfg.tier}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
