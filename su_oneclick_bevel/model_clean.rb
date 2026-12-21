# encoding: UTF-8
#-----------------------------------------------------------------------------
# 模型清理（参考 CleanUp³ 的常用清理项）
#
# 清理项（全部可勾选，默认值见 Settings）：
#   clean_unused    未使用资源：材质 / 图层（标记）/ 组件定义
#   clean_loose     孤立线段（不属于任何面）与孤立顶点
#   clean_duplicates 重复 / 完全重叠面 + 退化面（面积≈0）
#   clean_coplanar  合并共面分割线（同平面相邻两面之间的公共边，面数随之减少）
#   clean_hidden    隐藏的孤立对象：隐藏的组 / 组件 / 图片、隐藏的孤立线
#                   （属于面的隐藏边、隐藏面只统计，不删除 —— 删了会破坏实体）
#
# 作用范围：整个模型（顶层 + 所有组 / 组件定义），未使用资源本身就是全局的。
# 所有删除都在一个 operation 里，Ctrl+Z 可一步撤销。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module ModelClean
    module_function

    # 入口：读取默认配置 → 执行 → 报告
    def run(config = nil)
      model = Sketchup.active_model
      return unless model
      config ||= Settings.load

      unless any_enabled?(config)
        UI.messagebox('没有勾选任何清理项，请先在清理面板中勾选。')
        return
      end

      stats = perform(model, config, true)
      return if stats.nil?

      text = clean_report(model, stats, config)
      puts '=== 模型清理 ==='
      puts text
      view = model.active_view
      view.invalidate if view && changed?(stats)
      UI.messagebox(text)
      text
    end

    def any_enabled?(config)
      ['clean_unused', 'clean_loose', 'clean_duplicates', 'clean_coplanar', 'clean_hidden'].any? do |key|
        config[key] == true
      end
    end

    def changed?(stats)
      total = 0
      stats.each_value { |value| total += value.to_i }
      total > 0
    end

    # 执行清理并返回统计（供自检 / 测试直接调用，不弹窗）
    # manage_operation 为 false 时不自开 operation（调用方已在 operation 内）
    def perform(model, config, manage_operation = true)
      stats = {
        :materials => 0, :layers => 0, :definitions => 0,
        :loose_edges => 0, :orphan_vertices => 0,
        :duplicate_faces => 0, :degenerate_faces => 0,
        :merged_edges => 0,
        :hidden_objects => 0, :hidden_loose => 0,
        :hidden_kept_edges => 0, :hidden_kept_faces => 0
      }
      on = lambda { |key| config[key] == true }

      model.start_operation('模型清理', true) if manage_operation
      open = manage_operation
      begin
        if on.call('clean_unused')
          stats[:materials] = purge_collection(model.materials)
          stats[:layers] = purge_collection(model.layers)
          stats[:definitions] = purge_collection(model.definitions)
        end

        collect_entities(model).each do |ents|
          next if ents.nil?

          if on.call('clean_loose')
            stats[:loose_edges] += clean_loose_edges(ents)
            stats[:orphan_vertices] += clean_orphan_vertices(ents)
          end

          if on.call('clean_hidden')
            hidden = clean_hidden_entities(ents)
            stats[:hidden_objects] += hidden[:removed]
            stats[:hidden_loose] += hidden[:loose]
            stats[:hidden_kept_edges] += hidden[:kept_edges]
            stats[:hidden_kept_faces] += hidden[:kept_faces]
          end

          if on.call('clean_duplicates')
            stats[:duplicate_faces] += SolidCheck.duplicate_drops_in(ents)
            stats[:degenerate_faces] += SolidCheck.remove_degenerate_in(ents)
          end

          if on.call('clean_coplanar')
            stats[:merged_edges] += SolidCheck.merge_coplanar(ents)
          end

          # 删面 / 合并后可能留下新的悬空边，再扫一遍
          if on.call('clean_loose')
            stats[:loose_edges] += clean_loose_edges(ents)
            stats[:orphan_vertices] += clean_orphan_vertices(ents)
          end
        end

        if manage_operation
          if changed?(stats)
            model.commit_operation
          else
            model.abort_operation
          end
          open = false
        end
      rescue StandardError => error
        if manage_operation
          begin
            model.abort_operation if open
          rescue StandardError
            nil
          end
        end
        backtrace = error.backtrace
        puts backtrace.join("\n") if backtrace
        frame = (backtrace || []).find { |item| item.to_s.include?('su_oneclick_bevel') }
        message = "⚠ 清理过程出现异常，已撤销本次改动：#{error.class}: #{error.message}"
        message += " @ #{frame}" if frame
        UI.messagebox(message) if manage_operation
        return nil
      end
      stats
    end

    # 收集整个模型的所有 Entities：顶层 + 每个组件 / 组定义
    def collect_entities(model)
      list = []
      seen = {}
      top = model.entities
      list << top
      seen[top.object_id] = true
      model.definitions.each do |definition|
        ents = nil
        begin
          ents = definition.entities
        rescue StandardError
          ents = nil
        end
        next if ents.nil? || seen[ents.object_id]
        seen[ents.object_id] = true
        list << ents
      end
      list
    end

    # purge_unused 的返回类型各版本不一，统一用"清理前后的数量差"计数
    def purge_collection(collection)
      before = collection.length
      begin
        collection.purge_unused
      rescue StandardError
        return 0
      end
      after = collection.length
      diff = before - after
      diff > 0 ? diff : 0
    rescue StandardError
      0
    end

    def clean_loose_edges(ents)
      loose = ents.grep(Sketchup::Edge).select { |e| e.valid? && e.faces.empty? }
      return 0 if loose.empty?
      SolidCheck.safe_erase(ents, loose)
    end

    # 注：Sketchup::Entities 不枚举 Vertex，从面顶点与边端点收集后再筛"无任何边"的
    def clean_orphan_vertices(ents)
      verts = SolidCheck.collect_vertices(ents.grep(Sketchup::Face), ents.grep(Sketchup::Edge))
      orphan = verts.select { |v| v.valid? && v.edges.empty? }
      return 0 if orphan.empty?
      SolidCheck.safe_erase(ents, orphan)
    end

    # 隐藏几何：只删真正孤立的对象 / 边线；属于面的隐藏边与隐藏面只统计
    def clean_hidden_entities(ents)
      result = {:removed => 0, :loose => 0, :kept_edges => 0, :kept_faces => 0}

      hidden_loose = []
      ents.grep(Sketchup::Edge).each do |edge|
        next unless edge.valid?
        next unless safe_hidden?(edge)
        if edge.faces.empty?
          hidden_loose << edge
        else
          result[:kept_edges] += 1
        end
      end

      ents.grep(Sketchup::Face).each do |face|
        next unless face.valid?
        result[:kept_faces] += 1 if safe_hidden?(face)
      end

      hidden_objects = []
      children = ents.grep(Sketchup::Group) + ents.grep(Sketchup::ComponentInstance)
      begin
        children.concat(ents.grep(Sketchup::Image))
      rescue StandardError
        nil
      end
      children.each do |object|
        next unless object.valid?
        hidden_objects << object if safe_hidden?(object)
      end

      unless hidden_loose.empty?
        result[:loose] = SolidCheck.safe_erase(ents, hidden_loose)
      end
      unless hidden_objects.empty?
        result[:removed] = SolidCheck.safe_erase(ents, hidden_objects)
      end
      result
    rescue StandardError
      result
    end

    def safe_hidden?(entity)
      entity.respond_to?(:hidden?) && entity.hidden?
    rescue StandardError
      false
    end

    # ---- 报告 -----------------------------------------------------------------

    def clean_report(model, stats, config)
      lines = []
      if changed?(stats)
        lines << '模型清理完成（Ctrl+Z 可一步撤销本次全部改动）'
      else
        lines << '检查完成：模型已经很干净，没有可清理的内容'
      end
      lines << ''

      if config['clean_unused'] == true
        lines << "未使用资源：材质 #{stats[:materials]} 个 / 图层 #{stats[:layers]} 个 / 组件定义 #{stats[:definitions]} 个"
      end
      if config['clean_loose'] == true
        lines << "孤立线 / 点：线段 #{stats[:loose_edges]} 条 / 顶点 #{stats[:orphan_vertices]} 个"
      end
      if config['clean_duplicates'] == true
        lines << "重复面：删除 #{stats[:duplicate_faces]} 个；退化面：删除 #{stats[:degenerate_faces]} 个"
      end
      if config['clean_coplanar'] == true
        lines << "合并共面分割线：#{stats[:merged_edges]} 条（同平面相邻面已并为一个面）"
      end
      if config['clean_hidden'] == true
        lines << "隐藏对象：删除 #{stats[:hidden_objects]} 个隐藏的组 / 组件 / 图片、#{stats[:hidden_loose]} 条隐藏孤立线"
        kept = stats[:hidden_kept_edges] + stats[:hidden_kept_faces]
        if kept > 0
          lines << "  ℹ 另有：属于面的隐藏边 #{stats[:hidden_kept_edges]} 条、隐藏面 #{stats[:hidden_kept_faces]} 个未删除" \
                   '（删除会破坏所在实体；需要时请先取消隐藏再决定）'
        end
      end

      lines << ''
      lines << "模型现有：顶层几何 #{model.entities.grep(Sketchup::Face).length} 个面；" \
               "所有定义合计 #{total_faces(model)} 个面"
      lines << '建议：清理后再跑一次「实体体检」，确认模型仍是封闭实体。'
      lines.join("\n")
    end

    def total_faces(model)
      count = model.entities.grep(Sketchup::Face).length
      model.definitions.each do |definition|
        begin
          count += definition.entities.grep(Sketchup::Face).length
        rescue StandardError
          nil
        end
      end
      count
    rescue StandardError
      0
    end
  end
end
