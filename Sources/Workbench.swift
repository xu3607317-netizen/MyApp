import Foundation
import WebKit

/// 原生工具桥：本地仓库（文件读写）与代码运行，供网页里的「工作台」面板调用。
final class ToolsBridge: NSObject, WKScriptMessageHandler {
    weak var web: WKWebView?
    var runner: WebRunner?

    func attach(web: WKWebView) {
        self.web = web
        seedIfNeeded()
    }

    private func seedIfNeeded() {
        let name = defaultRepoName
        let repo = Repo(name: name)
        if (try? repo.entries(in: ""))?.isEmpty ?? true {
            try? repo.writeText("README.md", """
# 默认仓库

这个仓库存在 iPad 本地，网页里的「工作台 → 仓库」可以直接读写。

- 点文件可以看内容、修改并保存
- 「插入到输入框」能把内容放进对话框
- 「运行」标签页可以跑 Python / JavaScript
""")
            try? repo.writeText("hello.py", """
import platform
print("hello from iPad")
print(platform.python_version())
""")
        }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String,
              let id = dict["id"] as? String else { return }

        let repoName = dict["repo"] as? String ?? defaultRepoName
        let path = dict["path"] as? String ?? ""

        switch type {
        case "repos.list":
            emit(id, ["ok": true, "repos": RepoStore.list()])

        case "repos.create":
            let name = dict["name"] as? String ?? ""
            do {
                let clean = try RepoStore.create(name)
                emit(id, ["ok": true, "name": clean, "repos": RepoStore.list()])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.tree":
            do {
                let items = try Repo(name: repoName).entries(in: path).map { entry -> [String: Any] in
                    ["name": entry.name, "path": entry.path, "isDir": entry.isDir, "size": entry.size]
                }
                emit(id, ["ok": true, "items": items, "path": path, "repo": repoName])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.read":
            do {
                let text = try Repo(name: repoName).readText(path)
                emit(id, ["ok": true, "text": text, "path": path])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.write":
            let text = dict["text"] as? String ?? ""
            do {
                try Repo(name: repoName).writeText(path, text)
                emit(id, ["ok": true])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "repos.delete":
            do {
                try Repo(name: repoName).delete(path)
                emit(id, ["ok": true])
            } catch {
                emit(id, ["ok": false, "error": error.localizedDescription])
            }

        case "run.code":
            let lang = dict["lang"] as? String ?? "python"
            let code = dict["code"] as? String ?? ""
            guard let runner = runner else {
                emit(id, ["ok": false, "error": "运行环境没有初始化"])
                return
            }
            runner.run(lang: lang, code: code) { payload in
                self.emit(id, payload)
            }

        default:
            emit(id, ["ok": false, "error": "未知操作：\(type)"])
        }
    }

    private func emit(_ id: String, _ payload: [String: Any]) {
        var dict = payload
        dict["id"] = id
        let json = WebRunner.json(dict)
        let js = "window.__aiCodeToolsCb && window.__aiCodeToolsCb(\(json));"
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}

/// 注入到网页里的「工作台」面板：悬浮按钮 + 仓库 / 运行两个标签页，视觉沿用 DeepSeek 那套。
enum WorkbenchScript {
    static let source = #"""
(function () {
  if (window.__aiCodeWB) { return; }
  window.__aiCodeWB = 1;

  var css = [
    '#wbFab{position:fixed;right:18px;bottom:18px;z-index:2147483000;width:52px;height:52px;border-radius:18px;border:0;background:#4d6bfe;',
    'color:#fff;box-shadow:0 10px 26px rgba(77,107,254,.35);display:flex;align-items:center;justify-content:center;cursor:pointer;transition:transform .16s ease}',
    '#wbFab:active{transform:scale(.93)}',
    '#wbPanel{position:fixed;right:18px;bottom:82px;z-index:2147483001;width:min(430px,calc(100vw - 36px));height:min(72vh,640px);',
    'background:#fff;border:1px solid #ececf1;border-radius:20px;box-shadow:0 24px 60px rgba(17,20,45,.18);display:none;',
    'flex-direction:column;overflow:hidden;font-family:-apple-system,"PingFang SC",system-ui,sans-serif;color:#1a1a1a}',
    '#wbPanel.open{display:flex}',
    '.wb-hd{display:flex;align-items:center;gap:8px;padding:14px 16px;border-bottom:1px solid #f0f0f3}',
    '.wb-hd b{font-size:15px;font-weight:600;flex:1}',
    '.wb-x{border:0;background:#f4f4f7;border-radius:10px;width:28px;height:28px;font-size:15px;color:#6b7280;cursor:pointer}',
    '.wb-tabs{display:flex;gap:6px;padding:10px 12px 0}',
    '.wb-tab{flex:1;padding:8px 0;border:0;border-radius:10px;background:#f4f5f9;color:#6b7280;font-size:13px;cursor:pointer}',
    '.wb-tab.on{background:#eef2ff;color:#4d6bfe;font-weight:600}',
    '.wb-body{flex:1;overflow:auto;padding:12px 14px 16px}',
    '.wb-row{display:flex;gap:8px;align-items:center;margin-bottom:10px}',
    '.wb-sel{flex:1;padding:8px 10px;border:1px solid #e6e7ee;border-radius:10px;font-size:13px;background:#fff;color:#1a1a1a}',
    '.wb-btn{padding:8px 12px;border:0;border-radius:10px;background:#4d6bfe;color:#fff;font-size:13px;cursor:pointer}',
    '.wb-btn.ghost{background:#f4f5f9;color:#4b5563}',
    '.wb-item{display:flex;align-items:center;gap:8px;padding:9px 8px;border-radius:10px;font-size:13px;cursor:pointer}',
    '.wb-item:active{background:#f6f7fb}',
    '.wb-item .ic{width:18px;text-align:center;color:#9aa0aa;font-size:12px}',
    '.wb-item .nm{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
    '.wb-item .sz{color:#9aa0aa;font-size:11px}',
    '.wb-crumb{font-size:12px;color:#8a8f98;margin-bottom:8px;word-break:break-all}',
    '.wb-code{width:100%;min-height:200px;border:1px solid #e6e7ee;border-radius:12px;padding:10px;font:12px/1.6 ui-monospace,Menlo,monospace;',
    'background:#fbfbfd;color:#1a1a1a;box-sizing:border-box;resize:vertical}',
    '.wb-out{margin-top:10px;border:1px solid #e6e7ee;border-radius:12px;padding:10px;background:#fbfbfd;font:12px/1.6 ui-monospace,Menlo,monospace;',
    'white-space:pre-wrap;word-break:break-word;min-height:70px;color:#1a1a1a}',
    '.wb-tip{font-size:12px;color:#9aa0aa;margin:8px 0 0}',
    '.wb-gap{height:8px}',
    '@media (prefers-color-scheme:dark){#wbPanel{background:#1f1f22;border-color:#33333a;color:#e8e8ea}',
    '.wb-hd{border-color:#2c2c33}.wb-x{background:#2a2a31;color:#b6b8c0}.wb-tab{background:#26262c;color:#9aa0aa}',
    '.wb-tab.on{background:#2b3350;color:#9db1ff}.wb-sel{background:#26262c;border-color:#33333a;color:#e8e8ea}',
    '.wb-btn.ghost{background:#2a2a31;color:#c9ccd4}.wb-item:active{background:#26262c}',
    '.wb-code{background:#26262c;border-color:#33333a;color:#e8e8ea}.wb-out{background:#26262c;border-color:#33333a;color:#e8e8ea}}'
  ].join('');

  var style = document.createElement('style');
  style.textContent = css;
  document.head.appendChild(style);

  var fab = document.createElement('button');
  fab.id = 'wbFab';
  fab.innerHTML = '<svg width="22" height="22" viewBox="0 0 24 24" fill="none"><rect x="3.5" y="3.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="13.5" y="3.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="3.5" y="13.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="13.5" y="13.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/></svg>';

  var panel = document.createElement('div');
  panel.id = 'wbPanel';
  panel.innerHTML = '<div class="wb-hd"><b>工作台</b><button class="wb-x">×</button></div>' +
    '<div class="wb-tabs"><button class="wb-tab on" data-t="repo">仓库</button><button class="wb-tab" data-t="run">运行</button></div>' +
    '<div class="wb-body" id="wbBody"></div>';

  document.body.appendChild(fab);
  document.body.appendChild(panel);

  var seq = 0, pending = {};
  window.__aiCodeToolsCb = function (obj) {
    var p = pending[obj && obj.id];
    if (p) { delete pending[obj.id]; p(obj); }
  };

  function call(type, payload) {
    return new Promise(function (resolve) {
      if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.aiCodeTools) {
        resolve({ ok: false, error: '原生工具桥不可用' });
        return;
      }
      seq += 1;
      var id = 'wb' + seq;
      pending[id] = resolve;
      var msg = payload || {};
      msg.type = type;
      msg.id = id;
      window.webkit.messageHandlers.aiCodeTools.postMessage(msg);
    });
  }

  function esc(s) {
    return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function sizeText(n) {
    if (!n) return '';
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    return (n / 1048576).toFixed(1) + ' MB';
  }

  var state = { tab: 'repo', repo: '', path: '' };
  var body = function () { return document.getElementById('wbBody'); };

  function toggle(open) {
    var want = open === undefined ? !panel.classList.contains('open') : open;
    panel.classList.toggle('open', want);
    fab.innerHTML = want
      ? '<svg width="20" height="20" viewBox="0 0 24 24" fill="none"><path d="M6 6l12 12M18 6L6 18" stroke="#fff" stroke-width="2" stroke-linecap="round"/></svg>'
      : '<svg width="22" height="22" viewBox="0 0 24 24" fill="none"><rect x="3.5" y="3.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="13.5" y="3.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="3.5" y="13.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/><rect x="13.5" y="13.5" width="7" height="7" rx="2" stroke="#fff" stroke-width="1.8"/></svg>';
    if (want) { render(); }
  }

  fab.addEventListener('click', function () { toggle(); });
  panel.querySelector('.wb-x').addEventListener('click', function () { toggle(false); });
  panel.querySelectorAll('.wb-tab').forEach(function (t) {
    t.addEventListener('click', function () {
      panel.querySelectorAll('.wb-tab').forEach(function (x) { x.classList.remove('on'); });
      t.classList.add('on');
      state.tab = t.getAttribute('data-t');
      render();
    });
  });

  function render() {
    if (state.tab === 'repo') { renderRepo(); } else { renderRun(); }
  }

  function renderRepo() {
    body().innerHTML =
      '<div class="wb-row"><select class="wb-sel" id="wbRepo"></select><button class="wb-btn ghost" id="wbNew">新建</button></div>' +
      '<div class="wb-crumb" id="wbCrumb"></div>' +
      '<div id="wbList"></div>';
    call('repos.list', {}).then(function (r) {
      var sel = document.getElementById('wbRepo');
      var repos = (r && r.repos) || [];
      if (!state.repo || repos.indexOf(state.repo) < 0) { state.repo = repos[0] || ''; }
      sel.innerHTML = repos.map(function (n) {
        return '<option value="' + esc(n) + '"' + (n === state.repo ? ' selected' : '') + '>' + esc(n) + '</option>';
      }).join('');
      sel.addEventListener('change', function () {
        state.repo = sel.value; state.path = ''; renderRepo();
      });
      document.getElementById('wbNew').addEventListener('click', function () {
        var name = prompt('新仓库名字');
        if (!name) return;
        call('repos.create', { name: name }).then(function (res) {
          if (res && res.ok) { state.repo = res.name; state.path = ''; renderRepo(); }
          else { alert((res && res.error) || '创建失败'); }
        });
      });
      loadTree();
    });
  }

  function loadTree() {
    document.getElementById('wbCrumb').textContent = '/' + (state.path || '') + '  ·  ' + (state.repo || '');
    call('repos.tree', { repo: state.repo, path: state.path }).then(function (r) {
      var list = document.getElementById('wbList');
      if (!r || !r.ok) { list.innerHTML = '<div class="wb-tip">' + esc((r && r.error) || '读取失败') + '</div>'; return; }
      var html = '';
      if (state.path) {
        html += '<div class="wb-item" data-up="1"><span class="ic">↑</span><span class="nm">上一级</span></div>';
      }
      html += (r.items || []).map(function (it) {
        return '<div class="wb-item" data-p="' + esc(it.path) + '" data-d="' + (it.isDir ? '1' : '0') + '">' +
          '<span class="ic">' + (it.isDir ? '▣' : '▤') + '</span>' +
          '<span class="nm">' + esc(it.name) + '</span>' +
          '<span class="sz">' + (it.isDir ? '' : sizeText(it.size)) + '</span></div>';
      }).join('');
      if (!html) { html = '<div class="wb-tip">空仓库，点「新建」建一个文件目录入口</div>'; }
      list.innerHTML = html;
      list.querySelectorAll('.wb-item').forEach(function (el) {
        el.addEventListener('click', function () {
          if (el.getAttribute('data-up')) {
            var parts = state.path.split('/').filter(Boolean);
            parts.pop(); state.path = parts.join('/'); renderRepo(); return;
          }
          var p = el.getAttribute('data-p');
          if (el.getAttribute('data-d') === '1') { state.path = p; renderRepo(); }
          else { openFile(p); }
        });
      });
    });
  }

  function openFile(path) {
    body().innerHTML = '<div class="wb-row"><button class="wb-btn ghost" id="wbBack">← 返回</button><div class="wb-crumb" style="margin:0;flex:1">' + esc(path) + '</div></div>' +
      '<textarea class="wb-code" id="wbCode" spellcheck="false"></textarea>' +
      '<div class="wb-row" style="margin-top:10px"><button class="wb-btn" id="wbSave">保存</button><button class="wb-btn ghost" id="wbInsert">插入到输入框</button></div>' +
      '<div class="wb-tip" id="wbMsg"></div>';
    document.getElementById('wbBack').addEventListener('click', function () { renderRepo(); });
    call('repos.read', { repo: state.repo, path: path }).then(function (r) {
      var ta = document.getElementById('wbCode');
      if (r && r.ok) { ta.value = r.text; }
      else { ta.value = ''; document.getElementById('wbMsg').textContent = (r && r.error) || '读取失败'; }
    });
    document.getElementById('wbSave').addEventListener('click', function () {
      var text = document.getElementById('wbCode').value;
      call('repos.write', { repo: state.repo, path: path, text: text }).then(function (r) {
        document.getElementById('wbMsg').textContent = (r && r.ok) ? '已保存到仓库' : ((r && r.error) || '保存失败');
      });
    });
    document.getElementById('wbInsert').addEventListener('click', function () {
      var text = document.getElementById('wbCode').value;
      var ta = document.querySelector('textarea');
      if (ta) {
        ta.focus();
        var start = ta.selectionStart || ta.value.length;
        ta.value = ta.value.slice(0, start) + text + ta.value.slice(start);
        ta.selectionStart = ta.selectionEnd = start + text.length;
        ta.dispatchEvent(new Event('input', { bubbles: true }));
        document.getElementById('wbMsg').textContent = '已插入输入框';
      } else {
        document.getElementById('wbMsg').textContent = '没找到输入框，长按复制吧';
      }
    });
  }

  function renderRun() {
    body().innerHTML = '<div class="wb-row"><select class="wb-sel" id="wbLang"><option value="python">Python</option><option value="js">JavaScript</option></select>' +
      '<button class="wb-btn" id="wbRun">运行</button></div>' +
      '<textarea class="wb-code" id="wbRunCode" spellcheck="false">print("hello from iPad")</textarea>' +
      '<div class="wb-out" id="wbOut">输出会显示在这里</div>' +
      '<div class="wb-tip">Python 首次运行要从 CDN 拉 Pyodide，需要联网，约 10 秒。</div>';
    document.getElementById('wbLang').addEventListener('change', function () {
      var v = this.value;
      document.getElementById('wbRunCode').value = v === 'python' ? 'print("hello from iPad")' : '1 + 1';
    });
    document.getElementById('wbRun').addEventListener('click', function () {
      var lang = document.getElementById('wbLang').value;
      var code = document.getElementById('wbRunCode').value;
      var out = document.getElementById('wbOut');
      out.textContent = '运行中…';
      call('run.code', { lang: lang, code: code }).then(function (r) {
        if (!r) { out.textContent = '没有返回'; return; }
        var parts = [];
        if (r.stdout) parts.push(r.stdout);
        if (r.result !== null && r.result !== undefined && r.result !== '') parts.push('→ ' + r.result);
        if (r.stderr) parts.push('[stderr] ' + r.stderr);
        if (r.error) parts.push('[error] ' + r.error);
        out.textContent = parts.length ? parts.join('\n') : '（无输出）';
      });
    });
  }
})();
"""#
}
