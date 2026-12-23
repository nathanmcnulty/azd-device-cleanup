"""Verify required output pairs from a synthetic recorder checkpoint, offline."""

import hashlib
import json
import re

from notification_evidence import ROUTES, STATUSES


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON member")
        result[key] = value
    return result


def _reject_constant(_):
    raise ValueError("Invalid JSON number")


def _decode(data, label):
    try:
        return json.loads(
            data.decode("utf-8"), object_pairs_hook=_unique_object, parse_constant=_reject_constant
        )
    except (UnicodeError, ValueError, RecursionError):
        raise ValueError(f"Invalid {label} JSON") from None


def verify_required_pairs(checkpoint_bytes: bytes, plan_bytes: bytes, source_revision: str) -> int:
    """Return the complete pair count, or raise ValueError. No I/O or service claims.

    The reviewed plan is a JSON array of accepted cases. Each case is an array
    of three expected statuses in ROUTES order. Pass exact plan bytes and the
    independently selected source revision alongside the durable checkpoint.
    """
    if not re.fullmatch(r"[0-9a-f]{40}", source_revision):
        raise ValueError("Expected the exact source commit")
    plan = _decode(plan_bytes, "case plan")
    if not isinstance(plan, list) or not plan or any(
        not isinstance(case, list) or len(case) != len(ROUTES)
        or any(type(status) is not str or status not in STATUSES for status in case)
        for case in plan
    ):
        raise ValueError("Expected ordered cases containing three route statuses")

    checkpoint = _decode(checkpoint_bytes, "checkpoint")
    if (not isinstance(checkpoint, dict)
            or type(checkpoint.get("schemaVersion")) is not int
            or checkpoint["schemaVersion"] != 1
            or checkpoint.get("sourceRevision") != source_revision
            or checkpoint.get("casePlanSha256") != hashlib.sha256(plan_bytes).hexdigest()):
        raise ValueError("Checkpoint source, schema, or plan binding mismatch")
    cases = checkpoint.get("cases")
    if not isinstance(cases, list) or len(cases) != len(plan):
        raise ValueError("Checkpoint does not contain the complete case set")

    for ordinal, (case, expected) in enumerate(zip(cases, plan), 1):
        if (not isinstance(case, dict)
                or type(case.get("ordinal")) is not int
                or case["ordinal"] != ordinal
                or case.get("outcome") != "Completed"
                or case.get("stage") != "ProtectedHistory"):
            raise ValueError(f"Case {ordinal} is out of order or incomplete")
        rows = case.get("outputs")
        if not isinstance(rows, list) or len(rows) != len(ROUTES):
            raise ValueError(f"Case {ordinal} does not contain the complete pair set")
        for (output, action), row, status in zip(ROUTES, rows, expected):
            if (not isinstance(row, dict)
                    or row.get("output") != output or row.get("action") != action
                    or any(row.get(flag) is not True for flag in
                           ("entryPresent", "hasStringType", "hasValue", "childRead", "matchesChild"))
                    or row.get("hasError") is not False
                    or row.get("valueStatus") != status or row.get("childStatus") != status):
                raise ValueError(f"Case {ordinal} has an unqualified {output} pair")
    return len(plan) * len(ROUTES)
