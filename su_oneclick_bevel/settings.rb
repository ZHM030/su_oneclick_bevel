# encoding: UTF-8
#-----------------------------------------------------------------------------
# 设置持久化
#
# 用 Sketchup.read_default / write_default 存在 SketchUp 的偏好设置里
# （Windows: 注册表；macOS: plist），跨会话记住上次使用的距离 / 半径。
#
# 注意：官方文档明确 write_default 不能保存 Length 对象，
# 因此长度一律以"毫米浮点数"存储，读出后再 .mm 转回 Length。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  module Settings
    SECTION = 'SU_OneClickBevel'.freeze

    # 单位：offset_mm 为毫米
    DEFAULTS = {
      'mode'             => 'chamfer',  # chamfer=倒角 / fillet=圆角
      'offset_mm'        => 10.0,       # 倒角距离或圆角半径
      'segments'         => 8,          # 圆角分段数
      'make_unique'      => false,      # 编辑组件实例前是否先设为唯一
      'inherit_material' => true,       # 新面是否继承相邻面材质
      'smooth_fillet'    => true,       # 圆角分段边是否柔化 / 平滑
      'skip_curves'      => true,       # 跳过圆弧 / 曲线上的边
      # ---- 模型清理选项（「模型清理…」对话框里勾选）----
      'clean_unused'     => true,       # 未使用材质 / 图层 / 组件定义
      'clean_loose'      => true,       # 孤立线段 / 孤立顶点
      'clean_duplicates' => true,       # 重复 / 重叠面、退化面
      'clean_coplanar'   => true,       # 合并共面分割线
      'clean_hidden'     => false       # 隐藏的组 / 组件 / 孤立线（默认不动隐藏对象）
    }.freeze

    MIN_OFFSET_MM = 0.05
    MAX_OFFSET_MM = 100_000.0
    MIN_SEGMENTS  = 2
    MAX_SEGMENTS  = 48

    module_function

    def load
      config = {}
      DEFAULTS.each { |key, default| config[key] = read(key, default) }

      config['mode'] = 'chamfer' unless ['chamfer', 'fillet'].include?(config['mode'].to_s)
      offset = config['offset_mm'].to_f
      offset = DEFAULTS['offset_mm'] if offset < MIN_OFFSET_MM || offset > MAX_OFFSET_MM
      config['offset_mm'] = offset

      segs = config['segments'].to_i
      segs = DEFAULTS['segments'] if segs < MIN_SEGMENTS || segs > MAX_SEGMENTS
      config['segments'] = segs
      config
    end

    def read(key, default)
      raw = Sketchup.read_default(SECTION, key, nil)
      return default if raw.nil?
      case default
      when TrueClass, FalseClass
        raw == true || raw.to_s == '1' || raw.to_s.downcase == 'true'
      when Integer
        raw.to_i
      when Float
        raw.to_f
      else
        raw.to_s
      end
    end

    def write(key, value)
      stored = case value
               when TrueClass then 1
               when FalseClass then 0
               when Length then value.to_mm.to_f
               else value
               end
      Sketchup.write_default(SECTION, key, stored)
    end

    # 当前生效的距离 / 半径（Length 对象）
    def offset_length
      load['offset_mm'].mm
    end
  end
end
