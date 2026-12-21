# encoding: UTF-8
#-----------------------------------------------------------------------------
# 命令执行层：一次性完成目标收集、批量处理、单步撤销与结果提示
#
# 撤销策略：
#   * 整批只开一个 operation，用户按一次 Ctrl+Z 即可全部回退；
#   * 单条边 / 单组可预期的失败抛 SkipError（模型未被修改，继续后续目标）；
#   * 出现无法安全收拾的异常抛 CutError，整批 abort_operation，绝不留半成品。
#
# 处理顺序：
#   1. 把目标边按"共享顶点"分组（同一容器内）；
#   2. 单边组（没有与别的选中边共享顶点）→ 原 Engine（原有行为完全不变）；
#   3. 相交边组（>= 2 条边共享顶点）→ GroupEngine：所有面片与角部盖面统一
#      计算、统一画线建面、统一洪泛删除，组内不会互相打断端点。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Commands
    module_function

    def mode_label(mode)
      mode == 'fillet' ? '圆角' : '倒角'
    end

    # 工具栏 / 菜单：处理当前选择集
    def run_from_selection(mode = nil)
      model = Sketchup.active_model
      return unless model

      config = Settings.load
      mode ||= config['mode']
      records = Targets.from_selection(model.selection, :make_unique => config['make_unique'])
      if records.empty?
        UI.messagebox("请先选择要处理的边、面、组或组件。\n\n" \
                      "· 选边：只处理这些边（共享顶点的多条边会一起生成角部过渡）\n" \
                      "· 选面：处理该面的所有边\n" \
                      "· 选组 / 组件：处理其内部所有边")
        return
      end
      execute(model, records, mode, config)
    end

    # 菜单：处理整个模型
    def run_for_model(mode = nil)
      model = Sketchup.active_model
      return unless model

      config = Settings.load
      mode ||= config['mode']
      answer = UI.messagebox("将对整个模型（含组 / 组件内部）的所有边执行#{mode_label(mode)}。\n" \
                             "大模型耗时较长，且会影响所有使用同一组件定义的实例。\n\n是否继续？",
                             MB_YESNO)
      return unless answer == IDYES

      records = Targets.from_model(model)
      execute(model, records, mode, config)
    end

    def execute(model, records, mode, config)
      offset_mm = config['offset_mm'].to_f
      if offset_mm < Settings::MIN_OFFSET_MM
        UI.messagebox('距离 / 半径无效，请先在"设置"里填写大于 0 的数值。')
        return
      end

      Targets.invalidate_cache
      report = Report.new(mode, config)
      report.total = records.length
      operation = "一键#{mode_label(mode)}"

      Sketchup.status_text = "正在#{mode_label(mode)}…"
      model.start_operation(operation, true)
      open = true
      begin
        groups = build_groups(records, report)

        groups.each do |group|
          if group[:records].length == 1
            run_single(group[:records][0], mode, config, offset_mm, report)
          else
            run_group(group[:records], mode, config, report)
          end
        end

        if report.success_count > 0
          model.commit_operation
        else
          # 一条都没成功，不留下空的撤销步骤
          model.abort_operation
        end
        open = false
      rescue CutError => error
        model.abort_operation if open
        open = false
        report.fatal("已整体撤销：#{error.message}")
      rescue StandardError => error
        model.abort_operation if open
        open = false
        report.fatal("已整体撤销：#{describe_error(error)}")
        backtrace = error.backtrace
        puts backtrace.join("\n") if backtrace
      ensure
        Sketchup.status_text = ''
      end

      view = model.active_view
      view.invalidate if view && report.success_count > 0
      report.present
    end

    # ---- 目标解析与分组 -----------------------------------------------------

    # 返回 [{:records=>[...], :edges=>[...]}]，解析失败的记录已写入 report.skip
    def build_groups(records, report)
      resolved = []
      records.each do |record|
        edge = begin
          Targets.resolve(record)
        rescue StandardError => error
          report.skip(record, describe_error(error))
          next
        end
        if edge.nil?
          report.skip(record, '边已失效（可能被相邻处理切除）')
          next
        end
        resolved << [record, edge]
      end

      # 并查集：同容器且共享顶点 -> 同一组
      parent = (0...resolved.length).to_a
      find = lambda do |x|
        x = parent[x] while parent[x] != x
        x
      end
      union = lambda do |a, b|
        ra = find.call(a)
        rb = find.call(b)
        parent[rb] = ra if ra != rb
      end

      owner_map = {}
      resolved.each_with_index do |(record, edge), i|
        [edge.start, edge.end].each do |v|
          next unless v.valid?
          key = [record.container.object_id, v.entityID]
          if owner_map.key?(key)
            union.call(owner_map[key], i)
          else
            owner_map[key] = i
          end
        end
      end

      buckets = {}
      order = []
      resolved.each_with_index do |(record, edge), i|
        root = find.call(i)
        unless buckets.key?(root)
          buckets[root] = { :records => [], :edges => [] }
          order << root
        end
        buckets[root][:records] << record
        buckets[root][:edges] << edge
      end
      order.map { |root| buckets[root] }
    end

    # ---- 单边组：原有引擎，行为不变 -----------------------------------------

    def run_single(record, mode, config, offset_mm, report)
      edge = begin
        Targets.resolve(record)
      rescue StandardError => error
        report.skip(record, describe_error(error))
        return
      end
      if edge.nil?
        report.skip(record, '边已失效（可能被相邻处理切除）')
        return
      end

      begin
        common = {
          :skip_curves => config['skip_curves'],
          :inherit_material => config['inherit_material'],
          :smooth => config['smooth_fillet']
        }
        if mode == 'fillet'
          Engine.fillet(edge, offset_mm.mm, config['segments'], common)
        else
          Engine.chamfer(edge, offset_mm.mm, common)
        end
        report.success(edge)
      rescue SkipError => error
        report.skip(record, error.message)
      rescue CutError
        raise
      rescue StandardError => error
        # 引擎内部出现非预期异常：记录精确位置后继续下一条，不让一条边毁掉整批
        puts "[#{PLUGIN_NAME}] 处理 #{record.label} 失败：#{error.class}: #{error.message}"
        puts error.backtrace.join("\n") if error.backtrace
        report.skip(record, describe_error(error))
      end
    end

    # ---- 相交边组：GroupEngine，整组原子成功 / 原子跳过 ---------------------

    def run_group(group_records, mode, config, report)
      edges = []
      group_records.each do |record|
        edge = begin
          Targets.resolve(record)
        rescue StandardError
          nil
        end
        if edge.nil?
          group_records.each { |r| report.skip(r, '同组相交边已失效，整组跳过') }
          return
        end
        edges << edge
      end

      begin
        GroupEngine.run(edges, mode, config)
        group_records.each { |record| report.success(nil) }
      rescue SkipError => error
        group_records.each { |record| report.skip(record, error.message) }
      rescue CutError
        raise
      rescue StandardError => error
        # 组级非预期异常可能已改动模型，必须整体回滚，不能当跳过处理
        backtrace = error.backtrace
        puts backtrace.join("\n") if backtrace
        raise CutError, "相交边组处理失败：#{describe_error(error)}"
      end
    end

    # 把异常压成一句能定位的说明：类型 + 消息 + 出事位置（文件:行）
    def describe_error(error)
      frame = (error.backtrace || []).find { |line| line.to_s.include?('su_oneclick_bevel') }
      location = ''
      if frame
        parts = frame.to_s.split(':')
        location = " @ #{File.basename(parts[0].to_s)}:#{parts[1]}"
      end
      "#{error.class}: #{error.message}#{location}"
    end
  end
end
