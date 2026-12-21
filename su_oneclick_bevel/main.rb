# encoding: UTF-8
#-----------------------------------------------------------------------------
# 一键倒角 / 圆角 —— 主入口
#
# 由 su_oneclick_bevel.rb 通过 SketchupExtension 加载。
# 这里只做三件事：定义常量、按序加载实现文件、建立菜单与工具栏。
#-----------------------------------------------------------------------------
require 'sketchup.rb'
require 'json'

module SUOneClickBevel
  # 菜单 / 工具栏里不用 "/"，避免被 SketchUp 当作子菜单分隔符
  PLUGIN_NAME  = '一键倒角圆角'.freeze
  PLUGIN_TITLE = '一键倒角 / 圆角'.freeze
  VERSION      = '1.1.3'.freeze
  PLUGIN_ROOT  = File.dirname(__FILE__).freeze

  # 实现文件按依赖顺序加载（都通过 require，重复加载不会重复执行）
  %w[
    geometry
    bevel_engine
    group_engine
    solid_check
    model_clean
    settings
    targets
    report
    commands
    dialogs
    ui_setup
    diagnostics
  ].each do |name|
    require File.join(PLUGIN_ROOT, "#{name}.rb")
  end

  unless file_loaded?(__FILE__)
    begin
      UISetup.setup
    rescue StandardError => error
      # 界面注册失败不应影响 Ruby 控制台里手动调用 Commands
      puts "[#{PLUGIN_NAME}] 菜单 / 工具栏注册失败：#{error.class}: #{error.message}"
      puts error.backtrace.join("\n") if error.backtrace
    end
    file_loaded(__FILE__)
  end
end
