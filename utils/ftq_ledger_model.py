#!/usr/bin/env python3
"""FTQ 组计数账本参考模型（新 net-clamp 语义，见 spec/design/microarch/ftq.md）。

接口（供 TB / 对拍脚本 import）：
    m = FtqGroupModel(cnt=0)
    r = m.step(disp_mask, ret_mask, ret_cur_mask=0)
    # r = {"cnt_next", "net", "net_cnt", "ready"}

旧语义 walk_old() 仅用于分歧态穷举与历史对照；新 RTL 必须等于 step()。
"""
W = 6
MASK = (1 << W) - 1


def pop(x):
    return bin(x).count("1")


def walk_old(cnt, d, r):
    """旧：6-lane 反射游走（与 RTL 的 wv+8 偏置逐位等价）。"""
    wv = []
    for j in range(7):
        a = sum((d >> l) & 1 for l in range(j))
        b = sum((r >> l) & 1 for l in range(j))
        wv.append((cnt + 8 + a - b) & 0xFF)
    mn = min(wv)
    return ((wv[6] - mn) if mn < 8 else (wv[6] - 8)) & MASK


def net_new(cnt, d, r):
    """新：net = disp − ret；cnt' = clamp0(cnt + net)，再取 6 bit。"""
    net = pop(d) - pop(r)
    v = cnt + net
    return (0 if v < 0 else v) & MASK


def min_prefix(d, r):
    p = 0
    mn = 0
    for l in range(6):
        p += ((d >> l) & 1) - ((r >> l) & 1)
        mn = min(mn, p)
    return mn, p


class FtqGroupModel:
    def __init__(self, cnt=0):
        self.cnt = cnt & MASK

    def step(self, disp_mask, ret_mask, ret_cur_mask=0):
        d0, r0 = pop(disp_mask), pop(ret_mask)
        net = d0 - r0
        cnt_next = net_new(self.cnt, disp_mask, ret_mask)
        # net_cnt = clamp(cnt + 本拍派发 − 本拍退休)（读者视角）
        v = self.cnt + net
        net_cnt = 0 if v < 0 else v
        # ready：本拍退休后归零，且本拍没有派发到该组（节奏口）
        ready = (net_cnt <= ret_cur_mask) and (disp_mask == 0)
        out = {"cnt_next": cnt_next, "net": net, "net_cnt": net_cnt, "ready": ready}
        self.cnt = cnt_next
        return out

    def keep(self, keep_tags, net_cnt):
        """keep_clr = min(keep, net_cnt)（截断存活数）。"""
        return min(keep_tags, net_cnt)


def exhaustive_divergence():
    """穷举 (cnt,d,r) ∈ 64×64×64，返回新旧不等的三元组列表；并断言 1,578 个。"""
    out = []
    for cnt in range(64):
        for d in range(64):
            for r in range(64):
                if walk_old(cnt, d, r) != net_new(cnt, d, r):
                    out.append((cnt, d, r))
    assert len(out) == 1578, len(out)
    # 精确刻画：M<0 ∧ P6>M ∧ cnt<−M
    for (cnt, d, r) in out:
        m, p6 = min_prefix(d, r)
        assert m < 0 and p6 > m and cnt < -m
    return out


if __name__ == "__main__":
    bad = exhaustive_divergence()
    print(f"divergence states: {len(bad)} / 262144")
    print("min example:", walk_old(0, 0b10, 0b01), "vs", net_new(0, 0b10, 0b01))
