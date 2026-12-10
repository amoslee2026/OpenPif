# OpenPif

| I want to… | Read |
|---|---|
| Understand the project's positioning and deliverables | [Project positioning](#project-positioning) |
| See the core's specs and key numbers | [Key features](#key-features) |
| Find where code and docs live | [Repository layout](#repository-layout) |
| Run regression / ACT / cluster / lint directly | [Quick start](#quick-start) |
| See frequency and performance numbers | [Performance](#performance) |
| Shape the roadmap: report a bug or request a feature | [Self-evolution](#self-evolution) |
| Dig into specs and microarchitecture | [Documentation map](#documentation-map) |

**OpenPif** — a high-performance RISC-V CPU **built on the Babel flow and iterated autonomously by AI agents**, from microarchitecture exploration all the way to synthesis and timing closure.

> **Powered by DeepSeek V4.1 Flash** — the design agent model behind the exploration, RTL, verification and timing-closure iterations in this repository.

> OpenPif (formerly OPENPIF) is an out-of-order, multi-issue, 64-bit RISC-V processor IP with M/S/U privilege modes; this repo is its single source of truth: specifications, RTL, reference models, verification test cases, and evidence.

## Project positioning

OpenPif is an **AI-native design**: it is built on **[Babel](https://github.com/amoslee2026/Babel)**, the agentic chiplet design flow, and the processor itself is **iterated autonomously by AI agents** — microarchitecture exploration and assumption ledgers, RTL generation, verification, synthesis, and timing/area optimization are all driven by agents and recorded as machine-checkable evidence. The loop is "**specification → microarchitecture → RTL → verification → synthesis/timing**"; design status is asserted by measurable criteria and fresh evidence, not by prose.

Deliverables:

- **Synthesizable SystemVerilog RTL**: single core, dual-core cluster, SoC top level, split into per-block directories;
- **testbenches**: unit, core, integration (cluster / soc), and vendor reference TBs;
- **test cases**: directed, random, RISC-V compliance (ACT4), performance (CoreMark / CoreMark-Pro);
- **ISS reference model**: a Go functional-level model providing signature, retire trace, and RTL↔ISS lockstep;
- **verification reports**: regression, ACT, cluster, coverage, and timing/area results.

## Key features

| Dimension | Implementation (as-built) |
|---|---|
| Pipeline | 14 stages `F1..W1`, out-of-order execution, in-order retire |
| Front-end/back-end width | 6 decode / 6 rename / 6 wide retire; **8 issue slots** = 3 ALU + 1 ALU/BR + 1 MUL/DIV + 1 FPU + 2 AGU |
| Reorder | **ROB of 256** entries; integer PRF 288, floating-point PRF 160; IQ 128/40/96, LQ 128 / SQ 96 |
| Memory hierarchy | L1I / L1D + L2, capacity and associativity **parameterized** (defaults 32 KB / 32 KB / 256 KB, configurable 64 KB and 512 KB–8 MB); ITLB/DTLB/JTLB |
| ISA | **RV64IMAFDCV + XThead (vendor) extensions**; RVV 1.0 off by default (`ENABLE_RVV=0`, V encodings decode as illegal instructions; `+define+OPENPIF_RVV` enables the verification build); Zfh on by default, Zc* off by default |
| Multicore and bus | **Dual-core cluster** (`N_CORES` parameterized, per-hart L1, dual-core TB verified); core-level **AXI4 / ACE-lite** master ports (8 outstanding per direction, 4-bit ID) |
| Debug | RISC-V Debug: **DTM (JTAG→DMI) → DM**, abstract commands / abstract registers, halt/resume/single-step, trigger module |
| Frequency target | **2.5 GHz (400 ps, required ≈350 ps)**; current block-level Fmax ≈1.5 GHz, structural rework in progress (W1–W4) |

## Self-evolution

OpenPif keeps evolving after release, and its users drive that evolution. There is no separate product-management queue: **the issue tracker is the roadmap**, and an **AI maintainer bot** (DeepSeek V4.1 Flash) works it.

| You do | The bot does |
|---|---|
| Open an issue: bug report, performance regression, missing instruction/feature, spec gap, tooling problem | Triages it within hours: reproduces, classifies (`bug` / `enhancement` / `spec-gap` / `performance`), sets priority, and posts the analysis back on the issue |
| Attach evidence (log, trace, failing test, expected vs actual) | Turns it into a failing test first, then a fix on a branch |
| Discuss the proposed approach in the issue thread | Runs the full gate before merging: RTL lint, unit testbenches, directed regression, and synthesis/timing checks when the change can affect frequency or area |
| Follow up on regressions or re-open | Links every change to its issue, commit, and gate logs — evidence over prose |

What this means in practice:

- **Bugs** are reproduced and fixed with a regression test added to `verification/`; the issue is closed only when the gate is green.
- **Feature and ISA requests** are checked against the specifications in `spec/` first; accepted items become requirements with traceable `@spec-ref` anchors, then RTL, tests, and signoff evidence.
- **Performance reports** are benchmarked on the reference setup (CoreMark / CoreMark-PRO) before and after, with cycle counts posted back to the issue.
- **Customization requests** (different ISA extensions, cache/TLB sizes, SoC integration) are evaluated as configuration or parameter changes on top of the same flow.

Issues are public, so the reasoning, the patches, and the verification remain reviewable by everyone.

## Repository layout

| Path | Contents |
|---|---|
| `rtl/` | Synthesizable SystemVerilog RTL (core / cluster / soc / bus / cache / mmu / lsu / fpu / rob / debug … per-block directories) |
| `verification/tb/` | unit / core / integration (cluster, soc) testbenches and harnesses |
| `verification/testcases/` | directed, random (legacy/directed), and ACT4 compliance test cases and build scripts |
| `testbenchs/` | CoreMark / CoreMark-PRO simulation assets (scoring ELFs, build scripts, results, and the official-method scorer) |
| `models/iss/` | Go functional-level reference model (signature, retire trace, lockstep) |
| `models/model_v2/` | Go timing-performance model (CoreMark cycle counts, trace export; v1 archived) |
| `spec/` | `spec/ip/` structured specifications (ISA/CSR/exceptions/interrupts/memory/debug/parameters); `spec/design/` requirements, microarchitecture, timing budget, and verification plan |
| `utils/` | regression / lint / synthesis / timing / coverage orchestration scripts |
| `reports/` | verification daily reports, experiment root-cause reports, coverage and synthesis/timing data |

`synth/`, `designs/sdc/`, and `designs/` carry the synthesis and timing-signoff inputs.

## Quick start

Commands run from the repo root; the regression / ACT / cluster runs depend on the RISC-V toolchain (paths resolved uniformly by `config/toolchain.sh` and `utils/paths.sh`).

```bash
# 1) Regression (directed + legacy; local Verilator; results under logs/directed/ and logs/regress/)
bash verification/testcases/directed/run_all.sh --jobs 4
bash utils/regress_legacy.sh --no-iss --jobs 4

# 2) ACT4 compliance (246 cases executed RTL-side; corpus dir logs/act/work/act-elfs-v3)
ACT_RTL_OUT=$PWD/logs/act/rtl/readme \
ACT_RTL_ELF_ROOT=$PWD/logs/act/work/act-elfs-v3 \
ACT_RTL_JOBS=20 \
bash verification/testcases/riscv/act4/run_rtl.sh

# 3) Dual-core cluster TB (results go to logs/cluster_2hart/)
bash verification/tb/integration/cluster/run.sh

# 4) Lint quick check (whole tree, Verilator; passes at 0 errors; warnings are recorded as report deviations)
bash utils/rtl_lint.sh

# Single-tree equivalent quick check: -Wall treats warnings as fatal by default, hence -Wno-fatal
verilator --lint-only -Wall -Wno-fatal --language 1800-2017 \
  --top-module openpif_core_top \
  -f synth/openpif_core_top/filelist/openpif_core_top.f
```

`verilator --lint-only -Wall` is only a pre-commit **quick check**; the commercial criterion is zero unwaived errors in VC Static / SpyGlass, plus VCS compilation and simulation (coverage produced by VCS + URG).

## Performance

> Numbers below are measured on the RTL (Verilator) unless stated otherwise; they describe the delivered design, not a verification-progress log.

| Metric | Value |
|---|---|
| Target frequency | **2.5 GHz (400 ps)** at TSMC N6, multi-Vt |
| Block-level frequency (2.5 GHz signoff run) | `l2` / `mmu` / `bus` / `csr` **MET at 400 ps**; `exec` **+80 ps margin**; `fetch` −190 ps, `bpu` −116 ps, `fpu` −140 ps, `mdu` −100 ps, `rob` −60 ps, `rename` −50.5 ps, `lsu` −34.6 ps (top-level link/PT in progress) |
| CoreMark (official methodology) | **1,418,351 cycles @ 10 iterations → 7.0504 CoreMark/MHz** (RV64GC + bitmanip, two seed sets, CRC validated) |
| CoreMark (LLM-written assembly track) | **1,299,101 cycles → 7.7189 CoreMark/MHz** (hand-written hot kernels; not official-eligible) |
| CoreMark-PRO | **5 of 9 workloads pass** (`sha` / `cjpeg` / `radix2` / `lin` / `parser`), partial mark **1556.41**; remaining 4 are simulation-scale limited (`core` / `nnet` / `zip` / `loops`) |

## Documentation map

| I want to see… | Go to |
|---|---|
| ISA / CSR / exceptions / interrupts / memory model / debug / parameters | `spec/ip/` (`isa.md`, `csr.md`, `exceptions.md`, `scope.md`, `params.md`, `debug.md`…) |
| Microarchitecture, requirements, timing budget, verification plan | `spec/design/` (`requirements.md`, `architecture.md`, `microarch/`, `timing_budget.json`, `verification_plan.md`) |
| Verification daily reports and dedicated evidence | `reports/verification/` |
| Experiment root causes (timing / performance / CoreMark-Pro) | `reports/experiment/` |

## License

Except for the third-party and ported content listed in `NOTICE`, the repo's home-grown content is licensed under the **PolyForm Noncommercial
License 1.0.0** (SPDX: PolyForm-Noncommercial-1.0.0; the full text is preserved verbatim in [`LICENSE`](LICENSE)).
PolyForm NC is a **source-available license** (it has an SPDX identifier but is not a member of the OSI-approved list;
GitHub's repository-level detection does not cover the PolyForm corpus, so the repo's main page may show it as Other);
the RTL, tests, and documentation of the repo's home-grown content likewise fall within its "software" grant.

| I want… | Read |
|---|---|
| The full license | [`LICENSE`](LICENSE) |
| The attribution boundary of third-party and ported content | [`NOTICE`](NOTICE) |
| Request a commercial license | open a Discussion in this repository ("Commercial licensing" category) |

### Free or paid? By purpose, not by actor

PolyForm NC grants **noncommercial purposes** for free to anyone — use, modification, and distribution are all included; its
Patent License section also grants a patent license (covering only the claims the licensor can license, subject to the
Patent Defense termination clause):

- **Free**: personal research / study / hobby, experimental testing for the benefit of public knowledge, and self-use by noncommercial organizations (charities, educational institutions, public research, public safety or health, environmental protection, government institutions).
- **Commercial**: use whose purpose falls outside the above — for example, output flowing into sales, subscriptions, foundry work, tapeouts, IP licensing, fee-based services, or funding valuations. Such use requires prior written commercial permission from the copyright owner **before use**.

The criterion is **which purpose the use serves**, not whether the actor is an individual or a legal entity: research / study / experimentation inside a company whose purpose is not to produce a valuable output is still free, and the same applies to an individual doing the same thing inside a company in a personal capacity.

### Third-party and ported content

`NOTICE` marks six groups, used under their respective original licenses or ownership constraints and not re-licensed by this repo's license:
the EEMBC CoreMark 2009 corpus (`verification/testcases/legacy/directed/m5_coremark*/src/`),
the EEMBC CoreMark 2018 Apache-2.0 corpus (`verification/testcases/directed/pmu_prof/src/coremark/`),
the EEMBC CoreMark-Pro port and binaries (`testbenchs/coremark-pro*/`),
T-Head `ct_pmp_*` RTL (`designs/openpif-pmp-smoke/`, Apache-2.0 upstream public version),
the Babel toolchain porting layer in `.omp/skills/` and `scripts/pd/` (ownership retained, not re-licensed with the repo),
and the riscv-arch-test ACT4 core-config derivatives in `config/act/cores/openpif/openpif/` and `verification/testcases/riscv/act4/link.rvtest4k.ld` (Apache-2.0; `sail.json` retains its Harvey Mudd College notice).

If downstream wants the CoreMark corpus or the Babel porting layer under commercial use as well, separate permission must be obtained from each original rightsholder.