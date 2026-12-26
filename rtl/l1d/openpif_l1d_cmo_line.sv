// openpif_l1d_cmo_line.sv — I-595：CustCmo 按行维护的 L1D 单行引擎
//
// 从 openpif_l1d.sv 拆出（DECLFILENAME：模块名须与文件名一致；整表序列器
// `rtl/l1d/openpif_l1d_inval_all.sv` 同例）。语义与接口见下方模块头注释。
//
// openpif_l1d_cmo_line — I-595：CustCmo 按行维护的 L1D 单行引擎
//
// 职责
//   把按行 dcache CMO（cpa/cva/cipa/civa/ipa/iva/cpal1/cval1 的 L1D 相位）拆成
//   L1D 阵列原语，与整表序列器（openpif_l1d_inval_all）同风格：
//     op=00 clean        ：脏行经 CLN 引擎单行写回 L2（行保留、清脏）
//     op=01 invalidate   ：命中 way 直接写 INVALID（不写回，脏数据丢弃）
//     op=10 clean+inval  ：先 clean（如脏）再写 INVALID，严格串行
//   行缺失（tag 不命中）⇒ 无 L1D 相位，立即 done。
//
// 握手（电平，与整表序列器同口径）
//   * `req_i` 保持到 `done_o`；`done_o` 仅在 req 期间为 1。
//   * `op_i/pa_i` 只在受理拍采样。期间调用方（l1d 的 cmo_blk）保证阵列静止。
//
// FSM
//   IDLE →（array_quiet）→ TAG（借 tag 读口）→ CMP（8 way 比较）
//     →〔inval〕INV（单拍写）→ DONE
//     →〔clean/cipa·脏〕CLN（CLN 引擎单行写回）→〔cipa〕INV → DONE
//     →〔clean·净 / miss〕DONE
//   DONE：done 电平保持到 req 撤销。
//   sw_i=1（dcache.csw/cisw/isw，按 set/way）：跳过 PA tag 比较，直接按
//   pa_i[SET_W+5:6]=set、pa_i[31]=way 选中行；有效/脏判据仍读该 set 的 tag 字，
//   之后与按行同一条 clean/invalidate 路径（含 cipa 的「先写回后失效」顺序）。
//   行本身就是 INVALID 时视为 miss（无 L1D 相位，立即 done）。
//
// 不变量
//   I-1 clean/cipa 的写回先于 invalidate（CLN 完成后才发 INV 脉冲）。
//   I-2 引擎只在 `array_quiet_i` 时离开 IDLE；在飞期间调用方保证阵列静止。
//   I-3 同一拍至多一个 tag 写来源（line_inval 与整表 inval/fit/store 互斥，
//       由调用方序列化保证；l1d 写口仲裁里 line 优先于 fill/store）。
//
// @spec-ref spec/ip/isa.md §2.10（按行 dcache CMO：作用域含 L2CACHE 的 6 条 +
//   cpal1/cval1 仅 L1D）、spec/ip/cmo.md §1.1（L1D 单行 op 语义）
module openpif_l1d_cmo_line
  import openpif_params_pkg::*;
  import openpif_lsu_pkg::*;
#(
    parameter int SET_W   = L1D_IDX_W,
    parameter int WAY_W   = $clog2(L1D_WAYS_L),
    parameter int WAYS_L  = L1D_WAYS_L
) (
    input  logic              clk_i,
    input  logic              rst_n_i,
    // 请求（电平，保持到 done）
    input  logic              req_i,
    input  logic [1:0]        op_i,        // 00=clean 01=inval 10=clean+inval
    input  logic              sw_i,        // 1 = pa_i 是 set/way 编码（csw/cisw/isw）
    input  logic [PA_W-1:0]   pa_i,        // PA（sw=0）或 {way=pa_i[31], set=pa_i[13:6]}
    // 环境
    input  logic              array_quiet_i,
    input  logic [WAYS_L*32-1:0] tag_data_i, // 各 way 的纠正后 tag 字（{tag,state,valid}）
    input  logic              tag_rd_gnt_i,  // 本拍 tag 读口授予（arb grant_line）
    // 动作
    output logic              tag_rd_req_o,   // tag 读口申请（mux 末位）
    output logic [SET_W-1:0]  set_o,          // 申请拍的 set
    output logic              inval_en_o,     // 单拍：命中 way 写 INVALID
    output logic [WAY_W-1:0]  inval_way_o,
    output logic [SET_W-1:0]  inval_set_o,
    // CLN 引擎单行写回接口（l1d 内部 line 模式）
    output logic              cln_req_o,      // 电平：该行需要写回
    output logic [SET_W-1:0]  cln_set_o,
    output logic [WAY_W-1:0]  cln_way_o,
    input  logic              cln_done_i,     // 写回完成（组合电平，req 期间）
    output logic              done_o,
    output logic              hit_o           // 本次探针命中原行（done 拍有效）
);

  typedef enum logic [2:0] {
    LN_IDLE = 3'd0,
    LN_TAG  = 3'd1,   // tag 读口授予拍（数据下一拍有效）
    LN_CMP  = 3'd2,   // 8 way 比较 + 分派
    LN_CLN  = 3'd3,   // 等 CLN 写回完成
    LN_INV  = 3'd4,   // 单拍写 INVALID
    LN_DONE = 3'd5    // done 电平，等 req 撤销
  } ln_state_e;

  ln_state_e         st_q;
  logic [1:0]        op_q;
  logic              sw_q;
  logic [PA_W-1:0]   pa_q;
  logic [SET_W-1:0]  set_q;
  logic [WAY_W-1:0]  way_q;
  logic              dirty_q;
  logic              hit_q;

  logic [27:0]       pa_tag;
  logic [WAYS_L-1:0] hit_vec;
  logic              hit_any;
  logic [WAY_W-1:0]  way_sel_c;    // CMP 拍的组合命中 way（LN_CMP 锁入 way_q）
  logic              line_dirty_c;

  assign pa_tag = 28'(pa_q >> 12);   // 与 l1d 各命中比较同口径（PA[39:12]）

  // 逐 way 的 tag 字（VCS 不接受 `+:` 选出后再 `[3:2]` 的链式位选 —— Error-SE）
  logic [31:0]       tag_word_c [WAYS_L];
  always_comb begin
    for (int w = 0; w < WAYS_L; w++)
      tag_word_c[w] = tag_data_i[w*32 +: 32];
  end

  always_comb begin
    hit_vec = '0;
    for (int w = 0; w < WAYS_L; w++) begin
      hit_vec[w] = (tag_word_c[w][3:2] != L1D_ST_INVALID) &&   // 非 INVALID
                   (tag_word_c[w][31:4] == pa_tag);
    end
  end
  always_comb begin
    hit_any      = 1'b0;
    line_dirty_c = 1'b0;
    way_sel_c    = '0;
    set_o        = set_q;                // TAG 拍 mux 用（line_tag_req 期间）
    if (sw_q) begin
      // set/way：way_q 在 IDLE 拍由 pa_i[31] 锁存，set_q 由 pa_i[13:6] 锁存；
      // 有效位/脏位仍取该 set 里被选中 way 的 tag 字（不需要 tag 比较）。
      way_sel_c = way_q;
      if (tag_word_c[way_q][3:2] != L1D_ST_INVALID) begin
        hit_any      = 1'b1;
        line_dirty_c = (tag_word_c[way_q][3:2] == L1D_ST_DIRTY);
      end
    end else begin
      for (int w = WAYS_L - 1; w >= 0; w--) begin
        if (hit_vec[w]) begin
          way_sel_c    = WAY_W'(w);    // 最高位命中胜出（与 l1d 扫描方向一致）
          hit_any      = 1'b1;
          line_dirty_c = (tag_word_c[w][3:2] == L1D_ST_DIRTY);
        end
      end
    end
  end

  assign tag_rd_req_o = (st_q == LN_TAG);
  assign inval_en_o   = (st_q == LN_INV);
  assign inval_way_o  = way_q;
  assign inval_set_o  = set_q;
  assign cln_req_o    = (st_q == LN_CLN);
  assign cln_set_o    = set_q;
  assign cln_way_o    = way_q;
  assign done_o       = req_i && (st_q == LN_DONE);
  assign hit_o        = (st_q == LN_DONE) && hit_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      st_q    <= LN_IDLE;
      op_q    <= 2'b00;
      sw_q    <= 1'b0;
      pa_q    <= '0;
      set_q   <= '0;
      way_q   <= '0;
      dirty_q <= 1'b0;
      hit_q   <= 1'b0;
    end else begin
      case (st_q)
        LN_IDLE: begin
          if (req_i && array_quiet_i) begin
            op_q  <= op_i;
            sw_q  <= sw_i;
            pa_q  <= pa_i;
            set_q <= pa_i[SET_W+5:6];
            way_q <= sw_i ? WAY_W'(pa_i[31]) : '0;   // set/way 的 way 提前锁存
            hit_q <= 1'b0;
            st_q  <= LN_TAG;
          end
        end
        LN_TAG: begin
          // tag 阵列 RDLAT=1：本拍受理读口，下一拍 tag_data_i 有效。
          // 读口在飞期间 wb/fill 都已静止（cmo_blk 互锁锥 + array_quiet 才离
          // IDLE），grant 唯一的让位对象是更高优先的核心访问 —— 它们已被挡住，
          // 等待只是防御（与 CLN 引擎的 `if (cln_tag_gnt)` 同口径）。
          if (tag_rd_gnt_i) st_q <= LN_CMP;
        end
        LN_CMP: begin
          dirty_q <= line_dirty_c;
          hit_q   <= hit_any;
          way_q   <= way_sel_c;          // 锁存命中 way（之后 tag 读口让出）
          if (!hit_any) begin
            st_q <= LN_DONE;             // 行缺失：无 L1D 相位
          end else if (op_q == 2'b01) begin
            st_q <= LN_INV;              // invalidate：直接写
          end else if (line_dirty_c) begin
            st_q <= LN_CLN;              // 先写回（clean / cipa）
          end else begin
            st_q <= LN_DONE;             // clean 且行不脏：无事可做
          end
        end
        LN_CLN: begin
          if (cln_done_i) begin
            dirty_q <= 1'b0;               // 写回完成 ⇒ 不再脏（I-1 断言以它为准）
            st_q    <= (op_q == 2'b10) ? LN_INV : LN_DONE;
          end
        end
        LN_INV: begin
          st_q <= LN_DONE;               // 单拍写完成
        end
        LN_DONE: begin
          if (!req_i) st_q <= LN_IDLE;   // req 撤销回 IDLE
        end
        default: st_q <= LN_IDLE;
      endcase
    end
  end

`ifndef SYNTHESIS
  // I-1：cipa 的写回（CLN）必须先于失效写——INV 只能来自 CMP 直达或 CLN 完成
  always_ff @(posedge clk_i) begin
    if (rst_n_i && (st_q == LN_INV) && (op_q == 2'b10) && dirty_q)
      $error("l1d_cmo_line: cipa invalidated before writeback completed");
  end
`endif

endmodule
