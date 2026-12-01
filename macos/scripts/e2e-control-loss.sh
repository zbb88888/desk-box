#!/usr/bin/env bash
# M46：guest 的控制进程死掉之后，宿主的表现（真机，5 台 VM，依次）。
#
# 新 guest 上不可信程序已经杀不掉控制进程（M42），所以用一套**带测试用故障注入**的 guest 夹具
#（-DDBX_TEST_FAULTS，见 scripts/lib/patched-guest.sh 的 faults 变体）按需制造这件事：
#   /workspace/.dbx-test-die-idle → 主循环下一轮退出；/workspace/.dbx-test-die-exec → exec 等待期间退出。
#
#   N1  对照：正式资产（默认 manifest）**没有**这个开关——不上报 testFaults，触发文件不起作用
#   L1  空闲时死亡：不发任何后续请求，ps 在 2s 内显示 failed 并带原因
#   L2  之后的 exec / stats / ws-sync / 打开终端：立刻失败，原因是 DBX-GUEST-CONTROL-LOST
#   L3  restart：重建出一台可用的新沙箱（旧的被移除）
#   L4  exec 在途时死亡：那条 exec 在 3s 内以 DBX-GUEST-CONTROL-LOST 失败（不是等到超时 + 5s）
#   L5  排在它后面的 exec 同样立刻失败，不会被发给一个已经不存在的控制进程然后等到超时
#   L6  终端会话进行中死亡：轮询立刻报错（此前会一直返回「还在运行、没有输出」）
#   L7  failed 的沙箱都能 rm；daemon 与新建的沙箱不受影响
#
# 没有交叉编译器 / 网络（构建夹具需要）时整个套件 SKIP（计入「环境缺失」）。
# 资源纪律：scripts/lib/e2e-common.sh；夹具建在本次运行的临时目录（或 e2e-all 的共享缓存）里。
set -u
. "$(dirname "$0")/lib/e2e-common.sh"
e2e_init cl
e2e_build_sign
cd "$E2E_ROOT"
STOCK_MANIFEST="$MANIFEST"
export E2E_PATCHED_GUEST_DIR="${E2E_PATCHED_GUEST_DIR:-$E2E_WORK/patched-guest}"
. "$E2E_ROOT/scripts/lib/patched-guest.sh"
patched_guest_prepare cl faults          # 不可用时在这里打印 SKIP 结果并退出（harness 照常清理）
FAULT_MANIFEST="$PATCHED_MANIFEST"
PTY="python3 $E2E_ROOT/scripts/lib/pty_client.py"

e2e_start_daemon || die "daemon 未就绪"
run_sandbox() { # <manifest> → 设置 ID
  ID=$("$BIN" run --daemon-sock "$SOCK" "$1" --memory-mib 1024 --cpus 1 --allow-unsigned-manifest 2>"$E2E_WORK/run.err" | sid_of)
  [ -n "$ID" ] || die "run 失败：$(cat "$E2E_WORK/run.err")"
}
O="$E2E_WORK/out"; E="$E2E_WORK/err"
x() { # <超时> <命令>
  local t0; t0=$(now_ms)
  "$BIN" exec --daemon-sock "$SOCK" "$ID" --timeout "$1" -- /bin/sh -c "$2" >"$O" 2>"$E" && RC=0 || RC=$?
  MS=$(( $(now_ms) - t0 ))
}
state_of() { "$BIN" ps --daemon-sock "$SOCK" 2>/dev/null | awk -F'\t' -v id="$1" '$1==id {print $2}'; }
detail_of() { "$BIN" ps --daemon-sock "$SOCK" 2>/dev/null | awk -F'\t' -v id="$1" '$1==id {print $6}'; }
stat_field() { "$BIN" stats --daemon-sock "$SOCK" "$ID" --json 2>/dev/null | python3 -c "import json,sys;print(json.load(sys.stdin).get('$1'))" 2>/dev/null; }
wait_failed() { # <id> <最多毫秒> → 0 = 变成 failed；WAITED_MS 是等了多久
  local t0; t0=$(now_ms)
  while [ "$(state_of "$1")" != failed ]; do
    WAITED_MS=$(( $(now_ms) - t0 )); [ "$WAITED_MS" -lt "$2" ] || return 1
    sleep 0.1
  done
  WAITED_MS=$(( $(now_ms) - t0 ))
}

# ---------- N1：正式资产没有这个开关 ----------
run_sandbox "$STOCK_MANIFEST"
[ "$(stat_field testFaults)" = None ] && pass "N1 正式资产不上报 testFaults" || fail "N1 正式资产上报了 testFaults=$(stat_field testFaults)"
x 8 'touch /workspace/.dbx-test-die-idle /workspace/.dbx-test-die-exec; sleep 1.5; echo unaffected'
[ "$RC" = 0 ] && [ "$(cat "$O")" = unaffected ] && pass "N1 正式资产上触发文件不起作用：exec 照常完成" || fail "N1 rc=$RC out=[$(cat "$O")] err=[$(cat "$E")]"
sleep 1
x 5 'ls /workspace/.dbx-test-die-idle /workspace/.dbx-test-die-exec | wc -l'
[ "$RC" = 0 ] && [ "$(tr -d ' ' < "$O")" = 2 ] && [ "$(state_of "$ID")" = running ] \
  && pass "N1 两个触发文件原样留着，沙箱仍是 running" || fail "N1 rc=$RC out=[$(cat "$O")] state=$(state_of "$ID")"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1

# ---------- L1 / L2 / L3：空闲时死亡 ----------
run_sandbox "$FAULT_MANIFEST"
[ "$(stat_field testFaults)" = True ] && pass "对照：这台沙箱跑在带故障注入的夹具上（testFaults=true）" || die "夹具没有故障注入开关（testFaults=$(stat_field testFaults)）"
x 8 'touch /workspace/.dbx-test-die-idle; echo armed'
[ "$RC" = 0 ] && [ "$(cat "$O")" = armed ] && pass "L1 对照：触发故障的那条 exec 自己正常返回" || fail "L1 arm rc=$RC err=[$(cat "$E")]"
wait_failed "$ID" 2000 && pass "L1 控制进程退出后 ${WAITED_MS}ms，ps 显示 failed（期间没有发任何请求）" || fail "L1 2s 后 ps 仍显示 $(state_of "$ID")"
detail_of "$ID" | grep -q 'DBX-GUEST-CONTROL-LOST' && pass "L1 ps 带上了原因（$(detail_of "$ID" | cut -c1-50)）" || fail "L1 ps 没有原因：[$(detail_of "$ID")]"
grep -q "lost its guest control plane" "$DAEMON_LOG" && pass "L1 daemon 日志里有记录" || fail "L1 daemon 日志里没有记录"

x 8 'echo should-not-run'
[ "$RC" != 0 ] && [ "$MS" -lt 1500 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$E" && pass "L2 exec：${MS}ms 内失败，原因 DBX-GUEST-CONTROL-LOST" || fail "L2 exec rc=$RC ${MS}ms err=[$(head -c 200 "$E")]"
t0=$(now_ms); "$BIN" stats --daemon-sock "$SOCK" "$ID" >"$O" 2>"$E" && RC=0 || RC=$?
# stats 是「软失败」：请求本身成功，采样为空，原因放在 statsError 里（界面的资源面板靠它显示）。
[ "$RC" = 0 ] && [ $(( $(now_ms) - t0 )) -lt 1500 ] && grep -q '^statsError=.*DBX-GUEST-CONTROL-LOST' "$O" && grep -q '^cpuUsageUsec=null$' "$O" \
  && pass "L2 stats：立刻返回，没有采样，statsError 给出同样的原因" || fail "L2 stats rc=$RC out=[$(tr '\n' '|' < "$O" | head -c 300)]"
mkdir -p "$E2E_WORK/ws"; echo x > "$E2E_WORK/ws/f.txt"
t0=$(now_ms); "$BIN" ws-sync --daemon-sock "$SOCK" "$ID" "$E2E_WORK/ws" >"$O" 2>&1 && RC=0 || RC=$?
[ "$RC" != 0 ] && [ $(( $(now_ms) - t0 )) -lt 1500 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$O" && pass "L2 ws-sync：立刻失败，同样的原因" || fail "L2 ws-sync rc=$RC [$(head -c 200 "$O")]"
t0=$(now_ms); RES=$($PTY "$SOCK" open "$ID" 2>&1)
case "$RES" in FAIL*DBX-GUEST-CONTROL-LOST*) [ $(( $(now_ms) - t0 )) -lt 1500 ] && pass "L2 打开终端：立刻失败，同样的原因" || fail "L2 ptyOpen 等了 $(( $(now_ms) - t0 ))ms" ;; *) fail "L2 ptyOpen：$(printf '%s' "$RES" | head -c 200)" ;; esac

OLD=$ID
NEW=$("$BIN" restart --daemon-sock "$SOCK" "$OLD" 2>"$E2E_WORK/restart.err" | sed -n 's/^restarted -> //p')
[ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && [ "$(state_of "$NEW")" = running ] && [ -z "$(state_of "$OLD")" ] \
  && pass "L3 restart：failed 的沙箱被移除，重建出一台 running 的新沙箱" || fail "L3 new=$NEW old-state=$(state_of "$OLD") $(head -c 200 "$E2E_WORK/restart.err")"
ID=${NEW:-$OLD}
x 8 'echo rebuilt-ok; ls /workspace/.dbx-test-die-idle 2>/dev/null | wc -l'
[ "$RC" = 0 ] && [ "$(sed -n 1p "$O")" = rebuilt-ok ] && [ "$(sed -n 2p "$O" | tr -d ' ')" = 0 ] \
  && pass "L3 新沙箱正常工作，而且是全新的（没有带着旧沙箱的 /workspace）" || fail "L3 rc=$RC out=[$(tr '\n' '|' < "$O")] err=[$(cat "$E")]"

# ---------- L4 / L5：exec 在途时死亡 ----------
# （接着用 L3 重建出来的那台）
( "$BIN" exec --daemon-sock "$SOCK" "$ID" --timeout 30 -- /bin/sh -c 'echo queued-ran' >"$E2E_WORK/q.out" 2>"$E2E_WORK/q.err"; echo $? >"$E2E_WORK/q.rc" ) &
sleep 0.05
# 上面那条先到先跑完；下面这条在途时让控制进程退出。
x 30 'echo started; touch /workspace/.dbx-test-die-exec; sleep 20; echo never'
[ "$RC" != 0 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$E" && pass "L4 exec 在途时控制进程退出：那条 exec 以 DBX-GUEST-CONTROL-LOST 失败" || fail "L4 rc=$RC err=[$(head -c 200 "$E")]"
[ "$MS" -lt 3000 ] && pass "L4 在 ${MS}ms 内失败（命令超时 30s；此前要等到超时 + 5s）" || fail "L4 用时 ${MS}ms"
[ "$(state_of "$ID")" = failed ] && pass "L4 沙箱随即显示 failed" || fail "L4 state=$(state_of "$ID")"
# L5：再排两条进去——它们不应该被发给已经不存在的控制进程然后各等 30s。
t0=$(now_ms)
"$BIN" exec --daemon-sock "$SOCK" "$ID" --timeout 30 -- /bin/echo a >/dev/null 2>"$E2E_WORK/l5a.err" && A=0 || A=$?
"$BIN" exec --daemon-sock "$SOCK" "$ID" --timeout 30 -- /bin/echo b >/dev/null 2>"$E2E_WORK/l5b.err" && B=0 || B=$?
[ "$A" != 0 ] && [ "$B" != 0 ] && [ $(( $(now_ms) - t0 )) -lt 2000 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$E2E_WORK/l5a.err" "$E2E_WORK/l5b.err" \
  && pass "L5 之后的两条 exec 合计 $(( $(now_ms) - t0 ))ms 内失败并说明原因" || fail "L5 a=$A b=$B $(( $(now_ms) - t0 ))ms"
for _ in $(seq 1 50); do [ -s "$E2E_WORK/q.rc" ] && break; sleep 0.1; done
[ "$(cat "$E2E_WORK/q.rc" 2>/dev/null)" = 0 ] && [ "$(cat "$E2E_WORK/q.out")" = queued-ran ] && pass "L5 对照：故障之前排队的那条 exec 正常完成（不是所有请求都被误伤）" || fail "L5 之前的 exec rc=$(cat "$E2E_WORK/q.rc" 2>/dev/null)"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1 && pass "L7 exec 中途失去控制面的沙箱可以 rm" || fail "L7 rm 失败"

# ---------- L6：终端会话进行中死亡 ----------
run_sandbox "$FAULT_MANIFEST"
SESS=$($PTY "$SOCK" spawn "$ID" 'echo pty-ready; sleep 1; touch /workspace/.dbx-test-die-idle')
case "$SESS" in FAIL*|"") fail "L6 终端打不开：$SESS" ;; esac
python3 - "$SOCK" "$SESS" >"$E2E_WORK/l6.out" 2>&1 <<'PY'
import json, socket, sys, time
def req(d):
    s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(30)
    s.sendall((json.dumps(d) + "\n").encode()); b = b""
    while not b.endswith(b"\n"):
        c = s.recv(65536)
        if not c: break
        b += c
    return json.loads(b.decode() or "{}")
t0 = time.time(); saw_ready = False
while time.time() - t0 < 15:
    r = req({"kind": "ptyPoll", "ptySessionId": sys.argv[2], "waitMillis": 500})
    if r.get("outputHex") and b"pty-ready" in bytes.fromhex(r["outputHex"]): saw_ready = True
    if not r.get("ok"):
        print("ready=%s failed-after=%.1f code=%s" % (saw_ready, time.time() - t0, "DBX-GUEST-CONTROL-LOST" if "DBX-GUEST-CONTROL-LOST" in (r.get("error") or "") else (r.get("error") or "")[:80]))
        break
else:
    print("ready=%s never-failed" % saw_ready)
PY
grep -q '^ready=True failed-after=.* code=DBX-GUEST-CONTROL-LOST$' "$E2E_WORK/l6.out" \
  && pass "L6 终端会话进行中控制进程退出：轮询报错并说明原因（$(cat "$E2E_WORK/l6.out")）" || fail "L6 $(cat "$E2E_WORK/l6.out")"
FAILED_AFTER=$(sed -n 's/.*failed-after=\([0-9.]*\).*/\1/p' "$E2E_WORK/l6.out")
python3 -c "import sys; sys.exit(0 if float('${FAILED_AFTER:-99}') < 5 else 1)" && pass "L6 没有一直轮询下去（${FAILED_AFTER}s 内报错；终端里的命令先睡了 1s）" || fail "L6 用时 ${FAILED_AFTER:-?}s"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1 && pass "L7 终端中途失去控制面的沙箱可以 rm" || fail "L7 rm 失败"

# ---------- L7：daemon 不受影响 ----------
run_sandbox "$FAULT_MANIFEST"
x 8 'echo fresh-ok'
[ "$RC" = 0 ] && [ "$(cat "$O")" = fresh-ok ] && pass "L7 daemon 不受影响：之后新建的沙箱正常工作" || fail "L7 新沙箱 rc=$RC err=[$(cat "$E")]"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1
[ "$("$BIN" ps --daemon-sock "$SOCK" 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && pass "L7 没有遗留沙箱" || fail "L7 遗留：$("$BIN" ps --daemon-sock "$SOCK" 2>&1 | head -3)"

# ---------- L8（M58）：应答与连接关闭同时到达 ----------
# guest 发出应答后立刻退出。等待循环是「看应答 → 看连接」两步；两步之间两者一起到的话，此前会把
# 这条已经收到应答的请求报成 DBX-GUEST-CONTROL-LOST。正常情况下这个间隔极短（机器满载时才偶尔撞上），
# 这里用 DBX_TEST_WAITER_GAP_MS 把它拉长到 400ms，让它必然发生。
MAIN_SOCK="$SOCK"; SOCK="$E2E_WORK/d2.sock"
DBX_TEST_WAITER_GAP_MS=400 e2e_start_daemon "$SOCK" "$E2E_WORK/daemon2.log" || die "第二个 daemon 未就绪"
run_sandbox "$FAULT_MANIFEST"
x 8 'touch /workspace/.dbx-test-die-idle; echo armed'
[ "$RC" = 0 ] && [ "$(cat "$O")" = armed ] && pass "L8 guest 应答后立刻退出：已收到的应答照常交给调用方（exit 0，输出完整）" \
  || fail "L8 应答被丢弃：rc=$RC out=[$(cat "$O")] err=[$(head -c 200 "$E")]"
wait_failed "$ID" 3000 && pass "L8 之后这台沙箱照常被标为 failed（${WAITED_MS}ms）" || fail "L8 沙箱状态 $(state_of "$ID")"
x 8 'echo should-not-run'
[ "$RC" != 0 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$E" && pass "L8 下一条请求仍然以 DBX-GUEST-CONTROL-LOST 失败（没有因此漏报）" || fail "L8 下一条 rc=$RC err=[$(head -c 200 "$E")]"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1
"$BIN" shutdown --daemon-sock "$SOCK" >/dev/null 2>&1

# ---------- L9（M64）：resume 之后 guest 不重新握手 ----------
# VM 状态恢复成功、VM 在跑，但 guest 一直不重连（夹具：/workspace/.dbx-test-no-reconnect）。
# 此前沙箱永远停在 resuming：快照已用掉、没有控制连接、界面上只剩一个含义不明的状态。
# 握手等待压到 12 秒（缺省 90；首次引导本身要 5 秒左右，不能压得更低）。
SOCK="$E2E_WORK/d3.sock"
DBX_BOOT_TIMEOUT_SECONDS=12 e2e_start_daemon "$SOCK" "$E2E_WORK/daemon3.log" || die "第三个 daemon 未就绪"
run_sandbox "$FAULT_MANIFEST"
x 8 'touch /workspace/.dbx-test-no-reconnect; echo armed'
[ "$RC" = 0 ] && [ "$(cat "$O")" = armed ] && pass "L9 对照：故障已布置（guest 在控制通道断开后不再重连）" || fail "L9 arm rc=$RC err=[$(cat "$E")]"
if "$BIN" suspend --daemon-sock "$SOCK" "$ID" >"$E2E_WORK/l9-suspend.out" 2>&1; then
  pass "L9 suspend 成功"
  t0=$(now_ms)
  "$BIN" resume --daemon-sock "$SOCK" "$ID" >"$E2E_WORK/l9-resume.out" 2>&1 && RRC=0 || RRC=$?
  L9_MS=$(( $(now_ms) - t0 ))
  if grep -q 'DBX-RESUME-HOST-LOCKED' "$E2E_WORK/l9-resume.out"; then
    [ "$(state_of "$ID")" = suspended ] && pass "L9 宿主锁屏：resume 被系统拒绝，沙箱仍为 suspended" || fail "L9 锁屏下状态 $(state_of "$ID")"
    skip_locked "L9 resume 在 0ms 后以 DBX-RESUME-NO-HANDSHAKE 失败（说明了 VM 已恢复、guest 没有重新握手）"
    skip_locked "L9 报错保留了握手停在哪一步（resuming/notConnected）"
    skip_locked "L9 daemon 日志逐行记下了超时那一刻 console 的结尾"
    skip_locked "L9 沙箱被标为 failed（不再停在 resuming）"
    skip_locked "L9 ps 带上了原因"
    skip_locked "L9 之后的请求 0ms 内以 DBX-GUEST-CONTROL-LOST 失败"
    skip_locked "L9 再次 resume 被拒绝"
    skip_locked "L9 restart 重建出一台可用的新沙箱"
  else
    [ "$RRC" != 0 ] && grep -q 'DBX-RESUME-NO-HANDSHAKE' "$E2E_WORK/l9-resume.out" && [ "$L9_MS" -lt 20000 ] \
      && pass "L9 resume 在 ${L9_MS}ms 后以 DBX-RESUME-NO-HANDSHAKE 失败（说明了 VM 已恢复、guest 没有重新握手）" || fail "L9 resume rc=$RRC ${L9_MS}ms：$(head -c 300 "$E2E_WORK/l9-resume.out")"
    grep -q 'last status: resuming/notConnected' "$E2E_WORK/l9-resume.out" && pass "L9 报错保留了握手停在哪一步（resuming/notConnected）" || fail "L9 没有握手状态：$(head -c 300 "$E2E_WORK/l9-resume.out")"
    # M75：resume 之后 guest 打到 console 的内容到不了宿主（已知缺陷，见 m75 文档 §6）——所以这里看不到 guest 在 resume 之后
    # 打的 "TEST FAULT — not reconnecting"。能核对的是：超时那一刻 console 的结尾确实被逐行记进了 daemon 日志。
    N_CON=$(grep -c 'boot-timeout sandbox=.* console| ' "$E2E_WORK/daemon3.log" || true)
    [ "${N_CON:-0}" -ge 3 ] && pass "L9 daemon 日志逐行记下了超时那一刻 console 的结尾（$N_CON 行）" || fail "L9 daemon 日志没有 console 结尾：$N_CON 行"
    grep -q 'console| .*TEST FAULT — not reconnecting' "$E2E_WORK/daemon3.log" \
      || printf '[%s] KNOWN-DEFECT：resume 之后 guest 的 console 输出没有到达宿主（console 结尾仍停在 resume 之前的最后一行）\n' "$E2E_TAG"
    [ "$(state_of "$ID")" = failed ] && pass "L9 沙箱被标为 failed（不再停在 resuming）" || fail "L9 沙箱状态 $(state_of "$ID")"
    detail_of "$ID" | grep -q 'did not re-handshake after resume' && pass "L9 ps 带上了原因（$(detail_of "$ID" | cut -c1-70)）" || fail "L9 ps 没有原因：[$(detail_of "$ID")]"
    x 8 'echo should-not-run'
    [ "$RC" != 0 ] && [ "$MS" -lt 1500 ] && grep -q 'DBX-GUEST-CONTROL-LOST' "$E" && pass "L9 之后的请求 ${MS}ms 内以 DBX-GUEST-CONTROL-LOST 失败" || fail "L9 exec rc=$RC ${MS}ms err=[$(head -c 200 "$E")]"
    "$BIN" resume --daemon-sock "$SOCK" "$ID" >"$E2E_WORK/l9-resume2.out" 2>&1 && fail "L9 failed 的沙箱竟然又 resume 成功了" || pass "L9 再次 resume 被拒绝（$(head -c 80 "$E2E_WORK/l9-resume2.out" | tr '\n' ' ')…）"
    NEW=$("$BIN" restart --daemon-sock "$SOCK" "$ID" 2>"$E2E_WORK/l9-restart.err" | sed -n 's/.*-> \([A-F0-9-]\{36\}\).*/\1/p' | head -1)
    if [ -n "$NEW" ] && [ "$NEW" != "$ID" ]; then
      ID="$NEW"; x 8 'echo rebuilt-ok'
      [ "$RC" = 0 ] && [ "$(cat "$O")" = rebuilt-ok ] && pass "L9 restart 重建出一台可用的新沙箱" || fail "L9 重建后的 exec rc=$RC err=[$(cat "$E")]"
    else
      fail "L9 restart 失败：$(head -c 200 "$E2E_WORK/l9-restart.err")"
    fi
  fi
else
  fail "L9 suspend 失败：$(head -c 300 "$E2E_WORK/l9-suspend.out")"
fi
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1
[ "$("$BIN" ps --daemon-sock "$SOCK" 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && pass "L9 没有遗留沙箱" || fail "L9 遗留：$("$BIN" ps --daemon-sock "$SOCK" 2>&1 | head -3)"
"$BIN" shutdown --daemon-sock "$SOCK" >/dev/null 2>&1

# ---------- L10（M75）：不停发帧的 guest 不能把 daemon 的内存撑大 ----------
# 威胁模型里 guest 不可信。夹具扮演一个被攻破的 guest：一口气发 300000 条终端输出事件（每条 512 字节，
# 没有任何客户端在取），再发 200 个 broker 请求。此前宿主把它们全部留在内存里 / 全部并发执行。
SOCK="$E2E_WORK/d4.sock"
e2e_start_daemon "$SOCK" "$E2E_WORK/daemon4.log" || die "第四个 daemon 未就绪"
FLOOD_DAEMON=$DAEMON_PID
rss_mb() { echo $(( $(ps -o rss= -p "$1" 2>/dev/null | tr -d ' ' || echo 0) / 1024 )); }
run_sandbox "$FAULT_MANIFEST"
x 8 'echo warm'
RSS_BEFORE=$(rss_mb "$FLOOD_DAEMON")
x 8 'touch /workspace/.dbx-test-flood-pty; echo armed'
[ "$RC" = 0 ] && [ "$(cat "$O")" = armed ] && pass "L10 对照：终端事件洪水已布置" || fail "L10 arm rc=$RC err=[$(cat "$E")]"
# guest 是单线程的：洪水发完之前不会处理下一条请求。这条 exec 返回 = 洪水已经发完。
x 120 'echo after-flood'
[ "$RC" = 0 ] && [ "$(cat "$O")" = after-flood ] && pass "L10 洪水之后沙箱照常应答（洪水用了 ${MS}ms）" || fail "L10 洪水之后 rc=$RC ${MS}ms err=[$(head -c 200 "$E")]"
grep -q 'is sending 终端事件 faster' "$E2E_WORK/daemon4.log" \
  && pass "L10 对照：guest 确实发出了洪水（宿主记录了「发得比取得快，旧的被丢弃」）" || fail "L10 没有洪水的痕迹：$(tail -2 "$E2E_WORK/daemon4.log" | cut -c1-160)"
RSS_AFTER=$(rss_mb "$FLOOD_DAEMON")
GROWTH=$(( RSS_AFTER - RSS_BEFORE ))
# 300000 条 × 约 1KiB（十六进制编码的 512 字节）≈ 300MiB，另加同样多的审计记录——没有上限的话。
[ "$GROWTH" -lt 100 ] && pass "L10 daemon 的内存只涨了 ${GROWTH}MiB（${RSS_BEFORE} → ${RSS_AFTER}MiB；没有上限时约 300MiB 以上）" \
  || fail "L10 daemon 的内存涨了 ${GROWTH}MiB（${RSS_BEFORE} → ${RSS_AFTER}MiB）"
[ "$(grep -c 'is sending 终端事件 faster' "$E2E_WORK/daemon4.log")" = 1 ] && pass "L10 宿主日志只记了一行（没有每帧一行）" || fail "L10 洪水日志 $(grep -c 'is sending' "$E2E_WORK/daemon4.log") 行"
PTY_AFTER=$(python3 "$E2E_ROOT/scripts/lib/pty_client.py" "$SOCK" roundtrip "$ID" "after-flood-pty" 2>&1)
[ "$PTY_AFTER" = OK ] && pass "L10 洪水之后终端照常可用（积压的垃圾事件不影响新会话）" || fail "L10 洪水之后终端：$PTY_AFTER"
# broker 洪水：200 个请求，宿主每台沙箱最多 4 个在途。
x 8 'touch /workspace/.dbx-test-flood-broker; echo armed'
x 60 'echo after-broker-flood'
[ "$RC" = 0 ] && [ "$(cat "$O")" = after-broker-flood ] && pass "L10 broker 请求洪水之后沙箱照常应答" || fail "L10 broker 洪水之后 rc=$RC err=[$(head -c 200 "$E")]"
sleep 1
grep -q 'is sending broker 请求 faster' "$E2E_WORK/daemon4.log" && [ "$(state_of "$ID")" = running ] \
  && pass "L10 超出并发上限的 broker 请求被拒绝（宿主有记录），沙箱仍是 running" || fail "L10 broker 洪水：state=$(state_of "$ID") log=$(grep -c 'is sending' "$E2E_WORK/daemon4.log")"
kill -0 "$FLOOD_DAEMON" 2>/dev/null && pass "L10 daemon 仍在运行" || fail "L10 daemon 不在了"
"$BIN" rm --daemon-sock "$SOCK" "$ID" --force >/dev/null 2>&1
"$BIN" shutdown --daemon-sock "$SOCK" >/dev/null 2>&1
SOCK="$MAIN_SOCK"
e2e_finish
