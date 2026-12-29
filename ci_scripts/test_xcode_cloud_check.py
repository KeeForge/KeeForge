#!/usr/bin/env python3
"""Offline tests of the decisions in xcode_cloud_check.py."""
import pathlib, sys, unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import xcode_cloud_check as check

TAG, SHA = "rc/1.24.1-b96", "a" * 40


def run(**changes):
    return {"id": "1", "number": 96, "sha": SHA, "ref": TAG, "progress": "RUNNING", "status": None, **changes}


class Updates(unittest.TestCase):
    def test_same_refs_pass(self):
        self.assertTrue(check.judge_updates({"a", "b"}, {"a", "b"}, {"a": "1", "b": "2"})["passed"])

    def test_a_missed_new_tag_fails(self):
        result = check.judge_updates({"a", "tag"}, {"a"}, {"a": "1", "tag": "2"})
        self.assertFalse(result["passed"])
        self.assertEqual(result["unseen"], ["2 tag missing in Xcode Cloud"])

    def test_a_missed_deletion_fails(self):
        self.assertFalse(check.judge_updates({"a"}, {"a", "old"}, {"a": "1", "old": "2"})["passed"])

    def test_a_single_old_miss_is_only_reported(self):
        result = check.judge_updates({"a", "b"}, {"b"}, {"a": "1", "b": "2"})
        self.assertTrue(result["passed"])
        self.assertEqual(result["oldDifferences"], ["a missing in Xcode Cloud"])

    def test_nothing_seen_fails(self):
        self.assertFalse(check.judge_updates({"a"}, set(), {"a": "1"})["passed"])
        self.assertFalse(check.judge_updates(set(), set(), {})["passed"])


class Run(unittest.TestCase):
    def judge(self, *runs):
        return check.judge_run(list(runs), TAG, SHA, 96)

    def test_the_tags_run_passes(self):
        self.assertTrue(self.judge(run(number=95, sha="b" * 40), run())["passed"])

    def test_a_manual_start_on_the_release_branch_passes(self):
        result = self.judge(run(ref="release/1.24"))
        self.assertTrue(result["passed"] and result["startedManually"])

    def test_no_run_yet_is_pending(self):
        result = self.judge(run(sha="b" * 40))
        self.assertEqual((result["passed"], result["pending"]), (False, True))

    def test_another_build_number_or_ref_fails(self):
        for other in (run(number=95), run(ref="release/1.23"), run(ref="rc/1.24.1-b95"), run(ref=None)):
            result = self.judge(other)
            self.assertEqual((result["passed"], result["pending"]), (False, False), other)


class Uploads(unittest.TestCase):
    done = ("COMPLETE", "SUCCEEDED")

    def judge(self, ios=done, mac=done, builds=None, **options):
        actions = {name: value for name, value in (("Archive - iOS", ios), ("Archive - macOS", mac)) if value}
        return check.judge_uploads(actions, self.builds() if builds is None else builds, "1.24.1", 96, **options)

    def builds(self, **mac):
        base = {"version": "1.24.1", "build": "96", "state": "VALID"}
        return [{"platform": "IOS", **base}, {"platform": "MAC_OS", **base, **mac}]

    def test_both_processed_pass(self):
        self.assertTrue(self.judge()["passed"])

    def test_running_or_processing_is_pending(self):
        for result in (self.judge(ios=("RUNNING", None)), self.judge(builds=[]), self.judge(builds=self.builds(state="PROCESSING"))):
            self.assertEqual((result["passed"], result["pending"]), (False, True))

    def test_failures_are_final(self):
        for result in (self.judge(mac=("COMPLETE", "FAILED")), self.judge(mac=None),
                       self.judge(builds=self.builds(version="1.24.0")), self.judge(builds=self.builds(state="INVALID"))):
            self.assertEqual((result["passed"], result["pending"]), (False, False))

    def test_a_local_mac_upload_replaces_only_the_archive(self):
        failed = ("COMPLETE", "FAILED")
        self.assertTrue(self.judge(mac=failed, mac_uploaded_locally=True)["passed"])
        self.assertFalse(self.judge(mac=failed, builds=self.builds()[:1], mac_uploaded_locally=True)["passed"])
        self.assertFalse(self.judge(ios=failed, mac_uploaded_locally=True)["passed"])


class Signature(unittest.TestCase):
    def test_der_becomes_two_padded_numbers(self):
        der = bytes([0x30, 7, 0x02, 2, 0, 0x81, 0x02, 1, 5])
        self.assertEqual(check.raw_signature(der), (0x81).to_bytes(32, "big") + (5).to_bytes(32, "big"))


if __name__ == "__main__":
    unittest.main()
