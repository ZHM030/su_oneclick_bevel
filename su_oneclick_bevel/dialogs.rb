# encoding: UTF-8
#-----------------------------------------------------------------------------
# 设置对话框（UI::HtmlDialog，SketchUp 2017+）
#
# 交互顺序：set_html → 页面加载完成调用 sketchup.ready() → 回填配置 →
# 用户点"执行"→ JS 把参数 JSON 传回 Ruby → 保存默认值 → 关闭并执行。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Dialogs
    module_function

    def settings
      if defined?(@dialog) && @dialog && @dialog.visible?
        @dialog.bring_to_front
        return @dialog
      end

      model = Sketchup.active_model
      config = Settings.load

      dialog = UI::HtmlDialog.new(
        :dialog_title => '一键倒角 / 圆角 — 设置',
        :preferences_key => 'SU_OneClickBevel_Dialog',
        :scrollable => false,
        :resizable => false,
        :width => 430,
        :height => 640,
        :min_width => 380,
        :min_height => 480,
        :style => UI::HtmlDialog::STYLE_DIALOG
      )

      html_path = File.join(PLUGIN_ROOT, 'html', 'settings.html')
      unless File.exist?(html_path)
        UI.messagebox("缺少界面文件：#{html_path}")
        return nil
      end

      # 捐助收款码内嵌在 settings.html 中（data URI），不依赖 Ruby 注入或相对路径，
      # 旧进程 / 重装后打开面板也不会裂图。
      payload = {
        'config' => config,
        'selection' => describe_selection(model),
        'version' => SUOneClickBevel::VERSION,
        'limits' => {
          'min_offset' => Settings::MIN_OFFSET_MM,
          'max_offset' => Settings::MAX_OFFSET_MM,
          'min_segments' => Settings::MIN_SEGMENTS,
          'max_segments' => Settings::MAX_SEGMENTS
        }
      }

      # 先注册回调再 set_html：页面可能很快就绪，避免 ready 回调丢失
      dialog.add_action_callback('ready') do |_dlg, _params|
        dialog.execute_script("BevelUI.init(#{JSON.generate(payload)})")
      end

      dialog.add_action_callback('apply') do |_dlg, params|
        begin
          data = JSON.parse(params.to_s)
          mode = save_from(data)
          dialog.close
          # 等对话框真正关闭后再执行：Windows 上在回调里直接弹 messagebox 会被对话框压住
          UI.start_timer(0.1, false) { Commands.run_from_selection(mode) }
        rescue StandardError => error
          UI.messagebox("参数无效：#{error.message}")
        end
      end

      dialog.add_action_callback('save') do |_dlg, params|
        begin
          data = JSON.parse(params.to_s)
          save_from(data)
          dialog.execute_script("BevelUI.toast('默认值已保存')")
        rescue StandardError => error
          UI.messagebox("参数无效：#{error.message}")
        end
      end

      dialog.add_action_callback('close') do |_dlg, _params|
        dialog.close
      end

      dialog.set_on_closed do
        @dialog = nil
      end

      dialog.set_html(File.read(html_path, :encoding => 'UTF-8'))

      @dialog = dialog
      dialog.show
      dialog
    end

    # 模型清理选项对话框：勾选清理项 → 保存为默认 → 关闭后执行清理
    def clean
      if defined?(@clean_dialog) && @clean_dialog && @clean_dialog.visible?
        @clean_dialog.bring_to_front
        return @clean_dialog
      end

      model = Sketchup.active_model
      config = Settings.load
      payload = {
        'config' => {
          'clean_unused' => config['clean_unused'] != false,
          'clean_loose' => config['clean_loose'] != false,
          'clean_duplicates' => config['clean_duplicates'] != false,
          'clean_coplanar' => config['clean_coplanar'] != false,
          'clean_hidden' => config['clean_hidden'] == true
        },
        'model' => model ? {
          'faces' => ModelClean.total_faces(model),
          'definitions' => model.definitions.length,
          'materials' => model.materials.length,
          'layers' => model.layers.length
        } : nil,
        'version' => SUOneClickBevel::VERSION
      }

      dialog = UI::HtmlDialog.new(
        :dialog_title => '一键倒角 / 圆角 — 模型清理',
        :preferences_key => 'SU_OneClickBevel_CleanDialog',
        :scrollable => false,
        :resizable => false,
        :width => 430,
        :height => 520,
        :min_width => 380,
        :min_height => 460,
        :style => UI::HtmlDialog::STYLE_DIALOG
      )

      html_path = File.join(PLUGIN_ROOT, 'html', 'clean.html')
      unless File.exist?(html_path)
        UI.messagebox("缺少界面文件：#{html_path}")
        return nil
      end

      dialog.add_action_callback('ready') do |_dlg, _params|
        dialog.execute_script("CleanUI.init(#{JSON.generate(payload)})")
      end

      dialog.add_action_callback('apply') do |_dlg, params|
        begin
          data = JSON.parse(params.to_s)
          save_clean(data)
          dialog.close
          UI.start_timer(0.1, false) { ModelClean.run(Settings.load) }
        rescue StandardError => error
          UI.messagebox("参数无效：#{error.message}")
        end
      end

      dialog.add_action_callback('close') do |_dlg, _params|
        dialog.close
      end

      dialog.set_on_closed do
        @clean_dialog = nil
      end

      dialog.set_html(File.read(html_path, :encoding => 'UTF-8'))

      @clean_dialog = dialog
      dialog.show
      dialog
    end

    def save_clean(data)
      keys = ['clean_unused', 'clean_loose', 'clean_duplicates', 'clean_coplanar', 'clean_hidden']
      keys.each { |key| Settings.write(key, data[key] == true) }
    end

    def describe_selection(model)
      return { 'edges' => 0, 'faces' => 0, 'containers' => 0 } if model.nil?
      selection = model.selection
      {
        'edges' => selection.grep(Sketchup::Edge).length,
        'faces' => selection.grep(Sketchup::Face).length,
        'containers' => selection.grep(Sketchup::Group).length +
                        selection.grep(Sketchup::ComponentInstance).length
      }
    end

    # 校验并写入默认值；返回规范化后的模式（'chamfer' / 'fillet'）
    def save_from(data)
      offset = data['offset_mm'].to_f
      if offset < Settings::MIN_OFFSET_MM || offset > Settings::MAX_OFFSET_MM
        raise ArgumentError, "距离 / 半径需在 #{Settings::MIN_OFFSET_MM} ~ #{Settings::MAX_OFFSET_MM.round} mm 之间"
      end
      segments = data['segments'].to_i
      if segments < Settings::MIN_SEGMENTS || segments > Settings::MAX_SEGMENTS
        raise ArgumentError, "分段数需在 #{Settings::MIN_SEGMENTS} ~ #{Settings::MAX_SEGMENTS} 之间"
      end
      mode = data['mode'].to_s
      mode = 'chamfer' unless ['chamfer', 'fillet'].include?(mode)

      Settings.write('mode', mode)
      Settings.write('offset_mm', offset)
      Settings.write('segments', segments)
      Settings.write('make_unique', data['make_unique'] == true)
      Settings.write('inherit_material', data['inherit_material'] == true)
      Settings.write('smooth_fillet', data['smooth_fillet'] == true)
      Settings.write('skip_curves', data['skip_curves'] == true)
      mode
    end
  end
end
