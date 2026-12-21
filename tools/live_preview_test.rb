# encoding: UTF-8
# 真机测试：设置面板「截面可视化预览」——canvas 渲染、拖动改值、页签切换、圆角模式、捐助弹层
# 运行：SketchUp.exe 模型副本 -RubyStartup tools/live_preview_test.rb
require 'sketchup.rb'
require 'json'
require 'base64'
LOG = File.expand_path('live_preview.log', __dir__)
OUT_DIR = File.expand_path('_t', __dir__)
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
        # 拖动期望值：初始模式可能是已保存的倒角或圆角，按实际模式计算
        k0 = info['mode0'] == 'fillet' ? (1.0 - Math.sqrt(0.5)) : 0.5
        expect_drag = (info['offset0'].to_f + 20.0 * info['offset0'].to_f / (2.0 * k0 * 38.0)).round(2)
        checks = {
          'canvas尺寸' => (info['canvasCss'].to_s =~ /\A\d+x140\z/ ? true : false),
          '底栏在视口内' => info['footerVisible'] == true,
          '2D已绘制' => info['data2d'].to_i > 2000,
          '倒角拖动改值' => (info['offsetAfterDrag'].to_f - expect_drag).abs < 0.03 && info['inputAfterDrag'].to_f == info['offsetAfterDrag'].to_f,
          '未点中手柄不改值' => (info['offsetAfterMiss'].to_f - info['offsetAfterDrag'].to_f).abs < 1.0e-6,
          '3D页签切换' => info['tab3d'].to_s.include?('active') && info['data3d'].to_i > 2000 && info['data3d'] != info['data2d'],
          '3D下不可拖动' => (info['offsetAfter3dDrag'].to_f - info['offsetAfterMiss'].to_f).abs < 1.0e-6,
          '圆角模式切换' => info['modeFillet'] == 'fillet' && info['labelFillet'] == '半径' && info['dataFillet'].to_i > 2000,
          '圆角输入框同步' => (info['offsetInput'].to_f - 7.5).abs < 0.01,
          '圆角拖动改值' => (info['offsetFilletDrag'].to_f - 12.89).abs < 0.06,
          '分段滑杆' => info['segValue'].to_i == 20 && info['segLabel'] == '20',
          '预设按钮' => (info['offsetPreset'].to_f - 20.0).abs < 0.01,
          '捐助弹层正常' => info['donateOpen'].to_s.include?('show') && info['qrW'].to_i == 360 && !info['donateClosed'].to_s.include?('show')
        }
        all_ok = checks.values.all?
        live_log("CASE 设置面板可视化预览: #{all_ok ? 'PASS' : 'FAIL'}")
        checks.each { |k, v| live_log("  #{v ? 'OK  ' : 'FAIL'} #{k}") }
        live_log("  viewport=#{info['viewport']} canvas=#{info['canvasCss']} attr=#{info['canvasAttr']} scroll=#{info['scroll']} footerBottom=#{info['footerBottom']}")
        live_log("  data2d=#{info['data2d']} data3d=#{info['data3d']} dataFillet=#{info['dataFillet']}")
        live_log("  offset: #{info['offset0']} -> drag #{info['offsetAfterDrag']} (input #{info['inputAfterDrag']}) -> miss #{info['offsetAfterMiss']} -> 3dDrag #{info['offsetAfter3dDrag']} -> filletDrag #{info['offsetFilletDrag']} preset #{info['offsetPreset']}")

        # 保存 SketchUp 内 Chromium 实际渲染的 canvas 图像，便于肉眼确认
        begin
          Dir.mkdir(OUT_DIR) unless Dir.exist?(OUT_DIR)
          { 'png2d' => 'sk_2d_chamfer.png', 'png3d' => 'sk_3d_chamfer.png', 'pngFillet' => 'sk_2d_fillet.png', 'png3dFillet' => 'sk_3d_fillet.png' }.each do |key, name|
            data = info[key].to_s
            next unless data.start_with?('data:image/png;base64,')
            File.binwrite(File.join(OUT_DIR, name), Base64.decode64(data.split(',', 2)[1]))
          end
        rescue Exception => e
          live_log("  (保存 canvas 图像跳过：#{e.class})")
        end
      rescue Exception => e
        live_log("CASE 设置面板可视化预览: FAIL callback #{e.class}: #{e.message} #{e.backtrace.first(2).join(' | ')}")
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

    UI.start_timer(2.0, false) do
      dlg.execute_script(<<~JS)
        (function(){
          try {
            var out = {};
            var c = document.getElementById('preview');
            var sc = document.getElementById('scroll');
            out.viewport = window.innerWidth + 'x' + window.innerHeight;
            out.canvasCss = c.clientWidth + 'x' + c.clientHeight;
            out.canvasAttr = c.width + 'x' + c.height;
            out.scroll = sc.scrollHeight + '/' + sc.clientHeight;
            var foot = document.querySelector('.footer').getBoundingClientRect();
            out.footerBottom = Math.round(foot.bottom);
            out.footerVisible = foot.bottom <= window.innerHeight + 1 && foot.top >= 0;
            out.data2d = c.toDataURL('image/png').length;
            out.png2d = c.toDataURL('image/png');
            out.mode0 = BevelUI.collect().mode;
            out.offset0 = BevelUI.collect().offset_mm;

            var rect = c.getBoundingClientRect();
            var px0 = 80, py0 = c.height - 24;
            function ev(type, x, y) {
              c.dispatchEvent(new PointerEvent(type, { clientX: rect.left + x, clientY: rect.top + y,
                bubbles: true, cancelable: true, pointerId: 1, isPrimary: true }));
            }
            var k = out.mode0 === 'fillet' ? (1 - Math.SQRT1_2) : 0.5;
            var scale = 38 / out.offset0;
            var hx = px0 + k * out.offset0 * scale, hy = py0 - k * out.offset0 * scale;
            ev('pointerdown', hx, hy);
            ev('pointermove', hx + 10, hy - 10);
            ev('pointerup', hx + 10, hy - 10);
            out.offsetAfterDrag = BevelUI.collect().offset_mm;
            out.inputAfterDrag = document.getElementById('offset').value;

            // 远离手柄处按下拖动不应改值
            ev('pointerdown', hx - 40, hy - 40);
            ev('pointermove', hx - 60, hy - 60);
            ev('pointerup', hx - 60, hy - 60);
            out.offsetAfterMiss = BevelUI.collect().offset_mm;

            // 3D 页签
            document.getElementById('pv-3d').click();
            out.tab3d = document.getElementById('pv-3d').className;
            out.data3d = c.toDataURL('image/png').length;
            out.png3d = c.toDataURL('image/png');
            out.canvasClass3d = c.className;
            ev('pointerdown', hx, hy);
            ev('pointermove', hx + 10, hy - 10);
            ev('pointerup', hx + 10, hy - 10);
            out.offsetAfter3dDrag = BevelUI.collect().offset_mm;
            document.getElementById('pv-2d').click();

            // 圆角模式 + 改半径
            document.getElementById('mode-fillet').click();
            out.modeFillet = BevelUI.collect().mode;
            out.labelFillet = document.getElementById('offset-label').textContent;
            out.dataFillet = c.toDataURL('image/png').length;
            var o = document.getElementById('offset');
            o.value = '7.5';
            o.dispatchEvent(new Event('input', { bubbles: true }));
            out.offsetInput = BevelUI.collect().offset_mm;
            out.pngFillet = c.toDataURL('image/png');

            var off2 = out.offsetInput, k2 = 1 - Math.SQRT1_2, sc2 = 38 / off2;
            var hx2 = px0 + k2 * off2 * sc2, hy2 = py0 - k2 * off2 * sc2;
            ev('pointerdown', hx2, hy2);
            ev('pointermove', hx2 + 8, hy2 - 8);
            ev('pointerup', hx2 + 8, hy2 - 8);
            out.offsetFilletDrag = BevelUI.collect().offset_mm;

            // 3D 圆角
            document.getElementById('pv-3d').click();
            out.png3dFillet = c.toDataURL('image/png');
            document.getElementById('pv-2d').click();

            // 分段滑杆
            var seg = document.getElementById('segments');
            seg.value = '20';
            seg.dispatchEvent(new Event('input', { bubbles: true }));
            out.segValue = BevelUI.collect().segments;
            out.segLabel = document.getElementById('segments-value').textContent;

            // 预设按钮
            document.querySelector('.preset[data-v="20"]').click();
            out.offsetPreset = BevelUI.collect().offset_mm;

            // 捐助弹层仍正常
            document.getElementById('btn-donate').click();
            out.donateOpen = document.getElementById('donate-mask').className;
            out.qrW = document.getElementById('donate-qr').naturalWidth;
            document.getElementById('btn-donate-ok').click();
            out.donateClosed = document.getElementById('donate-mask').className;

            sketchup.probe(JSON.stringify(out));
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

UI.start_timer(14.0, false) do
  unless $probe_state['done']
    live_log('TIMEOUT 未收到 probe 回调')
    Sketchup.quit
  end
end
