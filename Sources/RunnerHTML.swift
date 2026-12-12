import Foundation

/// 隐藏运行页面（Python 用 Pyodide，JavaScript 直接执行），由 app://local/runner.html 提供
enum RunnerHTML {
    static let html = #"""
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>runner</title>
</head>
<body>
<script src="pyodide/pyodide.js"></script>
<script>
"use strict";

let pyodide = null;
let outBuf = [];
let errBuf = [];

function toB64(bytes) {
  let s = "";
  const CH = 0x8000;
  for (let i = 0; i < bytes.length; i += CH) {
    s += String.fromCharCode.apply(null, bytes.subarray(i, i + CH));
  }
  return btoa(s);
}

async function initPython() {
  if (pyodide) return true;
  if (typeof loadPyodide === "undefined") {
    throw new Error("Python 运行环境未打包进 App（缺少 Pyodide 文件）");
  }
  pyodide = await loadPyodide({ indexURL: new URL("pyodide/", location.href).href });
  pyodide.setStdout({ batched: function (s) { outBuf.push(s); } });
  pyodide.setStderr({ batched: function (s) { errBuf.push(s); } });
  return true;
}

function rmrf(FS, path, keepRoot) {
  let st;
  try { st = FS.stat(path); } catch (e) { return; }
  if (FS.isDir(st.mode)) {
    for (const n of FS.readdir(path)) {
      if (n === "." || n === "..") continue;
      rmrf(FS, path + "/" + n, false);
    }
    if (!keepRoot) FS.rmdir(path);
  } else {
    FS.unlink(path);
  }
}

function mkParents(FS, full) {
  const parts = full.split("/").slice(0, -1);
  let cur = "";
  for (const p of parts) {
    if (!p) continue;
    cur += "/" + p;
    try { FS.mkdir(cur); } catch (e) {}
  }
}

function collectChanges(FS, orig) {
  const changed = {};
  const seen = new Set();
  function walk(dir, prefix) {
    for (const n of FS.readdir(dir)) {
      if (n === "." || n === "..") continue;
      const full = dir + "/" + n;
      const rel = prefix ? prefix + "/" + n : n;
      let st;
      try { st = FS.stat(full); } catch (e) { continue; }
      if (FS.isDir(st.mode)) {
        if (n === "__pycache__") continue;
        walk(full, rel);
        continue;
      }
      if (n.endsWith(".pyc")) continue;
      if (st.size > 3 * 1024 * 1024) continue;
      seen.add(rel);
      const bytes = FS.readFile(full);
      let text = null;
      try { text = new TextDecoder("utf-8", { fatal: true }).decode(bytes); } catch (e) {}
      if (text !== null) {
        if (orig[rel] !== text) changed[rel] = { text: text };
      } else {
        changed[rel] = { b64: toB64(bytes) };
      }
    }
  }
  walk("/repo", "");
  const deleted = Object.keys(orig).filter(function (k) { return !seen.has(k); });
  return { changed: changed, deleted: deleted };
}

async function runPython(code, files) {
  await initPython();
  outBuf = [];
  errBuf = [];
  const FS = pyodide.FS;
  try { FS.mkdir("/repo"); } catch (e) {}
  rmrf(FS, "/repo", true);
  for (const p of Object.keys(files)) {
    const full = "/repo/" + p;
    mkParents(FS, full);
    FS.writeFile(full, files[p]);
  }
  FS.chdir("/repo");
  pyodide.runPython("import sys, os\nif '/repo' not in sys.path:\n    sys.path.insert(0, '/repo')\nos.environ['MPLBACKEND'] = 'Agg'");
  let result = null;
  let error = null;
  try {
    await pyodide.loadPackagesFromImports(code, {
      messageCallback: function () {},
      errorCallback: function () {},
      checkIntegrity: false
    });
    const r = await pyodide.runPythonAsync(code);
    if (r !== undefined && r !== null) {
      result = String(r);
      if (typeof r.destroy === "function") { try { r.destroy(); } catch (e) {} }
    }
  } catch (e) {
    error = String((e && e.message) || e);
  }
  let ch = { changed: {}, deleted: [] };
  try { ch = collectChanges(FS, files); } catch (e) {}
  return {
    stdout: outBuf.join("\n"),
    stderr: errBuf.join("\n"),
    result: result,
    error: error,
    changed: ch.changed,
    deleted: ch.deleted
  };
}

async function runJS(code, files) {
  const logs = [];
  const changed = {};
  const norm = function (p) { return String(p).replace(/^\.?\//, ""); };
  const fmt = function (a) {
    if (typeof a === "string") return a;
    try { return JSON.stringify(a, null, 2); } catch (e) { return String(a); }
  };
  const push = function () { logs.push(Array.prototype.map.call(arguments, fmt).join(" ")); };
  const fakeConsole = { log: push, info: push, warn: push, error: push, debug: push };
  const repo = {
    read: function (p) { return files[norm(p)]; },
    write: function (p, c) { files[norm(p)] = String(c); changed[norm(p)] = { text: String(c) }; },
    list: function () { return Object.keys(files); }
  };
  let result = null;
  let error = null;
  try {
    const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    const fn = new AsyncFunction("console", "repo", code);
    const r = await fn(fakeConsole, repo);
    if (r !== undefined) result = fmt(r);
  } catch (e) {
    error = String((e && e.stack) || e);
  }
  return { stdout: logs.join("\n"), stderr: "", result: result, error: error, changed: changed, deleted: [] };
}
</script>
</body>
</html>

"""#
}
