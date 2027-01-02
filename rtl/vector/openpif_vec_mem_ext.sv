// openpif_vec_mem_ext.sv — 向量访存元素定序器（RVV 1.0 全形式）
//
// 与 `openpif_vec_mem`（S3 基线：unit-stride + strided、NFIELDS=1）的关系：
//   本模块是它的**超集**，`i_mop` 直接用 RVV 原生编码、新增 `i_nf` / `i_idx_elem`
//   与 field 旁带。基线实例（`vu_exec::u_vmem`）在接线补丁里改指本模块后，旧模块
//   即被取代（见回包）。基线版本保留期间两模块行为在 unit/strided/nf=0 上逐位一致
//   （`tb_vec_mem` 继续守护基线，`tb_vec_mem_ext` 守护本模块）。
//
// 支持的指令形式（RVV 1.0 §7.2 编码，装配器实测）：
//   · unit-stride `vle<eew>.v` / `vse<eew>.v`（mop=00, nf=0, lumop/sumop=0）
//   · strided `vlse<eew>.v` / `vsse<eew>.v`（mop=10；步长 = rs2 GPR，**可为 0/负**）
//   · indexed-unordered / indexed-ordered（mop=01/11；偏移 = vs2 元素，零扩展
//     §7.4，字节单位；两形式在定序器层面同构——ordered 只约束访存顺序，本实现
//     单飞串行 ⇒ 恒有序）
//   · segment `vlseg<nf+1>e<eew>` / `vsseg...`（nf=1..7 ⇒ NFIELDS=2..8）：
//     段 k 的字段 f 地址 = seg_base(k) + f*EEW；段间距 = NFIELDS*EEW（unit）、
//     rs2 步长（strided）、vs2 偏移（indexed）
//   · fault-only-first `vle<eew>ff.v`（unit-stride load，lumop=0b10000）与
//     `vlseg...ff.v`（FOF segment）：**只有 k=0 的 fault 才陷入**（§7.5），k>0 时
//     截断 `vl=k`、不陷入、`vstart=k`
//   · mew=1 不接受（§7.2「expanded memory sizes of 128 bits and above ... currently
//     reserved」+ 本核 ELEN=64 ⇒ 非法指令由译码/执行侧给出，不进本模块）
//
// 语义要点
//   1) 掩码以**整段**为单位（§7.5）：vm=0 且 v0[k]=0 ⇒ 该段 nf+1 个字段全部不发
//      请求、不写 VR，k 照常推进。
//   2) fault（§5.4/§7.5）：非 FOF 时首 fault ⇒ cause（load 13 / store 15，由调用方
//      按方向最终定）、`vstart=k`（**segment 粒度**，§7.5「vstart ... in units of
//      whole segments」）、丢弃 k 之后全部请求；已写回元素保持。段内 f 之前的字段
//      已写回属规范允许的「subset of the faulting segment's accesses」。
//   3) FOF：k=0 fault ⇒ 正常陷入（`vl` 不变）；k>0 fault ⇒ `vl_eff=k`、`o_fault=0`。
//   4) 元素序号 `o_elem_idx` / field `o_elem_field` 是**请求拍**旁带；响应拍对应值
//      由 `iss_k_q/iss_f_q` 锁存给出（旧实现用 `k-1` 反推，segment 下失效）。
//   5) 地址一律 64 bit 模运算 ⇒ 负 stride / 回绕地址行为与标量 AGU 一致。
//
// 不在本模块：VA→PA / 页拆分（LSU 组引擎做）、AMO、whole-register load/store
//   （lumop/sumop=0b01000，未实现，译码侧非法）、mask load/store（0b01011，未实现）。
//
// @spec-ref RVV 1.0 §7.2（编码：mop/nf/lumop-sumop、mew 保留）、§7.3/§7.4（strided/
//           indexed 地址生成、index 零扩展）、§7.5（segment/FOF/vstart 粒度）
// @spec-ref RVV 1.0 §5.4（vstart 重入与已写回元素保持）
// @spec-ref spec/design/microarch/fpu_vector.md §5.3/§5.4
// @spec-ref spec/design/microarch/rvv.md 附录 A-6
module openpif_vec_mem_ext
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
    input  logic        i_is_ffo,         // fault-only-first（unit-stride load，lumop=0b10000）
    input  logic [1:0]  i_mop,            // RVV 原生：00=unit 01=indexed-unordered
                                          //            10=strided 11=indexed-ordered
    input  logic [2:0]  i_eew,            // 数据 EEW 指数（indexed 时 = SEW 指数，§7.4）
    input  logic [2:0]  i_nf,             // NFIELDS-1（segment）；0 = 单字段
    input  logic        i_vm,             // 1 = 不掩码
    input  logic [127:0] i_v0,            // 掩码位（段号 = 扁平元素的段索引）
    input  logic [7:0]  i_vl,             // 段数（= 每个字段的元素数）
    input  logic [7:0]  i_vstart,         // 重入点（segment 粒度）
    input  logic [63:0] i_base_va,        // 首段首字段字节 VA
    input  logic [63:0] i_stride,         // strided 步长（rs2 GPR 值，字节，可负）
    input  logic [63:0] i_idx_elem,       // indexed：当前元素 k 的零扩展字节偏移（§7.4）

    // ---- store 元素数据（调用方按 (k,f) 供数；EW ≤ 64 bit）----------------
    input  logic [63:0] i_st_elem,

    // ---- 元素请求流（每拍至多 1 个；调用方接 LSU 组引擎）------------------
    output logic        o_elem_req_valid,
    input  logic        i_elem_req_ready,
    output logic [63:0] o_elem_va,        // 元素（字段）首字节 VA
    output logic [3:0]  o_elem_nbytes,    // 1/2/4/8
    output logic [63:0] o_elem_wdata,     // store：i_st_elem 原样
    output logic [7:0]  o_elem_idx,       // 段号 k（fault 定位/vstart 用）
    output logic [2:0]  o_elem_field,     // 字段号 f（0..nf；VR 号 = vd/vs3 + f*EMUL）
    input  logic        i_elem_rsp_valid, // 响应（与请求可异拍；单飞 ⇒ 无乱序）
    input  logic [63:0] i_elem_rsp_data,  // load 数据
    input  logic        i_elem_rsp_fault, // 该字段访问 fault（cause 方向由调用方定）
    output logic        o_ld_elem_valid,  // load 元素写 VR 流（掩码过、无 fault）
    output logic [7:0]  o_ld_elem_idx,    // 响应拍对应的段号 k
    output logic [2:0]  o_ld_elem_field,  // 响应拍对应的字段号 f
    output logic [63:0] o_ld_elem_data,

    // ---- 完成 / fault ------------------------------------------------------
    output logic        o_done,           // 成功（含 FOF 截断）或 fault 完成
    output logic        o_fault,          // 1 = 本指令以异常收尾（FOF 的 k>0 不算）
    output logic [4:0]  o_fault_cause,    // 13 load / 15 store（调用方给定方向）
    output logic [63:0] o_fault_tval,     // fault 字段 VA（mtval 口径）
    output logic [7:0]  o_vstart_k,       // fault/FOF 的重入段号
    output logic [7:0]  o_vl_eff          // FOF 截断后的 vl（软件 csrr vl 读到）
);

  // ---- 状态 --------------------------------------------------------------
  logic            busy_q;
  logic            is_store_q, is_ffo_q, vm_q;
  logic [1:0]      mop_q;
  logic [2:0]      eew_q, nf_q;
  logic [7:0]      vl_q, k_q;                // k_q = 当前段号
  logic [2:0]      f_q;                      // 当前字段号
  logic [63:0]     base_q, stride_q;
  logic [127:0]    v0_q;

  logic [3:0]      ew_bytes;                 // 1/2/4/8
  logic [7:0]      k_end;                    // 段循环上界（FOF fault 时收缩）
  logic            rsp_wait_q;               // 已发请求，等响应
  logic            fault_q;                  // 已捕获 fault，排空后完成
  logic            ffo_q;                    // 本次以 FOF 截断收尾
  logic [7:0]      fault_k_q;                // fault/FOF 的段号
  logic [63:0]     fault_va_q;               // fault 的精确 VA（mtval）
  // 已发请求的旁带（响应拍回放；取代旧实现的 `k-1` 反推）
  logic [7:0]      iss_k_q;
  logic [2:0]      iss_f_q;
  logic [63:0]     iss_va_q;

  always_comb begin
    unique case (eew_q)
      3'd0:    ew_bytes = 4'd1;
      3'd1:    ew_bytes = 4'd2;
      3'd2:    ew_bytes = 4'd4;
      default: ew_bytes = 4'd8;
    endcase
  end

  logic accepting;
  assign accepting = i_req_valid && o_req_ready && !busy_q;

  // ---- 地址生成（§7.3/§7.4/§7.5）----------------------------------------
  //   indexed  = mop[0]（01 无序 / 11 有序）⇒ 偏移来自 vs2，段内不随 k 线性推进
  //   strided  = mop==10                       ⇒ 段间距 = rs2 字节步长
  //   unit     = mop==00                       ⇒ 段间距 = NFIELDS*EEW（段紧邻）
  logic        mop_indexed;
  logic [3:0]  nf_fields;                    // 1..8
  logic [63:0] seg_base;                     // 当前段首字段 VA（不含字段偏移）
  logic [63:0] elem_va;

  assign mop_indexed = mop_q[0];
  assign nf_fields   = 4'(nf_q) + 4'd1;

  // 段首 = base + k×单元步进（unit）/ base + k×stride（strided）/ base + 索引（indexed）。
  //   unit 的步进 ≤ 64 字节 ⇒ 用 13 位窄乘法（原式 64×64 乘法器是本块 va 路径的主体）；
  //   strided 的 stride 是任意 64 位 GPR 值，保留宽乘法（该分支在 0.400 仍是长路径，
  //   但 strided 访存不在关键用例上，且 mux 之后才进 elem_va）。
  logic [12:0] unit_step;
  assign unit_step = 13'(nf_fields) * 13'(ew_bytes);
  always_comb begin
    if (mop_indexed) seg_base = base_q + i_idx_elem;
    else if (mop_q == 2'b10) seg_base = base_q + 64'(k_q) * stride_q;   // strided
    else                     seg_base = base_q + 64'((13'(k_q) * unit_step));
  end

  // 段内字段偏移 = f × EW：EW 是 2 的幂（eew_q 就是 log2）⇒ 移位，免 64×64 乘法器。
  //   2026-12-08：原式 `64'(f_q) * 64'(ew_bytes)` 让 DC 造 64 位乘法器，
  //   实测 `k_q → vmem_elem_va_o` = 0.4365（0.400 档输出口 required 0.2500，-0.19）。
  logic [63:0] fld_off;
  assign fld_off = 64'(f_q) << eew_q;
  assign elem_va = seg_base + fld_off;

  // ---- 请求生成 ----------------------------------------------------------
  // 掩码关断整段（§7.5：masking applied at the level of whole segments）。
  logic k_masked;
  assign k_masked = !vm_q && !v0_q[32'(k_q)];

  assign o_req_ready      = !busy_q;
  assign o_elem_req_valid = busy_q && !rsp_wait_q && !fault_q &&
                            (int'(k_q) < int'(k_end)) && !k_masked;
  assign o_elem_va        = elem_va;
  assign o_elem_nbytes    = ew_bytes;
  assign o_elem_wdata     = i_st_elem;
  assign o_elem_idx       = k_q;
  assign o_elem_field     = f_q;

  // ---- 完成 --------------------------------------------------------------
  // k_q = 「下一个待发段号」且 f_q = 「该段下一个字段号」⇒ 段走完即 k_q>=k_end。
  // （最后一个字段的响应尚未回来时 rsp_wait_q=1，done 不会提前。）
  logic seg_end;
  assign seg_end = (int'(k_q) >= int'(k_end));
  assign o_done = busy_q && !rsp_wait_q && (fault_q || seg_end);
  assign o_fault       = fault_q && !ffo_q;
  assign o_fault_cause = is_store_q ? 5'd15 : 5'd13;
  assign o_fault_tval  = fault_va_q;
  // fault/FOF 截断都给出重入段号（design spec fpu_vector.md §8：FOF 第 k 元素错 ⇒
  // vstart=k；RVV §5.4 只在 trap 时强制，非 trap 的截断给出同值不改变架构可见性）
  assign o_vstart_k    = (fault_q || ffo_q) ? fault_k_q : 8'd0;
  assign o_vl_eff      = ffo_q ? fault_k_q : vl_q;

  // ---- 拍序 --------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q     <= 1'b0;
      rsp_wait_q <= 1'b0;
      fault_q    <= 1'b0;
      ffo_q      <= 1'b0;
      fault_k_q  <= 8'd0;
      fault_va_q <= 64'd0;
      iss_k_q    <= 8'd0;
      iss_f_q    <= 3'd0;
      iss_va_q   <= 64'd0;
      k_q        <= 8'd0;
      f_q        <= 3'd0;
      k_end      <= 8'd0;
    end else if (flush_i) begin
      // 取消：无架构副作用（fault/vstart 由调用方在完成路径处理）
      busy_q     <= 1'b0;
      rsp_wait_q <= 1'b0;
      fault_q    <= 1'b0;
      ffo_q      <= 1'b0;
    end else if (!busy_q) begin
      if (accepting) begin
        fault_k_q  <= 8'd0;
        fault_va_q <= 64'd0;
        busy_q     <= 1'b1;
        is_store_q <= i_is_store;
        is_ffo_q   <= i_is_ffo;
        ffo_q      <= 1'b0;
        fault_q    <= 1'b0;
        vm_q       <= i_vm;
        mop_q      <= i_mop;
        eew_q      <= i_eew;
        nf_q       <= i_nf;
        vl_q       <= i_vl;
        k_q        <= i_vstart;           // vstart 是段号（§7.5）
        f_q        <= 3'd0;               // 段内从首字段重放
        k_end      <= i_vl;
        base_q     <= i_base_va;
        stride_q   <= i_stride;
        v0_q       <= i_v0;
        rsp_wait_q <= 1'b0;
      end
    end else if (fault_q) begin
      // fault 已捕获：等收缩后的完成拍（上方 o_done 组合给出）
      if (o_done) begin
        busy_q  <= 1'b0;
        fault_q <= 1'b0;
        ffo_q   <= 1'b0;
      end
    end else if (rsp_wait_q) begin
      if (i_elem_rsp_valid) begin
        rsp_wait_q <= 1'b0;
        if (i_elem_rsp_fault) begin
          fault_k_q  <= iss_k_q;
          fault_va_q <= iss_va_q;
          k_end      <= iss_k_q;          // 本段及其后不再发
          f_q        <= 3'd0;
          k_q        <= iss_k_q;
          // FOF：只有段 0 的 fault 陷入；k>0 ⇒ 截断 vl=k、不陷入
          if (is_ffo_q && (int'(iss_k_q) != 0)) ffo_q <= 1'b1;
          else                                 fault_q <= 1'b1;
        end
      end
    end else begin
      // 请求拍：整段掩码关断 ⇒ 直接跳到下一段，不发请求。
      // **正常完成**：段走完且无待决请求 ⇒ 回 idle（done 组合已为 1）。
      if (seg_end) begin
        busy_q <= 1'b0;
      end else if (k_masked) begin
        k_q <= k_q + 8'd1;
        f_q <= 3'd0;
      end else if (i_elem_req_ready) begin
        rsp_wait_q <= 1'b1;
        iss_k_q    <= k_q;
        iss_f_q    <= f_q;
        iss_va_q   <= elem_va;
        if (f_q == nf_q) begin            // 本段末字段 ⇒ 下一段
          k_q <= k_q + 8'd1;
          f_q <= 3'd0;
        end else begin
          f_q <= f_q + 3'd1;
        end
      end
    end
  end

  // ---- load 数据流出（响应拍；fault/掩码关断元素不出）--------------------
  assign o_ld_elem_valid = busy_q && rsp_wait_q && i_elem_rsp_valid &&
                           !i_elem_rsp_fault && !is_store_q && !fault_q;
  assign o_ld_elem_idx   = iss_k_q;
  assign o_ld_elem_field = iss_f_q;
  assign o_ld_elem_data  = i_elem_rsp_data;

`ifndef SYNTHESIS
  // 段号上界：vl ≤ (VLEN/SEW_min)*LMUL_max = VLEN bytes 的元素数（SEW≥8）
  logic [31:0] vl_bound;
  assign vl_bound = 32'(VLEN_P);

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (accepting) begin
        assert (int'(i_vl) >= int'(i_vstart)) else $error("vec_mem_ext: vl < vstart");
        assert (int'(i_vl) <= int'(vl_bound))
          else $error("vec_mem_ext: vl 超出 VLEN 上界");
        assert (int'(i_vstart) <= int'(vl_bound))
          else $error("vec_mem_ext: vstart 超出 VLEN 上界");
        // mew=1 在 RVV 1.0 是保留编码（§7.2），elaboration 侧就该拒：本模块
        // 没有 mew 口，接线方必须保证不进这里。
        assert (i_is_store || !i_is_ffo || (i_mop == 2'b00))
          else $error("vec_mem_ext: FOF 只定义于 unit-stride（§7.5）");
      end
      if (o_done && o_fault && ffo_q)
        $error("vec_mem_ext: FOF 截断不得以异常收尾");
      if (busy_q && !(f_q <= nf_q))
        $error("vec_mem_ext: 字段号越界（f > nf）");
    end
  end
`endif

endmodule
