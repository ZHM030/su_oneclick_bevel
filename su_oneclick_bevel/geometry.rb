# encoding: UTF-8
#-----------------------------------------------------------------------------
# 几何工具层（纯数学）
#
# 设计约束（重要）：
#   本文件对 SketchUp API 的依赖降到最低，只使用 Geom::Point3d / Geom::Vector3d
#   的 .x / .y / .z 三个读取器，以及 Face#normal / Face#plane / Face#classify_point /
#   Face#edges / Face#vertices 这几个必需的面查询。
#
#   原因：SketchUp 里 Length × 数字 的结果会退化成普通 Float（见官方
#   《Lengths and Units》），Vector3d#length 返回的又是 Length。一旦两者混用，
#   就会在运行时冒出 "undefined method 'length' for 0.0:Float" 这类错误。
#   因此长度、点积、叉积、单位化、绕轴旋转全部在这里用自己的实现，
#   保证返回的永远是纯 Ruby 的 Float / Vector3d，不依赖 API 的返回类型约定。
#
# 不修改模型，便于单独推理与数值复核。
# 单位：SketchUp 内部长度单位是英寸，本文件所有常数都以英寸计。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Geo
    # 共面 / 重合判断容差：0.002 英寸 ≈ 0.05 mm
    TOL = 0.002

    # 允许处理的最短边长：0.0005 英寸 ≈ 0.013 mm
    LEN_TOL = 0.0005

    # 判定"面内探测点"距离：0.02 英寸 ≈ 0.5 mm。
    # 只用于 classify_point 的方向判定，不参与成品几何位置。
    PROBE = 0.02

    # 视为"零向量"的阈值
    EPS = 1.0e-12

    module_function

    # ---- 最底层的向量数学（只用 .x / .y / .z）----------------------------

    def xyz(obj)
      [obj.x.to_f, obj.y.to_f, obj.z.to_f]
    end

    def vnew(x, y, z)
      Geom::Vector3d.new(x.to_f, y.to_f, z.to_f)
    end

    def pnew(x, y, z)
      Geom::Point3d.new(x.to_f, y.to_f, z.to_f)
    end

    # 向量长度，返回纯 Float（不依赖 Vector3d#length 的 Length 返回）
    def vlen(vec)
      return 0.0 if vec.nil?
      return 0.0 unless vec.respond_to?(:x)
      x, y, z = xyz(vec)
      Math.sqrt(x * x + y * y + z * z)
    end

    def dot(a, b)
      return 0.0 if a.nil? || b.nil?
      ax, ay, az = xyz(a)
      bx, by, bz = xyz(b)
      ax * bx + ay * by + az * bz
    end

    def cross(a, b)
      return nil if a.nil? || b.nil?
      ax, ay, az = xyz(a)
      bx, by, bz = xyz(b)
      vnew(ay * bz - az * by,
           az * bx - ax * bz,
           ax * by - ay * bx)
    end

    def scale(vec, k)
      return nil if vec.nil?
      x, y, z = xyz(vec)
      vnew(x * k, y * k, z * k)
    end

    def vadd(a, b)
      ax, ay, az = xyz(a)
      bx, by, bz = xyz(b)
      vnew(ax + bx, ay + by, az + bz)
    end

    def vsub(a, b)
      ax, ay, az = xyz(a)
      bx, by, bz = xyz(b)
      vnew(ax - bx, ay - by, az - bz)
    end

    # 安全的单位化，退化向量返回 nil
    def unit(vec)
      return nil if vec.nil?
      len = vlen(vec)
      return nil if len < EPS
      x, y, z = xyz(vec)
      vnew(x / len, y / len, z / len)
    end

    # 两向量夹角（弧度，0..π）。用自己的 atan2 公式，不依赖 angle_between
    def angle_radians(a, b)
      ua = unit(a)
      ub = unit(b)
      return 0.0 if ua.nil? || ub.nil?
      c = cross(ua, ub)
      Math.atan2(vlen(c), dot(ua, ub))
    end

    def angle_deg(a, b)
      angle_radians(a, b) * 180.0 / Math::PI
    end

    # 绕单位轴 axis 把向量 v 旋转 theta（罗德里格斯公式），theta 为弧度
    def rotate(vec, axis, theta)
      k = unit(axis)
      return vec if k.nil?
      c = Math.cos(theta)
      s = Math.sin(theta)
      kxv = cross(k, vec)
      kdv = dot(k, vec)
      # v*cos + (k×v)*sin + k*(k·v)*(1-cos)
      term1 = scale(vec, c)
      term2 = scale(kxv, s)
      term3 = scale(k, kdv * (1.0 - c))
      vadd(vadd(term1, term2), term3)
    end

    # ---- 点 -----------------------------------------------------------------

    def midpoint(a, b)
      pnew((a.x.to_f + b.x.to_f) * 0.5,
           (a.y.to_f + b.y.to_f) * 0.5,
           (a.z.to_f + b.z.to_f) * 0.5)
    end

    def point_at(point, vec, dist)
      pnew(point.x.to_f + vec.x.to_f * dist,
           point.y.to_f + vec.y.to_f * dist,
           point.z.to_f + vec.z.to_f * dist)
    end

    def vector_between(from, to)
      vnew(to.x.to_f - from.x.to_f,
           to.y.to_f - from.y.to_f,
           to.z.to_f - from.z.to_f)
    end

    def edge_direction(edge)
      unit(vector_between(edge.start.position, edge.end.position))
    end

    def distance(a, b)
      vlen(vector_between(a, b))
    end

    # 点到线段距离
    def distance_to_segment(pt, a, b)
      ab = vector_between(a, b)
      len = vlen(ab)
      return distance(pt, a) if len < EPS
      ap = vector_between(a, pt)
      t = dot(ap, ab) / (len * len)
      t = 0.0 if t < 0.0
      t = 1.0 if t > 1.0
      distance(pt, point_at(a, unit(ab), t * len))
    end

    # 点是否落在线段上
    def on_segment?(pt, a, b, tol = TOL)
      distance_to_segment(pt, a, b) <= tol
    end

    # ---- 面查询 -------------------------------------------------------------

    # 点是否在面内（含边界）
    def inside_face?(face, pt)
      code = face.classify_point(pt)
      code == Sketchup::Face::PointInside ||
        code == Sketchup::Face::PointOnEdge ||
        code == Sketchup::Face::PointOnVertex
    end

    # 点是否严格落在面的边界上（含顶点）
    def on_face_boundary?(face, pt, tol = TOL)
      face.edges.any? { |e| on_segment?(pt, e.start.position, e.end.position, tol) }
    end

    # 面的平面性偏差（英寸）：以 face.normal 为法线、任一顶点为基准，
    # 取所有顶点到该平面的最大有符号距离。
    #
    # 刻意不使用 Face#plane —— 它返回的是平面方程系数 Array(Float,Float,Float,Float)
    # [a, b, c, d]（ax+by+cz+d=0），不是 [点, 法线]。水平面上 a=b=0，
    # 把系数当向量用会直接得到 0 / nil。
    def face_deviation(face)
      nrm = unit(face.normal)
      return nil if nrm.nil?
      pts = face.vertices.map { |v| v.position }
      return nil if pts.length < 3
      base = pts[0]
      pts.map { |p| dot(vector_between(base, p), nrm).abs }.max
    end

    # 面的平面性检查（SketchUp 允许存在非平面面，这类面无法可靠处理）
    def planar_face?(face)
      dev = face_deviation(face)
      !dev.nil? && dev <= TOL
    end

    # 面上的一点（用于构造裁剪平面），保证落在该面所在的平面上
    def face_point(face)
      vertex = face.vertices[0]
      vertex.nil? ? nil : vertex.position
    end

    # 面的法线（单位化），无效返回 nil
    def face_normal(face)
      unit(face.normal)
    end

    # 面内、垂直于边的单位方向；返回指向面内部的向量。
    # 用探测点 + classify_point 判定，不依赖面的绕向约定。
    def inward_direction(face, edge)
      dir = edge_direction(edge)
      nrm = face_normal(face)
      return nil if dir.nil? || nrm.nil?
      side = unit(cross(dir, nrm))
      return nil if side.nil?
      mid = midpoint(edge.start.position, edge.end.position)
      probe = [PROBE, edge.length.to_f * 0.05].max
      [1.0, -1.0].each do |sign|
        cand = scale(side, sign)
        return cand if inside_face?(face, point_at(mid, cand, probe))
      end
      nil
    end

    # 边在某个面的绕向中对应的方向 d，使 n × d = inward（面内部位于 d 的左侧）
    def loop_direction(face, inward, nrm)
      unit(cross(inward, nrm))
    end

    # ---- 多边形 -------------------------------------------------------------

    # 平面裁剪（Sutherland–Hodgman，三维但保持共面）
    # 保留 (p - plane_pt) · plane_n <= tol 的一侧
    def clip_polygon(points, plane_pt, plane_n, tol = TOL)
      return points if points.length < 3
      nrm = unit(plane_n)
      return points if nrm.nil?
      signed = lambda do |p|
        dot(vector_between(plane_pt, p), nrm)
      end
      out = []
      prev = points[-1]
      prev_d = signed.call(prev)
      points.each do |cur|
        cur_d = signed.call(cur)
        if cur_d <= tol
          out << cross_point(prev, cur, prev_d, cur_d) if prev_d > tol
          out << cur
        elsif prev_d <= tol
          out << cross_point(prev, cur, prev_d, cur_d)
        end
        prev = cur
        prev_d = cur_d
      end
      clean_polygon(out)
    end

    # 线段与平面的交点（da、db 为两端的有符号距离，必须异号）
    def cross_point(a, b, da, db)
      denom = da - db
      return a if denom.abs < EPS
      t = da / denom
      pnew(a.x.to_f + (b.x.to_f - a.x.to_f) * t,
           a.y.to_f + (b.y.to_f - a.y.to_f) * t,
           a.z.to_f + (b.z.to_f - a.z.to_f) * t)
    end

    # 去掉重复点与共线的中间点
    def clean_polygon(points, tol = TOL)
      pts = []
      points.each do |p|
        pts << p if pts.empty? || distance(pts[-1], p) > tol
      end
      pts.pop if pts.length > 1 && distance(pts[0], pts[-1]) <= tol
      return pts if pts.length < 3

      changed = true
      while changed && pts.length > 3
        changed = false
        pts.each_index do |i|
          a = pts[(i - 1) % pts.length]
          b = pts[i]
          c = pts[(i + 1) % pts.length]
          ab = vector_between(a, b)
          bc = vector_between(b, c)
          cr = cross(ab, bc)
          limit = tol * [vlen(ab), vlen(bc), 1.0].max
          next unless vlen(cr) <= limit
          pts.delete_at(i)
          changed = true
          break
        end
      end
      pts
    end

    # 三维共面多边形面积
    def polygon_area(points)
      return 0.0 if points.length < 3
      origin = points[0]
      sx = 0.0
      sy = 0.0
      sz = 0.0
      (1...(points.length - 1)).each do |i|
        cr = cross(vector_between(origin, points[i]),
                   vector_between(origin, points[i + 1]))
        sx += cr.x
        sy += cr.y
        sz += cr.z
      end
      vlen(vnew(sx, sy, sz)) * 0.5
    end

    def polygon_centroid(points)
      n = points.length
      return nil if n.zero?
      sx = 0.0
      sy = 0.0
      sz = 0.0
      points.each do |p|
        sx += p.x.to_f
        sy += p.y.to_f
        sz += p.z.to_f
      end
      pnew(sx / n, sy / n, sz / n)
    end

    # ---- 圆弧 ---------------------------------------------------------------

    # 圆弧采样：以 axis 为轴、center 为圆心，从 from_pt 转到 to_pt。
    # 旋转用罗德里格斯公式自行计算，不依赖 Transformation.rotation 与 Point3d#transform。
    def arc_points(center, axis, from_pt, to_pt, segments, _radius = nil)
      segs = segments.to_i
      segs = 2 if segs < 2
      s = vector_between(center, from_pt)
      e = vector_between(center, to_pt)
      axis_u = unit(axis) || vnew(0, 0, 1)
      total = angle_radians(s, e)
      # 旋转方向：以 axis 为正向时，(s × e)·axis ≥ 0 表示正向旋转
      sign = dot(cross(s, e), axis_u) >= 0.0 ? 1.0 : -1.0
      pts = []
      (0..segs).each do |i|
        if i.zero?
          pts << from_pt
        elsif i == segs
          pts << to_pt
        else
          theta = sign * total * i / segs
          rotated = rotate(s, axis_u, theta)
          pts << point_at(center, rotated, 1.0)
        end
      end
      pts
    end

    # ---- 其它 ---------------------------------------------------------------

    # 两个轴对齐包围盒是否相交（Geom::BoundingBox 没有 intersect? 方法，
    # 只有 intersect 返回新盒，这里直接比较边界更直观）
    def boxes_overlap?(a, b, tol = TOL)
      return false if a.nil? || b.nil?
      return false if a.empty? || b.empty?
      amin = a.min
      amax = a.max
      bmin = b.min
      bmax = b.max
      return false if amax.x < bmin.x - tol || bmax.x < amin.x - tol
      return false if amax.y < bmin.y - tol || bmax.y < amin.y - tol
      return false if amax.z < bmin.z - tol || bmax.z < amin.z - tol
      true
    end

    # 线段是否整段落在面内（用于半径 / 距离是否超出相邻面的预检）
    def segment_within_face?(face, a, b, samples = 4)
      (0..samples).each do |i|
        t = i.to_f / samples
        pt = pnew(a.x.to_f + (b.x.to_f - a.x.to_f) * t,
                  a.y.to_f + (b.y.to_f - a.y.to_f) * t,
                  a.z.to_f + (b.z.to_f - a.z.to_f) * t)
        return false unless inside_face?(face, pt)
      end
      true
    end
  end
end
