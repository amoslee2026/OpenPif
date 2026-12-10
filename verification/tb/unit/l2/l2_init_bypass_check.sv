// l2_init_bypass_check.sv — FC-LB01 探针：INIT 旁路窗口观测
//
// 与 tb_l2_init_bypass 搭配（run.sh 里作为额外源加入，层次引用 TB 信号）。
// 计数：
//   * init_adv_cnt：init_set[0]/init_set[1] 每变一次 +1（窗口内指针在推进 =>
//     扫描真实在跑，不是复位即 done）；
//   * win_byp_cnt：init_done==0 期间 bypass==1 的拍数（旁路窗口真实存在）；
//   * win_init_done：捕获窗口时 init_done 的观测值（应为 0）。
//
// 只读探针：不进 lint 的 RTL 清单，只进 TB 源列表。
module l2_init_bypass_check (
    input logic clk,
    input logic rst_n,
    input logic init_done,
    input logic bypass,
    input logic [15:0] init_set0,
    input logic [15:0] init_set1
);

  int init_adv_cnt = 0;
  int win_byp_cnt  = 0;
  logic win_init_done = 1'b1;   // 初值 1（未捕获）；捕获后置 0

  logic [15:0] prev0, prev1;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prev0 <= '0;
      prev1 <= '0;
    end else begin
      if (init_set0 !== prev0) begin
        init_adv_cnt <= init_adv_cnt + 1;
        prev0 <= init_set0;
      end
      if (init_set1 !== prev1) begin
        init_adv_cnt <= init_adv_cnt + 1;
        prev1 <= init_set1;
      end
      if (!init_done) begin
        if (win_init_done !== 1'b0) win_init_done <= 1'b0;
        if (bypass) win_byp_cnt <= win_byp_cnt + 1;
      end
    end
  end

endmodule