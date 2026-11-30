#!/usr/bin/env bash
# M58：把一个 E2E 套件在 CPU 满载下反复跑，专门用来逼出偶发失败——并且**把失败的现场留下来**。
#
#   ./scripts/e2e-soak.sh <套件脚本> [次数=10]
#
#   SOAK_LOAD=0            不加负载（缺省：每个 CPU 核心一个空转进程）
#   SOAK_STOP_ON_FAIL=0    失败后继续跑完（缺省：第一次失败就停）
#   SOAK_KEEP_DIR=<目录>   失败现场放哪里（缺省 .build/soak/<UTC 时间>/）
#
# 为什么需要它：M55–M57 里偶发失败出现过多次，其中两次的现场被临时写的循环命令顺手删掉了。
# 这里的规矩是固定的：
#   - 通过的那一轮什么都不留；
#   - 失败的那一轮：完整输出 + 套件工作目录里的小文件（报告、日志、调用栈；单个 ≤ 5MB）复制到
#     SOAK_KEEP_DIR/run-N/，然后才清理工作目录；
#   - 空转进程由 trap 回收，中断（Ctrl-C / 超时）也不会留下。
# 不接入 e2e-all.sh（耗时与次数成正比）。退出码：0 = 全部通过；1 = 有失败；2 = 用法错误。
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUITE="${1:-}"; RUNS="${2:-10}"
case "$SUITE" in */*) ;; "") echo "usage: $0 <suite-script> [runs]" >&2; exit 2 ;; *) SUITE="$ROOT/scripts/$SUITE" ;; esac
[ -x "$SUITE" ] || { echo "[soak] 套件不存在或不可执行：$SUITE" >&2; exit 2; }
case "$RUNS" in ''|*[!0-9]*) echo "[soak] 次数必须是正整数：$RUNS" >&2; exit 2 ;; esac
[ "$RUNS" -ge 1 ] || { echo "[soak] 次数必须是正整数：$RUNS" >&2; exit 2; }
KEEP="${SOAK_KEEP_DIR:-$ROOT/.build/soak/$(date -u +%Y%m%dT%H%M%SZ)}"
SCRATCH=$(mktemp -d /tmp/dbx-soak.XXXXXX) || exit 2
BURNERS=""
cleanup() {
  for p in $BURNERS; do kill "$p" 2>/dev/null; done
  for p in $BURNERS; do wait "$p" 2>/dev/null; done
  rm -rf "$SCRATCH"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ "${SOAK_LOAD:-1}" != 0 ]; then
  for _ in $(seq 1 "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"); do
    ( while :; do :; done ) 2>/dev/null &
    BURNERS="$BURNERS $!"
  done
  echo "[soak] 负载：$(echo $BURNERS | wc -w | tr -d ' ') 个空转进程"
fi

PASSED=0; FAILED=0
for n in $(seq 1 "$RUNS"); do
  OUT="$SCRATCH/run-$n.out"
  E2E_KEEP=1 "$SUITE" >"$OUT" 2>&1; rc=$?
  WORK=$(LC_ALL=C sed -n 's/.*E2E_KEEP=1.*\(\/tmp\/dbx-[A-Za-z0-9._-]*\).*/\1/p' "$OUT" | tail -1)
  SUMMARY=$(LC_ALL=C grep -aoE 'PASS=[0-9]+ FAIL=[0-9]+( SKIP=[0-9]+)?' "$OUT" | tail -1)
  if [ "$rc" = 0 ]; then
    PASSED=$((PASSED+1))
    printf '[soak] run %-3s ok    %s\n' "$n" "$SUMMARY"
  else
    FAILED=$((FAILED+1))
    DEST="$KEEP/run-$n"; mkdir -p "$DEST"
    cp "$OUT" "$DEST/output.txt"
    if [ -n "$WORK" ] && [ -d "$WORK" ]; then
      # 只留小文件：报告、日志、调用栈。磁盘镜像、App bundle 之类不复制。
      ( cd "$WORK" && find . -type f -size -5120k ! -path './*.app/*' ! -name '*.vhd*' ! -name '*.img' ! -name '*.snap' -print 2>/dev/null \
          | head -400 | while IFS= read -r f; do mkdir -p "$DEST/work/$(dirname "$f")" && cp "$f" "$DEST/work/$f" 2>/dev/null; done )
    fi
    printf '[soak] run %-3s FAIL  %s (exit=%s) → %s\n' "$n" "${SUMMARY:-?}" "$rc" "$DEST"
    LC_ALL=C grep -aE 'FAIL:|FATAL|LEAK' "$OUT" | head -6 | cut -c1-300 | sed 's/^/         /'
  fi
  # 现场已经复制走了（或者这一轮通过了）：工作目录不留。
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"; fi
  [ "$rc" = 0 ] || [ "${SOAK_STOP_ON_FAIL:-1}" = 0 ] || break
done
printf '\n[soak] %s：通过 %d，失败 %d（计划 %d 次）\n' "$(basename "$SUITE")" "$PASSED" "$FAILED" "$RUNS"
[ "$FAILED" -eq 0 ] || { echo "[soak] 失败现场：$KEEP"; exit 1; }
