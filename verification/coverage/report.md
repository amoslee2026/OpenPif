# 功能覆盖报告

- 覆盖点: **10/10**（100.0%）

| slice | covered/total |
|---|---|
| backend | 1/1 |
| fe-bpu | 2/2 |
| l2-bus | 2/2 |
| memory | 1/1 |
| system | 4/4 |

| point | gap | feature | status | evidence |
|---|---|---|---|---|
| FC-LB01 | LB-01 | L2 INIT window bypasses fills and yields scan | PASS | verification/tb/unit/l2/build/tb_l2_init_bypass.log |
| FC-LB04 | LB-04 | init scan one set/way per cycle order | PASS | verification/tb/unit/l2/build/tb_l2_cmo_scan.log |
| FC-PMU-TME | SYS-03 | mhpmcr TME/TS/PMD gating of counters | PASS | verification/tb/unit/pmu_evt/build/tb_pmu_gating.run.log |
| FC-PMU-OF | SYS-06 | cycle/instret overflow + scountovf | PASS | verification/tb/unit/pmu_evt/build/tb_pmu_overflow.run.log |
| FC-PMU-SVIEW | SYS-07 | S-view PMU 0x5C6-0x5CB readable | PASS | verification/tb/unit/pmu_evt/build/tb_pmu_sview.run.log |
| FC-PMU-EVT0 | SYS-08 | mhpmevent0/2 select events beyond [5:0] | PASS | logs/unit/latest/suites/pmu_evt.log |
| FC-MEM-MSHR | MEM-02 | concurrent L1D misses merge waiters and allocate distinct ids | PASS | logs/unit/latest/suites/lsu.log |
| FC-FE-SFENCE | FE-12 | sfence/satp pulse invalidates loop buffer | PASS | verification/tb/unit/frontend/build/tb_fe_sfence_lpe.log |
| FC-FE-LPE | FE-13 | mhint.LPE writable and gates loop buffer | PASS | verification/tb/unit/frontend/build/tb_fe_sfence_lpe.log |
| FC-BE-REPLAY | BE-01 | replayed uop takes priority and cancel retracts grant | PASS | verification/tb/unit/issue/build/tb_iq_replay_pri.run.log |
