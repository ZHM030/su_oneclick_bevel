# encoding: UTF-8
# 真机探针 2：多边形 / 圆柱 / 方管 / 立方体 的 倒角 & 圆角，选面 & 选整组
# 运行：SketchUp.exe 模型副本 -RubyStartup tools/live_probe2.rb
require 'sketchup.rb'
LOG = File.expand_path('live_probe2.log', __dir__)
PLUGIN_DIR = File.expand_path('../su_oneclick_bevel', __dir__)

def plog(msg)
  File.open(LOG, 'a:UTF-8') { |f| f.puts(msg) }
end

File.open(LOG, 'w:UTF-8') { |f| f.puts("BOOT #{Time.now}") }

module UI
  class << self
    def messagebox(*args)
      plog("MSGBOX >>> #{args.first.to_s.gsub("\n", ' | ')}")
      IDOK
    end
  end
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
    face = ents.add_face(edges)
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

def add_box(ents, w, d, h)
  f = ents.add_face([Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(w, 0, 0),
                     Geom::Point3d.new(w, d, 0), Geom::Point3d.new(0, d, 0)])
  f.reverse! if f.normal.z < 0
  f.pushpull(h)
  f
end

def run_case(label, mode, param, group, select_kind, sides = 6)
  model = Sketchup.active_model
  before_vol = group.volume
  before_faces = group.entities.grep(Sketchup::Face).length
  plog("--- CASE #{label} mode=#{mode} param=#{param} select=#{select_kind}")
  begin
    model.selection.clear
    if select_kind == :group
      model.selection.add(group)
    else
      top = group.entities.grep(Sketchup::Face).max_by { |f| f.vertices.map { |v| v.position.z.to_f }.sum / f.vertices.length }
      model.selection.add(top)
    end
    recs = SUOneClickBevel::Targets.from_selection(model.selection, :make_unique => false)
    cfg = {
      'offset_mm' => param.to_f, 'segments' => 6, 'skip_curves' => true,
      'inherit_material' => true, 'smooth_fillet' => true
    }
    SUOneClickBevel::Commands.execute(model, recs, mode, cfg)
    all = group.entities.grep(Sketchup::Edge)
    bad = all.count { |e| e.faces.length != 2 }
    loose = all.count { |e| e.faces.empty? }
    soft = all.count { |e| e.soft? }
    faces = group.entities.grep(Sketchup::Face)
    tiny = faces.count { |f| f.area.to_f < 1.0e-6 }
    vol = group.volume
    plog("  RESULT recs=#{recs.length} faces=#{before_faces}->#{faces.length} nonmanifold=#{bad} loose=#{loose} " \
         "soft=#{soft} tiny=#{tiny} manifold=#{group.manifold?} valid=#{group.valid?} " \
         "vol=#{before_vol.round(2)}->#{vol.round(2)} (delta=#{(vol - before_vol).round(2)})")
  rescue Exception => e
    plog("  EXC #{e.class}: #{e.message}")
    plog((e.backtrace || []).first(6).join("\n"))
  end
end

def with_group(model)
  g = model.entities.add_group
  yield g
  g
end

UI.start_timer(1.5, false) do
  begin
    load File.join(PLUGIN_DIR, 'main.rb')
    plog("LOADED #{SUOneClickBevel::VERSION} SketchUp=#{Sketchup.version} Ruby=#{RUBY_VERSION}")
    model = Sketchup.active_model
    model.entities.clear!

    cases = [
      ['六边形顶面-圆角', 'fillet', 3, :top, 6, :prism],
      ['六边形整组-倒角', 'chamfer', 5, :group, 6, :prism],
      ['六边形整组-圆角', 'fillet', 3, :group, 6, :prism],
      ['圆柱顶面-圆角', 'fillet', 3, :top, 24, :prism],
      ['圆柱整组-倒角', 'chamfer', 5, :group, 24, :prism],
      ['圆柱整组-圆角', 'fillet', 3, :group, 24, :prism],
      ['方管顶面-圆角', 'fillet', 3, :top, 4, :tube],
      ['方管整组-倒角', 'chamfer', 5, :group, 4, :tube],
      ['方管整组-圆角', 'fillet', 3, :group, 4, :tube],
      ['立方体顶面-圆角', 'fillet', 3, :top, 4, :box],
      ['立方体整组-倒角', 'chamfer', 5, :group, 4, :box],
      ['立方体整组-圆角', 'fillet', 3, :group, 4, :box]
    ]
    cases.each do |label, mode, param, sel, sides, kind|
      g = model.entities.add_group
      case kind
      when :prism then add_prism(g.entities, 30.0, 30.0, sides)
      when :tube then add_tube(g.entities, 60.0, 30.0, 30.0)
      when :box then add_box(g.entities, 60.0, 60.0, 30.0)
      end
      run_case(label, mode, param, g, sel)
      g.erase! if g.valid?
    end
    plog('DONE')
  rescue Exception => e
    plog("FATAL #{e.class}: #{e.message}")
    plog((e.backtrace || []).first(10).join("\n"))
  ensure
    UI.start_timer(0.8, false) { Sketchup.quit }
  end
end
