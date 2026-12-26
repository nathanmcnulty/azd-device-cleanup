import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from notification_evidence import NotificationEvidence, ROUTES
from verify_notification_evidence import verify_required_pairs


REVISION = "a" * 40
PLAN = [
    ["Succeeded", "Succeeded", "Succeeded"],
    ["Failed", "Failed", "Failed"],
    ["Skipped", "Skipped", "Skipped"],
    ["Failed", "Succeeded", "Skipped"],
    ["Skipped", "Failed", "Succeeded"],
    ["Succeeded", "Skipped", "Failed"],
    ["Skipped", "Succeeded", "Skipped"],
    ["Skipped", "Skipped", "Succeeded"],
]


class VerifyRequiredPairsTests(unittest.TestCase):
    def record(self, variant=None):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.plan = json.dumps(PLAN).encode()
        recorder = NotificationEvidence(
            Path(scratch.name) / "evidence", REVISION, hashlib.sha256(self.plan).hexdigest()
        )
        for ordinal, statuses in enumerate(PLAN, 1):
            with recorder.case() as case:
                case.stage("RequiredOutputQualification")
                outputs = {
                    key: {"type": "String", "value": status}
                    for (key, _), status in zip(ROUTES, statuses)
                }
                first_output = ROUTES[0][0]
                if ordinal == 1 and variant == "error":
                    outputs[first_output]["error"] = {}
                if ordinal == 1 and variant == "missing":
                    del outputs[first_output]["value"]
                case.observe_outputs(outputs)
                for (key, _), status in zip(ROUTES, statuses):
                    if ordinal != 1 or variant != "partial" or key == first_output:
                        case.observe_child(key, status)
                case.stage("ReceiverProjections")
                case.stage("ProtectedHistory")
        self.checkpoint = (recorder.directory / "notification-evidence.json").read_bytes()

    def test_exact_recorder_checkpoint_qualifies_all_pairs(self):
        self.record()
        self.assertEqual(verify_required_pairs(self.checkpoint, self.plan, REVISION), 24)

    def test_normal_context_exit_does_not_clear_bad_pairs(self):
        for variant in ("error", "missing", "partial"):
            with self.subTest(variant=variant):
                self.record(variant)
                self.assertEqual(json.loads(self.checkpoint)["cases"][0]["outcome"], "Completed")
                with self.assertRaisesRegex(ValueError, "unqualified"):
                    verify_required_pairs(self.checkpoint, self.plan, REVISION)

    def test_changed_source_or_plan_and_duplicate_members_fail(self):
        self.record()
        for checkpoint, plan, revision in (
            (self.checkpoint, self.plan, "b" * 40),
            (self.checkpoint, self.plan + b" ", REVISION),
            (self.checkpoint.replace(b'"schemaVersion": 1', b'"schemaVersion": 2, "schemaVersion": 1'),
             self.plan, REVISION),
        ):
            with self.subTest(checkpoint_changed=checkpoint != self.checkpoint,
                              plan_changed=plan != self.plan, revision=revision):
                with self.assertRaises(ValueError):
                    verify_required_pairs(checkpoint, plan, revision)

    def test_rejects_invalid_json_constants_even_in_an_ignored_field(self):
        self.record()
        for constant in (b"NaN", b"Infinity", b"-Infinity"):
            checkpoint = b'{"extra":' + constant + b',' + self.checkpoint[1:]
            with self.subTest(constant=constant), self.assertRaisesRegex(ValueError, "Invalid checkpoint JSON"):
                verify_required_pairs(checkpoint, self.plan, REVISION)

    def test_rejects_missing_duplicate_or_reordered_cases_and_pairs(self):
        self.record()
        for mutation in (
            lambda cases: cases.pop(),
            lambda cases: cases.__setitem__(1, cases[0]),
            lambda cases: cases.reverse(),
            lambda cases: cases[0]["outputs"].pop(),
            lambda cases: cases[0]["outputs"].__setitem__(1, cases[0]["outputs"][0]),
            lambda cases: cases[0]["outputs"].reverse(),
        ):
            with self.subTest(mutation=mutation):
                document = json.loads(self.checkpoint)
                mutation(document["cases"])
                with self.assertRaises(ValueError):
                    verify_required_pairs(json.dumps(document).encode(), self.plan, REVISION)

    def test_matching_child_and_output_must_agree_with_plan(self):
        self.record()
        document = json.loads(self.checkpoint)
        row = document["cases"][0]["outputs"][0]
        for change in (
            {"childStatus": "Failed", "valueStatus": "Failed"},
            {"hasError": 0},
            {"childRead": 1},
        ):
            altered = copy.deepcopy(document)
            altered["cases"][0]["outputs"][0].update(change)
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "unqualified"):
                verify_required_pairs(json.dumps(altered).encode(), self.plan, REVISION)
        self.assertTrue(row["matchesChild"])

    def test_refuses_early_or_failed_terminal_state_and_empty_plan(self):
        self.record()
        for field, value in (("stage", "ReceiverProjections"), ("outcome", "Failed")):
            document = json.loads(self.checkpoint)
            document["cases"][0][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "incomplete"):
                verify_required_pairs(json.dumps(document).encode(), self.plan, REVISION)
        for plan in (b"[]", b"[[null,null,null]]", b"[[]]", b'[[1,2,3]]'):
            with self.subTest(plan=plan), self.assertRaisesRegex(ValueError, "ordered cases"):
                verify_required_pairs(self.checkpoint, plan, REVISION)
