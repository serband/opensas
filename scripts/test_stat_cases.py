"""Replayable synthetic row checks independent of the procedure implementations."""
import argparse
import math
from collections import Counter
from pathlib import Path
import random
import subprocess
import tempfile

_F = (0, .9, 1, 2.9, 1_000_000_000)
_W = (-1, 0, 1, 2)


def generate(seed, n):
    if n <= 0:
        return []
    rng = random.Random(seed)
    miss = [rng.randrange(n) for _ in range(6)] if n > 1 else [-1] * 6
    rows = []
    g = rng.randrange(4)
    left = 0
    for i in range(n):
        if i in (315, 585, 1024, 2048) or left == 0:
            if i:
                g = (g + 1 + rng.randrange(3)) % 4
            left = 1 + rng.randrange(8)
        left -= 1
        vals = (g, rng.randrange(3), rng.randint(-9, 9), rng.randint(-9, 9),
                rng.choice(_F), rng.choice(_W))
        row = tuple(None if i == miss[j] or rng.random() < .1 else v
                    for j, v in enumerate(vals))
        # Six doubles per row and an index give 585 slots at 256 KiB,
        # or 315 when WORK needs a second packed buffer. Keep both
        # sides eligible. The final pair spans batches in the same group.
        if i in (314, 315, 584, 585, 1023, 1024, 2047, 2048):
            row = (g if i < 2048 else rows[-1][0], None, i, -i, 2.9, 2)
        rows.append(row)
    return rows


def minimize(rows, fails):
    """Remove chunks, then individual rows while the failure persists."""
    rows = list(rows)
    gran = 2
    while rows:
        n = len(rows)
        if n == 1:
            return [] if fails([]) else rows
        k = min(gran, n)
        reduced = False
        for i in range(k):
            a, b = i * n // k, (i + 1) * n // k
            cand = rows[:a] + rows[b:]
            if fails(cand):
                rows = cand
                gran = max(2, k - 1)
                reduced = True
                break
        if not reduced:
            if k == n:
                return rows
            gran = min(2 * k, n)
    return rows


def expected(rows):
    out = []
    group_no = 0
    prev_group = object()
    levels = {}
    for source_no, (group, klass, x, y, freq, weight) in enumerate(rows, 1):
        if x is None or y is None or freq is None or weight is None:
            continue
        if freq < 1 or weight <= 0:
            continue
        if group != prev_group:
            group_no += 1
            prev_group = group
        if klass not in levels:
            levels[klass] = len(levels)
        out.append((
            source_no,
            group_no,
            levels[klass],
            int(freq),
            int(weight),
        ))
    counts = Counter()
    for _, _, level, freq, _ in out:
        counts[level] += freq
    return [(*row, counts[row[2]]) for row in out]


def encode(rows):
    return "".join(" ".join("." if v is None else str(v) for v in row) + "\n" for row in rows)


def check(runner, path, rows, kib, native):
    path.write_text(encode(rows))
    command = [runner, str(kib), path]
    if native:
        fixture = path.with_suffix(".sas7bdat")
        fixture.unlink(missing_ok=True)
        command.append(fixture)
    run = subprocess.run(command, capture_output=True, text=True, timeout=30)
    if run.returncode:
        return f"runner exited {run.returncode}\n{run.stderr[:500]}"
    want = expected(rows)
    try:
        got = [tuple(map(int, line.split())) for line in run.stdout.splitlines()]
    except ValueError:
        return f"invalid row from runner {run.stdout[:120]!r}"
    if len(want) != len(got):
        return f"expected {len(want)} observations, received {len(got)}"
    for a, b in zip(want, got):
        if a != b:
            return f"expected {a}, received {b}"
    return None


def invoke(runner, path, rows, kib, mode, name):
    path.write_text(encode(rows))
    result = subprocess.run([runner, str(kib), path, mode, name],
                            capture_output=True, text=True, timeout=45)
    if result.returncode:
        raise SystemExit(f"{mode} {name} {kib} KiB\n{result.stderr[:1500]}")
    return [line.split() for line in result.stdout.splitlines()]


def compare(actual, expected):
    if len(actual) != len(expected):
        raise AssertionError(f"expected {len(expected)} rows, received {len(actual)}")
    for got, want in zip(actual, expected):
        if len(got) == len(want) and got[0] == want[0] and all(
                math.isnan(float(x)) if y is None else
                math.isclose(float(x), y, abs_tol=1e-10, rel_tol=1e-11)
                for x, y in zip(got[1:], want[1:])):
            continue
        raise AssertionError(f"expected {want}, received {got}")


def ordered_levels(rows, order):
    levels = {}
    for i, (_, key, x, _, f, w) in enumerate(rows):
        if key is None or f < 1 or w <= 0:
            continue
        levels.setdefault(key, (i, []))[1].append((x, int(f), w))
    counts = {key: sum(f for _, f, _ in values) for key, (_, values) in levels.items()}
    keys = list(levels) if order == "data" else sorted(levels)
    if order == "freq":
        keys.sort(key=lambda k: -counts[k])
    elif order == "shell":
        gap = len(keys) // 2
        while gap:
            for start in range(gap):
                keys[start::gap] = sorted(keys[start::gap], key=lambda k: -counts[k])
            gap //= 2
    return [("L", k, levels[k][0], counts[k]) for k in keys], [levels[k][1] for k in keys]


def summaries(groups):
    moments, distribution = [], []
    for rank, values in enumerate(groups):
        nmiss = sum(f for x, f, _ in values if x is None)
        valid = [(x, f, f * w) for x, f, w in values if x is not None]
        n = sum(f for _, f, _ in valid)
        sw = math.fsum(w for _, _, w in valid)
        mean = math.fsum(w * x for x, _, w in valid) / sw if sw else None
        css = math.fsum(w * (x - mean) ** 2 for x, _, w in valid) if sw else None
        moments.append(("M", rank, n, nmiss, sw, mean, css))
        counts = {}
        for x, f, w in valid:
            count, weight = counts.get(x, (0, 0))
            counts[x] = count + f, weight + w
        distribution.extend(("D", rank, x, *counts[x]) for x in sorted(counts))
    return moments + distribution


def check_groups(runner, path, seed):
    rng = random.Random(seed)
    rows = [(0, (i - 1000) / 8, None if i % 11 == 0 else rng.randrange(5),
             0, 1.9 + (i + j) % 4, rng.choice((.25, 1, 2)))
            for i in range(2001) for j in range(1 + i % 3)]
    rows += [(0, None, 0, 0, 2, 1), (0, 99, 42, 0, .5, 1), (0, 98, 13, 0, 1, 0)]
    # One group and one tie each exceed the small budget on their own.
    rows += [(0, 0, 7, 0, 2, .5)] * 5001
    rng.shuffle(rows)
    for order in ("data", "formatted", "internal", "freq", "shell"):
        levels, groups = ordered_levels(rows, order)
        mode = "summaries" if order == "freq" else "levels"
        expected_rows = levels + (summaries(groups) if mode == "summaries" else [])
        for kib in (96, 8192):
            lines = invoke(runner, path, rows, kib, mode, order)
            tag, count, disk = lines.pop(0)
            if tag != "C" or int(count) != len(levels) or (int(disk) > 0) != (kib == 96):
                raise AssertionError((order, kib, count, disk))
            if mode == "summaries":
                tag, a, b, peak = lines.pop()
                if tag != "A" or int(peak) > kib * 1024 or any(
                        (int(w) > 0) != (kib == 96) for w in (a, b)):
                    raise AssertionError((order, kib, a, b, peak))
            compare(lines, expected_rows)
    print(f"CLASS, weighted moments and counts matched in memory and on disk, seed={seed}")


def main_effects(cells, repeats, log_link):
    """Independent two-by-two fit from margins, with product weights."""
    weights = [1, 2, 3, 6]
    mass = [w * v for w, v in zip(weights, cells)]

    def margins(table):
        a, b, c, d = table
        return sum(table), c + d, b + d

    w, wx, wz = margins(weights)
    y, yx, yz = margins(mass)
    if log_link:
        # Independence fixes expected weighted counts by their margins.
        mu = [(yx if x else y - yx) * (yz if z else y - yz) / y / weights[i]
              for i, (x, z) in enumerate(((0, 0), (0, 1), (1, 0), (1, 1)))]
        beta = math.log(mu[0]), math.log(mu[2] / mu[0]), math.log(mu[1] / mu[0])
        total, tx, tz = y, yx, yz
    else:
        bx = yx / wx - (y - yx) / (w - wx)
        bz = yz / wz - (y - yz) / (w - wz)
        b0 = (y - bx * wx - bz * wz) / w
        beta = b0, bx, bz
        mu = (b0, b0 + bz, b0 + bx, b0 + bx + bz)
        total, tx, tz = w, wx, wz
    loss = repeats * sum(wi * (v - m)**2 / (m if log_link else 1)
                         for wi, v, m in zip(weights, cells, mu))
    px, pz = tx / total, tz / total
    scale = 1 if log_link else loss / (8 * repeats - 3)
    center = scale / (repeats * total)
    vx, vz = center / (px * (1 - px)), center / (pz * (1 - pz))
    v0 = center + px**2 * vx + pz**2 * vz
    return ("P" if log_link else "R", 4 * repeats, 8 * repeats, 3, loss,
            *beta, math.sqrt(v0), math.sqrt(vx), math.sqrt(vz))


def check_models(runner, path, seed):
    # Binary x gives two weighted means. Each group contributes 15 to SSE.
    data = [(0, 0, x, y, f, w) for x, y, f, w in
            [(0, 1, 2, .5), (0, 6, 3, .5), (1, 7, 2, 1.25), (1, 13, 1, .5)]]
    excluded = [(0, 0, None, 1, 1, 1), (0, 0, 0, None, 1, 1),
                (0, 0, 1, -1, .9, 1), (0, 0, 1, -1, 1, 0)]
    peaks = []
    for repeats in (512, 7500):
        rows = data * repeats + excluded
        result = invoke(runner, path, rows, 96, "fit", "numeric")
        tag, peak = result.pop()
        peaks.append(int(peak))
        if tag != "B" or int(peak) > 96 * 1024:
            raise AssertionError((tag, peak))
        n = 8 * repeats
        mse = 30 * repeats / (n - 2)
        var0, var1 = mse / (2.5 * repeats), mse / (3 * repeats)
        v0, v1 = 1 / (10 * repeats), 1 / (24 * repeats)
        compare(result, [
            ("R", 4 * repeats, n, 2, 30 * repeats, 4, 4,
             math.sqrt(var0), math.sqrt(var0 + var1)),
            ("P", 4 * repeats, n, 2, (15 / 4 + 15 / 8) * repeats,
             math.log(4), math.log(2), math.sqrt(v0), math.sqrt(v0 + v1)),
        ])
    if peaks[0] != peaks[1]:
        raise AssertionError(f"model memory grew with observation count: {peaks}")

    rng = random.Random(seed)
    for i, repeats in enumerate((1, 257, 513)):
        cells = [2, 7, 6, 4] if i == 0 else [rng.randrange(1, 15) for _ in range(4)]
        rows = [(0, z, x, cells[2 * x + z], 2, (1 + 2 * x) * (1 + z) / 2)
                for x in (0, 1) for z in (0, 1)] * repeats
        rng.shuffle(rows)
        expected_fits = [main_effects(cells, repeats, link) for link in (False, True)]
        for kib in (96, 8192):
            result = invoke(runner, path, rows, kib, "fit", "class")
            compare(result[:-1], expected_fits)
    # Intercept, x, duplicate x and all three CLASS indicators. Preserve
    # the first independent columns and flag the duplicate and last level.
    rows = [(0, i // 2, x, x + 1, 1, (i + 1)**2)
            for i, x in enumerate((1, 2, 3, 5, 4, 7))]
    result = invoke(runner, path, rows, 96, "fit", "aliases")
    compare(result[:-1], [("X", 4, 0, 0, 1, 0, 0, 1)] * 2)
    print(f"Weighted regression and Poisson fits matched, 2048 and 30000 rows peaked at {peaks[0]} engine bytes")


def check_glm(runner, path, seed):
    # Each crossed cell has its own odds. Cell log-odds are independent,
    # so the variance of each contrast is a sum of reciprocal counts.
    rng = random.Random(seed)
    for reps in (1, 257):
        counts = [2, 5, 7, 9] if reps == 1 else rng.sample(range(1, 12), 4)
        rows = [(12, i // 2, i % 2, k, 1, 1) for i, k in enumerate(counts)] * reps
        rng.shuffle(rows)
        odds = [math.log(k / (12 - k)) for k in counts]
        var = [(1 / k + 1 / (12 - k)) / reps for k in counts]
        contrasts = ((1, 0, 0, 0), (-1, 1, 0, 0), (-1, 0, 1, 0), (1, -1, -1, 1))
        expected = [("G", 4 * reps, 4 * reps, 4, 48 * reps, 0, 0)]
        for j, c in enumerate(contrasts):
            expected.append(("V", j, math.fsum(x * b for x, b in zip(c, odds)),
                             math.sqrt(math.fsum(x * x * v for x, v in zip(c, var)))))
        for kib in (96, 8192):
            compare(invoke(runner, path, rows, kib, "glm", "cross")[:-1], expected)

    # A wide CLASS model has one nonzero indicator plus the intercept.
    # The diagonal and one triangle need only 2*p-1 entries, including fill.
    size, kib = 1025, 192
    fixture = []
    for k in range(size):
        n = 40 + 5 * (k % 13)
        y = n // 4 + (17 * k + 3) % (n // 2 + 1)
        fixture.append((n, k, 0, y, 1, 1))
    peaks = []
    for reps in (1, 12):
        expected = [("G", size * reps, size * reps, size,
                     sum(row[0] for row in fixture) * reps, 0, 0)]
        for n, k, _, y, _, _ in fixture:
            b = math.log(y / (n - y))
            v = (1 / y + 1 / (n - y)) / reps
            if k == 0:
                b0, v0 = b, v
            expected.append(("V", k, b - b0 if k else b, math.sqrt(v + v0 if k else v)))
        rows = fixture * reps
        rng.shuffle(rows)
        result = invoke(runner, path, rows, kib, "glm", "wide")
        tag, peak, discovery, entries, disk = result.pop()
        if (tag != "B" or int(entries) != 2 * size - 1 or int(disk) == 0 or
                max(int(peak), int(discovery)) > kib * 1024):
            raise AssertionError((tag, peak, discovery, entries, disk))
        peaks.append(int(peak))
        compare(result, expected)
    if peaks[0] != peaks[1]:
        raise AssertionError(f"sparse fit allocation changed with row count {peaks}")

    # Unit-dispersion SEs and goodness of fit for two weighted groups.
    positive = [(0, 0, x, y, f, w) for x, y, f, w in
                [(0, 2, 2, 1), (0, 3, 1, 2), (0, 5, 1, 1),
                 (1, 4, 3, 1), (1, 7, 1, 2), (1, 10, 1, 1)]]
    for name, power in (("gamma", 2), ("inverse", 3)):
        dev = pearson = 0
        for _, _, x, y, f, w in positive:
            m = 3 if x == 0 else 6
            pearson += f * w * (y - m)**2 / m**power
            dev += f * w * (2 * ((y - m) / m - math.log(y / m))
                            if power == 2 else (y - m)**2 / (y * m * m))
        v0, v1 = 3**(power - 2) / 5, 6**(power - 2) / 6
        compare(invoke(runner, path, positive, 96, "glm", name)[:-1], [
            ("G", 6, 9, 2, 0, dev, pearson),
            ("V", 0, math.log(3), math.sqrt(v0)),
            ("V", 1, math.log(2), math.sqrt(v0 + v1)),
        ])
    # With a binary predictor, the NB2 group means solve the two score
    # equations for any fixed alpha. Include zero counts in both cells.
    alpha = .5
    counts = [[0, 1, 2, rng.randrange(3, 8)], [0, 3, 4, rng.randrange(6, 13)]]
    rows = [(0, 0, i, y, 1, 1) for i, ys in enumerate(counts) for y in ys]
    means = [sum(ys) / len(ys) for ys in counts]
    variances = [(1 / mu + alpha) / len(ys) for ys, mu in zip(counts, means)]
    dev = pearson = 0
    for _, _, x, y, _, _ in rows:
        mu = means[x]
        pearson += (y - mu)**2 / (mu + alpha * mu**2)
        dev += 2 * ((y * math.log(y / mu) if y else 0)
                    - (y + 1 / alpha) * math.log((1 + alpha * y) / (1 + alpha * mu)))
    compare(invoke(runner, path, rows, 96, "glm", "nb")[:-1], [
        ("G", 8, 8, 2, 0, dev, pearson),
        ("V", 0, math.log(means[0]), math.sqrt(variances[0])),
        ("V", 1, math.log(means[1] / means[0]), math.sqrt(sum(variances))),
    ])
    print(f"Logistic interactions, Gamma, inverse Gaussian and NB2 matched, "
          f"{size} coefficients used {peaks[0]} engine bytes and {entries} matrix entries")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=94)
    parser.add_argument("--runner", type=Path, required=True)
    parser.add_argument("--replay", type=Path)
    args = parser.parse_args()
    runner = args.runner.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    sizes = (0, 1, 314, 315, 316, 584, 585, 586, 1023, 1024, 1025, 2047, 2048, 2049)
    if args.replay:
        rows = [tuple(None if v == "." else float(v) for v in line.split())
                for line in args.replay.read_text().splitlines()]
        cases = [rows]
    else:
        cases = (generate(args.seed, size) for size in sizes)
    checked = 0
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        path = Path(tmp) / "rows.txt"
        for rows in cases:
            modes = [(256, False), (8192, False)]
            if args.replay or len(rows) in (1025, 2049):
                modes.append((8192, True))
            for kib, native in modes:
                failure = check(runner, path, rows, kib, native)
                if failure:
                    short = minimize(rows, lambda sample: check(runner, path, sample, kib, native) is not None)
                    dest = cache / f"stat-failure-{args.seed}-{kib}.txt"
                    dest.write_text(encode(short))
                    raise SystemExit(f"seed={args.seed} rows={len(rows)} kib={kib} native={native} {failure}\n"
                                     f"Replay with --runner {runner} --replay {dest}")
                checked += 1
        if not args.replay:
            check_groups(runner, path, args.seed)
            check_models(runner, path, args.seed)
            check_glm(runner, path, args.seed)
    label = f"replay={args.replay}" if args.replay else f"seed={args.seed}"
    print(f"Statistical streams matched {checked} reference cases, {label}")


if __name__ == "__main__":
    main()
