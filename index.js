// Node 入口：面板只能跑 node 时用（KataBump / Altare 的 Node.js 模板）
// 把 app.sh 放在同目录；没有的话设置 SCRIPT_URL 自动下载
const { spawn } = require('child_process');
const fs = require('fs'), path = require('path'), https = require('https');
const dir = __dirname, sh = path.join(dir, 'app.sh');

function get(u, out, n = 0) {
  return new Promise((ok, no) => https.get(u, { headers: { 'User-Agent': 'curl/8' } }, r => {
    if (r.statusCode >= 300 && r.statusCode < 400 && r.headers.location && n < 8) { r.resume(); return get(new URL(r.headers.location, u).href, out, n + 1).then(ok, no); }
    if (r.statusCode !== 200) return no(new Error('HTTP ' + r.statusCode));
    r.pipe(fs.createWriteStream(out)).on('finish', ok);
  }).on('error', no));
}

function run() {
  const c = spawn('sh', [sh], { cwd: dir, stdio: 'inherit', env: process.env });
  c.on('exit', code => { console.log('app.sh exited (' + code + '), restart in 10s'); setTimeout(run, 10000); });
  const stop = () => { try { c.kill('SIGTERM'); } catch (e) {} process.exit(0); };
  process.removeAllListeners('SIGTERM'); process.removeAllListeners('SIGINT');
  process.on('SIGTERM', stop); process.on('SIGINT', stop);
}

// 读同目录 config.env 里的 SCRIPT_URL（环境变量优先）
try {
  for (const l of fs.readFileSync(path.join(dir, 'config.env'), 'utf8').split(/\r?\n/)) {
    const m = l.match(/^\s*SCRIPT_URL\s*=\s*(.+?)\s*$/);
    if (m && !process.env.SCRIPT_URL) process.env.SCRIPT_URL = m[1].replace(/^['"]|['"]$/g, '');
  }
} catch (e) {}

(async () => {
  if (!fs.existsSync(sh)) {
    if (!process.env.SCRIPT_URL) { console.error('找不到 app.sh，请上传到同目录或设置 SCRIPT_URL'); process.exit(1); }
    await get(process.env.SCRIPT_URL, sh);
  }
  run();
})().catch(e => { console.error(e.message); process.exit(1); });
