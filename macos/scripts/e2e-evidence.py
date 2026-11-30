#!/usr/bin/env python3
"""M36：e2e 证据的生成、汇总与校验。

  e2e-evidence.py build <audit-dir> <out.json>     由 e2e-all.sh 调用：把一次运行的原始记录组装成证据文件
  e2e-evidence.py summarize <evidence.json>        按安全不变量汇总（人读）
  e2e-evidence.py summarize --markdown <evidence.json>
  e2e-evidence.py check <evidence.json>            退出码：0 = 可作为发布证据；3 = 无失败但不完整；1 = 有失败 / 无效
  e2e-evidence.py debt [--markdown] <evidence-dir> [<repo-root>]
                                                   M65：最新证据里没有被验证的断言，上一次被验证是哪个 commit

证据文件记录的是「这一次、在这台机器、这个 commit 上跑出来的结果」。它不替代
docs/security/security-verification-matrix.md 里「已验证」所要求的其它条件（独立评估、双平台等），
只回答一个问题：自动化真机套件对每个不变量给出了什么结果，以及有哪些断言**没有被验证**。
"""
import json
import sys

SCHEMA = "deskbox-e2e-evidence/v1"
INVARIANTS = ["INV-%02d" % i for i in range(1, 11)]

# 状态的严重程度：越靠后越糟。一个不变量的状态取它所有相关套件里最糟的那个。
ORDER = ["pass", "incomplete", "fail"]


def suite_status(suite):
    """单个套件的状态。"""
    if suite["exitCode"] != 0 or suite.get("fail", 0) > 0:
        return "fail"
    if suite.get("lockSkipped") or env_skipped(suite):
        return "incomplete"
    return "pass"


def env_skipped(suite):
    """因环境缺失（缺工具、没网络、缺资产……）而没有验证的断言。

    M44：此前只有锁屏的跳过会让结果「不完整」——少了交叉编译器时，guest 侧修复的全部验证整套跳过，
    结论却仍是「完整通过」。现在任何没有标成「不适用」的跳过都算。
    记录的 SKIP 数多于有明细的条数时，差额按「未说明原因的跳过」计入（宁可多报）。
    """
    listed = list(suite.get("envSkipped", []))
    accounted = len(listed) + len(suite.get("lockSkipped", [])) + len(suite.get("notApplicable", []))
    # 旧证据文件没有 envSkipped / notApplicable 字段：不对它们追溯（否则历史文件的结论会变）。
    if "envSkipped" in suite or "notApplicable" in suite:
        extra = suite.get("skip", 0) - accounted
        if extra > 0:
            listed.append("%d 项跳过没有说明原因" % extra)
    return listed


def invariant_summary(evidence):
    """{INV-xx: {"status": pass|incomplete|fail|not-covered, "suites": [...], "unverified": [...]}}"""
    out = {}
    for inv in INVARIANTS:
        related = [s for s in evidence["suites"] if inv in s.get("invariants", [])]
        if not related:
            out[inv] = {"status": "not-covered", "suites": [], "unverified": []}
            continue
        worst = max((suite_status(s) for s in related), key=ORDER.index)
        unverified = ["%s: %s" % (s["name"], text) for s in related for text in s.get("lockSkipped", [])]
        unverified += ["%s: [环境] %s" % (s["name"], text) for s in related for text in env_skipped(s)]
        out[inv] = {"status": worst, "suites": [s["name"] for s in related], "unverified": unverified}
    return out


def verdict(evidence):
    """整次运行的结论。

    failed      有套件失败，或卫生审计发现残留 / 用户状态被改动
    incomplete  没有失败，但有断言没有被验证（宿主锁屏，或环境缺失）
    complete    全部通过；跳过的只有明确标为「不适用」的条目
    """
    if any(suite_status(s) == "fail" for s in evidence["suites"]):
        return "failed"
    if any(v != "clean" for v in evidence.get("hygiene", {}).values()):
        return "failed"
    if any(s.get("lockSkipped") or env_skipped(s) for s in evidence["suites"]):
        return "incomplete"
    return "complete"


def release_blockers(evidence):
    """这份证据为什么**不能**当作发布证据（空列表 = 可以）。"""
    reasons = []
    v = verdict(evidence)
    if v == "failed":
        reasons.append("有套件失败或卫生审计不干净")
    if v == "incomplete":
        n = sum(len(s.get("lockSkipped", [])) for s in evidence["suites"])
        if n:
            reasons.append("%d 项断言因宿主锁屏未验证" % n)
        m = sum(len(env_skipped(s)) for s in evidence["suites"])
        if m:
            reasons.append("%d 项断言因环境缺失未验证" % m)
    if evidence.get("commitDirty"):
        reasons.append("工作区有未提交的改动（%d 个文件）：证据无法对应到一个确定的 commit" % evidence.get("dirtyFiles", 0))
    if evidence.get("partial"):
        reasons.append("只运行了部分套件")
    if not evidence["suites"]:
        reasons.append("没有任何套件结果")
    return reasons


def validate(evidence):
    """结构校验；返回问题列表。"""
    problems = []
    if evidence.get("schema") != SCHEMA:
        problems.append("schema 不是 %s" % SCHEMA)
    for key in ("generatedAtUtc", "commit", "host", "suites", "hygiene"):
        if key not in evidence:
            problems.append("缺少字段 %s" % key)
    for s in evidence.get("suites", []):
        for key in ("name", "script", "exitCode", "invariants"):
            if key not in s:
                problems.append("套件 %s 缺少字段 %s" % (s.get("name", "?"), key))
        for inv in s.get("invariants", []):
            if inv not in INVARIANTS:
                problems.append("套件 %s 引用了未知不变量 %s" % (s.get("name", "?"), inv))
    # 记录下来的结论必须与由明细重新计算出来的一致（防止手改结论）。
    if "verdict" in evidence and not problems and evidence["verdict"] != verdict(evidence):
        problems.append("记录的 verdict=%s 与明细不符（应为 %s）" % (evidence["verdict"], verdict(evidence)))
    return problems


# ---------------------------------------------------------------- build

def read_lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return [line.rstrip("\n") for line in f if line.strip()]
    except FileNotFoundError:
        return []


def normalize_label(text):
    """把一条断言的标签规范化成可以跨运行比较的形式：去掉括号里的补充说明、把数字和十六进制串抹平。

    例：「L1 控制进程退出后 132ms，ps 显示 failed（期间没有发任何请求）」→「L# 控制进程退出后 #ms，ps 显示 failed」
    """
    import re
    for opener in ("（", "("):
        index = text.find(opener)
        if index > 0:
            text = text[:index]
    text = re.sub(r"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", "<id>", text)
    text = re.sub(r"\b[0-9a-f]{12,}\b", "<hex>", text)
    text = re.sub(r"[0-9]+", "#", text)
    return " ".join(text.split())[:160]


def silently_unexecuted(latest, reference):
    """M66：`reference`（上一份完整证据）里通过、`latest` 里既没有通过也没有出现在任何跳过记录里的断言。

    两份证据都要有 `passed` 字段（M66 起才有）；任何一份没有，这个套件就无从比较，不出现在结果里。
    跳过记录的文字通常是概括性的（一条跳过对应好几条断言），这里只用「标签规范化后完全相同」来抵消。
    """
    result = {}
    for suite in latest["suites"]:
        old = next((s for s in reference["suites"] if s["name"] == suite["name"]), None)
        if old is None or "passed" not in old or "passed" not in suite:
            continue
        accounted = set(suite["passed"])
        for key in ("lockSkipped", "envSkipped", "notApplicable", "failures"):
            accounted.update(normalize_label(x) for x in suite.get(key, []))
        missing = [label for label in old["passed"] if label not in accounted]
        if missing:
            result[suite["name"]] = missing
    return result


def build(audit_dir, out_path):
    meta = {}
    for line in read_lines(audit_dir + "/meta.tsv"):
        key, _, value = line.partition("\t")
        meta[key] = value
    suites = []
    for line in read_lines(audit_dir + "/suites.tsv"):
        name, script, invs, rc, p, f, sk, secs = line.split("\t")
        suites.append({
            "name": name, "script": script,
            "invariants": [x for x in invs.split(",") if x],
            "exitCode": int(rc), "pass": int(p), "fail": int(f), "skip": int(sk), "seconds": int(secs),
            "lockSkipped": read_lines("%s/%s.locked" % (audit_dir, name)),
            "envSkipped": read_lines("%s/%s.envskip" % (audit_dir, name)),
            "failures": read_lines("%s/%s.failures" % (audit_dir, name)),
            "passed": sorted(set(normalize_label(x) for x in read_lines("%s/%s.passed" % (audit_dir, name)))),
            "notApplicable": read_lines("%s/%s.na" % (audit_dir, name)),
        })
    hygiene = {}
    for line in read_lines(audit_dir + "/hygiene.tsv"):
        key, _, value = line.partition("\t")
        hygiene[key] = value
    evidence = {
        "schema": SCHEMA,
        "generatedAtUtc": meta.get("generatedAtUtc", ""),
        "commit": meta.get("commit", "unknown"),
        "commitDirty": meta.get("commitDirty") == "true",
        "dirtyFiles": int(meta.get("dirtyFiles", "0") or 0),
        "partial": meta.get("partial") == "true",
        "host": {k: meta.get(k, "") for k in ("osVersion", "osBuild", "model", "arch")},
        "hostSessionLocked": {"atStart": meta.get("lockedAtStart") == "true", "atEnd": meta.get("lockedAtEnd") == "true"},
        "binarySha256": meta.get("binarySha256", ""),
        "guestManifestSha256": meta.get("guestManifestSha256", ""),
        "entrypoint": "macos/scripts/e2e-all.sh",
        "suites": suites,
        "hygiene": hygiene,
    }
    evidence["verdict"] = verdict(evidence)
    evidence["invariants"] = invariant_summary(evidence)
    evidence["releaseBlockers"] = release_blockers(evidence)
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(evidence, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.write("\n")
    return evidence


# ---------------------------------------------------------------- summarize

LABEL = {"pass": "通过", "incomplete": "不完整", "fail": "失败", "not-covered": "未覆盖"}


def summarize(evidence, markdown=False):
    summary = invariant_summary(evidence)
    lines = []
    head = "commit %s%s · %s · macOS %s (%s) %s" % (
        evidence["commit"], "（工作区有未提交改动）" if evidence.get("commitDirty") else "",
        evidence["generatedAtUtc"], evidence["host"].get("osVersion", "?"),
        evidence["host"].get("osBuild", "?"), evidence["host"].get("model", "?"))
    if markdown:
        lines.append("证据：%s" % head)
        lines.append("")
        lines.append("| 不变量 | e2e 结果 | 相关套件 | 未验证的断言 |")
        lines.append("| --- | --- | --- | --- |")
        for inv in INVARIANTS:
            item = summary[inv]
            lines.append("| %s | %s | %s | %s |" % (
                inv, LABEL[item["status"]], "、".join(item["suites"]) or "—",
                "<br>".join(item["unverified"]) or "—"))
    else:
        lines.append(head)
        for inv in INVARIANTS:
            item = summary[inv]
            lines.append("%-7s %-6s %s" % (inv, LABEL[item["status"]], ", ".join(item["suites"]) or "-"))
            for text in item["unverified"]:
                lines.append("          未验证: %s" % text)
    lines.append("")
    lines.append("整体结论：%s" % {"complete": "完整通过", "incomplete": "无失败但不完整", "failed": "失败"}[verdict(evidence)])
    blockers = release_blockers(evidence)
    if blockers:
        lines.append("不能作为发布证据：" + "；".join(blockers))
    else:
        lines.append("可作为发布证据（自动化真机套件部分）。")
    return "\n".join(lines)


# ---------------------------------------------------------------- debt

def _script_text_at(repo, commit, script, cache):
    """某个 commit 上套件脚本的全文；取不到（commit 不存在 / 脚本那时还没有）返回 None。"""
    import subprocess
    key = (commit, script)
    if key not in cache:
        try:
            out = subprocess.run(["git", "-C", repo, "show", "%s:macos/scripts/%s" % (commit, script)],
                                 capture_output=True, timeout=20)
            cache[key] = out.stdout.decode("utf-8", "replace") if out.returncode == 0 else None
        except Exception:
            cache[key] = None
    return cache[key]


def _source_commits_since(repo, commit, cache):
    """从那个 commit 到 HEAD，改动过产品代码（Sources / GUI / guest 源码）的提交数；取不到返回 None。"""
    import subprocess
    key = ("since", commit)
    if key not in cache:
        try:
            out = subprocess.run(["git", "-C", repo, "rev-list", "--count", "%s..HEAD" % commit, "--",
                                  "macos/Sources", "macos/gui", "macos/scripts/guest-bootstrap.c"],
                                 capture_output=True, timeout=20)
            cache[key] = int(out.stdout.decode().strip()) if out.returncode == 0 else None
        except Exception:
            cache[key] = None
    return cache[key]


def debt(evidence_dir, repo):
    """M65：最新一份证据里**没有被验证**的每一条断言，上一次被验证是什么时候。

    「被验证」的判据（保守）：某一份更早的证据里，这个套件没有失败、没有任何跳过，**并且**那个 commit 上的
    套件脚本里已经有这条断言的文字。后一条是必须的：断言是后来才加的话，早先「套件完整通过」并不说明它被验证过。
    脚本里的断言文字带变量展开时字面匹配不上，会被算作「没有证据」——宁可多报欠账。
    """
    import glob
    import os
    evidences = []
    for path in glob.glob(os.path.join(evidence_dir, "e2e-*.json")):
        try:
            with open(path, encoding="utf-8") as f:
                item = json.load(f)
            if item.get("schema") == SCHEMA and not item.get("partial"):
                item["_file"] = os.path.basename(path)
                evidences.append(item)
        except (OSError, ValueError):
            continue
    evidences.sort(key=lambda e: e.get("generatedAtUtc", ""))
    if not evidences:
        return {"latest": None, "rows": [], "incompleteStreak": 0, "lastComplete": None}
    latest, earlier = evidences[-1], evidences[:-1]
    streak = 0
    for item in reversed(evidences):
        if verdict(item) == "complete":
            break
        streak += 1
    last_complete = next((e for e in reversed(evidences) if verdict(e) == "complete"), None)
    cache, rows = {}, []
    for suite in latest["suites"]:
        for text in list(suite.get("lockSkipped", [])) + list(env_skipped(suite)):
            verified, skipped_runs = None, 1
            for item in reversed(earlier):
                old = next((s for s in item["suites"] if s["name"] == suite["name"]), None)
                if old is None:
                    continue
                if suite_status(old) == "pass":
                    script = _script_text_at(repo, item["commit"], old.get("script", suite["script"]), cache)
                    if script is not None and text in script:
                        verified = item
                        break
                else:
                    skipped_runs += 1
            rows.append({"suite": suite["name"], "assertion": text,
                         "sourceCommitsSince": _source_commits_since(repo, verified["commit"], cache) if verified else None,
                         "lastVerifiedCommit": verified["commit"] if verified else None,
                         "lastVerifiedAtUtc": verified["generatedAtUtc"] if verified else None,
                         "unverifiedRuns": skipped_runs})
    return {"latest": {"commit": latest["commit"], "generatedAtUtc": latest["generatedAtUtc"], "file": latest["_file"]},
            "rows": rows, "incompleteStreak": streak,
            "silent": silently_unexecuted(latest, last_complete) if last_complete is not None and last_complete is not latest else {},
            "silentComparable": last_complete is not None and any("passed" in s for s in last_complete["suites"])
                                and any("passed" in s for s in latest["suites"]),
            "lastComplete": {"commit": last_complete["commit"], "generatedAtUtc": last_complete["generatedAtUtc"]} if last_complete else None}


def render_debt(result, markdown=False):
    if result["latest"] is None:
        return "没有证据文件。"
    rows = result["rows"]
    never = [r for r in rows if r["lastVerifiedCommit"] is None]
    lines = []
    head = "最新证据 %s（commit %s）：%d 条断言没有被验证" % (
        result["latest"]["generatedAtUtc"], result["latest"]["commit"], len(rows))
    if rows:
        head += "，其中 %d 条**没有任何一次被验证的记录**" % len(never) if markdown else "，其中 %d 条没有任何一次被验证的记录" % len(never)
    lines.append(head + "。")
    if result["incompleteStreak"] > 0:
        last = result["lastComplete"]
        lines.append("已连续 %d 份证据不完整；上一份完整通过的证据：%s。" % (
            result["incompleteStreak"], "commit %s（%s）" % (last["commit"], last["generatedAtUtc"]) if last else "没有"))
    silent = result.get("silent", {})
    if silent:
        total = sum(len(v) for v in silent.values())
        lines.append("另有 %d 条断言在上一份完整证据里通过、这一次**既没有通过也没有被记为跳过**（没有执行到）：" % total)
        for name in sorted(silent):
            shown = silent[name][:6]
            lines.append("  - %s（%d 条）：%s%s" % (name, len(silent[name]), "；".join(shown), " …" if len(silent[name]) > len(shown) else ""))
    elif result["incompleteStreak"] > 0 and not result.get("silentComparable"):
        lines.append("（无法逐条对比「没有执行到的断言」：上一份完整证据是 M66 之前生成的，没有记录通过了哪些断言。）")
    if not rows:
        return "\n".join(lines)
    lines.append("")
    if markdown:
        lines.append("| 没有被验证的断言 | 套件 | 上一次被验证 | 此后改动产品代码的提交 | 连续未验证的运行 |")
        lines.append("| --- | --- | --- | --- | --- |")
    for r in sorted(rows, key=lambda r: (r["lastVerifiedCommit"] is not None, r["lastVerifiedAtUtc"] or "", r["suite"])):
        when = "commit %s（%s）" % (r["lastVerifiedCommit"], r["lastVerifiedAtUtc"][:10]) if r["lastVerifiedCommit"] else ("**从未**" if markdown else "从未")
        if markdown:
            since = "—" if r["sourceCommitsSince"] is None else str(r["sourceCommitsSince"])
            lines.append("| %s | %s | %s | %s | %d |" % (r["assertion"].replace("|", "\\|"), r["suite"], when, since, r["unverifiedRuns"]))
        else:
            since = "" if r["sourceCommitsSince"] is None else "（此后 %d 个改动产品代码的提交）" % r["sourceCommitsSince"]
            lines.append("  %-18s %-28s %s%s" % (r["suite"], when, r["assertion"], since))
    return "\n".join(lines)


def main(argv):
    if len(argv) >= 3 and argv[1] == "debt":
        args = [a for a in argv[2:] if a != "--markdown"]
        import os
        repo = args[1] if len(args) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
        print(render_debt(debt(args[0], repo), markdown="--markdown" in argv))
        return 0
    if len(argv) >= 4 and argv[1] == "build":
        build(argv[2], argv[3])
        return 0
    if len(argv) >= 3 and argv[1] in ("summarize", "check"):
        markdown = "--markdown" in argv
        path = [a for a in argv[2:] if not a.startswith("--")][0]
        with open(path, encoding="utf-8") as f:
            evidence = json.load(f)
        problems = validate(evidence)
        if problems:
            print("证据文件无效：" + "；".join(problems), file=sys.stderr)
            return 1
        if argv[1] == "summarize":
            print(summarize(evidence, markdown))
            return 0
        blockers = release_blockers(evidence)
        for b in blockers:
            print(b, file=sys.stderr)
        if verdict(evidence) == "failed":
            return 1
        return 3 if blockers else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
