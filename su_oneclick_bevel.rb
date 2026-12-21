# encoding: UTF-8
#-----------------------------------------------------------------------------
# 一键倒角 / 圆角（SU One-Click Bevel）
#
# 扩展加载入口。SketchUp 启动时会自动 require 本文件（放在 Plugins 目录下），
# 由它注册 SketchupExtension，真正的实现位于同目录的 su_oneclick_bevel/ 子目录。
#
# 兼容：SketchUp 2017 ~ 2026+（Ruby 2.2 / 2.7 / 3.x），Windows / macOS。
# 依赖：仅 SketchUp 自带 Ruby API，无任何第三方 gem、无收费插件依赖。
#-----------------------------------------------------------------------------
require 'sketchup.rb'
require 'extensions.rb'

module SUOneClickBevel
  # 扩展在「扩展程序 / Extension Manager」中显示的名称与版本
  EXTENSION_NAME    = '一键倒角 / 圆角 (One-Click Bevel)'.freeze
  EXTENSION_VERSION = '1.1.3'.freeze
  EXTENSION_CREATOR = 'SUOneClickBevel'.freeze

  # 实现文件所在目录
  PLUGIN_DIR = File.join(File.dirname(__FILE__), 'su_oneclick_bevel').freeze

  unless file_loaded?(__FILE__)
    extension = SketchupExtension.new(EXTENSION_NAME, File.join(PLUGIN_DIR, 'main.rb'))
    extension.version     = EXTENSION_VERSION
    extension.creator     = EXTENSION_CREATOR
    extension.description = '一键对选中的边 / 面 / 组 / 组件执行倒角或圆角。' \
                            '支持批量、可记住默认距离或半径、保留材质与图层、单步撤销，' \
                            '自动跳过无法处理的边并给出原因。不依赖任何付费插件。'
    # 第二个参数 true：默认加载（用户可在扩展管理器中关闭）
    Sketchup.register_extension(extension, true)
    file_loaded(__FILE__)
  end
end
