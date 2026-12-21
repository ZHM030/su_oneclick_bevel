# encoding: UTF-8
# 真机测试：实体体检 / 修复 与 模型清理
# 运行：SketchUp.exe 模型副本 -RubyStartup tools/live_check_test.rb
require 'sketchup.rb'
LOG = File.expand_path('live_check.log', __dir__)
PLUGIN_DIR = File.expand_path('../su_oneclick_bevel', __dir__)

def live_log(msg)
  File.open(LOG, 'a:UTF-8') { |f| f.puts(msg) }
end

File.open(LOG, 'w:UTF-8') { |f| f.puts("BOOT #{Time.now}") }

def build_cube(group, size)
  pts = [
    Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(size, 0, 0),
    Geom::Point3d.new(size, size, 0), Geom::Point3d.new(0, size, 0)
  ]
  face = group.entities.add_face(pts)
  face.reverse! if face && face.normal.z < 0
  face.pushpull(size) if face
  face
end

def report_case(name, ok, detail = '')
  live_log("CASE #{name}: #{ok ? 'PASS' : 'FAIL'} #{detail}")
end

UI.start_timer(1.5, false) do
  begin
    load File.join(PLUGIN_DIR, 'main.rb')
    live_log("LOADED #{SUOneClickBevel::VERSION} ruby=#{RUBY_VERSION}")
    model = Sketchup.active_model
    model.start_operation('live-check', true)
    size = 10.0

    # 1 健康立方体
    begin
      g = model.entities.add_group
      build_cube(g, size)
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      r = SUOneClickBevel::SolidCheck.analyze(t)
      report_case('健康立方体', r[:solid] && r[:faces] == 6 && r[:volume].to_f > 0,
                  "faces=#{r[:faces]} solid=#{r[:solid]} volume=#{r[:volume].inspect} issues=#{SUOneClickBevel::SolidCheck.issue_texts(r).inspect}")
    rescue Exception => e
      report_case('健康立方体', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 2 缺顶面 → 补洞
    begin
      g = model.entities.add_group
      build_cube(g, size)
      top = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      top.erase!
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      ok = before[:open_loops].length == 1 && before[:open_loops][0][:planar] && after[:solid] &&
           after[:faces] == 6 && (after[:volume].to_f - 1000.0).abs < 1.0
      report_case('缺顶面补洞', ok,
                  "before_open=#{before[:open_loops].length} actions=#{acts.inspect} after_faces=#{after[:faces]} solid=#{after[:solid]} vol=#{after[:volume].inspect}")
    rescue Exception => e
      report_case('缺顶面补洞', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 3 体内隔板
    begin
      g = model.entities.add_group
      build_cube(g, size)
      half = size * 0.5
      g.entities.add_face([Geom::Point3d.new(half, 0, 0), Geom::Point3d.new(half, size, 0),
                           Geom::Point3d.new(half, size, size), Geom::Point3d.new(half, 0, size)])
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      ok = !before[:internal_faces].empty? && before[:nonmanifold_edges].length == 4 && after[:solid] &&
           after[:faces] == 6 && (after[:volume].to_f - 1000.0).abs < 1.0
      report_case('体内隔板', ok,
                  "before_internal=#{before[:internal_faces].length} before_nm=#{before[:nonmanifold_edges].length} actions=#{acts.inspect} after_faces=#{after[:faces]} solid=#{after[:solid]} vol=#{after[:volume].inspect}")
    rescue Exception => e
      report_case('体内隔板', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 4 整体翻面
    begin
      g = model.entities.add_group
      build_cube(g, size)
      g.entities.grep(Sketchup::Face).each(&:reverse!)
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      top = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      ok = before[:flip_faces].length == 6 && after[:solid] && after[:flip_faces].empty? && !top.nil?
      report_case('整体翻面', ok,
                  "before_flips=#{before[:flip_faces].length} actions=#{acts.inspect} after_solid=#{after[:solid]} top_normal_z=#{top.nil? ? 'nil' : top.normal.z}")
    rescue Exception => e
      report_case('整体翻面', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 5 单面翻面
    begin
      g = model.entities.add_group
      build_cube(g, size)
      top = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      top.reverse!
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      top2 = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      ok = before[:flip_faces].length == 1 && after[:solid] && !top2.nil?
      report_case('单面翻面', ok,
                  "before_flips=#{before[:flip_faces].length} actions=#{acts.inspect} after_solid=#{after[:solid]} top_fixed=#{!top2.nil?}")
    rescue Exception => e
      report_case('单面翻面', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 6 悬空边
    begin
      g = model.entities.add_group
      build_cube(g, size)
      g.entities.add_line([size * 2, 0, 0], [size * 2, size, 0])
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      ok = before[:loose_edges].length == 1 && after[:solid] && after[:loose_edges].empty?
      report_case('悬空边', ok,
                  "before_loose=#{before[:loose_edges].length} actions=#{acts.inspect} after_solid=#{after[:solid]} after_loose=#{after[:loose_edges].length}")
    rescue Exception => e
      report_case('悬空边', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 7 共面分割面：不误报重复，可合并
    begin
      g = model.entities.add_group
      build_cube(g, size)
      tg = g.entities.add_group
      tg.entities.add_line([5, 0, 10], [5, 10, 10])
      tg.explode
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      r = SUOneClickBevel::SolidCheck.analyze(t)
      merge_count = SUOneClickBevel::SolidCheck.merge_coplanar(g.entities)
      faces_after = g.entities.grep(Sketchup::Face).length
      ok = r[:faces] == 7 && r[:duplicate_drops].empty? && r[:overlap_pairs].empty? && r[:solid] &&
           merge_count >= 1 && faces_after == 6
      report_case('共面分割面', ok,
                  "split_faces=#{r[:faces]} dup=#{r[:duplicate_drops].length} overlap=#{r[:overlap_pairs].length} solid=#{r[:solid]} merged=#{merge_count} faces_after=#{faces_after}")
    rescue Exception => e
      report_case('共面分割面', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 8 蝴蝶结（两三角形只共用一个顶点）
    begin
      g = model.entities.add_group
      f1 = g.entities.add_face([Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(0, 10, 0)])
      shared_pt = f1.vertices.first.position
      f2 = g.entities.add_face([shared_pt, Geom::Point3d.new(-10, 0, 0), Geom::Point3d.new(0, -10, 0)])
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      r = SUOneClickBevel::SolidCheck.analyze(t)
      report_case('蝴蝶结顶点', r[:bowtie_vertices].length >= 1,
                  "faces=#{r[:faces]} bowtie=#{r[:bowtie_vertices].length} issues=#{SUOneClickBevel::SolidCheck.issue_texts(r).inspect}")
    rescue Exception => e
      report_case('蝴蝶结顶点', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 9 嵌套组收集
    begin
      outer = model.entities.add_group
      inner = outer.entities.add_group
      build_cube(inner, size)
      model.selection.clear
      model.selection.add(outer)
      targets = SUOneClickBevel::SolidCheck.collect_targets(model)
      labels = targets.map { |x| x[:label] }
      outer_t = targets.find { |x| x[:object] == outer }
      inner_t = targets.find { |x| x[:object] == inner }
      outer_r = outer_t ? SUOneClickBevel::SolidCheck.analyze(outer_t) : nil
      inner_r = inner_t ? SUOneClickBevel::SolidCheck.analyze(inner_t) : nil
      ok = targets.length == 2 && outer_r && outer_r[:nested] == 1 && inner_r && inner_r[:solid]
      report_case('嵌套组收集', ok,
                  "count=#{targets.length} labels=#{labels.inspect} outer_nested=#{outer_r ? outer_r[:nested] : 'nil'} inner_solid=#{inner_r ? inner_r[:solid] : 'nil'}")
      model.selection.clear
    rescue Exception => e
      report_case('嵌套组收集', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 10 模型清理：未用资源 / 孤立线 / 隐藏对象 / 合并共面
    begin
      mg = model.entities.add_group
      build_cube(mg, size)
      mg.entities.add_line([size * 2, 0, 0], [size * 2, size, 0])
      hg = mg.entities.add_group
      hg.entities.add_line([-20, 0, 0], [-10, 0, 0])
      hg.hidden = true
      mat_name = '自检未用材质A'
      layer_name = '自检未用图层A'
      def_name = '自检未用定义A'
      model.materials.add(mat_name)
      model.layers.add(layer_name)
      model.definitions.add(def_name)
      matrix_before = mg.manifold?
      stats = SUOneClickBevel::ModelClean.perform(model, {
        'clean_unused' => true, 'clean_loose' => true, 'clean_duplicates' => true,
        'clean_coplanar' => true, 'clean_hidden' => true
      }, false)
      ok = !stats.nil? && stats[:materials] >= 1 && stats[:layers] >= 1 && stats[:definitions] >= 1 &&
           stats[:loose_edges] >= 1 && stats[:hidden_objects] >= 1 &&
           model.materials[mat_name].nil? && model.layers[layer_name].nil? &&
           model.definitions[def_name].nil? && !hg.valid? && mg.manifold? == true
      flags = "mats_nil=#{model.materials[mat_name].nil?} layers_nil=#{model.layers[layer_name].nil?} def_nil=#{model.definitions[def_name].nil?} cube_m=#{mg.manifold?}"
      report_case('模型清理', ok, "stats=#{stats.inspect} #{flags} counts m/l/d=#{model.materials.length}/#{model.layers.length}/#{model.definitions.length}")
    rescue Exception => e
      report_case('模型清理', false, "#{e.class}: #{e.message} #{e.backtrace.first(4).join(' | ')}")
    end

    # 13 重复面（PolygonMesh 造两片完全重合的四边形）
    begin
      g = model.entities.add_group
      mesh = Geom::PolygonMesh.new(16, 4)
      quad = [[0, 0, 0], [10, 0, 0], [10, 10, 0], [0, 10, 0]]
      i1 = quad.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      i2 = quad.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      mesh.add_polygon(i1)
      mesh.add_polygon(i2)
      g.entities.fill_from_mesh(mesh, true, 0, nil, nil)
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      ok = before[:faces] == 2 && before[:duplicate_drops].length == 1 && before[:overlap_pairs].empty? &&
           after[:faces] == 1 && after[:duplicate_drops].empty?
      report_case('重复面', ok, "before_faces=#{before[:faces]} drops=#{before[:duplicate_drops].length} overlap=#{before[:overlap_pairs].length} actions=#{acts.inspect} after_faces=#{after[:faces]}")
    rescue Exception => e
      report_case('重复面', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 14 部分重叠（两条垂直矩形在中心交叉，互不包含）
    begin
      g = model.entities.add_group
      mesh = Geom::PolygonMesh.new(16, 4)
      a_pts = [[0, 4, 0], [10, 4, 0], [10, 6, 0], [0, 6, 0]]
      b_pts = [[4, 0, 0], [6, 0, 0], [6, 10, 0], [4, 10, 0]]
      ia = a_pts.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      ib = b_pts.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      mesh.add_polygon(ia)
      mesh.add_polygon(ib)
      g.entities.fill_from_mesh(mesh, true, 0, nil, nil)
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      ok = before[:faces] == 2 && before[:duplicate_drops].empty? && before[:overlap_pairs].length == 1 &&
           after[:faces] == 2 && acts.empty?
      report_case('部分重叠面', ok, "before_faces=#{before[:faces]} drops=#{before[:duplicate_drops].length} overlap=#{before[:overlap_pairs].length} actions=#{acts.inspect} after_faces=#{after[:faces]} issues=#{SUOneClickBevel::SolidCheck.issue_texts(before).inspect}")
    rescue Exception => e
      report_case('部分重叠面', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 15 大面内套小面（小面被完全包含 → 删小留大）
    begin
      g = model.entities.add_group
      mesh = Geom::PolygonMesh.new(16, 4)
      big = [[0, 0, 0], [10, 0, 0], [10, 10, 0], [0, 10, 0]]
      small = [[2, 2, 0], [4, 2, 0], [4, 4, 0], [2, 4, 0]]
      i1 = big.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      i2 = small.map { |p| mesh.add_point(Geom::Point3d.new(p[0], p[1], p[2])) }
      mesh.add_polygon(i1)
      mesh.add_polygon(i2)
      g.entities.fill_from_mesh(mesh, true, 0, nil, nil)
      t = SUOneClickBevel::SolidCheck.target_for_instance(g)
      before = SUOneClickBevel::SolidCheck.analyze(t)
      acts = SUOneClickBevel::SolidCheck.repair(t)
      after = SUOneClickBevel::SolidCheck.analyze(t)
      kept_area = g.entities.grep(Sketchup::Face).map { |f| f.area.round(2) }
      ok = before[:faces] == 2 && before[:duplicate_drops].length == 1 && before[:overlap_pairs].empty? &&
           after[:faces] == 1 && kept_area == [100.0]
      report_case('面内重叠(删小留大)', ok, "drops=#{before[:duplicate_drops].length} overlap=#{before[:overlap_pairs].length} actions=#{acts.inspect} after_faces=#{after[:faces]} kept_area=#{kept_area.inspect}")
    rescue Exception => e
      report_case('面内重叠(删小留大)', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 11 inspect_and_fix 统计：嵌套容器本体干净 → nested_clean，子对象实体
    begin
      outer = model.entities.add_group
      inner = outer.entities.add_group
      build_cube(inner, size)
      model.selection.clear
      model.selection.add(outer)
      targets = SUOneClickBevel::SolidCheck.collect_targets(model)
      stats = {:solid => 0, :remaining => 0, :repaired => 0, :nested_clean => 0}
      log_lines = []
      targets.each do |t|
        result = SUOneClickBevel::SolidCheck.inspect_and_fix(t, stats)
        log_lines.concat(result[0])
      end
      ok = targets.length == 2 && stats[:nested_clean] == 1 && stats[:solid] == 1 && stats[:remaining] == 0
      report_case('报告统计(嵌套)', ok, "stats=#{stats.inspect} lines=#{log_lines.inspect}")
      model.selection.clear
    rescue Exception => e
      report_case('报告统计(嵌套)', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    # 12 内置自检新用例函数可直接运行（不弹窗）
    begin
      dlines = SUOneClickBevel::Diagnostics.solid_check_tests(model, 10.0)
      dlines.concat(SUOneClickBevel::Diagnostics.clean_test(model, 10.0))
      bad = dlines.select { |x| x.include?('⚠') }
      report_case('内置自检用例', bad.empty?, "lines=#{dlines.length} bad=#{bad.inspect}")
    rescue Exception => e
      report_case('内置自检用例', false, "#{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    end

    model.abort_operation
    live_log('DONE')
  rescue Exception => e
    live_log("FATAL #{e.class}: #{e.message}")
    live_log((e.backtrace || []).join("\n"))
    begin
      Sketchup.active_model.abort_operation rescue nil
    rescue Exception
      nil
    end
  end
  Sketchup.quit
end
