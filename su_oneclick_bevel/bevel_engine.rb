# encoding: UTF-8
#-----------------------------------------------------------------------------
# 倒角 / 圆角几何引擎
#
# 核心思想（不使用任何布尔运算，因此不依赖 SketchUp Pro 的实体工具）：
#
#   1. 由边的两个相邻面求"面内偏移方向"，得到两条偏移线；
#   2. 由两条偏移线构成倒角面（必然是平行四边形），圆角则由圆弧折线构成 N 个面；
#   3. 把倒角面的每条边都作为独立线条画到模型里 —— 线条两端都落在既有面的边界上，
#      SketchUp 会自动把相邻面切分开（这是 SketchUp 的原生行为，不需要布尔）；
#   4. 从原始边出发做拓扑洪泛：跨面扩散，但被刚画的边界线阻断。
#      能到达的面正好是"该被切除的角部区域"，删除之；
#   5. 清理孤立边、补材质与图层、圆角面平滑。
#
# 这样做的好处：
#   * 只做"画线 + 删面"，是 SketchUp 最稳定的原生操作，不会出现布尔运算换掉对象、
#     丢材质、丢属性、破坏组层级的问题；
#   * 组 / 组件层级完全不动（只在其 definition.entities 内部作业）；
#   * 天然支持同一顶点已有多条倒角的情况（第三个方向的边也能正确收头）。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  # 可预期的"跳过"（不修改模型，只记录原因）
  class SkipError < StandardError; end

  # 执行期的严重失败（会整体撤销，避免留下半成品）
  class CutError < StandardError; end

  module Engine
    # 单条边最多允许删除的面数，防止异常情况下大面积误删
    MAX_DOOMED_FACES = 600

    # 端点允许的最大相邻面数
    MAX_FACES_AT_VERTEX = 8

    module_function

    # ---- 对外入口 ---------------------------------------------------------

    # 倒角：dist 为沿相邻面从原始边量取的距离
    def chamfer(edge, dist, opts = {})
      ctx = prepare(edge, opts)
      cut = build_chamfer_cut(ctx, dist.to_f)
      apply_cut(ctx, cut, opts)
      true
    end

    # 圆角：radius 为圆角半径，segments 为圆弧分段数
    def fillet(edge, radius, segments, opts = {})
      ctx = prepare(edge, opts)
      cut = build_fillet_cut(ctx, radius.to_f, segments.to_i, opts)
      apply_cut(ctx, cut, opts.merge(:fillet => true))
      true
    end

    # ---- 前置校验 ---------------------------------------------------------

    def prepare(edge, opts = {})
      unless edge.is_a?(Sketchup::Edge) && edge.valid?
        raise SkipError, '对象不是边或已被删除'
      end
      raise SkipError, '边长接近 0' if edge.length < Geo::LEN_TOL
      raise SkipError, '圆弧 / 曲线上的边（请先炸开曲线）' if edge.curve && opts[:skip_curves] != false

      faces = edge.faces
      raise SkipError, '孤立线（不属于任何面）' if faces.empty?
      raise SkipError, '被 3 个及以上面共用（非流形边）' if faces.length > 2
      raise SkipError, '开放边（只属于 1 个面），无法确定实体内部' if faces.length < 2

      f1, f2 = faces
      dev1 = Geo.face_deviation(f1)
      dev2 = Geo.face_deviation(f2)
      if dev1.nil? || dev2.nil? || dev1 > Geo::TOL || dev2 > Geo::TOL
        worst = [dev1, dev2].compact.max || 0.0
        raise SkipError, "相邻面不是平面（最大偏差 #{format('%.3f mm', worst.to_mm)}，" \
                         "上限 #{format('%.3f mm', Geo::TOL.to_mm)}）"
      end

      n1 = Geo.face_normal(f1)
      n2 = Geo.face_normal(f2)
      raise SkipError, '相邻面法线无效' if n1.nil? || n2.nil?

      angle_deg = Geo.angle_deg(n1, n2)
      raise SkipError, '相邻面共面（没有夹角，无需处理）' if angle_deg < 2.0
      raise SkipError, '相邻面接近共面（夹角过小）' if angle_deg > 178.0

      u1 = Geo.inward_direction(f1, edge)
      u2 = Geo.inward_direction(f2, edge)
      raise SkipError, '相邻面过窄，无法确定面内偏移方向' if u1.nil? || u2.nil?

      d1 = Geo.loop_direction(f1, u1, n1)
      raise SkipError, '方向计算失败' if d1.nil?
      unless Geo.dot(Geo.cross(n1, n2), d1) > 0.0
        raise SkipError, '凹边（本插件不生成材料，已跳过）'
      end

      v0 = edge.start
      v1 = edge.end
      if v0.faces.length > MAX_FACES_AT_VERTEX || v1.faces.length > MAX_FACES_AT_VERTEX
        raise SkipError, "端点交汇面过多（>#{MAX_FACES_AT_VERTEX}），拓扑过于复杂"
      end

      corner_faces = (v0.faces + v1.faces).uniq.reject { |f| f == f1 || f == f2 }

      {
        :edge => edge,
        :ents => container_entities(edge),
        :f1 => f1,
        :f2 => f2,
        :n1 => n1,
        :n2 => n2,
        :u1 => u1,
        :u2 => u2,
        :p0 => v0.position,
        :p1 => v1.position,
        :v0 => v0,
        :v1 => v1,
        :t => Geo.edge_direction(edge),
        :len => edge.length,
        :corner_faces => corner_faces
      }
    end

    # 边所在的实体集合（Sketchup::Entities）。
    #
    # 注意：Entity#parent 返回的是"所有者对象"，可能是 Model、Group、
    # ComponentInstance 或 ComponentDefinition —— 不是 Entities 集合本身。
    # 直接把它当集合用（parent.add_line）会抛 NoMethodError。
    def container_entities(edge)
      Targets.container_of(edge)
    end

    # ---- 倒角面构造 -------------------------------------------------------

    def build_chamfer_cut(ctx, dist)
      raise SkipError, '距离必须大于 0' unless dist > Geo::LEN_TOL
      # 小于 0.05 mm 的偏移在 SketchUp 里已接近几何精度极限，切分可能不闭合
      raise SkipError, "距离过小（#{fmt_length(dist)} < 0.05 mm）" if dist < 0.002

      t = ctx[:t]
      a0 = Geo.point_at(ctx[:p0], ctx[:u1], dist)
      a1 = Geo.point_at(ctx[:p1], ctx[:u1], dist)
      b0 = Geo.point_at(ctx[:p0], ctx[:u2], dist)
      b1 = Geo.point_at(ctx[:p1], ctx[:u2], dist)

      unless Geo.segment_within_face?(ctx[:f1], a0, a1) &&
             Geo.segment_within_face?(ctx[:f2], b0, b1)
        raise SkipError, "距离 #{fmt_length(dist)} 超出相邻面的范围"
      end

      # 沿边方向必须外延得足够远：同一顶点已有倒角时，"自然收头"位置会落在原始端点
      # 之外约一个距离的位置，外延不足会切出悬空短边。多余部分由角部平面裁剪掉。
      ext = [ctx[:len] * 0.02, dist * 4.0, Geo::TOL * 20.0].max
      quad = [
        Geo.point_at(a0, t, -ext),
        Geo.point_at(a1, t, ext),
        Geo.point_at(b1, t, ext),
        Geo.point_at(b0, t, -ext)
      ]

      box = Geom::BoundingBox.new
      quad.each { |pt| box.add(pt) }

      poly = quad
      clip_faces = ctx[:corner_faces].select do |f|
        f.valid? && Geo.boxes_overlap?(f.bounds, box)
      end
      clip_faces.each do |face|
        nrm = Geo.face_normal(face)
        next if nrm.nil?
        # 与该边相邻的两个面本身不参与裁剪（它们就是倒角面的来源面）
        next if Geo.vlen(Geo.cross(nrm, ctx[:n1])) < 1.0e-6
        next if Geo.vlen(Geo.cross(nrm, ctx[:n2])) < 1.0e-6
        pt = Geo.face_point(face)
        next if pt.nil?
        # 让法线背离倒角面所在的一侧，保证裁剪保留倒角面本身：
        # 这样不依赖面的正反（用户可能翻转过面），也不会因为 Face#plane 的
        # 系数约定而算错平面。
        center = Geo.polygon_centroid(poly)
        if center && Geo.dot(Geo.vector_between(pt, center), nrm) > 0.0
          nrm = Geo.scale(nrm, -1.0)
        end
        poly = Geo.clip_polygon(poly, pt, nrm)
        raise SkipError, '角部平面裁剪后没有有效区域' if poly.length < 3
      end

      poly = Geo.clean_polygon(poly)
      if poly.length < 3 || Geo.polygon_area(poly) < Geo::TOL * Geo::LEN_TOL * 4.0
        raise SkipError, '倒角面退化（面积接近 0）'
      end

      verify_support!(ctx, poly)

      outward = Geo.unit(Geo.vadd(ctx[:n1], ctx[:n2]))
      {
        :boundary => [poly + [poly[0]]],
        :facets => [poly],
        :outward => [outward]
      }
    end

    # 倒角面的每条边都必须：落在实体的某个面上、两端都在该面边界上（这样才能把面切开），
    # 并且整圈必须同时接触两个相邻面。同一顶点已有倒角时，端点会落在既有倒角面上，
    # 这一圈校验正是判断"能否正确收头"的依据。
    def verify_support!(ctx, poly)
      supported = ctx[:corner_faces] + [ctx[:f1], ctx[:f2]]
      on_f1 = false
      on_f2 = false
      poly.each_index do |i|
        a = poly[i]
        b = poly[(i + 1) % poly.length]
        mid = Geo.midpoint(a, b)
        candidates = supported.select { |f| f.valid? && Geo.inside_face?(f, mid) }
        if candidates.empty?
          raise SkipError, '倒角面的边没有落在实体面上（角部结构不受支持）'
        end
        splittable = candidates.any? do |f|
          Geo.on_face_boundary?(f, a) && Geo.on_face_boundary?(f, b)
        end
        unless splittable
          raise SkipError, '倒角面的边无法切分相邻面（端点不在面边界上）'
        end
        on_f1 = true if candidates.include?(ctx[:f1])
        on_f2 = true if candidates.include?(ctx[:f2])
      end
      raise SkipError, '倒角面没有同时与两个相邻面相接' unless on_f1 && on_f2
    end

    # ---- 圆角面构造 -------------------------------------------------------

    def build_fillet_cut(ctx, radius, segments, _opts = {})
      raise SkipError, '半径必须大于 0' unless radius > Geo::LEN_TOL

      segs = segments
      segs = 2 if segs < 2
      raise SkipError, '分段数过大（上限 48）' if segs > 48

      n1 = ctx[:n1]
      n2 = ctx[:n2]
      theta = Math::PI - Geo.angle_radians(n1, n2)
      if theta < 5.0 * Math::PI / 180.0 || theta > 175.0 * Math::PI / 180.0
        raise SkipError, '相邻面夹角接近 0° 或 180°，无法生成圆角'
      end

      # 弧段过短时段线会退化，宁可跳过也不留下不闭合的结果
      arc_segment = 2.0 * radius * Math.sin(theta / segs / 2.0)
      if arc_segment < 0.002
        raise SkipError, "圆角弧段过短（#{fmt_length(arc_segment)}），请增大半径或减少分段数"
      end

      half = theta / 2.0
      tan_half = Math.tan(half)
      sin_half = Math.sin(half)
      if tan_half.abs < 1.0e-6 || sin_half.abs < 1.0e-6
        raise SkipError, '夹角计算异常，无法生成圆角'
      end

      d_t = radius / tan_half      # 切点距原始边（沿面量取）
      dist_c = radius / sin_half   # 圆心距原始边（沿角平分线）
      if d_t < 0.002
        raise SkipError, "半径过小（切点距边仅 #{fmt_length(d_t)}）"
      end

      u1 = ctx[:u1]
      u2 = ctx[:u2]
      bis = Geo.unit(Geo.vadd(u1, u2))
      raise SkipError, '内角平分线计算失败' if bis.nil?

      t = ctx[:t]
      t1a = Geo.point_at(ctx[:p0], u1, d_t)
      t1b = Geo.point_at(ctx[:p1], u1, d_t)
      t2a = Geo.point_at(ctx[:p0], u2, d_t)
      t2b = Geo.point_at(ctx[:p1], u2, d_t)

      unless Geo.segment_within_face?(ctx[:f1], t1a, t1b) &&
             Geo.segment_within_face?(ctx[:f2], t2a, t2b)
        raise SkipError, "半径 #{fmt_length(radius)} 超出相邻面的范围"
      end

      [[ctx[:f1], t1a], [ctx[:f1], t1b], [ctx[:f2], t2a], [ctx[:f2], t2b]].each do |face, pt|
        unless Geo.on_face_boundary?(face, pt)
          raise SkipError, "半径 #{fmt_length(radius)} 使切点落在面内部（相邻面过窄）"
        end
      end

      # 圆角要求两端断面为垂直于该边的平面，圆弧折线才能落在端面上
      [ctx[:v0], ctx[:v1]].each do |vertex|
        others = vertex.faces.reject { |f| f == ctx[:f1] || f == ctx[:f2] }
        if others.length != 1
          raise SkipError, '端点为多重面交汇，圆角暂不支持（可改用倒角）'
        end
        nrm = Geo.face_normal(others[0])
        if nrm.nil? || Geo.vlen(Geo.cross(nrm, t)) > 0.05
          raise SkipError, '端面不垂直于该边，圆角暂不支持（可改用倒角）'
        end
      end

      ca = Geo.point_at(ctx[:p0], bis, dist_c)
      cb = Geo.point_at(ctx[:p1], bis, dist_c)
      arc_a = Geo.arc_points(ca, t, t1a, t2a, segs, radius)
      arc_b = Geo.arc_points(cb, t, t1b, t2b, segs, radius)

      tol_r = radius * 0.001 + Geo::TOL
      [t1a, t2a].each { |pt| raise SkipError, '圆角半径计算不一致' if (Geo.distance(pt, ca) - radius).abs > tol_r }
      [t1b, t2b].each { |pt| raise SkipError, '圆角半径计算不一致' if (Geo.distance(pt, cb) - radius).abs > tol_r }

      facets = []
      outward = []
      axis_mid = Geo.midpoint(ca, cb)
      (0...segs).each do |i|
        quad = [arc_a[i], arc_a[i + 1], arc_b[i + 1], arc_b[i]]
        facets << quad
        mid = Geo.polygon_centroid(quad)
        outward << Geo.unit(Geo.vector_between(axis_mid, mid))
      end

      {
        :boundary => [[t1a, t1b], [t2a, t2b], arc_a, arc_b],
        :facets => facets,
        :outward => outward
      }
    end

    # ---- 执行：画线 → 建面 → 洪泛删除 → 清理 → 收尾 -----------------------

    # ---- 写边界线：临时组 + explode -----------------------------------------
    #
    # SketchUp 的 Entities#add_line 只负责"加边"，和界面上的线工具不同：
    # 线落在既有面上时不会把面切开（也不会与面边界求交）。可靠做法（Fredo6 等
    # 插件通用做法）是：先在临时组里建边，再 explode —— 爆炸时 SketchUp 才会
    # 执行线打断与面分割，把切缝真正"画进"原有面上。
    # 返回落在提交线段上的全部当前边（explode 打断后的碎段按几何取回，已去重）

    def stroke_lines(ents, segments)
      segs = unique_segments(segments)
      raise CutError, '没有可写入的边界线' if segs.empty?

      group = ents.add_group
      begin
        ge = group.entities
        segs.each do |a, b|
          edge = ge.add_line(a, b)
          unless edge.is_a?(Sketchup::Edge) && edge.valid?
            raise CutError, '创建倒角 / 圆角边界线失败（线段退化或无法生成）'
          end
        end
        group.explode
      ensure
        # 异常路径下 explode 没能吃掉临时组：显式清掉，避免留在模型里
        if group.valid?
          begin
            ents.erase_entities(group)
          rescue StandardError
            nil
          end
        end
      end

      drawn = []
      pool = ents.grep(Sketchup::Edge)
      segs.each do |a, b|
        # explode 会把"端点落在其它线段/已有顶点上"的线自动打断：提交时的一条
        # 线段可能变成多段 Edge。按几何取回落在该线段上的全部碎段，并校验总
        # 长度覆盖，避免漏掉某段而让洪泛穿过切缝。
        pieces = edges_on_segment(ents, a, b, pool)
        covered = 0.0
        pieces.each { |e| covered += e.length.to_f }
        if pieces.empty? || covered < Geo.distance(a, b) - Geo::TOL * 8.0
          raise CutError, '边界线合并后丢失（无法定位切缝，几何可能不是封闭实体）'
        end
        pieces.each { |e| drawn << e unless drawn.any? { |d| d.entityID == e.entityID } }
      end
      drawn
    end

    # 去重（共享接缝会被相邻面片各提交一次；端点按极小容差视为同一点）
    def unique_segments(segments)
      eps = Geo::LEN_TOL * 0.01
      segs = []
      (segments || []).each do |pair|
        next if pair.nil? || pair.length < 2
        a = pair[0]
        b = pair[1]
        next if a.nil? || b.nil?
        next if Geo.distance(a, b) <= Geo::LEN_TOL
        dup = segs.any? do |s|
          (Geo.distance(s[0], a) <= eps && Geo.distance(s[1], b) <= eps) ||
            (Geo.distance(s[0], b) <= eps && Geo.distance(s[1], a) <= eps)
        end
        segs << [a, b] unless dup
      end
      segs
    end

    # 在 ents 中按几何取回"整条落在有向线段 a→b 上"的全部边（可能多段）。
    # 用途：explode 写入切缝时 SketchUp 会把与已有顶点 / 线段相接的线自动打断，
    # 提交时的一条线段可能变成多段 Edge；也用于原边被打断后重新定位"种子边"。
    # pool 可传入已缓存的 ents.grep(Sketchup::Edge)，批量定位时避免重复扫描。
    # tol 略小于 Geo::TOL：既覆盖 SketchUp 合并顶点（0.001"）带来的位置偏差，
    # 又避免把距离刚好等于 TOL 的相邻平行切缝误收进来。
    def edges_on_segment(ents, a, b, pool = nil, tol = Geo::TOL * 0.7)
      pool ||= ents.grep(Sketchup::Edge)
      ax, ay, az = Geo.xyz(a)
      bx, by, bz = Geo.xyz(b)
      dx = bx - ax
      dy = by - ay
      dz = bz - az
      len = Math.sqrt(dx * dx + dy * dy + dz * dz)
      return [] if len <= Geo::LEN_TOL
      ux = dx / len
      uy = dy / len
      uz = dz / len
      x0 = [ax, bx].min - tol
      x1 = [ax, bx].max + tol
      y0 = [ay, by].min - tol
      y1 = [ay, by].max + tol
      z0 = [az, bz].min - tol
      z1 = [az, bz].max + tol
      result = []
      pool.each do |cand|
        next unless cand.valid?
        s = cand.start.position
        t = cand.end.position
        sx, sy, sz = Geo.xyz(s)
        tx, ty, tz = Geo.xyz(t)
        next if sx < x0 || sx > x1 || sy < y0 || sy > y1 || sz < z0 || sz > z1
        next if tx < x0 || tx > x1 || ty < y0 || ty > y1 || tz < z0 || tz > z1
        next unless on_segment_3d?(sx - ax, sy - ay, sz - az, ux, uy, uz, len, tol)
        next unless on_segment_3d?(tx - ax, ty - ay, tz - az, ux, uy, uz, len, tol)
        result << cand
      end
      result
    end

    # 相对线段起点 a 的偏移 (dx,dy,dz) 是否落在 a 起、方向 u、长 len 的线段上（容差 tol）
    def on_segment_3d?(dx, dy, dz, ux, uy, uz, len, tol)
      proj = dx * ux + dy * uy + dz * uz
      return false if proj < -tol || proj > len + tol
      px = dx - ux * proj
      py = dy - uy * proj
      pz = dz - uz * proj
      Math.sqrt(px * px + py * py + pz * pz) <= tol
    end

    # 线段两端是否都落在某个面上（平面过 pt、法线 nrm）
    def on_plane_segment?(a, b, pt, nrm, tol = Geo::TOL)
      return false if nrm.nil? || pt.nil?
      Geo.dot(Geo.vector_between(pt, a), nrm).abs <= tol &&
        Geo.dot(Geo.vector_between(pt, b), nrm).abs <= tol
    end

    # 对"落在原始面上、但 explode 没把面分开"的切缝调用 find_faces：只处理
    # 恰好贴在 1 个面上的边（补建对侧的面）；已经分开（2 个面）或悬空（0 个面，
    # 交给 split_profile_loops）的一律不动 —— 对"带洞外环 + 内区"结构上的边
    # 调用 find_faces 会造出多余的垃圾面（SketchUp 2026 实测）。
    def split_open_faces(edges)
      (edges || []).each do |e|
        next unless e && e.valid?
        next unless e.faces.length == 1
        begin
          e.find_faces
        rescue StandardError
          nil
        end
      end
    end

    # 在 ents 中找"顶点集合与 pts 相同"的已存在面（用于 explode 已自动建面时复用）
    def find_face_by_points(ents, pts, tol = Geo::TOL * 0.7)
      return nil if pts.nil? || pts.length < 3
      ents.grep(Sketchup::Face).find do |face|
        next false unless face.valid?
        vertices = face.outer_loop.vertices
        next false unless vertices.length == pts.length
        pts.all? do |pt|
          vertices.any? { |v| Geo.distance(v.position, pt) <= tol }
        end
      end
    end

    # 补切"面内封闭切环"：
    #
    # SketchUp 2026 实测：explode 对"整圈都悬在面内部、不与既有边界相接"的封闭
    # 切环不会把所在面切开（典型：立方体顶面 4 条棱成环圆角 / 倒角时，顶面内缩
    # 方环保持悬空，原顶面仍是整块；而端点在面边界上的开放切缝会被正常切开）。
    # 这里把仍不属于任何面的剖面切缝连成图，识别出"每个顶点恰好 2 条边"的封闭环，
    # 对落在既有面内部的环调用 add_face —— SketchUp 会把原面切分成"带洞外环 +
    # 内区"。返回切开的环数。
    def split_profile_loops(ents, edges)
      loose = []
      seen = {}
      (edges || []).each do |e|
        next if e.nil? || !e.valid?
        next unless e.faces.empty?
        next if seen[e.entityID]
        seen[e.entityID] = true
        loose << e
      end
      return 0 if loose.empty?

      inc = {}
      loose.each do |e|
        [e.start, e.end].each do |v|
          entry = (inc[v.entityID] ||= { :vertex => v, :edges => [] })
          entry[:edges] << e
        end
      end

      used = {}
      loops = []
      loose.each do |e|
        next if used[e.entityID]
        sv = inc[e.start.entityID]
        ev = inc[e.end.entityID]
        next unless sv[:edges].length == 2 && ev[:edges].length == 2

        pts = []
        ring_edges = []
        cur_e = e
        cur_vid = e.start.entityID
        closed = false
        limit = loose.length + 2
        loop do
          used[cur_e.entityID] = true
          ring_edges << cur_e
          pts << inc[cur_vid][:vertex].position
          nv = (cur_e.start.entityID == cur_vid) ? cur_e.end : cur_e.start
          nxt = inc[nv.entityID][:edges].find { |x| x.entityID != cur_e.entityID }
          break if nxt.nil?
          cur_vid = nv.entityID
          cur_e = nxt
          if cur_e.entityID == e.entityID && cur_vid == e.start.entityID
            closed = true
            break
          end
          break if pts.length >= limit
        end
        loops << [pts, ring_edges] if closed && pts.length >= 3
      end
      return 0 if loops.empty?

      count = 0
      loops.each do |pts, ring_edges|
        # 环必须落在某个既有面内部（空气中/已有倒角面上的环由后续建面处理）
        mid = Geo.midpoint(pts[0], pts[1])
        hosts = ents.grep(Sketchup::Face)
        host = hosts.any? { |f| f.valid? && Geo.inside_face?(f, mid) }
        next unless host
        face = ents.add_face(pts)
        if face.nil? || !face.valid?
          # 兜底：逐边 find_faces
          ring_edges.each do |re|
            begin
              re.find_faces
            rescue StandardError
              nil
            end
          end
          face = ents.add_face(pts)
        end
        if face.nil? || !face.valid?
          raise CutError, '无法切分原始面上的封闭切缝环（几何可能不是封闭实体）'
        end
        count += 1
      end
      count
    end

    def apply_cut(ctx, cut, opts = {})
      ents = ctx[:ents]
      if ents.nil?
        raise CutError, '无法确定边所在的实体集合（所选的组 / 组件定义可能不可编辑）'
      end

      boundary_segments = []
      cut[:boundary].each do |pts|
        pts.each_cons(2) { |a, b| boundary_segments << [a, b] }
      end
      # 切缝会把 f1 / f2 切开（原 Face 对象随之失效），先把要继承的外观留快照
      ctx[:app] = appearance_of(source_face(ctx))
      drawn = stroke_lines(ents, boundary_segments)

      # 落在两侧原始面上的切缝：先定位；面内封闭切环（explode 不切）用 add_face 补切
      pool = ents.grep(Sketchup::Edge)
      profile_edges = []
      boundary_segments.each do |a, b|
        if on_plane_segment?(a, b, ctx[:p0], ctx[:n1]) || on_plane_segment?(a, b, ctx[:p0], ctx[:n2])
          profile_edges.concat(edges_on_segment(ents, a, b, pool))
        end
      end
      split_profile_loops(ents, profile_edges)
      # 兜底：仍有未切开的剖面切缝时由 find_faces 补建对侧的面。
      # 必须在建面片之前做 —— 建面片后切缝会短暂有 3 个面，find_faces 会造出垃圾面。
      split_open_faces(profile_edges)

      facets = []
      cut[:facets].each_with_index do |pts, index|
        face = ents.add_face(pts)
        if face.nil? || !face.valid?
          # 兼容：explode 若已自动生成同位置的面，直接复用
          face = find_face_by_points(ents, pts)
        end
        if face.nil? || !face.valid?
          raise CutError, "创建倒角面失败（第 #{index + 1} 个面，可能已存在相同面或点退化）"
        end
        facets << face
      end

      facets.each_with_index do |face, i|
        outward = cut[:outward][i]
        face.reverse! if outward && Geo.dot(face.normal, outward) < 0.0
      end

      # 种子边：切缝写入时原边可能被打断成多段，按原始两端点取回当前全部碎段
      seed_edges = edges_on_segment(ents, ctx[:p0], ctx[:p1], pool)
      if seed_edges.empty?
        raise CutError, '原始边在切缝写入后丢失（无法定位待移除的角部区域）'
      end
      doomed = flood_fill(seed_edges, drawn, facets)
      if doomed.nil? || doomed.empty?
        raise CutError, '无法圈定要移除的角部区域（几何可能不是封闭实体）'
      end
      if doomed.length > MAX_DOOMED_FACES
        raise CutError, '待移除面数量异常，已中止以免误删'
      end

      candidates = []
      doomed.each { |f| candidates.concat(f.edges) if f.valid? }
      candidates.concat(drawn)
      candidates.uniq!

      ents.erase_entities(doomed)
      orphans = candidates.select { |e| e.valid? && e.faces.empty? }
      ents.erase_entities(orphans) unless orphans.empty?

      facets.each do |face|
        raise CutError, '倒角面在清理过程中丢失' unless face.valid?
        face.edges.each do |e|
          unless e.valid? && e.faces.length == 2
            raise CutError, '结果不是封闭几何（存在非流形边）'
          end
        end
      end

      apply_appearance(facets, ctx, opts)
      smooth_facets(facets) if opts[:fillet] && opts[:smooth] != false
      facets.length
    end

    # 从原始边出发的拓扑洪泛；跨面扩散但被新画的边界线阻断
    def flood_fill(seed_edges, blocked_edges, protected_faces)
      blocked = {}
      blocked_edges.each { |e| blocked[e.entityID] = true if e.valid? }
      guard = {}
      protected_faces.each { |f| guard[f.entityID] = true }

      seen = {}
      result = []
      queue = []
      seed_edges.each do |seed|
        next unless seed.valid?
        seed.faces.each do |face|
          next unless face.valid?
          next if guard[face.entityID]
          queue << face unless seen[face.entityID]
        end
      end

      until queue.empty?
        face = queue.shift
        next unless face.valid?
        next if seen[face.entityID]
        seen[face.entityID] = true
        result << face
        return nil if result.length > MAX_DOOMED_FACES

        face.edges.each do |edge|
          next unless edge.valid?
          next if blocked[edge.entityID]
          edge.faces.each do |other|
            next if other == face
            next unless other.valid?
            next if seen[other.entityID]
            next if guard[other.entityID]
            queue << other
          end
        end
      end
      result
    end

    # 材质 / 图层继承（优先用切缝写入前的快照，原面被切分失效后仍可继承）
    def apply_appearance(facets, ctx, opts)
      return if opts[:inherit_material] == false
      app = ctx[:app] || appearance_of(source_face(ctx))
      return if app.nil?
      facet_mat = app[:material]
      facet_back = app[:back_material]
      layer = app[:layer]
      facets.each do |face|
        face.material = facet_mat if facet_mat
        face.back_material = facet_back if facet_back
        if layer && layer.valid?
          face.layer = layer
        end
      end
    end

    # 记录一个面的外观（材质 / 背面材质 / 图层）；面失效后快照仍可用。
    # 传入已经是快照的 Hash 时原样返回（避免重复包装）。
    def appearance_of(face)
      return nil if face.nil?
      return face if face.is_a?(Hash)
      {
        :material => face.material,
        :back_material => face.back_material,
        :layer => face.layer
      }
    end

    def source_face(ctx)
      f1 = ctx[:f1]
      f2 = ctx[:f2]
      return f1 if f1.valid? && f1.material
      return f2 if f2.valid? && f2.material
      return f1 if f1.valid?
      f2.valid? ? f2 : nil
    end

    # 圆角面之间的分缝线设为平滑 / 柔化，渲染成圆柱面
    def smooth_facets(facets)
      guard = {}
      facets.each { |f| guard[f.entityID] = true }
      done = {}
      facets.each do |face|
        next unless face.valid?
        face.edges.each do |edge|
          next unless edge.valid?
          next if done[edge.entityID]
          done[edge.entityID] = true
          shared = edge.faces.count { |f| guard[f.entityID] }
          next unless shared == 2
          edge.smooth = true
          edge.soft = true
        end
      end
    end

    # ---- 小工具 -----------------------------------------------------------

    def fmt_length(length)
      format('%.2f mm', length.to_mm)
    end
  end
end
