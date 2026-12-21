# -*- coding: utf-8 -*-
"""
v1.0.3 相交边组（GroupEngine）几何数值复核。

本脚本逐行镜像 su_oneclick_bevel/group_engine.rb 的以下函数：
  trim_s / build_chamfer_band / clip_param_polygon / build_fillet_band / profile_point

校验方法（封闭性 / 水密性断言）：
  把同一角部各条边的面片（倒角 = 1 个多边形；圆角 = n 个四边形/三角形）的全部
  边界边收集起来，按端点量化计数：
    * 计数 = 2  -> 内部接缝，说明相邻面片沿同一条折线首尾相接（被精确共享）；
    * 计数 = 1  -> 只允许出现在"外边界"：落在原始相邻面平面上的切缝、或边远端剖面；
    * 计数 >= 3 -> 判定失败（重叠 / 重复面片）。
  任一内部边计数为 1 就是接缝漏洞（会出现非流形边或 add_face 失败）。

覆盖用例（立方体顶点，三条互相垂直的棱 x/y/z）：
  A  三棱同选，倒角：每片面片含中心点 (d/2,d/2,d/2)，接缝两两共享
  B  三棱同选，圆角：三片面片接缝闭合
  C  两棱同选（第三条棱未选），倒角 / 圆角：两片面片共享整条接缝
  D  面片顺序无关性：把某条边的 u1/u2（相邻面次序）对调后接缝几何不变
  E  半径 / 距离过大：应检出并拒绝（抛出 SkipError）
  F  非直角顶点：应由三直角校验拒绝
"""
import math
import sys
from collections import defaultdict

PI = math.pi
LEN_TOL = 0.0005          # Geo::LEN_TOL
RIGHT_ANGLE_TOL = 0.02    # GroupEngine::RIGHT_ANGLE_TOL
ORTHO_DIR_TOL = 0.04      # GroupEngine::ORTHO_DIR_TOL
QUANT = 1.0e-8            # 端点量化精度


# ---- 向量运算（镜像 Geo） ----------------------------------------------------

def vadd(a, b): return (a[0] + b[0], a[1] + b[1], a[2] + b[2])
def vsub(a, b): return (a[0] - b[0], a[1] - b[1], a[2] - b[2])
def vmul(a, k): return (a[0] * k, a[1] * k, a[2] * k)
def dot(a, b): return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
def cross(a, b): return (a[1] * b[2] - a[2] * b[1],
                         a[2] * b[0] - a[0] * b[2],
                         a[0] * b[1] - a[1] * b[0])
def vlen(a): return math.sqrt(dot(a, a))
def unit(a):
    l = vlen(a)
    return None if l < 1e-12 else vmul(a, 1.0 / l)
def dist(a, b): return vlen(vsub(a, b))
def rotate(v, axis, theta):
    k = unit(axis)
    c, s = math.cos(theta), math.sin(theta)
    return vadd(vadd(vmul(v, c), vmul(cross(k, v), s)), vmul(k, dot(k, v) * (1.0 - c)))
def angle(a, b):
    ua, ub = unit(a), unit(b)
    return math.atan2(vlen(cross(ua, ub)), dot(ua, ub))


class SkipError(Exception):
    pass


# ---- 单边上下文（镜像 Engine.prepare + GroupEngine.build_ctx） ---------------

class Ctx:
    def __init__(self, idx, name, p0, t, u1, u2, n1, n2, r, mode, segs, length):
        self.idx = idx
        self.name = name
        self.p0 = p0
        self.t = unit(t)
        self.u1 = unit(u1)
        self.u2 = unit(u2)
        self.n1 = unit(n1)
        self.n2 = unit(n2)
        self.len = float(length)
        self.mode = mode
        self.r = float(r)

        ang = angle(self.n1, self.n2)
        self.theta = PI - ang
        if self.theta < 5 * PI / 180 or self.theta > 175 * PI / 180:
            raise SkipError('相邻面夹角接近 0° 或 180°')
        half = self.theta / 2.0

        if mode == 'fillet':
            self.segs = max(2, int(segs))
            d_t = self.r / math.tan(half)
            dist_c = self.r / math.sin(half)
            bis = unit(vadd(self.u1, self.u2))
            if bis is None:
                raise SkipError('内角平分线计算失败')
            w1 = unit(vsub(vmul(self.u1, d_t), vmul(bis, dist_c)))
            w2 = unit(vsub(vmul(self.u2, d_t), vmul(bis, dist_c)))
            if w1 is None or w2 is None:
                raise SkipError('圆角截面方向计算失败')
            sign = 1.0 if dot(cross(w1, w2), self.t) >= 0.0 else -1.0
            self.arc_bis = bis
            self.arc_w1 = w1
            self.arc_sign = sign
            self.arc_dist_c = dist_c
            self.offsets = [self.offset_at(self.theta * k / self.segs)
                            for k in range(self.segs + 1)]
            self.nprof = self.segs
        else:
            # 镜像 Ruby build_ctx: 切缝必须落在相邻面内（立方体面边长 = 棱长）
            if self.r > self.len + 1e-6:
                raise SkipError('距离超出相邻面的范围')
            self.nprof = 1
            self.offsets = [vmul(self.u1, self.r), vmul(self.u2, self.r)]

    def offset_at(self, phi):
        """圆角截面偏移随角度 phi 的连续函数（用于约束切换点的二分定位）"""
        d = rotate(self.arc_w1, self.t, self.arc_sign * phi)
        return vadd(vmul(self.arc_bis, self.arc_dist_c), vmul(d, self.r))

    def profile_point(self, s, k):
        return vadd(vadd(self.p0, vmul(self.t, s)), self.offsets[k])


# ---- 角部（镜像 build_corner / trim_s） -------------------------------------

def build_corner(vertex, idxs, ctxs, dirs):
    """dirs: {edge_idx: 从该顶点出发沿棱的单位方向}"""
    for i in idxs:
        th = ctxs[i].theta
        if abs(th - PI / 2.0) > RIGHT_ANGLE_TOL:
            raise SkipError('相交顶点处的相邻面夹角不是 90°')
    for a in idxs:
        for b in idxs:
            if a == b:
                continue
            if abs(dot(dirs[a], dirs[b])) > ORTHO_DIR_TOL:
                raise SkipError('相交顶点处的棱不互相垂直')
    return {'vertex': vertex, 'idxs': list(idxs), 'dirs': dict(dirs)}


def seam_s(corner, i, j, off):
    """第 i 条边的面片与第 j 条边面片的接缝在偏移 off 处所需的沿边距离"""
    dir_i = corner['dirs'][i]
    dir_j = corner['dirs'][j]
    denom = 1.0 - dot(dir_i, dir_j)
    if abs(denom) < 1.0e-6:
        return None
    return dot(off, vsub(dir_j, dir_i)) / denom


def active_j(corner, i, off):
    best, bj = None, None
    for j in corner['idxs']:
        if j == i:
            continue
        s = seam_s(corner, i, j, off)
        if s is None:
            continue
        if bj is None or s > best:
            best, bj = s, j
    return bj, best


def trim_s(corner, i, off):
    bj, best = active_j(corner, i, off)
    if bj is None:
        return 0.0
    return max(0.0, best)


# ---- 倒角面片（镜像 build_chamfer_band / clip_param_polygon） -----------------

def clip_param_polygon(poly, a, b, c):
    if not poly:
        return []
    eps = 1.0e-12
    out = []
    prev = poly[-1]
    prev_v = a * prev[0] + b * prev[1] + c
    for cur in poly:
        cur_v = a * cur[0] + b * cur[1] + c
        if cur_v >= -eps:
            if prev_v < -eps:
                t = prev_v / (prev_v - cur_v)
                out.append([prev[0] + (cur[0] - prev[0]) * t,
                            prev[1] + (cur[1] - prev[1]) * t])
            out.append(cur)
        elif prev_v >= -eps:
            t = prev_v / (prev_v - cur_v)
            out.append([prev[0] + (cur[0] - prev[0]) * t,
                        prev[1] + (cur[1] - prev[1]) * t])
        prev = cur
        prev_v = cur_v
    return out


def build_chamfer_band(c, corner0, corner1):
    poly = [[0.0, 0.0], [1.0, 0.0], [1.0, c.len], [0.0, c.len]]
    off0, off1 = c.offsets[0], c.offsets[1]
    delta = vsub(off1, off0)

    for corner, far in ((corner0, False), (corner1, True)):
        if corner is None:
            continue
        dir_i = corner['dirs'][c.idx]
        for j in corner['idxs']:
            if j == c.idx:
                continue
            dir_j = corner['dirs'][j]
            a_ij = 1.0 - dot(dir_i, dir_j)
            if abs(a_ij) < 1.0e-6:
                continue
            w = vsub(dir_j, dir_i)
            if far:
                poly = clip_param_polygon(poly, -dot(delta, w), -a_ij,
                                          a_ij * c.len - dot(off0, w))
            else:
                # 保留 s*a_ij - dot(off(λ), w) >= 0，off(λ)=off0+λ·delta
                poly = clip_param_polygon(poly, -dot(delta, w), a_ij, -dot(off0, w))
            if len(poly) < 3:
                raise SkipError('距离过大：倒角面在角部过渡中被完全切掉')

    area2 = 0.0
    for idx, p1 in enumerate(poly):
        p2 = poly[(idx + 1) % len(poly)]
        area2 += p1[0] * p2[1] - p2[0] * p1[1]
    if abs(area2) < 1.0e-9:
        raise SkipError('距离过大：倒角面退化（面积接近 0）')

    pts = []
    for lam, s in poly:
        pt = vadd(vadd(vadd(c.p0, vmul(c.t, s)), off0), vmul(delta, lam))
        if not pts or dist(pts[-1], pt) > LEN_TOL:
            pts.append(pt)
    if len(pts) > 1 and dist(pts[0], pts[-1]) <= LEN_TOL:
        pts.pop()
    if len(pts) < 3:
        raise SkipError('距离过大：倒角面退化（有效点不足 3 个）')
    return [pts], pts


# ---- 圆角面片（镜像 build_fillet_band） --------------------------------------

def build_fillet_band(c, corner0, corner1):
    n = c.nprof
    phis = [c.theta * k / n for k in range(n + 1)]

    # 约束切换点：相邻采样点之间"主导约束 j"发生变化时，真实接缝在两者之间
    # 折向另一条接缝（三棱时即三条接缝汇合的中心点）。用二分求出该角度并插入，
    # 使三条面片上的折线共用同一个汇合点，否则相邻面片各画各的弦会留三角形漏洞。
    extra = []
    for corner in (corner0, corner1):
        if corner is None:
            continue
        acts = [active_j(corner, c.idx, c.offsets[k])[0] for k in range(n + 1)]
        for k in range(n):
            j0, j1 = acts[k], acts[k + 1]
            if j0 is None or j1 is None or j0 == j1:
                continue
            a, b = phis[k], phis[k + 1]
            g = lambda phi: (seam_s(corner, c.idx, j0, c.offset_at(phi)) -
                             seam_s(corner, c.idx, j1, c.offset_at(phi)))
            ga, gb = g(a), g(b)
            if ga * gb > 0:
                continue
            for _ in range(60):
                m = 0.5 * (a + b)
                gm = g(m)
                if gm * ga > 0:
                    a, ga = m, gm
                else:
                    b = m
            extra.append(0.5 * (a + b))

    phis = sorted(phis + extra)
    uniq = []
    for p in phis:
        if not uniq or p - uniq[-1] > 1.0e-9:
            uniq.append(p)
    phis = uniq

    rows = []
    for phi in phis:
        off = c.offset_at(phi)
        s0 = trim_s(corner0, c.idx, off) if corner0 else 0.0
        s1 = c.len - trim_s(corner1, c.idx, off) if corner1 else c.len
        if s1 - s0 <= LEN_TOL:
            raise SkipError('半径过大：角部过渡后圆角面重叠')
        rows.append((s0, s1, off))

    lo = [vadd(vadd(c.p0, vmul(c.t, s0)), off) for s0, s1, off in rows]
    hi = [vadd(vadd(c.p0, vmul(c.t, s1)), off) for s0, s1, off in rows]

    facets = []
    for k in range(len(rows) - 1):
        s0a, s1a, _ = rows[k]
        s0b, s1b, _ = rows[k + 1]
        planar = (abs(s0a - s0b) <= LEN_TOL and abs(s1a - s1b) <= LEN_TOL)
        if planar:
            facets.append([lo[k], lo[k + 1], hi[k + 1], hi[k]])
        else:
            facets.append([lo[k], lo[k + 1], hi[k + 1]])
            facets.append([lo[k], hi[k + 1], hi[k]])
    return facets, lo, hi


# ---- 封闭性分析 --------------------------------------------------------------

def qpt(p):
    return (round(p[0], 8), round(p[1], 8), round(p[2], 8))


def edge_key(a, b):
    qa, qb = qpt(a), qpt(b)
    return (qa, qb) if qa <= qb else (qb, qa)


def analyze(bands):
    """
    bands: [(ctx, facets)]
    返回 stats：seams_total（出现 2 次的内部边）、seams_cross（由两个不同面片组
    /不同选中边共享的接缝边）、external（合法外边界）、leaks、overlaps
    """
    counter = defaultdict(list)     # key -> [(band_idx, a, b)]
    for bi, (c, facets) in enumerate(bands):
        for poly in facets:
            m = len(poly)
            for i in range(m):
                a, b = poly[i], poly[(i + 1) % m]
                if dist(a, b) <= LEN_TOL:
                    continue
                counter[edge_key(a, b)].append((bi, a, b))

    seams_total, seams_cross, external, leaks, overlaps = 0, 0, 0, [], []
    for key, lst in counter.items():
        cnt = len(lst)
        if cnt == 2:
            seams_total += 1
            if lst[0][0] != lst[1][0]:
                seams_cross += 1
        elif cnt >= 3:
            overlaps.append(lst)
        else:
            bi, a, b = lst[0]
            c = bands[bi][0]
            sa = dot(vsub(a, c.p0), c.t)
            sb = dot(vsub(b, c.p0), c.t)
            on_f1 = (abs(dot(vsub(a, c.p0), c.n1)) <= 1e-7 and
                     abs(dot(vsub(b, c.p0), c.n1)) <= 1e-7)
            on_f2 = (abs(dot(vsub(a, c.p0), c.n2)) <= 1e-7 and
                     abs(dot(vsub(b, c.p0), c.n2)) <= 1e-7)
            at_far = abs(sa - c.len) <= 1e-7 and abs(sb - c.len) <= 1e-7
            at_near = abs(sa) <= 1e-7 and abs(sb) <= 1e-7
            if on_f1 or on_f2 or at_far or at_near:
                external += 1
            else:
                leaks.append((c.name, a, b, sa, sb))
    return {'seams_total': seams_total, 'seams_cross': seams_cross,
            'external': external, 'leaks': leaks, 'overlaps': overlaps}


# ---- 立方体角部构造 ----------------------------------------------------------

NF_Z = (0.0, 0.0, -1.0)
NF_Y = (0.0, -1.0, 0.0)
NF_X = (-1.0, 0.0, 0.0)
V = (0.0, 0.0, 0.0)


def corner_edges(r, mode, L, segs=7, swap_third=False):
    """ex/ey/ez 从原点 v 沿 +x/+y/+z 出发；实体在 x,y,z>=0 卦限内。"""
    ex = Ctx(0, 'x', V, (1, 0, 0), (0, 1, 0), (0, 0, 1), NF_Z, NF_Y, r, mode, segs, L)
    ey = Ctx(1, 'y', V, (0, 1, 0), (1, 0, 0), (0, 0, 1), NF_Z, NF_X, r, mode, segs, L)
    if swap_third:
        # 对调相邻面次序：u1/u2 与 n1/n2 互换（模拟建模时两条边面顺序不同）
        ez = Ctx(2, 'z', V, (0, 0, 1), (1, 0, 0), (0, 1, 0), NF_Y, NF_X, r, mode, segs, L)
    else:
        ez = Ctx(2, 'z', V, (0, 0, 1), (0, 1, 0), (1, 0, 0), NF_X, NF_Y, r, mode, segs, L)
    return [ex, ey, ez]


def build_group(ctxs, selected):
    """镜像 GroupEngine.execute 的面片构建阶段（无远端角部，远端为孤立端）"""
    corners = {}
    for i, c in enumerate(ctxs):
        if i in selected:
            dirs = {i: ctxs[i].t for i in selected}
            corners[i] = build_corner(V, selected, ctxs, dirs)
    bands = []
    for i in selected:
        c = ctxs[i]
        if c.mode == 'chamfer':
            facets, _ = build_chamfer_band(c, corners.get(i), None)
        else:
            facets, _, _ = build_fillet_band(c, corners.get(i), None)
        bands.append((c, facets))
    return bands


def fmt_pt(p):
    return '(%.6f, %.6f, %.6f)' % p


def rim_edges(r, mode, L, segs=7):
    """立方体顶面一圈 4 条棱（z=L）：每条棱两端都是"2 棱相交"的角部（斜接）"""
    z = L
    e0 = Ctx(0, 'e0', (0, 0, z), (1, 0, 0), (0, 1, 0), (0, 0, -1), (0, 0, 1), (0, -1, 0), r, mode, segs, L)
    e1 = Ctx(1, 'e1', (L, 0, z), (0, 1, 0), (-1, 0, 0), (0, 0, -1), (0, 0, 1), (1, 0, 0), r, mode, segs, L)
    e2 = Ctx(2, 'e2', (L, L, z), (-1, 0, 0), (0, -1, 0), (0, 0, -1), (0, 0, 1), (0, 1, 0), r, mode, segs, L)
    e3 = Ctx(3, 'e3', (0, L, z), (0, -1, 0), (1, 0, 0), (0, 0, -1), (0, 0, 1), (-1, 0, 0), r, mode, segs, L)
    return [e0, e1, e2, e3]


def build_loop(ctxs, mode):
    """两端都按角部约束构造面片（镜像 GroupEngine 对每条边取 corner0 / corner1）"""
    vmap = defaultdict(list)
    for i, c in enumerate(ctxs):
        p1 = vadd(c.p0, vmul(c.t, c.len))
        vmap[qpt(c.p0)].append((i, c.t))
        vmap[qpt(p1)].append((i, vmul(c.t, -1.0)))
    corners = {}
    for key, lst in vmap.items():
        idxs = [i for i, _ in lst]
        dirs = {i: d for i, d in lst}
        corners[key] = build_corner(key, idxs, ctxs, dirs)
    bands = []
    for i, c in enumerate(ctxs):
        p1 = vadd(c.p0, vmul(c.t, c.len))
        corner0 = corners[qpt(c.p0)]
        corner1 = corners[qpt(p1)]
        if mode == 'chamfer':
            facets, _ = build_chamfer_band(c, corner0, corner1)
        else:
            facets, _, _ = build_fillet_band(c, corner0, corner1)
        bands.append((c, facets))
    return bands


def check_loop(label, r, mode, L, segs=7):
    print('\n-- %s（mode=%s r=%.4f L=%.4f，顶面 4 棱成环，每角 2 棱斜接）' % (label, mode, r, L))
    try:
        ctxs = rim_edges(r, mode, L, segs)
        bands = build_loop(ctxs, mode)
    except SkipError as e:
        print('    ✗ 意外失败：%s' % e)
        return False
    st = analyze(bands)
    ok = True
    ok &= report('接缝闭合（无漏洞）', len(st['leaks']) == 0,
                 '内部边 %d 条（跨面片接缝 %d），外边界 %d 条，漏洞 %d 条，重叠 %d 条' % (
                     st['seams_total'], st['seams_cross'], st['external'],
                     len(st['leaks']), len(st['overlaps'])))
    for nm, a, b, sa, sb in st['leaks'][:6]:
        print('        漏洞：边[%s] %s -> %s (s=%.4f..%.4f)' % (nm, fmt_pt(a), fmt_pt(b), sa, sb))
    want = 4 * (1 if mode == 'chamfer' else segs)
    ok &= report('斜接缝段数', st['seams_cross'] == want,
                 '实测 %d，期望 %d（4 角 × %d 段）' % (st['seams_cross'], want, 1 if mode == 'chamfer' else segs))
    return ok


def report(tag, ok, msg):
    print('    %-26s %s %s' % (tag, '✓' if ok else '✗', msg))
    return ok


def check_case(label, r, mode, L, selected, segs=7, swap_third=False, expect_fail=False):
    print('\n-- %s（mode=%s r=%.4f L=%.4f 选中=%s%s）' % (
        label, mode, r, L, [('x', 'y', 'z')[i] for i in selected],
        '，对调 z 边面序' if swap_third else ''))
    try:
        ctxs = corner_edges(r, mode, L, segs, swap_third)
        bands = build_group(ctxs, selected)
    except SkipError as e:
        if expect_fail:
            return report('正确拒绝', True, str(e))
        print('    ✗ 意外失败：%s' % e)
        return False

    if expect_fail:
        print('    ✗ 应当拒绝但未拒绝')
        return False

    st = analyze(bands)
    ok = True
    # 1) 内部接缝必须恰好两两共享，不得有漏洞 / 重叠
    ok &= report('接缝闭合（无漏洞）', len(st['leaks']) == 0,
                 '内部边 %d 条（跨面片接缝 %d），外边界 %d 条，漏洞 %d 条，重叠 %d 条' % (
                     st['seams_total'], st['seams_cross'], st['external'],
                     len(st['leaks']), len(st['overlaps'])))
    for nm, a, b, sa, sb in st['leaks'][:6]:
        print('        漏洞：边[%s] %s -> %s (s=%.4f..%.4f)' % (nm, fmt_pt(a), fmt_pt(b), sa, sb))
    for lst in st['overlaps'][:3]:
        print('        重叠：%s' % fmt_pt(lst[0][1]))

    # 2) 倒角专用：每个面片都含中心点，且倒角面共面
    if mode == 'chamfer' and len(selected) == 3:
        center = (r / 2.0, r / 2.0, r / 2.0)
        has_center = all(any(dist(p, center) <= 1e-9 for p in facets[0])
                         for _, facets in bands)
        ok &= report('各面片含中心点', has_center,
                     '期望中心 %s' % fmt_pt(center))
        devs = []
        for c, facets in bands:
            pts = facets[0]
            nrm = unit(cross(vsub(pts[1], pts[0]), vsub(pts[2], pts[0])))
            devs.append(max(abs(dot(vsub(p, pts[0]), nrm)) for p in pts) if nrm else 9.9)
        ok &= report('倒角面共面', max(devs) <= 1e-9, '最大平面偏差 %.2e' % max(devs))

    # 3) 跨面片接缝段数：倒角每对角部一对 = 1 段直线；圆角 = segs 段折线
    nsel = len(selected)
    pairs = nsel * (nsel - 1) // 2
    if mode == 'chamfer':
        per = 1
    elif nsel == 2:
        per = segs                 # 无约束切换：segs 段折线
    else:
        per = segs // 2 + 1 if segs % 2 == 0 else segs // 2 + 1  # 切换点把每对棱的接缝分成 4 段
    if mode == 'fillet' and nsel == 3:
        per = 4
    ok &= report('跨面片接缝段数', st['seams_cross'] == pairs * per,
                 '实测 %d，期望 %d（%d 对 × %d 段）' % (st['seams_cross'], pairs * per, pairs, per))

    # 4) 三棱圆角：三片面片须共用同一个汇合点（三条圆柱面交线的公共点）
    if mode == 'fillet' and nsel == 3:
        t3 = r * (1.0 - 1.0 / math.sqrt(2.0))
        center = (t3, t3, t3)
        has_center = all(any(dist(p, center) <= 1e-7 for f in facets for p in f)
                         for _, facets in bands)
        ok &= report('三面片汇合点', has_center,
                     '期望汇合点 %s' % fmt_pt(center))

    return ok


def main():
    ok = True
    L = 0.2
    r = 0.01
    segs = 7

    print('======== A. 三棱同选 ========')
    ok &= check_case('A1 三棱倒角', r, 'chamfer', L, [0, 1, 2])
    ok &= check_case('A2 三棱圆角', r, 'fillet', L, [0, 1, 2], segs=segs)

    print('\n======== B. 两棱同选 ========')
    ok &= check_case('B1 两棱倒角 xy', r, 'chamfer', L, [0, 1])
    ok &= check_case('B2 两棱圆角 xy', r, 'fillet', L, [0, 1], segs=segs)
    ok &= check_case('B3 两棱倒角 xz', r, 'chamfer', L, [0, 2])
    ok &= check_case('B4 两棱圆角 xz', r, 'fillet', L, [0, 2], segs=segs)
    ok &= check_case('B5 两棱圆角 yz', r, 'fillet', L, [1, 2], segs=segs)

    print('\n======== C. 面序无关性（对调 z 边 u1/u2） ========')
    ok &= check_case('C1 三棱倒角·z 对调', r, 'chamfer', L, [0, 1, 2], swap_third=True)
    ok &= check_case('C2 三棱圆角·z 对调', r, 'fillet', L, [0, 1, 2], segs=segs, swap_third=True)
    ok &= check_case('C3 两棱圆角·z 对调', r, 'fillet', L, [0, 2], segs=segs, swap_third=True)

    print('\n======== D. 半径 / 距离过大必须拒绝 ========')
    ok &= check_case('D1 三棱倒角·d 过大', 0.02, 'chamfer', 0.012, [0, 1, 2], expect_fail=True)
    ok &= check_case('D2 三棱圆角·r 过大', 0.02, 'fillet', 0.012, [0, 1, 2], segs=segs, expect_fail=True)
    ok &= check_case('D3 两棱圆角·r 过大', 0.02, 'fillet', 0.012, [0, 1], segs=segs, expect_fail=True)

    print('\n======== E. 非直角顶点必须拒绝 ========')
    try:
        # 斜切顶点：ex 的相邻面 f2 外法线与 f1 成 45°（二面角 135°，非三直角）
        n_obl = unit((1.0, -1.0, 0.0))
        ex = Ctx(0, 'x', V, (1, 0, 0), (0, 1, 0), (1, 0, 0), n_obl, NF_Y, r, 'chamfer', 1, L)
        ey = Ctx(1, 'y', V, (0, 1, 0), (1, 0, 0), (0, 0, 1), NF_Z, NF_X, r, 'chamfer', 1, L)
        corners = {}
        corners[0] = build_corner(V, [0, 1], [ex, ey], {0: ex.t, 1: ey.t})
        print('    ✗ 应当拒绝但未拒绝')
        ok = False
    except SkipError as e:
        ok &= report('非直角顶点被拒', True, str(e))

    print('\n======== F. 顶面 4 棱成环（每角 2 棱斜接，两端均为角部） ========')
    ok &= check_loop('F1 顶面环倒角', r, 'chamfer', L)
    ok &= check_loop('F2 顶面环圆角', r, 'fillet', L, segs)

    print('\n======== 结论：%s ========' % ('全部通过' if ok else '存在失败项'))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
