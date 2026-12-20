"""Prove the selected ExUnit assertions detect each fault in a clean build."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from tuning_mutations import check_tuning
from structural_mutations import check_structural

ROOT = Path(__file__).resolve().parents[1]


def check(module, original, mutant, expected, suite="review", also=()):
    with tempfile.TemporaryDirectory(prefix="ditcs-mutant-") as temp:
        dest = Path(temp)
        for directory in ["lib", "test", "deps"]:
            shutil.copytree(ROOT / directory, dest / directory)
        for file in ["mix.exs", "mix.lock", ".tool-versions"]:
            shutil.copyfile(ROOT / file, dest / file)
        source = dest / "lib" / "ditc_set" / module
        body = source.read_text()
        for old, new in [(original, mutant), *also]:
            if body.count(old) != 1:
                raise ValueError(f"Expected one mutation site in {module}: {old}")
            body = body.replace(old, new)
        source.write_text(body)
        env = {k: v for k, v in os.environ.items() if not k.startswith("MIX_BUILD") and k != "MIX_DEPS_PATH"}
        env["MIX_ENV"] = "test"
        subprocess.run(["mix", "compile", "--warnings-as-errors"], cwd=dest, env=env, check=True)
        result = subprocess.run(["mix", "test", "--no-compile", f"test/{suite}_test.exs", "--seed", "0"],
                                cwd=dest, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(result.stdout)
        if result.returncode != 2 or "** (" in result.stdout or any(text not in result.stdout for text in expected):
            raise RuntimeError(f"Expected assertion failures missing for {module}")
        print(f"Detected {module}: {expected[0]}", flush=True)


check("commit.ex", "{:ok, {_, outcome}} -> replay(s, outcome)",
      "{:ok, {_, outcome}} -> {:ok, s, outcome}",
      ["test redo a committed PUT", "test redo a committed clear", "assert read(restored) == read(committed)"])
check("clock.ex", "Tree.diff(w.tree, tree, id)", "Enum.take(Tree.diff(w.tree, tree, id), 2)",
      ["test a full owner fills every low eighth", "incomplete or overlapping footprint for mask"])

check("requests.ex", "[dot | dots], regions, prefix)", "List.delete([dot | dots], dot), regions, prefix)",
      ["test losing the head cache preserves receipts", "Commit.recover(cold"], "retry")
# Ignore the caller when selecting a compact checkpoint with the same ID.
check("requests.ex", "case prefix do\n      %{^parent => h} when h != :cold ->",
      """id_only = fn
      <<n, _::binary-size(n), k, _::binary-size(k), i, _::binary-size(i),
        c, _::binary-size(c), id::binary>> -> id
      {_, _, id} -> id
    end
    unsafe = Map.new(prefix, fn {supplier, h} ->
      {if(id_only.(supplier) == id_only.(parent), do: parent, else: supplier), h}
    end)
    case unsafe do
      %{^parent => h} when h != :cold ->""",
      ["test a checkpoint cannot supply another caller's history", "Commit.recover(s, @scope"], "retry")
check("../ditc_set.ex", "Map.drop(a.live, removed)", "Map.drop(a.live, Enum.take(removed, 0))",
      ["test each side removes one binding still live", "assert live(merged) == expected"], "fragmented")
# A matching fingerprint alone cannot authorize the staged outcome.
check("commit.ex", "when stored === fingerprint ->\n        proposal(s, key, stored, {:retry})",
      "when stored === fingerprint ->\n        proposal(s, key, stored, {:retry, staged})",
      ["test a retry follows the committed dot", "Commit.decide(other, retry)"], "retry",
      also=[("{stored, _}} when", "{stored, staged}} when"),
            (":error when plan == {:retry}", ":error when elem(plan, 0) == :retry"),
            ("{:absorbed, {^fp, outcome}} ->\n        {:ok, s, outcome}",
             "{:absorbed, {^fp, outcome}} -> case plan do "
             "{:retry, staged} -> replay(s, staged); _ -> {:ok, s, outcome} end"),
            ("{:ok, {^fp, outcome}} ->\n        replay(s, outcome)",
             "{:ok, {^fp, outcome}} -> case plan do "
             "{:retry, staged} -> replay(s, staged); _ -> replay(s, outcome) end")])
check("codec.ex", "size when size <= @bytes", "size when size < @bytes",
      ["test the v2 packet exactly at the byte cap", "assert {:ok, decoded} = Codec.decode(bytes",
       "{:error, :malformed}"],
      "exchange_regression")

check("region.ex", "put_elem(last, index, {low(last_run), hi})",
      "put_elem(last, index, {low(last_run), hi - 1})",
      ["test adjacent ranges preserve both endpoints", "assert DITCSet.contains?(result"], "fragmented")
check("requests.ex", "linked(requests, elem(entry, 1), left - 1)", "_ = left; :ok",
      ["test losing the head cache preserves receipts", "Commit.decide(broken, ticket)"], "retry")
check("commit.ex", "{:ok, {^fp, outcome}} ->\n        replay(s, outcome)",
      "{:ok, {stored, outcome}} when stored === fp or plan == {:retry} -> replay(s, outcome)",
      ["test an identical child row does not establish", "Commit.decide(state, source.second)"], "retry",
      also=[("{:absorbed, {^fp, outcome}} ->",
             "{:absorbed, {stored, outcome}} when stored === fp or plan == {:retry} ->")])
check("../ditc_set.ex", "def apply_new(%{history: h}, %{history: h}, delta, _)",
      "def apply_new(%{history: a}, %{history: b}, delta, _) when a.cloud == b.cloud",
      ["test one interior run changes a detached PUT", "assert live(next) == bindings"], "fragmented")
check("../ditc_set.ex", "Map.drop(a.live, removed)", "Map.drop(a.live, Enum.take(removed, 4))",
      ["test opposing removals cross both cutoffs", "assert live(result) == expected"], "fragmented")


# Additional controls for fresh issuance, unequal histories and protected receipts.
def check_fourth_pass():
    check("region.ex", "high(last) < h ->", "high(last) <= h ->",
          ["test a fresh height lifts exactly", "assert Region.member?(Region.cover(lifted), h) == expected"], "fork_history")
    check("region.ex", "high(x) < low(y) -> first_overlap", "high(x) <= low(y) -> first_overlap",
          ["test only a proven prefix", "Region.first_overlap"], "fork_history",
          also=[("high(x) < low(y) -> scan", "high(x) <= low(y) -> scan")])
    check("../ditc_set.ex", "height <= prefix and", "height < prefix and",
          ["test one extra write survives", "assert result.live == expected"], "fork_history")
    check("../ditc_set.ex", "not MapSet.member?(peer, key)", "MapSet.member?(peer, key)",
          ["test one extra write survives", "assert result.live == expected"], "fork_history")
    check("../ditc_set.ex", "h >= tail and History.contains?", "h > tail and History.contains?",
          ["test shared tail and mixed overlap", "assert map_size(result.live) == size"], "fork_history")
    check("../ditc_set.ex", "not Region.contains?(region, x, h, :any) and disjoint?",
          "(h > 0 or Region.contains?(region, x, h, :any)) and disjoint?",
          ["test shared tail and mixed overlap", "assert map_size(result.live) == size"], "fork_history")
    check("commit.ex", "resolve(s, {domain, caller, id}, fp, {:retry})",
          "_ = fp; recover(s, domain, caller, id)",
          ["test protected retry checks", "Commit.retry(done"], "snapshot")
    check("requests.ex", "restore(requests, id, [], [], %{})",
          "restore(requests, elem(Map.fetch!(requests, id), 1), [], [], %{})",
          ["test checkpoint suppliers rebuild", "Commit.restore(copy, :eager)"], "snapshot")


check_fourth_pass()


def check_shared_evidence():
    check("region.ex", "is_integer(elem(delta, 0)) ->\n        :partial",
          "is_integer(elem(delta, 0)) ->\n        :full",
          ["test a partial descendant cannot establish", "assert Region.union(t, broad) == broad"],
          "closure")
    check("requests.ex", "case s.requests do\n      %{^source =>",
          "case Map.put_new(s.requests, source, {{:receive, rev, elem(hd(Map.keys(s.received)), 1)}, o}) do\n      %{^source =>",
          ["test losing a shared receive supplier", "Commit.decide(broken, copy(p))"], "closure")
    check("positions.ex", "defp collect(x, _, n, h, acc) when is_bitstring(x), do: [{n, x, h} | acc]",
          "defp collect(x, _, _n, _h, acc) when is_bitstring(x), do: acc",
          ["test one-cell candidates exclude", "assert Enum.at(dots, i - 1) in candidates"], "closure")
    check("../ditc_set.ex", "if contains?(current, d),",
          "if contains?(current, d) and map_size(current.live) > 0,",
          ["assert Commit.read(next, @scope) == {:ok, cleared}"], "closure")


check_shared_evidence()
check_tuning(check)
check_structural(check)
