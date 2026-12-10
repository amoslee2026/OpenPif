// openpif_vec_mem.sv — 向量访存元素定序器（S3 基底切片，单元级交付）
//
// 职责（fpu_vector.md §5.3/§5.4、rvv.md 附录 A-6）：
//   1) 元素循环：k = vstart..vl-1，每拍至多 1 个元素请求（mop=00 unit-stride 步长
//      EEW/8；mop=01 strided 步长 = i_stride 字节）。nf≠0（segment）与 indexed
//      （mop=10/11，偏移来自 vs2 元素，需 VR 侧喂偏移）不在本切片——接口已按
//      「调用方供元素数据/偏移」留口，见 i_elem_user/i_elem_req_user。
//   2) 掩码过滤：vm=0 时 v0 扁平位=0 的元素**不发请求**（地址照推进、不写 VR），
//      RVV §5.4（masked-off 元素不得访存、不得因此 fault）。
//   3) fault 语义（§5.4，本实现取 RVV 标准——手册 §8.4 差异登记 fpu_vector §11 U-2）：
//      · 普通 load/store：首 fault ⇒ cause 13/15 + vstart=k（o_fault_*），
//        丢弃 k 之后的请求，已写回元素保持；完成（o_done）带 o_fault=1。
//      · fault-only-first（仅 mop=00 load）：首 fault ⇒ vl_eff=k、vstart=k、
//        **不陷入**，正常完成。
//   4) load 数据流：每个被接受的元素响应经 o_ld_elem_* 单拍流出（元素号+EEW 数据），
//        由调用方按 VR 字节写；store 的元素数据由调用方经 i_st_elem 供给。
//   5) vstart 续算：起点 = i_vstart（运算类 vstart≠0 判非法的口径不适用于访存，
//      §5.4 的 fault 重入靠它）。
//
// 不做：VA→PA（调用方接 DTLB）、行/页拆分（o_elem_va 为元素首字节 VA，请求粒度
//   = EEW ≤ 8B，天然不跨 16B 窗）、AMO、vs2 偏移的 indexed、segment。
//
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4
// @spec-ref RVV 1.0 §5.4/§7.3/§7.8（unit-stride/strided/FOF/掩码）
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
module openpif_vec_mem
  import openpif_params_pkg::*;
#(
    parameter int VLEN_P = VLEN
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush_i,          // 当拍取消：回 idle，不出 fault、不写 VR

    // ---- 请求（发射拍快照；调用方保证在位期间不撤回）----------------------
    input  logic        i_req_valid,
    output logic        o_req_ready,      // idle 时为 1
    input  logic        i_is_store,
    input  logic        i_is_ffo,         // fault-only-first（仅 mop=00 load）
    input  logic [1:0]  i_mop,            // 00=unit-stride 01=strided
    input  logic [2:0]  i_eew,            // 0=e8..3=e64（EEW 独立于 SEW，RVV §7.3）
    input  logic        i_vm,             // 1 = 不掩码
    input  logic [127:0] i_v0,            // 掩码位（扁平元素号）
    input  logic [7:0]  i_vl,
    input  logic [7:0]  i_vstart,         // 重入点
    input  logic [63:0] i_base_va,        // 首元素字节 VA（AGU 算好的 rs1+off）
    input  logic [63:0] i_stride,         // strided 步长（rs2 GPR，字节）

    // ---- store 元素数据（调用方按元素号供数；EW ≤ 64 bit）-----------------
    input  logic [63:0] i_st_elem,

    // ---- 元素请求流（每拍至多 1 个；调用方接 DTLB/LSU）--------------------
    output logic        o_elem_req_valid,
    input  logic        i_elem_req_ready,
    output logic [63:0] o_elem_va,        // 元素首字节 VA
    output logic [3:0]  o_elem_nbytes,    // 1/2/4/8
    output logic [63:0] o_elem_wdata,     // store：i_st_elem 原样
    output logic [7:0]  o_elem_idx,       // 元素号（旁带，fault 定位用）
    input  logic        i_elem_rsp_valid, // 响应（与请求可异拍；单飞 ⇒ 无乱序）
    input  logic [63:0] i_elem_rsp_data,  // load 数据
    input  logic        i_elem_rsp_fault, // 该元素访问 fault（cause 13/15 由调用方
                                          //   按 load/store 给；本层不区分方向）
    output logic        o_ld_elem_valid,  // load 元素写 VR 流（掩码过、无 fault）
    output logic [7:0]  o_ld_elem_idx,
    output logic [63:0] o_ld_elem_data,

    // ---- 完成 / fault ------------------------------------------------------
    output logic        o_done,           // 成功（含 FFO 截断）或 fault 完成
    output logic        o_fault,          // 1 = 本指令以异常收尾（非 FFO）
    output logic [4:0]  o_fault_cause,    // 13 load / 15 store（调用方给定方向）
    output logic [63:0] o_fault_tval,     // fault 元素 VA（mtval 口径）
    output logic [7:0]  o_vstart_k,       // fault/FFO 的重入元素号
    output logic [7:0]  o_vl_eff          // FFO 截断后的 vl（软件 csrr vl 读到）
);

  localparam int EW_MAX = 8;

  // ---- 状态 --------------------------------------------------------------
  logic            busy_q;
  logic            is_store_q, is_ffo_q, vm_q;
  logic [1:0]      mop_q;
  logic [2:0]      eew_q;
  logic [7:0]      vl_q, k_q;                // k_q = 当前元素号
  logic [63:0]     base_q, stride_q;
  logic [127:0]    v0_q;

  logic [3:0]      ew_bytes;                 // 1/2/4/8（EEW 字节数）
  logic [2:0]      ew_log2;                  // log2(ew_bytes)
  logic [7:0]      k_end;                    // 循环上界（FFO fault 时收缩）
  logic            rsp_wait_q;               // 已发请求，等响应
  logic            fault_q;                  // 已捕获 fault，排空后完成
  logic            ffo_q;                    // 本次以 FFO 截断收尾
  logic [7:0]      fault_k_q;                // fault/FFO 的元素号（k_q 在请求拍已+1）

  always_comb begin
    unique case (eew_q)
      3'd0:    begin ew_bytes = 4'd1; ew_log2 = 3'd0; end
      3'd1:    begin ew_bytes = 4'd2; ew_log2 = 3'd1; end
      3'd2:    begin ew_bytes = 4'd4; ew_log2 = 3'd2; end
      default: begin ew_bytes = 4'd8; ew_log2 = 3'd3; end
    endcase
  end

  logic accepting;
  assign accepting = i_req_valid && o_req_ready && !busy_q;

  // ---- 请求生成 ----------------------------------------------------------
  // 掩码关断的元素不发请求（RVV §5.4），地址/元素号照常推进。
  logic k_masked;
  assign k_masked = !vm_q && !v0_q[32'(k_q)];

  assign o_req_ready   = !busy_q;
  assign o_elem_req_valid = busy_q && !rsp_wait_q && !fault_q &&
                            (int'(k_q) < int'(k_end)) && !k_masked;
  assign o_elem_va     = (mop_q == 2'b01)
                         ? (base_q + k_q * stride_q)
                         : (base_q + (64'(k_q) << ew_log2));
  assign o_elem_nbytes = ew_bytes;
  assign o_elem_wdata  = i_st_elem;
  assign o_elem_idx    = k_q;

  // ---- 完成 --------------------------------------------------------------
  // k_q = 「下一个待发元素号」（响应拍不推进）⇒ 全部发完且无待决响应 = k_q>=k_end。
  // 旧式 (k+1>=k_end) 会在最后一元素尚未发出时就误报 done（tb_vec_mem 实测）。
  logic last_elem;
  assign last_elem = (int'(k_q) >= int'(k_end));
  assign o_done = busy_q && !rsp_wait_q && (fault_q || last_elem);
  assign o_fault       = fault_q && !ffo_q;
  assign o_fault_cause = is_store_q ? 5'd15 : 5'd13;
  assign o_fault_tval  = base_q + (64'(k_q) *
                         ((mop_q == 2'b01) ? 64'(stride_q) : (64'd1 << ew_log2)));
  assign o_vstart_k    = fault_q ? fault_k_q : 8'd0;
  assign o_vl_eff      = ffo_q ? fault_k_q : vl_q;

  // ---- 拍序 --------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q <= 1'b0;
      fault_k_q <= 8'd0;
    end else if (flush_i) begin
      // 取消：无架构副作用（fault/vstart 由调用方在完成路径处理，取消不产生）
      busy_q     <= 1'b0;
      rsp_wait_q <= 1'b0;
      fault_q    <= 1'b0;
      ffo_q      <= 1'b0;
    end else if (!busy_q) begin
      if (accepting) begin
        fault_k_q  <= 8'd0;
        busy_q     <= 1'b1;
        is_store_q <= i_is_store;
        is_ffo_q   <= i_is_ffo;
        ffo_q      <= 1'b0;
        fault_q    <= 1'b0;
        vm_q       <= i_vm;
        mop_q      <= i_mop;
        eew_q      <= i_eew;
        vl_q       <= i_vl;
        k_q        <= i_vstart;
        k_end      <= i_vl;
        base_q     <= i_base_va;
        stride_q   <= i_stride;
        v0_q       <= i_v0;
        rsp_wait_q <= 1'b0;
      end
    end else if (fault_q) begin
      // fault 已捕获：等 k_end 收缩后的完成拍（上方 o_done 组合给出）
      if (o_done) begin
        busy_q  <= 1'b0;
        fault_q <= 1'b0;
        ffo_q   <= 1'b0;
      end
    end else if (rsp_wait_q) begin
      if (i_elem_rsp_valid) begin
        // k 只在**请求拍**推进（响应拍不再 +1——否则下一元素被跳过，
        // 2026-12-02 tb_vec_mem T1 实测 4 元素只发 2 个请求）。
        rsp_wait_q <= 1'b0;
        if (i_elem_rsp_fault) begin
          fault_q   <= 1'b1;
          fault_k_q <= k_q - 8'd1;          // 本响应的元素 = 发出时的 k_q-1
          if (is_ffo_q) begin
            ffo_q  <= 1'b1;
            k_end  <= k_q;                  // vl_eff = k（本元素不含）
          end else begin
            k_end  <= k_q;                  // 本元素已 fault，下一元素不再发
          end
        end
      end
    end else begin
      // 请求拍：掩码关断元素直接推进；发出请求的元素等响应。
      // **正常完成**：k 走完且无待决请求 ⇒ 回 idle（done 组合已为 1；
      //   2026-12-02 实测：缺此清除会让 busy 永挂，下一条指令永不受理）。
      if ((int'(k_q) >= int'(k_end)) && !fault_q) begin
        busy_q <= 1'b0;
      end else if ((int'(k_q) < int'(k_end)) && !k_masked && i_elem_req_ready) begin
        rsp_wait_q <= 1'b1;
        k_q        <= k_q + 8'd1;         // 旁带/VA 已按 k_q 组合给出
      end else if ((int'(k_q) < int'(k_end)) && k_masked) begin
        k_q <= k_q + 8'd1;
      end
    end
  end

  // ---- load 数据流出（响应拍；fault/掩码关断元素不出）--------------------
  assign o_ld_elem_valid = busy_q && rsp_wait_q && i_elem_rsp_valid &&
                           !i_elem_rsp_fault && !is_store_q && !fault_q;
  assign o_ld_elem_idx   = k_q - 8'd1;      // 响应拍对应的是 k_q-1 的请求
  assign o_ld_elem_data  = i_elem_rsp_data;

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (accepting) begin
        assert (i_vl >= i_vstart) else $error("vec_mem: vl < vstart");
        assert ((i_vstart == 0) || (i_mop == 2'b00) || (i_mop == 2'b01))
          else $error("vec_mem: vstart 续算仅支持 unit/strided（S3 切片）");
      end
      if (o_done && o_fault && ffo_q)
        $error("vec_mem: FFO 截断不得以异常收尾");
    end
  end
`endif

  // lint：EW_MAX 保留给 indexed/segment 扩展位宽审计
  logic unused_ew_max;
  assign unused_ew_max = ^{1'b0, logic'(EW_MAX[0])};

endmodule
