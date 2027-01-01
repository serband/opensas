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


def check_influence(runner, path, seed):
    # Reference changes come from actually deleting and refitting each copy.
    # Expand FREQ only here, never in the streamed engine.
    def refit(data):
        mass = sum(w for x, y, w in data)
        mx = sum(w*x for x, y, w in data) / mass
        my = sum(w*y for x, y, w in data) / mass
        sxx = sum(w*(x-mx)**2 for x, y, w in data)
        slope = sum(w*(x-mx)*(y-my) for x, y, w in data) / sxx
        intercept = my - slope*mx
        sse = sum(w*(y-intercept-slope*x)**2 for x, y, w in data)
        return intercept, slope, sse / (len(data)-2), mx, my, mass, sxx

    rng = random.Random(seed)
    for count in (7, 19, 83):
        # Three distinct predictors ensure every deletion is estimable.
        rows = [(0, 0, i-1 if i < 3 else rng.randrange(-9, 10), rng.uniform(-4, 8),
                 rng.randint(1, 3), rng.choice((0.5, 1, 1.5, 2))) for i in range(count)]
        data = [(x, y, w) for _, _, x, y, f, w in rows for _ in range(f)]
        a, b, mse, mx, my, mass, sxx = refit(data)
        sst = sum(w*(y-my)**2 for x, y, w in data)
        expected, press, start = [], 0, 0
        for index, (_, _, x, y, f, w) in enumerate(rows, 1):
            da, db, dmse, _, _, dmass, dsxx = refit(data[:start] + data[start+1:])
            start += f
            h = w*(1/mass + (x-mx)**2/sxx)
            residual = y - a - b*x
            pr = y - da - db*x
            press += f*w*pr**2
            cook = sum(v*(a-da+(b-db)*z)**2 for z, _, v in data) / (2*mse)
            expected.append(("I", index, h, pr, residual*math.sqrt(w/(mse*(1-h))),
                             residual*math.sqrt(w/(dmse*(1-h))), cook,
                             (pr-residual)*math.sqrt(w/(dmse*h)),
                             (dmse/mse)**2 * mass*sxx/(dmass*dsxx),
                             (a-da)/math.sqrt(dmse*(1/mass+mx**2/sxx)),
                             (b-db)/math.sqrt(dmse/sxx)))
        expected.append(("T", 2, press, math.sqrt(mse), 1-mse*(len(data)-2)/sst,
                         1-mse*(len(data)-1)/sst))
        for kib in (64, 8192):
            compare(invoke(runner, path, rows, kib, "influence", "reg"), expected)
    print("Weighted REG diagnostics matched independent deletion refits at both budgets")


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
        # Jointly testing CLASS and the interaction is equivalent to two
        # independent comparisons of logits at the two predictor levels.
        wald = sum((odds[i+2] - odds[i])**2 / (var[i+2] + var[i]) for i in (0, 1))
        expected.append(("W", wald, math.exp(-wald/2)))
        for index, (n, level, x, events, _, _) in enumerate(rows, 1):
            expected.append(("P", index, events/n, math.sqrt(var[2*level+x])))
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
    scoring_peaks = []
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
        result = invoke(runner, path, rows, kib, "glm", "wide_cov")
        tag, peak, discovery, entries, disk = result.pop()
        if tag != "B" or int(disk) == 0 or max(int(peak), int(discovery)) > kib * 1024:
            raise AssertionError((tag, peak, discovery, disk))
        scoring_peaks.append(int(peak))
        margin = 1.959963984540054 * math.sqrt(v)
        compare(result, expected + [("C", v0), ("P", y/n, math.sqrt(v),
                1/(1+math.exp(margin-b)), 1/(1+math.exp(-margin-b))),
                ("D", size if reps == 1 else 0, 0, size, 0, 0)])
    if scoring_peaks[0] != scoring_peaks[1]:
        raise AssertionError(f"covariance storage grew with observations {scoring_peaks}")
    print(f"Sparse covariance, scoring and diagnostics used {scoring_peaks[0]} engine bytes at both row counts")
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


def check_persistence(runner, path):
    # Distinct processes, with the training data overwritten before restore.
    model = path.with_suffix(".fit")
    rows = [(10, 0, -2, 2, 2, 2), (12, 0, -1, 4, 1, 3), (10, 0, 0, 3, 2, 1),
            (10, 0, 1, 7, 1, 2), (12, 0, 2, 9, 1, 1)]
    compare(invoke(runner, path, rows, 96, "save_model", model), [])
    new = [(None, 0, x, None, None, None) for x in (-1.5, .25, 3, None)]
    compare(invoke(runner, path, new, 64, "score_model", model), [
        ("S", 1, .24364723934731), ("S", 2, .49527370751004),
        ("S", 3, .84960140569642), ("S", 4, None),
        ("L", 155.059930477538, 159.668060663946),
    ])
    print("New-process scoring matched SAS LOGISTIC INMODEL and fit statistics")


def check_stored_weighting(runner, path, seed):
    """Independent exact solution with paired errors and unequal FREQ and WEIGHT."""
    rng = random.Random(seed + 200000)
    rows = []
    base, slope, delta = (rng.randint(-5, 5) for _ in range(3))
    freq = weighted = sum_x = sum_wx = 0
    for i in range(96):
        g, x, f, w = i % 4 + 1, rng.randint(-5, 6), rng.randint(1, 4), rng.choice((0.5, 1, 2, 3))
        for e in (-1, 1):
            rows.append((g, 0, x, base+slope*x+delta*(g >= 3)+e, f, w))
        freq += 2*f
        sum_x += 2*f*x
        weighted += 2*f*w
        sum_wx += 2*f*w*x
    rows.extend([(1, 0, 11, None, 3, 2), (1, 0, 999, 999, 0, 1), (1, 0, 999, 999, 1, 0)])
    model = path.with_suffix(".weighted-fit")
    data = [(g, 0, 1, None, None, None) for g in (2.75, 3, 5)]
    expected = [('S', 1, base+slope), ('S', 2, base+slope+delta), ('S', 3, None)]
    for x in (sum_x/freq, (sum_wx+66)/(weighted+6)):
        expected.extend([('M', 0, base+slope*x), ('M', 1, base+slope*x+delta)])
    for kib in (96, 8192):
        model.unlink(missing_ok=True)
        (stats,) = invoke(runner, path, rows, kib, "save_bands", model)
        assert stats[:2] == ["P", "192"], stats
        compare(invoke(runner, path, data, kib, "load_bands_conflict", model), expected)


def check_stored_formats(runner, path):
    # Compare with stream_stored.sas. Each invocation starts a new process.
    sample = [(g, 0, x, 5+2*x+10*(g >= 3)+e, 1, 1+x)
              for g in (1, 2, 3, 4) for x in (0, 2) for e in (-1, 1)]
    sample.append((1, 0, 10, None, 1, 4))
    new = [(g, 0, 1, None, None, None) for g in (1, 2.5, 3, 4.5, 7)]
    expected = [('S', i, mu) for i, mu in enumerate((7, 7, 17, 17, None), 1)]
    expected += [('M', 0, 7), ('M', 1, 17), ('M', 0, 5+44/9), ('M', 1, 15+44/9)]
    peaks, sizes = [], []
    for kib, repeats in ((96, 32), (96, 512), (8192, 1)):
        model = path.with_suffix(f".bands-{kib}-{repeats}")
        (stats,) = invoke(runner, path, sample*repeats, kib, "save_bands", model)
        assert stats[:2] == ["P", str(16*repeats)] and int(stats[2]) <= kib*1024, stats
        if kib == 96:
            peaks.append(int(stats[2]))
        sizes.append(model.stat().st_size)
        # Overwrite all training rows and bind only x and g, in reverse order.
        for mode in ("load_bands", "load_bands_conflict"):
            compare(invoke(runner, path, new, kib, mode, model), expected)
    assert peaks[0] == peaks[1] and len(set(sizes)) == 1, (peaks, sizes)
    print(f"Stored VALUE and AT matched M9 after restart, 544/8704 WORK rows peaked at {peaks[0]} bytes, file {sizes[0]} bytes")


def check_observed(runner, path, seed):
    # Differentiate the full density numerically, independent of the
    # saturated log likelihood and analytic derivatives used in Zig.
    rng = random.Random(seed)
    for name in ("gamma", "inverse", "nb", "reciprocal", "identity", "normal_log"):
        rows = [(0, 0, rng.uniform(-2, 2), rng.randint(0 if name == "nb" else 1, 9),
                 rng.randint(1, 3), rng.randint(1, 4)) for _ in range(41)]
        n = sum(r[4] for r in rows)

        def loglik(a, b):
            terms = []
            for _, _, x, y, f, w in rows:
                eta = a + x * b
                mu = eta if name == "identity" else 1/eta if name == "reciprocal" else math.exp(eta)
                if name == "identity":
                    ll = w * (y * math.log(mu) - mu - math.lgamma(y + 1))
                elif name == "normal_log":
                    ll = .5 * (math.log(w / (2 * math.pi)) - w * (y - mu)**2)
                elif name in ("gamma", "reciprocal"):
                    ll = (w * math.log(w / mu) - math.lgamma(w)
                          + (w - 1) * math.log(y) - w * y / mu)
                elif name == "inverse":
                    ll = .5 * (math.log(w / (2 * math.pi * y**3))
                               - w * (y - mu)**2 / (y * mu**2))
                else:
                    size = w / .5
                    ll = (math.lgamma(size+y) - math.lgamma(size) - math.lgamma(y+1)
                          + size * math.log(size/(size+mu)) + y * math.log(mu/(size+mu)))
                terms.append(f * ll)
            return math.fsum(terms)

        for kib in (96, 8192):
            result = invoke(runner, path, rows, kib, "glm", "observed_" + name)
            a, b = (float(row[2]) for row in result[1:3])
            ll = loglik(a, b)
            compare([result[-1][:4]], [("O", ll, 4 - 2*ll, 2*math.log(n) - 2*ll)])
            h = .00002 if name == "reciprocal" else .0003
            aa = (2*ll - loglik(a+h, b) - loglik(a-h, b)) / h**2
            bb = (2*ll - loglik(a, b+h) - loglik(a, b-h)) / h**2
            ab = (loglik(a+h, b-h) + loglik(a-h, b+h)
                  - loglik(a+h, b+h) - loglik(a-h, b-h)) / (4*h**2)
            det = aa*bb - ab**2
            got = [float(x) for x in result[-1][4:]]
            want = [bb/det, -ab/det, aa/det]
            if len(got) != 3 or not all(math.isclose(x, y, rel_tol=2e-6, abs_tol=2e-8)
                                        for x, y in zip(got, want)):
                raise AssertionError((name, seed, kib, got, want))
    print("Weighted likelihood and observed covariance matched numerical derivatives")


def check_inference(runner, path, seed):
    # Two levels give scalar references without an optimizer or a matrix library.
    rng = random.Random(seed)
    rows = [(10, subject, x, rng.randrange(9), rng.randint(1, 3), rng.randint(1, 3))
            for subject in range(180) for x in range(2)]
    rng.shuffle(rows)
    mass = [sum(f*w for _, _, j, _, f, w in rows if j == x) for x in range(2)]
    events = [sum(f*w*y for _, _, j, y, f, w in rows if j == x) for x in range(2)]
    means = [y/n for y, n in zip(events, mass)]
    slope = math.log(means[1]/means[0])

    def profile(b):
        return events[1]*b - sum(events)*math.log(mass[0] + mass[1]*math.exp(b))

    def endpoint(direction):
        target = profile(slope) - 3.841458820694124/2
        inside, outside = slope, slope + direction
        for _ in range(60):
            b = (inside + outside)/2
            if profile(b) > target:
                inside = b
            else:
                outside = b
        return b

    independent = 0.0
    subjects = {}
    for _, key, x, y, f, w in rows:
        score = (2*x-1)*w*(y-means[x])/events[x]
        independent += f*score**2
        subjects[key] = subjects.get(key, 0) + f*score
    clustered = math.fsum(z*z for z in subjects.values())
    expected = [("P", slope, endpoint(-1), endpoint(1)), ("V", independent), ("V", clustered)]
    separated = [(n, key, x, x*n, f, w) for n, key, x, _, f, w in rows]
    odds = [math.log(2*10*n + 1) for n in mass]
    variance = sum((10*n+1)**2/(10*n*0.5*(10*n+0.5)) for n in mass)
    for kib in (96, 8192):
        compare(invoke(runner, path, rows, kib, "inference", "poisson"), expected)
        compare(invoke(runner, path, separated, kib, "inference", "firth"),
                [("F", -odds[0], sum(odds), math.sqrt(variance))])
    print("Profiles, independent and clustered scores, and Firth matched two-level references")


def check_joint_nb(runner, path, seed):
    # Each mean has both zero and high counts to keep the maximum interior.
    # 360 rows spill at 96 KiB. Column 1 holds the original exposure.
    rng = random.Random(seed)
    rows = [(0, rng.randint(1, 4), rng.uniform(-1, 1), rng.choice((0, 1, 2, 12, 24)),
             rng.randint(1, 3), rng.randint(1, 3)) for _ in range(360)]
    n = sum(r[4] for r in rows)

    def density(a, b, alpha):
        terms = []
        for _, exposure, x, y, f, w in rows:
            r = w / alpha
            mu = exposure * math.exp(a + b*x)
            terms.append(f * (math.lgamma(y+r) - math.lgamma(r) - math.lgamma(y+1)
                              + r*math.log(r/(r+mu)) + y*math.log(mu/(r+mu))))
        return math.fsum(terms)

    for kib in (96, 8192):
        result = invoke(runner, path, rows, kib, "glm", "observed_nb_ml")
        a, b = (float(row[2]) for row in result[1:3])
        alpha, se, ac, bc = map(float, result[3][1:])
        aa, ab, bb = map(float, result[4][4:])
        covariance = ((aa, ab, ac), (ab, bb, bc), (ac, bc, se*se))
        ll = density(a, b, alpha)
        compare([result[4][:4]], [("O", ll, 6 - 2*ll, 3*math.log(n) - 2*ll)])
        h = .0004

        def shift(i, u, j=0, v=0):
            p = [a, b, alpha]
            p[i] += u
            p[j] += v
            return density(*p)

        for i in range(3):
            gradient = (shift(i, h) - shift(i, -h)) / (2*h)
            if abs(gradient) > .0001:
                raise AssertionError((seed, kib, "NB2 score", i, gradient))
            info = [(shift(i,h,j,-h) + shift(i,-h,j,h) - shift(i,h,j,h)
                     - shift(i,-h,j,-h)) / (4*h*h) for j in range(3)]
            for j in range(3):
                product = sum(info[k]*covariance[k][j] for k in range(3))
                if abs(product - (i == j)) > 3e-6:
                    raise AssertionError((seed, kib, "NB2 information times covariance", i, j, product))
    print("Exposure, FREQ and WEIGHT matched the joint NB2 score and inverse Hessian")


def check_effects(runner, path, seed):
    rng = random.Random(seed)
    cells = [(a, b) for a in (0, 1) for b in (0, 1)]
    rows = []
    for i in range(70):
        a, b = cells[i % 4] if i < 8 else rng.choice(cells)
        rows.append((a, b, 0, rng.randint(-50, 50),
                     rng.randint(1, 4), rng.randint(1, 4)))
    rng.shuffle(rows)

    g = {}
    for a, b, _, y, f, w in rows:
        d = g.setdefault((a, b), [0.0, 0.0, 0.0, 0.0])
        m = f * w
        d[0] += m
        d[1] += m * y
        d[2] += m * y * y
        d[3] += f

    mu, inv, E, N = {}, {}, 0.0, 0.0
    for c in cells:
        m, s, q, nf = g[c]
        mu[c] = s / m
        inv[c] = 1.0 / m
        E += q - s * s / m
        N += nf

    M = {c: g[c][0] for c in cells}
    S = {c: g[c][1] for c in cells}
    H = sum(inv.values())
    T = sum(M[c] * mu[c] * mu[c] for c in cells)
    gt = sum(S.values())
    S0 = T - gt * gt / sum(M.values())
    Sa = T - sum((S[(a, 0)] + S[(a, 1)]) ** 2 /
                 (M[(a, 0)] + M[(a, 1)]) for a in (0, 1))
    Sb = T - sum((S[(0, b)] + S[(1, b)]) ** 2 /
                 (M[(0, b)] + M[(1, b)]) for b in (0, 1))
    dab = mu[(0, 0)] - mu[(0, 1)] - mu[(1, 0)] + mu[(1, 1)]
    Sab = dab * dab / H
    da = mu[(0, 0)] + mu[(0, 1)] - mu[(1, 0)] - mu[(1, 1)]
    db = mu[(0, 0)] - mu[(0, 1)] + mu[(1, 0)] - mu[(1, 1)]
    ss = [[S0 - Sa, Sa - Sab, Sab],
          [Sb - Sab, Sa - Sab, Sab],
          [da * da / H, db * db / H, Sab]]

    mse = E / (N - 4.0)
    lsm = [(mu[(a, 0)] + mu[(a, 1)]) / 2.0 for a in (0, 1)]
    se = [((mse / 4.0) * (inv[(a, 0)] + inv[(a, 1)])) ** 0.5
          for a in (0, 1)]

    expected = []
    for t in range(3):
        for e in range(3):
            expected.append(("T", t + 1, e, ss[t][e], ss[t][e] / mse))
    for r in range(2):
        expected.append(("M", r, lsm[r], se[r]))

    # Repeat the exact cells with a larger disk-backed source. FREQ
    # changes error df while WEIGHT changes the cell precision.
    for kib in (96, 8192):
        peaks = []
        for copies in (1, 70):
            out = invoke(runner, path, rows * copies, kib, "effects", "factorial")
            tag, peak = out.pop()
            assert tag == "P" and int(peak) <= kib * 1024
            peaks.append(int(peak))
            factor = (copies * N - 4) / (N - 4)
            scaled = [(tag, t, e, s*copies, f*factor) for tag, t, e, s, f in expected[:9]]
            scaled += [(tag, rank, mean, err/math.sqrt(factor)) for tag, rank, mean, err in expected[9:]]
            compare(out, scaled)
        if peaks[0] != peaks[1]:
            raise AssertionError(f"effect workspace grew with observations {peaks}")
    print("Weighted Type I/II/III and adjusted means matched cell formulas at both budgets")


def check_gaps(runner, path, seed):
    # Independent saturated two-way reference. Each cell gets one vote
    # in defining the hypothesis. Its precision enters only in the test.
    rng = random.Random(seed)
    cells = [(i, j) for i in range(4) for j in range(3)]
    rng.shuffle(cells)
    for _ in range(5):
        for cell in cells:
            a, b = cell
            if sum(i == a for i, j in cells) > 1 and sum(j == b for i, j in cells) > 1:
                cells.remove(cell)
                break
    rows, precision, means = [], [], []
    for a, b in cells:
        group = [(a, b, 0, rng.uniform(-5, 5), rng.randint(1, 3), rng.randint(1, 4))
                 for _ in range(rng.randint(3, 8))]
        rows.extend(group)
        precision.append(sum(f*w for _, _, _, _, f, w in group))
        means.append(sum(y*f*w for _, _, _, y, f, w in group) / precision[-1])
    rng.shuffle(rows)

    def project(columns, nuisance, weights):
        basis = []
        for row in nuisance + columns:
            v = list(map(float, row))
            for q in basis:
                c = math.fsum(x*y*w for x, y, w in zip(v, q, weights))
                v = [x - c*y for x, y in zip(v, q)]
            length = math.sqrt(math.fsum(x*x*w for x, w in zip(v, weights)))
            if length > 1e-10:
                basis.append([x/length for x in v])
        return basis

    n = len(cells)
    unit = [1]*n
    x = [[i == a for i, j in cells] for a in range(4)]
    z = [[j == b for i, j in cells] for b in range(3)]
    identity = [[i == j for i in range(n)] for j in range(n)]
    expected = []
    for i, (terms, other) in enumerate(((x, z), (z, x), (identity, x+z))):
        nuisance = project(other, [], unit)
        contrasts = project(terms, nuisance, unit)[len(nuisance):]
        basis = project(contrasts, [], [1/w for w in precision])
        ss = math.fsum(math.fsum(a*b for a, b in zip(c, means))**2 for c in basis)
        expected.append(("G", i, len(basis), ss))
    for kib in (96, 8192):
        peaks = []
        for copies in (1, 40):
            out = invoke(runner, path, rows*copies, kib, "effects", "gaps")
            tag, peak = out.pop()
            assert tag == "P" and int(peak) <= kib*1024
            peaks.append(int(peak))
            compare(out[:3], [(label, i, df, copies*ss) for label, i, df, ss in expected])
            count = n*(n-1)//2
            compare(out[3:4], [("L", n, count, n-1)])
            differences = sorted(abs(x-y) for i, x in enumerate(means) for y in means[i+1:])
            actual = sorted((tag, abs(float(est)), float(raw), adj) for tag, est, raw, adj in out[4:])
            compare([(tag, est, adj) for tag, est, raw, adj in actual],
                    [("D", diff, 1-(1-raw)**count)
                     for diff, (_, _, raw, _) in zip(differences, actual)])
        assert peaks[0] == peaks[1], peaks
    print("Incomplete Type III, Scheffe rank and Sidak comparisons matched at both budgets")


def check_type_iv(runner, path, seed):
    # Keep the final row and column so both ordered comparisons have
    # common cells. Solve the two-contrast test in cell means directly.
    rng = random.Random(seed)
    omit = rng.sample([(i, j) for i in range(2) for j in range(2)], rng.randint(1, 3))
    rows, means, variance = [], {}, {}
    for i in range(3):
        for j in range(3):
            if (i, j) in omit:
                continue
            group = [(i, j, 0, rng.uniform(-5, 5), rng.randint(1, 3), rng.randint(1, 4))
                     for _ in range(rng.randint(3, 8))]
            rows.extend(group)
            variance[i, j] = 1 / sum(f*w for _, _, _, _, f, w in group)
            means[i, j] = sum(y*f*w for _, _, _, y, f, w in group) * variance[i, j]
    rng.shuffle(rows)
    expected = []
    for axis in (0, 1):
        def cell(i, j):
            return (i, j) if axis == 0 else (j, i)
        shared = [{j for j in range(3) if cell(i, j) in means} for i in range(2)]
        delta, diag = [], []
        for i, levels in enumerate(shared):
            delta.append(sum(means[cell(i, j)] - means[cell(2, j)] for j in levels) / len(levels))
            diag.append(sum(variance[cell(i, j)] + variance[cell(2, j)] for j in levels) / len(levels)**2)
        cov = sum(variance[cell(2, j)] for j in shared[0] & shared[1]) / (len(shared[0])*len(shared[1]))
        x, y = delta
        a, b = diag
        expected.append((b*x*x - 2*cov*x*y + a*y*y) / (a*b - cov*cov))
    for kib in (96, 8192):
        peaks = []
        for copies in (1, 40):
            out = invoke(runner, path, rows*copies, kib, "effects", "type_iv")
            tag, peak = out.pop()
            assert tag == "P" and 0 < int(peak) <= kib*1024
            peaks.append(int(peak))
            compare(out, [("V", i, 2, copies*ss) for i, ss in enumerate(expected)])
        assert peaks[0] == peaks[1], peaks
    print("Weighted Type IV shared-cell tests matched at both budgets")


def check_three(runner, path, seed):
    # Keep the final A and B levels intact; omit cells only in the first C slice.
    rng = random.Random(seed)
    omit = rng.sample([(a, b) for a in range(2) for b in range(2)],
                      rng.randint(1, 3))
    rows, means, inv = [], {}, {}
    for a in range(3):
        for b in range(3):
            for c in range(2):
                if c == 0 and (a, b) in omit:
                    continue
                group = [(a, b, c, rng.uniform(-5, 5), rng.randint(1, 3),
                          rng.randint(1, 4)) for _ in range(rng.randint(3, 8))]
                rows.extend(group)
                mass = sum(f*w for _, _, _, _, f, w in group)
                inv[a, b, c] = 1 / mass
                means[a, b, c] = sum(y*f*w for _, _, _, y, f, w in group) * inv[a, b, c]
    rng.shuffle(rows)

    def joint(vectors):
        rhs = [sum(w*means[cell] for cell, w in v.items()) for v in vectors]
        sol, k = rhs[:], len(vectors)
        cov = [[sum(a*vectors[j].get(cell, 0)*inv[cell]
                    for cell, a in vectors[i].items())
                for j in range(k)] for i in range(k)]
        for i in range(k):
            p = max(range(i, k), key=lambda r: abs(cov[r][i]))
            cov[i], cov[p], sol[i], sol[p] = cov[p], cov[i], sol[p], sol[i]
            q = cov[i][i]
            cov[i] = [v/q for v in cov[i]]
            sol[i] /= q
            for r in range(k):
                if r != i:
                    q = cov[r][i]
                    cov[r] = [v - q*w for v, w in zip(cov[r], cov[i])]
                    sol[r] -= q*sol[i]
        return sum(d*s for d, s in zip(rhs, sol))

    a_vec = []
    for a in (0, 1):
        shared = [(b, c) for b in range(3) for c in range(2)
                  if (a, b, c) in means and (2, b, c) in means]
        n, v = len(shared), {}
        for b, c in shared:
            v[a, b, c] = 1/n
            v[2, b, c] = -1/n
        a_vec.append(v)
    ab_vec = []
    for a in (0, 1):
        for b in (0, 1):
            common = [c for c in range(2) if all((i, j, c) in means
                      for i, j in ((a, b), (a, 2), (2, b), (2, 2)))]
            n, v = len(common), {}
            for c in common:
                v[a, b, c] = 1/n
                v[a, 2, c] = -1/n
                v[2, b, c] = -1/n
                v[2, 2, c] = 1/n
            ab_vec.append(v)
    ss_a, ss_ab = joint(a_vec), joint(ab_vec)
    for kib in (96, 8192):
        peaks = []
        for copies in (1, 40):
            out = invoke(runner, path, rows*copies, kib, "effects", "three")
            tag, peak = out.pop()
            assert tag == "P" and 0 < int(peak) <= kib*1024
            peaks.append(int(peak))
            compare(out, [("V", 0, 2, copies*ss_a),
                          ("V", 3, 4, copies*ss_ab)])
        assert peaks[0] == peaks[1], peaks
    print("Weighted three-way Type IV A and AB tests matched at both budgets")


def check_paths(runner, path, seed):
    """Dense two-variable KKT solution, independent of the sparse iteration."""
    rng = random.Random(seed + 170000)
    rows = []
    groups = [[], [], []]
    for i in range(360):
        role = rng.choice((0, 0, 0, 0, 1, 2))
        z = rng.randrange(2)
        x = rng.uniform(-2, 3) + z
        y = 4 + 2 * x + (1 if not role else -0.75) * z + rng.gauss(0, 1)
        f, w = rng.choice((1, 2.9, 3)), rng.choice((0.5, 1, 2))
        if i % 23 == 0:
            x = None
        elif i % 37 == 0:
            w = 0
        else:
            groups[role].append((x, z, y, int(f), w * int(f)))
        rows.append((role, z, x, y, f, w))
    train, valid, test = groups

    def loss(data, b, average=False):
        s = math.fsum(m * (y - b[0] - b[1]*x - b[2]*z)**2 for x, z, y, _, m in data)
        return s / math.fsum(row[-1] for row in data) if average else s

    def solve(data, l1, l2, active=(0, 1)):
        mass = math.fsum(r[-1] for r in data)
        n = sum(r[3] for r in data)
        mean = [math.fsum(r[j]*r[-1] for r in data) / mass for j in range(3)]
        def cross(i, j):
            return math.fsum((r[i]-mean[i])*(r[j]-mean[j])*r[-1] for r in data)
        a, d, c = cross(0, 0), cross(1, 1), cross(0, 1)
        u, v = cross(0, 2), cross(1, 2)
        t, h = l1 * math.sqrt(a/(n-1)), l1 * math.sqrt(d/(n-1))
        a, d = (1+l2)*a, (1+l2)*d
        # Enumerate the two slopes' possible signs and solve each face.
        for i in ((0, 1, -1) if 0 in active else (0,)):
            for j in ((0, 1, -1) if 1 in active else (0,)):
                p, q = u-i*t, v-j*h
                if i and j:
                    b, e = (p*d-q*c)/(a*d-c*c), (q*a-p*c)/(a*d-c*c)
                else:
                    b, e = p/a if i else 0, q/d if j else 0
                if i*b < 0 or j*e < 0:
                    continue
                if not i and 0 in active and abs(u-c*e) > t:
                    continue
                if not j and 1 in active and abs(v-c*b) > h:
                    continue
                return mean[2]-mean[0]*b-mean[1]*e, b, e
        raise AssertionError("no KKT face")

    def cv(*args):
        return math.fsum(loss(train[k::3], solve([r for i, r in enumerate(train) if i % 3 != k], *args))
                         for k in range(3))

    grid = (4000, 250, 40, 0)
    betas = [solve(train, l1, 0.25) for l1 in grid]
    want = [('R', l1, loss(train, b), cv(l1, 0.25)) for l1, b in zip(grid, betas)]
    best = min(range(len(grid)), key=lambda j: want[j][-1])
    b = betas[best]
    want.append(('B', best, *b, loss(valid, b, True), loss(test, b, True)))
    first = min((0, 1), key=lambda j: loss(valid, solve(train, 0, 0, (j,))))
    for j, active in ((first, (first,)), (1-first, (0, 1))):
        want.append(('F', j, loss(valid, solve(train, 0, 0, active), True), cv(0, 0, active)))
    for kib, encoding in ((96, "class"), (8192, "numeric")):
        compare(invoke(runner, path, rows, kib, "path", encoding), want)


def check_selection(runner, path, seed):
    # Independent normal-equation refits. The original design determines
    # complete cases, including when the third predictor leaves the model.
    rng = random.Random(seed)
    rows = []
    for i in range(60):
        g, b, x = (rng.gauss(0, 1) for _ in range(3))
        y = 2 + 3*g - 1.5*b + rng.gauss(0, .4)
        rows.append((g, b, None if i % 10 == 9 else x, y, 1 + i % 2, .5 + (i % 6)*.25))
    sample = [r for r in rows if r[2] is not None]
    weights = [r[4] * r[5] for r in sample]
    freq = sum(r[4] for r in sample)

    def fit(mask):
        cols = [j for j in range(3) if mask & (1 << j)]
        k = len(cols) + 1
        points = [[1.0] + [r[j] for j in cols] + [r[3]] for r in sample]
        m = [[math.fsum(w*v[a]*v[b] for w, v in zip(weights, points))
              for b in range(k+1)] for a in range(k)]
        for c in range(k):
            p = max(range(c, k), key=lambda r: abs(m[r][c]))
            m[c], m[p] = m[p], m[c]
            m[c] = [v / m[c][c] for v in m[c]]
            for r in range(k):
                if r != c:
                    m[r] = [x - m[r][c]*v for x, v in zip(m[r], m[c])]
        beta = [r[-1] for r in m]
        sse = math.fsum(w * (v[-1] - math.fsum(a*b for a, b in zip(beta, v)))**2
                        for w, v in zip(weights, points))
        return sse, freq - k

    def probability(f, df):
        # F(1,df) = t(df)^2. Substituting t=sqrt(df)*tan(theta) gives
        # the integral of cos(theta)^(df-1), evaluated by reduction.
        def area(theta):
            c, s = math.cos(theta), math.sin(theta)
            v = theta if df % 2 else s
            for k in range(2 if df % 2 else 3, df, 2):
                v = (s * c**(k-1) + (k-1)*v) / k
            return v
        return 1 - area(math.atan(math.sqrt(f/df))) / area(math.pi/2)

    models = [fit(mask) for mask in range(8)]
    for direction in ("forward", "backward", "stepwise"):
        mask = 7 if direction == "backward" else 0
        expected = []
        for _ in range(10):
            trials = []
            for j in range(3):
                included = bool(mask & (1 << j))
                if (included and direction == "forward") or (not included and direction == "backward"):
                    continue
                bigger, df = models[mask | (1 << j)]
                smaller, _ = models[mask & ~(1 << j)]
                f = (smaller - bigger) / (bigger / df)
                p = probability(f, df)
                if (p > .10 if included else p <= .05):
                    trials.append((not included, f if included else -f, j))
            if not trials:
                break
            entering, signed, j = min(trials)
            expected.append(("S", j, int(entering), abs(signed)))
            mask ^= 1 << j
        expected.append(("A", *(int(bool(mask & (1 << j))) for j in range(3)), len(sample)))
        for kib in (96, 8192):
            compare(invoke(runner, path, rows, kib, "selection", direction), expected)
    print("Forward, backward and stepwise paths matched independent weighted refits")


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
            check_influence(runner, path, args.seed)
            check_glm(runner, path, args.seed)
            check_effects(runner, path, args.seed)
            check_gaps(runner, path, args.seed)
            check_type_iv(runner, path, args.seed)
            check_three(runner, path, args.seed)
            check_selection(runner, path, args.seed)
            check_paths(runner, path, args.seed)
            check_persistence(runner, path)
            check_stored_formats(runner, path)
            check_stored_weighting(runner, path, args.seed)
            check_observed(runner, path, args.seed)
            check_joint_nb(runner, path, args.seed)
            check_inference(runner, path, args.seed)
    label = f"replay={args.replay}" if args.replay else f"seed={args.seed}"
    print(f"Statistical streams matched {checked} reference cases, {label}")


if __name__ == "__main__":
    main()
