# encoding: UTF-8
#-----------------------------------------------------------------------------
# 实体体检与修复（面向 3D 打印的封闭性检查，思路参考 Solid Inspector²）
#
# 检查项：
#   开口（边界边 / 缺口环）、非流形边（>=3 面共用）、非流形顶点（蝴蝶结）、
#   内部夹层 / 隔板面、重复与完全重叠的共面面、部分重叠面、悬空边、孤立顶点、
#   退化面（面积≈0）、扭曲（非平面）面、面朝向不一致 / 整体反向、空对象。
#
# 自动修复项（都可一步撤销）：
#   删除悬空边 / 孤立顶点 / 退化面 / 重复面 / 内部隔板面；
#   补齐平面开口环（add_face，失败时 find_faces 兜底）；
#   删除共面分割线，把被割开的共面面重新合并；
#   统一面朝向（并查集定相对翻转 + 有向体积定内外）。
# 不自动修改：非流形边 / 顶点（非隔板引起的）、部分重叠面、非平面开口、
#             孤立面片、扭曲面 —— 这些在报告里明确标出，留给人工处理。
#
# 只读分析用 analyze(target)，修复用 repair(target)；两者都不自己开 operation，
# 由 run 统一包在一个 start_operation 里（Ctrl+Z 一步撤销）。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module SolidCheck
    # 两共面面法向平行的判定（约 < 1.2°）
    COPLANAR_DOT = 0.9998
    # 共面判定：点到另一面平面的距离上限（英寸，0.002" ≈ 0.05 mm）
    PLANE_TOL = 0.002
    # 退化面判定：面积小于 (0.01 mm)^2
    MIN_FACE_AREA = ((0.01.mm).to_f)**2
    # 立方英寸 → 立方厘米
    IN3_TO_CM3 = 16.387064
    # 递归检查子组 / 组件的最大深度
    MAX_DEPTH = 6

    module_function

    # =========================================================================
    # 入口：一键体检 + 自动修复 + 结果报告
    # =========================================================================

    def run
      model = Sketchup.active_model
      return unless model

      targets = collect_targets(model)
      if targets.empty?
        UI.messagebox("请先选择要体检的对象：\n\n" \
                      "· 组 / 组件：检查它本身，并递归检查其中的子组 / 组件\n" \
                      "· 面 / 边：检查它所在的那个组 / 组件 / 顶层几何\n\n" \
                      "会检查开口、非流形边与顶点、内部夹层、重复面、悬空边、面朝向等，\n" \
                      "能自动修的当场修复并合并为一个撤销步骤（Ctrl+Z 一步回退）。")
        return
      end

      lines = []
      stats = {:solid => 0, :remaining => 0, :repaired => 0, :nested_clean => 0}
      changed = false
      Sketchup.status_text = '正在体检并修复实体…'
      model.start_operation('实体体检与修复', true)
      open = true
      begin
        targets.each do |target|
          result = inspect_and_fix(target, stats)
          lines.concat(result[0])
          changed = true if result[1]
        end
        if changed
          model.commit_operation
        else
          model.abort_operation
        end
        open = false
      rescue StandardError => error
        begin
          model.abort_operation if open
        rescue StandardError
          nil
        end
        open = false
        frame = (error.backtrace || []).find { |item| item.to_s.include?('su_oneclick_bevel') }
        lines << "⚠ 体检过程出现异常，已撤销本次改动：#{error.class}: #{error.message}"
        lines << "  位置：#{frame}" if frame
        backtrace = error.backtrace
        puts backtrace.join("\n") if backtrace
      ensure
        Sketchup.status_text = ''
      end

      lines << ''
      if changed
        lines << '已自动修复并保存；可用 Ctrl+Z 一步撤销本次全部改动。'
      else
        lines << '本次未改动模型。'
      end
      parts = ["实体 #{stats[:solid]} 个"]
      if stats[:repaired] > 0
        parts << "本次修复 #{stats[:repaired]} 个"
      end
      if stats[:nested_clean] > 0
        parts << "嵌套容器（本体干净、子对象已分别检查）#{stats[:nested_clean]} 个"
      end
      if stats[:remaining] > 0
        parts << "仍需手动处理 #{stats[:remaining]} 个"
      else
        parts << '全部通过'
      end
      lines << "共检查 #{targets.length} 个对象：#{parts.join('，')}"
      lines << "插件版本 #{SUOneClickBevel::VERSION}"

      text = lines.join("\n")
      puts '=== 实体体检 ==='
      puts text
      view = model.active_view
      view.invalidate if view && changed
      UI.messagebox(text)
    end

    def inspect_and_fix(target, stats)
      before = analyze(target)
      actions = []
      after = before
      if fixable?(before)
        actions = repair(target, true)
        after = analyze(target)
      end
      changed = !actions.empty?
      issues = issue_texts(after)
      if after[:solid]
        stats[:solid] += 1
      elsif issues.empty? && after[:nested] > 0
        stats[:nested_clean] += 1
      elsif after[:faces] > 0 || after[:edges] > 0
        stats[:remaining] += 1
      end
      stats[:repaired] += 1 if changed
      [describe(target, before, actions, after), changed]
    end

    # =========================================================================
    # 目标收集：选择集 → 组 / 组件（含递归子对象）
    # =========================================================================

    def collect_targets(model)
      selection = model.selection
      roots = []
      seen_roots = {}
      selection.each do |entity|
        target = nil
        case entity
        when Sketchup::Group, Sketchup::ComponentInstance
          target = target_for_instance(entity)
        when Sketchup::Face, Sketchup::Edge
          target = target_for_entity(entity)
        end
        next if target.nil?
        key = target[:key]
        next if seen_roots[key]
        seen_roots[key] = true
        roots << target
      end

      targets = []
      seen = {}
      roots.each { |root| expand_target(root, targets, seen, '', 0, true) }
      targets
    end

    def target_for_instance(object)
      definition = object.definition
      return nil if definition.nil?
      entities = definition.entities
      {
        :object => object,
        :ents => entities,
        :label => label_for(object),
        :key => (object.is_a?(Sketchup::Group) ? "g#{object.entityID}" : "c#{object.entityID}"),
        :children => 0
      }
    rescue StandardError
      nil
    end

    def target_for_entity(entity)
      parent = nil
      begin
        parent = entity.parent
      rescue StandardError
        parent = nil
      end
      case parent
      when Sketchup::Group, Sketchup::ComponentInstance
        target_for_instance(parent)
      when Sketchup::ComponentDefinition
        instance = nil
        begin
          instance = parent.instances.first
        rescue StandardError
          instance = nil
        end
        if instance
          target_for_instance(instance)
        else
          entities = parent.entities
          {
            :object => nil,
            :ents => entities,
            :label => "组件定义「#{trim_name(parent.name)}」",
            :key => "d#{entities.object_id}",
            :children => 0
          }
        end
      when Sketchup::Model
        entities = parent.entities
        {
          :object => nil,
          :ents => entities,
          :label => '模型顶层几何',
          :key => "m#{entities.object_id}",
          :children => 0
        }
      else
        nil
      end
    rescue StandardError
      nil
    end

    def expand_target(target, out, seen, prefix, depth, is_root)
      return if depth > MAX_DEPTH
      ents = target[:ents]
      return if ents.nil?
      key = is_root ? target[:key] : "d#{ents.object_id}"
      return if seen[key]
      seen[key] = true

      item = target.dup
      item[:label] = prefix.empty? ? target[:label] : "#{prefix} › #{target[:label]}"
      children = ents.grep(Sketchup::Group) + ents.grep(Sketchup::ComponentInstance)
      item[:children] = children.length
      out << item

      children.each do |child|
        child_target = target_for_instance(child)
        next if child_target.nil?
        expand_target(child_target, out, seen, item[:label], depth + 1, false)
      end
    end

    def label_for(object)
      case object
      when Sketchup::Group
        name = object.name.to_s
        name.empty? ? '组' : "组「#{trim_name(name)}」"
      when Sketchup::ComponentInstance
        name = object.definition.name.to_s
        name.empty? ? '组件' : "组件「#{trim_name(name)}」"
      else
        '几何'
      end
    end

    def trim_name(name)
      text = name.to_s
      text.length > 18 ? "#{text[0, 18]}…" : text
    end

    # =========================================================================
    # 只读分析
    # =========================================================================

    def analyze(target)
      ents = target[:ents]
      object = target[:object]
      res = {
        :faces => 0, :edges => 0, :verts => 0,
        :manifold => nil, :volume => nil,
        :loose_edges => [], :orphan_vertices => [], :degenerate_faces => [],
        :open_edges => 0, :open_loops => [], :open_chains => [],
        :isolated_faces => [], :nonmanifold_edges => [],
        :internal_faces => [], :duplicate_drops => [], :overlap_pairs => [],
        :bowtie_vertices => [], :nonplanar_faces => [], :flip_faces => [],
        :nested => target[:children].to_i, :solid => false
      }
      return res if ents.nil?

      faces = ents.grep(Sketchup::Face).select { |f| f.valid? }
      edges = ents.grep(Sketchup::Edge).select { |e| e.valid? }
      verts = collect_vertices(faces, edges)
      res[:faces] = faces.length
      res[:edges] = edges.length
      res[:verts] = verts.length
      return res if faces.empty? && edges.empty?

      res[:loose_edges] = edges.select { |e| e.faces.empty? }
      res[:orphan_vertices] = verts.select { |v| v.edges.empty? }
      res[:degenerate_faces] = faces.select { |f| safe_area(f) < MIN_FACE_AREA }
      res[:nonplanar_faces] = faces.select { |f| !safe_planar?(f) }
      res[:nonmanifold_edges] = edges.select { |e| e.faces.length > 2 }

      open = edges.select { |e| e.faces.length == 1 }
      res[:open_edges] = open.length
      unless open.empty?
        structure = open_structure(open)
        res[:open_loops] = structure[:loops]
        res[:open_chains] = structure[:chains]
        res[:isolated_faces] = structure[:isolated]
      end

      dup = duplicate_analysis(faces)
      res[:duplicate_drops] = dup[:drops]
      res[:overlap_pairs] = dup[:overlaps]

      res[:internal_faces] = find_internal_faces(faces)
      res[:bowtie_vertices] = find_bowtie_vertices(verts)

      if object && object.respond_to?(:manifold?)
        begin
          res[:manifold] = object.manifold?
        rescue StandardError
          res[:manifold] = nil
        end
        begin
          vol = object.volume.to_f
          res[:volume] = vol > 0.0 ? vol : nil
        rescue StandardError
          res[:volume] = nil
        end
      end

      closed = !faces.empty? && open.empty? && res[:nonmanifold_edges].empty?
      res[:flip_faces] = orientation_flips(ents, faces) if closed

      bad = !res[:loose_edges].empty? || !res[:orphan_vertices].empty? ||
            !res[:degenerate_faces].empty? || !res[:duplicate_drops].empty? ||
            !res[:overlap_pairs].empty? || !res[:internal_faces].empty? ||
            !open.empty? || !res[:isolated_faces].empty? ||
            !res[:bowtie_vertices].empty? || !res[:flip_faces].empty? ||
            res[:nested] > 0 || faces.empty?
      res[:solid] = !bad
      res
    end

    def fixable?(res)
      return false if res[:faces].zero? && res[:edges].zero?
      !res[:loose_edges].empty? || !res[:orphan_vertices].empty? ||
        !res[:degenerate_faces].empty? || !res[:duplicate_drops].empty? ||
        !res[:internal_faces].empty? ||
        res[:open_loops].any? { |lp| lp[:planar] } ||
        !res[:flip_faces].empty?
    end

    # ---- 悬空边 / 孤立顶点 / 退化面 -------------------------------------------

    # Entities 不枚举 Vertex（顶点只挂在边 / 面上），统一从面顶点与边端点收集
    def collect_vertices(faces, edges)
      seen = {}
      list = []
      faces.each do |f|
        f.vertices.each do |v|
          next unless v.valid?
          next if seen[v.entityID]
          seen[v.entityID] = true
          list << v
        end
      end
      edges.each do |e|
        [e.start, e.end].each do |v|
          next unless v.valid?
          next if seen[v.entityID]
          seen[v.entityID] = true
          list << v
        end
      end
      list
    end

    def safe_area(face)
      face.area.to_f
    rescue StandardError
      0.0
    end

    def safe_planar?(face)
      Geo.planar_face?(face)
    rescue StandardError
      false
    end

    # 安全批量删除：个别对象已失效时退回逐个删除
    def safe_erase(ents, list)
      items = []
      list.each { |e| items << e if e && e.valid? }
      return 0 if items.empty?
      begin
        ents.erase_entities(items)
        items.length
      rescue StandardError
        count = 0
        items.each do |e|
          next unless e.valid?
          begin
            ents.erase_entities(e)
            count += 1
          rescue StandardError
            nil
          end
        end
        count
      end
    end

    # ---- 开口结构：环 / 开口链 / 孤立面片 -------------------------------------

    def open_structure(open_edges)
      result = {:loops => [], :chains => [], :isolated => []}
      return result if open_edges.empty?

      # 孤立面片：它的每条边都只属于它自己（悬空的单面片，不属于任何闭合壳体）
      owners = {}
      open_edges.each do |e|
        e.faces.each { |f| owners[f.entityID] = f if f.valid? }
      end
      isolated = owners.values.select { |f| f.edges.all? { |e| e.faces.length == 1 } }
      result[:isolated] = isolated
      isolated_ids = {}
      isolated.each do |f|
        f.edges.each { |e| isolated_ids[e.entityID] = f.entityID }
      end

      adj = {}
      vpos = {}
      open_edges.each do |e|
        next unless e.valid?
        a = e.start
        b = e.end
        vpos[a.entityID] = a.position
        vpos[b.entityID] = b.position
        (adj[a.entityID] ||= []) << e
        (adj[b.entityID] ||= []) << e
      end

      visited = {}
      adj.each_key do |start_vid|
        next if visited[start_vid]
        stack = [start_vid]
        visited[start_vid] = true
        comp_v = []
        comp_e = {}
        until stack.empty?
          vid = stack.pop
          comp_v << vid
          (adj[vid] || []).each do |e|
            comp_e[e.entityID] = e
            [e.start.entityID, e.end.entityID].each do |u|
              next if visited[u]
              visited[u] = true
              stack << u
            end
          end
        end

        closed = comp_v.all? { |vid| (adj[vid] || []).length == 2 }
        if closed && comp_v.length >= 3
          walk = []
          walked = {}
          cur_vid = comp_v[0]
          cur_edge = adj[cur_vid][0]
          guard = 0
          while guard <= comp_e.length + 2
            guard += 1
            break if cur_edge.nil?
            walk << vpos[cur_vid]
            walked[cur_edge.entityID] = cur_edge
            nxt = cur_edge.start.entityID == cur_vid ? cur_edge.end.entityID : cur_edge.start.entityID
            break if nxt == comp_v[0]
            nxt_edge = (adj[nxt] || []).find { |x| x.entityID != cur_edge.entityID }
            break if nxt_edge.nil?
            cur_vid = nxt
            cur_edge = nxt_edge
          end
          if walked.length == comp_e.length && walk.length == comp_v.length
            loop_owner = comp_e.values.map { |e| isolated_ids[e.entityID] }.uniq
            if loop_owner.length == 1 && !loop_owner[0].nil?
              next
            end
            normal = planar_loop_normal(walk)
            len_in = 0.0
            i = 0
            while i < walk.length
              len_in += Geo.distance(walk[i], walk[(i + 1) % walk.length])
              i += 1
            end
            result[:loops] << {
              :points => walk, :edges => comp_e.values,
              :planar => !normal.nil?, :normal => normal,
              :length_mm => len_in * 25.4
            }
          else
            result[:chains].concat(comp_e.values)
          end
        else
          result[:chains].concat(comp_e.values)
        end
      end
      result
    end

    # 平面环判定：取不共线的三点定平面，全部顶点偏差在容差内返回单位法向
    def planar_loop_normal(points)
      return nil if points.length < 3
      a = points[0]
      b = nil
      c = nil
      i = 1
      while i < points.length
        if Geo.distance(a, points[i]) > Geo::LEN_TOL
          b = points[i]
          break
        end
        i += 1
      end
      return nil if b.nil?
      ab = Geo.vector_between(a, b)
      i = 0
      while i < points.length
        pt = points[i]
        unless pt.equal?(b)
          ac = Geo.vector_between(a, pt)
          cro = Geo.cross(ab, ac)
          if Geo.vlen(cro) > Geo::TOL * Geo.vlen(ab)
            c = pt
            break
          end
        end
        i += 1
      end
      return nil if c.nil?
      normal = Geo.unit(Geo.cross(Geo.vector_between(a, b), Geo.vector_between(a, c)))
      return nil if normal.nil?
      ok = true
      points.each do |pt|
        if Geo.dot(Geo.vector_between(a, pt), normal).abs > Geo::TOL * 2.0
          ok = false
          break
        end
      end
      ok ? normal : nil
    end

    # 补一个平面开口环：优先 add_face，失败时对开口边 find_faces 兜底
    def fill_loop(ents, lp)
      pts = lp[:points]
      loop_edges = lp[:edges]
      face = nil
      begin
        face = ents.add_face(pts)
      rescue StandardError
        face = nil
      end
      return true if face.is_a?(Sketchup::Face) && face.valid?
      begin
        loop_edges.each do |e|
          next unless e.valid?
          e.find_faces if e.faces.length == 1
        end
      rescue StandardError
        nil
      end
      loop_edges.all? { |e| !e.valid? || e.faces.length >= 2 }
    end

    # ---- 共面 / 重复 / 重叠面 -------------------------------------------------

    # 面所在平面：规范化朝向后的 (nx, ny, nz, d)，n·p = d
    def canonical_plane(face)
      n = Geo.face_normal(face)
      return nil if n.nil?
      p0 = Geo.face_point(face)
      return nil if p0.nil?
      nx = n.x.to_f
      ny = n.y.to_f
      nz = n.z.to_f
      d = Geo.dot(n, p0)
      flip = false
      if nx < -1.0e-6
        flip = true
      elsif nx.abs <= 1.0e-6
        if ny < -1.0e-6
          flip = true
        elsif ny.abs <= 1.0e-6 && nz < 0.0
          flip = true
        end
      end
      if flip
        nx = -nx
        ny = -ny
        nz = -nz
        d = -d
      end
      [nx, ny, nz, d]
    end

    def plane_q(value)
      (value / 0.05).round
    end

    # 找出全部重复 / 重叠共面面：返回 {:drops=>应删除的面, :overlaps=>部分重叠的面对}
    def duplicate_analysis(faces)
      drops = []
      overlaps = []
      entries = []
      faces.each do |f|
        cp = canonical_plane(f)
        entries << [f, cp] if cp
      end
      return {:drops => drops, :overlaps => overlaps} if entries.length < 2

      buckets = {}
      entries.each do |f, cp|
        key = [plane_q(cp[0]), plane_q(cp[1]), plane_q(cp[2]), plane_q(cp[3])]
        (buckets[key] ||= []) << f
      end

      tested = {}
      entries.each do |f, cp|
        kx = plane_q(cp[0])
        ky = plane_q(cp[1])
        kz = plane_q(cp[2])
        kd = plane_q(cp[3])
        dx = -1
        while dx <= 1
          dy = -1
          while dy <= 1
            dz = -1
            while dz <= 1
              dd = -1
              while dd <= 1
                list = buckets[[kx + dx, ky + dy, kz + dz, kd + dd]]
                unless list.nil?
                  list.each do |g|
                    next if g.entityID == f.entityID
                    pair_key = f.entityID < g.entityID ? [f.entityID, g.entityID] : [g.entityID, f.entityID]
                    next if tested[pair_key]
                    tested[pair_key] = true
                    cg = canonical_plane(g)
                    next if cg.nil?
                    next if cp[0] * cg[0] + cp[1] * cg[1] + cp[2] * cg[2] < COPLANAR_DOT
                    next if (cp[3] - cg[3]).abs > PLANE_TOL * 2.0
                    relation = face_overlap_relation(f, g)
                    next if relation.nil?
                    if relation[0] == :duplicate
                      drops << relation[1]
                    else
                      overlaps << [relation[1], relation[2]]
                    end
                  end
                end
                dd += 1
              end
              dz += 1
            end
            dy += 1
          end
          dx += 1
        end
      end
      {:drops => drops.uniq { |f| f.entityID }, :overlaps => overlaps}
    end

    # 两个共面面的关系：nil（不相交）/ [:duplicate, 删除面, 保留面] / [:overlap, a, b]
    def face_overlap_relation(a, b)
      return nil unless Geo.boxes_overlap?(a.bounds, b.bounds, Geo::TOL * 2.0)
      area_a = safe_area(a)
      area_b = safe_area(b)
      pa = interior_point(a)
      pb = interior_point(b)
      return nil if pa.nil? || pb.nil?

      b_has_a = strict_inside?(b, pa)
      a_has_b = strict_inside?(a, pb)

      if b_has_a && a_has_b
        # 两个内部点互在对方内部：要判"完全重合"还须双方顶点都被对方包含、面积相当，
        # 否则是十字交叉这类部分重叠（如两条垂直的矩形在中点相交，两个内部点都在对方内部）
        tolerance = [area_a, area_b].max * 0.01 + 1.0e-6
        if vertices_within?(b, a) && vertices_within?(a, b) && (area_a - area_b).abs <= tolerance
          return area_a <= area_b ? [:duplicate, a, b] : [:duplicate, b, a]
        end
        return [:overlap, a, b]
      end
      if b_has_a
        return vertices_within?(b, a) ? [:duplicate, a, b] : [:overlap, a, b]
      end
      if a_has_b
        return vertices_within?(a, b) ? [:duplicate, b, a] : [:overlap, a, b]
      end

      # 内部点互不包含：仍可能部分重叠（十字交叉、边缘中点落进对方等）
      if vertices_partly_in?(a, b) || vertices_partly_in?(b, a) ||
         edges_midpoint_in?(a, b) || edges_midpoint_in?(b, a) ||
         polygons_cross?(a, b)
        return [:overlap, a, b]
      end
      nil
    rescue StandardError
      nil
    end

    def strict_inside?(face, point)
      face.classify_point(point) == Sketchup::Face::PointInside
    rescue StandardError
      false
    end

    def vertices_within?(outer, inner)
      ok_codes = [Sketchup::Face::PointInside, Sketchup::Face::PointOnEdge, Sketchup::Face::PointOnVertex]
      inner.vertices.all? { |v| ok_codes.include?(outer.classify_point(v.position)) }
    rescue StandardError
      false
    end

    def vertices_partly_in?(a, b)
      a.vertices.any? { |v| strict_inside?(b, v.position) }
    rescue StandardError
      false
    end

    def edges_midpoint_in?(a, b)
      a.edges.any? do |e|
        strict_inside?(b, Geo.midpoint(e.start.position, e.end.position))
      end
    rescue StandardError
      false
    end

    # 面上一个严格位于面内部的采样点（质心优先，其次从各边向内试探）
    def interior_point(face)
      inner_code = Sketchup::Face::PointInside
      begin
        verts = face.outer_loop.vertices.map { |v| v.position }
        if verts.length >= 3
          center = Geo.polygon_centroid(verts)
          return center if center && face.classify_point(center) == inner_code
        end
        face.edges.each do |e|
          dir = Geo.inward_direction(face, e)
          next if dir.nil?
          mid = Geo.midpoint(e.start.position, e.end.position)
          steps = [Geo::PROBE, Geo::PROBE * 0.25, 0.002]
          steps.each do |step|
            probe = Geo.point_at(mid, dir, step)
            return probe if face.classify_point(probe) == inner_code
          end
        end
      rescue StandardError
        return nil
      end
      nil
    end

    def plane_basis(normal)
      ref = Geo.vnew(0.0, 0.0, 1.0)
      ref = Geo.vnew(1.0, 0.0, 0.0) if normal.z.to_f.abs > 0.9
      u = Geo.unit(Geo.cross(ref, normal))
      return nil if u.nil?
      v = Geo.cross(normal, u)
      [u, v]
    end

    def project_outer(face, origin, u, v)
      pts = []
      face.outer_loop.vertices.each do |vert|
        vec = Geo.vector_between(origin, vert.position)
        pts << [Geo.dot(vec, u), Geo.dot(vec, v)]
      end
      pts
    end

    # 两个共面面的外轮廓在公共投影系下是否真有交叉穿越（端点相接不算）
    def polygons_cross?(a, b)
      normal = Geo.face_normal(a)
      return false if normal.nil?
      basis = plane_basis(normal)
      return false if basis.nil?
      origin = Geo.face_point(a)
      return false if origin.nil?
      pa = project_outer(a, origin, basis[0], basis[1])
      pb = project_outer(b, origin, basis[0], basis[1])
      return false if pa.length < 3 || pb.length < 3
      na = pa.length
      nb = pb.length
      i = 0
      while i < na
        a1 = pa[i]
        a2 = pa[(i + 1) % na]
        j = 0
        while j < nb
          b1 = pb[j]
          b2 = pb[(j + 1) % nb]
          return true if segments_proper_cross?(a1, a2, b1, b2)
          j += 1
        end
        i += 1
      end
      false
    rescue StandardError
      false
    end

    def segments_proper_cross?(p1, p2, q1, q2)
      eps = 1.0e-7
      d1x = p2[0] - p1[0]
      d1y = p2[1] - p1[1]
      d2x = q2[0] - q1[0]
      d2y = q2[1] - q1[1]
      r1 = d1x * (q1[1] - p1[1]) - d1y * (q1[0] - p1[0])
      r2 = d1x * (q2[1] - p1[1]) - d1y * (q2[0] - p1[0])
      return false if r1.abs <= eps || r2.abs <= eps
      return false if (r1 > 0.0) == (r2 > 0.0)
      r3 = d2x * (p1[1] - q1[1]) - d2y * (p1[0] - q1[0])
      r4 = d2x * (p2[1] - q1[1]) - d2y * (p2[0] - q1[0])
      return false if r3.abs <= eps || r4.abs <= eps
      (r3 > 0.0) != (r4 > 0.0)
    end

    def coplanar_same?(f1, f2)
      n1 = Geo.face_normal(f1)
      n2 = Geo.face_normal(f2)
      return false if n1.nil? || n2.nil?
      return false if Geo.dot(n1, n2) < COPLANAR_DOT
      p1 = Geo.face_point(f1)
      p2 = Geo.face_point(f2)
      return false if p1.nil? || p2.nil?
      Geo.dot(n1, Geo.vector_between(p1, p2)).abs <= PLANE_TOL
    end

    def coplanar_any?(f1, f2)
      n1 = Geo.face_normal(f1)
      n2 = Geo.face_normal(f2)
      return false if n1.nil? || n2.nil?
      return false if Geo.dot(n1, n2).abs < COPLANAR_DOT
      p1 = Geo.face_point(f1)
      p2 = Geo.face_point(f2)
      return false if p1.nil? || p2.nil?
      Geo.dot(n1, Geo.vector_between(p1, p2)).abs <= PLANE_TOL
    end

    # ---- 内部夹层（隔板） -----------------------------------------------------
    # 典型形态：实体内插入一块隔板，隔板每条边都被 3 个面共用，其中 2 个面共面
    # （被割开的原表面两半），隔板自己是"多出来的那一个面"。
    def find_internal_faces(faces)
      suspect = []
      faces.each do |f|
        edges = f.edges
        next if edges.empty?
        ok = true
        edges.each do |e|
          fs = e.faces
          if fs.length < 3
            ok = false
            break
          end
          others = []
          fs.each { |x| others << x if x.entityID != f.entityID }
          pair_found = false
          shares_plane = false
          i = 0
          while i < others.length
            shares_plane = true if coplanar_any?(f, others[i])
            j = i + 1
            while j < others.length
              pair_found = true if coplanar_any?(others[i], others[j])
              j += 1
            end
            i += 1
          end
          unless pair_found && !shares_plane
            ok = false
            break
          end
        end
        suspect << f if ok
      end
      suspect
    end

    # ---- 非流形顶点（蝴蝶结） -------------------------------------------------

    def find_bowtie_vertices(verts)
      bad = []
      verts.each do |v|
        fs = v.faces
        next if fs.length < 2
        parent = {}
        fs.each { |f| parent[f.entityID] = f.entityID }
        root_of = lambda do |x|
          r = x
          r = parent[r] while parent[r] != r
          r
        end
        v.edges.each do |e|
          ef = e.faces
          next if ef.length < 2
          base = root_of.call(ef[0].entityID)
          k = 1
          while k < ef.length
            f = ef[k]
            if parent.key?(f.entityID)
              other = root_of.call(f.entityID)
              parent[other] = base if other != base
            end
            k += 1
          end
        end
        roots = {}
        fs.each { |f| roots[root_of.call(f.entityID)] = true }
        bad << v if roots.length > 1
      end
      bad
    end

    # ---- 面朝向：并查集定相对翻转，再用有向体积决定整体内外 -------------------
    # 原理：闭合流形中，相邻两个面沿公共边的环走向必须相反。
    # Edge#reversed_in?(face) == true 表示在该面的环中这条边是"反着用"的。
    def orientation_flips(ents, faces)
      parent = {}
      rel = {}
      faces.each do |f|
        id = f.entityID
        parent[id] = id
        rel[id] = 0
      end
      root_of = lambda do |x|
        r = x
        parity = 0
        while parent[r] != r
          parity ^= rel[r]
          r = parent[r]
        end
        cur = x
        acc = 0
        while parent[cur] != cur
          nxt = parent[cur]
          old = rel[cur]
          parent[cur] = r
          rel[cur] = parity ^ acc
          acc ^= old
          cur = nxt
        end
        [r, parity]
      end

      ents.grep(Sketchup::Edge).each do |e|
        next unless e.valid?
        fs = e.faces
        next unless fs.length == 2
        fa = fs[0]
        fb = fs[1]
        next unless fa.valid? && fb.valid?
        next unless parent.key?(fa.entityID) && parent.key?(fb.entityID)
        ra = nil
        rb = nil
        begin
          ra = e.reversed_in?(fa)
          rb = e.reversed_in?(fb)
        rescue StandardError
          next
        end
        want = ra == rb ? 1 : 0
        r1, p1 = root_of.call(fa.entityID)
        r2, p2 = root_of.call(fb.entityID)
        next if r1 == r2
        parent[r2] = r1
        rel[r2] = want ^ p1 ^ p2
      end

      groups = {}
      faces.each do |f|
        r, parity = root_of.call(f.entityID)
        term = 0.0
        n = Geo.face_normal(f)
        p0 = Geo.face_point(f)
        term = Geo.dot(p0, n) * safe_area(f) if n && p0
        term = -term if parity == 1
        group = (groups[r] ||= {:flips => [], :volume => 0.0})
        group[:volume] += term
        group[:flips] << [f, parity]
      end

      result = []
      groups.each_value do |group|
        invert = group[:volume] < -1.0e-9
        group[:flips].each do |f, parity|
          need = (parity == 1) ^ invert
          result << f if need
        end
      end
      result
    end

    # ---- 合并共面分割线（删除同平面相邻两面之间的公共边，SketchUp 自动并面）----

    def merge_coplanar(ents, limit = 4000)
      count = 0
      tried = {}
      while count < limit
        target = nil
        ents.grep(Sketchup::Edge).each do |e|
          next unless e.valid?
          next if tried[e.entityID]
          if mergeable_coplanar_edge?(e)
            target = e
            break
          end
        end
        break if target.nil?
        tried[target.entityID] = true
        before = ents.grep(Sketchup::Face).length
        begin
          ents.erase_entities(target)
        rescue StandardError
          next
        end
        after = ents.grep(Sketchup::Face).length
        count += 1 if after < before
      end
      count
    end

    def mergeable_coplanar_edge?(edge)
      return false unless edge.valid?
      return false if edge.hidden?
      return false if edge.soft? || edge.smooth?
      return false unless edge.curve.nil?
      fs = edge.faces
      return false unless fs.length == 2
      f1 = fs[0]
      f2 = fs[1]
      return false unless f1.valid? && f2.valid?
      return false unless coplanar_same?(f1, f2)
      shared = 0
      f1.edges.each do |x|
        f2.edges.each do |y|
          shared += 1 if y.entityID == x.entityID
        end
      end
      shared == 1
    rescue StandardError
      false
    end

    # ---- 供「模型清理」复用的轻量入口 -----------------------------------------

    def duplicate_drops_in(ents)
      faces = ents.grep(Sketchup::Face).select { |f| f.valid? }
      return 0 if faces.empty?
      dup = duplicate_analysis(faces)
      drops = dup[:drops].select { |f| f.valid? }
      return 0 if drops.empty?
      safe_erase(ents, drops)
      drops.length
    end

    def remove_degenerate_in(ents)
      degen = ents.grep(Sketchup::Face).select { |f| f.valid? && safe_area(f) < MIN_FACE_AREA }
      return 0 if degen.empty?
      safe_erase(ents, degen)
      degen.length
    end

    # =========================================================================
    # 修复
    # =========================================================================

    def repair(target, unique = true)
      actions = Hash.new(0)
      ents = target[:ents]
      object = target[:object]
      return [] if ents.nil?

      # 共享定义的实例：先设为唯一，避免影响其它实例
      if unique && object &&
         (object.is_a?(Sketchup::Group) || object.is_a?(Sketchup::ComponentInstance))
        begin
          definition = object.definition
          if definition && definition.instances.length > 1
            object.make_unique
            actions[:unique] += 1
          end
        rescue StandardError
          nil
        end
        begin
          ents = object.definition.entities
          target[:ents] = ents
        rescue StandardError
          nil
        end
      end

      guard = 0
      while guard < 4
        guard += 1
        changed = false

        # 1. 悬空边、孤立顶点
        loose = ents.grep(Sketchup::Edge).select { |e| e.valid? && e.faces.empty? }
        unless loose.empty?
          n = safe_erase(ents, loose)
          actions[:loose] += n if n > 0
          changed = true if n > 0
        end
        all_verts = collect_vertices(ents.grep(Sketchup::Face), ents.grep(Sketchup::Edge))
        orphan = all_verts.select { |v| v.valid? && v.edges.empty? }
        unless orphan.empty?
          n = safe_erase(ents, orphan)
          actions[:orphan] += n if n > 0
          changed = true if n > 0
        end

        # 2. 退化面
        degen = ents.grep(Sketchup::Face).select { |f| f.valid? && safe_area(f) < MIN_FACE_AREA }
        unless degen.empty?
          n = safe_erase(ents, degen)
          actions[:degenerate] += n if n > 0
          changed = true if n > 0
        end

        # 3. 重复 / 完全重叠面
        faces_now = ents.grep(Sketchup::Face).select { |f| f.valid? }
        dup = duplicate_analysis(faces_now)
        drops = dup[:drops].select { |f| f.valid? }
        unless drops.empty?
          n = safe_erase(ents, drops)
          actions[:duplicate] += n if n > 0
          changed = true if n > 0
        end

        # 4. 内部夹层 / 隔板面
        faces_now = ents.grep(Sketchup::Face).select { |f| f.valid? }
        internals = find_internal_faces(faces_now).select { |f| f.valid? }
        unless internals.empty?
          n = safe_erase(ents, internals)
          actions[:internal] += n if n > 0
          changed = true if n > 0
        end

        # 5. 补平面开口环
        open = ents.grep(Sketchup::Edge).select { |e| e.valid? && e.faces.length == 1 }
        unless open.empty?
          structure = open_structure(open)
          filled = 0
          structure[:loops].each do |lp|
            next unless lp[:planar]
            next unless lp[:edges].all? { |e| e.valid? && e.faces.length == 1 }
            filled += 1 if fill_loop(ents, lp)
          end
          unless filled.zero?
            actions[:filled] += filled
            changed = true
          end
        end

        # 6. 合并共面分割线（隔板移除后会留下原表面的分割线）
        merged = merge_coplanar(ents)
        unless merged.zero?
          actions[:merged] += merged
          changed = true
        end

        break unless changed
      end

      # 7. 统一面朝向（仅在已经完全闭合时做，避免开口模型的体积符号无意义）
      faces_now = ents.grep(Sketchup::Face).select { |f| f.valid? }
      edges_now = ents.grep(Sketchup::Edge).select { |e| e.valid? }
      closed = !faces_now.empty? && !edges_now.empty? && edges_now.all? { |e| e.faces.length == 2 }
      if closed
        flips = orientation_flips(ents, faces_now).select { |f| f.valid? }
        unless flips.empty?
          count = 0
          flips.each do |f|
            begin
              f.reverse!
              count += 1
            rescue StandardError
              nil
            end
          end
          actions[:flipped] += count if count > 0
        end
      end

      format_actions(actions)
    end

    def format_actions(actions)
      lines = []
      lines << '实例设为唯一' if actions[:unique] > 0
      lines << "删除悬空边 #{actions[:loose]} 条" if actions[:loose] > 0
      lines << "删除孤立顶点 #{actions[:orphan]} 个" if actions[:orphan] > 0
      lines << "删除退化面 #{actions[:degenerate]} 个" if actions[:degenerate] > 0
      lines << "删除重复 / 重叠面 #{actions[:duplicate]} 个" if actions[:duplicate] > 0
      lines << "删除内部多余面（隔板）#{actions[:internal]} 个" if actions[:internal] > 0
      lines << "补齐平面开口 #{actions[:filled]} 处" if actions[:filled] > 0
      lines << "合并共面分割边 #{actions[:merged]} 条" if actions[:merged] > 0
      lines << "统一面朝向（翻转 #{actions[:flipped]} 个面）" if actions[:flipped] > 0
      lines
    end

    # =========================================================================
    # 报告文案
    # =========================================================================

    def describe(target, before, actions, after)
      lines = []
      label = target[:label]
      fixed = !actions.empty?
      issues = issue_texts(after)

      if after[:solid]
        vol = format_volume(after[:volume])
        vol_part = vol.empty? ? '' : "，体积 #{vol}"
        if fixed
          lines << "✅ #{label}：已修复为封闭实体（#{after[:faces]} 个面#{vol_part}）"
        else
          lines << "✅ #{label}：封闭实体（#{after[:faces]} 个面#{vol_part}），可安全切片"
        end
        unless after[:nonplanar_faces].empty?
          lines << "  ℹ 另有 #{after[:nonplanar_faces].length} 个扭曲（非平面）面，切片软件通常会三角化；若报错可先手动三角化。"
        end
        return lines
      end

      # 仅"含嵌套对象"而本体没有任何缺陷：给出结构提示，不当成坏实体
      if issues.empty? && after[:nested] > 0
        if after[:faces].zero? && after[:edges].zero?
          lines << "ℹ #{label}：本体没有直接几何，仅包含 #{after[:nested]} 个子组 / 组件（已分别检查）"
        else
          lines << "ℹ #{label}：本体几何已闭合（#{after[:faces]} 个面），但内含 #{after[:nested]} 个子组 / 组件"
          lines << '  SketchUp 只有在单层几何时才把它当作单一实体；导出 STL 切片通常不受影响。要合并成单一实体，可炸开子对象后再体检。'
        end
        lines << "  已自动修复：#{actions.join('；')}" if fixed
        return lines
      end

      if fixed
        lines << "⚠ #{label}：修复后仍不是封闭实体（#{after[:faces]} 个面）"
        lines << "  已自动修复：#{actions.join('；')}"
      else
        lines << "⚠ #{label}：不是封闭实体（#{before[:faces]} 个面）"
      end

      if issues.empty?
        if after[:faces].zero? && after[:edges].zero?
          lines << '  ℹ 空对象（没有面或边）。'
        else
          lines << '  ℹ 未发现可自动识别的几何缺陷。'
        end
      else
        lines << '  仍需手动处理：'
        issues.each { |item| lines << "    · #{item}" }
      end
      lines
    end

    def issue_texts(res)
      list = []
      unless res[:open_loops].empty?
        planar = res[:open_loops].select { |lp| lp[:planar] }
        nonplanar = res[:open_loops].length - planar.length
        if planar.length > 0
          total_mm = 0.0
          planar.each { |lp| total_mm += lp[:length_mm].to_f }
          list << "开口 #{planar.length} 处（可补的平面缺口，总边长 #{format('%.1f', total_mm)} mm）"
        end
        list << "非平面开口 #{nonplanar} 处（形状扭曲，需手动补面）" if nonplanar > 0
      end
      unless res[:open_chains].empty?
        list << "未闭合的开口边 #{res[:open_chains].length} 条（边界不成环，需手动处理）"
      end
      unless res[:isolated_faces].empty?
        list << "孤立面片 #{res[:isolated_faces].length} 个（不属于闭合壳体，可手动删除）"
      end
      unless res[:nonmanifold_edges].empty?
        list << "非流形边 #{res[:nonmanifold_edges].length} 条（被 3 个及以上面共用#{edge_location(res[:nonmanifold_edges][0])}）"
      end
      unless res[:bowtie_vertices].empty?
        list << "非流形顶点（蝴蝶结）#{res[:bowtie_vertices].length} 个（两个壳体只共用一个顶点#{vertex_location(res[:bowtie_vertices][0])}）"
      end
      list << "内部多余面（隔板 / 夹层）#{res[:internal_faces].length} 个" unless res[:internal_faces].empty?
      list << "重复 / 完全重叠面 #{res[:duplicate_drops].length} 个" unless res[:duplicate_drops].empty?
      list << "部分重叠的共面面 #{res[:overlap_pairs].length} 对（无法自动分离，需手动修）" unless res[:overlap_pairs].empty?
      list << "悬空边（不属于任何面）#{res[:loose_edges].length} 条" unless res[:loose_edges].empty?
      list << "孤立顶点 #{res[:orphan_vertices].length} 个" unless res[:orphan_vertices].empty?
      list << "退化面（面积≈0）#{res[:degenerate_faces].length} 个" unless res[:degenerate_faces].empty?
      list << "面朝向不一致 / 整体反向：#{res[:flip_faces].length} 个面" unless res[:flip_faces].empty?
      unless res[:nonplanar_faces].empty?
        list << "扭曲（非平面）面 #{res[:nonplanar_faces].length} 个"
      end
      list
    end

    def edge_location(edge)
      return '' if edge.nil?
      begin
        mid = Geo.midpoint(edge.start.position, edge.end.position)
        format('，如 (%.1f, %.1f, %.1f) mm', mid.x.to_mm, mid.y.to_mm, mid.z.to_mm)
      rescue StandardError
        ''
      end
    end

    def vertex_location(vertex)
      return '' if vertex.nil?
      begin
        pt = vertex.position
        format('，如 (%.1f, %.1f, %.1f) mm', pt.x.to_mm, pt.y.to_mm, pt.z.to_mm)
      rescue StandardError
        ''
      end
    end

    def format_volume(in3)
      return '' if in3.nil? || in3 <= 0.0
      cm3 = in3 * IN3_TO_CM3
      if cm3 >= 1.0
        "#{format('%.1f', cm3)} cm³"
      else
        "#{format('%.3f', cm3)} cm³"
      end
    rescue StandardError
      ''
    end
  end
end
