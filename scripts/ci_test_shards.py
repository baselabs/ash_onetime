# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

"""Read the hosted test partitions and run the selected comparator proofs."""

from fractions import Fraction
from itertools import combinations, zip_longest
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
    data["comparator_batches"] = read_comparator_batches(routes, scheduling)
    validate_mutation_shards(data["mutation_shards"])
    return data


def read_comparator_batches(routes, scheduling):
    batches = json.loads(Path(".github/comparator-batches.json").read_text())
    if not isinstance(batches, list) or not all(
        isinstance(batch, list) and batch and all(isinstance(selector, str) for selector in batch)
        for batch in batches
    ):
        raise ValueError("comparator batches must be nonempty lists of partition selectors")
    expected = [f"matrix:{route['name']}" for route in routes]
    expected += [f"scheduling:{shard['name']}" for shard in scheduling]
    if sorted(selector for batch in batches for selector in batch) != sorted(expected):
        raise ValueError("comparator batches must cover each matrix and scheduling partition once")
    return {str(index): batch for index, batch in enumerate(batches, 1)}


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


def output_matrices(data, qualification):
    outputs = {key: data[key] for key in ("native_shards", "control_shards")}
    if qualification:
        postgres_lanes = json.loads(os.environ["POSTGRES_LANES"])
        if not postgres_lanes:
            raise ValueError("qualification requires at least one PostgreSQL lane")
        comparator = [
            {
                "name": f"Comparator batch {batch} (PostgreSQL {postgres['major']})",
                "kind": "comparator",
                "selector": batch,
                "postgres": postgres,
            }
            for batch in data["comparator_batches"]
            for postgres in postgres_lanes
        ]
        mutations = [
            {"name": f"Mutation battery {shard}", "kind": "mutation", "selector": shard}
            for shard in data["mutation_shards"]
        ]
        # Start both proof families while there are slots for the longest comparator batches.
        proofs = [
            cell for pair in zip_longest(comparator, mutations) for cell in pair if cell is not None
        ]
        if len(proofs) > 256:
            raise ValueError("qualification proof matrix exceeds GitHub's 256-job limit")
        outputs["qualification_shards"] = proofs
    else:
        outputs["matrix_routes"] = [shard["name"] for shard in data["matrix_routes"]]
        outputs["scheduling_shards"] = [
            {"name": shard["name"]} for shard in data["scheduling_shards"]
        ]
        outputs["mutation_shards"] = data["mutation_shards"]
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in outputs.items():
            output.write(f"{key}={json.dumps(value, separators=(',', ':'))}\n")


def comparator_command(data, lane, selector):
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
    return command


def main(arguments):
    data = configuration()
    if arguments == ["--check"]:
        print("Shared test shards cover every route, scheduling path and mutation position "
              "once, and comparator batches cover every matrix and scheduling partition once")
        return 0
    if arguments in (["--outputs"], ["--qualification-outputs"]):
        output_matrices(data, qualification=arguments == ["--qualification-outputs"])
        return 0

    lane, selector = arguments
    if lane == "batch":
        failed = False
        for partition in data["comparator_batches"][selector]:
            kind, name = partition.split(":", 1)
            print(f"Comparator batch {selector}: {kind} {name}", flush=True)
            command = comparator_command(data, kind, name)
            if subprocess.run(command, check=False).returncode != 0:
                print(f"::error::Comparator batch {selector}: {kind} {name} failed", flush=True)
                failed = True
        return int(failed)

    return subprocess.run(comparator_command(data, lane, selector), check=False).returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
