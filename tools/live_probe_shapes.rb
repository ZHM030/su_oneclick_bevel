# encoding: UTF-8
# 真机探针：多边形 / 圆柱 / 方管 等形状在现有引擎下的行为
# 运行：SketchUp.exe 模型副本 -RubyStartup tools/live_probe_shapes.rb
require 'sketchup.rb'
LOG = File.expand_path('live_probe.log', __dir__)
PLUGIN_DIR = File.expand_path('../su_oneclick_bevel', __dir__)

def plog(msg)
  File.open(LOG, 'a:UTF-8') { |f| f.puts(msg) }
end

File.open(LOG, 'w:UTF-8') { |f| f.puts("BOOT #{Time.now}") }

# 屏蔽弹窗，结果写入日志
module UI
  class << self
    def messagebox(*args)
      plog("MSGBOX >>> #{args.first.to_s.gsub("\n", ' | ')}")
      IDOK
    end
  end
end

def add_hex_prism(ents, radius, height, sides)
  # 用 add_ngon（多边形曲线）建底面再推拉
  if ents.respond_to?(:add_ngon)
    begin
      ng = ents.add_ngon([0, 0, 0], [0, 0, 1], radius, sides)
      return nil if ng.nil?
    rescue StandardError
      nil
    end
  end
  ents.add_circle([0, 0, 0], [0, 0, 1], radius, sides)
end

def add_prism(ents, radius, height, sides)
  c = Geom::Point3d.new(0, 0, 0)
  n = Geom::Vector3d.new(0, 0, 1)
  if ents.respond_to?(:add_ngon)
    begin
      ents.add_ngon(c, n, radius, sides)
    rescue StandardError
      nil
    end
  end
  edges = ents.grep(Sketchup::Edge)
  face = ents.grep(Sketchup::Face).max_by { |f| f.area }
  if face.nil?
    begin
      face = ents.add_face(edges)
    rescue StandardError => e
      plog("  add_face(edges) failed: #{e.class}: #{e.message}")
    end
  end
  return nil unless face
  face.reverse! if face.normal.z < 0
  face.pushpull(height)
  face
end

def add_tube(ents, outer, inner, height)
  o = ents.add_face([Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(outer, 0, 0),
                     Geom::Point3d.new(outer, outer, 0), Geom::Point3d.new(0, outer, 0)])
  o.reverse! if o.normal.z < 0
  a = (outer - inner) / 2.0
  i = ents.add_face([Geom::Point3d.new(a, a, 0), Geom::Point3d.new(a + inner, a, 0),
                     Geom::Point3d.new(a + inner, a + inner, 0), Geom::Point3d.new(a, a + inner, 0)])
  i.erase! if i && i.valid?
  ring = ents.grep(Sketchup::Face).max_by { |f| f.area }
  ring.pushpull(height) if ring
  ring
end

def add_pocket(ents, outer, inner, height, depth)
  o = ents.add_face([Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(outer, 0, 0),
                     Geom::Point3d.new(outer, outer, 0), Geom::Point3d.new(0, outer, 0)])
  o.reverse! if o.normal.z < 0
  o.pushpull(height)
  top = ents.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
  return nil unless top
  a = (outer - inner) / 2.0
  pts = [Geom::Point3d.new(a, a, height), Geom::Point3d.new(a + inner, a, height),
         Geom::Point3d.new(a + inner, a + inner, height), Geom::Point3d.new(a, a + inner, height)]
  hole = ents.add_face(pts)
  if hole
    hole.reverse! if hole.normal.z > 0
    hole.pushpull(-depth)
  end
  top
end

def inspect_group(g)
  ents = g.entities
  edges = ents.grep(Sketchup::Edge)
  faces = ents.grep(Sketchup::Face)
  curved = edges.count { |e| e.curve }
  soft = edges.count { |e| e.soft? }
  plog("  edges=#{edges.length} faces=#{faces.length} curved=#{curved} soft=#{soft} manifold=#{g.manifold?} vol=#{g.volume}")
  # 取一个顶面，打印其边信息
  top = faces.max_by { |f| f.vertices.map { |v| v.position.z.to_f }.sum / f.vertices.length }
  if top
    te = top.edges
    plog("  top face edges=#{te.length} area=#{top.area.round(2)} normal=#{[top.normal.x, top.normal.y, top.normal.z].map { |x| x.round(2)}.inspect}")
    te.first(3).each do |e|
      vs = e.faces.map { |f| f.normal }
      th = nil
      if vs.length == 2
        d = vs[0].dot(vs[1]).to_f
        d = -1.0 if d < -1.0
        d = 1.0 if d > 1.0
        th = (180.0 - Math.acos(d) * 180.0 / Math::PI).round(1)
      end
      plog("    edge len=#{e.length.to_f.round(2)} curve=#{!e.curve.nil?} soft=#{e.soft?} faces=#{vs.length} dihedral=#{th}")
    end
  end
  top
end

def run_case(label, mode, param, group, select_kind, log_extra = true)
  model = Sketchup.active_model
  plog("--- CASE #{label} mode=#{mode} param=#{param} select=#{select_kind}")
  begin
    model.selection.clear
    if select_kind == :group
      model.selection.add(group)
    elsif select_kind == :top_face
      top = group.entities.grep(Sketchup::Face).max_by { |f| f.vertices.map { |v| v.position.z.to_f }.sum / f.vertices.length }
      model.selection.add(top)
    elsif select_kind == :top_outer_face
      top = group.entities.grep(Sketchup::Face).select { |f| f.normal.z > 0.9 }.max_by { |f| f.area }
      model.selection.add(top)
    end
    recs = SUOneClickBevel::Targets.from_selection(model.selection, :make_unique => false)
    plog("  records=#{recs.length}")
    cfg = {
      'offset_mm' => param.to_f, 'segments' => 6, 'skip_curves' => true,
      'inherit_material' => true, 'smooth_fillet' => true
    }
    SUOneClickBevel::Commands.execute(model, recs, mode, cfg)
    all = group.entities.grep(Sketchup::Edge)
    bad = all.count { |e| e.faces.length != 2 }
    loose = all.count { |e| e.faces.empty? }
    plog("  RESULT faces=#{group.entities.grep(Sketchup::Face).length} nonmanifold=#{bad} loose=#{loose} manifold=#{group.manifold?} valid=#{group.valid?}")
  rescue Exception => e
    plog("  EXC #{e.class}: #{e.message}")
    plog((e.backtrace || []).first(6).join("\n"))
  end
end

UI.start_timer(1.5, false) do
  begin
    load File.join(PLUGIN_DIR, 'main.rb')
    plog("LOADED #{SUOneClickBevel::VERSION} SketchUp=#{Sketchup.version} Ruby=#{RUBY_VERSION}")
    model = Sketchup.active_model
    model.entities.clear!

    # 1 六边形棱柱（add_ngon / add_circle 曲线边）
    g1 = model.entities.add_group
    add_prism(g1.entities, 30.0, 30.0, 6)
    plog('=== HEX PRISM (curve)')
    inspect_group(g1)
    run_case('六边形顶面-倒角', 'chamfer', 5, g1, :top_face)
    g1.erase! if g1.valid?

    # 2 六边形棱柱（炸开曲线后）
    g2 = model.entities.add_group
    add_prism(g2.entities, 30.0, 30.0, 6)
    g2.entities.grep(Sketchup::Edge).each do |e|
      begin
        e.explode_curve if e.curve
      rescue Exception
        nil
      end
    end
    plog('=== HEX PRISM (exploded curve)')
    inspect_group(g2)
    run_case('六边形顶面-倒角(已炸开)', 'chamfer', 5, g2, :top_face)
    g2.erase! if g2.valid?

    # 3 圆柱（24 段）
    g3 = model.entities.add_group
    add_prism(g3.entities, 30.0, 40.0, 24)
    plog('=== CYLINDER 24')
    inspect_group(g3)
    run_case('圆柱顶面-倒角', 'chamfer', 5, g3, :top_face)
    g3.erase! if g3.valid?

    # 4 方管（通孔）
    g4 = model.entities.add_group
    add_tube(g4.entities, 60.0, 30.0, 30.0)
    plog('=== TUBE')
    inspect_group(g4)
    run_case('方管顶面-倒角', 'chamfer', 5, g4, :top_face)
    g4.erase! if g4.valid?

    # 5 带凹槽方块
    g5 = model.entities.add_group
    add_pocket(g5.entities, 60.0, 30.0, 30.0, 10.0)
    plog('=== POCKET')
    inspect_group(g5)
    run_case('凹槽顶面-倒角', 'chamfer', 5, g5, :top_face)
    g5.erase! if g5.valid?

    plog('DONE')
  rescue Exception => e
    plog("FATAL #{e.class}: #{e.message}")
    plog((e.backtrace || []).first(10).join("\n"))
  ensure
    UI.start_timer(0.8, false) { Sketchup.quit }
  end
end
