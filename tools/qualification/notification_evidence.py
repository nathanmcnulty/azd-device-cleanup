"""Persist status-only evidence from a synthetic notification qualification run."""

from collections.abc import Mapping
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import tempfile


# Keep declaration order explicit. JSON object key order from ARM is immaterial.
ROUTES = (
    ("envelopeRouteStatus", "Post_notification"),
    ("teamsRouteStatus", "Post_teams"),
    ("emailRouteStatus", "Post_email"),
)
STATUSES = ("Succeeded", "Failed", "Skipped", "TimedOut", "Cancelled", "Aborted")
STAGES = (
    "Invocation",
    "RequiredOutputQualification",
    "ReceiverProjections",
    "ProtectedHistory",
)


def _status(value):
    return value if type(value) is str and value in STATUSES else None


def _sync_directory(directory):
    # POSIX rename publishes the entry atomically, but the directory update
    # needs its own sync to survive an abrupt shutdown.
    if os.name != "posix":
        return
    descriptor = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


class NotificationEvidence:
    """Record serial cases in a new private directory owned by this probe."""

    def __init__(self, directory, revision, case_plan_sha256):
        if not re.fullmatch(r"[0-9a-f]{40}", revision):
            raise ValueError("Expected the exact source commit")
        if not re.fullmatch(r"[0-9a-f]{64}", case_plan_sha256):
            raise ValueError("Expected the digest of the ordered synthetic case plan")
        self.directory = Path(directory)
        self.directory.mkdir(mode=0o700)
        self.document = {
            "schemaVersion": 1,
            "sourceRevision": revision,
            "casePlanSha256": case_plan_sha256,
            "cases": [],
        }
        self.active = None
        self._save()
        _sync_directory(self.directory.parent)

    def _save(self):
        # Replace only after the complete checkpoint is flushed. Then sync the
        # directory entry before reporting that the checkpoint was saved.
        descriptor, file_name = tempfile.mkstemp(dir=self.directory)
        temporary = Path(file_name)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
                json.dump(self.document, stream, indent=2)
                stream.write("\n")
                stream.flush()
                os.fsync(stream.fileno())
            temporary.replace(self.directory / "notification-evidence.json")
            _sync_directory(self.directory)
        finally:
            temporary.unlink(missing_ok=True)

    @contextmanager
    def case(self):
        if self.active is not None:
            raise RuntimeError("A qualification case is already active")
        cases = self.document["cases"]
        record = {
            "ordinal": len(cases) + 1,
            "outcome": "InProgress",
            "stage": STAGES[0],
            "outputs": [],
        }
        self.active = record
        cases.append(record)
        try:
            self._save()
            yield self
        except BaseException as failure:
            record["outcome"] = "Interrupted" if isinstance(
                failure, (KeyboardInterrupt, SystemExit)
            ) else "Failed"
            try:
                self._save()
            except OSError:
                failure.add_note("Notification evidence checkpoint could not be written")
            raise
        else:
            record["outcome"] = "Completed"
            self._save()
        finally:
            self.active = None

    def stage(self, stage):
        if self.active is None or stage not in STAGES:
            raise ValueError("Expected a recognized stage for an active case")
        current = STAGES.index(self.active["stage"])
        advance = STAGES.index(stage) - current
        if advance not in (0, 1):
            raise ValueError("Expected the next stage in qualification stage order")
        if advance and STAGES[current] == "RequiredOutputQualification" and not self.active["outputs"]:
            raise ValueError("Expected the recorder to checkpoint outputs before advancing")
        self.active["stage"] = stage
        self._save()

    def observe_outputs(self, outputs):
        """Checkpoint evaluated output entries before reading any child actions."""
        if self.active is None or self.active["stage"] != "RequiredOutputQualification":
            raise RuntimeError("No active output qualification")
        if self.active["outputs"]:
            raise RuntimeError("Output entries are already recorded")
        entries = outputs if isinstance(outputs, Mapping) else {}
        for name, action in ROUTES:
            entry = entries.get(name)
            row = {
                "output": name,
                "action": action,
                "entryPresent": name in entries,
                "hasStringType": isinstance(entry, Mapping) and entry.get("type") == "String",
                "hasValue": isinstance(entry, Mapping) and "value" in entry,
                "hasError": isinstance(entry, Mapping) and "error" in entry,
                "valueStatus": _status(entry.get("value")) if isinstance(entry, Mapping) else None,
                "childRead": False,
                "childStatus": None,
                "matchesChild": None,
            }
            self.active["outputs"].append(row)
        self._save()

    def observe_child(self, output, status):
        """Retain a child read before trying the next action."""
        if self.active is None or self.active["stage"] != "RequiredOutputQualification":
            raise RuntimeError("No active output qualification")
        for row in self.active["outputs"]:
            if row["output"] == output:
                if row["childRead"]:
                    raise RuntimeError("Child action is already recorded")
                child = _status(status)
                row["childRead"] = True
                row["childStatus"] = child
                row["matchesChild"] = bool(
                    row["hasStringType"] and row["hasValue"] and not row["hasError"]
                    and child is not None and child == row["valueStatus"]
                )
                self._save()
                return
        raise ValueError("Unknown qualification output")
