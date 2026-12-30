# DiskKit Release stress checks

## Run the checks

Run these commands from the repository root on macOS. Run the small checks first.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
Scripts/Benchmarks/disk-stress
Scripts/Benchmarks/disk-stress index --full
Scripts/Benchmarks/disk-stress wide --full
Scripts/Benchmarks/disk-stress churn --full
```

Use `disk-stress all --full` to run all three full workloads in sequence. Each run builds DiskKit in Release mode in a private SwiftPM scratch directory. A separate Swift process uses the production DiskMonitor, FSEvents and a fresh SQLite index. The Python process creates the inputs and checks the results. No Highwater app, network helper or debugger is required.

Each workload uses a new private directory. The script accepts no destination. It uses the entry, payload, free space and time limits in [BENCHMARKS.md](BENCHMARKS.md). The largest data set on this Mac allocated 390.625 MiB for file data. Metadata, build files and SQLite use additional space. The script checks file identities during cleanup. It leaves changed or unknown entries in place. Inspect the printed path if cleanup fails.

## Measurements

Tested December 27, 2026 on an Apple M4 Pro with 48 GiB of RAM, local APFS, macOS 26.6.2 (25G83), Xcode 27.3 and Swift 6.4.4. These measurements used a development build of DiskKit. AC power was connected. Low Power Mode was off. Thermal state was normal at each start. The system had about 804 processes. Other builds and tests ran at the same time. Times below are EST.

These results cover the Release collector and its test process only. They exclude the workload generator, the app, its windows, history and other collectors. They do not qualify the signed app, menu timing, cold storage, macOS 14 or a 16 GiB Mac.

| Workload | Start | Measured seconds | Samples | Mean CPU, one core | Peak MiB | Writes MiB | Peak dirty paths |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First index | 20:27:08 | 1.1628 | 2 | 43.0722% | 9.829 | 3.5391 | 0 |
| Warm index | Same fixture | 1.1350 | 2 | 44.9713% | 9.563 | 3.5273 | 0 |
| Churn | 20:26:42 | 120.0004 | 121 | 0.2644% | 4.141 | 0.3047 | 1 |
| Wide directory | 20:29:33 | 60.0062 | 61 | 2.6776% | 3.891 | 0.0000 | 2 |

Start times refer to fixture setup. CPU and write counters cover the stated intervals. The host reads its own `proc_pid_rusage` v4 counters. CPU includes Swift reporting and uses Mach time conversion. Writes use `ri_diskio_byteswritten` and can omit later writeback. Peak is the kernel lifetime maximum physical footprint for the fresh process, including startup. For the timed write tests the host samples current footprint once per second, including both endpoints. The p95 uses nearest rank. The queue peak counts pending and batched paths across all roots. It includes increases between snapshots. The checks reject event loss, memory-only fallback, failed coverage and queue peaks above 4,096.

### Index

Each of ten projects had 1,000 child directories with ten one-byte files each. The script used a separate metadata walk and checked file counts, directory counts including each root and allocated bytes for each project. Both runs matched 100,000 files, 10,000 child directories and 409,600,000 allocated bytes in total. All initial deltas were zero. The time from the selection request to all ten live callbacks was 1.1626 s on the first run and 1.1348 s on the warm run. Each pass used a new process and database. The independent walk can warm the metadata cache before the first pass. The warm result met the 60 s and 120 MiB collector targets.

### Churn

The test started with one empty live project. It alternated 6,000 creates and 6,000 removals at 100 operations per second over 120.0003 s. DiskKit published 71 live updates during the writes and combined 6,176 duplicate notifications. A fresh live snapshot showed zero bytes and an empty queue 0.5332 s after the last removal. The independent walk found no files. The p95 footprint was 4.063 MiB. The collector met the 5% mean CPU, 100 MiB p95 and 30 s recovery limits. The cost interval excludes recovery.

### Wide directory

The first full test at 20:27:32 timed out while waiting for a callback after the last append. DiskKit had already reported 266,240 bytes for the small project. APFS allocated blocks in advance. A later write to those blocks can change the log length without changing its allocation. The revised test times each allocation increase and checks the final total independently.

On the rerun, the small project was live before the selection of the wide directory. The first log append occurred during warm-up of the wide directory. DiskKit counted 100,000 siblings in 0.8160 s. Two writes to an existing wide file forced repeat scans and a visible stale state with a reason. During the delay, the small project received four positive updates. Its open log received 60 appends of 4 KiB at one-second intervals. There were 18 distinct allocation increases. The p95 and maximum delay to a live callback were both 4.8068 s. This measures collector callbacks for allocation growth. It gives no UI latency result.

DiskKit completed four wide scans. Its last live callback for that directory came 37.7077 s after the last wide write. The recovered baseline had zero delta. The final independent counts matched 100,000 files and 8,192 bytes in the wide directory and 266,240 bytes in the small project. The p95 footprint was 3.860 MiB. The write counter read zero during this interval. The largest observed database plus WAL size was 201,888 bytes, compared with 1,079,328 bytes during churn and 2,067,160 bytes in the first index run.

## Verification and limits

All 16 DiskKit tests passed in Release mode with a separate SwiftPM scratch path. The overflow test injected 4,100 distinct paths. It confirmed a peak of 4,096 and recovery in a new epoch with zero initial delta. This injection is separate from the live FSEvents workloads. All four fixture checks passed. The default small suite also passed after the fixes.

The first small churn check found two SQLite side files after close. The test now creates and tracks the database, WAL and shared memory files before DiskKit starts. The reruns removed the fixtures. The reported store maximum in the script is the largest database plus WAL size at a callback. It excludes shared memory and is not a whole-app storage measurement.
