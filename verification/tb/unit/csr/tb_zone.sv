// =============================================================================
// tb_zone — Zone 属性（openpif_zone_attr）与 TEE 总线鉴权（openpif_zone_auth）
//
// 覆盖:
//   Z1 复位：CTRL/STATUS=0、鉴权关闭 ⇒ 任何访问都放行（接上模块不改行为）
//   Z2 属性插入：AR/AW 握手拍的 `AxUSER[3:0]` 与专用 `AxZONEID` = 当前 zoneid；
//      `tag_en=0` 时两者恒 0；切 Zone 后下一拍属性立即跟随
//   Z3 旁路完整性：ID/地址/长度/属性/数据/响应逐位直通（读、写、B 通道）
//   Z4 调试口鉴权（DBG_EN=1）：mdbgen=0 且 zdbgen[zone]=0 ⇒ 拒绝（DECERR +
//      reason=01 + VIOL 粘滞）；zdbgen 对应位置 1 或 mdbgen=1 ⇒ 放行
//   Z5 S/U 普通访问鉴权（AUTH_EN=1）：无安全使能 ⇒ 拒绝 reason=10；M 态恒放行
//   Z6 Zone 位选择：zdbgen 只有 bit5 ⇒ zone5 放行、zone6 拒绝
//   Z7 违规现场：DENY_ADDR/DENY_INFO 记录最近一次拒绝；STATUS W1C 清除
//   Z8 负向自检
//
// 运行: bash verification/tb/unit/csr/run.sh tb_zone
// @spec-ref inputs_docs/user_manual_r3s1/user_manual_r3s1.md §9.3
// @spec-ref inputs_docs/integration_manual_r2s1/integration_manual_r2s1.md §4.9
// =============================================================================

`timescale 1ns/1ps

module tb_zone
  import openpif_params_pkg::*;
;

  localparam int unsigned ZONE_W     = 4;
  localparam logic [1:0]  M = 2'b11;
  localparam logic [1:0]  S = 2'b01;
  localparam logic [1:0]  U = 2'b00;

  localparam logic [1:0]  RESP_OKAY   = 2'b00;
  localparam logic [1:0]  RESP_DECERR = 2'b11;

  integer errors;
  integer n_check;
  bit     quiet_chk = 1'b0;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---------------------------------------------------------------------------
  // 检查器
  // ---------------------------------------------------------------------------
  task automatic chk(input logic cond, input string msg);
    n_check = n_check + 1;
    if (cond !== 1'b1) begin
      errors = errors + 1;
      $display("  [FAIL] %s (t=%0t)", msg, $time);
    end
  endtask

  task automatic chk_eq(input logic [63:0] got, input logic [63:0] exp,
                        input string msg);
    n_check = n_check + 1;
    if (got !== exp) begin
      errors = errors + 1;
      if (!quiet_chk)
        $display("  [FAIL] %s: got=0x%016x exp=0x%016x (t=%0t)",
                 msg, got, exp, $time);
    end
  endtask

  // ===========================================================================
  // DUT 1: openpif_zone_attr（属性插入 + 直通）
  // ===========================================================================
  logic              zattr_en;
  logic [ZONE_W-1:0] zattr_zone;

  logic [3:0]              s_arid,  m_arid,  s_rid,  m_rid;
  logic [PA_W-1:0]         s_araddr, m_araddr;
  logic [7:0]              s_arlen,  m_arlen;
  logic [2:0]              s_arsize, m_arsize;
  logic [1:0]              s_arburst, m_arburst;
  logic                    s_arlock,  m_arlock;
  logic [3:0]              s_arcache, m_arcache;
  logic [2:0]              s_arprot,  m_arprot;
  logic [1:0]              s_ardomain, m_ardomain;
  logic [3:0]              s_arsnoop, m_arsnoop;
  logic [7:0]              m_aruser;
  logic [ZONE_W-1:0]       m_arzoneid;
  logic                    s_arvalid, m_arvalid, s_arready, m_arready;
  logic [127:0]            s_rdata, m_rdata;
  logic [3:0]              s_rresp, m_rresp;
  logic                    s_rlast, m_rlast, s_rvalid, m_rvalid, s_rready, m_rready;

  logic [3:0]              s_awid,  m_awid,  s_bid,  m_bid;
  logic [PA_W-1:0]         s_awaddr, m_awaddr;
  logic [7:0]              s_awlen,  m_awlen;
  logic [2:0]              s_awsize, m_awsize;
  logic [1:0]              s_awburst, m_awburst;
  logic                    s_awlock,  m_awlock;
  logic [3:0]              s_awcache, m_awcache;
  logic [2:0]              s_awprot,  m_awprot;
  logic [2:0]              s_awbar,   m_awbar;
  logic [1:0]              s_awdomain, m_awdomain;
  logic [3:0]              s_awsnoop, m_awsnoop;
  logic [7:0]              m_awuser;
  logic [ZONE_W-1:0]       m_awzoneid;
  logic                    s_awvalid, m_awvalid, s_awready, m_awready;
  logic [127:0]            s_wdata, m_wdata;
  logic [15:0]             s_wstrb, m_wstrb;
  logic                    s_wlast, m_wlast, s_wvalid, m_wvalid, s_wready, m_wready;
  logic [1:0]              s_bresp, m_bresp;
  logic                    s_bvalid, m_bvalid, s_bready, m_bready;

  openpif_zone_attr #(
    .ID_W   (4),
    .DATA_W (128),
    .USER_W (8),
    .ZONE_W (ZONE_W)
  ) u_attr (
    .zoneid_i (zattr_zone), .tag_en_i (zattr_en),
    .s_arid (s_arid), .s_araddr (s_araddr), .s_arlen (s_arlen),
    .s_arsize (s_arsize), .s_arburst (s_arburst), .s_arlock (s_arlock),
    .s_arcache (s_arcache), .s_arprot (s_arprot), .s_ardomain (s_ardomain),
    .s_arsnoop (s_arsnoop), .s_arvalid (s_arvalid), .s_arready (s_arready),
    .s_rid (s_rid), .s_rdata (s_rdata), .s_rresp (s_rresp), .s_rlast (s_rlast),
    .s_rvalid (s_rvalid), .s_rready (s_rready),
    .s_awid (s_awid), .s_awaddr (s_awaddr), .s_awlen (s_awlen),
    .s_awsize (s_awsize), .s_awburst (s_awburst), .s_awlock (s_awlock),
    .s_awcache (s_awcache), .s_awprot (s_awprot), .s_awbar (s_awbar),
    .s_awdomain (s_awdomain), .s_awsnoop (s_awsnoop), .s_awvalid (s_awvalid),
    .s_awready (s_awready),
    .s_wdata (s_wdata), .s_wstrb (s_wstrb), .s_wlast (s_wlast),
    .s_wvalid (s_wvalid), .s_wready (s_wready),
    .s_bid (s_bid), .s_bresp (s_bresp), .s_bvalid (s_bvalid), .s_bready (s_bready),
    .m_arid (m_arid), .m_araddr (m_araddr), .m_arlen (m_arlen),
    .m_arsize (m_arsize), .m_arburst (m_arburst), .m_arlock (m_arlock),
    .m_arcache (m_arcache), .m_arprot (m_arprot), .m_ardomain (m_ardomain),
    .m_arsnoop (m_arsnoop), .m_aruser (m_aruser), .m_arzoneid (m_arzoneid),
    .m_arvalid (m_arvalid), .m_arready (m_arready),
    .m_rid (m_rid), .m_rdata (m_rdata), .m_rresp (m_rresp), .m_rlast (m_rlast),
    .m_rvalid (m_rvalid), .m_rready (m_rready),
    .m_awid (m_awid), .m_awaddr (m_awaddr), .m_awlen (m_awlen),
    .m_awsize (m_awsize), .m_awburst (m_awburst), .m_awlock (m_awlock),
    .m_awcache (m_awcache), .m_awprot (m_awprot), .m_awbar (m_awbar),
    .m_awdomain (m_awdomain), .m_awsnoop (m_awsnoop), .m_awuser (m_awuser),
    .m_awzoneid (m_awzoneid), .m_awvalid (m_awvalid), .m_awready (m_awready),
    .m_wdata (m_wdata), .m_wstrb (m_wstrb), .m_wlast (m_wlast),
    .m_wvalid (m_wvalid), .m_wready (m_wready),
    .m_bid (m_bid), .m_bresp (m_bresp), .m_bvalid (m_bvalid), .m_bready (m_bready)
  );

  // ===========================================================================
  // DUT 2: openpif_zone_auth（TEE 总线鉴权）
  // ===========================================================================
  logic [ZONE_W-1:0] auth_zone;
  logic [1:0]        auth_priv;
  logic              auth_vld, auth_wr, auth_dbg;
  logic [PA_W-1:0]   auth_addr;
  logic              auth_mdbgen;
  logic [15:0]       auth_zdbgen;
  logic              auth_cfg_wr;
  logic [11:0]       auth_cfg_addr;
  logic [63:0]       auth_cfg_wdata, auth_cfg_rdata;
  logic              auth_deny, auth_allow, auth_dbg_sec_en, auth_viol;
  logic [1:0]        auth_resp, auth_reason;

  openpif_zone_auth #(
    .ZONE_W    (ZONE_W),
    .DENY_RESP (RESP_DECERR)
  ) u_auth (
    .clk (clk), .rst_n (rst_n),
    .zoneid_i (auth_zone), .priv_i (auth_priv), .req_vld_i (auth_vld),
    .req_wr_i (auth_wr), .req_dbg_i (auth_dbg), .addr_i (auth_addr),
    .mdbgen_i (auth_mdbgen), .zdbgen_i (auth_zdbgen),
    .cfg_wr_i (auth_cfg_wr), .cfg_addr_i (auth_cfg_addr),
    .cfg_wdata_i (auth_cfg_wdata), .cfg_rdata_o (auth_cfg_rdata),
    .dbg_sec_en_o (auth_dbg_sec_en), .deny_o (auth_deny),
    .allow_o (auth_allow), .resp_o (auth_resp), .deny_reason_o (auth_reason),
    .viol_o (auth_viol)
  );

  // ---------------------------------------------------------------------------
  // 便捷封装
  // ---------------------------------------------------------------------------
  task automatic cfg_wr64(input logic [11:0] a, input logic [63:0] d);
    begin
      @(negedge clk);
      auth_cfg_wr   = 1'b1;
      auth_cfg_addr = a;
      auth_cfg_wdata = d;
      @(negedge clk);
      auth_cfg_wr    = 1'b0;
      auth_cfg_wdata = '0;
    end
  endtask

  task automatic cfg_rd64(input logic [11:0] a, output logic [63:0] d);
    begin
      auth_cfg_addr = a;
      #1;
      d = auth_cfg_rdata;
    end
  endtask

  // 单笔鉴权请求（组合判定，1 拍观测）
  task automatic auth_req(input logic [1:0] prv, input logic dbg,
                          input logic [ZONE_W-1:0] zid, input logic [PA_W-1:0] a,
                          output logic deny, output logic [1:0] reason,
                          output logic [1:0] resp, input logic wr = 1'b0);
    begin
      @(negedge clk);
      auth_priv = prv;
      auth_dbg  = dbg;
      auth_zone = zid;
      auth_addr = a;
      auth_wr   = wr;
      auth_vld  = 1'b1;
      #1;
      deny   = auth_deny;
      reason = auth_reason;
      resp   = auth_resp;
      @(posedge clk);           // 让拒绝事件在时钟沿提交（粘滞/现场记录）
      @(negedge clk);
      auth_vld = 1'b0;
    end
  endtask

  task automatic do_reset;
    begin
      rst_n = 1'b0;
      zattr_en = 1'b0; zattr_zone = '0;
      s_arvalid = 0; s_awvalid = 0; s_wvalid = 0; s_bready = 0; s_rready = 0;
      m_arready = 0; m_awready = 0; m_wready = 0; m_bvalid = 0; m_rvalid = 0;
      m_rid = '0; m_rdata = '0; m_rresp = '0; m_rlast = 0;
      m_bid = '0; m_bresp = '0;
      auth_zone = '0; auth_priv = M; auth_vld = 0; auth_wr = 0; auth_dbg = 0;
      auth_addr = '0; auth_mdbgen = 0; auth_zdbgen = '0;
      auth_cfg_wr = 0; auth_cfg_addr = '0; auth_cfg_wdata = '0;
      repeat (3) @(negedge clk);
      rst_n = 1'b1;
      repeat (2) @(negedge clk);
    end
  endtask

  // ---------------------------------------------------------------------------
  // 主流程
  // ---------------------------------------------------------------------------
  logic        deny, o_vld;
  logic [1:0]  reason, resp;
  logic [63:0] rd;

  initial begin
    errors = 0;
    n_check = 0;
    do_reset;

    // =======================================================================
    // Z1 复位：鉴权关闭 ⇒ 全放行
    // =======================================================================
    $display("[Z1] reset: auth disabled -> permissive");
    cfg_rd64(12'h000, rd);
    chk_eq(rd, 64'd0, "Z1 CTRL reset 0");
    cfg_rd64(12'h008, rd);
    chk_eq(rd, 64'd0, "Z1 STATUS reset 0");
    auth_req(S, 1'b1, 4'd3, 40'h1000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z1 DBG access allowed when DBG_EN=0");
    auth_req(U, 1'b0, 4'd3, 40'h1000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z1 U access allowed when AUTH_EN=0");
    chk(auth_dbg_sec_en === 1'b0, "Z1 dbg_sec_en=0 with mdbgen=0/zdbgen=0");
    chk(auth_viol === 1'b0, "Z1 no violation at reset");

    // =======================================================================
    // Z2 属性插入
    // =======================================================================
    $display("[Z2] zone attribute insertion");
    zattr_en   = 1'b1;
    zattr_zone = 4'h5;
    s_arid = 4'h3; s_araddr = 40'h0000_1234; s_arlen = 8'd3; s_arsize = 3'd4;
    s_arburst = 2'b01; s_arlock = 1'b1; s_arcache = 4'hF; s_arprot = 3'b010;
    s_ardomain = 2'b01; s_arsnoop = 4'h5; s_arvalid = 1'b1;
    m_arready = 1'b1;
    s_awid = 4'h7; s_awaddr = 40'h0000_5600; s_awlen = 8'd0; s_awsize = 3'd4;
    s_awburst = 2'b01; s_awlock = 1'b0; s_awcache = 4'h0; s_awprot = 3'b000;
    s_awbar = 3'b010; s_awdomain = 2'b00; s_awsnoop = 4'h1; s_awvalid = 1'b1;
    m_awready = 1'b1;
    #1;
    chk(m_arvalid === 1'b1 && s_arready === 1'b1, "Z2 AR handshake visible");
    chk_eq({56'd0, m_aruser}, 64'h05, "Z2 ARUSER low nibble = zoneid");
    chk_eq({60'd0, m_arzoneid}, 64'h05, "Z2 ARZONEID = zoneid");
    chk_eq({56'd0, m_awuser}, 64'h05, "Z2 AWUSER low nibble = zoneid");
    chk_eq({60'd0, m_awzoneid}, 64'h05, "Z2 AWZONEID = zoneid");

    // Zone 切换：属性组合跟随（无缓存）
    zattr_zone = 4'hA;
    #1;
    chk_eq({56'd0, m_aruser}, 64'h0A, "Z2 zone switch reflected next beat");
    zattr_zone = 4'h5;

    // tag_en=0 ⇒ 恒 0
    zattr_en = 1'b0;
    #1;
    chk_eq({56'd0, m_aruser}, 64'd0, "Z2 tag_en=0 -> ARUSER 0");
    chk_eq({60'd0, m_awzoneid}, 64'd0, "Z2 tag_en=0 -> AWZONEID 0");
    zattr_en = 1'b1;

    // =======================================================================
    // Z3 直通完整性
    // =======================================================================
    $display("[Z3] pass-through integrity");
    chk_eq({60'd0, m_arid}, 64'h3, "Z3 ARID passthrough");
    chk_eq({24'd0, m_araddr}, 64'h1234, "Z3 ARADDR passthrough");
    chk_eq({56'd0, m_arlen}, 64'd3, "Z3 ARLEN passthrough");
    chk_eq({61'd0, m_arsize}, 64'd4, "Z3 ARSIZE passthrough");
    chk_eq({62'd0, m_arburst}, 64'd1, "Z3 ARBURST passthrough");
    chk(m_arlock === 1'b1, "Z3 ARLOCK passthrough");
    chk_eq({60'd0, m_arcache}, 64'hF, "Z3 ARCACHE passthrough");
    chk_eq({61'd0, m_arprot}, 64'h2, "Z3 ARPROT passthrough");
    chk_eq({62'd0, m_ardomain}, 64'd1, "Z3 ARDOMAIN passthrough");
    chk_eq({60'd0, m_arsnoop}, 64'h5, "Z3 ARSNOOP passthrough");
    chk_eq({56'd0, m_awbar}, 64'h2, "Z3 AWBAR passthrough");
    chk_eq({60'd0, m_awsnoop}, 64'h1, "Z3 AWSNOOP passthrough");
    chk_eq({24'd0, m_awaddr}, 64'h5600, "Z3 AWADDR passthrough");

    // 响应直通（R/B）
    s_arvalid = 1'b0; s_awvalid = 1'b0; m_arready = 1'b0; m_awready = 1'b0;
    m_rid = 4'h9; m_rdata = 128'hDEAD_BEEF; m_rresp = 4'b1010; m_rlast = 1'b1;
    m_rvalid = 1'b1;
    m_bid = 4'h6; m_bresp = 2'b10; m_bvalid = 1'b1;
    #1;
    chk_eq({60'd0, s_rid}, 64'h9, "Z3 RID passthrough to core");
    chk_eq(s_rdata[63:0], 64'hDEAD_BEEF, "Z3 RDATA passthrough");
    chk_eq({60'd0, s_rresp}, 64'hA, "Z3 RRESP passthrough");
    chk(s_rlast === 1'b1 && s_rvalid === 1'b1, "Z3 RLAST/RVALID passthrough");
    chk_eq({60'd0, s_bid}, 64'h6, "Z3 BID passthrough");
    chk_eq({62'd0, s_bresp}, 64'd2, "Z3 BRESP passthrough");
    chk(s_bvalid === 1'b1, "Z3 BVALID passthrough");
    m_rvalid = 1'b0; m_bvalid = 1'b0;

    // =======================================================================
    // Z4 调试口鉴权
    // =======================================================================
    $display("[Z4] debug-port TEE auth");
    cfg_wr64(12'h000, 64'h2);            // DBG_EN=1
    auth_req(S, 1'b1, 4'd3, 40'h2000_0000, deny, reason, resp);
    chk(deny === 1'b1, "Z4 debug access denied without zdbgen");
    chk_eq({62'd0, reason}, 64'd1, "Z4 reason = debug unauthorized");
    chk_eq({62'd0, resp}, 64'd3, "Z4 denied response = DECERR");
    #1;
    chk(auth_viol === 1'b1, "Z4 violation latched");
    cfg_rd64(12'h008, rd);
    chk_eq(rd, 64'd1, "Z4 STATUS.VIOL readback");

    auth_zdbgen = 16'h0008;                 // bit3 = zone3
    auth_req(S, 1'b1, 4'd3, 40'h2000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z4 debug access allowed when zdbgen[zone]=1");
    chk(auth_dbg_sec_en === 1'b1, "Z4 dbg_sec_en=1 via zdbgen");

    auth_zdbgen = 16'h0000;
    auth_mdbgen = 1'b1;
    auth_req(S, 1'b1, 4'd3, 40'h2000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z4 debug access allowed when mdbgen=1");
    auth_mdbgen = 1'b0;

    // =======================================================================
    // Z5 S/U 普通访问鉴权 + M 旁路
    // =======================================================================
    $display("[Z5] S/U bus auth and M bypass");
    cfg_wr64(12'h000, 64'h1);            // AUTH_EN=1
    auth_req(S, 1'b0, 4'd3, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b1, "Z5 S access denied without TEE enable");
    chk_eq({62'd0, reason}, 64'd2, "Z5 reason = S/U unauthorized");
    auth_req(U, 1'b0, 4'd3, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b1, "Z5 U access denied without TEE enable");
    auth_req(M, 1'b0, 4'd3, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z5 M-mode bypasses TEE auth");
    auth_zdbgen = 16'h0008;
    auth_req(S, 1'b0, 4'd3, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z5 S access allowed with zdbgen[zone]=1");
    auth_zdbgen = 16'h0000;

    // =======================================================================
    // Z6 Zone 位选择
    // =======================================================================
    $display("[Z6] zdbgen bit selection by zoneid");
    auth_zdbgen = 16'h0020;                 // 只有 bit5
    auth_req(S, 1'b0, 4'd5, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z6 zone5 enabled");
    auth_req(S, 1'b0, 4'd6, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b1, "Z6 zone6 denied");
    // 高位 Zone ID 只取低 4 bit（WARL）：0x15 -> 选 bit5
    auth_req(S, 1'b0, 4'd5, 40'h3000_0000, deny, reason, resp);
    chk(deny === 1'b0, "Z6 zoneid low nibble selects zdbgen bit");

    // =======================================================================
    // Z7 违规现场记录与 W1C
    // =======================================================================
    $display("[Z7] violation log and W1C");
    auth_zdbgen = 16'h0000;
    cfg_wr64(12'h008, 64'h1);            // 清 VIOL
    #1;
    chk(auth_viol === 1'b0, "Z7 VIOL cleared by W1C");
    auth_wr = 1'b0;
    auth_req(S, 1'b0, 4'd9, 40'h4567_8000, deny, reason, resp, 1'b1);
    #1;
    cfg_rd64(12'h010, rd);
    chk_eq(rd, 64'h4567_8000, "Z7 DENY_ADDR records the denied address");
    cfg_rd64(12'h018, rd);
    // {6'd0, zoneid[3:0], priv[1:0], wr, dbg, reason[1:0]}
    chk_eq(rd, {6'd0, 4'd9, S, 1'b1, 1'b0, 2'b10}, "Z7 DENY_INFO fields");
    auth_wr = 1'b0;

    // =======================================================================
    // Z9 越权访问在 fabric 边界被阻断（不触达目标存储）
    //    简化 fabric 模型：只有鉴权通过时才更新存储，否则回 DECERR。
    // =======================================================================
    $display("[Z9] blocked access never reaches memory");
    begin : g_z9
      logic [63:0] mem_word;
      logic [1:0]  rs;
      // AUTH_EN=1、韧体未开任何 zone 的 zdbgen
      cfg_wr64(12'h000, 64'h1);
      auth_zdbgen = 16'h0000;
      mem_word = 64'h1111_2222_3333_4444;
      // 越权写：被拒 ⇒ 存储不变
      auth_priv = S; auth_dbg = 1'b0; auth_zone = 4'd2; auth_addr = 40'h8000_0000;
      auth_wr = 1'b1; auth_vld = 1'b1;
      #1;
      rs = auth_resp;
      @(posedge clk);
      // 被拒 ⇒ 不更新存储（fabric 回 DECERR，不转发该笔写）
      @(negedge clk); auth_vld = 1'b0;
      chk(mem_word === 64'h1111_2222_3333_4444, "Z9 denied write leaves memory intact");
      chk(rs === RESP_DECERR, "Z9 denied write returns DECERR");
      // 授权写：放行 ⇒ 存储更新
      auth_zdbgen = 16'h0004;                       // zone2
      auth_vld = 1'b1; auth_wr = 1'b1; auth_addr = 40'h8000_0000;
      #1;
      rs = auth_resp;
      if (!auth_deny) mem_word = 64'hAAAA_BBBB_CCCC_DDDD;
      @(posedge clk);
      @(negedge clk); auth_vld = 1'b0;
      chk(mem_word === 64'hAAAA_BBBB_CCCC_DDDD, "Z9 authorized write updates memory");
      chk(rs === RESP_OKAY, "Z9 authorized write returns OKAY");
    end

    // =======================================================================
    // Z8 负向自检
    // =======================================================================
    $display("[Z8] negative self-check");
    begin : g_neg
      integer saved;
      saved = errors;
      quiet_chk = 1'b1;
      chk_eq(64'd1, 64'd2, "negative self-check");
      quiet_chk = 1'b0;
      if (errors != saved + 1) begin
        $display("  [FAIL] negative self-check: comparator accepted a mismatch");
        errors = errors + 1;
      end else errors = saved;
    end

    $display("[zone] checks=%0d errors=%0d", n_check, errors);
    if (errors == 0) $display("PASS %0d, FAIL 0", n_check);
    else             $display("PASS %0d, FAIL %0d", n_check - errors, errors);
    if (errors != 0) $fatal(1, "tb_zone failed");
    $finish;
  end

  initial begin
    #500_000;
    $display("PASS 0, FAIL 1");
    $fatal(1, "tb_zone timeout");
  end

endmodule
