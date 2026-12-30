import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Relay"))
import inbox
import chief


class InboxTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = patch.object(inbox, "BASE", Path(tmp.name))
        base.start()
        self.addCleanup(base.stop)
        self.id = str(uuid.uuid4())
        self.audio = Path(os.environ["VOICE_SAMPLE"]).read_bytes()
        inbox.setup()

    def test_duplicate_delivery(self):
        with ThreadPoolExecutor(max_workers=2) as pool:
            codes = list(pool.map(lambda _: inbox.store(self.id, self.audio), range(2)))
        self.assertEqual(sorted(codes), [200, 202])
        self.assertEqual(inbox.store(self.id, self.audio + b"!"), 409)
        self.assertEqual(inbox.store(str(uuid.uuid4()), b"not an M4A"), 422)
        with inbox.db() as c:
            self.assertEqual(c.execute("SELECT id,audio FROM notes").fetchall(), [(self.id, self.audio)])

    def test_lost_dispatch_response(self):
        inbox.store(self.id, self.audio)
        with patch.object(inbox.subprocess, "check_output", return_value=b'{"token":"test","sessionId":"test"}'), \
             patch.object(inbox.subprocess, "run"), \
             patch.object(chief, "route", side_effect=[TimeoutError(), ("Received.", None)]) as client, \
             patch.object(inbox, "transcribe", return_value="Just acknowledge.") as speech:
            with self.assertRaises(TimeoutError):
                inbox.process({"thread":"test"}, self.id, self.audio, None)
            with inbox.db() as c:
                row = c.execute("SELECT id,audio,transcript FROM notes WHERE destination IS NULL").fetchone()
            inbox.process({"thread":"test"}, *row)
            speech.assert_called_once()
            self.assertEqual(client.call_args_list[0], client.call_args_list[1])
        with inbox.db() as c:
            self.assertEqual(c.execute("SELECT destination,item,audio FROM notes").fetchone(),
                             ("ack", "Received.", None))
    def test_decisions_are_preserved_without_parsing_instructions(self):
        self.assertEqual(chief.receipt("### Needs you · Authorisation"), "review")
        self.assertEqual(chief.receipt("**Ideas**\nAdd a map."), "filed")
        self.assertEqual(chief.receipt("**Notes**\nWhich map?"), "review")

    def projection(self):
        return dict(thread=dict(id="t", runtimeMode="approval-required", providerInstanceId="codex",
                                activeProviderThreadId="a"),
                    runs=[], turnItems=[], runtimeRequests=[])

    def test_dispatch_and_resume_in_each_supported_mode(self):
        for mode, label in [("auto", "Auto"), ("approval-required", "Supervised")]:
            p = self.projection()
            p["thread"].update(runtimeMode=mode, settledAt="yesterday")
            with self.subTest(mode=mode), patch.object(chief, "get", return_value={"projection":p}), \
                 patch.object(chief, "directory", return_value="standing instructions"), \
                 patch.object(chief.subprocess, "run") as send, patch.object(chief.time, "sleep"):
                def dispatch(*args, **kwargs):
                    job = json.loads(kwargs["input"])
                    self.assertEqual(job["context"], f"Watch inbox mode: {label}\nstanding instructions")
                    self.assertEqual(job["text"], "Compare the options")
                    p["runs"].append(dict(id="r", status="completed", userMessageId="msg:voice-note-"+job["id"]))
                    p["turnItems"].append(dict(type="assistant_message", runId="r", status="completed", text="Done"))

                send.side_effect = dispatch
                args = ("token", "t", self.id, "Compare the options")
                self.assertEqual(chief.route(*args), ("Done", None if mode == "auto" else "r"))
                self.assertEqual(chief.route(*args), ("Done", None))
                send.assert_called_once()

    def test_rejects_blocked_or_unsupported_threads(self):
        for mode in ("approval-required", "auto"):
            for case in ["pending", "full-access", "auto-accept-edits", "different provider",
                         "archived", "uninitialised", "earlier turn", "unknown"]:
                p = self.projection()
                p["thread"]["runtimeMode"] = mode
                if case == "pending":
                    p["runtimeRequests"].append({"status":"pending"})
                elif case == "different provider":
                    p["thread"]["providerInstanceId"] = "other"
                elif case == "archived":
                    p["thread"]["archivedAt"] = "today"
                elif case == "uninitialised":
                    p["thread"]["activeProviderThreadId"] = None
                elif case == "earlier turn":
                    p["runs"].append({"status":"running"})
                else:
                    p["thread"]["runtimeMode"] = case
                with self.subTest(mode=mode, case=case), patch.object(chief, "get", return_value={"projection":p}), \
                     patch.object(chief,"directory",return_value="context"), patch.object(chief.subprocess,"run") as send:
                    with self.assertRaises(chief.Paused):
                        chief.route("token","t", self.id, "Yes go ahead")
                    send.assert_not_called()

    def test_resume_only_my_turn(self):
        p = self.projection()
        p["runs"].append({"id":"mine", "status":"completed", "userMessageId":"msg:voice-note-"+self.id})
        p["turnItems"] = [dict(type="assistant_message",runId=r,status="completed",text=r)
                          for r in ["mine", "other"]]
        with patch.object(chief,"get",return_value={"projection":p}), patch.object(chief.subprocess,"run") as send:
            self.assertEqual(chief.route("token","t",self.id,"An idea"), ("mine", None))
            send.assert_not_called()

    def test_decisions_stay_visible(self):
        for answer, quiet, settles in [
                ("**Needs you · Shop**\nNo purchase made.", "r", False),
                ("**Ideas**\nTry a map.", "r", True),
                ("**Ideas**\nTry a map.", None, False),
                ("Received.", "r", True),
                ("Which account?", "r", False)]:
            note = str(uuid.uuid4())
            inbox.store(note, self.audio)
            with self.subTest(answer=answer, quiet=quiet), \
                 patch.object(inbox.subprocess, "check_output", return_value=b'{"token":"test","sessionId":"test"}'), \
                 patch.object(inbox.subprocess, "run"), \
                 patch.object(chief, "route", return_value=(answer, quiet)), \
                 patch.object(chief, "settle") as settle:
                inbox.process({"thread": "t"}, note, self.audio, "Test")
                self.assertEqual(settle.called, settles)


if __name__ == "__main__":
    unittest.main()
