// tb_pmp.sv — openpif_pmp 单元 TB
//
// 覆盖
//   - 复位：无匹配 → M 放行、S/U 拒绝；pmpaddr WARL 位宽（PA_W-2）；
//   - OFF/TOR/NAPOT 匹配与最低编号优先；A=NA4 WARL 收敛为 OFF；
//   - R/W/X 独立判定（W 无 R 视为保留 → 拒绝）；
//   - L=1 后 M 同受检、锁定项写入被丢弃且不报异常；TOR 下前一项 pmpaddr 同锁；
//   - mseccfg.MMWP：M 在无匹配时被拒；MML：共享区（M 写/S-U 读）与 S/U 只执行区；
//   - RLB=1 允许改写已锁定项；存在锁定项时 RLB 自身不可再置 1；
//   - S 访问 PMP CSR 非法；未实现 cfg 字不认领。
//
// 判据：TB pmp: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_pmp;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

  int checks = 0;
  int errors = 0;

  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", nm);
    end
  endtask

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic        i_csr_valid = 1'b0;
  logic [11:0] i_csr_addr = 12'd0;
  logic        i_csr_we = 1'b0;
  logic [63:0] i_csr_wdata = 64'd0;
  logic [1:0]  i_prv = PRV_M;
  logic [63:0] o_csr_rdata;
  logic        o_csr_hit, o_csr_illegal;

  // 检查口：lane0 = 本节驱动的那一路，lane1 恒 0（不检查）
  logic        i_if_req = 1'b0, i_ld_req = 1'b0, i_st_req = 1'b0;
  logic [PA_W-1:0] i_if_pa = '0, i_ld_pa = '0, i_st_pa = '0;
  logic [3:0]  i_if_nb = 4'd2, i_ld_nb = 4'd4, i_st_nb = 4'd4;
  logic        i_ptw_req = 1'b0;
  logic [PA_W-1:0] i_ptw_pa = '0;
  logic        i_mprv = 1'b0;
  logic [1:0]  i_mpp = PRV_U;
  logic        o_if_deny, o_ld_deny, o_st_deny, o_ptw_deny;
  logic        o_ld_deny1, o_st_deny1;   // lane1（本 TB 恒不检查）

  openpif_pmp dut (
      .clk(clk), .rst_n(rst_n),
      .i_csr_valid(i_csr_valid), .i_csr_addr(i_csr_addr),
      .i_csr_we(i_csr_we), .i_csr_wdata(i_csr_wdata), .i_prv(i_prv),
      .o_csr_rdata(o_csr_rdata), .o_csr_hit(o_csr_hit), .o_csr_illegal(o_csr_illegal),
      .i_if_req(i_if_req), .i_if_pa(i_if_pa), .i_if_nbytes(i_if_nb),
      .i_ld_req({1'b0, i_ld_req}), .i_ld_pa({{(PA_W-40){1'b0}}, i_ld_pa}),
      .i_ld_nbytes({4'd4, i_ld_nb}),
      .i_st_req({1'b0, i_st_req}), .i_st_pa({{(PA_W-40){1'b0}}, i_st_pa}),
      .i_st_nbytes({4'd4, i_st_nb}),
      .i_ptw_req(i_ptw_req), .i_ptw_pa(i_ptw_pa),
      .i_mprv(i_mprv), .i_mpp(i_mpp),
      .o_if_deny(o_if_deny), .o_ld_deny({o_ld_deny1, o_ld_deny}),
      .o_st_deny({o_st_deny1, o_st_deny}), .o_ptw_deny(o_ptw_deny)
  );

  logic [63:0] last_rdata;
  logic        last_ill;

  task automatic wr_csr(input logic [11:0] a, input logic [63:0] d);
    @(negedge clk);
    i_csr_valid = 1'b1; i_csr_addr = a; i_csr_we = 1'b1;
    i_csr_wdata = d; i_prv = PRV_M;
    @(posedge clk); #1;
    @(negedge clk);
    i_csr_valid = 1'b0; i_csr_we = 1'b0;
    @(posedge clk); #1;
  endtask

  task automatic rd_csr(input logic [11:0] a, input logic [1:0] prv);
    @(negedge clk);
    i_csr_valid = 1'b1; i_csr_addr = a; i_csr_we = 1'b0; i_prv = prv;
    #1;
    last_rdata = o_csr_rdata;
    last_ill   = o_csr_illegal;
    @(posedge clk);
    @(negedge clk);
    i_csr_valid = 1'b0;
    @(posedge clk); #1;
  endtask

  task automatic do_reset();
    @(negedge clk); rst_n = 1'b0;
    i_csr_valid = 1'b0; i_csr_we = 1'b0; i_prv = PRV_M;
    i_if_req = 1'b0; i_ld_req = 1'b0; i_st_req = 1'b0;
    i_mprv = 1'b0; i_mpp = PRV_U;
    @(negedge clk); rst_n = 1'b1;
    repeat (2) @(posedge clk); #1;
  endtask

  // 三端口检查（同一 PA）
  task automatic chk_port(input logic [PA_W-1:0] pa, input logic [1:0] prv,
                          input bit exp_if, input bit exp_ld, input bit exp_st,
                          input string nm);
    i_if_req = 1'b1; i_if_pa = pa;
    i_ld_req = 1'b1; i_ld_pa = pa;
    i_st_req = 1'b1; i_st_pa = pa;
    i_prv = prv;
    #1;
    chk(o_if_deny == exp_if, {nm, " if"});
    chk(o_ld_deny == exp_ld, {nm, " ld"});
    chk(o_st_deny == exp_st, {nm, " st"});
    i_if_req = 1'b0; i_ld_req = 1'b0; i_st_req = 1'b0;
    #1;
  endtask

  initial begin
    repeat (3) @(posedge clk);
    #1 rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---- 复位：M 放行、S/U 拒绝 ----------------------------------
    chk_port(40'h10, PRV_M, 1'b0, 1'b0, 1'b0, "reset M allowed");
    chk_port(40'h10, PRV_S, 1'b1, 1'b1, 1'b1, "reset S denied");
    chk_port(40'h10, PRV_U, 1'b1, 1'b1, 1'b1, "reset U denied");

    rd_csr(CSR_PMPADDR0, PRV_M);
    chk(last_rdata == 64'd0 && o_csr_hit, "pmpaddr0 readable 0");
    wr_csr(CSR_PMPADDR0, 64'hFFFF_FFFF_FFFF_FFFF);
    rd_csr(CSR_PMPADDR0, PRV_M);
    // WARL 38 位 + 粒度：A=OFF ⇒ 低 G=10 位读回 0（G=10，最小区域 4 KB）
    chk(last_rdata == 64'h0000_003F_FFFF_FC00, "pmpaddr WARL 38 bits + grain zero");
    // pmpcfg 字节 WARL：R=0,W=1 保留编码 → XWR 全清（PMP_ClearPermissions）
    wr_csr(CSR_PMPCFG0, 64'h2);                         // entry0: R=0,W=1,X=0
    rd_csr(CSR_PMPCFG0, PRV_M);
    chk(last_rdata[2:0] == 3'b000, "R=0,W=1 reserved -> XWR cleared");
    // pmpcfg 字节 WARL：bits[6:5] 保留 → 读回恒 0
    wr_csr(CSR_PMPCFG0, 64'h_FFFF_FFFF_FFFF_FFFF);
    rd_csr(CSR_PMPCFG0, PRV_M);
    chk((last_rdata & 64'h_6060_6060_6060_6060) == 64'd0, "pmpcfg bits[6:5] read 0");
    // NAPOT：pmpaddr 低 G-1=9 位读回全 1（最小区域 4 KB）
    do_reset();
    wr_csr(CSR_PMPCFG0, 64'h18);                        // entry0 A=NAPOT, XWR=000
    wr_csr(CSR_PMPADDR0, 64'h8000_0000 >> 2);           // 低 9 位为 0
    rd_csr(CSR_PMPADDR0, PRV_M);
    chk(last_rdata == ((64'h8000_0000 >> 2) | 64'h1FF), "NAPOT readback low G-1 ones");
    // 规范化后的最小 NAPOT 区域 = 4 KB（写入低 9 位为 0 的地址也一样）
    wr_csr(CSR_PMPCFG0, 64'h19);                        // entry0 A=NAPOT, R=1
    i_ld_req = 1'b1; i_ld_pa = 40'h8000_0000; i_prv = PRV_U; #1;
    chk(!o_ld_deny, "NAPOT min region base U readable");
    i_ld_pa = 40'h8000_0FFC; #1;
    chk(!o_ld_deny, "NAPOT min region last word U readable");
    i_ld_pa = 40'h8000_1000; #1;
    chk(o_ld_deny, "NAPOT min region +4KB U denied");
    i_ld_req = 1'b0; #1;
    // TOR：低 G 位读回 0
    wr_csr(CSR_PMPCFG0, 64'h08);                        // entry0 A=TOR
    wr_csr(CSR_PMPADDR0, (64'h8000_0000 >> 2) | 64'h3FF);
    rd_csr(CSR_PMPADDR0, PRV_M);
    chk(last_rdata == (64'h8000_0000 >> 2), "TOR readback low G zeros");
    do_reset();
    rd_csr(CSR_PMPCFG0, PRV_S);
    chk(last_ill, "S access to pmpcfg illegal");
    rd_csr(12'h3A4, PRV_M);
    chk(!o_csr_hit, "pmpcfg1 (0x3A4) not claimed with 16 entries");

    // ---- TOR 匹配与权限 ------------------------------------------
    wr_csr(CSR_PMPADDR0, 64'h1000 >> 2);                // 上界 0x1000（粒度对齐）
    wr_csr(CSR_PMPCFG0, 64'h0F);                        // A=TOR(01), R/W/X=1
    chk_port(40'h200, PRV_S, 1'b0, 1'b0, 1'b0, "TOR inside S RWX");
    chk_port(40'h1400, PRV_S, 1'b1, 1'b1, 1'b1, "TOR outside S denied");
    chk_port(40'h1400, PRV_M, 1'b0, 1'b0, 1'b0, "TOR outside M allowed");
    // L=1：M 同受检（只读项）
    wr_csr(CSR_PMPCFG0, 64'h8D);                        // L=1,A=TOR,R=1
    chk_port(40'h200, PRV_M, 1'b0, 1'b0, 1'b1, "L=1 M read ok / write denied");
    chk_port(40'h200, PRV_S, 1'b0, 1'b0, 1'b1, "L=1 S read ok / write denied");
    do_reset();

    // ---- NA4 WARL 收敛为 OFF -------------------------------------
    wr_csr(CSR_PMPCFG0, 64'h97);                        // L=1,A=NA4(10),RWX
    rd_csr(CSR_PMPCFG0, PRV_M);
    chk(last_rdata[4:3] == 2'b00, "NA4 WARL -> OFF");
    do_reset();

    // ---- NAPOT 4 KB ----------------------------------------------
    wr_csr((CSR_PMPADDR0 + 12'd1), (64'h8000_0000 >> 2) | 64'h1FF);   // 4KB @0x8000_0000
    wr_csr(CSR_PMPCFG0, 64'h1F00);                          // cfg1 = A=NAPOT,RWX
    i_ld_req = 1'b1; i_ld_pa = 40'h8000_0000; i_prv = PRV_U; #1;
    chk(!o_ld_deny, "NAPOT base U allowed");
    i_ld_pa = 40'h8000_0FFC; #1;
    chk(!o_ld_deny, "NAPOT last word U allowed");
    i_ld_pa = 40'h8000_1000; #1;
    chk(o_ld_deny, "NAPOT +4KB U denied");
    i_ld_pa = 40'h7FFF_FFFC; #1;
    chk(o_ld_deny, "NAPOT -4B U denied");
    i_ld_req = 1'b0; #1;

    // ---- MMWP：M 无匹配被拒 --------------------------------------
    wr_csr(CSR_MSECCFG, 64'h2);                         // MMWP=1
    i_st_req = 1'b1; i_st_pa = 40'h4000_0000; i_prv = PRV_M; #1;
    chk(o_st_deny, "MMWP denies M on unmatched");
    i_st_pa = 40'h8000_0000; #1;
    chk(!o_st_deny, "MMWP allows matched M");
    i_st_req = 1'b0; #1;

    // ---- ePMP MML：共享区与 S/U 只执行（R3S1 表 19.1）-------------
    // @spec-ref spec/ip/memory_model.md §4.5（R3S1 表 19.1，PDF p375–p376）；
    //   实现逐行同源：RTL `f_tab191`（rtl/csr/openpif_pmp.sv）与 ISS
    //   `models/iss/internal/cpu/pmp.go::smepmpTable`。注意本手册**不是** RISC-V Smepmp
    //   的直觉编码：表 19.1 把 L=0,R=0,W=1,X=0（idx 0010）定义为「M 可读可写 /
    //   S/U 只读」的共享区，而 L=0,R=1,W=1,X=0（idx 0110）是「M 不可访问 /
    //   S/U 可读可写」。
    do_reset();
    wr_csr(CSR_PMPADDR0, 64'h1000 >> 2);                 // [0,0x1000)
    // MML 必须先置 1：RTL 在 MML=0 时按 WARL 把 R=0,W=1 归一为 XWR=000。
    wr_csr(CSR_MSECCFG, 64'h1);                          // MML=1（此后粘滞）
    wr_csr(CSR_PMPCFG0, 64'h0A);                         // A=TOR, R=0,W=1,X=0 → 表 19.1 idx 0010
    i_ld_req = 1'b1; i_st_req = 1'b1; i_ld_pa = 40'h800; i_st_pa = 40'h800;
    i_prv = PRV_M; #1;
    chk(!o_ld_deny && !o_st_deny, "MML shared(R0W1): M read/write allowed");
    i_prv = PRV_S; #1;
    chk(!o_ld_deny && o_st_deny, "MML shared(R0W1): S read-only");
    i_prv = PRV_U; #1;
    chk(!o_ld_deny && o_st_deny, "MML shared(R0W1): U read-only");
    i_ld_req = 1'b0; i_st_req = 1'b0; #1;
    // idx 0110（R=1,W=1,X=0）：M 拒绝，S/U 可读可写
    wr_csr(CSR_PMPCFG0, 64'h0B);                         // A=TOR, R=1,W=1,X=0
    i_ld_req = 1'b1; i_st_req = 1'b1; i_ld_pa = 40'h800; i_st_pa = 40'h800;
    i_prv = PRV_M; #1;
    chk(o_ld_deny && o_st_deny, "MML R1W1: M denied");
    i_prv = PRV_S; #1;
    chk(!o_ld_deny && !o_st_deny, "MML R1W1: S read/write allowed");
    i_ld_req = 1'b0; i_st_req = 1'b0; #1;
    // S/U 只执行区（L=0,R=0,W=0,X=1）：M 不可访问
    wr_csr(CSR_PMPCFG0, 64'h0C);
    i_if_req = 1'b1; i_if_pa = 40'h800; i_prv = PRV_S; #1;
    chk(!o_if_deny, "MML X-only: S execute allowed");
    i_prv = PRV_M; #1;
    chk(o_if_deny, "MML X-only: M denied");
    i_if_req = 1'b0; #1;

    // ---- MPRV：数据访问用 MPP ------------------------------------
    // @spec-ref Priv 1.10 §3.1.6.1 MPRV 段（riscv-isa-manual riscv-priv-1.10
    //   src/machine.tex:616-621）：MPRV=1 时 load/store 的翻译与保护「as though
    //   the current privilege mode were set to MPP」；取指不受影响（同段）。
    // 上一段把 MML 置 1（粘滞到硬复位），这里先复位回标准 PMP 规则，否则 L=1
    // 只读项在表 19.1（idx 1100）下对 S/U 是「拒绝」，测不到 MPRV/MPP 本身。
    do_reset();
    wr_csr(CSR_PMPADDR0, 64'h1000 >> 2);                // TOR 上界 0x1000
    wr_csr(CSR_PMPCFG0, 64'h89);                        // L=1,A=TOR,R=1
    i_ld_req = 1'b1; i_ld_pa = 40'h800; i_prv = PRV_M; i_mprv = 1'b1;
    i_mpp = PRV_U; #1;
    chk(!o_ld_deny, "MPRV+MPP=U: L=1 R entry allows read");
    i_mpp = PRV_M; #1;
    chk(!o_ld_deny, "MPRV+MPP=M still allowed");
    i_ld_req = 1'b0; i_mprv = 1'b0; #1;

    // 存在 L=1 项时 RLB 不可再置 1
    wr_csr(CSR_MSECCFG, 64'h4);
    rd_csr(CSR_MSECCFG, PRV_M);
    chk(last_rdata[2] == 1'b0, "RLB locked while an L=1 entry exists");

    // ---- RLB=1 允许改写已锁定项（复位重建场景）------------------
    @(negedge clk); rst_n = 1'b0; @(negedge clk); rst_n = 1'b1;
    repeat (2) @(posedge clk); #1;
    wr_csr(CSR_MSECCFG, 64'h4);                         // RLB=1（无锁定项）
    wr_csr(CSR_PMPADDR0, 64'h1000 >> 2);
    wr_csr((CSR_PMPADDR0 + 12'd1), 64'h2000 >> 2);
    wr_csr(CSR_PMPCFG0, 64'h0F | (64'h8D << 8));        // entry0 RWX TOR；entry1 L=1 TOR
    rd_csr(CSR_PMPCFG0, PRV_M);
    chk(last_rdata[15], "entry1 locked");
    wr_csr(CSR_PMPADDR0, 64'h3000 >> 2);
    rd_csr(CSR_PMPADDR0, PRV_M);
    chk(last_rdata == (64'h3000 >> 2), "RLB allows locked pmpaddr edit");
    wr_csr(CSR_PMPCFG0, 64'h0F | (64'h0F << 8));
    rd_csr(CSR_PMPCFG0, PRV_M);
    chk(last_rdata[15] == 1'b0, "RLB allows unlocking entry1");
    wr_csr(CSR_MSECCFG, 64'h0);
    rd_csr(CSR_MSECCFG, PRV_M);
    chk(last_rdata[2] == 1'b0, "RLB cleared when no locked entries");

    // ---- MPRV 不作用于取指端口（priv §3.1.6.1）--------------------
    do_reset();
    wr_csr(CSR_PMPADDR0, 64'h1000 >> 2);                // TOR [0,0x1000)
    wr_csr(CSR_PMPCFG0, 64'h08);                        // L=0,A=TOR,R/W/X=0
    // M 态 + MPRV + MPP=S：取指仍按 M（L=0 项不约束 M）→ 放行；
    // load 按 MPP=S 生效 → 拒绝（证明只有数据口吃 MPRV）
    i_prv = PRV_M; i_mprv = 1'b1; i_mpp = PRV_S;
    i_if_req = 1'b1; i_if_pa = 40'h800;
    i_ld_req = 1'b1; i_ld_pa = 40'h800; #1;
    chk(!o_if_deny, "MPRV+MPP=S: if-port uses M privilege");
    chk(o_ld_deny, "MPRV+MPP=S: load uses MPP (denied)");
    i_mpp = PRV_M; #1;
    chk(!o_ld_deny, "MPRV+MPP=M: load allowed");
    i_mprv = 1'b0; #1;
    chk(!o_if_deny && !o_ld_deny, "MPRV=0: M allowed on both ports");
    i_mpp = PRV_S; #1;
    chk(!o_if_deny && !o_ld_deny, "MPRV=0: MPP has no effect");
    i_if_req = 1'b0; i_ld_req = 1'b0; i_mprv = 1'b0; #1;

    // ---- I-216：区间判定（partial match）与 PTE 走查口 --------------
    do_reset();
    // entry0 = NAPOT 4 KB @0x8000_0000，RWX
    wr_csr(CSR_PMPADDR0, (64'h8000_0000 >> 2) | 64'h1FF);
    wr_csr(CSR_PMPCFG0, 64'h1F);
    i_prv = PRV_U;
    i_ld_req = 1'b1;
    i_ld_nb = 4'd4; i_ld_pa = 40'h8000_0FFC; #1;
    chk(!o_ld_deny, "4B access ending at region end allowed");
    i_ld_nb = 4'd8; i_ld_pa = 40'h8000_0FF8; #1;
    chk(!o_ld_deny, "8B access fully inside allowed");
    i_ld_nb = 4'd8; i_ld_pa = 40'h8000_0FFC; #1;
    chk(o_ld_deny, "8B access straddling region end is partial -> denied");
    i_ld_nb = 4'd4; i_ld_pa = 40'h8000_0FFD; #1;
    chk(o_ld_deny, "unaligned 4B crossing region end denied");
    i_ld_nb = 4'd2; i_ld_pa = 40'h8000_0FFE; #1;
    chk(!o_ld_deny, "2B access at last halfword allowed");
    i_ld_req = 1'b0; i_ld_nb = 4'd4; #1;
    // 取指口：页尾 2B 取指不许因 32 bit 宽度假设误判 partial
    i_if_nb = 4'd2; i_if_req = 1'b1; i_if_pa = 40'h8000_0FFE; #1;
    chk(!o_if_deny, "2B fetch at region end allowed");
    i_if_req = 1'b0; #1;
    // PTE 走查读：S 特权、只需 R
    wr_csr(CSR_PMPCFG0, 64'h1C);              // NAPOT，只给 X
    i_ptw_req = 1'b1; i_ptw_pa = 40'h8000_0000; #1;
    chk(o_ptw_deny, "PTE read needs R (X-only entry denies)");
    wr_csr(CSR_PMPCFG0, 64'h19);              // NAPOT，只给 R
    #1;
    chk(!o_ptw_deny, "PTE read allowed with R");
    wr_csr(CSR_PMPCFG0, 64'h00);              // 全 OFF
    #1;
    chk(o_ptw_deny, "PTE read with no matching entry denied (S privilege)");
    i_ptw_req = 1'b0; #1;

    repeat (2) @(posedge clk);
    $display("TB pmp: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors != 0) $fatal(1, "tb_pmp failures");
    $finish;
  end

endmodule
