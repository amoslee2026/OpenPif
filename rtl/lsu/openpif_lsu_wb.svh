// =============================================================================
// openpif_lsu_wb.svh — 写回汇聚与 E1/E2 快口
//
// 本文件是 openpif_lsu.sv 的 **include 切片**（同模块内 `include，不新增模块/层次）：
//   parent 保留模块头、端口与参数；本段按语义内聚组织，逐字节搬移自原文件。
//
// 职责：nc 完成写回、M1 写回槽分配、E1 快口与 E2 提前写回（load-use 3→2）
// 时钟/复位：clk_i 单时钟；rst_n_i 异步置位/同步释放（本段时序块与 parent 一致）。
// 延迟：不改变任何流水拍位/组合路径；仅文件边界变化。
// @spec-ref spec/design/microarch/memory.md §4
// @agent-caution 每拍 2 个 wb 槽；FP load 走 `wb_is_fp_o`/`fp_ld_data_o` 单总线（I-8）
// =============================================================================
  // =====================================================================
  // nc 完成 -> 写回（经 ncwb 寄存器与 M1 写回共用 2 个 wb 槽）
  // =====================================================================
  logic ncwb_use0, ncwb_use1, nc_comp_ok, comp0_free, comp1_free;

  // F-2（par-perf 死锁根因，NcWbFix 定位）：ncwb 只能用**真正没有别的占主**的
  //   写回槽。原先只排 `m1_comp`，但 `wb_valid_o` 的占主集合还有 m1_exc / m1_st /
  //   基址回写（upd_use）与 slot_dead 屏蔽：同拍这些任一成立时 ncwb_use 仍为 1，
  //   wb_valid_o[slot] 却是 0（或 tag 是别人的）⇒ pipe 把 `ncwb_vld_q` 弹掉、
  //   chk 同拍把 LQ 标记完成，完成项被"消费"却没进 ROB/PRF，LQ 项永挂
  //   （par-perf head `ld s1,24(sp)` 的 NC 完成丢失现场）。这里把占主集合补齐，
  //   并加 ncwb 自身死代判据（不能让死代项占槽/被消费）。
  assign comp0_free = !m1_comp[0] && !m1_exc[0] && !m1_st[0] && !upd_use[0] &&
                      !slot_dead_m1[0];
  assign comp1_free = !m1_comp[1] && !m1_exc[1] && !m1_st[1] && !upd_use[1] &&
                      !slot_dead_m1[1];
  assign nc_comp_ok = (comp0_free || comp1_free) && !wb_dead_tag_i[ncwb_tag_q];
  // I-98：保持项的属主（LQ 槽 + rob_tag）必须仍是它自己才能播出。槽被 flush 后
  //   立即被新一代复用时 `vld` 仍为 1，只有 tag 比较能识别"这是旧代的迟到完成"。
  assign ncwb_owner_ok = lq_own_chk_ok[2];
  assign ncwb_use0  = ncwb_vld_q && !ncwb_kill_q && ncwb_owner_ok &&
                      nc_comp_ok && !m1_wb[0] && comp0_free;
  assign ncwb_use1  = ncwb_vld_q && !ncwb_kill_q && ncwb_owner_ok &&
                      nc_comp_ok && !ncwb_use0 && !m1_wb[1] && comp1_free;

  // ---- plain NC store 的完成项（写响应之后）-------------------------------
  //   NC store 不再在 M1 完成：写请求在它成为 ROB 头时发出（SQ 的 head-NC
  //   drain 口），写完响应回来才在这里给 ROB 一个完成项 ⇒ 总线错误可以**在退休
  //   之前**变成精确 access fault（cause 7）。两项只在写到 AXI 应答后产生，
  //   因此每拍至多一条（NC 串行），一个保持项足够。
  assign ncs_use0 = ncs_v_q && !wb_dead_tag_i[ncs_tag_q] &&
                    !m1_comp[0] && !m1_exc[0] && !m1_st[0] && !upd_use[0] &&
                    !m1_wb[0] && !ncwb_use0 && !slot_dead_m1[0];
  assign ncs_use1 = ncs_v_q && !wb_dead_tag_i[ncs_tag_q] && !ncs_use0 &&
                    !m1_comp[1] && !m1_exc[1] && !m1_st[1] && !upd_use[1] &&
                    !m1_wb[1] && !ncwb_use1 && !slot_dead_m1[1];
  // I-110：本拍播出的是"成对 load 的低半"⇒ 写 preg1 照常，但**不完成 LQ**；
  //   改为置 `pair_hi_q` 并用第 3 个重发口再走一遍高半（nc 通路的高半也是 nc）。
  //   总线错误的完成项直接结束整个 ROB 项（cause 5），不再重发高半。
  assign pair_nc_lo = (ncwb_use0 || ncwb_use1) && ncwb_pair_q && !ncwb_err_q;

  // M1 完成项的候选：拿到数据的 load/AMO（m1_wb），或判定异常的那拍（m1_exc）。
  // 异常项不写 PRF（数据无意义），但必须带自己的 tag 完成一次，否则 ROB 头永不
  // 完成，精确异常永远提交不了。
  // 只覆盖 load/AMO：store 的完成项（含 store 异常）需要 wb_arb 的 `wb_store_i`
  // 区分"纯 store 总线"，本 wave 的 LSU→WB 接口还没有该标志，故 store 侧留给
  // 后续的 store 完成通路（见缺陷报告），不能在这里半途补。
  // store 的完成拍：地址/数据/异常都已在 M1 判定（声明在文件前段）
  assign m1_exc[0] = m1_vld[0] && (op_m1[0].fault || m1_bus_err[0]);
  assign m1_exc[1] = m1_vld[1] && (op_m1[1].fault || m1_bus_err[1]);
  // store 不写 PRF（dst_preg=0），但必须在 M1 给 ROB 一个完成项：否则 ROB 头卡在
  // 第一条 store 上永远不退休。真正的存储写入仍由 SQ 退休后 drain 完成。
  // **NC store 例外**：它的完成项要等 AXI 写响应（`ncs_*`），这样 SLVERR/DECERR
  // 才能在退休前变成精确 access fault（cause 7）；可缓存 store 仍在 M1 完成。
  // CustMemIdx 的基址回写（`upd_en`）依赖 M1 的 `m1_upd_latch` 发第二个完成项，
  // 这类 NC store 保留 M1 完成（不追求总线错误的退休前精确性，见 decl 的 sq_upd_q）。
  // AMO 的完成项是它自己的 read-old 写回（amo_rd 拍），SC 的完成项是成功标志写回；
  // 二者都不能在这里再补一个"store 完成"，否则同一 ROB 项会有两个完成点（AMO 的
  // 结果甚至可能在 PRF 写入前就被退休）。
  assign m1_st[0]  = m1_vld[0] && op_m1[0].is_store &&
                     (!op_m1[0].nc || op_m1[0].upd_en) &&
                     (op_m1[0].amo_op == AMO_NONE) && !op_m1[0].is_sc;
  assign m1_st[1]  = m1_vld[1] && op_m1[1].is_store &&
                     (!op_m1[1].nc || op_m1[1].upd_en) &&
                     (op_m1[1].amo_op == AMO_NONE) && !op_m1[1].is_sc;

  // 死槽兜底（与 M1 主体的门控叠加，防御性）：LQ 槽已无效 = 该 load 已被 flush、
  //   ROB 项已不存在 ⇒ 它的完成/写回/异常一律不得送出。`slot_dead_m1` 只对
  //   load（!amo_rd）可能为 1，store/AMO/nc 侧不受影响。
  // I-98：再加一道**代**判据 `wb_dead_tag_i[tag]`（core_top 的 `wb_dead_tag_q`，
  //   flush 时对该 tag 及其所有年轻项置位、rename 重分配时清位）。`slot_dead` 只比
  //   LQ 槽索引，槽被新一代复用时看不出"这是死代的迟到完成"；本判据按 rob_tag 的
  //   代直接屏蔽，且对 ncwb 保持寄存器路径同样生效（I-98 实测主通道）。
  //   ncwb 的项被屏蔽后由下面的 `ncwb_vld_q` 复位逻辑丢弃，避免占住 nc_gate。
  assign wb_dead_now[0] = wb_dead_tag_i[wb_tag_o[0]];
  assign wb_dead_now[1] = wb_dead_tag_i[wb_tag_o[1]];
  // I-131：基址回写项占槽时优先于 ncwb，并且**不受** `slot_dead_m1` 影响（它属于
  //   自己的 tag，死代判据走 `wb_dead_now`，见下面 `upd_use` 的构造）。
  assign wb_valid_o[0] = (m1_wb[0] | m1_exc[0] | m1_st[0] | upd_use[0] | ncwb_use0 |
                          ncs_use0) &&
                         (!slot_dead_m1[0] || upd_use[0]) && !wb_dead_now[0];
  assign wb_valid_o[1] = (m1_wb[1] | m1_exc[1] | m1_st[1] | upd_use[1] | ncwb_use1 |
                          ncs_use1) &&
                         (!slot_dead_m1[1] || upd_use[1]) && !wb_dead_now[1];
  assign wb_tag_o[0]   = upd_use[0] ? upd_tag_q :
                         ((m1_wb[0] | m1_exc[0] | m1_st[0]) ? op_m1[0].rob_tag :
                          (ncs_use0 ? ncs_tag_q : ncwb_tag_q));
  assign wb_tag_o[1]   = upd_use[1] ? upd_tag_q :
                         ((m1_wb[1] | m1_exc[1] | m1_st[1]) ? op_m1[1].rob_tag :
                          (ncs_use1 ? ncs_tag_q : ncwb_tag_q));
  // 纯 store 完成项：wb_arb 用它把该 lane 挡在 PRF 之外（仍进 ROB）
  // 只有"没有 PRF 结果的 store 完成"才置位：SC 带成功标志写回、AMO 走 amo_rd
  // （基址回写项是**寄存器写**，恒 0）。带总线错误的 load 完成项也按"无数据"
  //   处理（dst_preg=0），但走 int lane；FP 错误完成项同理不碰 FP PRF。
  assign wb_is_store_o[0] = (m1_st[0] && !m1_wb[0] && !upd_use[0]) || ncs_use0 ||
                            (ncwb_use0 && ncwb_err_q);
  assign wb_is_store_o[1] = (m1_st[1] && !m1_wb[1] && !upd_use[1]) || ncs_use1 ||
                            (ncwb_use1 && ncwb_err_q);
  assign wb_data_o[0]  = upd_use[0] ? 64'(upd_val_q)
                       : (m1_wb[0] ? m1_data[0] : (ncs_use0 ? 64'd0 : ncwb_data_q));
  assign wb_data_o[1]  = upd_use[1] ? 64'(upd_val_q)
                       : (m1_wb[1] ? m1_data[1] : (ncs_use1 ? 64'd0 : ncwb_data_q));
  // FP load 写回标志（M1 或 ncwb 保持寄存器）与单总线结果：`fp_ld_data_o` 与对应
  // 写回槽的 `wb_data_o` 同值，供 wb_arb 直接路由到 fw0/fw1（模块头 I-8）
  assign wb_dst_preg_o[0] = upd_use[0] ? upd_preg_q
                        : (m1_wb[0] ? op_m1[0].dst_preg
                                    : ((m1_exc[0] | m1_st[0] | ncs_use0 | 
                                        (ncwb_use0 && ncwb_err_q)) ? '0 : ncwb_dst_preg_q));
  assign wb_dst_preg_o[1] = upd_use[1] ? upd_preg_q
                        : (m1_wb[1] ? op_m1[1].dst_preg
                                    : ((m1_exc[1] | m1_st[1] | ncs_use1 |
                                        (ncwb_use1 && ncwb_err_q)) ? '0 : ncwb_dst_preg_q));
  assign wb_is_fp_o[0] = !upd_use[0] && !(ncwb_use0 && ncwb_err_q) &&
                         ((m1_wb[0] && op_m1[0].is_fp) | (ncwb_use0 && ncwb_fp_q));
  assign wb_is_fp_o[1] = !upd_use[1] && !(ncwb_use1 && ncwb_err_q) &&
                         ((m1_wb[1] && op_m1[1].is_fp) | (ncwb_use1 && ncwb_fp_q));
  assign fp_ld_data_o  = wb_is_fp_o[0] ? wb_data_o[0] : wb_data_o[1];

  // ---- 完成项异常汇总（M1 本地异常 + 总线 access fault）-------------------
  //   `exc_valid_o[k]` 与 `wb_valid_o[k]` 同 lane：core_top 把它写进该 lane 的
  //   `wb_pkt_t.exception`，ROB 在退休时按 cause/tval 精确陷入。
  //   来源：
  //     * M1 本地异常（misalign / TLB / PMP / NC-block）——原因已在 m1_exc_cause；
  //     * AMO/SC 的 nc 总线错误（`m1_bus_err`，cause 7）；
  //     * nc load 的总线错误（`ncwb_*`，cause 5）；
  //     * plain NC store 的总线错误（`ncs_*`，cause 7）。
  //   三者的 mtval 都是**访问 VA**（R3S1 表 5.2 / I-249 口径）。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      automatic logic       m1f = m1_vld[l] && op_m1[l].fault;
      automatic logic       nwe = (l == 0) ? (ncwb_use0 && ncwb_err_q)
                                           : (ncwb_use1 && ncwb_err_q);
      automatic logic       nse = (l == 0) ? (ncs_use0 && ncs_err_q)
                                           : (ncs_use1 && ncs_err_q);
      automatic logic [VA_W-1:0] tv;
      exc_valid_o[l] = m1f || m1_bus_err[l] || nwe || nse;
      if (m1_bus_err[l]) begin
        exc_cause_o[l] = 5'(EXC_STORE_ACCESS);
        tv             = nc_atom_va_q;
      end else if (m1f) begin
        exc_cause_o[l] = m1_exc_cause[l];
        tv             = op_m1[l].exc_tval;
      end else if (nwe) begin
        exc_cause_o[l] = 5'(EXC_LOAD_ACCESS);
        tv             = ncwb_va_q;
      end else if (nse) begin
        exc_cause_o[l] = 5'(EXC_STORE_ACCESS);
        tv             = ncs_va_q;
      end else begin
        exc_cause_o[l] = 5'(EXC_NONE);
        tv             = op_m1[l].exc_tval;
      end
      exc_tval_o[l] = tv;
      // 只有非 canonical VA（cause 13/15）带精确高位；其余异常按 P3 口径符号扩展
      exc_tval_hi_o[l] = m1f ? (canon_m1[l] ? canon_hi_m1[l]
                                            : {(64-VA_W){op_m1[l].exc_tval[VA_W-1]}})
                             : {(64-VA_W){tv[VA_W-1]}};
    end
  end

  // ---- E1 快口（L1D 命中延迟 2 拍）：整条链再提前一拍 ----------------------
  //   与上面的 M1 口（3 拍档）**并联**：`ld_rsp_*`/M1 完成路径一字不改，
  //   本口只把"本拍已经确定的最终值"提前交给下面 `e2wb_*` 的同拍唤醒/前递。
  //   判据与 M1 口逐条对应（普通整数 load / L1D 命中 / 非转发 / 非两拍形态 /
  //   非 nc / 死槽死代 / flush 当拍），只是把 `m1_*` 换成 `e1_*`：
  //     * `slot_dead_e1`（LQ 槽无效）、`fl_kill_e1`（flush 当拍）、
  //       `wb_dead_tag_i[...]`（死代）三条都在 LSU 侧，语义与 M1 完全相同；
  //     * `fwd_hit_e1`/`fwd_rpl_e1` 与 M1 的 `fwd_*_m1` 同源（后者就是前者的
  //       寄存），故"排除转发命中/需重放"的口径两档一致；
  //     * `i172_guard`：护栏期内 load 在 M1 会重发（不进完成），快口也须让路；
  //     * 跨 16 B 窗口的 load 在 E1 还没有高半（`ld_e1_valid_o` 已按 xwin 门控）。
  //   **store 转发命中（`fwd_hit_e1`）也走快口**：转发 CAM 是 E1 的组合逻辑，
  //   命中的 load 的最终值此刻已在 `fwd_data_e1o` 上（与 M1 的 `fwd_data_m1`
  //   同源、逐位相同，见 M1 的 `lsu_load_align({192'd0, fwd_data_m1}, 4'd0, …)`），
  //   不需要 L1D 数据 ⇒ 不受 `ld_e1_v/hit` 门控。`fwd_rpl_e1`（需重放，数据还没
  //   凑齐或程序序未定）仍然排除，与 M1 的 `fwd_rpl_m1 → fwd_hit_m1` 优先级一致
  //   （st_fwd 里 `replay_o` 本身就以 `!hit_vld` 为前提，二者互斥）。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      // F-2 回归（E1 快口 L1D 源恢复，无门控）：
      //   `94ea6cc93` 曾把 L1D 源（`ld_e1_*`，B 级数据）整块关断（实测 par-ver 上
      //   同一条 load 的 E1 给 0x45、下一拍 M1 给 0x3c），代价是所有 L1D 命中的
      //   load-use 都退回 3 拍档 ⇒ xpack +79,763 拍（约 +5.7%）。
      //   真因**不在** B 级数据本身，而在 B 级与 C 级的两处同字旁路不同源：B 级用
      //   **上一拍**的写、C 级用**本拍**的写（详见 `openpif_l1d_data.svh` 的
      //   `b_dat_ecc_m` 注释）。那条已按"C 级同一表达式"改写 ⇒
      //   `b_dat_ecc_m(N) ≡ dat_rd_corr_m[0](N+1)`，E1 播值与 M1 逐位相同，故
      //   L1D 源**照常发**（不再需要任何"同字在飞就关断"的门控）。
      //   `e1_fast_data` 与 M1 的一致性由下面的 SIM 断言逐拍钉死。
      //   【历史约束（2026-12-03，X 判定 2b0b3d788）】lane1 NC 重发
      //   （`m1_nc_rpl_nt` → `lq_rset_nowait`）与 ncwb 占主修复
      //   （`comp{0,1}_free` 补齐 m1_exc/m1_st/upd_use/slot_dead）是 **load 完成
      //   通路**的修复，与 E1 源开关无关也必须保持在树里：当年"关断 E1 源"的树
      //   缺了它们会让某条 load 的完成丢失，sha-ver 在 31.4M 死锁（LQ 项 vld=1
      //   cmp=0 rpp=0 rpw=0 持续 >1024 拍，retire 冻结）。本 wave 起 E1 源恒开、
      //   不再有关断分支；这三条修复的回退仍须先复跑 sha-ver（plan/ongoing/no_revert.tsv）。
      e1_fast_v[l] = e1_vld[l] && !fl_kill_e1[l] && !slot_dead_e1[l] &&
                     !wb_dead_tag_i[op_e1[l].rob_tag] && !i172_guard &&
                     op_e1[l].is_load && !op_e1[l].fault && !op_e1[l].is_fp &&
                     !op_e1[l].amo_rd && !op_e1[l].is_store && !op_e1[l].nc &&
                     !op_e1[l].cross4k && !op_e1[l].is_pair &&
                     (op_e1[l].dst_preg != '0) &&
                     ((fwd_hit_e1[l] && !fwd_rpl_e1[l]) ||
                      (!fwd_rpl_e1[l] && ld_e1_v[l] && ld_e1_hit[l]));
      e1_fast_data[l] = (fwd_hit_e1[l] && !fwd_rpl_e1[l])
                        ? lsu_load_align({192'd0, fwd_data_e1o[l]}, 4'd0,
                                         op_e1[l].nbytes, op_e1[l].uns)
                        : lsu_load_align(ld_e1_win[l], ld_e1_off[l], ld_e1_nbytes[l],
                                         op_e1[l].uns);
    end
  end

  // ---- E2 提前写回（load-use 3→2）：M1 拍给出可直接消费的整数 load 结果 ------
  //   判据 = **普通 L1D 命中且本拍已出数**这一条路径本身（与 M1 主体里
  //   `fwd_hit_m1 → ld_rsp_hit → miss` 的优先级链同源）：
  //     * `m1_wb` 已保证"本拍拿到了最终数据"，`ld_rsp_v && ld_rsp_hit` 进一步
  //       排除 miss 与 2 bit ECC 错（L1D 的 hit_o 已扣掉 unc）；
  //     * `cross4k` / `is_pair` 是两拍形态（另一拍还没读到，数据不完整）；
  //     * `fwd_hit_m1` 的 store 转发命中本拍虽已有数，但转发 CAM 的时序链更长，
  //       ticket 明确排除（仍走原 3 拍）；
  //     * nc / FP / AMO / SC 不在本口（nc 走 ncwb，FP 走 fw0/fw1，AMO 结果语义不同）。
  //   另加与 `wb_valid_o` 相同的死槽/死代门控；`fl_kill_m1`（flush 当拍）也要加，
  //   否则被 squash 的项会在本拍把消费者提前唤醒（w5 通路靠 FIFO 的 push 门控
  //   与 `wb_dead_tag_q` 兜住，本口没有那两级）。
  //   L1D_FASTHIT=1 时同一个口在 E1 拍还会再播一次（`e1_fast_v`，更早一拍）；
  //   两拍播同值对唤醒/前递都是幂等的，M1 那份保留 ⇒ 时序紧张的路径仍有兜底。
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      e2wb_valid_o[l] = e1_fast_v[l] ||
                        (m1_vld[l] && m1_wb[l] && !slot_dead_m1[l] && !wb_dead_now[l] &&
                         !fl_kill_m1[l] &&
                         op_m1[l].is_load && !op_m1[l].is_fp && !op_m1[l].amo_rd &&
                         !op_m1[l].is_store && !op_m1[l].nc &&
                         !op_m1[l].cross4k && !op_m1[l].is_pair &&
                         !fwd_hit_m1[l] && ld_rsp_v[l] && ld_rsp_hit[l] &&
                         (op_m1[l].dst_preg != '0));
      e2wb_tag_o[l]      = e1_fast_v[l] ? op_e1[l].rob_tag : op_m1[l].rob_tag;
      e2wb_data_o[l]     = e1_fast_v[l] ? e1_fast_data[l] : m1_data[l];
      e2wb_dst_preg_o[l] = e1_fast_v[l] ? op_e1[l].dst_preg : op_m1[l].dst_preg;
    end
  end

`ifndef SYNTHESIS
  // F-2 可失败断言：E1 快口广播的数据必须与**同一 op 下一拍 M1** 的数据逐位相同
  // （load-use 快口只是提前一拍，不得换值）。L1D 源已按"C 级同一表达式"取旁路
  // （`b_dat_ecc_m ≡ dat_rd_corr_m[0]` 下一拍），这条仍是唯一判据：任何再分叉
  // （fwd 源或阵列侧）都会在第一条 load 上直接打停。
  logic [ROB_W-1:0] e1f_tag_q [1:0];
  logic [63:0]      e1f_data_q[1:0];
  logic             e1f_v_q   [1:0];
  logic [PREG_W-1:0] e1f_preg_q[1:0];
  logic [PA_W-1:0]   e1f_pa_q  [1:0];
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      for (int l = 0; l < LANES; l++) begin
        e1f_v_q[l] <= 1'b0; e1f_tag_q[l] <= '0; e1f_data_q[l] <= '0;
        e1f_preg_q[l] <= '0;
      end
    end else begin
      for (int l = 0; l < LANES; l++) begin
        e1f_v_q[l]    <= e1_fast_v[l];
        e1f_tag_q[l]  <= op_e1[l].rob_tag;
        e1f_data_q[l] <= e1_fast_data[l];
        e1f_preg_q[l] <= op_e1[l].dst_preg;
        e1f_pa_q[l]   <= op_e1[l].pa;
      end
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_n_i) begin
      for (int l = 0; l < LANES; l++) begin
        // 同一 ROB 项可能有**两个完成项**（成对 load `th.ldd` 的两遍共享 rob_tag，
        //   目的 preg 不同），也可能被基址回写项占用写回口 ⇒ 只比 tag 会误报。
        //   判据必须同时比"这条 load 自己的目的 preg"（`op_m1` 的 dst_preg），
        //   与 TB 侧 `e1f_preg_q`/`wb_dst_preg_o` 的口径一致。
        // 同一 ROB 项可能有**两遍**（跨页 x4k 拆分 / 成对 load），两遍共享
        //   tag+preg 但地址不同 ⇒ 只比 tag/preg 会把"第 1 遍的 E1"与"第 2 遍的
        //   M1"错配成一次分叉。判据必须再钉住**同一次访问**：pa 相同。
        if (e1f_v_q[l] && m1_vld[l] && (op_m1[l].rob_tag == e1f_tag_q[l]) &&
            m1_wb[l] && !slot_dead_m1[l] &&
            (op_m1[l].dst_preg == e1f_preg_q[l]) &&
            (op_m1[l].pa == e1f_pa_q[l]) &&
            (m1_data[l] != e1f_data_q[l]))
          $error("lsu: E1 fast broadcast data diverges from M1 (tag=%0d preg=%0d e1=%h m1=%h) - load-use fast path changed the value",
                 e1f_tag_q[l], e1f_preg_q[l], e1f_data_q[l], m1_data[l]);
      end
    end
  end
`endif


`ifndef SYNTHESIS
  // ---------------------------------------------------------------
  // SUM/T25 诊断：DTLB 已判出的 page/access fault 必须在 M1 形成异常。
  // 候选 `cand[l].fault` 置位后若 64 拍内没有同 tag 的 `m1_exc`，即判为异常丢失
  // （典型：翻译在途期间 lane 撤销，响应无人接收，store 以“成功”路径继续）。
  // 默认开启；只打印，不改变功能。
  // ---------------------------------------------------------------
  logic [1:0]      pflt_v_q;
  logic [1:0][7:0] pflt_tag_q;
  logic [1:0][5:0] pflt_age_q;
  logic [1:0][VA_W-1:0] pflt_va_q;
  logic [1:0][4:0]      pflt_cause_q;
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      pflt_v_q   <= '0;
      pflt_tag_q <= '0;
      pflt_age_q <= '0;
      pflt_va_q  <= '0;
      pflt_cause_q <= '0;
    end else begin
      for (int l = 0; l < 2; l++) begin
        if (flush_valid_i && lsu_tag_younger(pflt_tag_q[l], flush_tag_i)) begin
          pflt_v_q[l] <= 1'b0;            // 仅当冲刷点比待定项更老才作废；更年轻的分支冲刷不得掩盖
        end else if (pflt_v_q[l] && m1_exc[l] && (op_m1[l].rob_tag == pflt_tag_q[l])) begin
          pflt_v_q[l] <= 1'b0;
        end else if (pflt_v_q[l]) begin
          if (pflt_age_q[l] == 6'd63) begin
            $display("[LSU-ASSERT] fault lost: tag=%0d va=0x%0h cause=%0d",
                     pflt_tag_q[l], pflt_va_q[l], pflt_cause_q[l]);
            pflt_v_q[l] <= 1'b0;
          end else begin
            pflt_age_q[l] <= pflt_age_q[l] + 6'd1;
          end
        end else if ($test$plusargs("lsu_fault_dbg") &&
                     issue_valid_i[l] && cand[l].fault &&
                     (tlb_fault[l] != MMU_OK)) begin
          pflt_v_q[l]   <= 1'b1;
          pflt_tag_q[l] <= issue_uop_i[l].rob_tag;
          pflt_age_q[l] <= '0;
          pflt_va_q[l]  <= agu_va[l];
          pflt_cause_q[l] <= tlb_cause[l];
        end
      end
    end
  end
`endif
