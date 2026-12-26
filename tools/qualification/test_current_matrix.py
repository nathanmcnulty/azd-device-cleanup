"""Synthetic fixtures only. No captured provider identifiers or observations."""

from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import tempfile
import unittest

from notification_evidence import NotificationEvidence, ROUTES
from test_verify_notification_evidence import PLAN, REVISION
from verify_notification_evidence import (
    DownstreamFailure, RequiredOutputsIncomplete, verify_current_matrix,
)


def encode(value):
    return (json.dumps(value, indent=2) + "\n").encode()


PLAN_BYTES = encode(PLAN)
DIGEST = sha256(PLAN_BYTES).hexdigest()
NAMES = (
    "all-success", "all-failure", "all-skipped",
    "mixed-envelope-failed", "mixed-teams-failed", "mixed-email-failed",
    "teams-only", "email-only",
)
RUNS = {name: sha256(f"synthetic-run-{i}".encode()).hexdigest()
        for i, name in enumerate(NAMES, 1)}


class SyntheticFailure(Exception):
    pass


def fixture(directory, fail_stage=None):
    recorder = NotificationEvidence(directory, REVISION, DIGEST)
    reads = []
    for name, statuses in zip(NAMES, PLAN):
        run = RUNS[name]
        outputs = {key: {"type": "String", "value": status}
                   for (key, _), status in zip(ROUTES, statuses)}
        children = [{"action": action, "status": status, "runSha256": run}
                    for (_, action), status in zip(ROUTES, statuses)]
        reads.append({"name": name, "evaluated": {"runSha256": run, "outputs": outputs},
                      "children": children})
        try:
            with recorder.case() as case:
                case.stage("RequiredOutputQualification")
                case.observe_outputs(outputs)
                for (output, _), child in zip(ROUTES, children):
                    case.observe_child(output, child["status"])
                for stage in ("ReceiverProjections", "ProtectedHistory"):
                    case.stage(stage)
                    if stage == fail_stage and name == "all-skipped":
                        raise SyntheticFailure
        except SyntheticFailure:
            break
    checkpoint = (directory / "notification-evidence.json").read_bytes()
    return checkpoint, {
        "schemaVersion": 1, "sourceRevision": REVISION, "casePlanSha256": DIGEST,
        "checkpointSha256": sha256(checkpoint).hexdigest(), "cases": reads,
    }


def check(checkpoint, readback, runs=RUNS, plan=PLAN_BYTES, digest=DIGEST, revision=REVISION):
    return verify_current_matrix(checkpoint, plan, readback, source_revision=revision,
                                 approved_plan_sha256=digest, expected_runs=runs)


class CurrentMatrixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as temp:
            cls.checkpoint, cls.readback = fixture(Path(temp) / "complete")

    def test_exact_synthetic_matrix(self):
        self.assertEqual(check(self.checkpoint, encode(self.readback)), 24)

    def test_independent_pins_and_exact_checkpoint_bytes(self):
        reads = encode(self.readback)
        for changes in ({"revision": "b" * 40}, {"digest": "0" * 64},
                        {"runs": {}}, {"runs": {**RUNS, "extra": "1" * 64}},
                        {"runs": {**RUNS, NAMES[0]: RUNS[NAMES[1]]}},
                        {"runs": {**RUNS, NAMES[0]: "private"}},
                        {"runs": {**RUNS, NAMES[0]: "1" * 64}}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                check(self.checkpoint, reads, **changes)
        with self.assertRaises(ValueError):
            check(self.checkpoint + b" ", reads)

    def test_even_internally_rebound_subsets_reorders_and_byte_changes_fail(self):
        for order in ([0], list(reversed(range(8))), list(range(8))):
            plan = encode([PLAN[i] for i in order]) + b" "
            digest = sha256(plan).hexdigest()
            document = json.loads(self.checkpoint)
            document["cases"] = [dict(document["cases"][i], ordinal=n)
                                 for n, i in enumerate(order, 1)]
            checkpoint = encode(dict(document, casePlanSha256=digest))
            reads = dict(self.readback, checkpointSha256=sha256(checkpoint).hexdigest(),
                         casePlanSha256=digest, cases=[self.readback["cases"][i] for i in order])
            with self.subTest(order=order), self.assertRaisesRegex(ValueError, "current case plan"):
                check(checkpoint, encode(reads), {NAMES[i]: RUNS[NAMES[i]] for i in order},
                      plan, digest)

    def test_readback_schema_duplicates_and_binding(self):
        reads = encode(self.readback)
        for data in (b"null", reads.replace(b'"children":', b'"children": [], "children":', 1),
                     reads.replace(b'"schemaVersion": 1', b'"schemaVersion": NaN'),
                     encode(dict(self.readback, schemaVersion=True)),
                     encode(dict(self.readback, sourceRevision="b" * 40)),
                     encode(dict(self.readback, casePlanSha256="1" * 64)),
                     encode(dict(self.readback, extra="private"))):
            with self.assertRaises(ValueError) as caught:
                check(self.checkpoint, data)
            self.assertNotIn("private", str(caught.exception))

    def test_every_map_and_every_child_must_match_the_independent_run(self):
        for index in range(8):
            for field in range(4):
                reads = deepcopy(self.readback)
                case = reads["cases"][index]
                entry = case["evaluated"] if field == 0 else case["children"][field - 1]
                entry["runSha256"] = RUNS[NAMES[(index + 1) % 8]]
                with self.subTest(index=index, field=field), self.assertRaises(RequiredOutputsIncomplete):
                    check(self.checkpoint, encode(reads))

    def test_skipped_requires_exact_child_and_actual_evaluated_entry(self):
        for change in (
            lambda c: c["children"].pop(),
            lambda c: c["children"].reverse(),
            lambda c: c["children"][0].pop("runSha256"),
            lambda c: c["children"][0].pop("status"),
            lambda c: c["children"][0].update(status="Succeeded"),
            lambda c: c["children"][0].update(action="Post_teams"),
            lambda c: c["evaluated"]["outputs"].pop("teamsRouteStatus"),
            lambda c: c["evaluated"]["outputs"]["teamsRouteStatus"].update(error={}),
            lambda c: c["evaluated"]["outputs"]["teamsRouteStatus"].pop("value"),
            lambda c: c.update(Record_route_diagnostics=c.pop("evaluated")),
            lambda c: c.update(name="all-success"),
        ):
            reads = deepcopy(self.readback)
            change(reads["cases"][2])
            with self.subTest(change=change), self.assertRaises(RequiredOutputsIncomplete):
                check(self.checkpoint, encode(reads))

    def test_aborted_prefix_preserves_downstream_failure_only_with_complete_reads(self):
        for stage in ("ReceiverProjections", "ProtectedHistory"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as temp:
                checkpoint, reads = fixture(Path(temp) / "aborted", stage)
                pins = {name: RUNS[name] for name in NAMES[:3]}
                with self.assertRaisesRegex(DownstreamFailure, f"Case 3 failed at {stage}"):
                    check(checkpoint, encode(reads), pins)
                reads["cases"][-1]["children"].pop()
                with self.assertRaises(RequiredOutputsIncomplete):
                    check(checkpoint, encode(reads), pins)

    def test_missing_checkpoint_pairs_take_precedence_over_later_failure(self):
        document = json.loads(self.checkpoint)
        document["cases"][0]["outcome"] = "Failed"
        document["cases"][2]["outputs"][1]["childRead"] = False
        checkpoint = encode(document)
        reads = dict(self.readback, checkpointSha256=sha256(checkpoint).hexdigest())
        with self.assertRaisesRegex(RequiredOutputsIncomplete, "Case 3"):
            check(checkpoint, encode(reads))

    def test_conflicting_extra_checkpoint_fields_are_rejected(self):
        for change in (
            lambda d: d.update(runSha256="private"),
            lambda d: d["cases"][0].update(runSha256=RUNS[NAMES[1]]),
            lambda d: d["cases"][0]["outputs"][0].update(error="private"),
        ):
            document = json.loads(self.checkpoint)
            change(document)
            checkpoint = encode(document)
            reads = dict(self.readback, checkpointSha256=sha256(checkpoint).hexdigest())
            with self.assertRaises(ValueError) as caught:
                check(checkpoint, encode(reads))
            self.assertNotIn("private", str(caught.exception))

    def test_full_matrix_with_downstream_failure_cannot_return_a_count(self):
        document = json.loads(self.checkpoint)
        document["cases"][-1]["outcome"] = "Failed"
        checkpoint = encode(document)
        reads = dict(self.readback, checkpointSha256=sha256(checkpoint).hexdigest())
        with self.assertRaisesRegex(DownstreamFailure, "Case 8 failed at ProtectedHistory"):
            check(checkpoint, encode(reads))

    def test_no_success_for_prefix_or_unfinished_case(self):
        for outcome in ("Completed", "InProgress", "Interrupted"):
            document = json.loads(self.checkpoint)
            count = 7 if outcome == "Completed" else 8
            document["cases"] = document["cases"][:count]
            document["cases"][-1]["outcome"] = outcome
            checkpoint = encode(document)
            reads = dict(self.readback, checkpointSha256=sha256(checkpoint).hexdigest(),
                         cases=self.readback["cases"][:count])
            with self.subTest(outcome=outcome), self.assertRaises(ValueError) as caught:
                check(checkpoint, encode(reads), {name: RUNS[name] for name in NAMES[:count]})
            self.assertNotIsInstance(caught.exception, DownstreamFailure)
