// openpif_pmp.sv — 16 项 PMP/ePMP：CSR 存储 + 三端口组合检查
//
// 职责
//   `pmpcfg0/2`、`pmpaddr0..15`、`mseccfg` 的存储与 WARL/锁定语义；
//   取指 / load / store / PTE 走查四个物理地址端口按最低编号命中项做 R/W/X 判定。
//
// 时钟 / 复位
//   单时钟 `clk`，异步置位低有效 `rst_n`；复位全 0（S/U 全拒、M 全放行）。
//
// 关键不变量
//   - 条目 = `PMP_ENTRIES`（默认 16），寄存器仅为 `ENTRIES/8` 个 cfg 字 + `ENTRIES` 个 addr；
//     未实现地址不认领（`o_csr_hit=0`），由 CSR 按 A-217 报 cause=2。
//   - `A=NA4(2'b10)` 不支持 → 按 WARL 收敛为 OFF（最小粒度 4 KB）。
//   - 粒度 G=10（4 KB，priv §3.7.1）：NAPOT 的 pmpaddr 低 G-1 位读为全 1（最小
//     区域恰为 2^(G+2) 字节）；OFF/TOR 的低 G 位读为全 0（TOR 边界按粒度对齐）。
//     **匹配与读回共用同一规范化函数 `f_addr_eff`**（等价 Sail `pmpReadAddrReg`）。
//   - pmpcfg 字节 WARL：bits[6:5] 读回恒 0；A=NA4 收敛为 OFF；**`R=0,W=1` 保留原值**
//     （既往按 Sail `PMP_ClearPermissions` 清 XWR 的做法已废止：MML=1 时该编码是
//     手册表 19.1 的合法行「锁定共享代码段 1011」，清掉会同时破坏读回与权限；
//     ISS `pmp.go::filterCfgWrite` 逐字节直存，I-2xx）。
//   - TOR：`pmpaddr[i-1] <= pa < pmpaddr[i]`，i=0 下界 0；比较单位为 4 B。
//   - 命中取最低编号项；`L=0` 项在 MML=0 时只约束 S/U，M 无命中时放行（MMWP=1 除外）。
//   - 锁定：`L=1` 冻结本项 cfg；TOR 下还冻结 `pmpaddr[i-1]`；RLB=1 时允许改写已锁定项。
//     对已锁定项的写按 WARL 丢弃，**不报异常**（system.md §11）。
//   - `mseccfg.MML/MMWP` 置 1 后粘滞到硬复位；存在 `L=1` 项且 RLB=0 时 RLB 亦锁定。
//   - `i_mprv/i_mpp` 只替换 load/store 的有效特权；取指端口恒用当前 `i_prv`
//     （priv §3.1.6.1：MPRV 不影响取指）。
//
// @spec-ref spec/design/microarch/system.md §7（PMP/ePMP）
// @spec-ref spec/ip/csr.md §2.1（pmpcfg/pmpaddr）、§3.3（WARL 与一次性锁定）
// @spec-invariant 每个端口都按**区间**判定 `[pa, pa+nbytes)`：区间必须整体落入
//   同一个命中项；跨项边界（Sail pmpRangeMatch 的 PartialMatch）直接拒绝。
//   因此非对齐访问跨 4 KiB 区域边界时**不需要**调用方拆成两次检查。
// @spec-ref spec/ip/memory_model.md §4.5（手册表 19.1 的 16 行）
// @invariant `MML=1` 时权限**逐行**取表 19.1 的字面量（`f_tab191`，禁止公式化简；
//   ISS `pmp.go::smepmpTable` 同源）；`MML=0` 时按 R/W/X 逐位（ISS `pmpPerm`）。

module openpif_pmp
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;
#(
    parameter int unsigned ENTRIES = PMP_ENTRIES,
    // 粒度 G（priv §3.7.1）：最小区域 = 2^(G+2) 字节。
    //   * A=NAPOT 时 pmpaddr 低 G-1 位读为全 1（构造最小区域的尾随 1 编码）；
    //   * A=OFF/TOR 时 pmpaddr 低 G 位读为全 0（TOR 边界天然按粒度对齐）。
    // 本核 4 KB 粒度 ⇒ G=10（UDB PMP_GRANULARITY=12 = log2 字节数 = G+2）。
    parameter int unsigned GRAIN = 10
) (
    input  logic             clk,
    input  logic             rst_n,
    // ---- CSR 从口（M 态；非法由 CSR 侧特权判定，本模块只做锁定过滤）------
    input  logic             i_csr_valid,
    input  logic [11:0]      i_csr_addr,
    input  logic             i_csr_we,
    input  logic [63:0]      i_csr_wdata,
    input  logic [1:0]       i_prv,
    output logic [63:0]      o_csr_rdata,
    output logic             o_csr_hit,
    output logic             o_csr_illegal,
    // ---- 准入检查端口（组合，同拍有效）---------------------------------
    //   `i_*_nbytes` 是本次访问的**字节数**（1/2/4/8）。访问区间
    //   `[pa, pa+nbytes)` 必须整体落在同一个命中项内；跨项边界（Sail
    //   `pmpRangeMatch` 的 PartialMatch）**直接判拒绝**，这正是 Zca 非对齐
    //   跨 4 KiB 用例的判据。索引 0/1 = LSU 的两个发射 lane。
    //   端口语义：`o_*_deny = i_*_req && !allowed`（req=0 时恒 0，便于直接或入）。
    input  logic [1:0]              i_ld_req,
    input  logic [1:0][PA_W-1:0]    i_ld_pa,
    input  logic [1:0][3:0]         i_ld_nbytes,
    input  logic [1:0]              i_st_req,
    input  logic [1:0][PA_W-1:0]    i_st_pa,
    input  logic [1:0][3:0]         i_st_nbytes,
    input  logic                    i_if_req,
    input  logic [PA_W-1:0]         i_if_pa,
    input  logic [3:0]              i_if_nbytes,
    // PTE 走查读：priv = S、权限只需 R（Sail `read_pte` → Load(PageTableEntry)，
    // `pmpCheckRWX` 只查 R；失败经 `translationException` 报 access fault）。
    input  logic                    i_ptw_req,
    input  logic [PA_W-1:0]         i_ptw_pa,
    input  logic                    i_mprv,
    input  logic [1:0]              i_mpp,
    output logic [1:0]              o_ld_deny,
    output logic [1:0]              o_st_deny,
    output logic                    o_if_deny,
    output logic                    o_ptw_deny
);

  localparam int unsigned CFG_WORDS = (ENTRIES + 7) / 8;
  localparam int unsigned AW        = PA_W - 2;   // pmpaddr 存 PA[PA_W-1:2]

  // 粒度掩码（AW 位宽内）：
  //   GRAIN_NAPOT_MASK = 低 G-1 位全 1（NAPOT 读回/匹配用）
  //   GRAIN_ADDR_MASK  = 低 G   位全 1（OFF/TOR 读回/匹配时清零用）
  localparam logic [AW-1:0] GRAIN_NAPOT_MASK =
      (GRAIN >= 2) ? ((AW'(1) << (GRAIN - 1)) - AW'(1)) : '0;
  localparam logic [AW-1:0] GRAIN_ADDR_MASK =
      (GRAIN >= 1) ? ((AW'(1) << GRAIN) - AW'(1)) : '0;

  logic [7:0]  pmpcfg_q  [ENTRIES];
  logic [AW-1:0] pmpaddr_q [ENTRIES];
  logic [2:0]  mseccfg_q;      // [0]=MML [1]=MMWP [2]=RLB

  logic        wr_en;
  logic        cfg_lock_any;
  logic        mml, mmwp, rlb;
  logic [1:0]  eff_if_prv, eff_mem_prv;

  // 粒度规范化后的 pmpaddr 值（读回与匹配共用，等价于 Sail `pmpReadAddrReg`）：
  //   A[1]=1（NAPOT/NA4）⇒ 低 G-1 位置 1；
  //   A[1]=0（OFF/TOR）  ⇒ 低 G 位清 0。
  function automatic logic [AW-1:0] f_addr_eff(input logic [AW-1:0] a,
                                               input logic        a_hi);
    if (a_hi) return a | GRAIN_NAPOT_MASK;
    return a & ~GRAIN_ADDR_MASK;
  endfunction

  // ======================================================================
  // 地址解码
  // ======================================================================
  function automatic logic f_hit(input logic [11:0] a);
    logic h;
    h = 1'b0;
    for (int w = 0; w < CFG_WORDS; w++)
      if (a == (CSR_PMPCFG0 + 12'(2*w))) h = 1'b1;
    for (int i = 0; i < ENTRIES; i++)
      if (a == (CSR_PMPADDR0 + 12'(i))) h = 1'b1;
    if (a == CSR_MSECCFG) h = 1'b1;
    return h;
  endfunction

  always_comb begin
    o_csr_hit = f_hit(i_csr_addr);
    // 本模块只实现 M 态访问；S/U 访问由 CSR 的特权检查与这里共同判非法
    o_csr_illegal = i_csr_valid && o_csr_hit && (i_prv != PRV_M);
    wr_en = i_csr_valid && i_csr_we && o_csr_hit && (i_prv == PRV_M);
  end

  // ======================================================================
  // 读 mux
  // ======================================================================
  always_comb begin
    logic [63:0] v;
    v = 64'd0;
    for (int w = 0; w < CFG_WORDS; w++) begin
      if (i_csr_addr == (CSR_PMPCFG0 + 12'(2*w))) begin
        v = 64'd0;
        for (int b = 0; b < 8; b++)
          if ((8*w + b) < ENTRIES) v[8*b+:8] = pmpcfg_q[8*w+b];
      end
    end
    for (int i = 0; i < ENTRIES; i++)
      if (i_csr_addr == (CSR_PMPADDR0 + 12'(i)))
        v = {{(64-AW){1'b0}}, f_addr_eff(pmpaddr_q[i], pmpcfg_q[i][4])};
    if (i_csr_addr == CSR_MSECCFG) v = {61'd0, mseccfg_q};
    o_csr_rdata = v;
  end

  // ======================================================================
  // 锁定判定
  // ======================================================================
  always_comb begin
    mml  = mseccfg_q[0];
    mmwp = mseccfg_q[1];
    rlb  = mseccfg_q[2];
    cfg_lock_any = 1'b0;
    for (int i = 0; i < ENTRIES; i++)
      if (pmpcfg_q[i][7]) cfg_lock_any = 1'b1;
  end

  localparam int unsigned IDX_W = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;

  function automatic logic f_cfg_locked(input logic [IDX_W-1:0] idx);
    return pmpcfg_q[idx][7] && !rlb;
  endfunction

  function automatic logic f_addr_locked(input logic [IDX_W-1:0] idx);
    logic l;
    l = pmpcfg_q[idx][7] && !rlb;
    // TOR：下一项的 L 同时冻结本项 pmpaddr
    if (idx < IDX_W'(ENTRIES - 1))
      if (pmpcfg_q[idx+1][7] && (pmpcfg_q[idx+1][4:3] == 2'b01)) l = !rlb;
    return l;
  endfunction

  // ======================================================================
  // 权限判定
  // ======================================================================
  // 表 19.1（`R3S1` PDF p375–p376 / printed 348–349）的**16 行字面量**：
  //   `memory_model.md §4.5` 明写「实现按表逐行，MUST NOT 用逻辑公式替代」，
  //   ISS `pmp.go::smepmpTable` 是同源抄录。下标 idx = {L,R,W,X}，
  //   返回 {mX,mW,mR,sX,sW,sR}。
  function automatic logic [5:0] f_tab191(input logic [3:0] idx);
    unique case (idx)
      //                 {mX,mW,mR,sX,sW,sR}
      4'b0000: f_tab191 = 6'b000_000;   // M: -   ; S/U: -
      4'b0001: f_tab191 = 6'b000_100;   // M: -   ; S/U: X
      4'b0010: f_tab191 = 6'b011_001;   // M: R,W ; S/U: R
      4'b0011: f_tab191 = 6'b011_011;   // M: R,W ; S/U: R,W
      4'b0100: f_tab191 = 6'b000_001;   // M: -   ; S/U: R
      4'b0101: f_tab191 = 6'b000_101;   // M: -   ; S/U: R,X
      4'b0110: f_tab191 = 6'b000_011;   // M: -   ; S/U: R,W
      4'b0111: f_tab191 = 6'b000_111;   // M: -   ; S/U: R,W,X
      4'b1000: f_tab191 = 6'b000_000;   // 锁定：M -   ; S/U -
      4'b1001: f_tab191 = 6'b100_000;   // 锁定：M X   ; S/U -
      4'b1010: f_tab191 = 6'b100_100;   // 共享代码段：M X ; S/U X
      4'b1011: f_tab191 = 6'b101_100;   // 共享代码段：M R,X ; S/U X
      4'b1100: f_tab191 = 6'b001_000;   // 锁定只读：M R ; S/U -
      4'b1101: f_tab191 = 6'b101_000;   // 锁定：M R,X ; S/U -
      4'b1110: f_tab191 = 6'b011_000;   // 锁定：M R,W ; S/U -
      4'b1111: f_tab191 = 6'b001_001;   // 共享数据段：M R ; S/U R
      default: f_tab191 = 6'b000_000;
    endcase
  endfunction

  // 返回 {x,w,r}（与三端口 need 编码一致）；`prv` 为有效特权（MPRV 已在上层展开）
  function automatic logic [2:0] f_perm(input logic l,
                                        input logic [2:0] rwx,
                                        input logic [1:0] prv,
                                        input logic mml_en);
    logic r, w, x;
    logic [2:0] p;
    logic [5:0] t;
    r = rwx[0];
    w = rwx[1];
    x = rwx[2];
    p = 3'b000;
    if (mml_en) begin
      // 表 19.1 逐行（L=0 / L=1 全部 16 行都由字面量给）。
      t = f_tab191({l, r, w, x});
      p = (prv == PRV_M) ? t[5:3] : t[2:0];
    end else begin
      // 标准 PMP：L=0 不约束 M；其余按 R/W/X **逐位**（ISS `pmpPerm` 同口径，
      //   不做「W 需 R」的收敛 —— 该收敛会让 R0W1 的整行在 MML=0 也失效）。
      if ((prv == PRV_M) && !l) p = 3'b111;
      else                      p = {x, w, r};
    end
    return p;
  endfunction

  // 区间准入判定：`[pa_b, pa_b+nbytes)` 是否被允许。
  //   * 逐项按最低编号扫描；**第一个**与区间有交集的项定案（Sail `pmpCheck`）；
  //   * 区间整体落入该项 ⇒ 查权限；只落进一半（跨项边界）⇒ PartialMatch ⇒ 拒绝；
  //   * 全无交集 ⇒ 仅 M 态且 MMWP=0 放行。
  //   比较单位为 4 B 字（PMP 的最小区域是 4 KiB，见 GRAIN），并把末字节映射到
  //   它所在字，因此 `nbytes` 跨字/跨页都能判出部分命中。
  function automatic logic f_allowed_range(input logic [PA_W-1:0] pa_b,
                                           input logic [3:0]      nbytes,
                                           input logic [2:0]      need,
                                           input logic [1:0]      prv,
                                           input logic        mml_en,
                                           input logic        mmwp_en);
    logic          found, ok;
    logic [AW:0]   last_w;      // 末字节所在字（含进位位）
    logic [AW-1:0] first_w;
    logic [1:0]    extra_w;     // 末字节比首字节多出的字数（0/1/2）
    first_w = pa_b[PA_W-1:2];
    // 末字节的字号 = first_w + （末字节字内偏移 0..10）>>2
    extra_w = 2'((({2'b00, pa_b[1:0]} + nbytes) - 4'd1) >> 2);
    last_w  = {1'b0, first_w} + (AW+1)'(extra_w);
    found = 1'b0;
    ok    = 1'b0;
    for (int i = 0; i < ENTRIES; i++) begin
      if (!found) begin
        logic m_b, m_e;
        m_b = 1'b0;
        m_e = 1'b0;
        if (pmpcfg_q[i][4:3] == 2'b01) begin          // TOR
          logic [AW-1:0] lo, hi;
          // 粒度：TOR 上下界都按 G 位对齐（低 G 位不参与比较）
          lo = (i == 0) ? {AW{1'b0}}
                        : (f_addr_eff(pmpaddr_q[i-1], pmpcfg_q[i-1][4]) & ~GRAIN_ADDR_MASK);
          hi = f_addr_eff(pmpaddr_q[i], pmpcfg_q[i][4]) & ~GRAIN_ADDR_MASK;
          if (lo < hi) begin                          // 反序 ⇒ 该项不匹配任何地址
            m_b = (first_w >= lo) && (first_w < hi);
            m_e = !last_w[AW] && (last_w[AW-1:0] >= lo) && (last_w[AW-1:0] < hi);
          end
        end else if (pmpcfg_q[i][4:3] == 2'b11) begin // NAPOT
          logic [AW-1:0] masks, aeff;
          // 粒度：低 G-1 位读为 1 ⇒ 最小区域恰为 2^(G+2) 字节
          aeff  = f_addr_eff(pmpaddr_q[i], 1'b1);
          masks = aeff ^ (aeff + AW'(1));
          m_b = (((first_w ^ aeff) & ~masks) == {AW{1'b0}});
          m_e = !last_w[AW] &&
                (((last_w[AW-1:0] ^ aeff) & ~masks) == {AW{1'b0}});
        end
        // A=NA4(10) 不支持 → 不匹配
        if (m_b || m_e) begin
          found = 1'b1;
          ok    = m_b && m_e &&        // 只命中一半 ⇒ 跨项边界 ⇒ 拒绝
                  ((f_perm(pmpcfg_q[i][7], pmpcfg_q[i][2:0], prv, mml_en) & need) == need);
        end
      end
    end
    if (!found)
      ok = (prv == PRV_M) && !mmwp_en;
    return ok;
  endfunction

  // ======================================================================
  // 准入检查
  // ======================================================================
  always_comb begin
    // MPRV/MPP 只影响数据访问：取指的权限恒按当前特权（priv §3.1.6.1）；
    // PTE 走查读恒用 S 特权（Sail `read_pte` 固定 Supervisor）。
    eff_if_prv  = i_prv;
    eff_mem_prv = (i_mprv) ? i_mpp : i_prv;
    for (int l = 0; l < 2; l++) begin
      o_ld_deny[l] = i_ld_req[l] &&
                     !f_allowed_range(i_ld_pa[l], i_ld_nbytes[l], 3'b001,
                                      eff_mem_prv, mml, mmwp);
      o_st_deny[l] = i_st_req[l] &&
                     !f_allowed_range(i_st_pa[l], i_st_nbytes[l], 3'b010,
                                      eff_mem_prv, mml, mmwp);
    end
    o_if_deny = i_if_req &&
                !f_allowed_range(i_if_pa, i_if_nbytes, 3'b100, eff_if_prv, mml, mmwp);
    o_ptw_deny = i_ptw_req &&
                 !f_allowed_range(i_ptw_pa, 4'd8, 3'b001, PRV_S, mml, mmwp);
  end

  // ======================================================================
  // 写
  // ======================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mseccfg_q <= 3'b000;
      for (int i = 0; i < ENTRIES; i++) begin
        pmpcfg_q[i]  <= 8'd0;
        pmpaddr_q[i] <= '0;
      end
    end else if (wr_en) begin
      for (int w = 0; w < CFG_WORDS; w++) begin
        if (i_csr_addr == (CSR_PMPCFG0 + 12'(2*w))) begin
          for (int b = 0; b < 8; b++) begin
            if ((8*w + b) < ENTRIES) begin
              if (!f_cfg_locked(IDX_W'(8*w+b))) begin
                logic [7:0] nc;
                // WARL：bits[6:5] 保留 → 读回恒 0；A=NA4（G>=1 不可选）→ 收敛为 OFF。
                //   **不做** `R=0,W=1 → 清 XWR` 归一（见下条注释）。
                nc = i_csr_wdata[8*b+:8] & 8'h9F;
                // `R=0,W=1` 的归一**仅在 MML=0 时**保留（Sail `PMP_ClearPermissions`
                //   口径：ACT 的 37 个 PMP_* 例按此判定）；MML=1 时它是表 19.1 的
                //   合法行（如 1011「锁定共享代码段：M 可读可执行」），不得清掉，
                //   否则 `pmpcfg0` 读回 ≠ 写入且整行语义消失（m3_mmu_cov M 段）。
                //   实测（2026-11-26）：无条件不清 ⇒ ACT PMP_* 37 例回归 230→193。
                if (nc[1] && !nc[0] && !mseccfg_q[0]) nc[1:0] = 2'b00;   // MML=0 才归一
                if (nc[4:3] == 2'b10)          nc[4:3] = 2'b00;
                pmpcfg_q[8*w+b] <= nc;
              end
            end
          end
        end
      end
      for (int i = 0; i < ENTRIES; i++)
        if ((i_csr_addr == (CSR_PMPADDR0 + 12'(i))) && !f_addr_locked(IDX_W'(i)))
          pmpaddr_q[i] <= i_csr_wdata[AW-1:0];
      if (i_csr_addr == CSR_MSECCFG) begin
        // MML/MMWP 置 1 后粘滞；RLB 在有锁定项且自身为 0 时不可再置 1
        if (!mseccfg_q[0]) mseccfg_q[0] <= i_csr_wdata[0];
        if (!mseccfg_q[1]) mseccfg_q[1] <= i_csr_wdata[1];
        if (mseccfg_q[2])  mseccfg_q[2] <= i_csr_wdata[2];
        else if (!cfg_lock_any) mseccfg_q[2] <= i_csr_wdata[2];
      end
    end
  end

endmodule
