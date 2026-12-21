# encoding: UTF-8
# 真机复现脚本：由 SketchUp.exe -RubyStartup 启动，结果写入 tools/live_test.log
require 'sketchup.rb'

LIVE_LOG = File.expand_path('live_test.log', __dir__)
PLUGIN_DIR = File.expand_path('../su_oneclick_bevel', __dir__)

File.open(LIVE_LOG, 'a:UTF-8') { |f| f.puts("BOOT #{Time.now} pid=#{Process.pid}") }

def live_log(msg)
  File.open(LIVE_LOG, 'a:UTF-8') { |f| f.puts(msg) }
end

def live_run_case(label, mode, param_mm, segments, picker)
  model = Sketchup.active_model
  live_log "--- #{label} (#{mode} #{param_mm}mm seg=#{segments})"
  model.start_operation("live-#{label}", true)
  begin
    group = model.active_entities.add_group
    pts = [
      Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(36, 0, 0),
      Geom::Point3d.new(36, 36, 0), Geom::Point3d.new(0, 36, 0)
    ]
    face = group.entities.add_face(pts)
    face.reverse! if face && face.normal.z < 0
    face.pushpull(36) if face
    edges = picker.call(group.entities.grep(Sketchup::Edge))
    live_log "picked #{edges.length} edges"
    config = {
      'offset_mm' => param_mm.to_f,
      'segments' => segments,
      'skip_curves' => true,
      'inherit_material' => true,
      'smooth_fillet' => true
    }
    begin
      if edges.length >= 2
        SUOneClickBevel::GroupEngine.run(edges, mode, config)
      elsif mode == 'fillet'
        SUOneClickBevel::Engine.fillet(edges[0], param_mm.to_f.mm, segments, :skip_curves => true)
      else
        SUOneClickBevel::Engine.chamfer(edges[0], param_mm.to_f.mm, :skip_curves => true)
      end
      all = group.entities.grep(Sketchup::Edge)
      bad = all.count { |e| e.faces.length != 2 }
      loose = all.count { |e| e.faces.empty? }
      live_log "OK faces=#{group.entities.grep(Sketchup::Face).length} nonmanifold=#{bad} loose=#{loose}"
    rescue Exception => e
      live_log "ERR #{e.class}: #{e.message}"
      live_log (e.backtrace || []).join("\n")
    end
  rescue Exception => e
    live_log "OUTER #{e.class}: #{e.message}"
    live_log (e.backtrace || []).join("\n")
  ensure
    model.abort_operation
  end
end

UI.start_timer(1.5, false) do
  begin
    live_log "START #{Time.now} SketchUp #{Sketchup.version} Ruby #{RUBY_VERSION}"
    load File.join(PLUGIN_DIR, 'main.rb')
    live_log "LOADED #{SUOneClickBevel::VERSION}"
    live_log "loc=#{SUOneClickBevel::Engine.method(:appearance_of).source_location.inspect} #{SUOneClickBevel::GroupEngine.method(:source_face_of).source_location.inspect}"
    model = Sketchup.active_model
    live_log "model=#{model.inspect}"
    if model
      top = lambda do |edges|
        edges.select { |e| (e.start.position.z - 36.0).abs < 0.01 && (e.end.position.z - 36.0).abs < 0.01 }
      end
      corner2 = lambda do |edges|
        t = top.call(edges)
        # 顶面 4 边里挑共享顶点 (0,0,36) 的两条：x 向与 y 向
        t.select do |e|
          vs = [e.start.position, e.end.position]
          vs.any? { |p| (p.x).abs < 0.01 && (p.y).abs < 0.01 }
        end
      end
      corner3 = lambda do |edges|
        edges.select do |e|
          vs = [e.start.position, e.end.position]
          vs.any? { |p| p.x.abs < 0.01 && p.y.abs < 0.01 && p.z.abs < 0.01 }
        end
      end
      single = lambda { |edges| [edges.find { |e| (e.start.position.z - e.end.position.z).abs > 18.0 }] }

      live_run_case('顶面2棱相交-圆角', 'fillet', 10, 7, corner2)
      live_run_case('顶面2棱相交-倒角', 'chamfer', 10, 7, corner2)
      live_run_case('顶面4棱成环-圆角', 'fillet', 10, 7, top)
      live_run_case('顶面4棱成环-倒角', 'chamfer', 10, 7, top)
      live_run_case('顶点3棱-圆角', 'fillet', 10, 7, corner3)
      live_run_case('顶点3棱-倒角', 'chamfer', 10, 7, corner3)
      live_run_case('单条竖棱-圆角', 'fillet', 10, 7, single)
      live_run_case('单条竖棱-倒角', 'chamfer', 10, 7, single)
      # 与用户操作一致：选中顶面一个面 → Targets 展开为 4 条边 → GroupEngine
      begin
        live_log '--- 选顶面一个面（Targets 展开）→ 圆角'
        model.start_operation('live-sel', true)
        grp = model.active_entities.add_group
        f0 = grp.entities.add_face([Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(36, 0, 0), Geom::Point3d.new(36, 36, 0), Geom::Point3d.new(0, 36, 0)])
        f0.reverse! if f0.normal.z < 0
        f0.pushpull(36)
        topface = grp.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
        model.selection.clear
        model.selection.add(topface)
        recs = SUOneClickBevel::Targets.from_selection(model.selection, :make_unique => false)
        eds = recs.map { |r| SUOneClickBevel::Targets.resolve(r) }.compact
        live_log "records=#{recs.length} resolved_edges=#{eds.length}"
        if eds.length >= 2
          SUOneClickBevel::GroupEngine.run(eds, 'fillet', 'offset_mm' => 10.0, 'segments' => 7, 'skip_curves' => true, 'inherit_material' => true, 'smooth_fillet' => true)
          all = grp.entities.grep(Sketchup::Edge)
          live_log "OK faces=#{grp.entities.grep(Sketchup::Face).length} nonmanifold=#{all.count { |e| e.faces.length != 2 }} loose=#{all.count { |e| e.faces.empty? }}"
        end
      rescue Exception => e
        live_log "ERR #{e.class}: #{e.message}"
        live_log (e.backtrace || []).join("\n")
      ensure
        model.selection.clear rescue nil
        model.abort_operation rescue nil
      end
    end
    live_log "DONE"
  rescue Exception => e
    live_log "FATAL #{e.class}: #{e.message}"
    live_log (e.backtrace || []).join("\n")
  ensure
    UI.start_timer(1.0, false) { Sketchup.quit }
  end
end
