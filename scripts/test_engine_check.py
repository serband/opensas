"""Fast checks of the verification and regression verdicts. No CLI required."""
import tempfile
from pathlib import Path

from check_engine import LIMITS, check_range, identity, load_baseline, regressions, save, summarize
from engine_queries import COMPLEX, COMPLEX_PERF, ENGINE_ONLY, FIXED, NESTED, NESTED_PERF, RANGE_CASES, RANGE_PERF, generated
from engine_verify import check_plan, resource_counts


def rejects(fn, *args):
    try:
        fn(*args)
    except ValueError:
        return
    raise AssertionError(f"{fn.__name__} accepted invalid input")


def main():
    cases = [generated(94, i) for i in range(16)]
    assert cases[4] == generated(94, 4)
    assert cases[4].sql != generated(95, 4).sql
    assert len({c.sql for c in cases}) == len(cases)
    all_cases = FIXED + NESTED + COMPLEX + ENGINE_ONLY + RANGE_CASES
    assert len({c.name for c in all_cases}) == len(all_cases)
    assert identity("Debug", COMPLEX_PERF) != identity("Debug", NESTED_PERF)
    assert identity("Debug", NESTED_PERF) != identity("Debug")

    case = RANGE_PERF[0]
    fast = dict(ranges=1, calls=100, shortcuts=100)
    check_range(case, fast, 100)
    for key in fast:
        rejects(check_range, case, dict(fast, **{key: 0}), 100)

    sql = "select k from o.lines order by 1"
    trace = ("OPENSAS_PLAN scan=native sink=native output=3 limit=262144 "
             "peak=140000 distinct=false filter=all order_keys=1")
    check_plan(trace, sql, 256, 3)
    rejects(check_plan, trace, sql, 256, 0)
    rejects(check_plan, trace, sql, 0, 3)
    rejects(check_plan, trace.replace("140000", "262145"), sql, 256, 3)
    rejects(check_plan, "OPENSAS_PLAN fallback=ordinary", sql, 256, 3)

    child = "select k from (select k,count(distinct id) as n from o.lines group by k) a order by 1"
    staged = trace.replace("scan=native", "scan=staged") + " subqueries=1"
    check_plan(staged, child, 256, 3)
    rejects(check_plan, trace, child, 256, 3)
    rejects(check_plan, staged.replace("subqueries=1", "subqueries=2"), child, 256, 3)
    rejects(check_plan, staged + " group=hash", child, 256, 3)
    counts = "select count(distinct id) as n from o.lines order by 1"
    check_plan(trace + " group=sorted count_distinct=1", counts, 256, 3)
    rejects(check_plan, trace + " group=sorted", counts, 256, 3)

    compound = "select k from o.lines where k>1 union select k from o.edges order by 1"
    union = trace.replace("scan=native", "scan=set") + " sets=1"
    check_plan(union, compound, 256, 3)
    rejects(check_plan, trace, compound, 256, 3)
    rejects(check_plan, union.replace("sets=1", "sets=2"), compound, 256, 3)

    base = dict(ms=100, peak=100000, rss_kib=20000, spill=300000, rows=3, group="hash")
    record = "OPENSAS_RESOURCES operator_peak=5 metadata_peak=3 temp_read=4 temp_written=9 work_peak=8 work_live=0"
    assert resource_counts("", required=False) == {}
    rejects(resource_counts, "")
    rejects(resource_counts, record.replace("work_live=0", "work_live=1"))
    rejects(resource_counts, record + "\n" + record)
    sample = dict(base, resources=resource_counts(record))
    assert summarize([sample, sample, sample])["resources"]["work_peak"] == 8
    assert not regressions(base, summarize([base, dict(base, ms=1000), base]))
    assert not regressions(dict(base, ms=1), dict(base, ms=6))
    rejects(regressions, base, dict(base, rows=0))
    for metric in LIMITS:
        assert regressions(base, dict(base, **{metric: 2 * base[metric]})) == [metric]

    Path(".zig-cache").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=".zig-cache") as folder:
        path = Path(folder) / "test.json"
        key = identity("Debug")
        old = {case.name: base for case in FIXED}
        save(path, dict(identity=key, results=old))
        assert load_baseline(path, key) == old
        rejects(load_baseline, path, identity("ReleaseFast"))
        old.pop(FIXED[0].name)
        save(path, dict(identity=key, results=old))
        rejects(load_baseline, path, key)
    print("Engine checker self-tests passed")


if __name__ == "__main__":
    main()
