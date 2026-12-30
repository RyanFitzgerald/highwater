# Highwater release benchmarks

## Local measurements

On December 27, 2026, the locally signed Release app ran on macOS 26.6.2, Apple M4 Pro, 48 GiB, AC power, Low Power Mode off and normal thermal state. The first phase 7 build used Xcode 27.3. The app watched a temporary 64 KiB log and reported the correct live total. No inspector, command registration or network helper was active. Tests and compilation ran elsewhere on the same Mac.

The external sampler in Scripts/Benchmarks/idle took 31 samples in 30.005 seconds after 10 seconds of warm-up. It measured 0.1592% mean CPU, 21.641 MiB median footprint, 23.173 MiB p95 and peak, 0 package idle wakeups per second, 1.1998 interrupt wakeups per second and 0.0000 MiB physical writes during the measurement. It saw 6 threads and 21 descriptors throughout. The system process estimate was 819. The app observed 558 processes at exit. This sample does not cover initial writes or a full minute of history.

The clean phase 7 build repeated the same check on the same Mac with a live 65,536-byte project, AC power, normal thermal state and Low Power Mode off. It measured 0.0512% mean CPU, 20.595 MiB median footprint, 21.001 MiB p95 and peak, 0 package idle wakeups per second, 0.2000 interrupt wakeups per second and 0.0000 MiB physical writes. There were 31 samples over 30.0002 seconds. Threads stayed at 7 and descriptors at 21. The system process estimate was 740. The app observed 493 processes at exit. The app bundle occupied 19 MiB. Background load differed between the two runs.

A separate Release test of nettop used 13 samples over 65 seconds. The helper averaged 0.159% of one core and peaked at 2,998,512 bytes. Its test host plus the helper averaged 0.163% and peaked at 10,584,928 bytes. No test traffic was generated. Do not add these numbers to the app result.

## Extended checks on December 27

The two isolated, ad hoc signed Release apps started at about 20:24:49 EST on the same M4 Pro. Each watched its own 64 KiB temporary project on APFS. The test used the phase 7 build with benchmark options, before MCP and the quit fix. Both apps ran at the same time as other tests and builds. The Mac had AC power and about 808 processes. Both inspectors stayed closed. Each sampler started after ten seconds and recorded 601 points.

| Process | CPU, one core | Median MiB | p95 MiB | Peak MiB | Interrupt wakeups/s | Writes MiB | First and last descriptors |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Network off | 0.0861% | 20.595 | 25.204 | 25.313 | 0.5517 | 0.0156 | 21 / 21 |
| Network on, app | 0.0907% | 20.610 | 25.392 | 25.438 | 0.5650 | 0.0156 | 24 / 24 |
| Network helper | 0.1784% | 3.281 | 4.578 | 4.688 | 0.0667 | 0 | 4 / 4 |
| App and helper together | 0.2691% | 24.110 | 29.689 | 29.986 | 0.6317 | 0.0156 | 28 / 28 |

All package idle wakeup counts were zero. The intervals were 600.0008 s and 600.0007 s. The helper PID remained stable. These results cover resource cost. The app with the helper did not quit after the interval. AppKit waited for a reply on its modal run loop. The test processes were stopped and the private fixture removed. That run did not supply an exit coverage report.

After the fix, a separate 50 s Release launch with network monitoring enabled exited normally. Its helper also exited. The app reported 65,536 live bytes, partial network coverage and zero helper retries. The 30.005 s measurement inside that check recorded 0.5986% combined CPU and 29.267 MiB combined p95. This short check verifies shutdown. The ten-minute measurements above predate the fix.

The [disk workload report](DISK-RESULTS.md) describes independent Release collector measurements. A separate hosted Debug test ran two concurrent 1 MiB/s log writers in temporary projects. The test compared the live model with allocated blocks after each write at 100 ms intervals. Maximum delays were 5.059 s with the file held open and 1.622 s when closed between writes. Allocation can stay unchanged across writes. No CPU or file activity trace was collected for these writers. A separate Debug test mounted and rendered the demo popover into an offscreen window 30 times after one warm-up.

## Qualification matrix

Short checks do not establish the longer release targets.

| Test | Release target | Actual | Status |
| --- | --- | --- | --- |
| First usable menu | ≤1 s from launch, also during initial indexing | — | Unmeasured |
| Warm menu | p95 ≤150 ms over 30 opens. No collector stall over 50 ms on the main thread | 43.33 ms p95 for offscreen rendering | Input and main thread profiling open |
| Idle, network off, 600 s | Mean CPU ≤0.5%, median footprint ≤50 MiB, p95 ≤75 MiB, mean idle wakeups ≤3/s. Aim for ≤5 MiB written. No repeated directory walks | 0.0861% CPU, 20.595 MiB median, 25.204 MiB p95 | Counters passed. File trace open |
| Idle, network on, 600 s | Combined mean CPU ≤1%, combined p95 footprint ≤100 MiB. Report helper separately | 0.2691% CPU, 29.689 MiB combined p95 | Cost passed. See shutdown note |
| Initial index, cold | Record time and peak separately for 10 projects, 100,000 files, 10,000 child directories | 1.163 s on first pass, metadata cache uncontrolled | Cold storage open |
| Initial index, warm | Same dataset. ≤60 s and peak footprint ≤120 MiB | 1.135 s, 9.563 MiB peak | Collector passed |
| Open descriptor, 300 appends | p95 visible delay ≤7 s, mean CPU ≤1%. No clean sibling scans | 4.146 s p95 | Model delay passed. CPU and trace open |
| Close after each append, 300 appends | Same limits | 1.614 s p95 | Model delay passed. CPU and trace open |
| Churn, 12,000 operations in 120 s | Mean CPU ≤5%, p95 footprint ≤100 MiB. Converge within 30 s or show reconciliation | 0.2644% CPU, 4.063 MiB p95, recovery in 0.533 s | Collector passed |
| Wide directory | 100,000 siblings. Bounded queue, delayed coverage visible, second project serviced | Queue peak 2, small project p95 4.807 s, wide recovery 37.708 s | Collector passed |
| Soak, 2 h | Final settled median within 10 MiB of the first. Store ≤128 MiB. No growth in descriptors, tasks or helpers | — | Unmeasured |

## Record each run

Use the signed Release app on local APFS without a debugger. Record the revision, build, chip, RAM, macOS version, filesystem, power source, Low Power Mode, thermal state, process count, selected projects, network setting, open windows, warm-up, start time, elapsed time and sample count. Repeat on macOS 14 and on a 16 GiB Apple silicon Mac when available. Record a missed target before profiling. Keep the original result and the result after a fix.

Run from the repository root. Use Activity Monitor to find the current PID of Highwater and each resident helper. Replace the example shell variables with those PIDs. Exclude the benchmark tools from the measured group. Close all Highwater windows for idle runs. Wait for the index to become live and CPU to settle. Keep the workload and hardware the same between idle runs.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
Scripts/Benchmarks/measure 10 "$APP_PID"
Scripts/Benchmarks/measure --full 600 "$APP_PID"
Scripts/Benchmarks/measure --full 600 "$APP_PID" "$HELPER_PID"
```

The first command is a short check. Use the third command only after the network beta passes validation and the helper starts. If the helper exits, record the gap and discard the combined run. Do not report a zero for a missing helper.

The external sampler compiles a temporary C program with the installed SDK. It samples one to eight distinct same-user PIDs at one-second intervals, including both endpoints. Intervals over 60 s require `--full`. The maximum is 7,200 s. It aborts on identity change, counter reset, inaccessible PID or a missed deadline. Discard runs interrupted by sleep or a change in the helper set.

- CPU is the change in user and system Mach ticks from `proc_pid_rusage`, converted with `mach_timebase_info`, divided by elapsed seconds and multiplied by 100. One full core is 100%.
- Footprint is `ri_phys_footprint` in binary MiB. Combine simultaneous samples before sorting. The median averages the two middle values for even counts. The p95 is the value at one-based rank `ceil(0.95 × n)`. The reported peak is the largest sample. Use Instruments to check brief peaks between samples.
- Record package idle wakeups and interrupt wakeups separately. The idle rate uses the change in `ri_pkg_idle_wkups` per second. Writes use the change in `ri_diskio_byteswritten`. These are kernel counters. Check Energy Log and File Activity for wakeup causes, logical writes and repeated scans.
- The sampler reports first and last thread and descriptor counts. A value of −1 means unavailable. For the soak, check Swift tasks, allocations and helpers separately in Instruments. Inspect the database and all side files together.

## Temporary workloads

Run the small tests before a large test. The smoke command prints a private temporary directory. Add its `project` child in Highwater during the preparation interval. Confirm a live baseline. Check the measured increase and the later truncation against the printed allocated bytes. Remove the temporary watch before cleanup. Do not put other files in this directory.

```sh
/usr/bin/python3 -B Scripts/Benchmarks/test_fixture.py
Scripts/Benchmarks/fixture.py smoke --prepare 30 --hold 30
Scripts/Benchmarks/fixture.py append-close --prepare 30 --hold 30
```

The generator never accepts a destination. It creates its own private directory and records entry identities. Cleanup uses relative descriptors, checks identity, refuses symbolic links and removes only known entries. Unexpected files stay in place. If cleanup stops, inspect the printed temporary directory manually. The workload makes no change to Highwater settings. Remove temporary projects from Highwater separately.

Small runs have limits of 1,024 created entries, 2 MiB of payload and 150 s. Full runs require `--full` and have limits of 112,000 created entries, 512 MiB of payload and 720 s. Directory metadata and allocation rounding can use more space than the payload. The generator checks for a 12 GiB free-space margin plus remaining payload. Preparation and final pauses each have a 120 s limit. Cleanup can take additional time. Use injected pressure and capacity for emergency tests. Never create a real low-space condition.

### Full workloads

Use a second terminal for the external sampler. Start the measurement at the end of preparation. Confirm the active interval from the first and last timestamps. Reject a run if the interval, workload or coverage is incomplete.

```sh
Scripts/Benchmarks/fixture.py index --full --hold 120
Scripts/Benchmarks/fixture.py append-open --full --prepare 45 --hold 30
Scripts/Benchmarks/fixture.py append-close --full --prepare 45 --hold 30
Scripts/Benchmarks/fixture.py churn --full --prepare 45 --hold 45
Scripts/Benchmarks/fixture.py wide --full --prepare 45 --hold 30
```

1. For the index, select all ten `project-*` folders. Each contains 1,000 directories with ten one-byte regular files each. Time from confirmation until all ten roots are live. Use a fresh index for each run. Repeat on the same cached files for the warm run. A newly generated fixture may already be cached. Mark cold storage unmeasured unless the cold state is verified.
2. For the log, monitor `project`. The open mode opens the log before preparation and holds its descriptor through the last write. Repeat with `--open-after-watch` to open it after preparation. The close mode reopens and closes the file for each append. Both full runs append 1 MiB once a second for five minutes. Small runs append 4 KiB. Record the first visible total that covers each printed allocation. Use the difference from the initial 4 KiB log. Account for coalesced updates. Report missing observations. Check File Activity for scans of the unchanged `clean` sibling.
3. Churn alternates a file creation and removal at 100 operations/s. Confirm event activity, queue depth and final zero bytes in `project`. A zero without observed activity gives no evidence of convergence.
4. For the wide test, monitor `project` first. Add `wide` when appends start. Inspect the second project's update latency, queue depth and coverage while the first directory is busy.
5. For menu timing, capture the input event and the first usable frame with Instruments or a timestamped screen recording. Use 30 warm opens. Inspect the main thread with Time Profiler. Pipe one measured latency in milliseconds per line to `Scripts/Benchmarks/latency.py`. Use the same method for append latency. The fixture cannot observe the UI.
6. For the soak, run `Scripts/Benchmarks/measure --full 7200 "$APP_PID"` with all resident helpers. Leave the first and last ten minutes quiet. Between these intervals, repeatedly run the bundled CLI with `run -- /bin/sleep 15` from a selected test checkout and let each run end. Record the cycle count. Check task, helper and descriptor counts throughout.

### Virtual input

`Scripts/Benchmarks/fixture.py replay` streams 64 tab-separated rows with a project number, directory, file name and allocated bytes. Add `--full` for one million virtual entries. Pipe this output to a replay consumer. The stream is bounded by row count and 60 s. It creates no fixture tree. Counting the rows only checks the generator. A consumer must apply the entries to a test index before reporting an index result.

## Harness verification

On macOS 26.6.2 with Apple M4 Pro and 48 GiB RAM, the short sampler ran against a disposable process. The small index, open, close, churn, wide, smoke and replay generators completed. The cleanup and cap tests passed. No release threshold was evaluated in these checks.

### Phase 9 idle check

The ad hoc signed universal Release build ran on the same M4 Pro with 48 GiB of RAM, macOS 26.6.2, normal thermals, AC power and Low Power Mode off. The app used the isolated 64 KiB project with its inspector closed and the network helper disabled. App grouping was active. The external sampler estimated 831 processes. Highwater reported 563 process observations at exit. Other builds and tests ran on the same Mac.

After ten seconds of warm-up, 31 samples over 30.0035 seconds showed 0.1269% mean CPU, 22.813 MiB median footprint, 23.266 MiB p95 and peak, 0 package idle wakeups per second, 0.2333 interrupt wakeups per second and 0 MiB of physical writes. The first and last descriptor counts were 21. This is a short check. The extended measurements above cover the earlier build.

## Phase 10 idle check

A 30.006 second sample of the Release build with network monitoring on used the M4 Pro described above. The app watched one temporary 64 KiB project and observed 616 processes. The app used 0.1243% of one core and its helper used 0.3815%. Their combined footprint was 26.610 MiB at the median and 26.907 MiB at peak. The helper stayed live with no retries. This short idle check does not measure scrolling, scans or sustained load.

## Highwater 2 development build, December 29, 2026

These measurements used an Apple M4 Pro with 48 GiB RAM, macOS 26.6.2 and Xcode 27.3. CPU is a percentage of one core. Footprint and physical writes use MiB. Each pair of Release apps ran concurrently on AC power with Low Power Mode off, separate temporary 64 KiB projects, closed inspectors and no registration service. Each external sampler started after ten seconds. The network test includes one `nettop` helper. The installed app, builds and tests were also running. Process counts varied. These samples do not isolate the effect of any one change.

### Reference and initial idle tests

| Build and network mode | Seconds | Initial process estimate | Mean CPU | Median MiB | p95 MiB | Writes MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Phase 14, off | 30 | 779 | 0.1404% | 22.173 | 22.813 | 0.000 |
| Phase 14, on | 30 | 779 | 0.6912% | 27.564 | 28.204 | 0.000 |
| Highwater 2 before tuning, off | 600 | 1,068 | 0.2626% | 33.235 | 35.657 | 6.406 |
| Highwater 2 before tuning, on | 600 | 1,069 | 0.7269% | 38.548 | 41.970 | 6.500 |

The short reference sample does not cover a full history cycle. The first ten-minute run missed the network-off CPU and write limits. It had zero package idle wakeups and 0.4483 interrupt wakeups per second. File descriptors stayed at 21. With network on, the app used 0.2815% CPU and the helper used 0.4453%. The combined figures use unrounded inputs. App and helper descriptors stayed at 24 and 4.

The tuned build reduces process sampling when the inspector is hidden and no run needs detail. It batches routine process observations with minute readings and flushes them on other events. Live observations remain visible in memory. An unexpected exit can lose recent routine observations.

### Disk and transfer checks

- `Scripts/Benchmarks/disk-stress index --full` used ten projects, 10,000 directories, 100,000 files and 409,600,000 allocated bytes. The first pass took 1.2762 s with a peak of 10.157 MiB. Cache state was uncontrolled. The warm pass took 1.2032 s and peaked at 10.032 MiB. Both passed the index targets.
- The isolated Release disk engine handled 12,000 changes in 120.0004 s. Mean CPU was 0.3543%, p95 footprint was 4.235 MiB and the index settled in 0.9057 s. The final allocation was zero. These results cover the disk engine alone.
- The hosted Debug append test ran two writers for 300.431 s with 300 observations each. The open file had a p95 delay of 4.442 s and a maximum of 5.059 s. The file closed after each write had a p95 delay of 1.619 s and a maximum of 1.719 s. Both passed the seven-second p95 target for model updates. Display latency, CPU during appends and repeated directory walks still need separate traces.
- The Release loopback test counted 2,097,196 bytes in each direction. The external-only view gave incomplete coverage and did not assign the loopback bytes to external traffic. The separate helper test measured 0.4181% CPU and 4,309,256 bytes peak footprint. No payload left the Mac.

### Six MCP clients

The hosted Debug test starts a temporary registration service with read access and no active collectors. It measures the test host alone, then the host and six bundled stdio helpers in three modes, then the host after all helpers exit. Each interval lasts 15 seconds. In query mode each client asks for health once a second. In subscription mode each client subscribes to `highwater://events` and receives an initial notification. The Python driver and external sampler are excluded. These totals include XCTest overhead. Do not add them to the Release results.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
TEST_RUNNER_HW_MCP_COST=1 xcodebuild -project Highwater.xcodeproj -scheme Highwater \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath .build-local/client-cost \
  test -only-testing:HighwaterIntegrationTests/AgentTests/testClientCost
```

| Service state | Mean CPU | Median MiB | p95 MiB |
| --- | ---: | ---: | ---: |
| Before connection | 0.1923% | 21.985 | 22.329 |
| Six idle clients | 0.1817% | 32.581 | 32.581 |
| Six health calls per second | 0.8321% | 37.190 | 39.034 |
| Six subscriptions | 0.2992% | 39.206 | 39.315 |
| After disconnection | 0.1921% | 22.501 | 22.516 |

Six idle helpers added about 10.6 MiB at the median. The small CPU difference is within observed variation. Queries added 0.64 percentage points of CPU and subscriptions added 0.11 points compared with the initial test host. The slowest of 16 batches of six health queries took 12.05 ms. All helpers exited cleanly. The final median was 0.516 MiB above the initial value. This short check covers a quiet event stream. It does not establish steady-state cost under a heavy stream of events.

### Ten-minute idle repeat after tuning

The same protocol used 601 samples per mode. Both samplers estimated 1,204 processes at startup. Both apps observed 449 processes at exit, compared with 965 and 975 at the end of the initial runs. The background workload fell during the repeat. The results include that change. The build under test used the final sampling and persistence code. The last demo and chart edits were built separately.

| Mode | Mean CPU | Median MiB | p95 MiB | Peak MiB | Writes MiB | Interrupt wakeups/s | File descriptors |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off, app | 0.1690% | 22.126 | 27.173 | 27.813 | 0.6094 | 0.3633 | 21 to 21 |
| On, app | 0.1833% | 22.782 | 26.438 | 26.923 | 0.5938 | 0.3467 | 24 to 24 |
| On, helper | 0.1531% | 3.344 | 3.344 | 3.344 | 0 | 0.0633 | 4 to 4 |
| On, combined | 0.3363% | 26.126 | 29.657 | 30.095 | 0.5938 | 0.4100 | 28 to 28 |

Both modes met the proposed ten-minute idle limits on this Mac. Package idle wakeups were zero. Both apps reported a live 65,536-byte project. The helper reported live coverage and no retries. Repeat on a stable, process-heavy workload to separate the effect of tuning from changes in load.

### Menu and outstanding measurements

The hosted Debug test rendered a healthy demo menu offscreen 30 times after warm-up. The p95 was 31.51 ms from host creation to bitmap capture. This excludes status-item activation and display presentation. The launch-to-first-menu time, 30 actual warm opens and main-thread stall limit still need a trace. Repeat the two-hour soak and five-day normal-use trial before release qualification. See the [verification instructions](README.md#verification) for test commands.
