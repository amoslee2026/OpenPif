// openpif_l2_pkg.sv — L2/总线共享编码、SEC-DED 编解码函数与延时常量
//
// 职责
//   1) L2 请求/状态/MSHR/错误码枚举（`l2_bus.md` §3 §6 §10）；
//   2) 24→7 / 8→5 / 64→8 扩展 Hamming SEC-DED 编解码（§4）；
//   3) 命中延时公式（§5）与 `AxID` class 常量（§6.3）。
//
// 时钟 / 复位
//   纯组合 package，无状态。
//
// 关键不变量
//   I-1 ECC = 扩展 Hamming（SEC）+ 全字偶校验（DED）：单 bit 可纠、双 bit 检出。
//   I-2 校验位布局 `{overall_parity, chk[C-2:0]}`；chk[j] 覆盖位置 p 的 bit j 为 1 的
//       所有数据位（数据位位置跳过 2 的幂，写成常量掩码 E*_Mj / 翻转表 l2_ecc*_flip）。
//   I-3 延时公式与 §5 表一致：默认 3+1+2+1+3 = 10 拍（accept 拍计入）。
//
// @spec-ref spec/design/microarch/l2_bus.md §4（ECC 布局）、§5（命中延时）、§6.3（AxID）
// @spec-ref spec/ip/ecc.md（SEC-DED 语义）
package openpif_l2_pkg;

  import openpif_params_pkg::*;

  // ---- 请求 op（L1D → L2，§3）--------------------------------------------
  // 3'd5/3'd6 与 LSU 的 `l2_req_type_e{L2_NC_LD,L2_NC_ST}` 同值（memory.md §15：
  // L1D 端口按 op 复用，NC 走旁路不分配 MSHR/tag）。core_top 直接把 LSU 的
  // `l2_req_type_o` 接到本端口的 op，因此两边编码必须逐位一致。
  typedef enum logic [2:0] {
    L2_OP_RD         = 3'd0,
    L2_OP_WR         = 3'd1,
    L2_OP_CMO_ADDR   = 3'd2,
    L2_OP_CMO_SETWAY = 3'd3,
    L2_OP_PROBE_RSP  = 3'd4,
    L2_OP_NC_LD      = 3'd5,
    L2_OP_NC_ST      = 3'd6,
    L2_OP_RSVD7      = 3'd7
  } l2_op_e;

  // ---- NC 旁路通道的总线 AxID（§6.3 的 ID 空间划分）---------------------
  // AR 槽已用 0..5（L1D/L1I）、8（PF）、12（CIU）；AW 已用 {src,1'b0,head} = 0/1/4/5；
  // CMO 通道用 4'b1111。NC 读/写各占一个专用 ID，读写通道独立故可不同。
  localparam logic [3:0] L2_NC_BUS_RD_ID = 4'd14;
  localparam logic [3:0] L2_NC_BUS_WR_ID = 4'd13;

  // ---- CIU → L2（§3 ciu_l2_*）--------------------------------------------
  // I-594：SELF_CMO_ALL = th.l2cache.* 三条整表维护（call/iall/ciall）。
  //   子操作在独立的 `ciu_req_subop_i`（0=clean-all 保留行 / 1=flush / 2=invalidate），
  //   与 SELF_CMO（按行，wstrb[1:0] 编码）区分；请求经 `L2_OP_CMO_SETWAY`
  //   走既有 scan 引擎（两 bank 并行扫 512 组 × way），不造第二套协议。
  typedef enum logic [1:0] {
    L2_CIU_SNOOP_FILL  = 2'd0,
    L2_CIU_SELF_CMO    = 2'd1,
    L2_CIU_SELF_CMO_ALL = 2'd2,
    // DCP 从口经同一 CIU 口进入（SI-B3）：op=3 时 `ciu_req_wr_i` 选读/写，
    // 数据/字节使能分别取 `ciu_req_wdata_i[255:0]` / `ciu_req_wstrb_i[31:0]`
    // （32 B 粒度，与 L1D 写同口径）。响应仍走 `ciu_rsp_*`。
    L2_CIU_DCP         = 2'd3
  } l2_ciu_op_e;

  // ---- 行状态（tag 2 bit，§8）--------------------------------------------
  typedef enum logic [1:0] {
    L2_ST_I = 2'd0,
    L2_ST_S = 2'd1,
    L2_ST_E = 2'd2,
    L2_ST_M = 2'd3
  } l2_state_e;

  // ---- MSHR 项状态（§6.2）------------------------------------------------
  typedef enum logic [1:0] {
    L2_MSHR_EMPTY = 2'd0,
    L2_MSHR_WAIT  = 2'd1,  // 等 victim 腾槽 / 待发 AR
    L2_MSHR_DATA  = 2'd2,  // AR 已发，收 R beat
    L2_MSHR_DONE  = 2'd3   // 阵列已写，等响应交付
  } l2_mshr_state_e;

  // ---- 响应端口编码（MSHR.rsp_port，§6.2；DCP 经 CIU 口进入）-------------
  typedef enum logic [1:0] {
    L2_PORT_L1D = 2'd0,
    L2_PORT_L1I = 2'd1,
    L2_PORT_CIU = 2'd2,
    L2_PORT_PF  = 2'd3
  } l2_port_e;

  // ---- 总线错误码（§10）--------------------------------------------------
  typedef enum logic [1:0] {
    L2_ERR_NONE   = 2'd0,
    L2_ERR_SLVERR = 2'd1,
    L2_ERR_DECERR = 2'd2
  } l2_err_e;

  // ---- 命中延时（§5）-----------------------------------------------------
  localparam int L2_TLTNCY  = L2_TAG_LAT - 1;
  localparam int L2_DLTNCY  = L2_DATA_LAT - 1;
  localparam int L2_HIT_LAT = 3 + L2_TAG_SETUP_FLOP + L2_TLTNCY
                            + L2_DATA_SETUP_FLOP + L2_DLTNCY;
  // RTL 固定流水：L0(1)+TSETUP(1)+TAG RAM(2)+CMP(1)+DSETUP(1)+DATA RAM(2)+RESP(1)
  //   = accept 拍起 10 拍（rsp_valid 在第 10 拍，即 accept 后 9 个周期）。
  localparam int L2_RTL_HIT_LAT = 10;

  // ---- AxID class（§6.3）-------------------------------------------------
  localparam logic [1:0] L2_ID_CLASS_L1D = 2'b00;
  localparam logic [1:0] L2_ID_CLASS_L1I = 2'b01;
  localparam logic [1:0] L2_ID_CLASS_PF  = 2'b10;
  localparam logic [1:0] L2_ID_CLASS_DCP = 2'b11;
  localparam logic [3:0] L2_ID_CMO        = 4'b1111;

  // ---- 行内组织 ----------------------------------------------------------
  localparam int L2_LINE_BYTES = BLK_N;       // 64 B
  localparam int L2_BEAT_BYTES = BLK_N / 4;   // 16 B
  localparam int L2_SET_W      = L2_IDX_W;    // 10（PA[15:6]）
  localparam int L2_LSET_W     = L2_SET_W - 1; // 9：bank 内局部组号 PA[15:7]
  localparam int L2_WAY_W      = $clog2(L2_WAYS);
  localparam int L2_MSHR_W     = $clog2(L2_MSHR);
  localparam int L2_TAG_BITS   = L2_TAG_W;    // PA_W - 6 - L2_SET_W

  // =========================================================================
  // SEC-DED 编解码（构造期常量掩码）
  //   位置编码：位置 0 不使用（syndrome=0 表示无错），2 的幂为校验位，
  //   其余位置按序分配给数据位（24 bit → 3..29，8 bit → 3..12，64 bit → 3..71）。
  //   Hamming 覆盖关系写成 `^(d & MASK)` 常量归约；单 bit 纠正按 syndrome 查
  //   常量 case 表得到数据翻转掩码（落在校验位/码字外时为 0）。生成代码里没有
  //   运行期变长/变址循环；语义与逐位展开的比对模型逐位一致
  //   （verification/tb/unit/l2/tb_l2_ecc.sv 全量对拍）。
  // =========================================================================

  // Hamming 覆盖掩码：只保留"位置 p 的 bit j 为 1"的数据位。
  localparam logic [23:0] E24_M0 = 24'haa_ad5b;
  localparam logic [23:0] E24_M1 = 24'h33_366d;
  localparam logic [23:0] E24_M2 = 24'hc3_c78e;
  localparam logic [23:0] E24_M3 = 24'hfc_07f0;
  localparam logic [23:0] E24_M4 = 24'hff_f800;
  localparam logic [7:0]  E8_M0  = 8'h5b;
  localparam logic [7:0]  E8_M1  = 8'h6d;
  localparam logic [7:0]  E8_M2  = 8'h8e;
  localparam logic [7:0]  E8_M3  = 8'hf0;
  localparam logic [63:0] E64_M0 = 64'hab55_5555_56aa_ad5b;
  localparam logic [63:0] E64_M1 = 64'hcd99_9999_9b33_366d;
  localparam logic [63:0] E64_M2 = 64'hf1e1_e1e1_e3c3_c78e;
  localparam logic [63:0] E64_M3 = 64'h01fe_01fe_03fc_07f0;
  localparam logic [63:0] E64_M4 = 64'h01ff_fe00_03ff_f800;
  localparam logic [63:0] E64_M5 = 64'h01ff_ffff_fc00_0000;
  localparam logic [63:0] E64_M6 = 64'hfe00_0000_0000_0000;

  // syndrome → 数据翻转掩码（常量表；非数据位位置恒 0）。
  function automatic logic [23:0] l2_ecc24_flip(input logic [5:0] s);
    case (s)
      6'd3: l2_ecc24_flip = 24'h000001;
      6'd5: l2_ecc24_flip = 24'h000002;
      6'd6: l2_ecc24_flip = 24'h000004;
      6'd7: l2_ecc24_flip = 24'h000008;
      6'd9: l2_ecc24_flip = 24'h000010;
      6'd10: l2_ecc24_flip = 24'h000020;
      6'd11: l2_ecc24_flip = 24'h000040;
      6'd12: l2_ecc24_flip = 24'h000080;
      6'd13: l2_ecc24_flip = 24'h000100;
      6'd14: l2_ecc24_flip = 24'h000200;
      6'd15: l2_ecc24_flip = 24'h000400;
      6'd17: l2_ecc24_flip = 24'h000800;
      6'd18: l2_ecc24_flip = 24'h001000;
      6'd19: l2_ecc24_flip = 24'h002000;
      6'd20: l2_ecc24_flip = 24'h004000;
      6'd21: l2_ecc24_flip = 24'h008000;
      6'd22: l2_ecc24_flip = 24'h010000;
      6'd23: l2_ecc24_flip = 24'h020000;
      6'd24: l2_ecc24_flip = 24'h040000;
      6'd25: l2_ecc24_flip = 24'h080000;
      6'd26: l2_ecc24_flip = 24'h100000;
      6'd27: l2_ecc24_flip = 24'h200000;
      6'd28: l2_ecc24_flip = 24'h400000;
      6'd29: l2_ecc24_flip = 24'h800000;
      default: l2_ecc24_flip = '0;
    endcase
  endfunction

  function automatic logic [7:0] l2_ecc8_flip(input logic [3:0] s);
    case (s)
      4'd3: l2_ecc8_flip = 8'h01;
      4'd5: l2_ecc8_flip = 8'h02;
      4'd6: l2_ecc8_flip = 8'h04;
      4'd7: l2_ecc8_flip = 8'h08;
      4'd9: l2_ecc8_flip = 8'h10;
      4'd10: l2_ecc8_flip = 8'h20;
      4'd11: l2_ecc8_flip = 8'h40;
      4'd12: l2_ecc8_flip = 8'h80;
      default: l2_ecc8_flip = '0;
    endcase
  endfunction

  function automatic logic [63:0] l2_ecc64_flip(input logic [6:0] s);
    case (s)
      7'd3: l2_ecc64_flip = 64'h0000000000000001;
      7'd5: l2_ecc64_flip = 64'h0000000000000002;
      7'd6: l2_ecc64_flip = 64'h0000000000000004;
      7'd7: l2_ecc64_flip = 64'h0000000000000008;
      7'd9: l2_ecc64_flip = 64'h0000000000000010;
      7'd10: l2_ecc64_flip = 64'h0000000000000020;
      7'd11: l2_ecc64_flip = 64'h0000000000000040;
      7'd12: l2_ecc64_flip = 64'h0000000000000080;
      7'd13: l2_ecc64_flip = 64'h0000000000000100;
      7'd14: l2_ecc64_flip = 64'h0000000000000200;
      7'd15: l2_ecc64_flip = 64'h0000000000000400;
      7'd17: l2_ecc64_flip = 64'h0000000000000800;
      7'd18: l2_ecc64_flip = 64'h0000000000001000;
      7'd19: l2_ecc64_flip = 64'h0000000000002000;
      7'd20: l2_ecc64_flip = 64'h0000000000004000;
      7'd21: l2_ecc64_flip = 64'h0000000000008000;
      7'd22: l2_ecc64_flip = 64'h0000000000010000;
      7'd23: l2_ecc64_flip = 64'h0000000000020000;
      7'd24: l2_ecc64_flip = 64'h0000000000040000;
      7'd25: l2_ecc64_flip = 64'h0000000000080000;
      7'd26: l2_ecc64_flip = 64'h0000000000100000;
      7'd27: l2_ecc64_flip = 64'h0000000000200000;
      7'd28: l2_ecc64_flip = 64'h0000000000400000;
      7'd29: l2_ecc64_flip = 64'h0000000000800000;
      7'd30: l2_ecc64_flip = 64'h0000000001000000;
      7'd31: l2_ecc64_flip = 64'h0000000002000000;
      7'd33: l2_ecc64_flip = 64'h0000000004000000;
      7'd34: l2_ecc64_flip = 64'h0000000008000000;
      7'd35: l2_ecc64_flip = 64'h0000000010000000;
      7'd36: l2_ecc64_flip = 64'h0000000020000000;
      7'd37: l2_ecc64_flip = 64'h0000000040000000;
      7'd38: l2_ecc64_flip = 64'h0000000080000000;
      7'd39: l2_ecc64_flip = 64'h0000000100000000;
      7'd40: l2_ecc64_flip = 64'h0000000200000000;
      7'd41: l2_ecc64_flip = 64'h0000000400000000;
      7'd42: l2_ecc64_flip = 64'h0000000800000000;
      7'd43: l2_ecc64_flip = 64'h0000001000000000;
      7'd44: l2_ecc64_flip = 64'h0000002000000000;
      7'd45: l2_ecc64_flip = 64'h0000004000000000;
      7'd46: l2_ecc64_flip = 64'h0000008000000000;
      7'd47: l2_ecc64_flip = 64'h0000010000000000;
      7'd48: l2_ecc64_flip = 64'h0000020000000000;
      7'd49: l2_ecc64_flip = 64'h0000040000000000;
      7'd50: l2_ecc64_flip = 64'h0000080000000000;
      7'd51: l2_ecc64_flip = 64'h0000100000000000;
      7'd52: l2_ecc64_flip = 64'h0000200000000000;
      7'd53: l2_ecc64_flip = 64'h0000400000000000;
      7'd54: l2_ecc64_flip = 64'h0000800000000000;
      7'd55: l2_ecc64_flip = 64'h0001000000000000;
      7'd56: l2_ecc64_flip = 64'h0002000000000000;
      7'd57: l2_ecc64_flip = 64'h0004000000000000;
      7'd58: l2_ecc64_flip = 64'h0008000000000000;
      7'd59: l2_ecc64_flip = 64'h0010000000000000;
      7'd60: l2_ecc64_flip = 64'h0020000000000000;
      7'd61: l2_ecc64_flip = 64'h0040000000000000;
      7'd62: l2_ecc64_flip = 64'h0080000000000000;
      7'd63: l2_ecc64_flip = 64'h0100000000000000;
      7'd65: l2_ecc64_flip = 64'h0200000000000000;
      7'd66: l2_ecc64_flip = 64'h0400000000000000;
      7'd67: l2_ecc64_flip = 64'h0800000000000000;
      7'd68: l2_ecc64_flip = 64'h1000000000000000;
      7'd69: l2_ecc64_flip = 64'h2000000000000000;
      7'd70: l2_ecc64_flip = 64'h4000000000000000;
      7'd71: l2_ecc64_flip = 64'h8000000000000000;
      default: l2_ecc64_flip = '0;
    endcase
  endfunction

  // ---- 编解码（24/7、8/5、64/8；返回 {overall_parity, chk[C-2:0]}）-------
  function automatic logic [6:0] l2_ecc24_enc(input logic [23:0] d);
`ifdef QY_ECC_BYPASS
    return 7'({7{^{d} & 1'b0}});  // SIM-only bypass
`else
    logic [5:0] c;
    c[0] = ^(d & E24_M0);
    c[1] = ^(d & E24_M1);
    c[2] = ^(d & E24_M2);
    c[3] = ^(d & E24_M3);
    c[4] = ^(d & E24_M4);
    c[5] = 1'b0;  // 位置 32 及以上的校验位没有数据覆盖
    return {(^d) ^ (^c), c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction

  // 解码：syndrome → 单 bit 纠正 / 双 bit 检出（e1 = 单 bit，已纠正；e2 = 双 bit）。
  function automatic logic [23:0] l2_ecc24_dec(input logic [23:0] d,
                                               input logic [6:0]  c,
                                               output logic       e1,
                                               output logic       e2);
`ifdef QY_ECC_BYPASS
    e1 = 1'b0; e2 = 1'b0; return d ^ {24{^{d, c} & 1'b0}};
`else
    logic [5:0]  s;
    logic        par;
    logic [23:0] dout;
    dout = d;
    s[0] = (^(d & E24_M0)) ^ c[0];
    s[1] = (^(d & E24_M1)) ^ c[1];
    s[2] = (^(d & E24_M2)) ^ c[2];
    s[3] = (^(d & E24_M3)) ^ c[3];
    s[4] = (^(d & E24_M4)) ^ c[4];
    s[5] = c[5];
    par  = (^d) ^ (^c);
    e1   = 1'b0;
    e2   = 1'b0;
    if ((s != 6'd0) || par) begin
      if ((s != 6'd0) && par) begin
        e1   = 1'b1;  // 单 bit：按 syndrome 查表纠正
        dout = d ^ l2_ecc24_flip(s);
      end else if (par) begin
        e1 = 1'b1;  // 仅整体校验位自身翻转：数据不变
      end else begin
        e2 = 1'b1;  // syndrome 非 0 而整体校验对：双 bit
      end
    end
    return dout;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction

  function automatic logic [4:0] l2_ecc8_enc(input logic [7:0] d);
`ifdef QY_ECC_BYPASS
    return 5'({5{^{d} & 1'b0}});  // SIM-only bypass
`else
    logic [3:0] c;
    c[0] = ^(d & E8_M0);
    c[1] = ^(d & E8_M1);
    c[2] = ^(d & E8_M2);
    c[3] = ^(d & E8_M3);
    return {(^d) ^ (^c), c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction

  function automatic logic [7:0] l2_ecc8_dec(input logic [7:0] d,
                                             input logic [4:0] c,
                                             output logic      e1,
                                             output logic      e2);
`ifdef QY_ECC_BYPASS
    e1 = 1'b0; e2 = 1'b0; return d ^ {8{^{d, c} & 1'b0}};
`else
    logic [3:0] s;
    logic       par;
    logic [7:0] dout;
    dout = d;
    s[0] = (^(d & E8_M0)) ^ c[0];
    s[1] = (^(d & E8_M1)) ^ c[1];
    s[2] = (^(d & E8_M2)) ^ c[2];
    s[3] = (^(d & E8_M3)) ^ c[3];
    par  = (^d) ^ (^c);
    e1   = 1'b0;
    e2   = 1'b0;
    if ((s != 4'd0) || par) begin
      if ((s != 4'd0) && par) begin
        e1   = 1'b1;
        dout = d ^ l2_ecc8_flip(s);
      end else if (par) begin
        e1 = 1'b1;
      end else begin
        e2 = 1'b1;
      end
    end
    return dout;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction

  function automatic logic [7:0] l2_ecc64_enc(input logic [63:0] d);
`ifdef QY_ECC_BYPASS
    return 8'({8{^{d} & 1'b0}});  // SIM-only bypass
`else
    logic [6:0] c;
    c[0] = ^(d & E64_M0);
    c[1] = ^(d & E64_M1);
    c[2] = ^(d & E64_M2);
    c[3] = ^(d & E64_M3);
    c[4] = ^(d & E64_M4);
    c[5] = ^(d & E64_M5);
    c[6] = ^(d & E64_M6);
    return {(^d) ^ (^c), c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction

  function automatic logic [63:0] l2_ecc64_dec(input logic [63:0] d,
                                               input logic [7:0]  c,
                                               output logic       e1,
                                               output logic       e2);
`ifdef QY_ECC_BYPASS
    e1 = 1'b0; e2 = 1'b0; return d ^ {64{^{d, c} & 1'b0}};
`else
    logic [6:0]  s;
    logic        par;
    logic [63:0] dout;
    dout = d;
    s[0] = (^(d & E64_M0)) ^ c[0];
    s[1] = (^(d & E64_M1)) ^ c[1];
    s[2] = (^(d & E64_M2)) ^ c[2];
    s[3] = (^(d & E64_M3)) ^ c[3];
    s[4] = (^(d & E64_M4)) ^ c[4];
    s[5] = (^(d & E64_M5)) ^ c[5];
    s[6] = (^(d & E64_M6)) ^ c[6];
    par  = (^d) ^ (^c);
    e1   = 1'b0;
    e2   = 1'b0;
    if ((s != 7'd0) || par) begin
      if ((s != 7'd0) && par) begin
        e1   = 1'b1;
        dout = d ^ l2_ecc64_flip(s);
      end else if (par) begin
        e1 = 1'b1;
      end else begin
        e2 = 1'b1;
      end
    end
    return dout;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  endfunction



endpackage
