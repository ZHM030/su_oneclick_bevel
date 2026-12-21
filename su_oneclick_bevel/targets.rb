# encoding: UTF-8
#-----------------------------------------------------------------------------
# 选择集解析与批量目标管理
#
# 支持的选择对象：
#   * 边（Edge）        —— 直接处理
#   * 面（Face）        —— 处理该面的所有边
#   * 组（Group）       —— 处理组内所有边（不炸开，层级不变）
#   * 组件实例          —— 处理其定义内所有边（可选"先设为唯一"）
#
# 批量处理的关键问题：处理一条边会切分 / 改变相邻边，先前拿到的 Edge 对象
# 可能失效。这里为每条目标边记录初始线段，失效时按"共线且重叠最长"重新定位。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Targets
    # 一条待处理边的记录
    class Record
      attr_reader :edge, :container, :p0, :p1, :direction, :length

      def initialize(edge)
        @edge = edge
        @p0 = edge.start.position
        @p1 = edge.end.position
        @container = Targets.container_of(edge)
        @direction = Geo.edge_direction(edge)
        @length = edge.length.to_f   # 统一为纯 Float，避免 Length / Float 混用
        @label = Targets.describe(edge)
      end

      def label
        @label ||= '边'
      end

      def live_edge
        @edge.valid? ? @edge : nil
      end
    end

    module_function

    # 边所在的实体集合（Sketchup::Entities）。
    # Entity#parent 返回的是所有者对象（Model / Group / ComponentInstance /
    # ComponentDefinition），需转换成对应的 Entities 集合才能画线建面。
    #
    # 刻意用 definition.entities 而不是 Group#entities：后者在编辑时会
    # 自动把组设为唯一，而这里只是收集阶段，不应产生模型改动。
    def container_of(edge)
      parent = edge.parent
      case parent
      when Sketchup::Model, Sketchup::ComponentDefinition
        parent.entities
      when Sketchup::Group, Sketchup::ComponentInstance
        definition = parent.definition
        definition.nil? ? nil : definition.entities
      else
        nil
      end
    rescue StandardError
      nil
    end

    def describe(edge)
      a = edge.start.position
      b = edge.end.position
      format('边 (%.0f, %.0f, %.0f)→(%.0f, %.0f, %.0f) mm',
             a.x.to_mm, a.y.to_mm, a.z.to_mm, b.x.to_mm, b.y.to_mm, b.z.to_mm)
    end

    # 从选择集收集目标
    def from_selection(selection, opts = {})
      records = []
      seen = {}
      definitions = []
      seen_definitions = {}

      selection.each do |entity|
        case entity
        when Sketchup::Edge
          add_edge(records, seen, entity)
        when Sketchup::Face
          entity.edges.each { |e| add_edge(records, seen, e) }
        when Sketchup::Group
          if opts[:make_unique]
            begin
              entity.make_unique
            rescue StandardError
              nil
            end
          end
          definition = entity.definition
          next if seen_definitions[definition.entityID]
          seen_definitions[definition.entityID] = true
          definitions << definition
        when Sketchup::ComponentInstance
          if opts[:make_unique]
            begin
              entity.make_unique
            rescue StandardError
              # 只读组件或锁定组件时忽略，仍按共享定义处理
              nil
            end
          end
          definition = entity.definition
          next if seen_definitions[definition.entityID]
          seen_definitions[definition.entityID] = true
          definitions << definition
        end
      end

      definitions.each do |definition|
        definition.entities.grep(Sketchup::Edge).each { |e| add_edge(records, seen, e) }
      end
      records
    end

    # 整个模型（递归，最多 8 层）
    def from_model(model, max_depth = 8)
      records = []
      seen = {}
      seen_definitions = {}
      walk = lambda do |entities, depth|
        next if depth > max_depth
        entities.grep(Sketchup::Edge).each { |e| add_edge(records, seen, e) }
        entities.grep(Sketchup::Group).each do |group|
          definition = group.definition
          next if seen_definitions[definition.entityID]
          seen_definitions[definition.entityID] = true
          walk.call(definition.entities, depth + 1)
        end
        entities.grep(Sketchup::ComponentInstance).each do |instance|
          definition = instance.definition
          next if seen_definitions[definition.entityID]
          seen_definitions[definition.entityID] = true
          walk.call(definition.entities, depth + 1)
        end
      end
      walk.call(model.entities, 0)
      records
    end

    def add_edge(records, seen, edge)
      return unless edge.is_a?(Sketchup::Edge)
      return unless edge.valid?
      return if seen[edge.entityID]
      seen[edge.entityID] = true
      records << Record.new(edge)
    end

    # 取回可用边：优先原对象，失效则按记录线段重新定位
    def resolve(record)
      live = record.live_edge
      return live if live

      @cache ||= {}
      list = @cache[record.container.object_id]
      hit = list ? search(list, record) : nil
      return hit if hit

      @cache[record.container.object_id] = record.container.grep(Sketchup::Edge)
      search(@cache[record.container.object_id], record)
    end

    def invalidate_cache
      @cache = {}
    end

    def search(list, record)
      best = nil
      best_score = Geo::LEN_TOL
      list.each do |candidate|
        next unless candidate.valid?
        next if candidate.length.to_f <= Geo::LEN_TOL
        next unless on_record_line?(candidate.start.position, record)
        next unless on_record_line?(candidate.end.position, record)
        score = overlap_length(candidate, record)
        next if score <= best_score
        best = candidate
        best_score = score
      end
      best
    end

    def on_record_line?(pt, record)
      return false if record.direction.nil?
      tol = [Geo::TOL, record.length.to_f * 0.002].max
      vec = Geo.vector_between(record.p0, pt)
      perpendicular = Geo.cross(vec, record.direction)
      Geo.vlen(perpendicular) <= tol
    end

    def overlap_length(candidate, record)
      len = record.length.to_f
      a0 = Geo.dot(Geo.vector_between(record.p0, candidate.start.position), record.direction)
      a1 = Geo.dot(Geo.vector_between(record.p0, candidate.end.position), record.direction)
      low = [a0, a1].min
      high = [a0, a1].max
      low = 0.0 if low < 0.0
      high = len if high > len
      high - low
    end
  end
end
