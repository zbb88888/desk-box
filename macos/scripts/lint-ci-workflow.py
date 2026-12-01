#!/usr/bin/env python3
"""M74：检查 CI 工作流里「失败了也不会让步骤失败」的写法。

GitHub Actions 缺省用 `bash -e` 跑 `run:`，**不带 pipefail**：`cmd | tee log`、`cmd | tail -5` 的退出码是
管道最后一个命令的。M6 到 M73 之间，单元测试那一步就是这样写的——测试失败，CI 照样是绿的。

规则：一个 `run:` 块里，凡是把命令的输出接到管道里（`|`，不含 `||`）的行，要么这个块在它之前已经
`set -o pipefail`，要么这一行是白名单里「管道左边失败也无所谓 / 本来就是在取文本」的形式
（赋值里的命令替换、`echo … |`、`printf … |`、`cat … |`、`sed … |`、`grep … |`、`shasum … |`、`docker … | …` 不在白名单）。

用法：lint-ci-workflow.py <workflow.yml>…      退出码 0 = 没有问题；1 = 有问题（逐条打印）。
"""
import re
import sys

# 管道左边是这些命令时，它的失败不代表「被测的东西失败了」。
HARMLESS_LEFT = re.compile(r"^\s*(echo|printf|cat|sed|awk|grep|shasum|xxd|cmp|diff|ls|head|tail|tr|cut|sort|date|git log)\b")


def run_blocks(lines):
    """产出 (起始行号, [块内的行])。只处理 `run: |` 的多行块与单行 `run: cmd`。"""
    i = 0
    while i < len(lines):
        line = lines[i]
        match = re.match(r"^(\s*)(- )?run:\s*(.*)$", line)
        if not match:
            i += 1
            continue
        indent = len(match.group(1)) + (2 if match.group(2) else 0)
        rest = match.group(3).strip()
        if rest and not rest.startswith("|") and not rest.startswith(">"):
            yield i + 1, [rest]
            i += 1
            continue
        block = []
        start = i + 2
        i += 1
        while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > indent):
            block.append(lines[i])
            i += 1
        yield start, block


def strip_quotes_and_substitutions(text):
    """去掉引号里的内容与 $(…)——它们里面的 `|` 不是这一行的管道。"""
    text = re.sub(r"'[^']*'", "''", text)
    text = re.sub(r'"(?:[^"\\]|\\.)*"', '""', text)
    depth, out = 0, []
    i = 0
    while i < len(text):
        if text.startswith("$(", i):
            depth += 1
            i += 2
            continue
        if depth and text[i] == "(":
            depth += 1
        elif depth and text[i] == ")":
            depth -= 1
            i += 1
            continue
        if not depth:
            out.append(text[i])
        i += 1
    return "".join(out)


def problems(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().split("\n")
    found = []
    for start, block in run_blocks(lines):
        pipefail = False
        in_heredoc = None
        for offset, raw in enumerate(block):
            stripped = raw.strip()
            if in_heredoc:
                if stripped == in_heredoc:
                    in_heredoc = None
                continue
            if not stripped or stripped.startswith("#"):
                continue
            if re.search(r"\bset\s+-[a-zA-Z]*o\s+pipefail\b|\bset\s+-o\s+pipefail\b|set\s+-euo\s+pipefail", stripped):
                pipefail = True
            code = strip_quotes_and_substitutions(stripped.split(" #")[0])
            heredoc = re.search(r"<<-?\s*['\"]?([A-Za-z_]+)['\"]?", stripped)
            has_pipe = re.search(r"(?<!\|)\|(?!\|)", code) is not None
            if has_pipe and not pipefail and not HARMLESS_LEFT.match(code):
                found.append("%s:%d: 管道没有 pipefail——左边的命令失败不会让这一步失败：%s" % (path, start + offset, stripped[:110]))
            if heredoc:
                in_heredoc = heredoc.group(1)
    return found


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    total = []
    for path in argv[1:]:
        total.extend(problems(path))
    for line in total:
        print(line)
    if not total:
        print("ci-workflow lint: ok (%d 个文件)" % (len(argv) - 1))
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
