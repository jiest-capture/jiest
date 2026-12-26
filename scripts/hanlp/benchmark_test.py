"""Run with python -B scripts/hanlp/benchmark_test.py."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from benchmark import agreement, read_corpus, score
from compare import check_disjoint, compare


def row(key, text, *spans):
    return {"id": key, "text": text, "gold": set(spans)}


class MetricsTests(unittest.TestCase):
    def test_exact_and_negative_rates_use_different_denominators(self):
        rows = [
            row("1", "🍂李青", ("person", 1, 3)),
            row("2", "张悦", ("person", 0, 2)),
            row("3", "在线"),
            row("4", "欢迎回家"),
        ]
        spans = [
            [("PERSON", 1, 3), ("PERSON", 1, 3)],
            [("CN_ORGANIZATION", 0, 2)],
            [],
            [("PERSON", 0, 1), ("PERSON", 2, 4)],
        ]
        result = score(rows, spans)
        self.assertEqual(result["micro"]["fp"], 3)
        self.assertEqual(result["negative_false_positive_rows"], 1)
        m = result["metrics"]
        self.assertEqual(m["person"]["precision"], 1 / 3)
        self.assertEqual(m["person"]["recall"], 0.5)
        self.assertEqual(m["person"]["f1"], 0.4)
        self.assertEqual(m["person"]["false_positive_rate"], 0.5)
        self.assertEqual(m["person"]["miss_rate"], 0.5)
        self.assertEqual(m["person"]["character_coverage"], 0.5)
        self.assertIsNone(m["address"]["precision"])
        self.assertIsNone(m["address"]["recall"])

    def test_partial_location_and_complete_fragmented_address(self):
        rows = [
            row("1", "三江路\n 二号", ("address", 0, 7)),
            row("2", "四海路11号", ("address", 0, 6)),
        ]
        spans = [
            [("LOCATION_ADDRESS", 0, 3), ("CN_ADDRESS", 5, 7)],
            [("LOCATION", 0, 3), ("INTEGER", 3, 5)],
        ]
        result = score(rows, spans)
        m = result["metrics"]["address"]
        self.assertEqual(m["f1"], 0)
        self.assertEqual(m["full_coverage"], 0.5)
        self.assertEqual(m["character_coverage"], 8 / 11)
        self.assertEqual(result["case_ids"]["address.partial"], "2")

    def test_equal_address_ranges_deduplicate(self):
        rows = [row("1", "青山路", ("address", 0, 3))]
        spans = [[("CN_ADDRESS", 0, 3), ("LOCATION_ADDRESS", 0, 3)]]
        m = score(rows, spans)["metrics"]["address"]
        self.assertEqual(m["tp"], 1)
        self.assertEqual(m["fp"], 0)
        self.assertIsNone(m["false_positive_rate"])

    def test_all_native_labels_checked_for_conversion(self):
        rows = [row("1", "十岁"), row("2", "晴")]
        changed = agreement(rows, [[("AGE", 0, 2)], []], [[("INTEGER", 0, 2)], []])
        self.assertEqual(changed["identical_rows"], 1)
        self.assertEqual(changed["first_differences"], ["1"])
        self.assertEqual(changed["agreement_f1"], 0)

    def test_target_agreement_excludes_unrelated_native_labels(self):
        rows = [row("1", "李青十岁")]
        native = [[("PERSON", 0, 2), ("AGE", 2, 4)]]
        converted = [[("PERSON", 0, 2)]]
        targeted = agreement(rows, native, converted, targets_only=True)
        self.assertEqual(targeted["identical_rows"], 1)
        self.assertEqual(targeted["agreement_f1"], 1)

    def test_reject_misaligned_results(self):
        rows = [row("1", "🙂章明")]
        for output in ([], [[("PERSON", 2, 4)]], [[("PERSON", 1, 1)]]):
            with self.assertRaises(ValueError):
                score(rows, output)

    def test_reject_duplicate_sample(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "corpus.jsonl"
            path.write_text("\n".join(json.dumps({"id": i, "text": "重复", "entities": []})
                                      for i in range(2)), encoding="utf-8")
            with self.assertRaises(ValueError):
                read_corpus(path)

    def test_paired_comparison_rejects_changed_inputs(self):
        rows = [row("1", "林雨", ("person", 0, 2)), row("2", "空白")]

        def report(outputs):
            run = {**score(rows, outputs), "model_sha256": "model"}
            return {"corpus_sha256": "text", "runtime_sha256": "runtime", "scorer_sha256": "score",
                    "total_rows": 2, "negative_rows": 1, "runs": {"E8": run}}

        old = report([[], [("CN_PERSON", 0, 2)]])
        new = report([[("CN_PERSON", 0, 2)], []])
        result = compare(old, new)
        self.assertEqual(result["negative_false_positive_rows"], [1, 0])
        delta = result["metrics"]["micro"]["delta"]
        self.assertEqual((delta["fn"], delta["fp"], delta["full_coverage"]), (-1, -1, 1))
        for key in ("corpus_sha256", "runtime_sha256", "scorer_sha256"):
            with self.assertRaises(ValueError):
                compare(old, {**new, key: "changed"})
        new["runs"]["E8"]["model_sha256"] = "changed"
        with self.assertRaises(ValueError):
            compare(old, new)

    def test_optional_corpora_must_not_overlap_earlier_sets(self):
        with TemporaryDirectory() as directory:
            corpora = {}
            for name in ("original", "holdout", "final", "acceptance"):
                path = Path(directory) / f"{name}.jsonl"
                path.write_text(json.dumps({"id": name, "text": name, "entities": []}), encoding="utf-8")
                corpora[name] = path
            check_disjoint(corpora)
            for target in ("final", "acceptance"):
                for key in corpora:
                    if target != key:
                        with self.assertRaises(ValueError):
                            check_disjoint({**corpora, target: corpora[key]})


if __name__ == "__main__":
    unittest.main()
