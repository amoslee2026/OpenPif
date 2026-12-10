// openpif_bus_pkg.sv — 总线响应/属性/ACE 编码（`l2_bus.md` §9 §10）
//
// 职责
//   集中定义 ACE-lite/AXI 主口的响应码、AxCACHE/AxPROT 复位值、ACE snoop 编码与
//   R/B 响应到内部错误码的映射，避免各 bus 子模块重复魔法数。
//
// @spec-ref spec/design/microarch/l2_bus.md §9.1（ACE 选型）、§9.2（DCP 准入）、§10（错误）
// @agent-caution ACE snoop 编码取 ARM ACE 通用值；OpenPif 手册表 11.6 的具体选型需在
//   集成评审时逐项核对（已在任务报告里列为待确认项）。
package openpif_bus_pkg;

  import openpif_params_pkg::*;

  // ---- 响应码 ------------------------------------------------------------
  typedef enum logic [1:0] {
    BUS_OKAY   = 2'b00,
    BUS_EXOKAY = 2'b01,
    BUS_SLVERR = 2'b10,
    BUS_DECERR = 2'b11
  } bus_resp_e;

  // ---- 主口类型 ----------------------------------------------------------
  typedef enum int {
    BUS_BUSTYPE_AXI4     = 0,   // 纯 AXI4：不驱动 domain/snoop（恒 0）
    BUS_BUSTYPE_ACE_LITE = 1    // ACE-lite：驱动 ARSNOOP/AWDOMAIN/AWSNOOP
  } bus_bustype_e;

  // ---- ARSNOOP（读）-----------------------------------------------------
  localparam logic [3:0] ACE_AR_READ_ONCE         = 4'b0000;
  localparam logic [3:0] ACE_AR_READ_SHARED       = 4'b0001;
  localparam logic [3:0] ACE_AR_READ_CLEAN        = 4'b0010;
  localparam logic [3:0] ACE_AR_READ_NOT_SHDIRTY  = 4'b0011;
  localparam logic [3:0] ACE_AR_READ_UNIQUE       = 4'b0111;
  localparam logic [3:0] ACE_AR_CLEAN_SHARED      = 4'b1000;
  localparam logic [3:0] ACE_AR_CLEAN_INVALID     = 4'b1001;
  localparam logic [3:0] ACE_AR_MAKE_INVALID      = 4'b1010;

  // ---- AWSNOOP（写）-----------------------------------------------------
  localparam logic [3:0] ACE_AW_WRITE_UNIQUE      = 4'b0000;
  localparam logic [3:0] ACE_AW_WRITE_LINE_UNIQUE = 4'b0001;
  localparam logic [3:0] ACE_AW_WRITE_CLEAN       = 4'b0010;
  localparam logic [3:0] ACE_AW_WRITE_BACK        = 4'b0011;
  localparam logic [3:0] ACE_AW_EVICT             = 4'b0100;
  localparam logic [3:0] ACE_AW_MAKE_UNIQUE       = 4'b1100;
  localparam logic [3:0] ACE_AW_CLEAN_SHARED      = 4'b1001;
  localparam logic [3:0] ACE_AW_CLEAN_INVALID     = 4'b1010;
  localparam logic [3:0] ACE_AW_MAKE_INVALID      = 4'b1011;

  // ---- AxDOMAIN ----------------------------------------------------------
  localparam logic [1:0] ACE_DOMAIN_INNER_SHAREABLE = 2'b01;
  localparam logic [1:0] ACE_DOMAIN_SYSTEM          = 2'b11;

  // ---- AxPROT（复位默认：data / privileged / non-secure）----------------
  localparam logic [2:0] BUS_PROT_DEFAULT = 3'b010;

  // ---- AxCACHE：cacheable allocate / bufferable --------------------------
  localparam logic [3:0] BUS_CACHE_ALLOC = 4'b1111;
  localparam logic [3:0] BUS_CACHE_DEV   = 4'b0000;

  // ---- 响应映射 ----------------------------------------------------------
  // RRESP 4 bit（AXI5/ACE）；低 2 bit 与 AXI4 编码一致。
  function automatic bus_resp_e bus_decode_rresp(input logic [3:0] resp);
    unique case (resp[1:0])
      2'b00:   return (resp[3:2] == 2'b01) ? BUS_EXOKAY : BUS_OKAY;
      2'b01:   return BUS_EXOKAY;
      2'b10:   return BUS_SLVERR;
      default: return BUS_DECERR;
    endcase
  endfunction

  function automatic bus_resp_e bus_decode_bresp(input logic [1:0] resp);
    unique case (resp)
      2'b00:   return BUS_OKAY;
      2'b01:   return BUS_EXOKAY;
      2'b10:   return BUS_SLVERR;
      default: return BUS_DECERR;
    endcase
  endfunction

  // 内部错误码：写回/CMO 错误只上报中断（`l2_bus.md` §10）
  function automatic logic [1:0] bus_err_code(input bus_resp_e r);
    unique case (r)
      BUS_OKAY:   return 2'd0;
      BUS_EXOKAY: return 2'd0;
      BUS_SLVERR: return 2'd1;
      default:    return 2'd2;
    endcase
  endfunction

  // =========================================================================
  // Phase-1 ACE 一致性骨架（`spec/ip/ace.md`；`COH_EN=0` 时全树行为不变）
  //
  // 本节只定义 **类型与通道形状**：AC / CR / CD 三条 snoop 通道、内部 MSI 消息集、
  // ACE 行状态与 snoop-filter 记录。没有任何协议行为——AC 不被接受、CR/CD 不产生，
  // 具体状态机属 Phase-2（见 `spec/ip/ace.md` 的 WBS）。
  //
  // 线编码来源：ACSNOOP / CRRESP 取 ACE5 通用值；位定义与手册表 11.6 的选型需在
  // Phase-2 集成评审逐项核对（与本文件上方 AxSNOOP 常量的告警同源）。
  // =========================================================================

  // `COH_EN` 的全局默认值：所有可配模块的缺省参数都取它，保证"不写参数 = 关闭"。
  localparam bit BUS_COH_EN_DEFAULT = 1'b0;

  localparam int BUS_ACE_DATA_W    = 128;  // CD 数据宽度（与主口 R/W 同宽）
  localparam int BUS_ACE_ID_W      = 8;    // AC 事务 ID（fabric 回填用）
  localparam int BUS_ACE_RESP_W    = 5;    // CRRESP
  localparam int BUS_COH_MAX_HARTS = 4;    // 目录共享者位图宽度（1–4 hart）

  // ---- AC 通道：snoop 请求（interconnect → L2/RN-F）----------------------
  // ACE5 AC 通道编码（0b0100/0b1000/0b1001/0b1010 为 AC 相对 ARSNOOP 新增的
  // ReadUnique / MakeUnique / CleanUnique / Evict；0b1111 为 DVM）。
  typedef enum logic [3:0] {
    ACE_SNOOP_READ_ONCE        = 4'b0000,
    ACE_SNOOP_READ_SHARED      = 4'b0001,
    ACE_SNOOP_READ_CLEAN       = 4'b0010,
    ACE_SNOOP_READ_NOT_SHDIRTY = 4'b0011,
    ACE_SNOOP_READ_UNIQUE      = 4'b0100,
    ACE_SNOOP_CLEAN_SHARED     = 4'b0101,
    ACE_SNOOP_CLEAN_INVALID    = 4'b0110,
    ACE_SNOOP_MAKE_INVALID     = 4'b0111,
    ACE_SNOOP_MAKE_UNIQUE      = 4'b1000,
    ACE_SNOOP_CLEAN_UNIQUE     = 4'b1001,
    ACE_SNOOP_EVICT            = 4'b1010,
    ACE_SNOOP_DVM              = 4'b1111
  } ace_snoop_e;

  // ---- CR 通道：snoop 响应（L2/RN-F → interconnect）----------------------
  // 低 3 bit 语义明确；bit3/bit4 待 Phase-2 按 ACE5 CRRESP 定义补齐。
  typedef struct packed {
    logic       rsvd4;       // CRRESP[4]（保留，Phase-2 核对）
    logic       data;        // CRRESP[3]：本次 snoop 需要 CD 数据回传
    logic       error;       // CRRESP[2]：snoop 失败（映射 SLVERR/DECERR）
    logic       pass_dirty;  // CRRESP[1]：脏数据随 CD 传出（责任转移）
    logic       shared;      // CRRESP[0]：snoop 后该行仍为共享
  } ace_cr_resp_t;

  // ---- CD 通道：snoop 数据（L2/RN-F → interconnect）----------------------
  typedef struct packed {
    logic [BUS_ACE_DATA_W-1:0] data;
    logic                      last;
  } ace_cd_beat_t;

  // ---- AC 请求载荷（不含 valid/ready，握手在端口上）----------------------
  typedef struct packed {
    logic [PA_W-1:0]         addr;
    ace_snoop_e              snoop;
    logic [2:0]              prot;   // AxPROT 同编码
    logic [BUS_ACE_ID_W-1:0] id;
  } ace_ac_req_t;

  // ---- 内部 MSI 消息集（本仓私有编码，不是 ACE 线编码）------------------
  // Phase-2 的目录/snoop 引擎用它表达"谁向谁要什么"，与 AC/CR/CD 线编码解耦，
  // 便于仿真注入与断言；映射表见 `spec/ip/ace.md` §4。
  typedef enum logic [3:0] {
    COH_MSG_REQ_SHARED    = 4'd0,   // 请求共享副本（ReadShared）
    COH_MSG_REQ_UNIQUE    = 4'd1,   // 请求独占副本（ReadUnique）
    COH_MSG_MAKE_UNIQUE   = 4'd2,   // 升级已有副本为 Unique
    COH_MSG_CLEAN_UNIQUE  = 4'd3,   // 取走独占权并让出者变 I
    COH_MSG_CLEAN_SHARED  = 4'd4,   // 脏数据写回但保留共享
    COH_MSG_MAKE_INVALID  = 4'd5,   // 无数据失效
    COH_MSG_CLEAN_INVALID = 4'd6,   // 脏数据写回后失效
    COH_MSG_EVICT         = 4'd7,   // 主动让出（含 silent evict）
    COH_MSG_WRITEBACK     = 4'd8,   // 脏行写回
    COH_MSG_SNOOP_ACK     = 4'd9,   // snoop 响应
    COH_MSG_SNOOP_DATA    = 4'd10,  // snoop 数据
    COH_MSG_PROBE         = 4'd11,  // 目录 → L1D 探针
    COH_MSG_PROBE_ACK     = 4'd12,  // L1D → 目录探针响应
    COH_MSG_DVM           = 4'd13   // DVM 广播（sfence.vma；不经目录/不访问 L2）
  } coh_msg_e;

  typedef enum logic [1:0] {
    COH_RSP_OK    = 2'd0,
    COH_RSP_RETRY = 2'd1,   // 目录/队列忙（Phase-2 重试，不丢事务）
    COH_RSP_DERR  = 2'd2    // 数据错误（转发 SLVERR）
  } coh_msg_rsp_e;

  // ---- 行状态：ACE 5 态 ↔ 目录 3 态（E/S/M）-----------------------------
  // 目录只存 3 态；SD（共享且脏）在 E/S/M 口径下记 M，并用 PassDirty 责任位区分
  // "谁持有脏数据"，见 `spec/ip/ace.md` §3。
  typedef enum logic [2:0] {
    COH_ST_I  = 3'd0,   // Invalid
    COH_ST_SC = 3'd1,   // Shared Clean
    COH_ST_SD = 3'd2,   // Shared Dirty
    COH_ST_UC = 3'd3,   // Unique Clean  → E
    COH_ST_UD = 3'd4    // Unique Dirty  → M
  } coh_line_state_e;

  function automatic logic [1:0] coh_state_to_esm(input coh_line_state_e s);
    unique case (s)
      COH_ST_SC:            return 2'd1;  // S
      COH_ST_UC:            return 2'd2;  // E
      COH_ST_SD, COH_ST_UD: return 2'd3;  // M
      default:              return 2'd0;  // I
    endcase
  endfunction

  // ---- snoop filter 记录（每行一条；Phase-2 与 tag 阵列同址索引）--------
  typedef struct packed {
    logic                         valid;
    coh_line_state_e              state;
    logic [BUS_COH_MAX_HARTS-1:0] sharers;  // bit i = hart i 可能持有副本
  } coh_sf_entry_t;

endpackage
