# encoding: UTF-8
# 真机测试：设置面板「捐助作者」按钮与收款码 data URI 加载
# 运行：SketchUp.exe 模型副本 -RubyStartup tools/live_donate_test.rb
require 'sketchup.rb'
require 'json'
LOG = File.expand_path('live_donate.log', __dir__)
PLUGIN_DIR = File.expand_path('../su_oneclick_bevel', __dir__)

def live_log(msg)
  File.open(LOG, 'a:UTF-8') { |f| f.puts(msg) }
end

File.open(LOG, 'w:UTF-8') { |f| f.puts("BOOT #{Time.now}") }

$probe_state = { 'done' => false }

UI.start_timer(1.5, false) do
  begin
    load File.join(PLUGIN_DIR, 'main.rb')
    live_log("LOADED #{SUOneClickBevel::VERSION} ruby=#{RUBY_VERSION}")

    dlg = SUOneClickBevel::Dialogs.settings
    live_log("DIALOG #{dlg.nil? ? 'nil' : "class=#{dlg.class} visible=#{dlg.visible?}"}")

    dlg.add_action_callback('probe') do |_d, params|
      begin
        info = JSON.parse(params.to_s)
        ok = info['btn'] == '捐助作者' &&
             info['srcPrefix'].to_s.start_with?('data:image/png;base64,') &&
             info['complete'] == true && info['nw'] == 360 && info['nh'] == 360 &&
             info['afterClick'].to_s.include?('show') && info['boxW'].to_i > 0
        live_log("CASE 捐助按钮与收款码加载: #{ok ? 'PASS' : 'FAIL'} #{params}")
        live_log("  srcLen=#{info['srcLen']} before=#{info['before'].inspect} after=#{info['afterClick'].inspect} box=#{info['boxW']}x#{info['boxH']}")

        # 点击弹层内「关闭」按钮，确认弹层隐藏
        UI.start_timer(0.3, false) do
          dlg.execute_script("document.getElementById('btn-donate-ok').click(); sketchup.probe2(JSON.stringify({mask: document.getElementById('donate-mask').className, imgVisible: document.getElementById('donate-qr').offsetWidth}))")
        end
      rescue Exception => e
        live_log("CASE 捐助按钮与收款码加载: FAIL callback #{e.class}: #{e.message}")
      end
    end

    dlg.add_action_callback('probe2') do |_d, params|
      begin
        info = JSON.parse(params.to_s)
        # 弹层隐藏后图片 offsetWidth 必为 0（display:none），只需确认 mask 不含 show
        ok = !info['mask'].to_s.include?('show') && info['imgVisible'].to_i == 0
        live_log("CASE 弹层关闭按钮: #{ok ? 'PASS' : 'FAIL'} #{params}")
      rescue Exception => e
        live_log("CASE 弹层关闭按钮: FAIL #{e.class}: #{e.message}")
      end
      $probe_state['done'] = true
      UI.start_timer(0.3, false) do
        begin
          dlg.close
        rescue Exception
          nil
        end
        UI.start_timer(0.4, false) { Sketchup.quit }
      end
    end

    UI.start_timer(1.8, false) do
      dlg.execute_script(<<~JS)
        (function(){
          try {
            var img = document.getElementById('donate-qr');
            var btn = document.getElementById('btn-donate');
            var info = {
              btn: btn ? btn.textContent : 'MISSING',
              srcPrefix: img ? img.src.slice(0, 22) : '',
              srcLen: img ? img.src.length : 0,
              complete: img ? img.complete : false,
              nw: img ? img.naturalWidth : 0,
              nh: img ? img.naturalHeight : 0,
              before: document.getElementById('donate-mask').className
            };
            if (btn) { btn.click(); }
            info.afterClick = document.getElementById('donate-mask').className;
            var box = document.querySelector('.donate-box');
            info.boxW = box ? box.offsetWidth : 0;
            info.boxH = box ? box.offsetHeight : 0;
            sketchup.probe(JSON.stringify(info));
          } catch (e) {
            sketchup.probe('JSERR ' + e.message);
          }
        })();
      JS
    end
  rescue Exception => e
    live_log("BOOT FAIL #{e.class}: #{e.message} #{e.backtrace.first(3).join(' | ')}")
    UI.start_timer(0.5, false) { Sketchup.quit }
  end
end

UI.start_timer(12.0, false) do
  unless $probe_state['done']
    live_log('TIMEOUT 未收到 probe2 回调')
    Sketchup.quit
  end
end
