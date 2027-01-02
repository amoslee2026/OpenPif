// l2_sync_check.sv — L2 SYNC 通道的常驻断言（I-125 长期判据）
//
// 为什么需要（as-built，见 spec/design/microarch/l2_bus.md §9.5）
//   CPU 侧的 `sync_req_i` 是**电平**（LSU 一直保持到本地 barrier 排空），而总线侧的
//   `bus_sync_req_o/bus_sync_ack_i` 是**单次握手**。旧实现每个 ack 后立刻按仍然为高
//   的 `sync_req_i` 重新拉 `bus_sync_req_o`，形成请求风暴；`openpif_bus_axi_master.aw_ok`
//   被 `!sync_active_q && !sync_req_i` 门住 ⇒ AW 长期不受理 ⇒ NC 写拿不到 B、SQ 排
//   不空、barrier 永不完成（i100_unalign / plic_int 的 printf 第二笔起无 B）。
//
// 断言（与实现解耦：只看外部握手，不看 `sync_seen_q` 本身，删掉 seen 位也会红）
//   A1 同一个 `sync_req_i` 高电平内，`bus_sync_req_o` 只允许**一个上升沿**；
//   A2 `sync_pend_q`（L2 已向总线发出 sync、等 ack）必须在 4096 拍内被
//      `bus_sync_ack_i` 清掉——否则就是活锁。
//   NOTE（不判错，只留痕）：`bus_sync_ack_i` 到达时没有 pending，说明 ack 与请求
//      配对异常，供调试参考。
//
// 用法：`bind` 到 `openpif_l2`（verification/tb/unit/l2/run.sh 已把本文件加入 tb_l2_nc /
//   tb_l2_hit / tb_l2_miss 的源列表）。违规用 `$fatal` 中止仿真：run.sh 以非零
//   退出码/缺 RESULT 行判 FAIL，不会被"PASS n, FAIL 0"掩盖。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.5（SYNC as-built）
`timescale 1ns/1ps

module l2_sync_check (
    input logic clk,
    input logic rst_n,
    input logic sync_req,   // CPU → L2 的电平请求
    input logic bus_req,    // L2 → 总线 sync 请求（单次握手）
    input logic bus_ack,    // 总线 → L2 ack（单拍）
    input logic pend        // L2 内部 sync_pend_q
);

  logic        bus_q;
  logic        seen_q;      // 当前 sync_req 电平内已出现过一次 bus_req 上升沿
  logic [12:0] pend_age_q;
  logic [7:0]  cyc_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bus_q      <= 1'b0;
      seen_q     <= 1'b0;
      pend_age_q <= 13'd0;
      cyc_q      <= 8'd0;
    end else begin
      bus_q <= bus_req;
      if (cyc_q != 8'hFF) cyc_q <= cyc_q + 8'd1;
      pend_age_q <= pend ? (pend_age_q + 13'd1) : 13'd0;

      // A1：同一个请求电平内不得出现第二个总线 sync 上升沿
      //     `seen_q` 只在 `sync_req` 回低时清——与实现里的 seen 位同语义，
      //     但判据只看外部握手（bus_req / sync_req），不看内部信号。
      if (!sync_req) seen_q <= 1'b0;
      if (bus_req && !bus_q) begin
        if ((cyc_q > 8'd4) && seen_q)
          $fatal(1, "L2-SYNC-A1: bus_sync_req rose twice within ONE sync_req level (t=%0t) — see l2_bus.md §9.5",
                 $time);
        seen_q <= 1'b1;
      end
      // A2：pending 必须被 ack 清掉，不允许长期挂死
      if (pend_age_q > 13'd4096) begin
        $fatal(1, "L2-SYNC-A2: bus sync pending >4096 cycles (t=%0t) — deadlock risk", $time);
      end
    end
  end

  // NOTE：ack 与 pending 配对异常（只留痕，不判错）
  always_ff @(posedge clk) begin
    if (rst_n && bus_ack && !pend)
      $display("L2-SYNC-NOTE: bus_sync_ack without pending at t=%0t", $time);
  end

endmodule

// 只绑定 L2 控制器本体；l2_top / 各 TB 的实例名无关
bind openpif_l2 l2_sync_check u_l2_sync_check (
    .clk      (clk_i),
    .rst_n    (rst_n_i),
    .sync_req (sync_req_i),
    .bus_req  (bus_sync_req_o),
    .bus_ack  (bus_sync_ack_i),
    .pend     (sync_pend_q)
);
