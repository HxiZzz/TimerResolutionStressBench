"""Fused report for TimerResolutionStressBench (game-loaded stress runs).

Usage:
    python analysis/benchmark_report.py <stress_run_dir> [<run2> ...] [--out-dir DIR] [--tie-se 1.5]

Inputs (written by scripts/stress_run.ps1 + tools/sampler.exe):
    windows.csv, blocks.csv, samples.csv

Only samples that fall inside an active benchmark window (notes ok or crashed_partial)
of a valid block (ntstatus 0x00000000 and actual_ms == requested_ms) are counted.

Metrics per requested value (TimerResBenchmark-style Avg/STDEV + game-load metrics):
    avg_ms            arithmetic mean over every valid sample        (TimerResBenchmark "Avg")
    stdev_ms          sample standard deviation over every sample   (TimerResBenchmark "STDEV")
    mean_ms           mean of per-block means (each 1.5 s block weights equally)
    se_ms             standard error of the block means
    block_cv          block SD / mean  (block-to-block stability)
    median_ms         median over every valid sample (typical latency)
    p90/p95/p99_ms    percentiles over every valid sample (tail latency)
    spike_0p3_pct     share of samples with delta >= 0.30 ms
    spike_0p5_pct     share of samples with delta >= 0.50 ms
    spike_1p0_pct     share of samples with delta >= 1.00 ms
    mean_<MAP>        mean of block means per map (consistency across maps)
    round_spread_ms   per-round mean spread (max - min) across rounds
    round_wins        rounds in which this value had the lowest mean

Selection rule (competitive: low latency + stability):
    1. rank by mean_ms (lowest first)
    2. candidates whose mean_ms is within tie_se x SE(difference) of the best form a tie group
    3. inside the tie group compare, in order: stdev_ms -> spike_0p5_pct -> p99_ms -> block_cv
Outputs results.csv (all columns), results.txt (TimerResBenchmark-style 3 columns) and report.txt.
"""
import argparse
import csv
import math
import os
import statistics
import sys
from collections import defaultdict


def pct(sorted_vals, p):
    n = len(sorted_vals)
    if n == 0:
        return float("nan")
    idx = p * (n - 1)
    lo = int(idx)
    hi = min(lo + 1, n - 1)
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (idx - lo)


def load_run(run):
    """Return (by_req, meta). by_req[req] = list of block dicts; meta has windows/round winners."""
    wpath = os.path.join(run, "windows.csv")
    bpath = os.path.join(run, "blocks.csv")
    spath = os.path.join(run, "samples.csv")
    for p in (wpath, bpath, spath):
        if not os.path.exists(p):
            raise SystemExit(f"missing {p} - run scripts/stress_run.ps1 first")
    wins = []
    with open(wpath, encoding="utf-8-sig", newline="") as f:
        for w in csv.DictReader(f):
            if w.get("notes") in ("ok", "crashed_partial"):
                try:
                    wins.append((int(w["start_epoch_ms"]), int(w["end_epoch_ms"]), w["map"], int(w.get("round") or 0), w["notes"]))
                except (KeyError, ValueError):
                    continue
    with open(bpath, encoding="utf-8-sig", newline="") as f:
        blocks = {b["block_id"]: b for b in csv.DictReader(f)}
    assign = {}
    for bid, b in blocks.items():
        try:
            s, e = int(b["wall_start_epoch_ms"]), int(b["wall_end_epoch_ms"])
        except (KeyError, ValueError):
            assign[bid] = None
            continue
        best = None
        for w in wins:
            if min(e, w[1]) - max(s, w[0]) > 0.5 * (e - s):
                best = w
        assign[bid] = best
    by = defaultdict(list)
    with open(spath, encoding="utf-8-sig", newline="") as f:
        for r in csv.DictReader(f):
            b = blocks.get(r["block_id"])
            w = assign.get(r["block_id"])
            if b is None or w is None:
                continue
            if b.get("ntstatus") != "0x00000000" or b.get("actual_ms") != b.get("requested_ms"):
                continue
            try:
                t = int(r["wall_epoch_ms"])
                v = float(r["delta_ms"])
            except (KeyError, ValueError):
                continue
            if w[0] <= t <= w[1]:
                by[(b["requested_ms"], r["block_id"])].append(v)
    by_req = defaultdict(list)
    round_values = defaultdict(lambda: defaultdict(list))  # req -> round -> block means
    for (req, bid), a in by.items():
        if not a:
            continue
        a.sort()
        w = assign[bid]
        n = len(a)
        m = statistics.mean(a)
        by_req[req].append(dict(map=w[2], round=w[3], n=n, vals=a, mean=m, median=statistics.median(a),
                                 p95=pct(a, 0.95), p99=pct(a, 0.99)))
        round_values[req][w[3]].append(m)
    round_winners = defaultdict(int)
    for rnd in sorted({r for req in round_values for r in round_values[req]}):
        best_req, best_val = None, None
        for req in round_values:
            vals = round_values[req].get(rnd)
            if vals:
                mv = statistics.mean(vals)
                if best_val is None or mv < best_val:
                    best_req, best_val = req, mv
        if best_req is not None:
            round_winners[best_req] += 1
    meta = dict(stage=os.path.basename(os.path.abspath(run)), blocks=len(blocks),
                skipped_status=sum(1 for b in blocks.values() if b.get("ntstatus") != "0x00000000"),
                skipped_actual=sum(1 for b in blocks.values() if b.get("ntstatus") == "0x00000000" and b.get("actual_ms") != b.get("requested_ms")),
                wins=wins, round_winners=round_winners)
    return by_req, round_values, meta


def aggregate(all_by_req, all_rounds, all_winners):
    """all_rounds[req][(stage, round)] = list of block means."""
    rows = []
    for req in sorted(all_by_req, key=float):
        bl = all_by_req[req]
        allv = sorted(v for b in bl for v in b["vals"])
        n = len(allv)
        if n == 0:
            continue
        bmeans = [b["mean"] for b in bl]
        bmean = statistics.mean(bmeans)
        bsd = statistics.stdev(bmeans) if len(bmeans) > 1 else 0.0
        bse = bsd / math.sqrt(len(bmeans)) if len(bmeans) > 1 else 0.0
        med = statistics.median(allv)
        permap = defaultdict(list)
        for b in bl:
            permap[b["map"]].append(b["mean"])
        rmeans = [statistics.mean(v) for _k, v in sorted(all_rounds[req].items())]
        row = dict(
            requested_ms=float(req),
            blocks=len(bl),
            samples=n,
            avg_ms=round(statistics.mean(allv), 4),
            stdev_ms=round(statistics.stdev(allv) if n > 1 else 0.0, 4),
            mean_ms=round(bmean, 4),
            se_ms=round(bse, 4),
            block_sd_ms=round(bsd, 4),
            block_cv=round(bsd / bmean, 4) if bmean else 0.0,
            median_ms=round(med, 4),
            p90_ms=round(pct(allv, 0.90), 4),
            p95_ms=round(pct(allv, 0.95), 4),
            p99_ms=round(pct(allv, 0.99), 4),
            p995_ms=round(pct(allv, 0.995), 4),
            spike_0p3_pct=round(sum(1 for x in allv if x >= 0.30) / n * 100, 2),
            spike_0p5_pct=round(sum(1 for x in allv if x >= 0.50) / n * 100, 2),
            spike_1p0_pct=round(sum(1 for x in allv if x >= 1.00) / n * 100, 2),
            mad_ms=round(statistics.median(abs(v - med) for v in allv), 4),
            round_spread_ms=round(max(rmeans) - min(rmeans), 4) if len(rmeans) > 1 else 0.0,
            round_wins=int(all_winners.get(req, 0)),
        )
        for k, v in sorted(permap.items()):
            row["mean_" + k] = round(statistics.mean(v), 4)
            row["blocks_" + k] = len(v)
        rows.append(row)
    return rows


def select_best(rows, tie_se=1.5):
    """Lowest mean_ms wins. Candidates within tie_se x SE(difference) of the best are tied;
    then STDEV -> >=0.5ms spike rate -> P99 -> block CV decide."""
    if not rows:
        return None, [], "no candidates"
    by_mean = sorted(rows, key=lambda r: (r["mean_ms"], r["stdev_ms"]))
    best = by_mean[0]
    def se_diff(r):
        return math.sqrt(best["se_ms"] ** 2 + r["se_ms"] ** 2) if r is not best else 0.0
    tie = [r for r in rows if r["mean_ms"] - best["mean_ms"] <= tie_se * se_diff(r)]
    if len(tie) == 1:
        if len(by_mean) == 1:
            return best, tie, "only candidate"
        nxt = by_mean[1]
        gap = nxt["mean_ms"] - best["mean_ms"]
        return best, tie, "mean clearly lower than next candidate (gap %.4f ms > %.1f x SE %.4f)" % (gap, tie_se, math.sqrt(best["se_ms"] ** 2 + nxt["se_ms"] ** 2))
    tie = sorted(tie, key=lambda r: r["mean_ms"])
    for key, label in [("stdev_ms", "STDEV"), ("spike_0p5_pct", ">=0.5ms spike rate"), ("p99_ms", "P99"), ("block_cv", "block CV")]:
        order = sorted(tie, key=lambda r: (r[key], r["mean_ms"]))
        if order[0][key] < order[1][key]:
            return order[0], tie, "mean within %.1f x SE(difference) of the best; tie broken by lower %s" % (tie_se, label)
    return tie[0], tie, "statistically indistinguishable; kept lowest mean"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("runs", nargs="+", help="stress run directory (or several, pooled)")
    ap.add_argument("--out-dir", default="", help="write results.csv / results.txt / report.txt here (default: parent of last run)")
    ap.add_argument("--tie-se", type=float, default=1.5, help="tie threshold in SE(difference) units (default 1.5)")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    all_by_req = defaultdict(list)
    all_rounds = defaultdict(lambda: defaultdict(list))
    all_winners = defaultdict(int)
    metas = []
    for run in args.runs:
        by_req, round_values, meta = load_run(run)
        metas.append(meta)
        for req, bl in by_req.items():
            all_by_req[req].extend(bl)
        for req, d in round_values.items():
            for rnd, vals in d.items():
                all_rounds[req][(meta["stage"], rnd)].extend(vals)
        for req, c in meta["round_winners"].items():
            all_winners[req] += c
    if not all_by_req:
        raise SystemExit("no valid samples in the given run(s)")

    rows = aggregate(all_by_req, all_rounds, all_winners)
    best, tie, reason = select_best(rows, args.tie_se)
    rows_ranked = sorted(rows, key=lambda r: (r["mean_ms"], r["stdev_ms"]))

    out_dir = args.out_dir or os.path.dirname(os.path.abspath(args.runs[-1]))
    os.makedirs(out_dir, exist_ok=True)
    csv_path = os.path.join(out_dir, "results.csv")
    txt_path = os.path.join(out_dir, "results.txt")
    rep_path = os.path.join(out_dir, "report.txt")
    fields = sorted({k for r in rows_ranked for k in r})
    with open(csv_path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows_ranked)
    with open(txt_path, "w", encoding="utf-8") as f:
        f.write("RequestedResolutionMs,DeltaMs,StandardDeviation\n")
        for r in rows_ranked:
            f.write("%.4f,%.4f,%.4f\n" % (r["requested_ms"], r["avg_ms"], r["stdev_ms"]))

    lines = []
    lines.append("=== TimerResolutionStressBench fused report ===")
    for m in metas:
        lines.append("[%s] blocks=%d (status_bad=%d, actual_mismatch=%d) valid_windows=%d" % (
            m["stage"], m["blocks"], m["skipped_status"], m["skipped_actual"], len(m["wins"])))
    lines.append("")
    lines.append("=== ranked by mean of block means (ms, lower is better) ===")
    lines.append("req_ms  blocks samples   mean_ms   SE_ms  STDEV_ms  median_ms   p90_ms   p95_ms   p99_ms  >=0.3%  >=0.5% blockCV% roundWins")
    for r in rows_ranked:
        lines.append("%6.4f  %6d %7d %9.4f %7.4f %9.4f %9.4f %8.4f %8.4f %8.4f %7.2f %7.2f %8.1f %9d" % (
            r["requested_ms"], r["blocks"], r["samples"], r["mean_ms"], r["se_ms"], r["stdev_ms"], r["median_ms"],
            r["p90_ms"], r["p95_ms"], r["p99_ms"], r["spike_0p3_pct"], r["spike_0p5_pct"], r["block_cv"] * 100, r["round_wins"]))
    lines.append("")
    lines.append("=== ranked by simple sample Avg (TimerResBenchmark-style, lower is better) ===")
    lines.append("req_ms  samples    Avg_ms  STDEV_ms   P99_ms")
    for r in sorted(rows, key=lambda x: x["avg_ms"]):
        lines.append("%6.4f  %7d %9.4f %9.4f %8.4f" % (r["requested_ms"], r["samples"], r["avg_ms"], r["stdev_ms"], r["p99_ms"]))
    lines.append("")
    lines.append("=== per-map mean of block means ===")
    maps = sorted({k[5:] for r in rows for k in r if k.startswith("mean_")})
    lines.append("req_ms  " + "  ".join("%8s" % m for m in maps) + "   mapRange")
    for r in rows_ranked:
        mv = [r.get("mean_" + m) for m in maps if r.get("mean_" + m) is not None]
        lines.append("%6.4f  " % r["requested_ms"] + "  ".join("%8.4f" % r.get("mean_" + m, float("nan")) for m in maps)
                     + "  %8.4f" % ((max(mv) - min(mv)) if len(mv) > 1 else 0.0))
    lines.append("")
    lines.append("=== per-round stability (round_spread = max-min of round means) ===")
    lines.append("req_ms  rounds  wins  round_spread_ms")
    for r in rows_ranked:
        rounds_n = len(all_rounds["%.4f" % r["requested_ms"]] if ("%.4f" % r["requested_ms"]) in all_rounds else [1])
        lines.append("%6.4f  %6d  %4d  %14.4f" % (r["requested_ms"], rounds_n, r["round_wins"], r["round_spread_ms"]))
    lines.append("")
    if best is not None:
        lines.append("BEST: %.4f ms  (mean %.4f +/- %.4f ms, Avg %.4f, STDEV %.4f, median %.4f, P99 %.4f, >=0.5ms %.2f%%)" % (
            best["requested_ms"], best["mean_ms"], best["se_ms"], best["avg_ms"], best["stdev_ms"], best["median_ms"], best["p99_ms"], best["spike_0p5_pct"]))
        lines.append("Selection: " + reason)
        if len(tie) > 1:
            lines.append("Tie group (within %.1f x SE difference): " % args.tie_se + ", ".join("%.4f" % r["requested_ms"] for r in sorted(tie, key=lambda x: x["mean_ms"])))
    lines.append("")
    lines.append("Files written: " + ", ".join([csv_path, txt_path, rep_path]))
    text = "\n".join(lines)
    with open(rep_path, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    if not args.quiet:
        print(text)


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    main()
