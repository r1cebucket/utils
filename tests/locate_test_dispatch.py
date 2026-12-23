#!/usr/bin/env python3
"""离线测试运行器 + 假 curl/wget/DNS 命令（同一 py 通过 symlink 分派，仅标准库）。"""
import json, os, shutil, subprocess, sys, tempfile
from urllib.parse import parse_qs, urlparse
SELF = os.path.abspath(__file__)
# 通过 stdin 运行本测试（python3 - < tests/locate_test_dispatch.py）时 __file__ 不是真实文件，
# 需先定位仓库里的测试文件，否则复制/分派出的假命令会指向不存在的路径
if not os.path.isfile(SELF):
    cands = [os.path.join(os.getcwd(), "tests", "locate_test_dispatch.py"),
             os.path.join(os.getcwd(), "locate_test_dispatch.py")]
    for sc in os.environ.get("LOCATE_TEST_SCRIPTS", "").split():
        cands.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(sc))), "tests", "locate_test_dispatch.py"))
    for cand in cands:
        if os.path.isfile(cand): SELF = cand; break
    else: raise RuntimeError("stdin 运行需能定位 tests/locate_test_dispatch.py（可在仓库根目录运行或设置 LOCATE_TEST_SCRIPTS）")
ROOT = os.path.dirname(os.path.dirname(SELF))
YT, IG, LEGAL = "https://www.youtube.com/premium", "https://www.instagram.com/", "https://www.meta.com/legal/"
YT_B = ('"contentRegion":"SG" ad-free ' + "x" * 3000 + "\n").encode()
IG_B = ('"PolarisSiteData",[],{"country_code":"SG"} ' + "y" * 3000 + "\n").encode()
LOC = "https://www.meta.com/us/legal/"
# 法律页 302 返回带地区段的原始 Location（地区码由脚本从路径提取）
TRACE = {"https://1.1.1.1/cdn-cgi/trace": "203.0.113.99", "https://[2606:4700:4700::1111]/cdn-cgi/trace": "2001:db8::99"}
HOSTS = ("www.youtube.com", "www.instagram.com", "www.meta.com")
DNS = {"A": ["203.0.113.10", "203.0.113.11", "203.0.113.12"], "AAAA": ["2001:db8::10", "2001:db8::11", "2001:db8::12"]}
DOH = {"A": ["203.0.113.20", "203.0.113.21", "203.0.113.22"], "AAAA": ["2001:db8::20", "2001:db8::21", "2001:db8::22"]}
WHELP = "GNU Wget 1.21.3 built on linux-gnu.\n  -S,  --server-response\n  --max-redirect=0\n"
def cfg():
    mk = lambda m: {t: {h: [m[t][i]] for i, h in enumerate(HOSTS)} for t in ("A", "AAAA")}
    return {"fail_mode": "ok", "dns": mk(DNS), "doh": mk(DOH)}
def load(): return json.load(open(os.path.join(os.environ["LOCATE_TEST_STATE"], "config.json"), encoding="utf-8"))
def log(r):
    with open(os.path.join(os.environ["LOCATE_TEST_STATE"], "log.jsonl"), "a", encoding="utf-8") as f: f.write(json.dumps(r, ensure_ascii=False) + "\n")
def hosts():
    try: return open(os.environ.get("HOSTS_FILE", ""), encoding="utf-8", errors="replace").read()
    except OSError: return ""
def is_doh(u): return "?name=" in u and ("dns-query" in u or "/resolve" in u)
def doh_json(c, u):
    q = parse_qs(urlparse(u).query); h, t = q.get("name", [""])[0], q.get("type", [""])[0]
    a = [{"name": h, "type": 1 if t == "A" else 28, "data": ip} for ip in c["doh"].get(t, {}).get(h, [])]
    return (json.dumps({"Status": 0 if a else 2, "Answer": a}) + "\n").encode()
def dns_out(tool, c, args):
    host = args[1] if tool == "getent" and len(args) > 1 else ""; typ = "A"
    if tool != "getent":
        for a in args:
            if a in ("A", "AAAA"): typ = a
            elif a.startswith("-type="): typ = a.split("=", 1)[1]
            elif not a.startswith(("-", "+")) and not host: host = a
    if tool == "getent": return "".join(f"{ip} STREAM {host}\n" for ip in c["dns"]["A"].get(host, []) + c["dns"]["AAAA"].get(host, []))
    ips = c["dns"].get(typ, {}).get(host, [])
    return ("\n".join(ips) + "\n") if tool == "dig" else "Server: 127.0.0.11\n" + "".join(f"Address: {ip}\n" for ip in ips)
def opts(argv):
    o = {"out": None, "dump": None, "wout": None, "doh": None, "resolve": [], "fam": None,
         "redirs": None, "srv": False, "url": None}
    keys = {"-o": "out", "-D": "dump", "-w": "wout", "-O": "out", "--doh-url": "doh"}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--resolve" and i + 1 < len(argv): o["resolve"].append(argv[i + 1]); i += 2
        elif a in ("--max-redirect", "--max-redirs") and i + 1 < len(argv): o["redirs"] = argv[i + 1]; i += 2
        elif a in keys and i + 1 < len(argv): o[keys[a]] = argv[i + 1]; i += 2
        elif a.startswith("--output-document="): o["out"] = a.split("=", 1)[1]; i += 1
        elif a.startswith("--max-redirect="): o["redirs"] = a.split("=", 1)[1]; i += 1
        elif a in ("-4", "-6"): o["fam"] = a[1]; i += 1
        elif a in ("-S", "--server-response"): o["srv"] = True; i += 1
        elif a.startswith("-"): i += 1
        else: o["url"] = a; i += 1
    return o
def target(c, u, mode, tool):
    if c["fail_mode"] == "fail_000": return "000", b"", b"", 7 if tool == "curl" else 4
    # 法律页返回带地区段的原始 Location；地区码由脚本从路径提取（LEGAL_LOCATION）
    curl_hdr = f"HTTP/1.1 302 Found\r\nLocation: {LOC}\r\n\r\n".encode()
    wget_hdr = f"HTTP/1.1 302 Found\n  Location: {LOC}\n".encode()
    if u == LEGAL and mode == "headers": return "302", b"", curl_hdr if tool == "curl" else wget_hdr, 47 if tool == "curl" else 8
    return "200", YT_B if u == YT else IG_B if u == IG else b"", b"HTTP/1.1 200 OK\r\n\r\n" if tool == "curl" else b"HTTP/1.1 200 OK\n  \n", 0
def dispatch(tool, argv):
    c = load()
    if tool in ("dig", "nslookup", "getent", "ip"):
        if tool != "ip": sys.stdout.write(dns_out(tool, c, argv[1:]))
        log({"tool": tool, "channel": "aux", "url": argv[-1], "status": "200", "rc": 0, "fam": None, "doh": None, "resolve": [], "redirs": None, "hosts": ""}); return 0
    if tool == "wget" and ("--help" in argv or "--version" in argv): sys.stdout.write(WHELP); return 0
    o, hs, u = opts(argv), hosts(), None; u = o["url"] or ""
    mode = ("headers" if o["dump"] else ("body" if o["out"] else "stdout")) if tool == "curl" else ("headers" if o["redirs"] else ("stdout" if o["out"] == "-" else "body"))
    if u in TRACE: body, st, rc, hdr = f"ip={TRACE[u]}\nloc=US\n".encode(), "200", 0, b""
    elif is_doh(u): body, st, rc, hdr = doh_json(c, u), "200", 0, b""
    else:
        st, body, hdr, rc = target(c, u, mode, tool)
        if c["fail_mode"] == "native_doh_fail" and o["doh"]: body, st, rc, hdr = b"", "000", 6, b""
        if mode == "headers": body = b""
    if o["dump"] and o["dump"] != "/dev/null": open(o["dump"], "wb").write(hdr)
    if o["out"] and o["out"] != "/dev/null": open(o["out"], "wb").write(body)
    if o["wout"]: sys.stdout.write(st)
    elif mode == "stdout": sys.stdout.buffer.write(body)
    if tool == "wget": sys.stderr.write(hdr.decode(errors="replace").replace("\r\n", "\n"))
    ch = "aux" if (u in TRACE or is_doh(u)) else ("direct" if ("locate network temporary" in hs or o["doh"] or o["resolve"]) else "local")
    log({"tool": tool, "channel": ch, "url": u, "mode": mode, "status": st, "rc": rc, "fam": o["fam"], "doh": o["doh"], "resolve": o["resolve"], "redirs": o["redirs"], "hosts": hs})
    return rc
P = F = 0
def eq(a, b, m):
    global P, F
    if a == b: P += 1
    else: F += 1; print(f"  FAIL {m}: got={a!r} want={b!r}")
class Case:
    MOCKS = ("curl", "wget", "dig", "nslookup", "getent", "ip")
    def __init__(s, site, script, piped):
        s.site, s.script, s.piped = site, script, piped
        s.url, s.raw = (IG, "meta-instagram") if site == "meta" else (YT, "yt-premium")
        s.root = tempfile.mkdtemp(prefix="locate-test.")
        s.state, s.bin, s.work = (os.path.join(s.root, d) for d in ("state", "bin", "work"))
        for d in (s.state, s.bin, s.work): os.makedirs(d)
        # SELF 常是 0664（不可执行），symlink 会直接落到真实 curl/wget 上；
        # 先复制成 0755 假命令，再逐一确认所有模拟名都指向这个可执行文件
        fake = os.path.join(s.bin, "fake-cli")
        shutil.copy2(SELF, fake)
        os.chmod(fake, 0o755)
        for t in s.MOCKS:
            p = os.path.join(s.bin, t)
            os.symlink(fake, p)
            if shutil.which(t, path=s.bin) != p or not os.access(p, os.X_OK):
                raise RuntimeError(f"模拟命令被真实工具截获或不可执行: {p}（SELF={SELF}）")
        s.cfg, s.orig = cfg(), "127.0.0.1 localhost\n"
        s.env = {k: v for k, v in os.environ.items() if k not in (
            "HOSTS_FILE", "DOH_URL", "REQUEST_INTERVAL", "TMPDIR", "TMPDIR_D",
            "LOCATE_FAMILY_OVERRIDE", "YT_FORCE_WGET", "LOCATE_TEST_STATE",
            "LOCATE_TEST_SCRIPTS", "LOCATE_TEST_PIPED",
            "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY",
            "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY")}
        s.env.update(HOSTS_FILE=os.path.join(s.state, "hosts"), TMPDIR=s.state, TMPDIR_D=s.state,
                     REQUEST_INTERVAL="0", LOCATE_TEST_STATE=s.state,
                     PATH=s.bin + ":" + s.env.get("PATH", "/usr/bin:/bin"))
    def run(s, *args, env=None):
        json.dump(s.cfg, open(os.path.join(s.state, "config.json"), "w", encoding="utf-8"))
        open(os.path.join(s.state, "hosts"), "w").write(s.orig); open(os.path.join(s.state, "log.jsonl"), "w").close()
        e = dict(s.env, LOCATE_FAMILY_OVERRIDE="4")
        e.update(env or {})
        cmd = ["bash", "-s", "--", *args] if s.piped else ["bash", s.script, *args]
        p = subprocess.run(cmd, input=open(s.script, "rb").read() if s.piped else None, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=s.work, env=e)
        return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")
    def recs(s, **kw):
        return [r for r in (json.loads(l) for l in open(os.path.join(s.state, "log.jsonl"), encoding="utf-8") if l.strip()) if all(r.get(k) == v for k, v in kw.items())]
    def js(s, text, label):
        try: return json.loads(text)
        except ValueError: eq(label + " 合法 JSON", True, label + " 输出: " + text[:160])
    def legal(s, n, per=0):
        rs = s.recs(url=LEGAL); eq(len(rs), n, "法律页请求次数")
        if per:
            for ch in ("local", "direct"): eq(len(s.recs(url=LEGAL, channel=ch)), per, f"法律页 {ch} 每协议族一次")
        for r in rs: eq((r["mode"], r["status"], r["rc"], r["redirs"]), ("headers", "302", 47 if r["tool"] == "curl" else 8, "0"), "法律页 302 首跳 rc47/8")
        eq(set(r["redirs"] for r in rs), {"0"}, "法律页 -S/--max-redirect 均生效")
    def json_ok(s, d, fam, tag):
        if d is None: return
        eq(d["ip_version"], int(fam), tag + " ip_version")
        for k in (["local", "local_meta_legal", "direct", "direct_meta_legal"] if s.site == "meta" else ["local", "direct"]): eq(d[k]["status"], "OK", tag + " " + k + " OK")
        eq(d["local"]["region"], "SG", tag + " 本地 SG"); eq(d["direct"]["region"], "SG", tag + " 直连 SG")
        eq(d["local"]["unlock_type"], "NATIVE", tag + " DNS NATIVE")
        eq(d["local"]["resolved_ip"], ("203.0.113.11" if fam == "4" else "2001:db8::11") if s.site == "meta" else ("203.0.113.10" if fam == "4" else "2001:db8::10"), tag + " 本地 IP")
        if s.site == "meta":
            eq(d["local_meta_legal"]["region"], "US", tag + " 法律页本地 US"); eq(d["direct_meta_legal"]["region"], "US", tag + " 法律页直连 US")
            eq(d["local_meta_legal"]["location"], LOC, tag + " 法律页原始 Location"); eq(d["direct_meta_legal"]["location"], LOC, tag + " 法律页直连原始 Location")
    def all(s):
        print("== " + os.path.basename(s.script) + (" [管道]" if s.piped else "") + " ==")
        rc, out, err = s.run("-h"); eq(rc, 0, "-h rc"); eq(bool(out.strip()), True, "-h 非空"); eq(err, "", "-h 无 stderr"); eq(len(s.recs()), 0, "-h 零网络调用")
        eq("-H" in out and "HOSTS_FILE" in out, True, "-h 说明 -H 与 HOSTS_FILE")
        eq(s.run("-i", os.path.join(s.work, "no.html"))[0], 2, "-i 缺失 rc=2")
        p = os.path.join(s.work, "in.html"); open(p, "wb").write(IG_B if s.site == "meta" else YT_B)
        rc, out, _ = s.run("-i", p, "-j"); eq(rc, 0, "-i rc"); d = s.js(out, "-i")
        if d: eq(d["local"]["region"], "SG", "-i 解析 SG"); eq(d["direct"]["ran"], False, "-i 不跑直连")
        eq(len([r for r in s.recs() if r["channel"] in ("local", "direct")]), 0, "-i 零请求")
        rc, out, _ = s.run("-N", "-j"); eq(rc, 0, "-N rc"); d = s.js(out, "-N")
        if d: eq(d["direct"]["ran"], False, "-N 跳过直连")
        for ch, n in (("local", 1), ("direct", 0)): eq(len(s.recs(url=s.url, channel=ch)), n, f"-N {ch} 次数")
        eq(any(is_doh(r["url"]) for r in s.recs()), False, "-N 无 DoH"); eq(any("locate network temporary" in r["hosts"] for r in s.recs()), False, "-N 不改 hosts")
        if s.site == "meta": s.legal(1)
        else: eq(len(s.recs(url=LEGAL)), 0, "YT 无法律页")
        rc, out, _ = s.run("-j"); eq(rc, 0, "-j rc"); s.json_ok(s.js(out, "-j"), "4", "单栈")
        for ch in ("local", "direct"): eq(len(s.recs(url=s.url, channel=ch)), 1, f"单栈 {ch} 仅一次")
        for r in s.recs(url=IG): eq((r["status"], r["rc"]), ("200", 0), "IG 200")
        if s.site == "meta": s.legal(2, 1)
        rc, out, _ = s.run("-j", "-r", env={"LOCATE_FAMILY_OVERRIDE": "4 6"}); eq(rc, 0, "双栈 rc"); d = s.js(out, "双栈")
        if d:
            for fam in ("4", "6"): s.json_ok(d["ipv" + fam], fam, "双栈 ipv" + fam)
        for ch in ("local", "direct"): eq(len(s.recs(url=s.url, channel=ch)), 2, f"双栈 {ch} 每族一次")
        if s.site == "meta": s.legal(4, 2)
        sfx = (["local", "direct"] if s.site == "meta" else ["local", "direct"])
        for fam in ("v4", "v6"):
            for x in sfx:
                p = os.path.join(s.work, f"{s.raw}.{x}.{fam}.html"); eq(os.path.isfile(p) and os.path.getsize(p) > 0, True, "raw " + os.path.basename(p))
        if s.site == "meta":
            for x in ("local-meta-legal", "direct-meta-legal"):
                for fam in ("v4", "v6"):
                    p = os.path.join(s.work, f"{s.raw}.{x}.{fam}.html"); eq(os.path.isfile(p), False, "无法律页 raw " + os.path.basename(p))
        s.cfg["fail_mode"] = "native_doh_fail"
        rc, out, _ = s.run("-6", "-D", "https://1.1.1.1/dns-query", "-j"); eq(rc, 0, "-6 rc"); d = s.js(out, "-6")
        if d:
            eq(d["local"]["region"], "SG", "-6 本地 SG"); eq(d["direct"]["region"], "SG", "-6 直连 SG")
            if s.site == "meta": eq(d["local_meta_legal"]["region"], "US", "-6 法律页本地 US"); eq(d["direct_meta_legal"]["region"], "US", "-6 法律页直连 US")
        nd = 1 if s.site == "google" else 2
        eq(len([r for r in s.recs() if r["doh"]]), nd, "--doh-url 每直连通道一次")
        eq(len([r for r in s.recs() if r["doh"] and r["status"] == "000"]), nd, "原生 DoH 失败即回退")
        for u, ip in ((IG, "2001:db8::21"), (LEGAL, "2001:db8::22")) if s.site == "meta" else ((YT, "2001:db8::20"),):
            eq([r["resolve"] for r in s.recs(url=u, channel="direct") if r["resolve"]], [[f"{urlparse(u).hostname}:443:[{ip}]"]], u + " IPv6 --resolve")
        eq(any("locate network temporary" in r["hosts"] for r in s.recs()), False, "curl 不改 hosts")
        rc, out, _ = s.run("-H", "-j"); eq(rc, 0, "curl -H rc"); d = s.js(out, "curl -H")
        if d: s.json_ok(d, "4", "curl -H")
        eq(any("locate network temporary" in r["hosts"] for r in s.recs()), False, "curl + -H 不改 hosts")
        eq(any(r["doh"] and not r["resolve"] for r in s.recs()), True, "curl + -H 原生 DoH 生效")
        eq(open(os.path.join(s.state, "hosts")).read(), s.orig, "curl + -H hosts 保持原样")
        s.cfg["fail_mode"] = "ok"
        # wget 默认：禁止 DoH 直连与 hosts 临时覆盖；本地通道正常
        rc, out, _ = s.run("-j", env={"YT_FORCE_WGET": "1"}); eq(rc, 0, "wget 默认 rc"); d = s.js(out, "wget 默认")
        if d:
            eq(d["local"]["region"], "SG", "wget 默认 本地 SG")
            eq(d["direct"]["ran"], False, "wget 默认 直连 ran=false")
            eq("临时改写" in d["direct"]["note"] and "-H" in d["direct"]["note"], True, "wget 默认 中文跳过说明含 -H")
            if s.site == "meta": eq(d["direct_meta_legal"]["ran"], False, "wget 默认 法律页直连 ran=false")
        tr = [r for r in s.recs() if r["channel"] in ("local", "direct")]
        eq(len([r for r in tr if r["tool"] == "wget"]), len(tr), "全目标走 wget"); eq(len([r for r in tr if r["tool"] == "curl"]), 0, "wget 无 curl")
        eq(len(s.recs(channel="direct", url=s.url)), 0, "wget 默认 无 direct 主站请求")
        eq(len(s.recs(channel="direct", url=LEGAL)), 0, "wget 默认 无 direct 法律页请求")
        eq(any(is_doh(r["url"]) for r in s.recs()), False, "wget 默认 无 DoH 查询")
        eq(any("locate network temporary" in r["hosts"] for r in s.recs()), False, "wget 默认 不改 hosts")
        eq(open(os.path.join(s.state, "hosts")).read(), s.orig, "wget 默认 hosts 保持原样")
        if s.site == "meta":
            s.legal(1)
            eq(len(s.recs(url=LEGAL, channel="local")), 1, "wget 默认 法律页本地一次")
        # wget + -H：显式 opt-in 临时覆盖并恢复 hosts，直连成功
        rc, out, _ = s.run("-H", "-j", env={"YT_FORCE_WGET": "1"}); eq(rc, 0, "wget -H rc"); d = s.js(out, "wget -H")
        if d:
            eq(d["local"]["region"], "SG", "wget -H 本地 SG"); eq(d["direct"]["region"], "SG", "wget -H 直连 SG")
            if s.site == "meta":
                eq(d["direct_meta_legal"]["region"], "US", "wget -H 法律页直连 US")
                eq(d["direct_meta_legal"]["location"], LOC, "wget -H 法律页直连原始 Location")
        eq(open(os.path.join(s.state, "hosts")).read(), s.orig, "wget -H 退出后 hosts 恢复")
        tr = [r for r in s.recs() if r["channel"] in ("local", "direct")]
        eq(len([r for r in tr if r["tool"] == "wget"]), len(tr), "wget -H 全目标走 wget"); eq(len([r for r in tr if r["tool"] == "curl"]), 0, "wget -H 无 curl")
        eq(any(is_doh(r["url"]) for r in s.recs()), True, "wget -H 有 DoH 查询")
        for u, ip in ((IG, "203.0.113.21"), (LEGAL, "203.0.113.22")) if s.site == "meta" else ((YT, "203.0.113.20"),):
            eq([r["hosts"] for r in s.recs(url=u, channel="direct")], [s.orig + f"\n# locate network temporary\n{ip} {urlparse(u).hostname}\n"], "wget -H hosts " + u)
        if s.site == "meta": s.legal(2, 1)
        s.cfg["fail_mode"] = "fail_000"
        rc, out, _ = s.run("-j"); eq(rc, 0, "000 rc"); d = s.js(out, "000")
        if d:
            eq(d["local"]["http_code"], 0, "000 → 0"); eq(d["local"]["status"], "FAILED", "000 FAILED")
            if s.site == "meta": eq(d["local_meta_legal"]["http_code"], 0, "法律页 000 → 0")
        tr = [r for r in s.recs() if r["channel"] in ("local", "direct")]; eq(all(r["status"] == "000" for r in tr) and bool(tr), True, "所有目标 000")
        shutil.rmtree(s.root)
def main():
    scripts = os.environ.get("LOCATE_TEST_SCRIPTS", f"{ROOT}/scripts/google-locate.sh {ROOT}/scripts/meta-locate.sh").split()
    for s in scripts: Case("meta" if os.path.basename(s) == "meta-locate.sh" else "google", s, os.environ.get("LOCATE_TEST_PIPED") == "1").all()
    print(f"\n总计: {P} 通过, {F} 失败"); return 1 if F else 0
if __name__ == "__main__":
    tool = os.path.basename(sys.argv[0])
    sys.exit(dispatch(tool, sys.argv[1:]) if tool in ("curl", "wget", "dig", "nslookup", "getent", "ip") else main())
