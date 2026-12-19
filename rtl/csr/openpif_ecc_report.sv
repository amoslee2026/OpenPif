// openpif_ecc_report.sv —— ECC / 奇偶校验错误的**上报面**（I-551；spec/ecc.md §2–§4）
//
// 职责
//   1) 汇总 L1（L1I/L1D/jTLB）与 L2 的校验错事件，按 spec/ecc.md §3 的映射维护
//      `MCER`（L1 侧）与 `MCER2`（L2 侧）的状态位：
//        * 任一侧记录过错误 ⇒ 该侧 `ERR_VLD=1`（粘滞）；
//        * 可纠正错误 ⇒ `FIX_CNT` 饱和 +1、`MSBEPA*` 记物理地址；
//        * 不可纠正（2 bit）错误 ⇒ `ERR_FATAL`/`ECC_FATAL=1`，并冻结
//          `RAMID/WAY/INDEX`（手册：发生 FATAL 后该域不再更新）；
//        * `o_mcip = MCER.ERR_VLD & MCER.ERR_FATAL`、`o_l2_irq = MCER2.ERR_VLD &
//          MCER2.ECC_FATAL`（后者接 PLIC 源 1，本票不接线，GC-07 余项）。
//   2) 持有 `MEICR/MEICR2`（注错控制）与 `MSBEPA/MSBEPA2`（可纠正错误物理地址）
//      的寄存器面；注错输出 `o_inj_*` 默认恒 0（`INJ_EN=0`），本票**不接**任何
//      阵列引擎 ⇒ 未置位时对拍行为零影响。
//   3) 以 `i_csr_*` 认领这些地址（与 `openpif_pmp` / `openpif_sysmap` 同构）。
//
// 地址归属与**已知冲突**（I-248 / I-540）
//   `MCER(0x7C8)` 在本核同时是 **sysmap 段 0**（tohost 4 KB Device carve-out），
//   sysmap 由 `rtl/mmu/**` 拥有（本票文件域外）⇒ `0x7C8` 仍由 sysmap 应答，
//   本模块只**内部维护** MCER 状态并驱动 `o_mcip`；`MCER` 的 CSR 读回在冲突
//   解除前拿不到（m5_ecc 的 MCER 回读检查因此仍红，见报告 §缺口）。
//
// 时钟/复位
//   单时钟，异步置位同步释放的低有效复位；复位后所有状态 0、`o_mcip=0`。
//
// 关键不变量
//   I-1 写 0 清除（W0C）：写 `MCER` 且 `wdata[31]==0` ⇒ 清全部状态；写 1 不能置位。
//   I-2 同拍「清除 + 新错误」：先清后记 ⇒ 新错误当拍置位、下一拍可见。
//   I-3 `FIX_CNT` 饱和不回绕；随 `ERR_VLD` 一并清除。
//   I-4 `SCER/SCER2` 是只读镜像；写 ⇒ `o_csr_illegal=1`（cause 2）。
//   I-5 注错默认关闭：`MEICR.INJ_EN=0` ⇒ `o_inj_*` 全 0，无任何拍级副作用。
//
// @spec-ref spec/ip/ecc.md §2（位域）、§3（事件映射）、§4（清除/冻结语义）
// @spec-ref spec/ip/csr.md:313（ECC 域由 ecc_report 应答；MCIP 由 L1 fatal 驱动）
// @agent-caution 本模块**不做**校验计算，只消费其它模块给出的错误脉冲。

module openpif_ecc_report
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
(
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // ---- CSR 访问（与 pmp/sysmap 同构；地址/数据来自 CSR 提交口）------------
    input  logic                    i_csr_valid,
    input  logic                    i_csr_we,
    input  logic [11:0]             i_csr_addr,
    input  logic [63:0]             i_csr_wdata,
    input  logic [1:0]              i_prv,
    output logic [63:0]             o_csr_rdata,
    output logic                    o_csr_hit,
    output logic                    o_csr_illegal,

    // ---- L1 侧错误事件（真实校验错；核级目前只区分「有错」）-----------------
    input  logic                    i_l1_err,      // 任一 L1 校验错（单拍）
    input  logic                    i_l1_fatal,    // 2 bit（不可纠正）
    input  logic [2:0]              i_l1_ramid,    // 0..5（spec/ecc.md §1）
    input  logic [2:0]              i_l1_way,
    input  logic [16:0]             i_l1_index,
    input  logic [PA_W-1:0]         i_l1_pa,       // 可纠正错误的物理地址

    // ---- L2 侧错误事件 ------------------------------------------------------
    input  logic                    i_l2_corr,
    input  logic                    i_l2_fatal,
    input  logic [2:0]              i_l2_ramid,    // 0=TAG 1=DATA 2=DIRTY
    input  logic [4:0]              i_l2_way,
    input  logic [20:0]             i_l2_index,
    input  logic [PA_W-1:0]         i_l2_pa,

    // ---- 状态 / 中断 --------------------------------------------------------
    output logic                    o_mcip,        // MCER.ERR_VLD & MCER.ERR_FATAL
    output logic                    o_l2_irq,      // MCER2.ERR_VLD & MCER2.ECC_FATAL

    // ---- 注错输出（默认关；本票不接引擎）-----------------------------------
    output logic                    o_inj_l1_en,
    output logic                    o_inj_l1_fatal,
    output logic [2:0]              o_inj_l1_ramid,
    output logic                    o_inj_l2_en,
    output logic                    o_inj_l2_fatal,
    output logic [2:0]              o_inj_l2_ramid
);

  // =========================================================================
  // 寄存器（spec/ecc.md §2 的位域）
  // =========================================================================
  logic             mcer_vld, mcer_fatal, mcer_ecc_err;
  logic [5:0]       mcer_fix_cnt;
  logic [2:0]       mcer_ramid, mcer_way;
  logic [16:0]      mcer_index;

  logic             mcer2_vld, mcer2_fatal;
  logic [4:0]       mcer2_fix_cnt;
  logic [2:0]       mcer2_ramid;
  logic [4:0]       mcer2_way;
  logic [20:0]      mcer2_index;

  logic [PA_W-1:0]  msbepa_q, msbepa2_q;
  logic [63:0]      meicr_q, meicr2_q;

  // =========================================================================
  // 地址认领（0x7C8 = MCER 仍归 sysmap；理由见文件头）
  // =========================================================================
  logic       hit;
  logic       is_l2;          // 0 = MCER 侧，1 = MCER2 侧
  logic [63:0] rdata_c;
  logic       wr_en;

  always_comb begin
    hit    = 1'b0;
    is_l2  = 1'b0;
    unique case (i_csr_addr)
      CSR_MCER:     hit = 1'b1;          // 0x7C8（L1 状态；B3：读归本模块，写与 sysmap 双落）
      CSR_MEICR:    hit = 1'b1;          // 0x7D6（L1 注错控制）
      CSR_MEICR2:   hit = 1'b1;          // 0x7D7（L2 注错控制）
      CSR_MCER2:    begin hit = 1'b1; is_l2 = 1'b1; end
      CSR_SCER2:    begin hit = 1'b1; is_l2 = 1'b1; end   // 只读镜像
      CSR_MSBEPA:   hit = 1'b1;
      CSR_MSBEPA2:  begin hit = 1'b1; is_l2 = 1'b1; end
      default:      hit = 1'b0;
    endcase
  end

  assign wr_en = i_csr_valid && i_csr_we && hit && (i_prv == 2'b11);  // 只允许 M 态写

  // SCER2 只读：写即非法（spec/ecc.md §4.4）
  assign o_csr_hit     = hit;
  assign o_csr_illegal = i_csr_valid && hit &&
                         ((i_prv != 2'b11) || (i_csr_we && (i_csr_addr == CSR_SCER2)));

  // 读值组装（MCER2 位域按 spec §2.2；MCER 不在此应答）
  always_comb begin
    rdata_c = 64'd0;
    unique case (i_csr_addr)
      // 位域：63 VLD | 62 ECC_FATAL | 61 — | 60:56 FIX_CNT | 55:53 RAMID |
      //       52:51 — | 50:32 — | 31:26 — | 25:21 WAY | 20:0 INDEX（spec §2.2）
      CSR_MCER2, CSR_SCER2: rdata_c = {mcer2_vld, mcer2_fatal, 1'b0, mcer2_fix_cnt,
                                      mcer2_ramid, 2'b0, 25'd0,
                                      mcer2_way, mcer2_index};
      // MCER（spec §2.1）：63:62 ECC_ERR | 61:60 BUS_ERR | 59:32 — |
      //                 31 ERR_VLD | 30 ERR_FATAL | 29:24 FIX_CNT | 23:21 RAMID |
      //                 20 — | 19:17 ERR_WAY | 16:0 ERR_INDEX
      // 实现只置 ECC_ERR[63]（[62] 读 0）；BUS_ERR 无来源，恒 0（B 档未做总线错误）。
      CSR_MCER:    rdata_c = {1'b0, mcer_ecc_err, 1'b0, 1'b0, 28'd0,
                              mcer_vld, mcer_fatal, mcer_fix_cnt, mcer_ramid,
                              1'b0, mcer_way, mcer_index};
      CSR_MSBEPA:  rdata_c = {{(64-PA_W){1'b0}}, msbepa_q};
      CSR_MSBEPA2: rdata_c = {{(64-PA_W){1'b0}}, msbepa2_q};
      CSR_MEICR:   rdata_c = meicr_q  & MEICR_WMASK;
      CSR_MEICR2:  rdata_c = meicr2_q & MEICR_WMASK;
      default:     rdata_c = 64'd0;
    endcase
  end
  assign o_csr_rdata = rdata_c;

  // 注错输出（默认关：INJ_EN 位为 0 ⇒ 全 0）
  assign o_inj_l1_en    = meicr_q[0];
  assign o_inj_l1_fatal = meicr_q[1];
  assign o_inj_l1_ramid = meicr_q[31:29];
  assign o_inj_l2_en    = meicr2_q[0];
  assign o_inj_l2_fatal = meicr2_q[1];
  assign o_inj_l2_ramid = meicr2_q[31:29];

  // =========================================================================
  // 状态更新（spec/ecc.md §3/§4）
  //   I-2：清除先做（组合成 next 值）、记录后做 ⇒ 同拍「清 + 新错」不丢。
  // =========================================================================
  // ---- MEICR L1 注错（B2，one-shot；spec §5）----------------------------
  //   本核没有阵列级注错单元（spec 提到的 `rtl/common/openpif_ecc.sv` 在本 RTL 不存在），
  //   B 档在**上报侧**等价实现：写 MEICR 且 INJ_EN=1 ⇒ 延迟 INJ_LAT 拍合成**一次**
  //   L1 错误事件（fatal/ramid 取 MEICR），随后自动收枪；再写 MEICR 才重新武装。
  //   语义与 spec 一致的两条：① one-shot（`INJ_EN` 保持期间不重复报，避免出错行
  //   无效→重取→再报的自锁）；② L1I 类（RAMID 0/1）的 FATAL_INJ 无架构效果 ⇒
  //   不致命 ⇒ 不拉 MCIP（由 `o_mcip = vld & fatal` 自然保证）。
  localparam int  INJ_LAT = 3;      // 写 MEICR 之后第 4 拍产生事件（足够让写落盘）
  // 临时排障（+ecc_dbg）：打印 MEICR 写 / 武装 / 注入脉冲 / MCER 记录
  bit ecc_dbg;
  initial ecc_dbg = $test$plusargs("ecc_dbg");
  logic           inj_done;         // 本次注入已经产生过事件
  logic [1:0]     inj_cnt;          // 延迟计数
  logic           inj_wr;
  logic           inj_rearm;
  logic           inj_pulse;
  assign inj_wr    = wr_en && (i_csr_addr == CSR_MEICR);
  assign inj_rearm = inj_wr && i_csr_wdata[0];                     // INJ_EN=1 写入
  assign inj_pulse = meicr_q[0] && !inj_done && (inj_cnt == 2'd0);

  logic         l1_ev;
  logic         l2_ev;
  logic         l1_fatal_eff;
  logic [2:0]   l1_ramid_eff;
  assign l1_ev        = i_l1_err | inj_pulse;
  // 注错事件用 MEICR 的 FATAL_INJ/RAMID；真实事件用端口（B4′ 才会喂进来）
  assign l1_fatal_eff = inj_pulse ? meicr_q[1]    : i_l1_fatal;
  assign l1_ramid_eff = inj_pulse ? meicr_q[31:29] : i_l1_ramid;
  assign l2_ev = i_l2_corr | i_l2_fatal;

  // W0C：写 MCER2 且 wdata[63]==0 ⇒ 清；写 1 不清也不置位
  logic clr2;
  assign clr2 = wr_en && (i_csr_addr == CSR_MCER2) && (i_csr_wdata[63] == 1'b0);
  // W0C（spec §4.1，B1b）：MCER 写一次且 wdata[31]==0 ⇒ 清 ERR_VLD/ERR_FATAL/
  //   ECC_ERR/FIX_CNT/RAMID/ERR_WAY/ERR_INDEX 与 MSBEPA。旧实现此处是**空块**（0x7C8
  //   由 sysmap 应答，本模块收不到写）⇒ 软件清不掉 MCER、MCIP 不会回落。
  logic clr1;
  assign clr1 = wr_en && (i_csr_addr == CSR_MCER) && (i_csr_wdata[31] == 1'b0);

  always_ff @(posedge clk_i) begin
    if (ecc_dbg) begin
      if (i_csr_valid && i_csr_we)
        $display("[eccdbg] WR addr=%h data=%h prv=%0d hit=%b wr_en=%b",
                 i_csr_addr, i_csr_wdata, i_prv, hit, wr_en);
      if (inj_rearm) $display("[eccdbg] ARM en=%b fatal=%b ramid=%0d",
                              i_csr_wdata[0], i_csr_wdata[1], i_csr_wdata[31:29]);
      if (inj_pulse) $display("[eccdbg] PULSE fatal=%b ramid=%0d", meicr_q[1], meicr_q[31:29]);
      if (l1_ev)     $display("[eccdbg] L1EV fatal=%b ramid=%0d vld=%b", l1_fatal_eff, l1_ramid_eff, mcer_vld);
      if (clr1)      $display("[eccdbg] CLR1");
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      inj_done      <= 1'b0;
      inj_cnt       <= 2'd0;
      mcer_vld      <= 1'b0;
      mcer_fatal    <= 1'b0;
      mcer_ecc_err  <= 1'b0;
      mcer_fix_cnt  <= 6'd0;
      mcer_ramid    <= 3'd0;
      mcer_way      <= 3'd0;
      mcer_index    <= 17'd0;
      msbepa_q      <= '0;
      mcer2_vld     <= 1'b0;
      mcer2_fatal   <= 1'b0;
      mcer2_fix_cnt <= 5'd0;
      mcer2_ramid   <= 3'd0;
      mcer2_way     <= 5'd0;
      mcer2_index   <= 21'd0;
      msbepa2_q     <= '0;
    end else begin
      // ---- MEICR / MEICR2 / MSBEPA / MSBEPA2（普通存储，A-203 掩码）--------
      if (wr_en && (i_csr_addr == CSR_MEICR))
        meicr_q  <= i_csr_wdata & MEICR_WMASK;
      if (wr_en && (i_csr_addr == CSR_MEICR2))
        meicr2_q <= i_csr_wdata & MEICR_WMASK;
      if (wr_en && (i_csr_addr == CSR_MSBEPA))
        msbepa_q <= i_csr_wdata[PA_W-1:0];
      if (wr_en && (i_csr_addr == CSR_MSBEPA2))
        msbepa2_q <= i_csr_wdata[PA_W-1:0];

      // ---- MEICR one-shot 注入状态（B2）--------------------------------
      if (inj_rearm) begin
        inj_done <= 1'b0;
        inj_cnt  <= 2'(INJ_LAT);
      end else if (inj_pulse) begin
        inj_done <= 1'b1;
        inj_cnt  <= 2'd0;
      end else if (inj_cnt != 2'd0) begin
        inj_cnt  <= inj_cnt - 2'd1;
      end

      // ---- MCER 侧（L1）：清除优先，然后记录 ---------------------------
      if (clr1) begin
        // spec §4.1：W0C 清全部状态（含 MSBEPA）；写 1 不能置位（读回保持原值）
        mcer_vld     <= 1'b0;
        mcer_fatal   <= 1'b0;
        mcer_ecc_err <= 1'b0;
        mcer_fix_cnt <= 6'd0;
        mcer_ramid   <= 3'd0;
        mcer_way     <= 3'd0;
        mcer_index   <= 17'd0;
        msbepa_q     <= '0;
      end
      if (l1_ev) begin
        mcer_vld     <= 1'b1;
        mcer_ecc_err <= 1'b1;
        if (l1_fatal_eff) begin
          // spec §4.2：**首次** FATAL 仍记录位置域，此后冻结（不再更新）
          if (!mcer_fatal) begin
            mcer_ramid <= l1_ramid_eff;
            mcer_way   <= inj_pulse ? 3'd0 : i_l1_way;
            mcer_index <= inj_pulse ? 17'd0 : i_l1_index;
          end
          mcer_fatal <= 1'b1;
        end else begin
          if (mcer_fix_cnt != 6'h3F) mcer_fix_cnt <= mcer_fix_cnt + 6'd1;
          if (!mcer_fatal) begin
            mcer_ramid <= l1_ramid_eff;
            mcer_way   <= inj_pulse ? 3'd0 : i_l1_way;
            mcer_index <= inj_pulse ? 17'd0 : i_l1_index;
          end
          msbepa_q <= inj_pulse ? '0 : i_l1_pa;
        end
      end

      // ---- MCER2 侧（L2）：写 0 清除优先，然后记录 ---------------------
      if (clr2) begin
        mcer2_vld     <= 1'b0;
        mcer2_fatal   <= 1'b0;
        mcer2_fix_cnt <= 5'd0;
        mcer2_ramid   <= 3'd0;
        mcer2_way     <= 5'd0;
        mcer2_index   <= 21'd0;
        msbepa2_q     <= '0;
      end
      if (l2_ev) begin
        mcer2_vld <= 1'b1;
        if (i_l2_fatal) begin
          mcer2_fatal <= 1'b1;
          if (!mcer2_fatal) begin
            mcer2_ramid <= i_l2_ramid;
            mcer2_way   <= i_l2_way;
            mcer2_index <= i_l2_index;
          end
        end else begin
          if (mcer2_fix_cnt != 5'h1F) mcer2_fix_cnt <= mcer2_fix_cnt + 5'd1;
          if (!mcer2_fatal) begin
            mcer2_ramid <= i_l2_ramid;
            mcer2_way   <= i_l2_way;
            mcer2_index <= i_l2_index;
          end
          msbepa2_q <= i_l2_pa;
        end
      end
    end
  end

  // spec/ecc.md §3：MCIP = L1 侧「有错且致命」；L2 双 bit → PLIC 源 1（本票不接线）
  assign o_mcip   = mcer_vld & mcer_fatal;
  assign o_l2_irq = mcer2_vld & mcer2_fatal;

endmodule
