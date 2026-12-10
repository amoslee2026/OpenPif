#!/usr/bin/env python3
"""arch_predictor_replay.py — 用 [condprobe] 分支 trace 离线重放预测器架构（方向 D）。

用法
  python3 utils/arch_predictor_replay.py logs/perf/rtl/latest/conddrop.raw \
      --json logs/perf/rtl/latest/arch_pred_replay.json \
      --jsonl logs/perf/rtl/latest/branchtrace.jsonl --md --oracle

输入（SIM-only 探针产物，`verification/tb/core/tb_openpif_core.sv` 的 `[condprobe]`）
  每行一个 unique E1 条件分支实例：
    cycle pc pred act prov alt pctr actr pu t0 foldall off mvalid cold

判据（核心）
  分支级最终 `pred_taken` 不是 TAGE 方向本身，而是"TAGE 方向 + 投递层（uBTB/FTB 槽）"。
  实测：pred≠tage_dir 的实例有 80,536（14.4%）。把投递层抽象成**观测到的覆盖掩码**
    ovr = +1 若 pred=1,tage=0（force-taken）；-1 若 pred=0,tage=1（force-nt）；0 否则
  则对**任何**新方向预测器 d： `final(d) = ovr>0 ? 1 : (ovr<0 ? 0 : d)`。
  d=tage_dir 时逐实例重建 pred（本脚本断言其等于实测 pred）⇒ 该反事实模型与现网同构。
  于是 `cond_dir(d) = 38,251 [强制覆盖且错，架构无关的地板] + err_none(d)`，
  err_none = 未覆盖实例里方向错的条数（基线 37,943）。
  通过 −25% 判据（cond_dir ≤ 57,145）⇔ err_none ≤ 18,894（= 基线的一半）。

  其它全部离线：`tage_dir` 由 prov/prov_ctr/prov_u/t0_ctr 精确重建（同 `tage.sv`）；
  GHR 按 `openpif_hist.sv` 语义用实际方向重建（`ghr_at`），并用 RTL `bpu_fold10`
  对 trace 记录的 fold 逐实例对账（`ghr_reconstruction`）。
"""
import argparse
import json
import os
import sys
from collections import defaultdict

MASK64 = (1 << 64) - 1


def mix(a):
    a &= MASK64
    a ^= a >> 33
    a = (a * 0xFF51AFD7ED558CCD) & MASK64
    a ^= a >> 33
    a = (a * 0xC4CEB9FE1A85EC53) & MASK64
    a ^= a >> 33
    return a


def fold10(ghr, ln):
    acc = 0
    for i in range(ln):
        acc ^= ((ghr >> i) & 1) << (i % 10)
    return acc


def tage_dir(prov, pctr, pu, t0):
    if prov == 0 or (pu == 0 and pctr in (3, 4) and t0 >= 2):
        return 1 if t0 >= 2 else 0
    return 1 if pctr >= 4 else 0


def decider(prov, pctr, pu, t0):
    if prov == 0:
        return "T0"
    if pu == 0 and pctr in (3, 4) and t0 >= 2:
        return "T0W"
    return "T%d" % prov


class Rows:
    def __init__(self, path):
        raw = []
        with open(path) as f:
            for ln in f:
                p = ln.split()
                if len(p) != 14:
                    continue
                raw.append(tuple(int(x) for x in p))
        raw.sort(key=lambda r: r[0])
        self.n = len(raw)
        c = list(zip(*raw))
        (self.cyc, self.pc, self.pred, self.act, self.prov, self.alt,
         self.pctr, self.actr, self.pu, self.t0, self.foldall, self.off,
         self.mvalid, self.cold) = [list(x) for x in c]
        self.td = [tage_dir(a, b, cc, d) for a, b, cc, d in
                   zip(self.prov, self.pctr, self.pu, self.t0)]
        # 覆盖掩码（观测的投递层）
        self.ovr = [0] * self.n
        for i in range(self.n):
            if self.pred[i] != self.td[i]:
                self.ovr[i] = 1 if self.pred[i] else -1
        self.none_idx = [i for i in range(self.n) if self.ovr[i] == 0]
        # GHR 重建（arch = 实际方向；spec = 已交付 pred 方向，仅作对账）
        ghr_a = ghr_s = 0
        self.ghr_at = [0] * self.n
        self.ghrs_at = [0] * self.n
        for i in range(self.n):
            self.ghr_at[i] = ghr_a
            self.ghrs_at[i] = ghr_s
            ghr_a = ((ghr_a << 1) | self.act[i]) & MASK64
            ghr_s = ((ghr_s << 1) | self.pred[i]) & MASK64
        # 每 PC 局部历史（10 位，实际方向）
        lh = defaultdict(int)
        self.lh_at = [0] * self.n
        for i in range(self.n):
            self.lh_at[i] = lh[self.pc[i]]
            lh[self.pc[i]] = ((lh[self.pc[i]] << 1) | self.act[i]) & 0x3FF
        # 路径历史
        path = 0
        self.path_at = [0] * self.n
        for i in range(self.n):
            self.path_at[i] = path
            path = ((mix(self.pc[i]) << 3) | path) & MASK64
        self.pcs = sorted(set(self.pc))


# ===========================================================================
def score(rows, preds):
    """统一打分：方向错、最终 cond_dir（投递覆盖语义）、与基线矩阵。"""
    r = rows
    dir_err = 0
    final_err = 0
    err_none = 0
    fixed = broken = 0
    bad_dec = defaultdict(int)
    for i in range(r.n):
        a = r.act[i]
        d = preds[i]
        if d != a:
            dir_err += 1
            bad_dec[decider(r.prov[i], r.pctr[i], r.pu[i], r.t0[i])] += 1
        f = 1 if r.ovr[i] > 0 else (0 if r.ovr[i] < 0 else d)
        if f != a:
            final_err += 1
            if r.pred[i] == a:
                broken += 1
        elif r.pred[i] != a:
            fixed += 1
        if r.ovr[i] == 0 and d != a:
            err_none += 1
    return {"dir_err": dir_err, "final_cond_dir": final_err,
            "err_none": err_none, "fixed_vs_baseline": fixed,
            "broken_vs_baseline": broken,
            "err_by_decider": dict(bad_dec)}


# ===========================================================================
# 候选 1：TAGE + 统计校正器（SC）
# ===========================================================================
class ScCorrector:
    def __init__(self, rows, n=8192, h1=16, h2=48, theta=12, hard=32,
                 own=False, lh_tap=True, rnd=None):
        self.r = rows
        self.N = n
        self.m = n - 1
        self.h1, self.h2 = h1, h2
        self.theta, self.hard, self.own = theta, hard, own
        self.lh_tap = lh_tap
        self.w0 = bytearray(1024)
        self.w1 = bytearray(n)
        self.w2 = bytearray(n)
        self.off = 128

    def idx(self, i):
        r = self.r
        pc = r.pc[i]
        g = r.ghr_at[i]
        lh = (r.lh_at[i] & 0xF) if self.lh_tap else 0
        i1 = mix(pc ^ (g & ((1 << self.h1) - 1)) ^ (lh << 20)) & self.m
        gg = (g >> self.h1) & ((1 << min(self.h2, 64 - self.h1)) - 1)
        i2 = mix((pc * 0x9E3779B1) ^ (gg * 0x2545F491) ^
                 ((r.path_at[i] & 0xFF) << 40) ^ (lh << 30)) & self.m
        return i1, i2, pc & 1023

    def run(self):
        r = self.r
        w0, w1, w2, off = self.w0, self.w1, self.w2, self.off
        preds = bytearray(r.n)
        for i in range(r.n):
            i1, i2, b = self.idx(i)
            s = (w0[b] - off) + (w1[i1] - off) + (w2[i2] - off)
            if self.own:
                p = 1 if s >= 0 else 0
            else:
                td = r.td[i]
                conf = (r.prov[i] != 0 and abs(r.pctr[i] - 4) >= 2)
                if conf and abs(s) < self.hard:
                    p = td
                elif abs(s) >= 2:
                    p = 1 if s >= 0 else 0
                else:
                    p = td
            preds[i] = p
            act = r.act[i]
            if p != act or abs(s) < self.theta:
                d = 1 if act else -1
                v = w0[b] + d
                w0[b] = 0 if v < 0 else (255 if v > 255 else v)
                v = w1[i1] + d
                w1[i1] = 0 if v < 0 else (255 if v > 255 else v)
                v = w2[i2] + d
                w2[i2] = 0 if v < 0 else (255 if v > 255 else v)
        out = score(r, preds)
        out["table_bits"] = 1024 * 8 + 2 * self.N * 8
        out["_preds"] = preds
        return out


# ===========================================================================
# 候选 2：双预测器 L1（短历史）+ L2（长历史），取第一个 confident
# ===========================================================================
class DualPredictor:
    def __init__(self, rows, n1=8192, n2=8192, h1=10, h2=48, conf=2,
                 tage_fallback=False, alloc=True):
        self.r = rows
        self.n1, self.n2 = n1, n2
        self.m1, self.m2 = n1 - 1, n2 - 1
        self.h1, self.h2 = h1, h2
        self.conf = conf
        self.tage_fallback = tage_fallback
        self.alloc = alloc
        self.t1 = [0] * n1
        self.t2 = [0] * n2
        self.v1 = bytearray(n1)
        self.v2 = bytearray(n2)

    def keys(self, i):
        r = self.r
        pc = r.pc[i]
        g = r.ghr_at[i]
        lh = r.lh_at[i]
        f1 = g & ((1 << self.h1) - 1)
        f2 = g & ((1 << self.h2) - 1) if self.h2 < 64 else g
        i1 = mix(pc ^ f1 ^ (lh << 13)) & self.m1
        tag1 = (mix((pc >> 6) ^ (f1 << 7) ^ lh) >> 40) & 0xFF
        i2 = mix((pc >> 4) ^ (f2 * 0x2545F491) ^ ((lh & 0x3F) << 40)) & self.m2
        tag2 = (mix((pc >> 10) ^ (f2 << 11) ^ lh) >> 39) & 0x3FF
        return i1, tag1, i2, tag2

    def run(self):
        r = self.r
        t1, t2, v1, v2 = self.t1, self.t2, self.v1, self.v2
        preds = bytearray(r.n)
        for i in range(r.n):
            i1, tag1, i2, tag2 = self.keys(i)
            e1, e2 = t1[i1], t2[i2]
            h1 = v1[i1] and (e1 >> 4) == tag1
            h2 = v2[i2] and (e2 >> 4) == tag2
            c1 = (e1 >> 1) & 7 if h1 else 0
            c2 = (e2 >> 1) & 7 if h2 else 0
            if h1 and abs(c1 - 4) >= self.conf:
                p = 1 if c1 >= 4 else 0
            elif h2 and abs(c2 - 4) >= self.conf:
                p = 1 if c2 >= 4 else 0
            elif h2:
                p = 1 if c2 >= 4 else 0
            elif h1:
                p = 1 if c1 >= 4 else 0
            elif self.tage_fallback:
                p = r.td[i]
            else:
                p = 0
            preds[i] = p
            act = r.act[i]
            if h1:
                t1[i1] = self._upd(e1, tag1, act)
            if h2:
                t2[i2] = self._upd(e2, tag2, act)
            if self.alloc and p != act:
                if not h1:
                    v1[i1] = 1
                    t1[i1] = (tag1 << 4) | ((5 if act else 2) << 1)
                if not h2:
                    v2[i2] = 1
                    t2[i2] = (tag2 << 4) | ((5 if act else 2) << 1)
        out = score(r, preds)
        out["table_bits"] = self.n1 * 13 + self.n2 * 15
        out["_preds"] = preds
        return out

    @staticmethod
    def _upd(e, tag, act):
        c = (e >> 1) & 7
        c = min(7, c + 1) if act else max(0, c - 1)
        return (tag << 4) | (c << 1) | (e & 1)


# ===========================================================================
# 候选 3：hashed perceptron
# ===========================================================================
class Perceptron:
    def __init__(self, rows, sets=512, taps=32, theta=40, lh_taps=0, sh=0):
        self.r = rows
        self.S, self.T, self.theta = sets, taps, theta
        self.L = lh_taps
        self.sh = sh
        self.W = bytearray(sets * (taps + lh_taps + 1))
        self.off = 128

    def run(self):
        r = self.r
        S, T, L, W, off, sh = self.S, self.T, self.L, self.W, self.off, self.sh
        preds = bytearray(r.n)
        nw = T + L
        for i in range(r.n):
            pc = r.pc[i]
            s = mix(pc ^ 0x5A5A) % S
            g = r.ghr_at[i] >> sh
            lh = r.lh_at[i]
            base = s * (nw + 1)
            xs = []
            y = 0
            for k in range(T):
                x = 1 if (g >> k) & 1 else -1
                xs.append(x)
                y += (W[base + 1 + k] - off) * x
            for k in range(L):
                x = 1 if (lh >> k) & 1 else -1
                xs.append(x)
                y += (W[base + 1 + T + k] - off) * x
            y += (W[base] - off)
            p = 1 if y >= 0 else 0
            preds[i] = p
            act = r.act[i]
            if p != act or abs(y) <= self.theta:
                d = 1 if act else -1
                for k in range(nw):
                    j = base + 1 + k
                    v = W[j] + d * xs[k]
                    W[j] = 0 if v < 0 else (255 if v > 255 else v)
                v = W[base] + d
                W[base] = 0 if v < 0 else (255 if v > 255 else v)
        out = score(r, preds)
        out["table_bits"] = self.S * (nw + 1) * 8
        out["_preds"] = preds
        return out


# ===========================================================================
# 诊断：纯局部历史 PHT / 纯 TAGE 回放对照
# ===========================================================================
class LocalHist:
    def __init__(self, rows, n=65536, hl=10):
        self.r = rows
        self.m = n - 1
        self.hl = hl
        self.c = bytearray(n)

    def run(self):
        r = self.r
        preds = bytearray(r.n)
        for i in range(r.n):
            lh = r.lh_at[i] & ((1 << self.hl) - 1)
            idx = mix(r.pc[i] ^ (lh * 0x9E3779B1)) & self.m
            c = self.c[idx]
            preds[i] = 1 if c >= 4 else 0
            if r.act[i]:
                self.c[idx] = min(7, c + 1)
            else:
                self.c[idx] = max(0, c - 1)
        out = score(r, preds)
        out["table_bits"] = (self.m + 1) * 3
        out["_preds"] = preds
        return out


class HybridLocalTage:
    """L1 = 局部历史 PHT（confident 就用），否则 L2 = 实测 TAGE 方向。

    这是"用局部历史校正全局历史污染"的最小改动版（不改 TAGE 表，只加一层选择）。
    """
    def __init__(self, rows, n=65536, hl=10, conf=1):
        self.r = rows
        self.m = n - 1
        self.hl = hl
        self.conf = conf
        self.c = bytearray(n)
        self.hit = bytearray(n)

    def run(self):
        r = self.r
        preds = bytearray(r.n)
        for i in range(r.n):
            lh = r.lh_at[i] & ((1 << self.hl) - 1)
            idx = mix(r.pc[i] ^ (lh * 0x9E3779B1)) & self.m
            c = self.c[idx]
            if self.hit[idx] and abs(c - 4) >= self.conf:
                p = 1 if c >= 4 else 0
            else:
                p = r.td[i]
            preds[i] = p
            self.hit[idx] = 1
            if self.hit[idx]:
                self.c[idx] = min(7, c + 1) if r.act[i] else max(0, c - 1)
        out = score(r, preds)
        out["table_bits"] = (self.m + 1) * 4
        out["_preds"] = preds
        return out


class ReplayTage:
    """对照臂：在线训练的标准 TAGE（{0,16,32,64}、2048 项/表、3 bit ctr + u + valid）。

    用架构历史（正确路径）训练/索引 ⇒ 给出"同一算法在无投机污染历史下"的误差，
    用来把 trace 上的候选 Δ 与现网实测 80,229（方向）/37,943（未覆盖人群）对齐。
    """
    def __init__(self, rows):
        self.r = rows
        self.H = [0, 16, 32, 64]
        self.N = 2048
        self.m = 2047
        self.c = [[0] * self.N for _ in range(4)]
        self.u = [[0] * self.N for _ in range(4)]
        self.tag = [[0] * self.N for _ in range(4)]
        self.v = [bytearray(self.N) for _ in range(4)]
        self.t0 = [0] * 4096

    def _k(self, i, t):
        r = self.r
        f = fold10(r.ghr_at[i], self.H[t])
        idx = ((r.pc[i] >> 6) ^ f ^ (f << 3)) & self.m
        tag = (mix((r.pc[i] >> 12) ^ (f * 0x2545F491)) >> 40) & 0x3FF
        return idx, tag

    def run(self):
        r = self.r
        preds = bytearray(r.n)
        for i in range(r.n):
            act = r.act[i]
            keys = [self._k(i, t) for t in range(1, 4)]
            prov = alt = -1
            for t in range(3, 0, -1):          # 最长匹配优先（TAGE provider 语义）
                idx, tag = keys[t - 1]
                if self.v[t][idx] and self.tag[t][idx] == tag:
                    if prov < 0:
                        prov = t
                    elif alt < 0:
                        alt = t
            t0i = (r.pc[i] >> 4) & 4095
            if prov < 0:
                p = 1 if self.t0[t0i] >= 2 else 0
            else:
                p = 1 if self.c[prov][keys[prov - 1][0]] >= 4 else 0
            preds[i] = p
            # ---- T0 总是更新（2 bit，带偏置防饱和死锁的小抖动略去）----
            c = self.t0[t0i]
            self.t0[t0i] = min(3, c + 1) if act else max(0, c - 1)
            # ---- 命中表计数器都更新（TAGE 的 provider/alt 同更新）----
            for t in range(1, 4):
                idx, tag = keys[t - 1]
                if self.v[t][idx] and self.tag[t][idx] == tag:
                    c = self.c[t][idx]
                    self.c[t][idx] = min(7, c + 1) if act else max(0, c - 1)
            # ---- u 位：provider 对且 alt 错 ⇒ 置 1 ----
            if prov >= 0 and alt >= 0:
                pi = keys[prov - 1][0]
                ai = keys[alt - 1][0]
                pc_ok = (self.c[prov][pi] >= 4) == act
                ac_ok = (self.c[alt][ai] >= 4) == act
                if pc_ok and not ac_ok:
                    self.u[prov][pi] = 1
                elif ac_ok and not pc_ok:
                    self.u[prov][pi] = 0
            # ---- 误预测分配：provider 之上找 u=0 ----
            if p != act:
                alloc = -1
                for t in range(max(prov, 0) + 1, 4):
                    idx = keys[t - 1][0]
                    if self.u[t][idx] == 0:
                        alloc = t
                        break
                if alloc < 0:
                    for t in range(max(prov, 0) + 1, 4):
                        idx = keys[t - 1][0]
                        if self.u[t][idx]:
                            self.u[t][idx] = 0
                            break
                if alloc >= 0:
                    idx, tag = keys[alloc - 1]
                    self.tag[alloc][idx] = tag
                    self.v[alloc][idx] = 1
                    self.c[alloc][idx] = 4 if act else 3
                    self.u[alloc][idx] = 0
        out = score(r, preds)
        out["table_bits"] = 4 * 2048 * 15 + 4096 * 2
        out["_preds"] = preds
        return out


class ReplayTageFold(ReplayTage):
    """忠实对照臂：TAGE 的索引/标签**只用 trace 记录的 fold**（真实投机历史）。

    与现网 TAGE 的差别只剩"无 bank 冲突 / 无盲写 / 4 表全可用 / 计数器在线更新"，
    因此它应落在实测方向误差 80,229 附近；用来判断"改架构"是否真能跑赢现网。
    """
    def _k(self, i, t):
        r = self.r
        fo = r.foldall[i]
        f = (fo >> (10 * (t - 1))) & 0x3FF
        idx = ((r.pc[i] >> 6) ^ f ^ ((f >> 9) * 0x3FF)) & self.m
        tag = (mix((r.pc[i] >> 12) ^ (f * 0x2545F491)) >> 40) & 0x3FF
        return idx, tag


class FoldDualPredictor:
    """双预测器，键**只用预测时刻 RTL 记录的 fold**（= 真实投机历史，无重建乐观）。

    foldall 的 T2/T3/T4 字段就是该次预测真正使用的 10 位 GHR 折叠（`bpu_fold10`），
    等价于硬件在 F2 能拿到的历史散列。L1 = pc ⊕ fold16（短历史），
    L2 = pc ⊕ fold32 ⊕ fold64（长历史）；tag 用另一张 fold 增广（硬件同样可得）。
    """
    def __init__(self, rows, n1=32768, n2=32768, conf=2, tage_fallback=True,
                 recon=False):
        self.r = rows
        self.recon = recon
        self.n1, self.n2 = n1, n2
        self.m1, self.m2 = n1 - 1, n2 - 1
        self.conf = conf
        self.tage_fallback = tage_fallback
        self.t1 = [0] * n1
        self.t2 = [0] * n2
        self.v1 = bytearray(n1)
        self.v2 = bytearray(n2)

    def keys(self, i):
        r = self.r
        pc = r.pc[i]
        if self.recon:
            f16 = fold10(r.ghr_at[i], 16)
            f32 = fold10(r.ghr_at[i], 32)
            f64 = fold10(r.ghr_at[i], 64)
        else:
            fo = r.foldall[i]
            f16 = (fo >> 10) & 0x3FF
            f32 = (fo >> 20) & 0x3FF
            f64 = (fo >> 30) & 0x3FF
        i1 = mix(pc ^ (f16 * 0x9E3779B1)) & self.m1
        tag1 = (mix((pc >> 6) ^ (f32 << 7) ^ f64) >> 40) & 0xFF
        i2 = mix((pc >> 4) ^ (f32 * 0x2545F491) ^ (f64 << 20)) & self.m2
        tag2 = (mix((pc >> 10) ^ (f16 << 11) ^ (f32 << 1)) >> 39) & 0x3FF
        return i1, tag1, i2, tag2

    def run(self):
        r = self.r
        t1, t2, v1, v2 = self.t1, self.t2, self.v1, self.v2
        preds = bytearray(r.n)
        for i in range(r.n):
            i1, tag1, i2, tag2 = self.keys(i)
            e1, e2 = t1[i1], t2[i2]
            h1 = v1[i1] and (e1 >> 4) == tag1
            h2 = v2[i2] and (e2 >> 4) == tag2
            c1 = (e1 >> 1) & 7 if h1 else 0
            c2 = (e2 >> 1) & 7 if h2 else 0
            if h1 and abs(c1 - 4) >= self.conf:
                p = 1 if c1 >= 4 else 0
            elif h2 and abs(c2 - 4) >= self.conf:
                p = 1 if c2 >= 4 else 0
            elif h2:
                p = 1 if c2 >= 4 else 0
            elif h1:
                p = 1 if c1 >= 4 else 0
            elif self.tage_fallback:
                p = r.td[i]
            else:
                p = 0
            preds[i] = p
            act = r.act[i]
            if h1:
                c = c1
                c = min(7, c + 1) if act else max(0, c - 1)
                t1[i1] = (tag1 << 4) | (c << 1)
            if h2:
                c = c2
                c = min(7, c + 1) if act else max(0, c - 1)
                t2[i2] = (tag2 << 4) | (c << 1)
            if p != act:
                if not h1:
                    v1[i1] = 1
                    t1[i1] = (tag1 << 4) | ((5 if act else 2) << 1)
                if not h2:
                    v2[i2] = 1
                    t2[i2] = (tag2 << 4) | ((5 if act else 2) << 1)
        out = score(r, preds)
        out["table_bits"] = self.n1 * 13 + self.n2 * 15
        out["_preds"] = preds
        return out


class LocalFoldDual:
    """忠实组合：L1 = (pc, 局部历史 10 位) 表；L2 = (pc, fold16/32/64) tagged 表；
    都不 confident 时回落实测 TAGE 方向。两项输入都是预测时刻真实可得的。"""
    def __init__(self, rows, n1=65536, n2=32768, conf=2):
        self.r = rows
        self.m1, self.m2 = n1 - 1, n2 - 1
        self.conf = conf
        self.c1 = bytearray(n1)
        self.v1 = bytearray(n1)
        self.t2 = [0] * n2
        self.v2 = bytearray(n2)

    def run(self):
        r = self.r
        c1, v1, t2, v2 = self.c1, self.v1, self.t2, self.v2
        preds = bytearray(r.n)
        for i in range(r.n):
            pc = r.pc[i]
            lh = r.lh_at[i]
            fo = r.foldall[i]
            f16 = (fo >> 10) & 0x3FF
            f32 = (fo >> 20) & 0x3FF
            f64 = (fo >> 30) & 0x3FF
            i1 = mix(pc ^ (lh * 0x9E3779B1)) & self.m1
            i2 = mix((pc >> 4) ^ (f32 * 0x2545F491) ^ (f64 << 20)) & self.m2
            tag2 = (mix((pc >> 10) ^ (f16 << 11) ^ (f32 << 1)) >> 39) & 0x3FF
            e2 = t2[i2]
            h2 = v2[i2] and (e2 >> 4) == tag2
            c1v = c1[i1]
            p = None
            if v1[i1] and abs(c1v - 4) >= self.conf:
                p = 1 if c1v >= 4 else 0
            elif h2 and abs(((e2 >> 1) & 7) - 4) >= self.conf:
                p = 1 if ((e2 >> 1) & 7) >= 4 else 0
            if p is None:
                p = r.td[i]
            preds[i] = p
            act = r.act[i]
            v1[i1] = 1
            c1[i1] = min(7, c1v + 1) if act else max(0, c1v - 1)
            if h2:
                c = (e2 >> 1) & 7
                c = min(7, c + 1) if act else max(0, c - 1)
                t2[i2] = (tag2 << 4) | (c << 1)
            elif p != act:
                v2[i2] = 1
                t2[i2] = (tag2 << 4) | ((5 if act else 2) << 1)
        out = score(r, preds)
        out["table_bits"] = (self.m1 + 1) * 4 + (self.m2 + 1) * 15
        out["_preds"] = preds
        return out


class LocalHist8:
    """8 bit 计数器版局部历史 PHT（近似"对同一键的全部历史做多数票"）。"""
    def __init__(self, rows, n=262144, hl=10):
        self.r = rows
        self.m = n - 1
        self.hl = hl
        self.c = bytearray(n)
        self.v = bytearray(n)

    def run(self):
        r = self.r
        preds = bytearray(r.n)
        for i in range(r.n):
            lh = r.lh_at[i] & ((1 << self.hl) - 1)
            idx = mix(r.pc[i] ^ (lh * 0x9E3779B1)) & self.m
            c = self.c[idx]
            preds[i] = 1 if c >= 128 else 0
            if r.act[i]:
                self.c[idx] = min(255, c + 1)
            else:
                self.c[idx] = max(0, c - 1)
        out = score(r, preds)
        out["table_bits"] = (self.m + 1) * 8
        out["_preds"] = preds
        return out


# ===========================================================================
# oracle：键的信息上限（在**未覆盖**人群上；前 40% 训练 / 后 60% 测试）
# ===========================================================================
def oracle(rows, keyfn, name, train_frac=0.4, restrict_none=True):
    r = rows
    cut = int(r.n * train_frac)
    tab = defaultdict(lambda: [0, 0])
    for i in range(cut):
        k = keyfn(r, i)
        tab[k][0 if r.act[i] else 1] += 1
    err = n = 0
    for i in range(cut, r.n):
        if restrict_none and r.ovr[i]:
            continue
        v = tab.get(keyfn(r, i))
        n += 1
        p = 0 if v is None else (1 if v[0] > v[1] else 0)
        if p != r.act[i]:
            err += 1
    # 全样本 in-sample 版本（乐观下界）
    tab2 = defaultdict(lambda: [0, 0])
    for i in range(r.n):
        tab2[keyfn(r, i)][0 if r.act[i] else 1] += 1
    err2 = n2 = 0
    for i in range(r.n):
        if restrict_none and r.ovr[i]:
            continue
        v = tab2[keyfn(r, i)]
        n2 += 1
        if (1 if v[0] > v[1] else 0) != r.act[i]:
            err2 += 1
    return {"name": name, "test_instances": n, "dir_err": err,
            "permille": err * 1000 // max(1, n),
            "insample_instances": n2, "insample_err": err2,
            "insample_permille": err2 * 1000 // max(1, n2), "keys": len(tab)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("raw", nargs="?", default="logs/perf/rtl/latest/conddrop.raw")
    ap.add_argument("--json", default="")
    ap.add_argument("--jsonl", default="")
    ap.add_argument("--md", action="store_true")
    ap.add_argument("--oracle", action="store_true")
    ap.add_argument("--fast", action="store_true")
    a = ap.parse_args()
    if not os.path.exists(a.raw):
        print("raw not found: %s" % a.raw, file=sys.stderr)
        return 2
    r = Rows(a.raw)
    n = r.n

    # ---- 自检：d=tage_dir 必须逐实例重现实测 pred ----
    assert all((1 if r.ovr[i] > 0 else (0 if r.ovr[i] < 0 else r.td[i])) == r.pred[i]
               for i in range(n)), "override model does not reproduce pred"

    base_final = sum(1 for i in range(n) if r.pred[i] != r.act[i])
    base_dir = sum(1 for i in range(n) if r.td[i] != r.act[i])
    base_none = sum(1 for i in r.none_idx if r.td[i] != r.act[i])
    deliv = sum(1 for i in range(n) if r.ovr[i] and r.pred[i] != r.act[i])
    rescue = sum(1 for i in range(n) if r.ovr[i] and r.pred[i] == r.act[i] and r.td[i] != r.act[i])

    ghr_cf = {}
    for t, ln in ((1, 0), (2, 16), (3, 32), (4, 64)):
        if ln == 0:
            ghr_cf["T1_len0"] = {"fold_always_zero_permille":
                                 1000 * sum(1 for i in range(n) if ((r.foldall[i]) & 0x3FF) == 0) // n}
            continue
        ma = ms = 0
        for i in range(n):
            frec = (r.foldall[i] >> (10 * (t - 1))) & 0x3FF
            ma += fold10(r.ghr_at[i], ln) == frec
            ms += fold10(r.ghrs_at[i], ln) == frec
        ghr_cf["T%d_len%d" % (t, ln)] = {"match_arch_permille": ma * 1000 // n,
                                        "match_specpred_permille": ms * 1000 // n}

    out = {
        "raw": a.raw, "instances": n, "unique_pcs": len(r.pcs),
        "baseline": {
            "cond_dir": base_final,
            "tage_dir_err": base_dir,
            "override_instances": sum(1 for i in range(n) if r.ovr[i]),
            "override_force_taken": sum(1 for i in range(n) if r.ovr[i] > 0),
            "override_force_nt": sum(1 for i in range(n) if r.ovr[i] < 0),
            "delivery_wrong_floor": deliv,
            "ubtb_rescue": rescue,
            "err_none": base_none,
            "none_population": len(r.none_idx),
        },
        "target": {"cond_dir_25pct_max": base_final * 75 // 100,
                   "err_none_max": base_final * 75 // 100 - deliv},
        "ghr_reconstruction": ghr_cf,
    }

    cands = {}
    cands["sc_tage_n8k"] = ScCorrector(r, n=8192).run()
    cands["sc_tage_n8k_hard16"] = ScCorrector(r, n=8192, hard=16).run()
    cands["sc_tage_n16k"] = ScCorrector(r, n=16384, hard=24, theta=10).run()
    cands["sc_only_n8k"] = ScCorrector(r, n=8192, own=True, theta=10).run()
    cands["sc_conservative"] = ScCorrector(r, n=8192, theta=10, hard=4).run()
    cands["dual_l1l2_8k"] = DualPredictor(r).run()
    cands["dual_l1l2_conf1"] = DualPredictor(r, conf=1).run()
    cands["dual_l1l2_16k"] = DualPredictor(r, n1=16384, n2=16384).run()
    cands["dual_tage_fallback"] = DualPredictor(r, tage_fallback=True).run()
    cands["perceptron_132k"] = Perceptron(r, sets=512, taps=32).run()
    cands["perceptron_260k"] = Perceptron(r, sets=512, taps=64).run()
    cands["perceptron_132k_lh8"] = Perceptron(r, sets=512, taps=32, lh_taps=8).run()
    cands["local_hist_64k"] = LocalHist(r, n=65536).run()
    cands["local_hist_256k"] = LocalHist(r, n=262144).run()
    cands["hybrid_local_tage"] = HybridLocalTage(r).run()
    cands["dual_16k_tagefb"] = DualPredictor(r, n1=16384, n2=16384,
                                             tage_fallback=True).run()
    cands["dual_32k_tagefb"] = DualPredictor(r, n1=32768, n2=32768,
                                             tage_fallback=True).run()
    cands["folddual_8k_tagefb"] = FoldDualPredictor(r, 8192, 8192).run()
    cands["folddual_32k_tagefb"] = FoldDualPredictor(r, 32768, 32768).run()
    cands["folddual_32k_nofb"] = FoldDualPredictor(r, 32768, 32768,
                                                  tage_fallback=False).run()
    cands["recon_fold_dual_32k"] = FoldDualPredictor(r, 32768, 32768,
                                                     recon=True).run()
    cands["folddual_8k_conf1"] = FoldDualPredictor(r, 8192, 8192, conf=1).run()
    cands["lfolddual_64k_32k"] = LocalFoldDual(r).run()
    cands["lfolddual_256k_64k"] = LocalFoldDual(r, 262144, 65536).run()
    cands["local_hist8_256k"] = LocalHist8(r, n=262144).run()
    cands["local_hist8_256k_lh12"] = LocalHist8(r, n=262144, hl=12).run()
    if not a.fast:
        cands["replay_tage_control"] = ReplayTage(r).run()
    cands["replay_tage_fold"] = ReplayTageFold(r).run()

    # ---- 控制组：纯 16 B 块 2 位双模（现网 T1 的单表形态）----
    _bm = [0] * 4096
    _bp = bytearray(n)
    for i in range(n):
        k = (r.pc[i] >> 4) & 4095
        _bp[i] = 1 if _bm[k] >= 2 else 0
        _bm[k] = min(3, _bm[k] + 1) if r.act[i] else max(0, _bm[k] - 1)
    bmv = score(r, _bp)
    bmv["table_bits"] = 4096 * 2
    bmv["note"] = "对照：只用 16 B 块 2 位双模（= 现网 T1 的单表形态）"
    cands["bimodal_16B_only"] = bmv

    # ---- SC 门控扫描（诚实展示：门控越松越差，最好配置仍净负）----
    sc_sweep = []
    for hard, theta in ((1000, 40), (256, 24), (128, 16), (64, 12), (32, 8)):
        v = ScCorrector(r, n=8192, theta=theta, hard=hard).run()
        v.pop("_preds", None)
        sc_sweep.append({"hard": hard, "theta": theta, "dir_err": v["dir_err"],
                         "cond_dir": v["final_cond_dir"],
                         "reduction_pct_milli":
                             (76194 - v["final_cond_dir"]) * 100000 // 76194})

    # ---- 逐实例 best-of（集成上界；不可实现，仅判断组合空间）----
    ens_names = ["dual_32k_tagefb", "folddual_32k_tagefb", "hybrid_local_tage",
                 "sc_tage_n8k", "perceptron_132k", "replay_tage_control"]
    ens_names = [x for x in ens_names if x in cands]
    if ens_names:
        ens = bytearray(n)
        for i in range(n):
            for k in ens_names:
                if cands[k]["_preds"][i] == r.act[i]:
                    ens[i] = r.act[i]
                    break
            else:
                ens[i] = cands[ens_names[0]]["_preds"][i]
        ev = score(r, ens)
        ev["members"] = ens_names
        ev["note"] = "逐实例 oracle 选择（不可实现的上界）"
        ev["table_bits"] = sum(cands[k]["table_bits"] for k in ens_names)
        cands["ENSEMBLE_ORACLE"] = ev

    out["sc_gate_sweep"] = sc_sweep
    for k, v in cands.items():
        v["delta_cond_dir"] = v["final_cond_dir"] - base_final
        v["reduction_pct_milli"] = (base_final - v["final_cond_dir"]) * 100000 // base_final
        v["pass_25pct"] = v["final_cond_dir"] <= base_final * 75 // 100
    out["candidates"] = cands

    # ---- 主力候选分型：按基线决定表 / 按人群 ----
    for leader in ("lfolddual_256k_64k", "dual_32k_tagefb", "folddual_32k_tagefb"):
        if leader not in cands:
            continue
        dp = cands[leader]["_preds"]
        br = defaultdict(lambda: defaultdict(int))
        for i in range(n):
            dk = decider(r.prov[i], r.pctr[i], r.pu[i], r.t0[i])
            base_wrong = r.pred[i] != r.act[i]
            new_wrong = (1 if r.ovr[i] > 0 else
                         (0 if r.ovr[i] < 0 else dp[i])) != r.act[i]
            if base_wrong:
                br[dk]["base_wrong"] += 1
                if not new_wrong:
                    br[dk]["fixed"] += 1
            if new_wrong:
                br[dk]["new_wrong"] += 1
                if not base_wrong:
                    br[dk]["broken"] += 1
        out.setdefault("leader_breakdown", {})[leader] = {k: dict(v) for k, v in br.items()}

    if a.oracle:
        out["oracles"] = [
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i] & 0xFFFF), "pc+ghr16"),
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i] & 0xFFFFFFFF), "pc+ghr32"),
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i]), "pc+ghr64"),
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i], r.lh_at[i]), "pc+ghr64+lh10"),
            oracle(r, lambda r, i: (r.pc[i], r.lh_at[i]), "pc+lh10"),
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i], r.lh_at[i],
                                    r.path_at[i] & 0xFFFF), "pc+ghr64+lh+path16"),
            oracle(r, lambda r, i: (r.pc[i], r.ghr_at[i], r.lh_at[i],
                                    r.path_at[i] & 0xFFFFFFFF), "pc+ghr64+lh+path32"),
        ]

    for v in cands.values():
        v.pop("_preds", None)
    jp = a.json or os.path.join(os.path.dirname(a.raw), "arch_pred_replay.json")
    with open(jp, "w") as f:
        json.dump(out, f, indent=2, ensure_ascii=False)

    if a.jsonl:
        with open(a.jsonl, "w") as f:
            for i in range(n):
                f.write(json.dumps({
                    "c": r.cyc[i], "pc": r.pc[i], "a": r.act[i], "p": r.pred[i],
                    "td": r.td[i], "ovr": r.ovr[i], "pr": r.prov[i],
                    "ct": r.pctr[i], "t0": r.t0[i], "u": r.pu[i],
                    "g": r.ghr_at[i] & 0xFFFFFFFF, "l": r.lh_at[i],
                    "f16": (r.foldall[i] >> 10) & 0x3FF,
                    "f32": (r.foldall[i] >> 20) & 0x3FF,
                    "f64": (r.foldall[i] >> 30) & 0x3FF, "mv": r.mvalid[i],
                }, separators=(",", ":")) + "\n")

    if a.md:
        b = out["baseline"]
        print("rows=%d pcs=%d base cond_dir=%d tage_dir_err=%d err_none=%d "
              "floor=%d rescue=%d ovr=%d" %
              (n, len(r.pcs), base_final, base_dir, base_none, deliv, rescue,
               b["override_instances"]))
        print("target: cond_dir<=%d, err_none<=%d" %
              (out["target"]["cond_dir_25pct_max"], out["target"]["err_none_max"]))
        print("\n| candidate | dir_err | err_none | cond_dir | Δcond_dir | red% | pass | bits |")
        print("|---|---|---|---|---|---|---|---|")
        for k, v in cands.items():
            print("| %s | %d | %d | %d | %+d | %.2f%% | %s | %d |"
                  % (k, v["dir_err"], v["err_none"], v["final_cond_dir"],
                     v["delta_cond_dir"], v["reduction_pct_milli"] / 1000.0,
                     "Y" if v["pass_25pct"] else "n", v.get("table_bits", 0)))
        if a.oracle:
            print("\n| oracle key (未覆盖人群) | test_n | out_err | ‰ | in-sample err | ‰ |")
            print("|---|---|---|---|---|---|")
            for o in out["oracles"]:
                print("| %s | %d | %d | %d | %d | %d |"
                      % (o["name"], o["test_instances"], o["dir_err"],
                         o["permille"], o["insample_err"], o["insample_permille"]))
    print("json -> %s" % jp)
    return 0


if __name__ == "__main__":
    sys.exit(main())
