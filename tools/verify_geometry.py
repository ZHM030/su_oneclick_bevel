# -*- coding: utf-8 -*-
"""几何内核数值验证（不连接 SketchUp，纯数学复核）。

把 geometry.rb / bevel_engine.rb 的核心公式（面内偏移方向、平行四边形构造、
角部半空间裁剪、边-面支撑校验）用同样的算法复算一遍，验证两个关键场景：

  A. 立方体竖棱倒角          → 应得到标准矩形倒角面
  B. 已倒角角部上的第三条棱  → 应得到收头四边形（这就是"12 条棱全倒"的关键）

运行：python tools/verify_geometry.py
"""
import math

TOL = 0.002


# ---------- 与 geometry.rb 对应的向量工具 ----------
def vsub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def vadd(a, b):
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2])


def vmul(v, k):
    return (v[0] * k, v[1] * k, v[2] * k)


def dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def cross(a, b):
    return (a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0])


def length(v):
    return math.sqrt(dot(v, v))


def unit(v):
    n = length(v)
    return None if n < 1e-12 else (v[0] / n, v[1] / n, v[2] / n)


def point_at(p, vec, dist):
    return vadd(p, vmul(vec, dist))


def midpoint(a, b):
    return ((a[0] + b[0]) / 2.0, (a[1] + b[1]) / 2.0, (a[2] + b[2]) / 2.0)


# ---------- 与 geometry.rb 对应的多边形工具 ----------
def distance_to_segment(pt, a, b):
    ab = vsub(b, a)
    ln = length(ab)
    if ln < 1e-12:
        return length(vsub(pt, a))
    t = dot(vsub(pt, a), ab) / (ln * ln)
    t = max(0.0, min(1.0, t))
    return length(vsub(pt, vadd(a, vmul(ab, t))))


def clean_polygon(points, tol=TOL):
    pts = []
    for p in points:
        if not pts or length(vsub(pts[-1], p)) > tol:
            pts.append(p)
    if len(pts) > 1 and length(vsub(pts[0], pts[-1])) <= tol:
        pts.pop()
    changed = True
    while changed and len(pts) > 3:
        changed = False
        for i in range(len(pts)):
            a, b, c = pts[i - 1], pts[i], pts[(i + 1) % len(pts)]
            ab, bc = vsub(b, a), vsub(c, b)
            if length(cross(ab, bc)) <= tol * max(length(ab), length(bc), 1.0):
                pts.pop(i)
                changed = True
                break
    return pts


def clip_polygon(points, plane_pt, plane_n, tol=TOL):
    nrm = unit(plane_n)
    if len(points) < 3 or nrm is None:
        return points

    def signed(p):
        return dot(vsub(p, plane_pt), nrm)

    out = []
    prev = points[-1]
    prev_d = signed(prev)
    for cur in points:
        cur_d = signed(cur)
        if cur_d <= tol:
            if prev_d > tol:
                t = prev_d / (prev_d - cur_d)
                out.append(vadd(prev, vmul(vsub(cur, prev), t)))
            out.append(cur)
        elif prev_d <= tol:
            t = prev_d / (prev_d - cur_d)
            out.append(vadd(prev, vmul(vsub(cur, prev), t)))
        prev, prev_d = cur, cur_d
    return clean_polygon(out)


def polygon_area(points):
    if len(points) < 3:
        return 0.0
    origin = points[0]
    total = (0.0, 0.0, 0.0)
    for i in range(1, len(points) - 1):
        total = vadd(total, cross(vsub(points[i], origin), vsub(points[i + 1], origin)))
    return length(total) * 0.5


def on_boundary(face_pts, pt, tol=1e-6):
    for i in range(len(face_pts)):
        a = face_pts[i]
        b = face_pts[(i + 1) % len(face_pts)]
        if distance_to_segment(pt, a, b) <= tol:
            return True
    return False


def inside_face(face_pts, pt, tol=1e-6):
    """共面点是否在多边形内（含边界）：绕向法线 + 各边同侧判定。"""
    nrm = unit(cross(vsub(face_pts[1], face_pts[0]), vsub(face_pts[2], face_pts[0])))
    if abs(dot(vsub(pt, face_pts[0]), nrm)) > 1e-6:
        return False
    for i in range(len(face_pts)):
        a = face_pts[i]
        b = face_pts[(i + 1) % len(face_pts)]
        edge = vsub(b, a)
        if dot(cross(edge, vsub(pt, a)), nrm) < -tol:
            return False
    return True


# ---------- 场景构造 ----------
def inward_direction(face_pts, p0, p1):
    """与 Geo.inward_direction 相同：t × n 的两个方向，取落在面内的那个。"""
    t = unit(vsub(p1, p0))
    nrm = unit(cross(vsub(face_pts[1], face_pts[0]), vsub(face_pts[2], face_pts[0])))
    side = unit(cross(t, nrm))
    mid = midpoint(p0, p1)
    for sign in (1.0, -1.0):
        cand = vmul(side, sign)
        if inside_face(face_pts, point_at(mid, cand, 0.02)):
            return cand
    return None


# ---------- 与 Geo.arc_points 相同的圆弧采样（罗德里格斯公式） ----------
def rotate_about(v, axis, theta):
    k = unit(axis)
    c, s = math.cos(theta), math.sin(theta)
    return vadd(vadd(vmul(v, c), vmul(cross(k, v), s)),
                vmul(k, dot(k, v) * (1.0 - c)))


def arc_points(center, axis, from_pt, to_pt, segments):
    segs = max(2, int(segments))
    s = vsub(from_pt, center)
    e = vsub(to_pt, center)
    axis_u = unit(axis) or (0.0, 0.0, 1.0)
    cs, ce = unit(s), unit(e)
    total = math.atan2(length(cross(cs, ce)), dot(cs, ce))
    sign = 1.0 if dot(cross(s, e), axis_u) >= 0.0 else -1.0
    pts = []
    for i in range(segs + 1):
        if i == 0:
            pts.append(from_pt)
        elif i == segs:
            pts.append(to_pt)
        else:
            pts.append(point_at(center, rotate_about(s, axis_u, sign * total * i / segs), 1.0))
    return pts


def build(strip_a0, strip_a1, strip_b0, strip_b1, t, ext, corner_faces):
    quad = [point_at(strip_a0, t, -ext), point_at(strip_a1, t, ext),
            point_at(strip_b1, t, ext), point_at(strip_b0, t, -ext)]
    poly = quad
    for plane_pt, plane_n in corner_faces:
        poly = clip_polygon(poly, plane_pt, plane_n)
    return clean_polygon(poly)


def check_polygon(name, poly, expect, support):
    ok = True
    if len(poly) != len(expect):
        print('  ✗ %s 顶点数 %d，期望 %d' % (name, len(poly), len(expect)))
        print('    实际：', [tuple(round(c, 4) for c in p) for p in poly])
        return False
    for got, want in zip(poly, expect):
        if length(vsub(got, want)) > 1e-6:
            ok = False
            print('  ✗ %s 顶点不匹配：%s vs %s' % (name, got, want))
    for i in range(len(poly)):
        a = poly[i]
        b = poly[(i + 1) % len(poly)]
        mid = midpoint(a, b)
        hits = [f for f in support if inside_face(f, mid)]
        if not hits:
            ok = False
            print('  ✗ %s 第 %d 条边中点不在任何面上：%s' % (name, i + 1, mid))
            continue
        if not any(on_boundary(f, a, 1e-6) and on_boundary(f, b, 1e-6) for f in hits):
            ok = False
            print('  ✗ %s 第 %d 条边端点不在支撑面边界上' % (name, i + 1))
    print(('  ✓ %s' if ok else '  ✗ %s') % name)
    return ok


def main():
    d = 0.2
    ok = True

    # ---- 场景 A：立方体竖棱 (1,1,0)-(1,1,1) ----
    top = [(0.0, 0.0, 1.0), (1.0, 0.0, 1.0), (1.0, 1.0, 1.0), (0.0, 1.0, 1.0)]
    side_x1 = [(1.0, 0.0, 0.0), (1.0, 1.0, 0.0), (1.0, 1.0, 1.0), (1.0, 0.0, 1.0)]
    side_y1 = [(0.0, 1.0, 0.0), (1.0, 1.0, 0.0), (1.0, 1.0, 1.0), (0.0, 1.0, 1.0)]
    bottom = [(0.0, 0.0, 0.0), (0.0, 1.0, 0.0), (1.0, 1.0, 0.0), (1.0, 0.0, 0.0)]

    p0, p1 = (1.0, 1.0, 0.0), (1.0, 1.0, 1.0)
    t = unit(vsub(p1, p0))
    u1 = inward_direction(side_x1, p0, p1)
    u2 = inward_direction(side_y1, p0, p1)
    print('场景 A：竖棱倒角 d=%.2f' % d)
    print('  t=%s u1=%s u2=%s' % (t, u1, u2))
    a0 = point_at(p0, u1, d)
    a1 = point_at(p1, u1, d)
    b0 = point_at(p0, u2, d)
    b1 = point_at(p1, u2, d)
    poly = build(a0, a1, b0, b1, t, 0.8, [((0.0, 0.0, 1.0), (0.0, 0.0, 1.0)),
                                           ((0.0, 0.0, 0.0), (0.0, 0.0, -1.0))])
    expect = [(1.0, 1.0 - d, 0.0), (1.0, 1.0 - d, 1.0),
              (1.0 - d, 1.0, 1.0), (1.0 - d, 1.0, 0.0)]
    ok &= check_polygon('倒角面 = 标准矩形', poly, expect, [side_x1, side_y1, bottom, top])
    print('  面积 %.4f，期望 %.4f（= d×√2×边长）' % (polygon_area(poly), d * math.sqrt(2.0)))

    # ---- 场景 B：已倒角角部上的第三条棱 ----
    print('\n场景 B：已倒角角部上的顶棱（收头）')
    top_cut = [(0.0, 0.0, 1.0), (1.0, 0.0, 1.0), (1.0, 1.0 - d, 1.0),
               (1.0 - d, 1.0, 1.0), (0.0, 1.0, 1.0)]
    side_cut = [(1.0, 0.0, 0.0), (1.0, 1.0 - d, 0.0), (1.0, 1.0 - d, 1.0), (1.0, 0.0, 1.0)]
    chamfer_v = [(1.0, 1.0 - d, 0.0), (1.0, 1.0 - d, 1.0),
                 (1.0 - d, 1.0, 1.0), (1.0 - d, 1.0, 0.0)]
    end_y0 = [(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (1.0, 0.0, 1.0), (0.0, 0.0, 1.0)]

    q0, q1 = (1.0, 0.0, 1.0), (1.0, 1.0 - d, 1.0)
    t2 = unit(vsub(q1, q0))
    v1 = inward_direction(top_cut, q0, q1)
    v2 = inward_direction(side_cut, q0, q1)
    print('  t=%s u1=%s u2=%s' % (t2, v1, v2))
    c0 = point_at(q0, v1, d)
    c1 = point_at(q1, v1, d)
    d0 = point_at(q0, v2, d)
    d1 = point_at(q1, v2, d)
    poly2 = build(c0, c1, d0, d1, t2, 0.8,
                  [((1.0 - d, 1.0, 0.0), (1.0, 1.0, 0.0)),
                   ((0.0, 0.0, 0.0), (0.0, -1.0, 0.0))])
    expect2 = [(1.0 - d, 0.0, 1.0), (1.0 - d, 1.0, 1.0),
               (1.0, 1.0 - d, 1.0 - d), (1.0, 0.0, 1.0 - d)]
    ok &= check_polygon('收头倒角面 = 四边形', poly2, expect2,
                        [top_cut, side_cut, chamfer_v, end_y0])

    # ---- 场景 C：圆角参数 ----
    print('\n场景 C：圆角半径 / 切点 / 圆心')
    theta = math.pi / 2
    radius = 0.2
    d_t = radius / math.tan(theta / 2)
    dist_c = radius / math.sin(theta / 2)
    center = point_at(p0, unit(vadd(u1, u2)), dist_c)
    print('  90° 棱：切点距边 %.4f（应为 %.4f），圆心距边 %.4f' % (d_t, radius, dist_c))
    t1 = point_at(p0, u1, d_t)
    t2 = point_at(p0, u2, d_t)
    e1 = abs(length(vsub(t1, center)) - radius) < 1e-9
    e2 = abs(length(vsub(t2, center)) - radius) < 1e-9
    print('  切点到圆心距离：%s / %s' % ('✓ 等于半径' if e1 else '✗ 异常',
                                       '✓ 等于半径' if e2 else '✗ 异常'))
    ok &= e1 and e2

    # ---- 场景 D：圆弧采样（罗德里格斯旋转，不依赖 Transformation.rotation）----
    print('\n场景 D：圆弧采样（自实现绕轴旋转）')
    segs = 7
    axis = t                      # 沿棱方向的轴
    from_pt = t1                  # 面 1 上的切点
    to_pt = t2                    # 面 2 上的切点
    arc = arc_points(center, axis, from_pt, to_pt, segs)
    radii = [length(vsub(p, center)) for p in arc]
    drift = max(abs(r - radius) for r in radii)
    print('  %d 段 → %d 点；半径漂移 %.3e（应 < 1e-12）' % (segs, len(arc), drift))
    ok &= drift < 1e-12
    ok &= length(vsub(arc[0], from_pt)) < 1e-12 and length(vsub(arc[-1], to_pt)) < 1e-12
    print('  端点：%s' % ('✓ 与两个切点重合' if ok else '✗ 端点不重合'))
    steps = [length(vsub(arc[i + 1], arc[i])) for i in range(segs)]
    spread = max(steps) - min(steps)
    print('  步长 %.6f~%.6f，极差 %.3e（应 ≈ 0）' % (min(steps), max(steps), spread))
    ok &= spread < 1e-12
    # 每段弦长应为 2R·sin(θ/2/segs)，与 build_fillet_cut 的 arc_segment 公式一致
    expect_step = 2.0 * radius * math.sin((math.pi / 2) / segs / 2.0)
    ok &= abs(sum(steps) / len(steps) - expect_step) < 1e-12
    print('  平均弦长 %.6f，公式值 %.6f %s'
          % (sum(steps) / len(steps), expect_step, '✓' if abs(sum(steps) / len(steps) - expect_step) < 1e-12 else '✗'))

    # ---- 场景 E：报告里那 4 条顶棱之一（水平棱，两侧为顶面 + 侧面）----
    print('\n场景 E：顶棱倒角 d=10 mm（复现报错的那类边）')
    dmm = 10.0
    top_face = [(517.0, 465.0, 490.0), (1069.0, 465.0, 490.0),
                (1069.0, 937.0, 490.0), (517.0, 937.0, 490.0)]
    side_y = [(517.0, 465.0, 0.0), (1069.0, 465.0, 0.0),
              (1069.0, 465.0, 490.0), (517.0, 465.0, 490.0)]
    side_x1 = [(517.0, 465.0, 0.0), (517.0, 937.0, 0.0),
               (517.0, 937.0, 490.0), (517.0, 465.0, 490.0)]
    side_x2 = [(1069.0, 465.0, 0.0), (1069.0, 937.0, 0.0),
               (1069.0, 937.0, 490.0), (1069.0, 465.0, 490.0)]

    e0, e1 = (517.0, 465.0, 490.0), (1069.0, 465.0, 490.0)
    te = unit(vsub(e1, e0))
    w1 = inward_direction(top_face, e0, e1)     # 顶面内 → +y
    w2 = inward_direction(side_y, e0, e1)       # 侧面内 → -z
    print('  t=%s u1=%s u2=%s' % (te, w1, w2))
    if w1 is None or w2 is None:
        print('  ✗ 面内方向求解失败')
        return 1
    fa0 = point_at(e0, w1, dmm)
    fa1 = point_at(e1, w1, dmm)
    fb0 = point_at(e0, w2, dmm)
    fb1 = point_at(e1, w2, dmm)
    poly3 = build(fa0, fa1, fb0, fb1, te, 40.0,
                  [((517.0, 465.0, 0.0), (-1.0, 0.0, 0.0)),
                   ((1069.0, 465.0, 0.0), (1.0, 0.0, 0.0))])
    expect3 = [(517.0, 475.0, 490.0), (1069.0, 475.0, 490.0),
               (1069.0, 465.0, 480.0), (517.0, 465.0, 480.0)]
    ok &= check_polygon('顶棱倒角面 = 45° 矩形', poly3, expect3,
                        [top_face, side_y, side_x1, side_x2])
    area3 = polygon_area(poly3)
    print('  面积 %.1f mm²，期望 %.1f（= d×√2×边长）'
          % (area3, dmm * math.sqrt(2.0) * 552.0))
    ok &= abs(area3 - dmm * math.sqrt(2.0) * 552.0) < 1.0

    print('\n结论：%s' % ('全部通过' if ok else '存在失败项'))
    return 0 if ok else 1


if __name__ == '__main__':
    raise SystemExit(main())
