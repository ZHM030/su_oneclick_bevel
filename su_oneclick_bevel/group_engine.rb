# encoding: UTF-8
#-----------------------------------------------------------------------------
# 相交边组引擎（GroupEngine）
#
# 解决的问题：选中共享顶点的多条边（例如立方体顶面的 4 条边）时，逐边处理会
# 互相破坏端点 —— 先处理的边切掉了顶点邻域，后一条边再按"端点 + 距离"求切点
# 就落到面内部（旧版报"切点落在面内部（相邻面过窄）"）。这里把同一容器内
# "共享顶点"的选中边合并成一组，在尚未修改的几何上一次性算出所有面片，再统一
# 画线、建面、洪泛删除角部旧面。
#
# 几何方案（不使用布尔运算，只用 line / face + 拓扑洪泛）：
#   * 每条边照旧生成扫掠面片：倒角 = 平面条带；圆角 = segs 段圆柱面片。
#   * 对每个"组内度 ≥ 2"的顶点 v（角部），每条参与边 i 的面片都被"让位约束"
#     裁掉一段：对顶点处其它参与边 j，要求面上点 P 满足
#         dot(P - v, dir_i) >= dot(P - v, dir_j)        （dir 为从 v 出发的棱方向）
#     即面片只保留"更靠近自己的棱"的一侧。正交等半径时这条约束恰好就是两段
#     圆柱面 / 两个倒角面的真实交线所在平面（角平分面），所以相邻面片会沿同
#     一条交线（折线）首尾相接 —— 不需要额外的角部补面，也不会留缝。
#     三条棱交汇（三面角）时，把上式中的 v 换成"角部中心" C（到三个相邻面距离
#     均为半径 r 的点，三条圆角圆柱的轴线都过 C），平分面改为过 C 的平面：
#         dot(P - C, dir_i) >= dot(P - C, dir_j)
#     对三直角顶点 C = v - r*(n1+n2+n3)，与旧约束完全一致；对任意三面角（如
#     多边形棱柱顶角、圆柱整圈棱的顶角）则是精确的圆柱交线位置。
#       · 倒角：约束在 (λ, s) 参数域内是线性半平面，用 2D 多边形裁剪求精确凸
#         多边形，再映射回 3D（自然得到三方汇合的中心点，不会切出弦线）。
#       · 圆角：对每个圆弧采样点 k 解出 s 的下界（线性式，见 trim_s），截出的
#         圆柱面片在该端收成与相邻面片重合的折线；当主导约束在相邻采样之间切换
#         时（三棱相交），用二分定位三条接缝的公共汇合点插入为额外采样，三片面片
#         共用同一顶点，不会在汇合处留三角形漏洞。
#   * 组内度 = 1 的端点（没有与其他选中边相交）：沿用旧规则（顶点处除两个
#     相邻面外只剩一个面，且该面垂直于该边），面片直接在 s=0 / s=len 收头。
#   * 所有面片边界线经"临时组 + explode"写进模型（SketchUp 的 add_line 只加边，
#     不会像线工具那样切开所在面；explode 才会执行线打断与面分割）→ add_face
#     → 从原始边做拓扑洪泛删除被切掉的角部旧面 → 清理孤立边 → 校验每条边恰好
#     2 个面（封闭流形）。
#
# 适用范围与边界：
#   * 角部（度 ≥ 2 的顶点）：
#       · 倒角：用各参与边的"倒角平面"半空间裁剪（最终实体 = 原实体 ∩ 所有倒角
#         半空间），因此支持任意凸顶点：多边形棱柱（含 120° 等非直角顶角）、
#         圆柱 / 圆弧近似的整圈棱、棱柱整实体（顶棱 + 竖棱混合）都可以。
#       · 圆角：要求角部局部关于棱间平分面对称 —— 两条等二面角的共面相邻棱
#         （任意顶角，如多边形 / 圆柱整圈），或三条棱交汇的顶点（三个面构成三面
#         角即可，不要求直角：角部中心 C 到三个面距离均为半径 r，三条圆角圆柱的
#         轴线都经过 C，相邻面片沿过 C 的平分面相交）；其它顶点整组跳过并提示
#         改用倒角（不会留下半成品）。
#   * 曲线边（圆 / 多边形 / 圆弧）：组内 ≥ 2 条边按整圈处理，不再要求先炸开曲线；
#     单独选中曲线上的单条边仍按设置里的"跳过圆弧 / 曲线上的边"处理。
#   * 距离 / 半径过大：面片被裁空、两端截线重叠、或约束要求超出边长 → 抛
#     SkipError 整组跳过并说明原因（不修改模型、不中断整批其它目标）。
#   * 单边组（没有共享顶点的选中边）仍走原 Engine，行为完全不变。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module GroupEngine
    # 单组最多允许删除的面数，防止异常情况下大面积误删
    MAX_DOOMED_FACES = 4000

    # 孤立端点"端面垂直于该边"的判定阈值（与旧引擎一致）
    END_NORMAL_TOL = 0.05

    # 弧段 / 切点距下限（英寸），与旧引擎保持一致
    PROFILE_EDGE_TOL = 0.002

    # 角部"三直角"判定：二面角与 90° 的偏差上限（弧度）、棱方向正交的偏差上限
    RIGHT_ANGLE_TOL = 0.02
    ORTHO_DIR_TOL   = 0.04

    module_function

    # 对外入口：edges 为同一容器内、>= 2 条共享顶点的边
    def run(edges, mode, config)
      opts = {
        # 组内边按整圈处理：曲线边（多边形 / 圆 / 圆弧）直接参与，无需炸开曲线
        :skip_curves => false,
        :inherit_material => config['inherit_material'],
        :smooth => config['smooth_fillet']
      }
      param = config['offset_mm'].to_f.mm.to_f   # 统一为英寸 Float
      segments = config['segments'].to_i
      execute(edges, mode, param, segments, opts)
    end

    def execute(edges, mode, param, segments, opts)
      edges = (edges || []).compact.select { |e| e.is_a?(Sketchup::Edge) && e.valid? }
      raise SkipError, '相交边组中的边已失效或不足 2 条' if edges.length < 2

      # 每条边的前置校验（复用旧引擎 prepare，失败直接 SkipError 整组跳过）
      ctxs = edges.map { |e| build_ctx(e, mode, param, segments, opts) }
      owner = ctxs[0][:owner]
      ents = ctxs[0][:ents]
      if ents.nil? || ctxs.any? { |c| !same_owner?(c[:owner], owner) || c[:ents].nil? }
        raise SkipError, '相交边组跨越不同容器（组 / 组件 / 模型），无法合并处理'
      end

      # 顶点 -> 组内相连的边
      vmap = {}
      ctxs.each_with_index do |c, i|
        [c[:v0], c[:v1]].each do |v|
          raise SkipError, '相交边组的端点已失效' unless v.valid?
          entry = (vmap[v.entityID] ||= { :vertex => v, :idxs => [] })
          entry[:idxs] << i unless entry[:idxs].include?(i)
        end
      end

      # 角部（度 ≥ 2）与孤立端点（度 = 1）
      corners = {}
      vmap.each do |vid, entry|
        idxs = entry[:idxs]
        if idxs.length >= 2
          corners[vid] = build_corner(entry[:vertex], idxs, ctxs, mode)
        else
          validate_isolated_end!(ctxs[idxs[0]], entry[:vertex])
        end
      end

      ctxs.each do |c|
        c[:corner0] = corners[c[:v0].entityID]
        c[:corner1] = corners[c[:v1].entityID]
      end

      # 每条边的面片（两端按角部约束或旧式端面截断）
      bands = mode == 'fillet' ? build_fillet_bands(ctxs) : ctxs.each_with_index.map { |c, i| build_band(c, i, ctxs) }

      apply_all(ctxs, bands, mode, opts)
    end

    def same_owner?(a, b)
      return false if a.nil? || b.nil?
      return a.entityID == b.entityID if a.respond_to?(:entityID) && b.respond_to?(:entityID)
      a.equal?(b)
    end

    # ---- 单边上下文 ---------------------------------------------------------

    def build_ctx(edge, mode, param, segments, opts)
      base = Engine.prepare(edge, opts)   # 可能抛 SkipError（整组跳过）
      c = base.dup
      c[:edge] = edge
      c[:owner] = edge.parent
      c[:mode] = mode
      c[:len] = base[:len].to_f           # 统一为英寸 Float

      # 二面角（内角），两种模式都要用来校验"三直角"顶点
      theta = Math::PI - Geo.angle_radians(base[:n1], base[:n2])
      c[:theta] = theta

      if mode == 'fillet'
        r = param.to_f
        raise SkipError, '半径必须大于 0' unless r > Geo::LEN_TOL
        segs = segments.to_i
        segs = 2 if segs < 2
        raise SkipError, '分段数过大（上限 48）' if segs > 48
        if theta < 5.0 * Math::PI / 180.0 || theta > 175.0 * Math::PI / 180.0
          raise SkipError, '相邻面夹角接近 0° 或 180°，无法生成圆角'
        end

        arc_seg = 2.0 * r * Math.sin((Math::PI - theta) / segs / 2.0)
        if arc_seg < PROFILE_EDGE_TOL
          raise SkipError, "圆角弧段过短（#{fmt_len(arc_seg)}），请增大半径或减少分段数"
        end

        half = theta / 2.0
        tan_h = Math.tan(half)
        sin_h = Math.sin(half)
        if tan_h.abs < 1.0e-6 || sin_h.abs < 1.0e-6
          raise SkipError, '夹角计算异常，无法生成圆角'
        end
        d_t = r / tan_h
        dist_c = r / sin_h
        raise SkipError, "半径过小（切点距边仅 #{fmt_len(d_t)}）" if d_t < PROFILE_EDGE_TOL

        u1 = base[:u1]
        u2 = base[:u2]
        bis = Geo.unit(Geo.vadd(u1, u2))
        raise SkipError, '内角平分线计算失败' if bis.nil?
        w1 = Geo.unit(Geo.vsub(Geo.scale(u1, d_t), Geo.scale(bis, dist_c)))
        w2 = Geo.unit(Geo.vsub(Geo.scale(u2, d_t), Geo.scale(bis, dist_c)))
        raise SkipError, '圆角截面方向计算失败' if w1.nil? || w2.nil?

        sign = Geo.dot(Geo.cross(w1, w2), base[:t]) >= 0.0 ? 1.0 : -1.0
        # 圆角截面圆弧的圆心角 = π - θ（二面角 θ 的补角）：θ = 90° 时等于 90°，
        # 与旧版一致；非直角棱（如 120° 的棱柱竖棱、165° 的圆柱竖棱）必须按补角
        # 旋转，否则圆弧会扫过切点（面片错位、接缝不闭合）。
        sweep = Math::PI - theta
        arc = { :bis => bis, :w1 => w1, :sign => sign, :dist_c => dist_c, :r => r }
        offsets = []
        (0..segs).each do |k|
          offsets << arc_offset(arc, base[:t], sweep * k.to_f / segs)
        end

        c[:nprof] = segs
        c[:offsets] = offsets
        c[:sweep] = sweep
        c[:center_off] = Geo.scale(bis, dist_c)
        c[:r] = r
        c[:outward] = nil
        c[:arc] = arc
      else
        d = param.to_f
        raise SkipError, '距离必须大于 0' unless d > Geo::LEN_TOL
        raise SkipError, "距离过小（#{fmt_len(d)} < 0.05 mm）" if d < PROFILE_EDGE_TOL

        a0 = Geo.point_at(base[:p0], base[:u1], d)
        a1 = Geo.point_at(base[:p1], base[:u1], d)
        b0 = Geo.point_at(base[:p0], base[:u2], d)
        b1 = Geo.point_at(base[:p1], base[:u2], d)
        unless Geo.segment_within_face?(base[:f1], a0, a1) &&
               Geo.segment_within_face?(base[:f2], b0, b1)
          raise SkipError, "距离 #{fmt_len(d)} 超出相邻面的范围"
        end

        c[:nprof] = 1
        c[:offsets] = [Geo.scale(base[:u1], d), Geo.scale(base[:u2], d)]
        c[:outward] = Geo.unit(Geo.vadd(base[:n1], base[:n2]))
        c[:center_off] = nil
        c[:r] = d
      end

      c
    end

    # 组内度 = 1 的端点：沿用旧引擎"端面唯一且垂直于该边"的条件
    def validate_isolated_end!(c, vertex)
      others = vertex.faces.select { |f| f.valid? && f != c[:f1] && f != c[:f2] }
      if others.length != 1
        raise SkipError, '端点处为多重面交汇 / 非流形，相交组暂不支持（可单独处理该边）'
      end
      nrm = Geo.face_normal(others[0])
      if nrm.nil? || Geo.vlen(Geo.cross(nrm, c[:t])) > END_NORMAL_TOL
        raise SkipError, '端点相邻面不垂直于该边，相交组暂不支持（可单独处理该边）'
      end
    end

    # ---- 角部校验 -----------------------------------------------------------
    #
    # 倒角：任意凸顶点均可（裁剪由各倒角平面的半空间完成，见 build_chamfer_band），
    #       这里只收集从顶点出发的棱方向。
    # 圆角：以"棱间平分面"作为相邻面片接缝，仅当角部关于该平面对称时精确：
    #       · 度 2：两条棱共面（共享一个面）且二面角相等 —— 任意顶角都成立
    #         （多边形棱柱 / 圆柱整圈棱）；接缝平面过顶点 v；
    #       · 度 3：三个面构成三面角即可（不要求直角）—— 求角部中心 C（到三个面
    #         距离均为半径 r 的点），三条圆角圆柱的轴线都过 C，接缝平面过 C；
    #         三直角时 C = v - r*(n1+n2+n3)，退化为旧的"三直角"特例。
    #       返回接缝平面应经过的偏移向量 c = C - v（度 2 时为 nil，即经过 v）。
    def build_corner(vertex, idxs, ctxs, mode)
      dirs = {}
      idxs.each do |i|
        c = ctxs[i]
        dirs[i] = (c[:v0].entityID == vertex.entityID) ? c[:t] : Geo.scale(c[:t], -1.0)
      end

      center = mode == 'fillet' ? validate_fillet_corner!(vertex, idxs, ctxs, dirs) : nil

      { :vertex => vertex, :idxs => idxs, :dirs => dirs, :center => center }
    end

    def validate_fillet_corner!(vertex, idxs, ctxs, dirs)
      thetas = idxs.map { |i| ctxs[i][:theta] }
      if idxs.length == 2
        if (thetas[0] - thetas[1]).abs > RIGHT_ANGLE_TOL
          raise SkipError, '圆角暂不支持相邻二面角不同的顶点（可改用倒角）'
        end
        if shared_face_of(ctxs[idxs[0]], ctxs[idxs[1]]).nil?
          raise SkipError, '圆角暂不支持该顶点结构（相邻棱不共享面，可改用倒角）'
        end
        nil
      elsif idxs.length == 3
        corner_center_offset(vertex, idxs, ctxs)
      else
        raise SkipError, '圆角暂不支持超过 3 条棱交汇的顶点（可改用倒角）'
      end
    end

    # 三棱交汇顶点的角部中心 C（到三个相邻面距离均为 r 的内侧点），返回 C - v。
    #   dot(c, n_k) = -r  (k = 1..3，n_k 为三个面的单位外法线，平面过顶点 v)
    def corner_center_offset(vertex, idxs, ctxs)
      r = ctxs[idxs[0]][:r].to_f
      faces = []
      idxs.each do |i|
        [ctxs[i][:f1], ctxs[i][:f2]].each do |f|
          faces << f if f.valid? && faces.none? { |g| g.entityID == f.entityID }
        end
      end
      unless faces.length == 3
        raise SkipError, '圆角暂不支持该顶点结构（相邻棱不共享面，可改用倒角）'
      end
      ns = faces.map { |f| Geo.face_normal(f) }
      if ns.any? { |n| n.nil? }
        raise SkipError, '圆角暂不支持该顶点（相邻面法线无效，可改用倒角）'
      end
      m = ns.map { |n| [n.x.to_f, n.y.to_f, n.z.to_f] }
      det = det3(m)
      if det.abs < 1.0e-9
        raise SkipError, '圆角暂不支持该顶点（相邻面不构成三面角，可改用倒角）'
      end
      rhs = [-r, -r, -r]
      c = (0..2).map do |col|
        replaced = m.each_with_index.map { |row, idx| row.each_with_index.map { |val, j| j == col ? rhs[idx] : val } }
        det3(replaced) / det
      end
      Geo.vnew(c[0], c[1], c[2])
    end

    # 3x3 行列式（行优先数组）
    def det3(m)
      m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
    end

    def shared_face_of(a, b)
      [a[:f1], a[:f2]].find do |f|
        f.valid? && [b[:f1], b[:f2]].any? { |g| g.valid? && g.entityID == f.entityID }
      end
    end

    # ---- 角部约束（半平面 / 接缝距离） ---------------------------------------

    # 圆角截面偏移：绕棱轴旋转 phi 得到的截面偏移向量（连续函数，用于约束切换点定位）
    def arc_offset(arc, t, phi)
      d = Geo.rotate(arc[:w1], t, arc[:sign] * phi)
      Geo.vadd(Geo.scale(arc[:bis], arc[:dist_c]), Geo.scale(d, arc[:r]))
    end

    def offset_at(c, phi)
      arc_offset(c[:arc], c[:t], phi)
    end

    # 面片 i 与面片 j 的接缝在截面偏移 off 处要求的沿边距离（约束：s >= seam_s）
    #   dot(P - C, dir_i) >= dot(P - C, dir_j)，C 为接缝平面经过的点：
    #     度 2：C = v（顶点）；度 3：C = 角部中心（见 corner_center_offset）
    #   P - v = t*s + off,  t = dir_i (近端)
    #   => s >= [dot(off, dir_j - dir_i) + dot(C - v, dir_i - dir_j)] / (1 - dot(dir_i, dir_j))
    def seam_s(corner, i, j, off)
      dir_i = corner[:dirs][i]
      dir_j = corner[:dirs][j]
      denom = 1.0 - Geo.dot(dir_i, dir_j)
      return nil if denom.abs < 1.0e-6
      num = Geo.dot(off, Geo.vsub(dir_j, dir_i))
      c = corner[:center]
      num += Geo.dot(c, Geo.vsub(dir_i, dir_j)) if c
      num / denom
    end

    # 当前截面偏移下起主导作用的约束 j（返回值 [j, 要求距离]）
    def active_j(corner, i, off)
      best = nil
      bj = nil
      corner[:idxs].each do |j|
        next if j == i
        s = seam_s(corner, i, j, off)
        next if s.nil?
        if bj.nil? || s > best
          best = s
          bj = j
        end
      end
      [bj, best]
    end

    # 边 i 的面片在角部端需要让出的沿边距离（带符号：凸角为正=向内让位；
    # 凹角为负=向外延伸，例如带孔顶面内圈的两条倒角 / 圆角面要在孔角外相接）
    def trim_s(corner, i, off)
      bj, best = active_j(corner, i, off)
      return 0.0 if bj.nil?
      best
    end

    # ---- 边面片 -------------------------------------------------------------

    def build_band(c, i, ctxs)
      c[:mode] == 'chamfer' ? build_chamfer_band(c, i, ctxs) : build_fillet_band(c, i)
    end

    # 倒角：在 (λ, s) 参数域做凸多边形半平面裁剪，再映射回 3D 平面
    #   λ ∈ [0,1]：截面从 u1 切点到 u2 切点；s：沿边距离（端点有角部约束时允许外延）
    #
    # 角部裁剪用相邻参与边的"倒角平面"：面片 i 与面片 j 的接缝就是两倒角平面的
    # 交线。这里只取与该顶点相接的边 j（不取远处边的平面 —— 带孔等非凸实体上
    # 远处平面会误切），保留交线靠"远离顶点方向"的一侧：
    #   f_j(P) = dot(P - q_j, n_j)，沿远离顶点的边方向变化率 rate = dot(away, n_j)，
    #   保留 sign(rate) * f_j >= 0。
    # 该式对任意凸顶点精确（不要求棱两两正交或二面角 90°）；凹角（如方管内圈）
    # 的交线落在原边端点之外，所以端点存在有效约束时参数 s 允许超出 [0,len]，
    # 由交线自然截断，相邻面片仍共用同一条接缝。
    def build_chamfer_band(c, i, ctxs)
      len = c[:len]
      off0 = c[:offsets][0]
      off1 = c[:offsets][1]
      delta = Geo.vsub(off1, off0)
      d = c[:r].to_f
      ext = [len * 0.05, d * 12.0, Geo::TOL * 20.0].max

      ext0 = corner_chamfer_active?(c, i, ctxs, c[:corner0]) ? ext : 0.0
      ext1 = corner_chamfer_active?(c, i, ctxs, c[:corner1]) ? ext : 0.0
      s_lo = -ext0
      s_hi = len + ext1
      poly = [[0.0, s_lo], [1.0, s_lo], [1.0, s_hi], [0.0, s_hi]]
      base0 = Geo.point_at(c[:p0], off0, 1.0)   # 参数 (λ=0, s=0) 对应的点

      [c[:corner0], c[:corner1]].each do |corner|
        next if corner.nil?
        away = (corner[:vertex].entityID == c[:v0].entityID) ? c[:t] : Geo.scale(c[:t], -1.0)
        corner[:idxs].each do |j|
          next if j == i
          other = ctxs[j]
          n = other[:outward]
          next if n.nil?
          rate = Geo.dot(away, n)
          next if rate.abs < 1.0e-9
          sign = rate > 0.0 ? 1.0 : -1.0
          q = Geo.point_at(other[:p0], other[:offsets][0], 1.0)  # 倒角平面 j 上一点
          # sign * dot(P - q, n) >= 0
          a = Geo.dot(delta, n)
          b = Geo.dot(c[:t], n)
          cc = Geo.dot(Geo.vsub(base0, q), n)
          poly = clip_param_polygon(poly, sign * a, sign * b, sign * cc)
          if poly.length < 3
            raise SkipError, '距离过大：倒角面在角部过渡中被完全切掉（相邻倒角相互重叠）'
          end
        end
      end

      # 参数域多边形面积校验（退化则跳过）
      area2 = 0.0
      poly.each_with_index do |p1, idx|
        p2 = poly[(idx + 1) % poly.length]
        area2 += p1[0] * p2[1] - p2[0] * p1[1]
      end
      if area2.abs < 1.0e-9
        raise SkipError, '距离过大：倒角面退化（面积接近 0）'
      end

      pts = []
      poly.each do |lam, s|
        pt = Geo.pnew(
          c[:p0].x.to_f + c[:t].x.to_f * s + off0.x.to_f + delta.x.to_f * lam,
          c[:p0].y.to_f + c[:t].y.to_f * s + off0.y.to_f + delta.y.to_f * lam,
          c[:p0].z.to_f + c[:t].z.to_f * s + off0.z.to_f + delta.z.to_f * lam
        )
        if pts.empty? || Geo.distance(pts[-1], pt) > Geo::LEN_TOL
          pts << pt
        end
      end
      pts.pop if pts.length > 1 && Geo.distance(pts[0], pts[-1]) <= Geo::LEN_TOL
      raise SkipError, '距离过大：倒角面退化（有效点不足 3 个）' if pts.length < 3

      segments = []
      polyline_segments(pts + [pts[0]], segments)

      # 落在原始面（f1 / f2 平面）或孤立端面上的切缝：写完后需确保它把原始面分开
      profiles = []
      pts.each_with_index do |p1, idx|
        p2 = pts[(idx + 1) % pts.length]
        on_f1 = Engine.on_plane_segment?(p1, p2, c[:p0], c[:n1])
        on_f2 = Engine.on_plane_segment?(p1, p2, c[:p0], c[:n2])
        s1 = Geo.dot(Geo.vsub(p1, c[:p0]), c[:t])
        s2 = Geo.dot(Geo.vsub(p2, c[:p0]), c[:t])
        at_end = (s1 - len).abs <= Geo::TOL && (s2 - len).abs <= Geo::TOL
        at_start = s1.abs <= Geo::TOL && s2.abs <= Geo::TOL
        profiles << [p1, p2] if on_f1 || on_f2 || at_end || at_start
      end

      {
        :ctx => c,
        :lo => nil,
        :hi => nil,
        :facets => [{ :points => pts, :outward => c[:outward] }],
        :segments => segments,
        :profiles => profiles
      }
    end

    # 该角部是否存在有效倒角平面约束（有则允许 s 超出 [0,len]）
    def corner_chamfer_active?(c, i, ctxs, corner)
      return false if corner.nil?
      away = (corner[:vertex].entityID == c[:v0].entityID) ? c[:t] : Geo.scale(c[:t], -1.0)
      corner[:idxs].any? do |j|
        next false if j == i
        n = ctxs[j][:outward]
        next false if n.nil?
        Geo.dot(away, n).abs >= 1.0e-9
      end
    end

    # 2D 半平面裁剪：保留 a*λ + b*s + c >= 0
    def clip_param_polygon(poly, a, b, c)
      return [] if poly.empty?
      eps = 1.0e-12
      out = []
      prev = poly[-1]
      prev_v = a * prev[0] + b * prev[1] + c
      poly.each do |cur|
        cur_v = a * cur[0] + b * cur[1] + c
        if cur_v >= -eps
          if prev_v < -eps
            t = prev_v / (prev_v - cur_v)
            out << [prev[0] + (cur[0] - prev[0]) * t, prev[1] + (cur[1] - prev[1]) * t]
          end
          out << cur
        elsif prev_v >= -eps
          t = prev_v / (prev_v - cur_v)
          out << [prev[0] + (cur[0] - prev[0]) * t, prev[1] + (cur[1] - prev[1]) * t]
        end
        prev = cur
        prev_v = cur_v
      end
      out
    end

    # 圆角：把圆柱面片表示成"两条端部链之间的三角带"。
    #   * 端部链 = 面片在该端的边界采样点（[phi, s]）：
    #       - 孤立端：s = 0（或 len）的整条截面弧（均匀 phi）；
    #       - 角部端：s(phi) = 端部边界（与相邻面片的接缝曲线），采样点 = 均匀 phi
    #         + 主导约束切换点（三面交汇点，二分定位）+ 同一角部其它面片链上落在
    #         本面片边界上的点（互相映射到本面片参数）。
    #     相邻面片的公共接缝在两侧使用完全相同的 3D 顶点，不会出现 T 形接缝 /
    #     非流形边。不同二面角的棱在角部相接时（如棱柱顶棱与竖棱：圆弧圆心角分别
    #     是 90° 与 60°）两侧均匀采样点并不重合，必须靠"互相映射"对齐。
    #   * 两端链之间按 phi 归并、拉链式三角化：三角形恒为平面，且边界顶点只来自
    #     两条端部链本身，不产生新的 T 形接缝。
    def build_fillet_bands(ctxs)
      chains = [[], []]
      ctxs.each_with_index do |c, i|
        [0, 1].each do |which|
          corner = which.zero? ? c[:corner0] : c[:corner1]
          chains[which][i] = fillet_natural_chain(c, i, corner, which)
        end
      end

      # 同一角部：把每个面片端部链上的点映射到该角部其它面片的端部链
      groups = {}
      ctxs.each_with_index do |c, i|
        [0, 1].each do |which|
          corner = which.zero? ? c[:corner0] : c[:corner1]
          next if corner.nil?
          (groups[corner[:vertex].entityID] ||= []) << [i, which]
        end
      end
      groups.each_value do |members|
        next if members.length < 2
        snapshot = members.map { |i, which| chains[which][i].dup }
        members.each_with_index do |(mi, mw), k|
          snapshot[k].each do |phi, s|
            point = point_with_offset(ctxs[mi], s, offset_at(ctxs[mi], phi))
            members.each_with_index do |(ni, nw), q|
              next if q == k
              corner = nw.zero? ? ctxs[ni][:corner0] : ctxs[ni][:corner1]
              mapped = map_point_to_chain(ctxs[ni], ni, corner, nw, point)
              chains[nw][ni] << mapped unless mapped.nil?
            end
          end
        end
      end
      chains.each { |list| list.each_with_index { |ch, i| list[i] = dedupe_chain(ch) } }

      ctxs.each_with_index.map { |c, i| build_fillet_band(c, i, chains[0][i], chains[1][i]) }
    end

    # 面片 c（第 i 条边）在端 which 的自然采样链（均匀 phi + 三面交汇切换点）
    def fillet_natural_chain(c, i, corner, which)
      n = c[:nprof]
      sweep = c[:sweep] || (Math::PI - c[:theta])
      base = (0..n).map { |k| sweep * k.to_f / n }
      if corner.nil?
        fixed = which.zero? ? 0.0 : c[:len]
        return base.map { |phi| [phi, fixed] }
      end
      phis = base.dup
      acts = base.map { |phi| active_j(corner, i, offset_at(c, phi))[0] }
      (0...n).each do |k|
        j0 = acts[k]
        j1 = acts[k + 1]
        next if j0.nil? || j1.nil? || j0 == j1
        a = base[k]
        b = base[k + 1]
        g = lambda do |phi|
          off = offset_at(c, phi)
          seam_s(corner, i, j0, off) - seam_s(corner, i, j1, off)
        end
        ga = g.call(a)
        gb = g.call(b)
        next if ga * gb > 0.0
        60.times do
          m = 0.5 * (a + b)
          gm = g.call(m)
          if gm * ga > 0.0
            a = m
            ga = gm
          else
            b = m
          end
        end
        phis << 0.5 * (a + b)
      end
      phis.sort!
      phis = dedupe_phis(phis)
      phis.map { |phi| [phi, fillet_end_s(c, i, corner, which, phi)] }
    end

    # 圆角面片在端 which 的边界（沿边距离 s，从 p0 量起）在参数 phi 处的取值
    def fillet_end_s(c, i, corner, which, phi)
      return which.zero? ? 0.0 : c[:len] if corner.nil?
      t = trim_s(corner, i, offset_at(c, phi))
      which.zero? ? t : c[:len] - t
    end

    def dedupe_phis(phis)
      out = []
      phis.each { |p| out << p if out.empty? || p - out.last > 1.0e-9 }
      out
    end

    def dedupe_chain(chain)
      out = []
      chain.sort_by { |phi, _s| phi }.each do |phi, s|
        next if !out.empty? && (phi - out.last[0]).abs <= 1.0e-7
        out << [phi, s]
      end
      out
    end

    # 把角部接缝上的 3D 点映射为面片 c 在端 which 的链参数 [phi, s]；
    # 该点不在本面片当前端部边界上（不在本圆柱面上 / 不落在接缝上）时返回 nil
    def map_point_to_chain(c, i, corner, which, point)
      return nil if corner.nil? || c[:center_off].nil?
      v = corner[:vertex].position
      dir = corner[:dirs][i]
      rel = Geo.vector_between(v, point)
      dir = corner[:dirs][i]
      sv = Geo.dot(rel, dir)
      off = Geo.vsub(rel, Geo.scale(dir, sv))
      # 链里的 s 一律从 p0 沿 t 量起；角部端方向为 -t 时需换算
      s = which == 1 ? c[:len] - sv : sv
      r = c[:r].to_f
      d = Geo.vsub(off, c[:center_off])
      return nil if (Geo.vlen(d) - r).abs > [r * 1.0e-3, 1.0e-4].max
      w1 = c[:arc][:w1]
      t = c[:t]
      cosv = Geo.dot(d, w1) / r
      sinv = c[:arc][:sign] * Geo.dot(Geo.cross(t, w1), d) / r
      phi = Math.atan2(sinv, cosv)
      phi += 2.0 * Math::PI if phi < 0.0
      sweep = c[:sweep] || (Math::PI - c[:theta])
      return nil if phi > sweep + 1.0e-6
      phi = sweep if phi > sweep
      sb = fillet_end_s(c, i, corner, which, phi)
      return nil if (sb - s).abs > [r * 2.0e-3, 2.0e-4].max
      [phi, s]
    end

    def fillet_chain_points(c, chain)
      pts = chain.map { |phi, s| [phi, point_with_offset(c, s, offset_at(c, phi))] }
      return pts if pts.length <= 2
      out = [pts[0]]
      (1...(pts.length - 1)).each do |k|
        out << pts[k] if Geo.distance(out.last[1], pts[k][1]) > Geo::LEN_TOL * 0.5
      end
      last = pts[-1]
      if out.length > 1 && Geo.distance(out.last[1], last[1]) <= Geo::LEN_TOL * 0.5
        out[-1] = last
      else
        out << last
      end
      out
    end

    def build_fillet_band(c, i, chain0, chain1)
      # 边过短 / 半径过大：两端边界重叠
      chain0.each do |phi, s|
        if fillet_end_s(c, i, c[:corner1], 1, phi) - s <= Geo::LEN_TOL
          raise SkipError, '半径过大：角部过渡后圆角面重叠（边过短或半径过大）'
        end
      end
      chain1.each do |phi, s|
        if s - fillet_end_s(c, i, c[:corner0], 0, phi) <= Geo::LEN_TOL
          raise SkipError, '半径过大：角部过渡后圆角面重叠（边过短或半径过大）'
        end
      end

      top = fillet_chain_points(c, chain0)
      bot = fillet_chain_points(c, chain1)
      if top.length < 2 || bot.length < 2
        raise SkipError, '半径过大：角部过渡后圆角面退化（边过短或半径过大）'
      end

      facets = []
      a = 0
      b = 0
      eps = 1.0e-9
      while a < top.length - 1 || b < bot.length - 1
        if a >= top.length - 1
          facets << fillet_facet(c, [top[a][1], bot[b + 1][1], bot[b][1]])
          b += 1
        elsif b >= bot.length - 1
          facets << fillet_facet(c, [top[a][1], top[a + 1][1], bot[b][1]])
          a += 1
        else
          pa = top[a + 1][0]
          pb = bot[b + 1][0]
          if (pa - pb).abs <= eps
            facets << fillet_facet(c, [top[a][1], top[a + 1][1], bot[b + 1][1]])
            facets << fillet_facet(c, [top[a][1], bot[b + 1][1], bot[b][1]])
            a += 1
            b += 1
          elsif pa < pb
            facets << fillet_facet(c, [top[a][1], top[a + 1][1], bot[b][1]])
            a += 1
          else
            facets << fillet_facet(c, [top[a][1], bot[b + 1][1], bot[b][1]])
            b += 1
          end
        end
      end
      facets.compact!

      tpts = top.map { |_phi, pt| pt }
      bpts = bot.map { |_phi, pt| pt }
      segments = []
      profiles = []
      [tpts[0], bpts[0]].tap do |seg|
        if Geo.distance(seg[0], seg[1]) > Geo::LEN_TOL
          segments << seg
          profiles << seg
        end
      end
      [tpts[-1], bpts[-1]].tap do |seg|
        if Geo.distance(seg[0], seg[1]) > Geo::LEN_TOL
          segments << seg
          profiles << seg
        end
      end
      polyline_segments(tpts, segments)
      polyline_segments(bpts, segments)

      {
        :ctx => c,
        :lo => tpts,
        :hi => bpts,
        :facets => facets,
        :segments => segments,
        :profiles => profiles
      }
    end

    def fillet_facet(c, pts)
      return nil if pts.length < 3
      return nil if Geo.polygon_area(pts) < 1.0e-12
      { :points => pts, :outward => facet_outward(c, pts) }
    end

    def point_with_offset(c, s, off)
      p = c[:p0]
      tx = c[:t]
      Geo.pnew(p.x.to_f + tx.x.to_f * s + off.x.to_f,
               p.y.to_f + tx.y.to_f * s + off.y.to_f,
               p.z.to_f + tx.z.to_f * s + off.z.to_f)
    end

    def facet_outward(c, pts)
      return c[:outward] if c[:mode] != 'fillet'
      mid = Geo.polygon_centroid(pts)
      return Geo.vnew(0.0, 0.0, 1.0) if mid.nil?
      s = Geo.dot(Geo.vector_between(c[:p0], mid), c[:t])
      p = c[:p0]
      co = c[:center_off]
      tx = c[:t]
      axis = Geo.pnew(p.x.to_f + tx.x.to_f * s + co.x.to_f,
                      p.y.to_f + tx.y.to_f * s + co.y.to_f,
                      p.z.to_f + tx.z.to_f * s + co.z.to_f)
      dir = Geo.unit(Geo.vector_between(axis, mid))
      dir || Geo.vnew(0.0, 0.0, 1.0)
    end

    # ---- 写入模型 -----------------------------------------------------------

    def apply_all(ctxs, bands, mode, opts)
      ents = ctxs[0][:ents]
      raise CutError, '无法确定相交边组所在的实体集合' if ents.nil?

      # 0. 切缝会把原始面切开（原 Face 对象随之失效），先留好要继承的外观快照
      #    （source_face_of 返回的就是 { :material, :back_material, :layer } 快照）
      ctxs.each { |c| c[:app] = source_face_of(c) }

      # 1. 画全部边界线（临时组 + explode：让 SketchUp 真正切开原有面；
      #    共享接缝在去重后只画一次，相邻面片随后共用同一条边）
      segments = []
      bands.each { |b| segments.concat(b[:segments]) }
      drawn = Engine.stroke_lines(ents, segments)

      # 2. 落在原始面上的剖面切缝（顶面切环 / 侧面切缝）：
      #    先定位；面内封闭切环（explode 不切开，SketchUp 实测）用 add_face 补切，
      #    把原面真正分开（带洞外环 + 内区），再补"贴在面上未切分"的边
      pool = ents.grep(Sketchup::Edge)
      profile_edges = []
      bands.each do |b|
        (b[:profiles] || []).each do |a, bb|
          profile_edges.concat(Engine.edges_on_segment(ents, a, bb, pool))
        end
      end
      Engine.split_profile_loops(ents, profile_edges)
      # 兜底：贴面但未切分的剖面切缝由 find_faces 补建对侧的面。
      # 必须在建面片之前做 —— 建面片后切缝会短暂有 3 个面（外环 + 内区 + 面片）。
      Engine.split_open_faces(profile_edges)

      # 3. 建面（面片）
      facet_entries = []
      bands.each do |b|
        c = b[:ctx]
        b[:facets].each do |fd|
          facet_entries << [add_facet_face(ents, fd), c]
        end
      end
      facets = facet_entries.map { |pair| pair[0] }

      # 3.5 刷新切缝边：split_profile_loops 的 add_face 等步骤可能重建边对象，
      #     早先 stroke_lines 返回的 drawn 可能已失效，洪泛会穿过切缝误删整块面
      #     （典型：带孔顶面的内圈倒角）。这里按提交线段重新按几何取回当前全部边。
      pool = ents.grep(Sketchup::Edge)
      drawn = []
      segments.each do |a, bb|
        Engine.edges_on_segment(ents, a, bb, pool).each do |e|
          drawn << e unless drawn.any? { |d| d.entityID == e.entityID }
        end
      end
      facets.each do |f|
        next unless f.valid?
        f.edges.each do |e|
          drawn << e if e.valid? && drawn.none? { |d| d.entityID == e.entityID }
        end
      end

      # 4. 拓扑洪泛：从组内原始边出发，边界线阻断，新面保护
      #    原边在 explode 时可能被打断成多段，按原始两端点取回当前全部碎段
      seeds = []
      ctxs.each do |c|
        pieces = Engine.edges_on_segment(ents, c[:p0], c[:p1], pool)
        pieces.each { |e| seeds << e unless seeds.any? { |s| s.entityID == e.entityID } }
      end
      if seeds.empty?
        raise CutError, '原始边在切缝写入后丢失（无法定位待移除的角部区域）'
      end
      doomed = flood_fill(seeds, drawn, facets)
      raise CutError, '无法圈定要移除的角部区域（几何可能不是封闭实体）' if doomed.nil?
      raise CutError, '没有可移除的旧面（拓扑异常，已中止以免留下重复面）' if doomed.empty?
      raise CutError, '待移除面数量异常，已中止以免误删' if doomed.length > MAX_DOOMED_FACES

      candidates = {}
      doomed.each do |f|
        f.edges.each { |e| candidates[e.entityID] = e } if f.valid?
      end
      drawn.each { |e| candidates[e.entityID] = e if e && e.valid? }

      ents.erase_entities(doomed)
      orphans = candidates.values.select { |e| e.valid? && e.faces.empty? }
      ents.erase_entities(orphans) unless orphans.empty?

      # 5. 校验封闭性
      facets.each do |face|
        raise CutError, '倒角 / 圆角面在清理过程中丢失' unless face.valid?
        face.edges.each do |e|
          unless e.valid? && e.faces.length == 2
            raise CutError, '结果不是封闭几何（存在非流形边）'
          end
        end
      end

      # 6. 材质 / 图层 / 平滑
      apply_appearance(facet_entries, ctxs, opts)
      smooth_facets(facets) if mode == 'fillet' && opts[:smooth] != false

      facets.length
    end

    def polyline_segments(poly, out)
      return if poly.nil? || poly.length < 2
      poly.each_cons(2) do |a, b|
        out << [a, b] if Geo.distance(a, b) > Geo::LEN_TOL
      end
    end

    def add_facet_face(ents, fd)
      face = ents.add_face(fd[:points])
      if face.nil? || !face.valid?
        # 兼容：explode 若已自动生成同位置的面，直接复用（避免重复建面失败）
        face = Engine.find_face_by_points(ents, fd[:points])
      end
      unless face.is_a?(Sketchup::Face) && face.valid?
        raise CutError, '创建倒角 / 圆角面失败（面退化、重叠或顶点不共面）'
      end
      nrm = Geo.face_normal(face)
      if nrm && Geo.dot(nrm, fd[:outward]) < 0.0
        face.reverse!
      end
      face
    end

    def flood_fill(seed_edges, drawn_edges, facets)
      blocked = {}
      drawn_edges.each { |e| blocked[e.entityID] = true if e && e.valid? }
      guard = {}
      facets.each { |f| guard[f.entityID] = true if f.valid? }

      seen = {}
      result = []
      queue = []

      seed_edges.each do |se|
        next unless se.valid?
        se.faces.each do |face|
          next unless face.valid?
          next if guard[face.entityID]
          queue << face unless seen[face.entityID]
        end
      end

      until queue.empty?
        face = queue.shift
        next unless face.valid?
        next if seen[face.entityID]
        next if guard[face.entityID]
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

    # ---- 外观 -----------------------------------------------------------------

    def apply_appearance(facet_entries, ctxs, opts)
      return if opts[:inherit_material] == false
      default_source = source_face_of(ctxs[0])
      facet_entries.each do |pair|
        face = pair[0]
        c = pair[1]
        source = c ? source_face_of(c) : nil
        source ||= default_source
        next if source.nil?

        mat = source[:material]
        back = source[:back_material]
        layer = source[:layer]
        face.material = mat if mat
        face.back_material = back if back
        if layer && layer.valid?
          face.layer = layer
        end
      end
    end

    # 外观快照：apply_all 写切缝前已存入 ctx[:app]，原面失效后仍可继承
    def source_face_of(c)
      return c[:app] if c && c[:app]
      f1 = c ? c[:f1] : nil
      f2 = c ? c[:f2] : nil
      face = nil
      face = f1 if f1 && f1.valid? && f1.material
      face ||= f2 if f2 && f2.valid? && f2.material
      face ||= f1 if f1 && f1.valid?
      face ||= f2 if f2 && f2.valid?
      Engine.appearance_of(face)
    end

    # 圆角面片之间（含相交面片的接缝）的分缝线设为平滑 / 柔化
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
          shared = 0
          edge.faces.each { |f| shared += 1 if guard[f.entityID] }
          next unless shared == 2
          edge.smooth = true
          edge.soft = true
        end
      end
    end

    def fmt_len(len)
      format('%.2f mm', len.to_mm)
    end
  end
end
