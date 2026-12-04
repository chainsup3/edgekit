# Python 入口：面板只能跑 python 时用（KataBump / Altare 的 Python 模板）
# 把 app.sh 放在同目录；没有的话设置 SCRIPT_URL 自动下载
import os, signal, subprocess, sys, time, urllib.request

d = os.path.dirname(os.path.abspath(__file__))
sh = os.path.join(d, "app.sh")

# 读同目录 config.env 里的 SCRIPT_URL（环境变量优先）
try:
    for l in open(os.path.join(d, "config.env"), encoding="utf-8"):
        k, _, v = l.strip().partition("=")
        if k.strip() == "SCRIPT_URL" and v and not os.environ.get("SCRIPT_URL"):
            os.environ["SCRIPT_URL"] = v.strip().strip("'\"")
except OSError:
    pass

if not os.path.exists(sh):
    u = os.environ.get("SCRIPT_URL")
    if not u:
        sys.exit("找不到 app.sh，请上传到同目录或设置 SCRIPT_URL")
    req = urllib.request.Request(u, headers={"User-Agent": "curl/8"})
    open(sh, "wb").write(urllib.request.urlopen(req, timeout=120).read())

child = None
def stop(*_):
    if child and child.poll() is None:
        child.terminate()
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)

while True:
    child = subprocess.Popen(["sh", sh], cwd=d)
    code = child.wait()
    print(f"app.sh exited ({code}), restart in 10s", flush=True)
    time.sleep(10)
