# Proposal: Memory Performance Benchmarking for SNP Feature Enablement

**Status:** Proposal, not implemented.  
**Goal:** Measure how much an SEV-SNP feature changes memory performance for a workload in the guest, separately from the cost of SEV-SNP itself.  
**First feature:** [Ciphertext hiding](../features/ciphertext-hiding.md) (`CIPHERTEXT_HIDING_DRAM`). The method is written so any later feature can be measured the same way by changing only the feature arm.  
**Output:** A report, not a pass/fail certification result. Thresholds can be added once there is baseline data across platforms.

---

## Contents

- [Configurations under test](#configurations-under-test)
- [Controlled variables](#controlled-variables)
- [Workloads and metrics](#workloads-and-metrics)
- [Run procedure](#run-procedure)
- [Statistics and reporting](#statistics-and-reporting)
- [Changes needed in sev_verify](#changes-needed-in-sev_verify)
- [Out of scope](#out-of-scope)

---

## Configurations under test

A plain comparison of "feature on" against "default guest" mixes two different costs: the cost of running as an SNP guest, and the cost of the feature. The method uses three arms so the two can be separated.

| Arm | Guest | Host setting | Guest policy | Check before measuring |
|---|---|---|---|---|
| **A** Default | Non-confidential KVM guest | `ciphertext_hiding_asids=0` | none | No `sev-guest` device. The guest's dmesg does not report SEV-SNP active. |
| **B** SNP | SEV-SNP guest | `ciphertext_hiding_asids=0` | `0x30000` | Attestation report `PLATFORM_INFO` bit 4 is **clear**. |
| **C** SNP + feature | SEV-SNP guest | `ciphertext_hiding_asids=1` | `0x1030000` | Attestation report `PLATFORM_INFO` bit 4 is **set**, policy bit 24 is set. |

The comparisons are:

| Delta | Answers |
|---|---|
| **C vs B** | Cost of the feature. **This is the primary result.** |
| B vs A | Cost of SEV-SNP without the feature. Context for the primary result. |
| C vs A | Total cost a user sees when moving a workload from a default guest to an SNP guest with the feature. |

Arm B must be produced by `ciphertext_hiding_asids=0`, not only by clearing policy bit 24. While the feature is enabled, KVM allocates SNP guests from the reserved ASIDs, so an SNP guest launched without bit 24 still gets ciphertext hiding. The per-run attestation check above is what confirms each arm is what it claims to be. A run whose check fails is discarded, not counted.

Two optional arms cover side effects of enabling the feature:

| Arm | Purpose |
|---|---|
| **A′** Default guest, `ciphertext_hiding_asids=1` | Does enabling the feature on the host change performance for guests that do not use it? |
| **H** Host-only runs of the same benchmarks, BIOS setting on vs off | Does the BIOS setting alone (which sits under DDR RAS / ECC configuration) change host memory performance? Needs a reboot between settings, so it is run as a separate session. |

---

## Controlled variables

Every arm runs on the same host, in the same boot session where possible, with only the arm's own setting changed. Everything below is held constant and recorded in the results.

### Host

| Variable | Setting | Why |
|---|---|---|
| CPU frequency | `performance` governor. Boost disabled (`/sys/devices/system/cpu/cpufreq/boost` = 0), or left on and recorded. | Boost is the largest source of run-to-run variance. |
| BIOS | Determinism slider, NPS mode, SMT, C-states, memory speed recorded. Not changed between arms A/B/C. | Any of these change memory bandwidth and latency more than the feature might. |
| NUMA placement | QEMU confined to one NUMA node for CPUs and memory (`numactl --cpunodebind=N --membind=N`, or `memory-backend-memfd,policy=bind,host-nodes=N`). Placement verified from `/sys/devices/system/node/nodeN/meminfo` before and after launch. | Remote memory accesses would swamp a small feature cost. guest_memfd placement must be checked, not assumed. |
| vCPU pinning | Each vCPU pinned to its own physical core, no SMT siblings shared between vCPUs. Host housekeeping on other cores. | Removes scheduler noise and SMT contention. |
| Page size backing guest memory | Recorded for every arm. Either forced to 4 KiB in all arms (`/sys/kernel/mm/transparent_hugepage/shmem_enabled` = `never`), or each arm's default used and stated in the report. | A non-SNP memfd guest can get huge pages that the SNP guest_memfd path may not. That would show up as an "SNP cost" that is really a page-size cost. |
| Other load | One guest at a time. No other VMs, no background jobs. | The harness already launches one VM at a time. |
| Software | Same host kernel, QEMU, OVMF, SEV firmware, and microcode for all arms. | |

### Guest

| Variable | Setting |
|---|---|
| Image | The same guest image for all three arms. |
| vCPUs | Fixed, for example 8. The harness currently passes no `-smp`, which gives 1 vCPU. One vCPU cannot saturate memory bandwidth. |
| Memory | Fixed, for example 16 GiB. Large enough that benchmark working sets are at least 4× the L3 cache of the cores the guest is pinned to. |
| CPU model | `EPYC-v4` in all arms, as the harness uses today. |
| OVMF | The same firmware build in all arms, if `OVMF.amdsev.fd` boots a non-SNP guest. If it does not, record the different build used for arm A. |
| Memory acceptance | SNP guests accept (`PVALIDATE`) memory lazily on first touch. Steady-state benchmarks run only after a warm-up pass has touched the whole working set. The acceptance cost is measured separately as its own metric (see [Workloads](#workloads-and-metrics)). |

---

## Workloads and metrics

The suite starts with microbenchmarks, because a memory feature's cost, if any, should appear first and most clearly there. Each one isolates a different path through the memory system.

| # | Benchmark | Metric | What it isolates |
|---|---|---|---|
| 1 | **STREAM** (Copy, Scale, Add, Triad), 1 thread and all vCPUs | GB/s | Sustained DRAM bandwidth. Array size ≥ 4× the pinned cores' L3. |
| 2 | **Latency sweep**, pointer chase (`lat_mem_rd` from lmbench, or multichase) from 16 KiB to 4 GiB | ns per load at each size | Where in the hierarchy a cost appears. A DRAM encryption cost shows only on the DRAM plateau, not in L1/L2/L3. |
| 3 | **Loaded latency** (multichase `multiload`: one latency chaser plus bandwidth threads) | ns at each bandwidth level | Whether the feature costs more when the memory controller is busy. |
| 4 | **Random access** over a large region (GUPS-style, or `stress-ng --vm` random) | updates/s | TLB misses and nested page walks, where SNP adds RMP checks. |
| 5 | **First-touch / page fault rate**: `mmap` a large region and touch one byte per page, first pass and second pass | pages/s | Memory acceptance and fault handling. In an SNP guest the first pass includes `PVALIDATE`; the second pass shows the steady state. |
| 6 | **Boot to ready**: time from QEMU start until the guest vsock agent answers | seconds | Launch-time memory cost (measurement, RMP updates). The harness already waits for this, it only needs to record the time. |

After the microbenchmarks, one or two application workloads give a number users recognize. Suggested: an in-memory key-value store (Redis or memcached with `memtier_benchmark` run inside the guest, so the network is not measured) and `sysbench memory`. These are optional for the first version.

Benchmark binaries are built once, statically where possible, and the same binary runs in every arm.

---

## Run procedure

1. **Prepare the host.** Apply the host settings in [Controlled variables](#controlled-variables). Record everything in the metadata list in [Statistics and reporting](#statistics-and-reporting).
2. **A/A pilot.** Run arm B twice as two independent sets. The difference between the two is the noise floor of the setup. If it is larger than the effect worth detecting (for example 2%), fix the noise before continuing.
3. **Rounds.** Run R rounds (start with R = 5). In each round, run arms A, B, and C once each, in a **random order** chosen per round. Randomizing the order keeps slow drift (temperature, background activity) from adding to one arm.
4. **Each arm in a round:**
   1. Set `ciphertext_hiding_asids` for the arm, by reloading `kvm_amd` as the ciphertext hiding test does. Skip the reload when the value is already correct.
   2. Confirm the host state with `snphost ok --features` and sysfs.
   3. Launch a fresh guest. Each launch places guest memory on different physical pages, so launch-to-launch variance is part of what is measured.
   4. Run the arm check (attestation report or SNP-absent check). Discard the round for this arm if it fails.
   5. Record boot-to-ready time.
   6. Run the warm-up pass, then W warm-up iterations of each benchmark (discarded), then N measured iterations (start with W = 2, N = 10).
   7. Stop the guest.
5. **Restore** the original `ciphertext_hiding_asids` value.

With R = 5 and N = 10, each arm has 50 measurements per metric from 5 independent launches. If the confidence interval for a delta is wider than the effect worth detecting, increase R before N, because launch-to-launch variance is usually larger than iteration variance.

---

## Statistics and reporting

**Per metric, per arm:** median, interquartile range, and coefficient of variation. Medians rather than means, because memory benchmarks have occasional slow outliers.

**Per delta (C vs B, B vs A, C vs A):**

- Relative change, signed so that a negative value is always worse: `(median_arm − median_baseline) / median_baseline` for throughput metrics (GB/s, updates/s, pages/s), and `(median_baseline − median_arm) / median_baseline` for time metrics (ns, seconds).
- 95% confidence interval for the relative change, by bootstrap that resamples launches, then iterations within a launch. This respects that iterations in one launch are not independent.
- A verdict for each metric:

| Verdict | Condition |
|---|---|
| No measurable impact | The whole CI lies within ±δ, where δ is the noise floor from the A/A pilot or a chosen threshold, whichever is larger. |
| Measurable impact | The whole CI lies outside ±δ. |
| Inconclusive | The CI crosses ±δ. Add rounds. |

"No measurable impact" is an equivalence statement, so it needs the CI inside a bound. A non-significant test alone does not show that.

**Recorded with every result set:** host kernel, QEMU version, OVMF path and hash, SEV firmware version, microcode, CPU model, BIOS settings from [Controlled variables](#controlled-variables), `ciphertext_hiding_asids`, guest policy, `PLATFORM_INFO`, guest image hash, vCPU count and pinning, memory size and page size backing, NUMA node, round number, arm order, and timestamps.

**Report:** one table per comparison with metric, baseline median, arm median, relative change, CI, and verdict. The latency sweep is plotted for all three arms on one log-scale chart, so a reader can see in which part of the hierarchy any difference appears. Raw per-iteration data is kept as JSON next to the report in `results/`.

---

## Changes needed in sev_verify

The harness can launch an SNP guest, reload `kvm_amd`, run guest commands, and parse the attestation report. These are the gaps:

| Gap | Proposed change |
|---|---|
| No non-SNP launch | Add `snp: bool = True` to `VMProfile`. When false, `build_qemu_command` omits `memory-encryption=sev0` and the `sev-snp-guest` object and keeps everything else identical. |
| 1 vCPU only | Add `vcpus: int` to `VMProfile`, passed as `-smp`. |
| No CPU or NUMA placement | Add an optional host NUMA node (memory backend `policy=bind,host-nodes=`) and a CPU list. Per-vCPU pinning needs the vCPU thread IDs from QMP (`query-cpus-fast`), so the monitor needs a QMP socket instead of `-monitor none`. |
| No benchmark tools in the guest | A separate benchmark guest image (for example `guest-ubuntu-26.04-bench`) with STREAM, lmbench or multichase, stress-ng, and sysbench. The certification image stays small. The same benchmark image is used for all arms. |
| Certification tests are pass/fail | Benchmarks do not fit a certification level. Put them in a separate entry point (for example `python3 -m sev_verify.bench`) that reuses `VMProfile`, the `kvm_amd` reload handler from `ciphertext_test.py`, and `attestation_report.py`, and writes JSON results instead of a pass/fail level. |
| Boot time not recorded | Record the time `check_guest_ready` takes in `VMLaunchResult`. |

The reload and restore logic for `ciphertext_hiding_asids` already exists in the ciphertext hiding test and should be moved to a shared module so the benchmark runner can call it, instead of duplicating it.

---

## Out of scope

- **Multiple concurrent guests.** Contention between guests, and the cap on concurrent SNP guests set by `ciphertext_hiding_asids`, are not measured. The harness launches one VM at a time.
- **Guest-to-guest interference** (noisy neighbor) on shared memory controllers.
- **Device I/O and network performance.** Only memory is measured. Application workloads run inside the guest so the virtual network does not enter the result.
- **Any security property of the feature.** This proposal measures cost only. Whether the host sees `0xff` instead of ciphertext is covered in the [feature doc](../features/ciphertext-hiding.md#what-is-not-covered).
