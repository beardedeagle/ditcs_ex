"""The four case orders must each run in both build orders."""
import unittest
from collections import Counter

import paired


class OrderTest(unittest.TestCase):
    def test_complete_cross(self):
        jobs = list(paired.schedule())
        self.assertEqual(len(jobs), 8)
        self.assertEqual(Counter(jobs), Counter((case, build) for case in range(1, 5)
                                                for build in (("before", "after"), ("after", "before"))))
        for i in range(0, 8, 2):
            self.assertNotEqual(jobs[i][1], jobs[i + 1][1])


class SamplesTest(unittest.TestCase):
    def test_invalid_vm_cannot_be_offset_by_another_run(self):
        with self.assertRaises(ValueError):
            paired.check_cases([("a",), ("a",)], None)
        with self.assertRaises(ValueError):
            paired.check_cases([("a",)], {("a",), ("b",)})
        with self.assertRaises(ValueError):
            paired.check_cases([], None)
        self.assertEqual(paired.check_cases([("a",)], None), {("a",)})
