#!/usr/bin/env python3
"""
Draft 2020-12 JSON Schema structural validator, instance validator,
and protocol-spec consistency checker for MacConnect.
Uses Python 3 standard library only (no external packages required).
"""

from __future__ import annotations

import json
import re
import sys
import uuid
from pathlib import Path
from typing import Any

DRAFT_2020_12_META = "https://json-schema.org/draft/2020-12/schema"


class SchemaValidationError(Exception):
    """Raised when a JSON instance or schema fails validation."""


def load_schemas(schema_dir: Path) -> dict[str, dict[str, Any]]:
    schemas: dict[str, dict[str, Any]] = {}
    for path in sorted(schema_dir.glob("*.schema.json")):
        with path.open("r", encoding="utf-8") as fh:
            schemas[path.name] = json.load(fh)
    if not schemas:
        raise SchemaValidationError(f"No *.schema.json files found in {schema_dir}")
    return schemas


def _resolve_pointer(doc: dict[str, Any], pointer: str) -> Any:
    if pointer in ("", "#"):
        return doc
    parts = pointer.lstrip("#/").split("/")
    cur: Any = doc
    for part in parts:
        part = part.replace("~1", "/").replace("~0", "~")
        if not isinstance(cur, dict) or part not in cur:
            raise SchemaValidationError(f"Unresolvable JSON pointer '{pointer}'")
        cur = cur[part]
    return cur


def _resolve_ref(
    ref: str,
    current_doc: dict[str, Any],
    all_schemas: dict[str, dict[str, Any]],
) -> tuple[dict[str, Any], dict[str, Any]]:
    if ref.startswith("#"):
        return _resolve_pointer(current_doc, ref), current_doc
    if "#" in ref:
        file_part, ptr = ref.split("#", 1)
        target_doc = all_schemas.get(file_part)
        if target_doc is None:
            raise SchemaValidationError(f"Missing referenced schema file '{file_part}'")
        return _resolve_pointer(target_doc, "#" + ptr), target_doc
    target_doc = all_schemas.get(ref)
    if target_doc is None:
        raise SchemaValidationError(f"Missing referenced schema file '{ref}'")
    return target_doc, target_doc


def _check_schema_node(
    node: Any,
    doc: dict[str, Any],
    all_schemas: dict[str, dict[str, Any]],
    path: str,
) -> None:
    if not isinstance(node, dict):
        return
    if "$ref" in node:
        _resolve_ref(node["$ref"], doc, all_schemas)
    if "pattern" in node:
        try:
            re.compile(node["pattern"])
        except re.error as exc:
            raise SchemaValidationError(f"Invalid regex at {path}: {exc}") from exc
    for key, val in node.items():
        if isinstance(val, dict):
            _check_schema_node(val, doc, all_schemas, f"{path}.{key}")
        elif isinstance(val, list):
            for idx, item in enumerate(val):
                _check_schema_node(item, doc, all_schemas, f"{path}.{key}[{idx}]")


def check_all_schemas_structure(schemas: dict[str, dict[str, Any]]) -> list[str]:
    seen_ids: set[str] = set()
    checked: list[str] = []
    for name, doc in schemas.items():
        if doc.get("$schema") != DRAFT_2020_12_META:
            raise SchemaValidationError(f"{name}: missing or wrong $schema '{doc.get('$schema')}'")
        schema_id = doc.get("$id")
        if not isinstance(schema_id, str) or not schema_id:
            raise SchemaValidationError(f"{name}: missing $id")
        if schema_id in seen_ids:
            raise SchemaValidationError(f"{name}: duplicate $id '{schema_id}'")
        seen_ids.add(schema_id)
        _check_schema_node(doc, doc, schemas, name)
        checked.append(name)
    return checked


def _matches_type(value: Any, expected: str) -> bool:
    if expected == "object":
        return isinstance(value, dict)
    if expected == "array":
        return isinstance(value, list)
    if expected == "string":
        return isinstance(value, str)
    if expected == "boolean":
        return isinstance(value, bool)
    if expected == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if expected == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if expected == "null":
        return value is None
    raise SchemaValidationError(f"Unsupported JSON Schema type '{expected}'")


def _collect_errors(
    instance: Any,
    schema: dict[str, Any],
    doc: dict[str, Any],
    all_schemas: dict[str, dict[str, Any]],
    path: str = "$",
) -> list[str]:
    errors: list[str] = []

    if "$ref" in schema:
        target_schema, target_doc = _resolve_ref(schema["$ref"], doc, all_schemas)
        errors.extend(_collect_errors(instance, target_schema, target_doc, all_schemas, path))

    if "oneOf" in schema:
        match_count = 0
        sub_errors: list[list[str]] = []
        for branch in schema["oneOf"]:
            errs = _collect_errors(instance, branch, doc, all_schemas, path)
            if not errs:
                match_count += 1
            else:
                sub_errors.append(errs)
        if match_count != 1:
            errors.append(f"{path}: expected exactly 1 oneOf branch match, got {match_count}")

    if "anyOf" in schema:
        if not any(
            not _collect_errors(instance, branch, doc, all_schemas, path)
            for branch in schema["anyOf"]
        ):
            errors.append(f"{path}: failed anyOf")

    if "allOf" in schema:
        for branch in schema["allOf"]:
            errors.extend(_collect_errors(instance, branch, doc, all_schemas, path))

    if "if" in schema and "then" in schema:
        if not _collect_errors(instance, schema["if"], doc, all_schemas, path):
            errors.extend(_collect_errors(instance, schema["then"], doc, all_schemas, path))
        elif "else" in schema:
            errors.extend(_collect_errors(instance, schema["else"], doc, all_schemas, path))

    if "type" in schema:
        expected_types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(_matches_type(instance, t) for t in expected_types):
            errors.append(f"{path}: expected type {expected_types}, got {type(instance).__name__}")
            return errors

    if "const" in schema and instance != schema["const"]:
        errors.append(f"{path}: expected const {schema['const']!r}, got {instance!r}")

    if "enum" in schema and instance not in schema["enum"]:
        errors.append(f"{path}: value {instance!r} not in enum {schema['enum']!r}")

    if isinstance(instance, str):
        if "minLength" in schema and len(instance) < schema["minLength"]:
            errors.append(f"{path}: length {len(instance)} < minLength {schema['minLength']}")
        if "maxLength" in schema and len(instance) > schema["maxLength"]:
            errors.append(f"{path}: length {len(instance)} > maxLength {schema['maxLength']}")
        if "pattern" in schema and re.search(schema["pattern"], instance) is None:
            errors.append(f"{path}: string {instance!r} failed pattern {schema['pattern']!r}")
        if schema.get("format") == "uuid":
            try:
                parsed = uuid.UUID(instance)
                if str(parsed) != instance.lower():
                    errors.append(f"{path}: invalid UUID format {instance!r}")
            except ValueError:
                errors.append(f"{path}: invalid UUID format {instance!r}")

    if isinstance(instance, (int, float)) and not isinstance(instance, bool):
        if "minimum" in schema and instance < schema["minimum"]:
            errors.append(f"{path}: {instance} < minimum {schema['minimum']}")
        if "maximum" in schema and instance > schema["maximum"]:
            errors.append(f"{path}: {instance} > maximum {schema['maximum']}")

    if isinstance(instance, list):
        if "minItems" in schema and len(instance) < schema["minItems"]:
            errors.append(f"{path}: {len(instance)} < minItems {schema['minItems']}")
        if "maxItems" in schema and len(instance) > schema["maxItems"]:
            errors.append(f"{path}: {len(instance)} > maxItems {schema['maxItems']}")
        if "items" in schema:
            for idx, item in enumerate(instance):
                errors.extend(
                    _collect_errors(item, schema["items"], doc, all_schemas, f"{path}[{idx}]")
                )

    if isinstance(instance, dict):
        for req in schema.get("required", []):
            if req not in instance:
                errors.append(f"{path}: missing required property '{req}'")
        props = schema.get("properties", {})
        add_props = schema.get("additionalProperties", True)
        for key, val in instance.items():
            if key in props:
                errors.extend(
                    _collect_errors(val, props[key], doc, all_schemas, f"{path}.{key}")
                )
            elif add_props is False:
                errors.append(f"{path}: unexpected additional property '{key}'")
            elif isinstance(add_props, dict):
                errors.extend(
                    _collect_errors(val, add_props, doc, all_schemas, f"{path}.{key}")
                )

    return errors


def validate_instance(
    instance: Any,
    schema_name: str,
    schemas: dict[str, dict[str, Any]],
) -> None:
    doc = schemas[schema_name]
    errors = _collect_errors(instance, doc, doc, schemas)
    if errors:
        raise SchemaValidationError(f"{schema_name}: " + "; ".join(errors))


def check_protocol_doc_consistency(
    protocol_path: Path,
    schemas: dict[str, dict[str, Any]],
) -> tuple[set[str], set[str]]:
    text = protocol_path.read_text(encoding="utf-8")

    envelope_types = set(schemas["envelope.schema.json"]["properties"]["type"]["enum"])
    doc_types = set(re.findall(r"^\|\s*`([a-z]+\.[a-z_]+)`\s*\|", text, flags=re.MULTILINE))
    if envelope_types != doc_types:
        missing_in_doc = sorted(envelope_types - doc_types)
        missing_in_schema = sorted(doc_types - envelope_types)
        raise SchemaValidationError(
            f"Message type mismatch: missing_in_doc={missing_in_doc}, missing_in_schema={missing_in_schema}"
        )

    error_codes = set(schemas["error.schema.json"]["properties"]["code"]["enum"])
    doc_errors = set(re.findall(r"^\|\s*`(ERR_[A-Z_]+)`\s*\|", text, flags=re.MULTILINE))
    if error_codes != doc_errors:
        missing_in_doc = sorted(error_codes - doc_errors)
        missing_in_schema = sorted(doc_errors - error_codes)
        raise SchemaValidationError(
            f"Error code mismatch: missing_in_doc={missing_in_doc}, missing_in_schema={missing_in_schema}"
        )

    return envelope_types, error_codes


def main() -> int:
    repo_root = Path(__file__).resolve().parents[1]
    schemas = load_schemas(repo_root / "shared" / "schemas")
    checked = check_all_schemas_structure(schemas)
    types, errors = check_protocol_doc_consistency(
        repo_root / "shared" / "protocol" / "protocol-spec-v1.md", schemas
    )
    print(f"Validated {len(checked)} Draft 2020-12 schemas: {', '.join(checked)}")
    print(f"Protocol spec consistency OK: {len(types)} message types, {len(errors)} error codes")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except SchemaValidationError as exc:
        print(f"VALIDATION FAILED: {exc}", file=sys.stderr)
        raise SystemExit(1)
