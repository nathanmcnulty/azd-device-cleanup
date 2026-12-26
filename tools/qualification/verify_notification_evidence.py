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


class RequiredOutputsIncomplete(ValueError):
    """The required output pairs or their readbacks are missing or invalid."""


class DownstreamFailure(ValueError):
    """All recorded pairs checked out, but a later stage failed."""


def _load_evidence(checkpoint_bytes, plan_bytes, source_revision):
    if type(source_revision) is not str or not re.fullmatch(r"[0-9a-f]{40}", source_revision):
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
    return plan, checkpoint


def _verify_outputs(ordinal, case, expected):
    rows = case.get("outputs")
    if not isinstance(rows, list) or len(rows) != len(ROUTES):
        raise RequiredOutputsIncomplete(f"Case {ordinal} does not contain the complete pair set")
    for (output, action), row, status in zip(ROUTES, rows, expected):
        if (not isinstance(row, dict)
                or row.get("output") != output or row.get("action") != action
                or any(row.get(flag) is not True for flag in
                       ("entryPresent", "hasStringType", "hasValue", "childRead", "matchesChild"))
                or row.get("hasError") is not False
                or row.get("valueStatus") != status or row.get("childStatus") != status):
            raise RequiredOutputsIncomplete(f"Case {ordinal} has an unqualified {output} pair")


def verify_required_pairs(checkpoint_bytes: bytes, plan_bytes: bytes, source_revision: str) -> int:
    """Return the complete pair count, or raise ValueError. No I/O or service claims.

    The reviewed plan is a JSON array of accepted cases. Each case is an array
    of three expected statuses in ROUTES order. Pass exact plan bytes and the
    independently selected source revision alongside the durable checkpoint.
    """
    plan, checkpoint = _load_evidence(checkpoint_bytes, plan_bytes, source_revision)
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
        _verify_outputs(ordinal, case, expected)
    return len(plan) * len(ROUTES)


# Exact bytes of the proposed replacement plan. This pin does not grant approval.
CURRENT_PLAN_SHA256 = "63fd1316254f3541a23c39f2fd23ee1cbf2182f3f290003c2e35d2907f4249a1"
CASE_NAMES = (
    "all-success", "all-failure", "all-skipped",
    "mixed-envelope-failed", "mixed-teams-failed", "mixed-email-failed",
    "teams-only", "email-only",
)


_ROW_FIELDS = {
    "output", "action", "entryPresent", "hasStringType", "hasValue", "hasError",
    "valueStatus", "childRead", "childStatus", "matchesChild",
}


def _verify_readback(ordinal, readback, run, expected):
    name = CASE_NAMES[ordinal - 1]
    if (not isinstance(readback, dict) or set(readback) != {"name", "evaluated", "children"}
            or readback["name"] != name):
        raise RequiredOutputsIncomplete(f"Case {ordinal} missing or out of order")

    # One evaluated map read and three independently identified child reads.
    evaluated = readback["evaluated"]
    children = readback["children"]
    if (not isinstance(evaluated, dict) or set(evaluated) != {"runSha256", "outputs"}
            or evaluated["runSha256"] != run
            or not isinstance(evaluated["outputs"], dict)
            or set(evaluated["outputs"]) != {output for output, _ in ROUTES}
            or not isinstance(children, list) or len(children) != len(ROUTES)):
        raise RequiredOutputsIncomplete(f"Case {ordinal} missing or mismatched run observations")
    for (output, action), status, child in zip(ROUTES, expected, children):
        if evaluated["outputs"][output] != {"type": "String", "value": status}:
            raise RequiredOutputsIncomplete(f"Case {ordinal} invalid evaluated {output}")
        if child != {"action": action, "runSha256": run, "status": status}:
            raise RequiredOutputsIncomplete(f"Case {ordinal} invalid child read for {action}")


def verify_current_matrix(checkpoint_bytes: bytes, plan_bytes: bytes, readback_bytes: bytes,
                          *, source_revision: str, approved_plan_sha256: str,
                          expected_runs: dict[str, str]) -> int:
    """Check consistency against independent source, plan and named run pins.

    Only the entire completed matrix can return a count. An aborted prefix can
    explain a downstream failure without supplying identities for unrun cases.
    No I/O, provider authentication, approval or delivery claims.
    """
    if (approved_plan_sha256 != CURRENT_PLAN_SHA256
            or hashlib.sha256(plan_bytes).hexdigest() != approved_plan_sha256):
        raise ValueError("Expected the exact current case plan and independent digest")
    plan, checkpoint = _load_evidence(checkpoint_bytes, plan_bytes, source_revision)
    cases = checkpoint.get("cases")
    if set(checkpoint) != {"schemaVersion", "sourceRevision", "casePlanSha256", "cases"}:
        raise ValueError("Unexpected checkpoint fields")
    if (len(plan) != len(CASE_NAMES) or not isinstance(cases, list)
            or not 0 < len(cases) <= len(plan)):
        raise RequiredOutputsIncomplete("Missing or unexpected cases")

    observed = _decode(readback_bytes, "run readback")
    if (not isinstance(observed, dict)
            or set(observed) != {"schemaVersion", "sourceRevision", "casePlanSha256",
                                 "checkpointSha256", "cases"}
            or type(observed["schemaVersion"]) is not int or observed["schemaVersion"] != 1
            or observed["sourceRevision"] != source_revision
            or observed["casePlanSha256"] != approved_plan_sha256
            or observed["checkpointSha256"] != hashlib.sha256(checkpoint_bytes).hexdigest()):
        raise ValueError("Run readback schema or binding mismatch")
    reads = observed["cases"]
    names = CASE_NAMES[:len(cases)]
    if not isinstance(reads, list) or len(reads) != len(cases):
        raise RequiredOutputsIncomplete("Missing or unexpected case readbacks")
    if (not isinstance(expected_runs, dict) or set(expected_runs) != set(names)
            or any(type(run) is not str or not re.fullmatch(r"[0-9a-f]{64}", run)
                   for run in expected_runs.values())
            or len(set(expected_runs.values())) != len(names)):
        raise ValueError("Expected a distinct provider run digest per recorded case")

    # Check every recorded pair before attributing failure to a downstream stage.
    for ordinal, (case, read, name, expected) in enumerate(zip(cases, reads, names, plan), 1):
        if (not isinstance(case, dict) or type(case.get("ordinal")) is not int
                or case["ordinal"] != ordinal):
            raise RequiredOutputsIncomplete(f"Case {ordinal} missing or out of order")
        _verify_outputs(ordinal, case, expected)
        if (set(case) != {"ordinal", "outcome", "stage", "outputs"}
                or any(set(row) != _ROW_FIELDS for row in case["outputs"])):
            raise RequiredOutputsIncomplete(f"Case {ordinal} unexpected checkpoint fields")
        _verify_readback(ordinal, read, expected_runs[name], expected)

    for ordinal, case in enumerate(cases, 1):
        stage, outcome = case.get("stage"), case.get("outcome")
        if stage in ("ReceiverProjections", "ProtectedHistory") and outcome == "Failed":
            raise DownstreamFailure(f"Case {ordinal} failed at {stage}")
        if stage != "ProtectedHistory" or outcome != "Completed":
            raise ValueError(f"Case {ordinal} incomplete")
    if len(cases) != len(plan):
        raise RequiredOutputsIncomplete("Missing remaining cases")
    return len(plan) * len(ROUTES)
