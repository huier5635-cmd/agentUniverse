"""Compare exact test outcomes for the stock and combined source trees."""
from collections import Counter
from pathlib import Path
import sys
from xml.etree import ElementTree


def results(path):
    outcome = {}
    for case in ElementTree.parse(path).iter("testcase"):
        name = f"{case.attrib['classname']}::{case.attrib['name']}"
        if name in outcome:
            raise ValueError(f"Duplicate test identity: {name}")
        state = next(
            (tag for tag in ("error", "failure", "skipped") if case.find(tag) is not None),
            "passed",
        )
        outcome[name] = state
    if not outcome:
        raise ValueError(f"No tests in {path}")
    return outcome


def main():
    baseline, combined = (results(Path(p)) for p in sys.argv[1:])
    for name, outcome in (("baseline", baseline), ("combined", combined)):
        print(f"{name}: {dict(Counter(outcome.values()))}")
    missing = sorted(baseline.keys() - combined.keys())
    failing = {"error", "failure"}
    new_failures = sorted(
        name for name, status in combined.items()
        if status in failing and baseline.get(name) not in failing
    )
    newly_skipped = sorted(
        name for name, status in combined.items()
        if status == "skipped" and baseline.get(name) == "passed"
    )
    new_passes = {name for name, status in combined.items() if name not in baseline and status == "passed"}
    for prefix in (
        "test_mnist_cli_evaluation",
        "test_mnist_dataset_mirror",
        "test_etth1_train_mse",
        "test_etth1_training_limits",
    ):
        matched = [name for name in new_passes if prefix in name]
        if not matched:
            raise ValueError(f"No newly passed regressions for {prefix}")
        print(f"{prefix}: {len(matched)} newly passing cases")
    print(f"Missing baseline tests: {missing}")
    print(f"New failures: {new_failures}")
    print(f"Newly skipped previously passing tests: {newly_skipped}")
    print(f"Added and passed tests: {len(new_passes)}")
    if missing or new_failures or newly_skipped:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
