#!/usr/bin/env python3
"""Load, validate, and materialize TLA+ TLC configs from standalone .cfg files or configs.json manifests.

Each spec module folder (specs/<area>/<module>/) may hold either standalone `*.cfg` files
or a single `configs.json` manifest with shared `defaults` (and optional `presets`) plus
per-config deltas under `configs`.

Schema of `configs.json`:
  {
    "defaults": {
      "spec": "ModuleName",
      "specification": "Spec",
      "check_deadlock": false,
      "symmetry": "RowSymmetry",          // optional
      "constraints": ["StateBound"],      // optional
      "constants": {"K": "V"},            // optional; "=" assignments
      "overrides": {"Op": "Impl"},        // optional; "<-" operator overrides
      "invariants": ["TypeOK"],           // optional
      "properties": ["Liveness"]          // optional
    },
    "presets": {                          // optional named bases for secondary modules
      "HelperModule": { ... }
    },
    "configs": {
      "Current-Foo": {
        "expect": "pass",                 // required
        "tier": "deep",                   // optional ("default" | "deep")
        "preset": "HelperModule",         // optional; selects presets[name] as base
        "spec": "OtherModule",            // optional; overrides base spec
        "specification": "FairSpec",      // optional
        "check_deadlock": false,          // optional
        "symmetry": null,                 // optional; null clears base symmetry
        "constraints": [...],             // optional
        "constants": {"K": "V2", "X": null}, // shallow-merged; null removes base key
        "overrides": {"Op": "Impl2"},     // shallow-merged; null removes base key
        "invariants": [...],              // replaces base invariants
        "invariants_add": [...],          // appended to base invariants
        "invariants_remove": [...],       // removed from base invariants
        "properties": [...]               // replaces base properties
      }
    }
  }
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

MANIFEST_NAME = "configs.json"

CFG_KEYWORDS = {
    "CONSTANT", "CONSTANTS", "INIT", "NEXT", "SPECIFICATION",
    "INVARIANT", "INVARIANTS", "PROPERTY", "PROPERTIES",
    "SYMMETRY", "CONSTRAINT", "CONSTRAINTS", "ACTION_CONSTRAINT",
    "ACTION_CONSTRAINTS", "VIEW", "CHECK_DEADLOCK", "POSTCONDITION", "ALIAS",
}

RESERVED_EXPECT_WORDS = {"pass", "PASS", "broken", "BROKEN", "violation"}


class ConfigError(Exception):
    """Invalid TLA+ config or manifest."""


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

    @property
    def logical_path(self) -> Path:
        return self.standalone_path if self.standalone_path is not None else self.folder / f"{self.name}.cfg"

    def module_path(self) -> Path:
        beside = self.folder / f"{self.spec}.tla"
        if beside.is_file():
            return beside
        base = self.folder.parent / "base" / f"{self.spec}.tla"
        if base.is_file():
            return base
        return beside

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


def _merge_mapping(base: dict[str, str] | None, overlay: dict[str, Any] | None) -> dict[str, str]:
    merged = dict(base or {})
    for k, v in (overlay or {}).items():
        if v is None:
            merged.pop(k, None)
        else:
            merged[k] = str(v)
    return merged


def _resolve_manifest_entry(folder: Path, name: str, entry: dict[str, Any],
                            defaults: dict[str, Any], presets: dict[str, dict[str, Any]]) -> ResolvedConfig:
    if "preset" in entry:
        preset_name = entry["preset"]
        if preset_name not in presets:
            raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} references unknown preset {preset_name!r}")
        base = presets[preset_name]
    elif "spec" in entry and entry["spec"] != defaults.get("spec"):
        base = {}
    else:
        base = defaults

    spec = entry.get("spec", base.get("spec"))
    if not spec:
        raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} has no spec")
    expect = entry.get("expect")
    if not expect:
        raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} has no expect")
    tier = entry.get("tier", base.get("tier", "default")) or "default"
    if tier not in {"default", "deep"}:
        raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} has unrecognized TIER header: {tier}")

    specification = entry["specification"] if "specification" in entry else base.get("specification")
    check_deadlock = entry["check_deadlock"] if "check_deadlock" in entry else base.get("check_deadlock")
    symmetry = entry["symmetry"] if "symmetry" in entry else base.get("symmetry")
    constraints = tuple(entry["constraints"] if "constraints" in entry else base.get("constraints", []))
    constants = tuple(_merge_mapping(base.get("constants"), entry.get("constants")).items())
    overrides = tuple(_merge_mapping(base.get("overrides"), entry.get("overrides")).items())

    if "invariants" in entry:
        if "invariants_add" in entry or "invariants_remove" in entry:
            raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} mixes invariants with invariants_add/remove")
        invariants = tuple(entry["invariants"])
    else:
        inv_list = list(base.get("invariants", []))
        for rem in entry.get("invariants_remove", []):
            if rem not in inv_list:
                raise ConfigError(f"{folder / MANIFEST_NAME}: config {name!r} removes absent invariant {rem!r}")
            inv_list.remove(rem)
        for add in entry.get("invariants_add", []):
            if add not in inv_list:
                inv_list.append(add)
        invariants = tuple(inv_list)

    properties = tuple(entry["properties"] if "properties" in entry else base.get("properties", []))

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
    )


def load_manifest(manifest_path: Path) -> list[ResolvedConfig]:
    data = json.loads(manifest_path.read_text(encoding="utf-8"))
    defaults = data.get("defaults", {})
    presets = data.get("presets", {})
    configs = data.get("configs", {})
    if not isinstance(configs, dict):
        raise ConfigError(f"{manifest_path}: 'configs' must be an object")
    folder = manifest_path.parent
    return [
        _resolve_manifest_entry(folder, name, entry, defaults, presets)
        for name, entry in sorted(configs.items())
    ]


def parse_standalone_cfg(path: Path) -> ResolvedConfig:
    text = path.read_text(encoding="utf-8")
    spec = expect = tier = None
    specification = None
    check_deadlock = None
    symmetry = None
    constraints: list[str] = []
    invariants: list[str] = []
    properties: list[str] = []
    constants: dict[str, str] = {}
    overrides: dict[str, str] = {}

    section = cur_k = cur_op = None
    cur_v: list[str] = []

    def flush() -> None:
        nonlocal cur_k, cur_op, cur_v
        if cur_k is not None:
            val = " ".join(cur_v).strip()
            (overrides if cur_op == "<-" else constants)[cur_k] = val
            cur_k = cur_op = None
            cur_v = []

    for raw in text.splitlines():
        s = raw.strip()
        if not s:
            continue
        if s.startswith(r"\*"):
            m = re.match(r"^\\\*\s*(SPEC|EXPECT|TIER):\s*(.*\S)\s*$", s)
            if m:
                k, v = m.group(1), m.group(2)
                if k == "SPEC":
                    spec = v
                elif k == "EXPECT":
                    expect = v
                elif k == "TIER":
                    tier = v
            continue
        code = s.split(r"\*", 1)[0].strip()
        if not code:
            continue
        parts = code.split()
        if parts[0] in CFG_KEYWORDS:
            flush()
            section = parts[0]
            rest = code[len(section):].strip()
            if section == "SPECIFICATION":
                specification = rest
            elif section == "CHECK_DEADLOCK":
                check_deadlock = rest.upper() == "TRUE"
            elif section == "SYMMETRY":
                symmetry = rest
            elif section in ("CONSTRAINT", "CONSTRAINTS"):
                if rest:
                    constraints.extend(rest.split())
            elif section in ("INVARIANT", "INVARIANTS"):
                if rest:
                    invariants.extend(rest.split())
            elif section in ("PROPERTY", "PROPERTIES"):
                if rest:
                    properties.extend(rest.split())
            elif section in ("CONSTANT", "CONSTANTS"):
                if rest:
                    m = re.match(r"^(\S+)\s*(=|<-)\s*(.*)$", rest)
                    if not m:
                        raise ConfigError(f"{path}: malformed constant {rest!r}")
                    cur_k, cur_op, cur_v = m.group(1), m.group(2), [m.group(3)]
            continue

        if section in ("CONSTANT", "CONSTANTS"):
            m = re.match(r"^([A-Za-z0-9_]+)\s*(=|<-)\s*(.*)$", code)
            if m:
                flush()
                cur_k, cur_op, cur_v = m.group(1), m.group(2), [m.group(3)]
            else:
                if cur_k is None:
                    raise ConfigError(f"{path}: unexpected constant line {code!r}")
                cur_v.append(code)
        elif section in ("INVARIANT", "INVARIANTS"):
            invariants.extend(code.split())
        elif section in ("PROPERTY", "PROPERTIES"):
            properties.extend(code.split())
        elif section in ("CONSTRAINT", "CONSTRAINTS"):
            constraints.extend(code.split())
    flush()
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
        check_deadlock=check_deadlock,
        symmetry=symmetry,
        constraints=tuple(constraints),
        constants=tuple(constants.items()),
        overrides=tuple(overrides.items()),
        invariants=tuple(invariants),
        properties=tuple(properties),
        standalone_path=path,
    )


def iter_configs(root: Path) -> list[ResolvedConfig]:
    """Return every ResolvedConfig under `root` (standalone .cfg files and configs.json manifests)."""
    results: list[ResolvedConfig] = []
    if root.is_file():
        if root.name == MANIFEST_NAME:
            return load_manifest(root)
        if root.suffix == ".cfg":
            return [parse_standalone_cfg(root)]
        raise ConfigError(f"not a .cfg or {MANIFEST_NAME}: {root}")
    for manifest in sorted(root.rglob(MANIFEST_NAME)):
        results.extend(load_manifest(manifest))
    for cfg in sorted(root.rglob("*.cfg")):
        results.append(parse_standalone_cfg(cfg))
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


def resolve_targets(targets: list[str], specs_root: Path, tier_mode: str) -> tuple[list[Path], list[ResolvedConfig], list[ResolvedConfig]]:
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
            if not candidate.exists() and not (candidate.suffix == ".cfg" and (candidate.parent / MANIFEST_NAME).is_file()):
                alt = (specs_root / path).resolve()
                if alt.exists() or (alt.suffix == ".cfg" and (alt.parent / MANIFEST_NAME).is_file()):
                    candidate = alt
            path = candidate
        else:
            path = path.resolve()

        if path.is_dir():
            modules.extend(sorted(path.rglob("*.tla")))
            configs.extend(iter_configs(path))
        elif path.is_file() and path.name == MANIFEST_NAME:
            configs.extend(load_manifest(path))
        elif path.is_file() and path.suffix == ".cfg":
            cfg = parse_standalone_cfg(path)
            configs.append(cfg)
            named_logical.add(cfg.logical_path)
        elif path.suffix == ".cfg" and (path.parent / MANIFEST_NAME).is_file():
            manifest_cfgs = {c.name: c for c in load_manifest(path.parent / MANIFEST_NAME)}
            if path.stem not in manifest_cfgs:
                raise ConfigError(f"no such spec, config or directory: {raw}")
            cfg = manifest_cfgs[path.stem]
            configs.append(cfg)
            named_logical.add(cfg.logical_path)
        elif path.is_file() and path.suffix == ".tla":
            modules.append(path)
            search = path.parent.parent if path.parent.name == "base" else path.parent
            for cfg in iter_configs(search):
                if cfg.module_path().resolve() == path:
                    configs.append(cfg)
        else:
            raise ConfigError(f"no such spec, config or directory: {raw}")

    unique_cfgs: dict[str, ResolvedConfig] = {}
    for cfg in configs:
        key = cfg.logical_path.as_posix()
        if key not in unique_cfgs:
            unique_cfgs[key] = cfg

    selected_cfgs: list[ResolvedConfig] = []
    skipped_cfgs: list[ResolvedConfig] = []
    for _, cfg in sorted(unique_cfgs.items()):
        if _tier_selected(cfg.tier, tier_mode, cfg.logical_path in named_logical):
            selected_cfgs.append(cfg)
        else:
            skipped_cfgs.append(cfg)

    unique_mods: dict[str, Path] = {m.as_posix(): m for m in modules}
    for cfg in selected_cfgs:
        mod = cfg.module_path().resolve()
        unique_mods.setdefault(mod.as_posix(), mod)

    return [unique_mods[k] for k in sorted(unique_mods)], selected_cfgs, skipped_cfgs


def materialize_configs(configs: list[ResolvedConfig], out_dir: Path, specs_root: Path) -> list[tuple[ResolvedConfig, Path]]:
    """Write materialized .cfg files for manifest entries; standalone .cfg files keep their path."""
    out: list[tuple[ResolvedConfig, Path]] = []
    for cfg in configs:
        if cfg.standalone_path is not None:
            out.append((cfg, cfg.standalone_path))
            continue
        try:
            rel = cfg.folder.resolve().relative_to(specs_root.resolve())
        except ValueError:
            rel = Path(cfg.folder.name)
        dest = out_dir / rel / f"{cfg.name}.cfg"
        dest.parent.mkdir(parents=True, exist_ok=True)
        rendered = cfg.render_cfg()
        if not dest.is_file() or dest.read_text(encoding="utf-8") != rendered:
            dest.write_text(rendered, encoding="utf-8")
        out.append((cfg, dest))
    return out


def manifest_spec_modules(folder_rel: str, manifest_text: str, exists_fn) -> set[str]:
    """Return repository-relative .tla paths referenced by a configs.json manifest (for check-tla-drift.py)."""
    data = json.loads(manifest_text)
    defaults = data.get("defaults", {})
    presets = data.get("presets", {})
    configs = data.get("configs", {})
    folder = Path(folder_rel)
    specs: set[str] = set()
    for name, entry in configs.items():
        if "preset" in entry and entry["preset"] in presets:
            spec = entry.get("spec", presets[entry["preset"]].get("spec"))
        elif "spec" in entry:
            spec = entry["spec"]
        else:
            spec = defaults.get("spec")
        if not spec:
            spec = name
        tla_name = f"{spec}.tla"
        beside = (folder / tla_name).as_posix()
        shared = (folder.parent / "base" / tla_name).as_posix()
        specs.add(shared if not exists_fn(beside) and exists_fn(shared) else beside)
    return specs


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_resolve = sub.add_parser("resolve", help="Resolve targets into modules and materialized configs")
    p_resolve.add_argument("--specs-root", type=Path, required=True)
    p_resolve.add_argument("--tier", default="default")
    p_resolve.add_argument("--out-dir", type=Path, help="Materialize manifest configs into this directory")
    p_resolve.add_argument("targets", nargs="+")

    args = parser.parse_args(argv)
    try:
        modules, configs, skipped = resolve_targets(args.targets, args.specs_root, args.tier)
        if args.out_dir is not None:
            pairs = materialize_configs(configs, args.out_dir, args.specs_root)
        else:
            pairs = [(c, c.logical_path) for c in configs]
    except ConfigError as exc:
        print(f"check-tla-specs: {exc}", file=sys.stderr)
        return 2

    for mod in modules:
        print(f"MOD\t{mod}")
    for cfg, actual in pairs:
        print(f"CFG\t{actual}\t{cfg.logical_path}\t{cfg.folder}\t{cfg.module_path().resolve()}")
    for cfg in skipped:
        print(f"SKIP\t{cfg.logical_path}\t{cfg.tier}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
