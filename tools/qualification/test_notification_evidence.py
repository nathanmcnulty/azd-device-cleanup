import json
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch

from notification_evidence import NotificationEvidence, ROUTES


class NotificationEvidenceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name) / "run"
        self.evidence = NotificationEvidence(self.directory, "a" * 40, "c" * 64)
        self.receipt = self.directory / "notification-evidence.json"

    def cases(self):
        return json.loads(self.receipt.read_text())["cases"]

    @unittest.skipUnless(os.name == "posix", "POSIX directory sync")
    def test_checkpoint_syncs_file_then_renamed_entry_and_new_directory(self):
        directory = self.directory.parent / "ordered"
        receipt = directory / "notification-evidence.json"
        events = []
        fsync = os.fsync
        directory_inode = self.directory.parent.stat().st_ino

        def record_sync(fd):
            info = os.fstat(fd)
            if stat.S_ISDIR(info.st_mode):
                self.assertTrue(receipt.is_file(), "directory sync must follow replacement")
                events.append("parent" if info.st_ino == directory_inode else "checkpoint")
            else:
                events.append("file")
            fsync(fd)

        with patch("notification_evidence.os.fsync", side_effect=record_sync):
            evidence = NotificationEvidence(directory, "a" * 40, "c" * 64)
            self.assertEqual(events, ["file", "checkpoint", "parent"])
            events.clear()
            with evidence.case():
                pass
            self.assertEqual(events, ["file", "checkpoint", "file", "checkpoint"])

    def test_partial_child_failure_preserves_declarations_and_first_child(self):
        with self.assertRaisesRegex(RuntimeError, "private callback"):
            with self.evidence.case() as case:
                case.stage("RequiredOutputQualification")
                case.observe_outputs({
                    "emailRouteStatus": {"type": "String", "error": "private callback"},
                    "envelopeRouteStatus": {"type": "String", "value": "Failed"},
                    "teamsRouteStatus": {"type": "String"},
                    "private device name": {"value": "private recipient"},
                })
                case.observe_child("envelopeRouteStatus", "Failed")
                raise RuntimeError("private callback")

        record, = self.cases()
        self.assertEqual(record["outcome"], "Failed")
        self.assertEqual(record["stage"], "RequiredOutputQualification")
        self.assertEqual([row["output"] for row in record["outputs"]], [key for key, _ in ROUTES])
        envelope, teams, email = record["outputs"]
        self.assertTrue(envelope["matchesChild"])
        self.assertTrue(teams["hasStringType"])
        self.assertFalse(teams["hasValue"])
        self.assertIsNone(teams["matchesChild"])
        self.assertTrue(email["hasError"])
        self.assertNotIn("private", self.receipt.read_text())

    def test_failure_in_later_stage_keeps_completed_case_and_current_observations(self):
        for stage in ("ReceiverProjections", "ProtectedHistory"):
            with self.subTest(stage=stage):
                with self.assertRaises(ValueError):
                    with self.evidence.case() as case:
                        case.stage("RequiredOutputQualification")
                        case.observe_outputs({
                            "emailRouteStatus": {"type": "String", "value": "private URL"},
                        })
                        case.observe_child("emailRouteStatus", "private URL")
                        case.stage("ReceiverProjections")
                        if stage == "ProtectedHistory":
                            case.stage(stage)
                        raise ValueError("private receiver response")
                record = self.cases()[-1]
                self.assertEqual(record["stage"], stage)
                self.assertEqual(record["outcome"], "Failed")
                self.assertEqual(len(record["outputs"]), 3)
                self.assertIsNone(record["outputs"][2]["valueStatus"])
                self.assertIsNone(record["outputs"][2]["childStatus"])
                self.assertFalse(record["outputs"][2]["matchesChild"])
        self.assertEqual([record["ordinal"] for record in self.cases()], [1, 2])
        self.assertNotIn("private", self.receipt.read_text())

    def test_interrupted_case_and_completed_case_keep_distinct_outcomes(self):
        with self.evidence.case():
            pass
        with self.assertRaises(KeyboardInterrupt):
            with self.evidence.case():
                raise KeyboardInterrupt
        self.assertEqual([record["outcome"] for record in self.cases()], ["Completed", "Interrupted"])

    def test_failed_replacement_keeps_previous_checkpoint_and_original_failure(self):
        with self.assertRaisesRegex(OSError, "disk failure"):
            with self.evidence.case() as case:
                initial = self.receipt.read_bytes()
                with patch.object(Path, "replace", side_effect=OSError("disk failure")):
                    with self.assertRaises(OSError) as checkpoint:
                        case.stage("RequiredOutputQualification")
                    self.assertEqual(self.receipt.read_bytes(), initial)
                    self.assertEqual(list(self.directory.iterdir()), [self.receipt])
                    raise checkpoint.exception

    def test_cannot_skip_output_qualification(self):
        with self.assertRaisesRegex(ValueError, "stage order"):
            with self.evidence.case() as case:
                case.stage("ReceiverProjections")
        record, = self.cases()
        self.assertEqual((record["stage"], record["outcome"]), ("Invocation", "Failed"))

    def test_cannot_leave_output_stage_before_checkpointing_declarations(self):
        with self.assertRaisesRegex(ValueError, "checkpoint outputs"):
            with self.evidence.case() as case:
                case.stage("RequiredOutputQualification")
                case.stage("ReceiverProjections")
        record, = self.cases()
        self.assertEqual((record["stage"], record["outcome"]), ("RequiredOutputQualification", "Failed"))

    def test_cannot_overwrite_later_failure_stage_with_regressed_stage(self):
        with self.assertRaisesRegex(ValueError, "stage order"):
            with self.evidence.case() as case:
                case.stage("RequiredOutputQualification")
                case.observe_outputs({})
                case.stage("ReceiverProjections")
                case.stage("ProtectedHistory")
                case.stage("RequiredOutputQualification")
        record, = self.cases()
        self.assertEqual((record["stage"], record["outcome"]), ("ProtectedHistory", "Failed"))
        self.assertEqual(len(record["outputs"]), 3)

    def test_active_checkpoint_is_visible_before_the_case_exits(self):
        with self.evidence.case() as case:
            case.stage("RequiredOutputQualification")
            case.observe_outputs({})
            record, = self.cases()
            self.assertEqual(record["outcome"], "InProgress")
            self.assertEqual(len(record["outputs"]), 3)
            self.assertFalse(any(row["entryPresent"] for row in record["outputs"]))

    def test_receipt_binds_revision_and_case_plan(self):
        document = json.loads(self.receipt.read_text())
        self.assertEqual(document["sourceRevision"], "a" * 40)
        self.assertEqual(document["casePlanSha256"], "c" * 64)
        with self.assertRaises(ValueError):
            NotificationEvidence(self.directory.parent / "invalid", "a" * 40, "private plan")
        self.assertFalse((self.directory.parent / "invalid").exists())

    def test_existing_receipt_directory_is_refused(self):
        initial = self.receipt.read_bytes()
        with self.assertRaises(FileExistsError):
            NotificationEvidence(self.directory, "b" * 40, "d" * 64)
        self.assertEqual(self.receipt.read_bytes(), initial)
