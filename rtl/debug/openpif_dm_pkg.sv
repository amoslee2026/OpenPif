// openpif_dm_pkg.sv — RISC-V External Debug 0.13.2（R1S4/UM r3s1 §13）常量与纯函数
//
// 唯一出处：DMI 地址、IR 编码、DTMCS 位域、DMI op、abstractcs.cmderr、regno 分区、
// propbufsize/datacount 等，全部集中在本包；模块里禁止散落魔法数。
//
// @spec-ref spec/design/mas_debug.md §2/§3（本文与手册的映射见该文件 §1）
// @spec-ref inputs_docs/user_manual_r3s1 §13（p148-152）、§19.1.8/19.1.9（p378-383）
package openpif_dm_pkg;

  // =========================================================================
  // DMI 地址（10 bit；低 7 bit 解码，见 mas_debug.md §2）
  // =========================================================================
  localparam logic [6:0] DM_DATA0       = 7'h04;
  localparam logic [6:0] DM_DATA1       = 7'h05;
  localparam logic [6:0] DM_DATA_LAST   = 7'h0f;   // data0..data11
  localparam logic [6:0] DM_DMCONTROL   = 7'h10;
  localparam logic [6:0] DM_DMSTATUS    = 7'h11;
  localparam logic [6:0] DM_HARTINFO    = 7'h12;
  localparam logic [6:0] DM_HAWINDOWSEL = 7'h14;
  localparam logic [6:0] DM_HAWINDOW    = 7'h15;
  localparam logic [6:0] DM_ABSTRACTCS  = 7'h16;
  localparam logic [6:0] DM_COMMAND     = 7'h17;
  localparam logic [6:0] DM_ABSTRACTAUTO= 7'h18;
  localparam logic [6:0] DM_NEXTDM      = 7'h1d;
  localparam logic [6:0] DM_ITR         = 7'h1f;   // 厂商 A 私有：写即执行一条指令
  localparam logic [6:0] DM_PROGBUF0    = 7'h20;
  localparam logic [6:0] DM_PROGBUF1    = 7'h21;
  localparam logic [6:0] DM_PROGBUF_LAST= 7'h2f;   // progbuf0..15
  localparam logic [6:0] DM_SBCS        = 7'h38;
  localparam logic [6:0] DM_SBADDR0     = 7'h39;
  localparam logic [6:0] DM_SBDATA0     = 7'h3c;
  localparam logic [6:0] DM_HALTSUM0    = 7'h40;
  localparam logic [6:0] DM_CUSTOMCS    = 7'h70;   // 厂商 A 私有（只读）
  localparam logic [6:0] DM_CUSTOMCMD   = 7'h71;   // 厂商 A 私有（写触发）
  localparam logic [6:0] DM_COMPID      = 7'h7f;   // 厂商 A 私有

  // =========================================================================
  // JTAG IR 编码（5 bit，见 UM §13.1「5 线 JTAG」与厂商 BFM JTAG_DRV.vh:454-459）
  // =========================================================================
  localparam logic [4:0] IR_BYPASS = 5'h00;
  localparam logic [4:0] IR_IDCODE = 5'h01;
  localparam logic [4:0] IR_DMIACC = 5'h02;   // 厂商预留：本实现按 BYPASS 处理
  localparam logic [4:0] IR_DTMCS  = 5'h10;
  localparam logic [4:0] IR_DMI    = 5'h11;
  localparam logic [4:0] IR_BYPASS1= 5'h1f;

  // DTMCS 位域（0.13.2 §6.1；UM 未单列，BFM 只校验 version/abits）
  localparam logic [3:0] DTMCS_VERSION = 4'd1;
  localparam logic [5:0] DTMCS_ABITS   = 6'd10;   // DMI 地址 10 bit ⇒ DMI 帧 44 bit
  localparam logic [2:0] DTMCS_IDLE    = 3'd0;    // BFM 把它当额外空闲拍数

  // DMI 帧（44 bit = op[1:0] + data[31:0] + addr[9:0]，LSB 先出）
  localparam int DMI_FRAME_W = 44;
  localparam logic [1:0] DMI_OP_NOP   = 2'b00;
  localparam logic [1:0] DMI_OP_READ  = 2'b01;
  localparam logic [1:0] DMI_OP_WRITE = 2'b10;
  localparam logic [1:0] DMI_OP_BUSY  = 2'b11;   // 上一条未完成（"进行中"）

  // =========================================================================
  // DM 常量
  // =========================================================================
  localparam logic [3:0] DMSTATUS_VERSION = 4'd2;      // 0.13.2
  localparam int DATA_COUNT     = 12;                  // data0..data11
  localparam int PROGBUF_TOTAL  = 16;                  // 存储 16 条，可执行窗口见参数
  localparam logic [3:0] DATACOUNT_FIELD = 4'd2;       // RV64：只用 data0/1
  localparam logic [4:0] PROGBUFSIZE_FIELD = 5'd2;     // 与厂商 TDT_DM_PB_SIZE=2 一致
  localparam logic [3:0] HARTINFO_NSCRATCH = 4'd2;

  // abstractcs.cmderr
  localparam logic [2:0] CMDERR_NONE     = 3'd0;
  localparam logic [2:0] CMDERR_BUSY     = 3'd1;   // busy 期间写 command
  localparam logic [2:0] CMDERR_NOTSUP   = 3'd2;   // 不支持的 cmdtype/regno/宽度
  localparam logic [2:0] CMDERR_EXC      = 3'd3;   // hart 侧访问异常
  localparam logic [2:0] CMDERR_HALTED   = 3'd4;   // 选中 hart 不可用（hasel/不存在）
  localparam logic [2:0] CMDERR_TIMEOUT  = 3'd7;   // 其它（本实现=超时）

  // regno 分区（0.13.2 §3.5）
  localparam logic [15:0] REGNO_CSR_LO = 16'h0000;
  localparam logic [15:0] REGNO_CSR_HI = 16'h0fff;
  localparam logic [15:0] REGNO_GPR_LO = 16'h1000;
  localparam logic [15:0] REGNO_GPR_HI = 16'h101f;

  // 厂商 A CUSTOMCMD type（UM 表 13.4）
  localparam logic [7:0] CUSCMD_ASYNC_HALT = 8'd0;
  localparam logic [7:0] CUSCMD_PC_SAMPLE  = 8'd2;
  localparam logic [7:0] CUSCMD_CTX_SAMPLE = 8'd3;

  // MHALTCAUSE / dcsr.cause 编码（UM §19.4.5.1、图 19.16）
  localparam logic [3:0] HALT_CAUSE_EBREAK  = 4'd1;
  localparam logic [3:0] HALT_CAUSE_TRIGGER = 4'd2;
  localparam logic [3:0] HALT_CAUSE_SYNC    = 4'd3;
  localparam logic [3:0] HALT_CAUSE_STEP    = 4'd4;
  localparam logic [3:0] HALT_CAUSE_RESET   = 4'd5;
  localparam logic [3:0] HALT_CAUSE_ASYNC   = 4'd8;

  localparam logic [15:0] GPR_BASE = 16'h1000;   // regno → GPR 号要减掉的基址

  // =========================================================================
  // 纯函数
  // =========================================================================

  // 按 abstractcs.aarsize 掩码写数据（8/16/32/64 bit）
  function automatic logic [63:0] aarsize_mask(input logic [1:0] size,
                                              input logic [63:0] data);
    case (size)
      2'd0:    aarsize_mask = {56'd0, data[7:0]};
      2'd1:    aarsize_mask = {48'd0, data[15:0]};
      2'd2:    aarsize_mask = {32'd0, data[31:0]};
      default: aarsize_mask = data;
    endcase
  endfunction

  // 64 bit 数据的字节掩码：aarsize 决定写多少字节（core 侧用）
  function automatic logic [7:0] aarsize_byteen(input logic [1:0] size,
                                                input logic [2:0] addr_lsb);
    logic [7:0] all;
    case (size)
      2'd0:    all = 8'h01;
      2'd1:    all = 8'h03;
      2'd2:    all = 8'h0f;
      default: all = 8'hff;
    endcase
    aarsize_byteen = all << addr_lsb;
  endfunction

endpackage
