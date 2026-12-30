#!/usr/bin/python3
"""Summarize measured milliseconds. Input has one latency per line in chronological order."""
import math
import statistics
import sys

samples = []
for line in sys.stdin:
    try:
        value = float(line)
    except ValueError:
        sys.exit("Expected one number of milliseconds per line")
    if len(samples) >= 10000 or not math.isfinite(value) or value < 0:
        sys.exit("Expected at most 10000 finite, nonnegative latencies")
    samples.append(value)
if not samples:
    sys.exit("No measurements")
samples.sort()
count = len(samples)
p95 = samples[math.ceil(0.95 * count) - 1]
print(f"n={count} median_ms={statistics.median(samples):.3f} p95_ms={p95:.3f} max_ms={samples[-1]:.3f}")
