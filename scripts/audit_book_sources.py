#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""书源 JSON 体检脚本：去重、静态规则检查（JS 语法 / iOS 不支持的接口）、网络可达性探测。

脚本内自动修复：零宽字符清理、解构箭头函数参数补括号；
iOS 引擎已内置常见 Java 依赖 shim（ArrayList/HashMap/MessageDigest/ByteArray 流等，见 SUPPORTED_JAVA_COMPAT），
只依赖这些类的书源会直接判定可用，其余仍缺依赖（zlib/BigInteger/java.net.URL 等）的才剔除。

输出：
  bookSource_audit/cleaned.json  清理后的书源（可直接导入 iOS 阅读 App）
  bookSource_audit/report.json   每条书源的体检明细
  bookSource_audit/report.md     人读报告
用法：python scripts/audit_book_sources.py [source.json]
"""
from __future__ import annotations

import concurrent.futures as futures
import copy
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter, defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _default_input() -> str:
    for base in (ROOT, os.path.dirname(ROOT)):
        candidate = os.path.join(base, "bookSource_202612271322.json")
        if os.path.exists(candidate):
            return candidate
    return os.path.join(ROOT, "bookSource_202612271322.json")


DEFAULT_INPUT = _default_input()
OUT_DIR = os.environ.get("BOOK_SOURCE_AUDIT_OUT") or os.path.join(ROOT, "bookSource_audit")
CACHE_FILE = os.path.join(OUT_DIR, "probe_cache.json")
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
TIMEOUT = 12
MAX_BYTES = 96 * 1024
PROBE_TTL = 24 * 3600

# iOS 规则引擎（JavaScriptRuleEvaluator）已内置的 Java 兼容依赖（javaImporterBootstrap 里的 JDK-lite shim）。
# 这些类/接口不再算缺少依赖，脚本可直接使用。
SUPPORTED_JAVA_COMPAT = [
    "java.lang.String / StringBuilder / Integer / System / Thread.sleep",
    "java.util.ArrayList / HashMap / LinkedHashMap / Arrays / Base64 / UUID",
    "java.security.MessageDigest（MD5/SHA-1/SHA-256/SHA-384/SHA-512）/ SecureRandom",
    "java.io.ByteArrayInputStream / ByteArrayOutputStream",
    "java.nio.ByteBuffer / charset.Charset / StandardCharsets（UTF-8 / ISO-8859-1 / US-ASCII）",
    "java.net.URLEncoder / URLDecoder",
    "javax.crypto.Cipher / Mac / SecretKeySpec / IvParameterSpec",
    "android.util.Base64 / org.jsoup.Jsoup",
]

# 仍无法支持、只能剔除的依赖或能力
UNSUPPORTED = [
    (r"\bjava\.(?:readFile|readTxtFile|writeTxtFile|downloadFile|getFile|getAssetFile|importScript)\b", "文件读写接口（java.readFile/downloadFile 等）"),
    (r"\bjava\.getVerificationCode\b", "验证码识别（需人工弹窗输入）"),
    (r"\bjava\.createAsymmetricCrypto\b", "RSA 等非对称加密（java.createAsymmetricCrypto 未实现）"),
    (r"\bJava\.type\s*\(", "Nashorn Java.type"),
    (r"Packages\.java\.io\.(?:File|FileInputStream|FileOutputStream|FileReader|FileWriter|RandomAccessFile|BufferedReader|InputStreamReader|PrintStream)\b|\bjava\.io\.(?:File|FileInputStream|FileOutputStream|BufferedReader|InputStreamReader)\b", "java.io 文件/字符流（仅支持内存 ByteArray 流）"),
    (r"Packages\.java\.util\.zip\b|\bjava\.util\.zip\.(?:GZIP\w*|Inflater\w*)|GZIPInputStream|GZIPOutputStream|InflaterInputStream|new\s+(?:Packages\.)?java\.util\.zip\.Inflater\b", "java.util.zip 压缩流（未实现）"),
    (r"Packages\.java\.math\.BigInteger\b|\bjava\.math\.BigInteger\b|new\s+BigInteger\b|\bBigInteger\s*\(", "java.math.BigInteger 大数运算（未实现）"),
    (r"Packages\.java\.security\.(?:interfaces|spec)\b|java\.security\.(?:KeyFactory|Signature|KeyPairGenerator|PublicKey|PrivateKey)\b", "java.security 非对称/签名类（未实现）"),
    (r"Packages\.java\.lang\.(?:System|Runtime|ProcessBuilder)\b|\bProcessBuilder\b|\bjava\.lang\.reflect\.", "java.lang 系统/进程/反射类"),
    (r"Packages\.android\.(?!util\.Base64\b)", "Android 专属 API"),
    (r"Packages\.org\.json\b|\borg\.json\.", "org.json"),
    (r"Packages\.com\.|\bcom\.(?:google|alibaba|bytedance|ss|blankj|squareup)\b", "第三方 Java 包"),
    (r"Packages\.java\.net\.(?:URL|HttpURLConnection|Socket)\b|\bjava\.net\.(?:URL|HttpURLConnection|Socket)\b", "java.net 网络类（未实现，可改用 java.ajax）"),
]

JS_EXTRACT_RULES = [
    "searchUrl", "exploreUrl", "loginUrl",
]

ZERO_WIDTH_RE = re.compile(r"[\u200b\u200c\u200d\u2060\ufeff]")
# 解构参数箭头函数必须加括号：.map([title, list] => { ... })
ARROW_DESTRUCTURE_RE = re.compile(r"(\[[^\[\]\r\n]{1,160}\])(\s*)=>")
RULE_GROUPS = ["ruleSearch", "ruleExplore", "ruleBookInfo", "ruleToc", "ruleContent", "ruleReview"]

# 决定书源能否拿到书 / 正文的关键规则
CRITICAL_KEYS = {
    "searchUrl", "ruleSearch.bookList", "ruleSearch.name", "ruleSearch.bookUrl",
    "ruleExplore.bookList", "ruleExplore.bookUrl", "exploreUrl",
    "ruleToc.chapterList", "ruleToc.chapterName", "ruleToc.chapterUrl",
    "ruleContent.content",
}


INNER_RULE_RE = re.compile(r"\{\{[\s\S]*?\}\}")


def mask_inner_rules(code: str) -> str:
    """Legado 执行 JS 前会先求值代码里的 {{...}} 内嵌规则，这里替换成占位符避免误判。"""
    return INNER_RULE_RE.sub("0", code)


def looks_like_js(expr: str) -> bool:
    """{{...}} 在 Legado 里既可能是 JS 表达式，也可能是 JSONPath 或正则，仅挑出像 JS 的检查。"""
    s = expr.strip()
    if not s:
        return False
    if s[0] in "$@#:":
        return False
    if "||$" in s or "$.." in s:
        return False
    return True


def strip_js_code(rule: str) -> list[str]:
    """从 Legado 规则字符串中提取 <js>...</js> 或 @js: 之后的 JS 片段。"""
    out: list[str] = []
    if not isinstance(rule, str) or not rule:
        return out
    if re.search(r"<js>", rule, re.I):
        out = re.findall(r"<js>([\s\S]*?)</js>", rule, re.I)
        # 与安卓 SourceRule 一致：JS 代码在第一个 ## 处截断（之后是 ##正则##替换）
        return [s.split("##", 1)[0] for s in out if s.strip()]
    match = re.search(r"@js:", rule, re.I)
    if match:
        code = rule[match.end():].split("##", 1)[0]
        return [code] if code.strip() else []
    return out


def auto_fix_source(source: dict) -> tuple[dict, list[str]] | None:
    """对可机械修复的脚本问题做修复：去零宽字符、解构箭头函数参数补括号。"""
    fixed = copy.deepcopy(source)
    changed: list[str] = []

    def fix_text(value: str) -> str:
        updated = ZERO_WIDTH_RE.sub("", value)
        updated = ARROW_DESTRUCTURE_RE.sub(r"(\1)\2=>", updated)
        return updated

    for key in ("searchUrl", "exploreUrl", "loginUrl"):
        value = fixed.get(key)
        if isinstance(value, str):
            updated = fix_text(value)
            if updated != value:
                fixed[key] = updated
                changed.append(key)
    for group in RULE_GROUPS:
        rules = fixed.get(group)
        if not isinstance(rules, dict):
            continue
        for field, value in rules.items():
            if isinstance(value, str):
                updated = fix_text(value)
                if updated != value:
                    rules[field] = updated
                    changed.append(f"{group}.{field}")
    return (fixed, changed) if changed else None


def template_scripts(value: str) -> list[str]:
    if not isinstance(value, str) or "{{" not in value:
        return []
    return [m.strip() for m in re.findall(r"\{\{([\s\S]*?)\}\}", value) if m.strip()]


def collect_js(source: dict) -> list[tuple[str, str]]:
    """返回 [(规则字段路径, JS 代码)]。"""
    items: list[tuple[str, str]] = []

    def collect_from(path: str, value: str):
        codes = strip_js_code(value)
        if codes:
            for code in codes:
                # 仍含 {{...}} 内嵌规则的脚本跳过语法检查：Legado 会先求值内嵌规则再执行，
                # 文本替换占位符会破坏引号配对（如 "{{fn('" + a + "')}}"），容易误报。
                if "{{" not in code:
                    items.append((path, code))
            return
        for code in template_scripts(value):
            if looks_like_js(code):
                items.append((path, code))

    def add(path: str, value):
        if not isinstance(value, str) or not value:
            return
        if value.lstrip()[:1] in "[{":
            # exploreUrl 可能是 JSON 数组文本，里面 <js> 内的引号是转义过的，需先解析再检查
            try:
                parsed = json.loads(value)
            except Exception:  # noqa: BLE001
                parsed = None
            urls: list[str] = []
            walk_json_strings(parsed, urls)
            if urls:
                for url_value in urls:
                    collect_from(path, url_value)
                return
        collect_from(path, value)

    for key in JS_EXTRACT_RULES:
        value = source.get(key)
        if isinstance(value, str):
            add(key, value)
    for group in RULE_GROUPS:
        rules = source.get(group)
        if not isinstance(rules, dict):
            continue
        for field, value in rules.items():
            if not isinstance(value, str):
                continue
            add(f"{group}.{field}", value)
    return items


def walk_json_strings(node, out: list[str]):
    """递归收集 exploreUrl JSON 里的 url 字段与嵌套 JSON 字段。"""
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "url" and isinstance(value, str):
                out.append(value)
            else:
                walk_json_strings(value, out)
    elif isinstance(node, list):
        for item in node:
            walk_json_strings(item, out)
    elif isinstance(node, str):
        text = node.strip()
        if text[:1] in "[{" and ("<js>" in text.lower() or "@js:" in text.lower()):
            try:
                walk_json_strings(json.loads(text), out)
            except Exception:  # noqa: BLE001
                out.append(text)


NODE_CHECK = r"""
const chunks = [];
process.stdin.on('data', d => chunks.push(d));
process.stdin.on('end', () => {
  const input = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  const out = input.map(code => {
    try {
      // 允许规则脚本中的顶层 return：用函数体包裹；不声明同名形参，避免 let result 等误报重复声明
      new Function(code);
      return null;
    } catch (e) {
      return String(e && e.message || e);
    }
  });
  process.stdout.write(JSON.stringify(out));
});
"""


def check_js_syntax(snippets: list[tuple[str, str]]) -> dict[int, str | None]:
    if not snippets:
        return {}
    payload = json.dumps([code for _, code in snippets], ensure_ascii=False)
    with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False, encoding="utf-8") as fh:
        fh.write(NODE_CHECK)
        node_path = fh.name
    try:
        proc = subprocess.run(["node", node_path], input=payload.encode("utf-8"),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        if proc.returncode != 0:
            return {i: "node 检查失败" for i in range(len(snippets))}
        results = json.loads(proc.stdout.decode("utf-8"))
        return {i: (results[i] if i < len(results) else None) for i in range(len(snippets))}
    finally:
        try:
            os.unlink(node_path)
        except OSError:
            pass


def normalize_url(url: str) -> str:
    try:
        parsed = urllib.parse.urlsplit(url.strip())
        path = parsed.path.rstrip("/")
        return urllib.parse.urlunsplit((parsed.scheme.lower(), parsed.netloc.lower(), path, "", ""))
    except Exception:
        return url.strip()


def norm_name(name: str) -> str:
    name = re.sub(r"[\U0001F000-\U0001FAFF\u2600-\u27BF\uFE0F\s]+", "", name or "")
    return name.lower()


def render_template(value: str, key: str = "测试", page: int = 1) -> str:
    value = re.sub(r"\{\{\s*(?:key|searchKey)\s*\}\}", urllib.parse.quote(key), value)
    value = re.sub(r"\{\{\s*(?:page|searchPage)\s*\}\}", str(page), value)
    # 其他模板占位符直接吞掉
    value = re.sub(r"\{\{[\s\S]*?\}\}", "", value)
    return value.strip()


def probe_urls_for(source: dict) -> list[str]:
    urls: list[str] = []
    base = source.get("bookSourceUrl") or ""
    if base.strip():
        urls.append(base.strip())
    for key in ("searchUrl", "exploreUrl"):
        value = source.get(key)
        if not isinstance(value, str) or "<js>" in value.lower():
            continue
        if key == "exploreUrl":
            # url,{...} 片段
            for line in value.split("\n"):
                for part in re.findall(r"https?://[^\s,{}\"']+", line):
                    urls.append(part)
        else:
            rendered = render_template(value)
            if rendered.startswith("http"):
                # 去掉 url,{options} 的 options
                urls.append(re.split(r",\s*\{", rendered)[0])
    seen, unique = set(), []
    for url in urls:
        norm = normalize_url(url)
        if norm and norm not in seen:
            seen.add(norm)
            unique.append(url)
    return unique[:4]


def make_ssl_context():
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


SSL_CTX = make_ssl_context()


def fetch(url: str) -> dict:
    """GET 一个小页面，返回状态、耗时与错误。"""
    start = time.time()
    if not url.lower().startswith(("http://", "https://")):
        return {"url": url, "status": 0, "error": "invalid-url", "elapsed": 0, "final": url, "bytes": 0}
    request = urllib.request.Request(url, headers={
        "User-Agent": UA,
        "Accept": "text/html,application/xhtml+xml,application/json,*/*;q=0.8",
        "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        "Accept-Encoding": "identity",
        "Connection": "close",
    })
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT, context=SSL_CTX) as response:
            data = response.read(MAX_BYTES)
            return {
                "url": url, "status": response.status, "final": response.geturl(),
                "elapsed": round(time.time() - start, 2), "bytes": len(data),
                "contentType": response.headers.get("Content-Type", ""),
            }
    except urllib.error.HTTPError as error:
        try:
            data = error.read(4096)
        except Exception:
            data = b""
        return {"url": url, "status": error.code, "final": error.geturl() if hasattr(error, "geturl") else url,
                "elapsed": round(time.time() - start, 2), "bytes": len(data),
                "error": f"HTTP {error.code}"}
    except (socket.timeout, TimeoutError):
        return {"url": url, "status": 0, "error": "timeout", "elapsed": round(time.time() - start, 2), "final": url, "bytes": 0}
    except urllib.error.URLError as error:
        reason = error.reason
        if isinstance(reason, (socket.timeout, TimeoutError)):
            code = "timeout"
        elif isinstance(reason, socket.gaierror):
            code = "dns"
        elif isinstance(reason, ssl.SSLError):
            code = "ssl"
        elif isinstance(reason, ConnectionError) or isinstance(reason, OSError):
            code = "connect"
        else:
            code = str(reason)
        return {"url": url, "status": 0, "error": code, "elapsed": round(time.time() - start, 2), "final": url, "bytes": 0}
    except Exception as error:  # noqa: BLE001
        return {"url": url, "status": 0, "error": type(error).__name__, "elapsed": round(time.time() - start, 2), "final": url, "bytes": 0}


def load_cache() -> dict:
    if os.path.exists(CACHE_FILE):
        try:
            with open(CACHE_FILE, "r", encoding="utf-8") as fh:
                cached = json.load(fh)
            now = time.time()
            return {k: v for k, v in cached.items() if now - v.get("checkedAt", 0) < PROBE_TTL}
        except Exception:
            return {}
    return {}


def main() -> int:
    input_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_INPUT
    os.makedirs(OUT_DIR, exist_ok=True)
    with open(input_path, "r", encoding="utf-8") as fh:
        sources = json.load(fh)
    print(f"读取 {len(sources)} 条书源")

    # ---------- 1. 去重分组 ----------
    by_url: dict[str, list[int]] = defaultdict(list)
    by_name: dict[str, list[int]] = defaultdict(list)
    for index, source in enumerate(sources):
        by_url[normalize_url(source.get("bookSourceUrl", ""))].append(index)
        by_name[(source.get("bookSourceName") or "").strip()].append(index)

    # ---------- 2. 静态检查 ----------
    snippets_per_source = [collect_js(source) for source in sources]
    all_snippets: list[tuple[int, str, str]] = []
    for index, items in enumerate(snippets_per_source):
        for path, code in items:
            all_snippets.append((index, path, code))
    print(f"JS 片段 {len(all_snippets)} 段，开始语法检查…")
    syntax_results = check_js_syntax([(path, code) for _, path, code in all_snippets])

    # ---------- 2.1 尝试自动修复有语法错误的脚本 ----------
    error_indices = {index for pos, (index, _p, _c) in enumerate(all_snippets) if syntax_results.get(pos)}
    auto_fixed: dict[int, list[str]] = {}
    for index in sorted(error_indices):
        attempt = auto_fix_source(sources[index])
        if attempt is None:
            continue
        candidate, changed = attempt
        candidate_snips = collect_js(candidate)
        candidate_results = check_js_syntax(candidate_snips)
        if candidate_snips and all(candidate_results.get(i) is None for i in range(len(candidate_snips))):
            sources[index] = candidate
            snippets_per_source[index] = candidate_snips
            auto_fixed[index] = changed
    if auto_fixed:
        print(f"自动修复脚本并保留 {len(auto_fixed)} 条")
        all_snippets = []
        for index, items in enumerate(snippets_per_source):
            for path, code in items:
                all_snippets.append((index, path, code))
        syntax_results = check_js_syntax([(path, code) for _, path, code in all_snippets])

    static: list[dict] = []
    for index, source in enumerate(sources):
        issues: list[dict] = []
        src_type = int(source.get("bookSourceType") or 0)
        has_search = bool((source.get("searchUrl") or "").strip())
        has_explore = bool((source.get("exploreUrl") or "").strip()) or bool((source.get("ruleExplore") or {}).get("bookList") or (source.get("ruleExplore") or {}).get("bookUrl"))
        toc = source.get("ruleToc") or {}
        content = source.get("ruleContent") or {}
        has_toc = bool((toc.get("chapterList") or "").strip())
        has_content = bool((content.get("content") or "").strip())
        if not has_search and not has_explore:
            issues.append({"level": "error", "code": "no_entry", "message": "既没有搜索规则也没有发现规则，无法找到书"})
        if not has_toc:
            issues.append({"level": "error", "code": "no_toc", "message": "缺少目录规则 chapterList"})
        if not has_content and src_type != 1:
            issues.append({"level": "error", "code": "no_content", "message": "缺少正文规则 content"})
        if src_type == 4:
            # 视频源仅支持直链 / HLS；file://、解析页需剔除
            content_rule = str(content.get("content") or "")
            if "downloadFile" in content_rule or "readFile" in content_rule or "file://" in content_rule:
                issues.append({"level": "error", "code": "video_local_file", "message": "视频正文依赖安卓本地文件（java.readFile/downloadFile + file://），iOS 无法播放"})
            if "dplayer" in content_rule.lower() or "jx." in content_rule.lower() or "解析" in content_rule:
                issues.append({"level": "error", "code": "video_parser_page", "message": "视频正文返回第三方解析页而非视频直链，iOS 无法播放"})
        if src_type == 1 and not has_toc:
            issues.append({"level": "error", "code": "audio_no_toc", "message": "听书源缺少目录规则"})

        syntax_errors: list[str] = []
        unsupported: list[dict] = []
        for pos, (src_index, path, code) in enumerate(all_snippets):
            if src_index != index:
                continue
            error = syntax_results.get(pos)
            if error:
                issue = {"level": "error" if path in CRITICAL_KEYS or path.startswith("searchUrl") else "warning",
                         "code": "js_syntax", "path": path, "message": f"JS 语法错误：{error}"}
                issues.append(issue)
                syntax_errors.append(f"{path}: {error}")
            for pattern, reason in UNSUPPORTED:
                if re.search(pattern, code):
                    critical = path in CRITICAL_KEYS or path.startswith(("searchUrl", "exploreUrl"))
                    issue = {"level": "error" if critical else "warning", "code": "unsupported_js",
                             "path": path, "message": f"使用了 iOS 不支持的接口：{reason}"}
                    if not any(u["message"] == issue["message"] and u.get("path") == path for u in unsupported):
                        unsupported.append(issue)
                        issues.append(issue)
        static.append({
            "index": index, "id": source.get("bookSourceUrl"), "name": source.get("bookSourceName"),
            "type": src_type, "hasSearch": has_search, "hasExplore": has_explore,
            "hasToc": has_toc, "hasContent": has_content,
            "issues": issues, "syntaxErrors": syntax_errors, "unsupported": unsupported,
            "jsCount": len(snippets_per_source[index]),
            "autoFixed": auto_fixed.get(index, []),
        })

    # ---------- 3. 网络探测 ----------
    cache = load_cache()
    targets: dict[str, list[str]] = {}
    for index, source in enumerate(sources):
        for url in probe_urls_for(source):
            targets.setdefault(url, [])
    to_probe = [url for url in targets if url not in cache]
    print(f"待探测 URL {len(to_probe)} 个（缓存命中 {len(targets) - len(to_probe)}）")
    if to_probe:
        done = 0
        with futures.ThreadPoolExecutor(max_workers=24) as pool:
            future_map = {pool.submit(fetch, url): url for url in to_probe}
            for future in futures.as_completed(future_map):
                url = future_map[future]
                try:
                    result = future.result()
                except Exception as error:  # noqa: BLE001
                    result = {"url": url, "status": 0, "error": type(error).__name__, "elapsed": 0, "final": url, "bytes": 0}
                result["checkedAt"] = time.time()
                cache[url] = result
                done += 1
                if done % 50 == 0:
                    print(f"  探测进度 {done}/{len(to_probe)}")
        with open(CACHE_FILE, "w", encoding="utf-8") as fh:
            json.dump(cache, fh, ensure_ascii=False)

    def reachable(result: dict) -> bool:
        status = result.get("status", 0)
        if status and status < 500 and status not in (0,):
            return True
        return bool(result.get("final")) and False

    for index, source in enumerate(sources):
        probes = []
        for url in probe_urls_for(source):
            result = cache.get(url, {"url": url, "status": 0, "error": "missing"})
            probes.append({k: result.get(k) for k in ("url", "status", "error", "elapsed", "final")})
        static[index]["probes"] = probes
        alive = [p for p in probes if p["status"] and p["status"] < 500]
        static[index]["reachable"] = bool(alive)
        if probes and not alive:
            static[index]["issues"].append({"level": "error", "code": "unreachable",
                                             "message": "域名/接口均无法访问：" + "；".join(
                                                 f"{p['url']} → {p['error'] or p['status']}" for p in probes[:2])})

    # ---------- 4. 评分选优 + 判定 ----------
    def score(index: int) -> tuple:
        info = static[index]
        src = sources[index]
        error_count = sum(1 for i in info["issues"] if i["level"] == "error")
        return (
            1 if info["reachable"] else 0,
            1 if not info["unsupported"] else 0,
            1 if info["hasSearch"] else 0,
            1 if info["hasExplore"] else 0,
            1 if info["hasContent"] else 0,
            1 if info["hasToc"] else 0,
            -error_count,
            -len(info["syntaxErrors"]),
            int(src.get("weight") or 0),
            int(src.get("lastUpdateTime") or 0),
            -int(src.get("respondTime") or 0),
        )

    removed_duplicates: set[int] = set()
    duplicate_groups: list[dict] = []
    # 4.1 同 URL 只保留一个
    for key, indices in by_url.items():
        if len(indices) < 2 or not key:
            continue
        keep = max(indices, key=score)
        removed = [i for i in indices if i != keep]
        removed_duplicates.update(removed)
        duplicate_groups.append({"kind": "sameUrl", "key": key, "keep": keep, "removed": removed})
    # 4.2 同名且主机不同：视为重复（保留评分最高的一个）
    for key, indices in by_name.items():
        if len(indices) < 2 or not key:
            continue
        remaining = [i for i in indices if i not in removed_duplicates]
        if len(remaining) < 2:
            continue
        hosts = {urllib.parse.urlsplit(sources[i].get("bookSourceUrl", "")).netloc.lower() for i in remaining}
        if len(hosts) < 2:
            continue
        keep = max(remaining, key=score)
        removed = [i for i in remaining if i != keep]
        removed_duplicates.update(removed)
        duplicate_groups.append({"kind": "sameName", "key": key, "keep": keep, "removed": removed})

    verdicts: list[dict] = []
    kept: list[int] = []
    for index, info in enumerate(static):
        errors = [i for i in info["issues"] if i["level"] == "error"]
        warnings = [i for i in info["issues"] if i["level"] == "warning"]
        codes = {i["code"] for i in errors}
        if index in removed_duplicates:
            verdict = "重复剔除"
        elif "unreachable" in codes:
            verdict = "剔除-无法访问"
        elif codes & {"video_local_file", "video_parser_page"}:
            verdict = "剔除-视频能力不支持"
        elif "no_entry" in codes or "no_toc" in codes or "no_content" in codes:
            verdict = "剔除-规则缺失"
        elif "js_syntax" in codes or "unsupported_js" in codes:
            verdict = "剔除-脚本不兼容"
        elif info["autoFixed"]:
            verdict = "可用（已自动修复脚本）"
        else:
            verdict = "可用"
        if verdict.startswith("可用"):
            kept.append(index)
        verdicts.append({
            "index": index, "name": info["name"], "url": info["id"], "type": info["type"],
            "verdict": verdict, "errors": errors, "warnings": warnings,
            "probes": info["probes"], "autoFixed": info["autoFixed"],
        })

    cleaned = [sources[i] for i in kept]
    with open(os.path.join(OUT_DIR, "cleaned.json"), "w", encoding="utf-8") as fh:
        json.dump(cleaned, fh, ensure_ascii=False, indent=2)
    with open(os.path.join(OUT_DIR, "report.json"), "w", encoding="utf-8") as fh:
        json.dump({"total": len(sources), "kept": len(kept), "verdicts": verdicts,
                   "duplicates": duplicate_groups}, fh, ensure_ascii=False, indent=2)

    # ---------- 5. 报告 ----------
    verdict_counter = Counter(v["verdict"] for v in verdicts)
    reason_counter = Counter()
    for v in verdicts:
        for e in v["errors"]:
            reason_counter[e["code"] + "：" + e["message"]] += 1
    lines = ["# 书源体检报告", "",
             f"- 输入文件：`{os.path.basename(input_path)}`（{len(sources)} 条）",
             f"- 保留可用：**{len(kept)}** 条，输出 `bookSource_audit/cleaned.json`", "",
             "## 判定统计", ""]
    for verdict, count in verdict_counter.most_common():
        lines.append(f"- {verdict}：{count} 条")
    lines += ["", "## 引擎已内置兼容的 Java 依赖（使用这些类的书源不再判为缺依赖）", ""]
    for item in SUPPORTED_JAVA_COMPAT:
        lines.append(f"- {item}")
    lines += ["", "## 主要问题分布", ""]
    for reason, count in reason_counter.most_common(30):
        lines.append(f"- {count} 条 · {reason}")
    lines += ["", "## 脚本有问题但已自动修复并保留", ""]
    fixed_verdicts = [v for v in verdicts if v.get("autoFixed")]
    if not fixed_verdicts:
        lines.append("- 无")
    for v in fixed_verdicts:
        lines.append(f"- {v['name']} · {v['url']} — 修复字段：{'、'.join(v['autoFixed'])}（零宽字符清理 / 解构箭头函数参数补括号）")
    type_labels = {1: "听书", 2: "漫画", 4: "视频"}
    lines += ["", "## 视频/漫画/听书类书源保留情况", ""]
    for src_type, label in type_labels.items():
        group = [v for v in verdicts if v["type"] == src_type]
        types_kept = [v for v in group if v["verdict"].startswith("可用")]
        lines.append(f"### {label}（共 {len(group)} 条，保留 {len(types_kept)} 条）")
        for v in group:
            lines.append(f"- [{v['verdict']}] {v['name']} · {v['url']}")
        lines.append("")
    lines += ["## 重复书源处理", ""]
    for group in duplicate_groups:
        keep = sources[group["keep"]]
        removed_names = "、".join(f"{sources[i].get('bookSourceName')}({sources[i].get('bookSourceUrl')})" for i in group["removed"])
        lines.append(f"- 保留 `{keep.get('bookSourceName')}`（{keep.get('bookSourceUrl')}），剔除：{removed_names}")
    lines += ["", "## 被剔除书源明细", ""]
    for v in verdicts:
        if v["verdict"].startswith("可用"):
            continue
        reason = "；".join(e["message"] for e in v["errors"][:2])
        line = f"- [{v['verdict']}] {v['name']} · {v['url']} — {reason}" if reason else f"- [{v['verdict']}] {v['name']} · {v['url']}"
        lines.append(line)
    lines += ["", "## 保留书源中仍有告警的（可用但有非致命问题）", ""]
    for v in verdicts:
        if not v["verdict"].startswith("可用") or not v["warnings"]:
            continue
        lines.append(f"- {v['name']} · {v['url']} — " + "；".join(w["message"] for w in v["warnings"][:3]))
    with open(os.path.join(OUT_DIR, "report.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    print(f"完成：可用 {len(kept)} / {len(sources)}，输出目录 {OUT_DIR}")
    for verdict, count in verdict_counter.most_common():
        print(f"  {verdict}: {count}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
