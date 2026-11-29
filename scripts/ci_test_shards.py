"""Read the shared hosted-test partition and run one declared comparator lane."""

from fractions import Fraction
from itertools import combinations
import json
from math import gcd
import os
from pathlib import Path
import re
import subprocess
import sys


CONTROL_TESTS = {
    "observations": ["comparator_controls_test.exs"],
    "trace": ["comparator_controls_test.exs"],
    "positive": [
        "comparator_positive_controls_test.exs",
        "exit_boundary_controls_test.exs",
    ],
    "finalize-1": ["comparator_matrix_test.exs"],
    "finalize-2": ["comparator_matrix_test.exs"],
    "mutation-1": ["comparator_mutations_test.exs"],
    "mutation-2": ["comparator_mutations_test.exs"],
    "mutation-3": ["comparator_mutations_test.exs"],
}


def configuration():
    data = json.loads(Path(".github/test-shards.json").read_text())
    data["mutation_shards"] = json.loads(Path(".github/mutation-shards.json").read_text())
    data["control_shards"] = list(CONTROL_TESTS)
    natives = data["native_shards"]
    if not natives or len(natives) != len(set(natives)) or any(not name for name in natives):
        raise ValueError("native shards must have unique, nonempty names")
    routes = data["matrix_routes"]
    names = [shard["name"] for shard in routes]
    if len(names) != len(set(names)) or any(not shard["values"] for shard in routes):
        raise ValueError("matrix shards must have unique names and nonempty value sets")
    expected = {route for action in ["issue", "rotate", "revoke", "retire", "mint"]
                for route in [action, "external_" + action]}
    if {shard["action"] for shard in routes} != expected:
        raise ValueError("matrix shards must cover every local and external route")
    for action in expected:
        path_count = 18 if action.startswith("external_") else 17
        pairs = [(path, value) for shard in routes if shard["action"] == action
                 for path in shard["path_indices"] for value in shard["values"]]
        wanted = [(path, value) for path in range(path_count)
                  for value in ["va", "vb", "vc", "vd", "ve", "vf"]]
        if sorted(pairs) != sorted(wanted):
            raise ValueError(f"matrix shards must cover each path and value tuple once for {action}")
    scheduling = data["scheduling_shards"]
    names = [shard["name"] for shard in scheduling]
    if len(names) != len(set(names)) or any(not shard["path_indices"] for shard in scheduling):
        raise ValueError("scheduling shards must have unique names and nonempty path sets")
    paths = [index for shard in scheduling for index in shard["path_indices"]]
    if sorted(paths) != list(range(175)):
        raise ValueError("scheduling shards must cover each of the 175 paths once")
    validate_mutation_shards(data["mutation_shards"])
    return data


def validate_mutation_shards(shards):
    partitions = []
    for shard in shards:
        spec = re.fullmatch(r"([1-9][0-9]*)/([1-9][0-9]*)", shard)
        if spec is None:
            raise ValueError("mutation shards must use index/total")
        index, total = map(int, spec.groups())
        if index > total:
            raise ValueError("a mutation shard index must be within its total")
        partitions.append((index, total))

    # Two residue classes overlap exactly when their indices agree modulo the GCD.
    overlap = any(
        (first - second) % gcd(first_total, second_total) == 0
        for (first, first_total), (second, second_total) in combinations(partitions, 2)
    )
    coverage = sum(Fraction(1, total) for _, total in partitions)
    if overlap or coverage != 1:
        raise ValueError("mutation shards must cover each mutation position exactly once")


def main(arguments):
    data = configuration()
    if arguments == ["--check"]:
        print("Shared test shards declare native programs and cover all routes, "
              "scheduling paths and mutation shards once")
        return 0
    if arguments == ["--outputs"]:
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            for key, value in data.items():
                if key == "matrix_routes":
                    value = [shard["name"] for shard in value]
                elif key == "scheduling_shards":
                    value = [{"name": shard["name"]} for shard in value]
                output.write(f"{key}={json.dumps(value, separators=(',', ':'))}\n")
        return 0

    lane, selector = arguments
    directory = "test/ash_onetime/delivery/"
    command = ["mix", "test"]
    if lane == "matrix" and selector in [shard["name"] for shard in data["matrix_routes"]]:
        command += [directory + "comparator_matrix_test.exs", "--only", f"matrix_route:{selector}"]
    elif lane == "scheduling" and selector in [shard["name"] for shard in data["scheduling_shards"]]:
        command += [directory + "comparator_scheduling_test.exs", "--only", f"u9_group:{selector}"]
    elif lane == "native" and selector in data["native_shards"]:
        command += [directory + "comparator_controls_test.exs", "--only",
                    f"connection_streams:{selector}"]
    elif lane == "controls" and selector in CONTROL_TESTS:
        command += [directory + name for name in CONTROL_TESTS[selector]]
        if selector == "observations":
            command += [
                "--exclude", "full_matrix",
                "--exclude", "connection_streams",
                "--exclude", "comparator_control_shard:trace",
            ]
        elif selector != "positive":
            command += ["--only", f"comparator_control_shard:{selector}"]
    else:
        raise ValueError("unknown comparator lane or selector")
    return subprocess.run(command, check=False).returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
