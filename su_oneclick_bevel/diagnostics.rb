# encoding: UTF-8
#-----------------------------------------------------------------------------
# 内置自检 / 诊断
#
# 在临时组里建 1m 立方体，依次验证：倒角（12 棱）、圆角（4 竖棱）、相交边组
# （顶面 4 棱成环 / 同顶点 3 棱），以及 v1.1.0 起的实体体检 / 修复（健康、缺面、
# 体内隔板、整体翻面、单面翻面）与模型清理（孤立线段）；统计结果后整体
# abort_operation —— 模型不会留下任何东西。
#
# 用途：确认插件内核在当前 SketchUp 版本 / Ruby 版本上工作正常；
#       用户报障时也可先跑一次，把结果发回来。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Diagnostics
    module_function

    def run
      model = Sketchup.active_model
      return UI.messagebox('请先打开一个模型再运行自检。') if model.nil?

      lines = []
      model.start_operation('一键倒角自检（不保留）', true)
      begin
        lines.concat(chamfer_test(model, 1.m, 0.1.m))
        lines << ''
        lines.concat(fillet_test(model, 1.m, 0.1.m, 8))
        lines << ''
        lines.concat(loop_group_test(model, 1.m, 0.1.m, 6))
        lines << ''
        lines.concat(corner_group_test(model, 1.m, 0.1.m, 6))
        lines << ''
        lines.concat(solid_check_tests(model, 1.m))
        lines << ''
        lines.concat(clean_test(model, 1.m))
      rescue StandardError => error
        lines << "自检过程中出现异常：#{error.class}: #{error.message}"
        frame = (error.backtrace || []).find { |l| l.to_s.include?('su_oneclick_bevel') }
        lines << "  位置：#{frame}" if frame
        backtrace = error.backtrace
        puts backtrace.join("\n") if backtrace
      ensure
        model.abort_operation
        Targets.invalidate_cache
      end

      lines << ''
      lines << '以上测试几何已整体撤销，模型未发生改变。'
      lines << "插件版本 #{SUOneClickBevel::VERSION}"
      lines << "SketchUp #{Sketchup.version} / Ruby #{RUBY_VERSION}"
      text = lines.join("\n")
      puts '=== 一键倒角 自检 ==='
      puts text
      UI.messagebox(text)
    end

    def chamfer_test(model, size, dist)
      lines = []
      group = model.active_entities.add_group
      group.name = '自检-倒角'
      build_cube(group, size)
      edges = group.entities.grep(Sketchup::Edge)
      faces = group.entities.grep(Sketchup::Face)
      lines << "【倒角】初始立方体：#{edges.length} 条边 / #{faces.length} 个面"

      Targets.invalidate_cache
      records = edges.map { |edge| Targets::Record.new(edge) }
      success = 0
      reasons = {}
      records.each do |record|
        edge = Targets.resolve(record)
        if edge.nil?
          bump(reasons, '边已失效（无法定位）')
          next
        end
        begin
          Engine.chamfer(edge, dist)
          success += 1
        rescue SkipError => error
          bump(reasons, error.message)
        rescue CutError => error
          bump(reasons, "执行失败：#{error.message}")
        end
      end

      counts = collect(group)
      lines << "  成功 #{success} / #{records.length} 条；当前 #{counts[:faces]} 个面"
      lines << "  非流形边：#{counts[:open_edges]} 条#{counts[:open_edges].zero? ? '（闭合）' : '（⚠ 存在开口）'}"
      unless reasons.empty?
        lines << '  跳过原因：'
        reasons.each { |reason, count| lines << "    · #{reason} ×#{count}" }
      end
      lines
    end

    def fillet_test(model, size, radius, segments)
      lines = []
      group = model.active_entities.add_group
      group.name = '自检-圆角'
      build_cube(group, size)
      vertical = group.entities.grep(Sketchup::Edge).select do |edge|
        (edge.start.position.z - edge.end.position.z).abs > size * 0.5
      end
      lines << "【圆角】立方体 #{vertical.length} 条竖棱，半径 #{format('%.0f mm', radius.to_mm)}，分段 #{segments}"

      success = 0
      reasons = {}
      vertical.each do |edge|
        begin
          Engine.fillet(edge, radius, segments)
          success += 1
        rescue SkipError => error
          bump(reasons, error.message)
        rescue CutError => error
          bump(reasons, "执行失败：#{error.message}")
        end
      end

      counts = collect(group)
      lines << "  成功 #{success} / #{vertical.length} 条；当前 #{counts[:faces]} 个面"
      lines << "  非流形边：#{counts[:open_edges]} 条#{counts[:open_edges].zero? ? '（闭合）' : '（⚠ 存在开口）'}"
      unless reasons.empty?
        lines << '  跳过原因：'
        reasons.each { |reason, count| lines << "    · #{reason} ×#{count}" }
      end
      lines
    end

    # 相交边组测试：立方体顶面 4 条边一起圆角（每条边在每个顶点都与相邻边相交）
    def loop_group_test(model, size, radius, segments)
      lines = []
      group = model.active_entities.add_group
      group.name = '自检-相交边组'
      build_cube(group, size)
      top = group.entities.grep(Sketchup::Edge).select do |edge|
        (edge.start.position.z - size).abs < 0.001.mm && (edge.end.position.z - size).abs < 0.001.mm
      end
      lines << "【相交边组】顶面 #{top.length} 条边一起圆角，半径 #{format('%.0f mm', radius.to_mm)}，分段 #{segments}"
      begin
        config = {
          'offset_mm' => radius.to_mm.to_f,
          'segments' => segments,
          'skip_curves' => true,
          'inherit_material' => true,
          'smooth_fillet' => true
        }
        GroupEngine.run(top, 'fillet', config)
        counts = collect(group)
        lines << "  成功；当前 #{counts[:faces]} 个面"
        lines << "  非流形边：#{counts[:open_edges]} 条#{counts[:open_edges].zero? ? '（闭合）' : '（⚠ 存在开口）'}"
        lines << "  悬空边（不属于任何面）：#{counts[:loose_edges]} 条#{counts[:loose_edges].zero? ? '' : '（⚠ 有残留）'}"
      rescue SkipError => error
        lines << "  跳过：#{error.message}"
      rescue CutError => error
        lines << "  执行失败：#{error.message}"
      end
      lines
    end

    # 相交边组测试 2：立方体某个顶点的 3 条棱一起圆角（切缝端点直接落在所选边上，
    # 原边会被 explode 打断成两段 —— 覆盖"种子边按几何重新定位"的路径）
    def corner_group_test(model, size, radius, segments)
      lines = []
      group = model.active_entities.add_group
      group.name = '自检-顶点三棱'
      build_cube(group, size)
      corner = Geom::Point3d.new(0, 0, 0)
      three = group.entities.grep(Sketchup::Edge).select do |edge|
        Geo.distance(edge.start.position, corner) < 0.001.mm ||
          Geo.distance(edge.end.position, corner) < 0.001.mm
      end
      lines << "【相交边组·顶点】同一顶点的 #{three.length} 条棱一起圆角，半径 #{format('%.0f mm', radius.to_mm)}，分段 #{segments}"
      begin
        config = {
          'offset_mm' => radius.to_mm.to_f,
          'segments' => segments,
          'skip_curves' => true,
          'inherit_material' => true,
          'smooth_fillet' => true
        }
        GroupEngine.run(three, 'fillet', config)
        counts = collect(group)
        lines << "  成功；当前 #{counts[:faces]} 个面"
        lines << "  非流形边：#{counts[:open_edges]} 条#{counts[:open_edges].zero? ? '（闭合）' : '（⚠ 存在开口）'}"
        lines << "  悬空边（不属于任何面）：#{counts[:loose_edges]} 条#{counts[:loose_edges].zero? ? '' : '（⚠ 有残留）'}"
      rescue SkipError => error
        lines << "  跳过：#{error.message}"
      rescue CutError => error
        lines << "  执行失败：#{error.message}"
      end
      lines
    end

    def build_cube(group, size)
      points = [
        Geom::Point3d.new(0, 0, 0),
        Geom::Point3d.new(size, 0, 0),
        Geom::Point3d.new(size, size, 0),
        Geom::Point3d.new(0, size, 0)
      ]
      face = group.entities.add_face(points)
      if face && face.normal.z < 0
        face.reverse!
      end
      face.pushpull(size) if face
      face
    end

    # 实体体检 / 修复自检：健康、缺面补洞、体内隔板、整体翻面、单面翻面
    def solid_check_tests(model, size)
      lines = []
      half = size.to_f * 0.5

      # 1. 健康立方体
      g1 = model.active_entities.add_group
      g1.name = '自检-体检-健康'
      build_cube(g1, size)
      r1 = SolidCheck.analyze(SolidCheck.target_for_instance(g1))
      lines << "【实体体检】健康立方体：#{r1[:solid] ? '✅ 识别为封闭实体' : '⚠ 误报为不合格'}"

      # 2. 缺顶面 → 自动补洞
      g2 = model.active_entities.add_group
      g2.name = '自检-体检-缺口'
      build_cube(g2, size)
      top = g2.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      top.erase! if top
      t2 = SolidCheck.target_for_instance(g2)
      before = SolidCheck.analyze(t2)
      acts = SolidCheck.repair(t2)
      after = SolidCheck.analyze(t2)
      ok = !before[:open_loops].empty? && after[:solid]
      lines << "【实体体检】缺一面：检出开口 #{before[:open_loops].length} 处 → 修复（#{acts.join('；')}）→ #{ok ? '✅ 恢复封闭实体' : '⚠ 修复失败'}"

      # 3. 体内隔板 → 删内部面 + 合并共面分割线
      g3 = model.active_entities.add_group
      g3.name = '自检-体检-隔板'
      build_cube(g3, size)
      g3.entities.add_face([
        Geom::Point3d.new(half, 0, 0), Geom::Point3d.new(half, size, 0),
        Geom::Point3d.new(half, size, size), Geom::Point3d.new(half, 0, size)
      ])
      t3 = SolidCheck.target_for_instance(g3)
      before = SolidCheck.analyze(t3)
      acts = SolidCheck.repair(t3)
      after = SolidCheck.analyze(t3)
      ok = !before[:internal_faces].empty? && after[:solid] && after[:faces] == 6
      lines << "【实体体检】体内隔板：检出内部面 #{before[:internal_faces].length} 个 / 非流形边 #{before[:nonmanifold_edges].length} 条 → 修复（#{acts.join('；')}）→ #{ok ? "✅ 恢复 #{after[:faces]} 面封闭实体" : '⚠ 修复失败'}"

      # 4. 全局面反向 → 统一朝向
      g4 = model.active_entities.add_group
      g4.name = '自检-体检-整体翻面'
      build_cube(g4, size)
      g4.entities.grep(Sketchup::Face).each(&:reverse!)
      t4 = SolidCheck.target_for_instance(g4)
      before = SolidCheck.analyze(t4)
      acts = SolidCheck.repair(t4)
      after = SolidCheck.analyze(t4)
      ok = !before[:flip_faces].empty? && after[:solid] && after[:flip_faces].empty?
      lines << "【实体体检】整体翻面：检出朝向错误 #{before[:flip_faces].length} 面 → 修复（#{acts.join('；')}）→ #{ok ? '✅ 朝向已统一' : '⚠ 修复失败'}"

      # 5. 单个顶面翻面 → 检出不一致并翻转该面
      g5 = model.active_entities.add_group
      g5.name = '自检-体检-单面翻面'
      build_cube(g5, size)
      top5 = g5.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      top5.reverse! if top5
      t5 = SolidCheck.target_for_instance(g5)
      before = SolidCheck.analyze(t5)
      acts = SolidCheck.repair(t5)
      after = SolidCheck.analyze(t5)
      ok = before[:flip_faces].length == 1 && after[:solid]
      lines << "【实体体检】单面翻面：检出朝向错误 #{before[:flip_faces].length} 面 → 修复（#{acts.join('；')}）→ #{ok ? '✅ 已翻转回正确朝向' : '⚠ 修复失败'}"

      lines
    end

    # 模型清理自检：孤立线段
    def clean_test(model, size)
      group = model.active_entities.add_group
      group.name = '自检-清理'
      group.entities.add_line([0, 0, 0], [size, 0, 0])
      stats = ModelClean.perform(model, {
        'clean_loose' => true, 'clean_unused' => false,
        'clean_duplicates' => false, 'clean_coplanar' => false, 'clean_hidden' => false
      }, false)
      removed = stats ? stats[:loose_edges].to_i : 0
      lines = ["【模型清理】孤立线段：删除 #{removed} 条#{removed > 0 ? '（✅）' : '（⚠ 未检出）'}"]
      lines
    end

    def collect(group)
      edges = group.entities.grep(Sketchup::Edge)
      {
        :faces => group.entities.grep(Sketchup::Face).length,
        :open_edges => edges.count { |edge| edge.faces.length != 2 },
        :loose_edges => edges.count { |edge| edge.faces.empty? }
      }
    end

    def bump(hash, key)
      hash[key] = (hash[key] || 0) + 1
    end
  end
end
