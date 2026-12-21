# encoding: UTF-8
#-----------------------------------------------------------------------------
# 菜单与工具栏
#
# 菜单：扩展程序 → 一键倒角 / 圆角
# 工具栏：倒角 / 圆角 / 设置（图标缺失时自动退化为无图标按钮，不会报错）
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module UISetup
    ICON_DIR = File.join(PLUGIN_ROOT, 'icons')

    module_function

    def create_command(name, tooltip, status_text, icon_base, &block)
      command = UI::Command.new(name, &block)
      if icon_base
        small = File.join(ICON_DIR, "#{icon_base}_small.png")
        large = File.join(ICON_DIR, "#{icon_base}_large.png")
        command.small_icon = small if File.exist?(small)
        command.large_icon = large if File.exist?(large)
      end
      command.tooltip = tooltip
      command.status_bar_text = status_text
      command.menu_text = name
      command
    end

    def setup
      return if defined?(@done) && @done
      @done = true

      chamfer = create_command('倒角', '一键倒角（默认距离见设置）',
                               '对选中的边 / 面 / 组 / 组件执行倒角', 'chamfer') do
        Commands.run_from_selection('chamfer')
      end
      fillet = create_command('圆角', '一键圆角（默认半径见设置）',
                              '对选中的边 / 面 / 组 / 组件执行圆角', 'fillet') do
        Commands.run_from_selection('fillet')
      end
      settings_command = create_command('设置…', '设置距离 / 半径并记住默认值',
                                        '打开一键倒角 / 圆角设置', 'settings') do
        Dialogs.settings
      end
      # 下面三个不占工具栏，只出现在菜单里：不配图标，避免菜单行首出现无意义的色块
      whole_model = create_command('对整个模型执行…', '处理模型内所有边',
                                   '对整个模型执行一键倒角 / 圆角', nil) do
        Commands.run_for_model(nil)
      end
      diagnose = create_command('自检 / 诊断', '在临时组内建测试立方体验证内核',
                                '运行内置自检', nil) do
        Diagnostics.run
      end

      # 3D 打印辅助：实体体检 / 模型清理
      check_command = create_command('实体体检', '检查选中对象是否封闭实体并自动修复（3D 打印）',
                                     '检查开口、非流形、内部夹层、重复面、面朝向并尝试修复', 'inspect') do
        SolidCheck.run
      end
      clean_command = create_command('模型清理…', '清理未使用资源、孤立线、重复面、隐藏对象等',
                                     '打开模型清理选项（参考 CleanUp 的常用清理项）', 'clean') do
        Dialogs.clean
      end

      has_selection = lambda do
        model = Sketchup.active_model
        if model.nil? || model.selection.empty?
          MF_GRAYED
        else
          MF_ENABLED
        end
      end
      chamfer.set_validation_proc(&has_selection)
      fillet.set_validation_proc(&has_selection)
      check_command.set_validation_proc(&has_selection)
      whole_model.set_validation_proc do
        Sketchup.active_model.nil? ? MF_GRAYED : MF_ENABLED
      end
      clean_command.set_validation_proc do
        Sketchup.active_model.nil? ? MF_GRAYED : MF_ENABLED
      end

      menu = UI.menu('Extensions').add_submenu(PLUGIN_NAME)
      menu.add_item(chamfer)
      menu.add_item(fillet)
      menu.add_separator
      menu.add_item(settings_command)
      menu.add_item(whole_model)
      menu.add_separator
      menu.add_item(check_command)
      menu.add_item(clean_command)
      menu.add_separator
      menu.add_item(diagnose)

      toolbar = UI::Toolbar.new(PLUGIN_NAME)
      toolbar = toolbar.add_item(chamfer)
      toolbar = toolbar.add_item(fillet)
      toolbar = toolbar.add_separator
      toolbar = toolbar.add_item(check_command)
      toolbar = toolbar.add_item(clean_command)
      toolbar = toolbar.add_separator
      toolbar = toolbar.add_item(settings_command)
      toolbar.restore
    end
  end
end
