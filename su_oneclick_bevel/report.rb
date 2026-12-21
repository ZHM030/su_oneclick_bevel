# encoding: UTF-8
#-----------------------------------------------------------------------------
# 执行结果汇总与提示
#
# 设计原则：成功的边不逐条打扰用户，只给数量；被跳过的边一定要说明原因，
# 否则用户会以为插件"没反应"。
#-----------------------------------------------------------------------------
module SUOneClickBevel
  class Report
    MAX_LISTED = 12

    attr_accessor :total
    attr_reader :mode, :config, :success_count, :skips, :fatal_message

    def initialize(mode, config)
      @mode = mode
      @config = config
      @total = 0
      @success_count = 0
      @skips = []
      @fatal_message = nil
      @started = Time.now
    end

    def success(_edge)
      @success_count += 1
    end

    def skip(record, reason)
      @skips << [record.label, reason]
    end

    def fatal(message)
      @fatal_message = message
    end

    def success?
      @fatal_message.nil? && @success_count > 0
    end

    def mode_label
      @mode == 'fillet' ? '圆角' : '倒角'
    end

    def text
      lines = []
      lines << "一键#{mode_label}：成功 #{@success_count} 条 / 跳过 #{@skips.length} 条（共 #{@total} 条）"
      lines << "参数：#{format('%.2f mm', @config['offset_mm'].to_f)}" \
               "#{@mode == 'fillet' ? "，分段 #{@config['segments']}" : ''}"
      if @fatal_message
        lines << ''
        lines << "⚠ #{@fatal_message}"
      end
      unless @skips.empty?
        lines << ''
        lines << '跳过原因：'
        @skips.first(MAX_LISTED).each_with_index do |item, index|
          lines << "  #{index + 1}. #{item[0]}：#{item[1]}"
        end
        if @skips.length > MAX_LISTED
          lines << "  …其余 #{@skips.length - MAX_LISTED} 条见 Ruby 控制台"
        end
      end
      if @success_count > 0
        lines << ''
        lines << "可用 Ctrl+Z 一步撤销本次全部改动（#{((Time.now - @started) * 10).round / 10.0} 秒）。"
      end
      lines.join("\n")
    end

    def present
      puts '=== 一键倒角 / 圆角 ==='
      puts text
      @skips.each { |item| puts "  跳过 #{item[0]}：#{item[1]}" }
      UI.messagebox(text)
    end
  end
end
