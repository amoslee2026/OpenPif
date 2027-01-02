#!/usr/bin/env python3
"""probe_tb.py — 给 official TB 打"控制面探针"的副本（不改 verification/tb/vendor/**）。

背景（2026-11-24 I-129 复盘）：定位 VCS 4 态停摆时，最有用的不是 VCD，而是**逐拍
控制面 $display**（`+lsu_trace` 是 RTL 自带的、本工具补的是 TB 侧看的那些信号）。
本脚本把这次用到的探针块原样注入一份 TB 副本，避免每次手改 TB 又忘在仓库里。

用法
  python3 utils/dbg/probe_tb.py --out <dir>/probe.sv             # 默认基于 verification/tb/vendor/tb_vendor_core.sv
  python3 utils/dbg/probe_tb.py --out F --tb <其它 TB> ...        # 换 TB
  bash utils/dbg/vcs_run19.sh --probe ...                        # 由 runner 自动调用

注入的 plusarg（不打印时零开销）
  +rs_probe2                打开逐拍打印
  +win_lo=N +win_hi=M       窗口 1（必选）
  +win2_lo=N +win2_hi=M     窗口 2（可选，用于"停摆后再看一眼"）
  +snap_at=C                在第 C 拍做**一次**全 DUT VCD 快照（snap.vcd）

打印内容（分 6 行前缀，便于 grep）
  RSP  retire_valid/instret/halted + LSU 计数 + L2 端口/NC 引擎/sync/mshr
  RSR  ROB：count/head/tail/completed/exception/ser_done/commit_n/ret_ready/head pc
  RSW  写回总线（ROB/LSU 两个视图）
  RSI  LSU 发射口 + IQ 余量/grant
  RSG  AGU 输入输出（mm/base/imm/size/misalign/cross4k）
  RSH  fault 逐级传播（cand→i1→e1→e2→m1）
  RST  LSU 写回信用（lsu_fifo_cnt_q / lsu_wb_accept_ok / lsu_issue_mask）
  RSC  CSR mxstatus（q + 输出）

⚠ 两个踩过的坑（务必读 utils/dbg/README.md）
  1. **层次引用在 VCS `-debug_access+pp` 下不可靠**：连续赋值网/子模块输入口可能读成
     X 或 0（我因此一度误判 `mm_i` 为 X，而它其实是位宽截断导致的 X——两者混淆。
     `-debug_access+all` 才可靠；更稳的是在被查模块内部加 `$display`。
  2. `$time` 的单位是**模块 timescale 的时间单位**（本仓 `-timescale=1ns/1ps` ⇒ ns），
     而 `%0t` 按精度打印 ps。写窗口条件时别把 ps 数值直接拿去比 `$time`。
"""
import argparse
import os
import sys

MARK_BEGIN = "  // ==== RS2-PROBE-BEGIN（utils/dbg/probe_tb.py 注入；勿手改）===="
MARK_END = "  // ==== RS2-PROBE-END ===="

BLOCK = r'''
  // ==== RS2-PROBE-BEGIN（utils/dbg/probe_tb.py 注入；勿手改）====
  // 用途：VCS 4 态停摆的逐拍控制面定位（plusarg 见 utils/dbg/probe_tb.py 头注释）。
  // 层次名固定为 openpif_core_top 的实例 u_dut；RTL 改名则本块需同步。
  int unsigned win_lo, win_hi, win2_lo, win2_hi, snap_at;
  bit          rs_probe2;
  initial begin
    win_lo = 0; win_hi = 0; win2_lo = 0; win2_hi = 0; snap_at = 0;
    rs_probe2 = $test$plusargs("rs_probe2");
    void'($value$plusargs("win_lo=%d", win_lo));
    void'($value$plusargs("win_hi=%d", win_hi));
    void'($value$plusargs("win2_lo=%d", win2_lo));
    void'($value$plusargs("win2_hi=%d", win2_hi));
    void'($value$plusargs("snap_at=%d", snap_at));
  end

  wire rs_in_win = rr_in_win(cycle_cnt, win_lo, win_hi) || rr_in_win(cycle_cnt, win2_lo, win2_hi);
  function automatic bit rr_in_win(input longint unsigned c, input int unsigned lo, input int unsigned hi);
    rr_in_win = (lo != 0) && (c >= 64'(lo)) && (c <= 64'(hi));
  endfunction

  always @(posedge clk) begin
    if (rs_probe2 && rst_n && !done && rs_in_win) begin
      $display("RSP c=%0d rv=%b ir=%0d halt=%b sq=%0d dr=%b lq=%0d l2v=%b l2r=%b ncst=%0d ncr=%b sync=%b ack=%b q=%b mshr=%h wb=%b rsp=%b",
               cycle_cnt, u_dut.retire_valid_o, instret_o, halted_o,
               u_dut.u_lsu.sq_count, u_dut.u_lsu.sq_dr_v, u_dut.u_lsu.lq_count,
               u_dut.lsu_l2_req_valid, u_dut.lsu_l2_req_ready,
               u_dut.u_l2_top.u_l2.u_nc.st_q, u_dut.u_l2_top.u_l2.nc_req_ready,
               u_dut.lsu_sync_req, u_dut.l2_sync_ack, u_dut.u_l2_top.u_l2.l2_quiet,
               u_dut.u_l2_top.u_l2.mshr_valid, u_dut.u_l2_top.u_l2.wb_busy,
               u_dut.u_l2_top.u_l2.rsp_vld);
      $display("RSR c=%0d robcnt=%0d head=%0d tail=%0d cmp0=%b exc0=%b ser0=%b ser=%b cn=%0d retrdy=%b retn=%0d hpc=%h",
               cycle_cnt, u_dut.rob_count,
               u_dut.u_rename_top.u_rob.head_q[7:0], u_dut.u_rename_top.u_rob.tail_q[7:0],
               u_dut.u_rename_top.u_rob.rdw_cmp[0], u_dut.u_rename_top.u_rob.rdw_exc[0],
               u_dut.u_rename_top.u_rob.rdw_ser[0],
               u_dut.u_rename_top.u_rob.rdw[0].serializing,
               u_dut.u_rename_top.u_rob.commit_n, u_dut.ret_ready, u_dut.ret_num,
               u_dut.u_rename_top.u_rob.rdw[0].pc);
      $display("RSW c=%0d wbv=%b wbt=%h lwbv=%b lwbt=%h",
               cycle_cnt, u_dut.rob_wb_valid, u_dut.rob_wb_tag,
               u_dut.lsu_wb_valid, u_dut.lsu_wb_tag);
      $display("RSI c=%0d iv=%b ir=%b free=%h mfree=%h grant=%b ren=%b iqe=%b",
               cycle_cnt, u_dut.u_lsu.issue_valid_i, u_dut.u_lsu.issue_ready_o,
               u_dut.u_issue_top.u_iq.free_o, u_dut.u_issue_top.u_iq.mem_free_o,
               u_dut.u_issue_top.grant_masked, u_dut.ren_valid,
               u_dut.u_issue_top.o_iq_empty_o);
      $display("RSG c=%0d mm=%b mxo=%h agu: base0=%h base1=%h imm0=%h size=%b amoi=%b fpi=%b mis=%b x4k=%b va0=%h nb0=%h",
               cycle_cnt, u_dut.u_lsu.mm_i, u_dut.u_csr.o_mxstatus,
               u_dut.u_lsu.u_agu.base_i[0], u_dut.u_lsu.u_agu.base_i[1],
               u_dut.u_lsu.u_agu.imm_i[0], u_dut.u_lsu.u_agu.size_i,
               u_dut.u_lsu.u_agu.amo_i, u_dut.u_lsu.u_agu.fp_i,
               u_dut.u_lsu.u_agu.misalign_o, u_dut.u_lsu.u_agu.cross4k_o,
               u_dut.u_lsu.u_agu.va_o[0], u_dut.u_lsu.u_agu.nbytes_o[0]);
      $display("RSH c=%0d candf=%b%b i1f=%b%b e1f=%b%b e2f=%b%b m1f=%b%b i1v=%b e1v=%b e2v=%b m1v=%b",
               cycle_cnt, u_dut.u_lsu.cand[0].fault, u_dut.u_lsu.cand[1].fault,
               u_dut.u_lsu.i1_op[0].fault, u_dut.u_lsu.i1_op[1].fault,
               u_dut.u_lsu.op_e1[0].fault, u_dut.u_lsu.op_e1[1].fault,
               u_dut.u_lsu.op_e2[0].fault, u_dut.u_lsu.op_e2[1].fault,
               u_dut.u_lsu.op_m1[0].fault, u_dut.u_lsu.op_m1[1].fault,
               u_dut.u_lsu.i1_vld, u_dut.u_lsu.e1_vld,
               u_dut.u_lsu.e2_vld, u_dut.u_lsu.m1_vld);
      $display("RST c=%0d lfc=%0d fpc=%0d ok=%b mask=%b irg=%b pop=%b tk=%b iv=%b ivr=%b redir=%b retv=%b retn=%0d",
               cycle_cnt, u_dut.lsu_fifo_cnt_q, u_dut.fpld_fifo_cnt_q,
               u_dut.lsu_wb_accept_ok, u_dut.lsu_issue_mask, u_dut.lsu_issue_ready_g,
               u_dut.lsu_fifo_pop, u_dut.lsu_take_fpu_int, u_dut.issue_valid,
               u_dut.issue_ready, u_dut.issue_redirect_valid, u_dut.ret_valid, u_dut.ret_num);
      $display("RSC c=%0d mx=%h mxq=%h cv=%b caddr=%h cwd=%h prv=%b ext=%b",
               cycle_cnt, u_dut.csr_mxstatus, u_dut.u_csr.mxstatus_q,
               u_dut.csr_commit_valid, u_dut.csr_commit_addr,
               u_dut.retire_csr_commit_wdata, u_dut.trap_prv, u_dut.u_csr.i_ext_hit);
    end
  end

  // 单拍全 DUT VCD 快照（负沿取，非阻塞更新已落地）。注意：**中途 $dumpvars 在 VCS 上
  // 可能只给出初值**，X 扫描要以逐拍 $display 为准。
  always @(negedge clk) begin
    if (rst_n && !done && (snap_at != 0) && ((cycle_cnt + 1) == snap_at)) begin
      $display("RS2SNAP c=%0d ir=%0d halt=%b", cycle_cnt, instret_o, halted_o);
      $dumpfile("snap.vcd");
      $dumpvars(0, tb_vendor_core.u_dut);
      $dumpoff;
    end
  end
  // ==== RS2-PROBE-END ====
'''


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--tb", default=os.path.join(root, "verification/tb/vendor/tb_vendor_core.sv"))
    ap.add_argument("--out", required=True, help="注入后的 TB 副本路径")
    args = ap.parse_args(argv)

    src = open(args.tb, encoding="utf-8").read()
    if MARK_BEGIN.strip() in src:
        print("[probe_tb] %s 已含探针块（幂等跳过）" % args.out)
        if os.path.abspath(args.out) != os.path.abspath(args.tb):
            open(args.out, "w", encoding="utf-8").write(src)
        return 0
    idx = src.rfind("endmodule")
    if idx < 0:
        print("[probe_tb] %s 里找不到 endmodule" % args.tb, file=sys.stderr)
        return 2
    out = src[:idx] + BLOCK.lstrip("\n") + "\n" + src[idx:]
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    open(args.out, "w", encoding="utf-8").write(out)
    print("[probe_tb] %s → %s（+rs_probe2 +win_lo/-hi [+win2_lo/-hi] [+snap_at]）"
          % (args.tb, args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
