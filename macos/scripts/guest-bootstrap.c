#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <poll.h>
#include <pty.h>
#include <sched.h>
#include <signal.h>
#ifdef __linux__
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <stddef.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#endif
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#ifdef __linux__
#include <linux/vm_sockets.h>
#endif
#include <sodium.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* M37：workspace 接收端版本，经 stats 应答上报给宿主（旧 guest 没有这个字段）。
 *   1 = 历史行为：按路径 open，跟随符号链接，不截断；
 *   2 = 逐级 O_NOFOLLOW、仅普通单链接文件、首块截断（ws_open_beneath）。 */
#define DBX_WS_RECEIVER_VERSION 2
/* M39：exec 输出的处理方式。1 = 历史行为（子进程退出后才读管道；输出超过管道容量会卡到超时；
 * stdout 静默截到 1023 字节）；2 = 边等边读、截断有标记、可按块流式回传（请求带 "streamOutput":true 时）。 */
#define DBX_EXEC_OUTPUT_VERSION 2
/* M41：exec 取消。0（旧 guest 不上报）= 不支持；1 = exec 期间读取控制通道：收到 execCancel（帧类型 27，
 * requestID 与在途 exec 相同）或控制通道断开时，立刻杀掉进程组并应答。 */
#define DBX_EXEC_CANCEL_VERSION 1
/* M42：broker 入口。1（旧 guest 不上报）= 只有主循环受理，exec 期间不受理；对端提前关闭时 bootstrap 会被
 * SIGPIPE 杀掉。2 = exec 期间同样受理；忽略 SIGPIPE；空闲的客户端连接有接收超时。 */
/* 3（M43）= 请求方的连接保持到拉取结束，应答带真实结果（"OK <status> <bytes>" / "ERR <原因>"）；
 * 此前是受理即答 "OK"，失败时 guest 里只留下一个空文件。 */
#define DBX_BROKER_VERSION 4

/* M46：exec / pty 的子进程不再继承 bootstrap 的文件描述符（见 close_fds_from）。旧 guest 不上报。 */
#define DBX_CHILD_FDS_VERSION 1

/* M46：**仅用于测试**的故障注入。只有用 -DDBX_TEST_FAULTS 编译的测试夹具才有（见
 * scripts/build-patched-guest.sh 的 PATCHED_GUEST_CFLAGS）；正式构建不定义它，下面的代码不存在。
 * 用途：让「guest 的控制进程死掉」这件事可以按需发生——新 guest 上不可信程序已经做不到这一点
 *（M42 修掉了），而宿主对它的处理（M43 / M45）需要一个常驻的回归测试。
 *   /workspace/.dbx-test-die-idle  存在 → 主循环下一轮退出（没有请求在途时死亡）
 *   /workspace/.dbx-test-die-exec  存在 → exec 的等待循环里退出（请求在途时死亡）
 *   /workspace/.dbx-test-no-reconnect 存在 → 控制通道断开后不再重连（M64：resume 之后 guest 不重新握手）
 * 夹具经 stats 上报 "testFaults":true，测试据此确认自己跑在夹具上，也据此确认正式资产**没有**这个开关。 */
#ifdef DBX_TEST_FAULTS
static void dbx_test_fault(const char *trigger) {
    if (access(trigger, F_OK) != 0) return;
    (void)unlink(trigger);
    const char *msg = "Desk Box bootstrap: TEST FAULT — exiting on request\n";
    (void)write(STDOUT_FILENO, msg, strlen(msg));
    _exit(137);
}
/* M64：控制通道断开之后调用。触发文件存在就永远不重连（进程活着，只是不再握手）。 */
static void dbx_test_fault_no_reconnect(void) {
    if (access("/workspace/.dbx-test-no-reconnect", F_OK) != 0) return;
    const char *msg = "Desk Box bootstrap: TEST FAULT — not reconnecting\n";
    (void)write(STDOUT_FILENO, msg, strlen(msg));
    fsync(STDOUT_FILENO);
    for (;;) pause();
}
#define DBX_TEST_FAULTS_JSON ",\"testFaults\":true"
#else
#define dbx_test_fault(trigger) ((void)0)
#define dbx_test_fault_no_reconnect() ((void)0)
#define DBX_TEST_FAULTS_JSON ""
#endif

static uint16_t be16(uint16_t x) { return (uint16_t)((x >> 8) | (x << 8)); }
static uint32_t be32(uint32_t x) { return __builtin_bswap32(x); }
static uint64_t be64(uint64_t x) { return __builtin_bswap64(x); }

static const char *arg(const char *cmd, const char *key) {
    // Each caller keeps its own static slot; a single shared value buffer makes
    // later parameters overwrite earlier identity fields.
    enum { SLOT_COUNT = 8, SLOT_SIZE = 256 };
    static char slots[SLOT_COUNT][SLOT_SIZE];
    static int next_slot;
    char *value = slots[next_slot++ % SLOT_COUNT];
    const char *p = strstr(cmd, key);
    if (!p) return NULL;
    p += strlen(key);
    size_t n = strcspn(p, " \n\r\t");
    if (n >= SLOT_SIZE) return NULL;
    memcpy(value, p, n); value[n] = 0;
    return value;
}

/** Escape a byte buffer into a JSON string literal (without the quotes). */
static size_t json_escape(const char *in, size_t in_len, char *out, size_t out_cap) {
    size_t o = 0;
    for (size_t i = 0; i < in_len && o + 8 < out_cap; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') { out[o++] = '\\'; out[o++] = (char)c; }
        else if (c == '\n') { out[o++] = '\\'; out[o++] = 'n'; }
        else if (c == '\r') { out[o++] = '\\'; out[o++] = 'r'; }
        else if (c == '\t') { out[o++] = '\\'; out[o++] = 't'; }
        else if (c < 0x20) { o += (size_t)snprintf(out + o, out_cap - o, "\\u%04x", c); }
        else { out[o++] = (char)c; }
    }
    out[o] = 0;
    return o;
}

/**
 * Minimal argv extraction from a ControlRequest JSON payload. Only reads the
 * `argv` array of simple JSON strings; anything unusual yields an error so
 * callers can respond failed instead of guessing.
 * Returns argument count >= 0, or < 0 on parse failure.
 */
static int parse_argv(const char *json, char **argv, int max_argv, char *storage, size_t storage_cap) {
    const char *key = strstr(json, "\"argv\"");
    if (!key) return -1;
    const char *open = strchr(key, '[');
    if (!open) return -1;
    /* quote-aware 扫描：只接受不在字符串 内部的 ']' */
    const char *close = NULL;
    int in_quote = 0;
    for (const char *q = open; *q; q++) {
        if (*q == '\\' && q[1]) { q++; continue; }
        if (*q == '"') { in_quote = !in_quote; continue; }
        if (*q == ']' && !in_quote) { close = q; break; }
    }
    if (!close) return -1;

    int argc = 0;
    size_t used = 0;
    const char *p = open + 1;
    while (p < close && argc < max_argv - 1) {
        while (p < close && (*p == ' ' || *p == ',' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
        if (p >= close || *p != '"') break;
        p++;
        char *dst = storage + used;
        size_t len = 0;
        while (p < close && *p != '"' && len + 1 < storage_cap - used) {
            if (*p == '\\' && p + 1 < close) p++;
            *dst = *p; dst++; len++; p++;
        }
        if (p >= close || *p != '"') return -2;
        p++; // consume closing quote; whitespace skip covers the comma next
        *dst = 0;
        used += len + 1;
        argv[argc++] = storage + used - len - 1;
    }
    if (argc == 0) return -3;
    argv[argc] = NULL;
    return argc;
}

enum { EXEC_MAX_OUTPUT = 1024 };

/** Best-effort integer extraction for `"timeoutSeconds":N` from request JSON. */
static int parse_timeout_seconds(const char *json) {
    const char *key = strstr(json, "\"timeoutSeconds\"");
    if (!key) return 10;
    const char *p = strchr(key, ':');
    if (!p) return 10;
    p++;
    while (*p == ' ') p++;
    int value = 0;
    while (*p >= '0' && *p <= '9') { value = value * 10 + (*p - '0'); p++; }
    if (value <= 0 || value > 3600) return 10;
    return value;
}

/**
 * Apply the exec child hardening contract used by the M1-3 guest agent:
 * - no_new_privs so exec can't regain rights;
 * - tight rlimits (CPU seconds, resident memory, processes, fds, output size);
 * - drop supplementary groups + setuid/setgid to the nobody uid/gid (65534);
 * - environment whitelist: PATH and HOME only;
 * - cwd is forced to a workspace root that the runtime mounts read-write;
 * Symbol returns 0 in the child when all steps succeeded; on host/test
 * builds there is no privilege boundary to establish (best effort).
 */
/* -------------------------------------------------------------------------
 * M18：内核级纵深。Landlock（路径面白名单）+ seccomp-bpf（危险 syscall → EPERM）。
 * 两者都是 fail-closed：内核不支持时返回负值，调用方 _exit(126)，不做静默降级。
 * 详见 docs/design/m18-guest-kernel-hardening.md。
 * ------------------------------------------------------------------------- */
#ifdef __linux__

/* Landlock uapi（不依赖 linux/landlock.h，避免 musl headers 版本差异）。 */
#define DBX_LL_CREATE_RULESET_VERSION 1
#define DBX_LL_RULE_PATH_BENEATH 1

extern long syscall(long, ...);

struct dbx_ll_ruleset_attr {
    uint64_t handled_access_fs;
};
struct dbx_ll_path_beneath_attr {
    uint64_t allowed_access;
    int32_t parent_fd;
} __attribute__((packed));

#define LL_FS_EXECUTE (1ULL << 0)
#define LL_FS_WRITE_FILE (1ULL << 1)
#define LL_FS_READ_FILE (1ULL << 2)
#define LL_FS_READ_DIR (1ULL << 3)
#define LL_FS_REMOVE_DIR (1ULL << 4)
#define LL_FS_REMOVE_FILE (1ULL << 5)
#define LL_FS_MAKE_CHAR (1ULL << 6)
#define LL_FS_MAKE_DIR (1ULL << 7)
#define LL_FS_MAKE_REG (1ULL << 8)
#define LL_FS_MAKE_SOCK (1ULL << 9)
#define LL_FS_MAKE_FIFO (1ULL << 10)
#define LL_FS_MAKE_BLOCK (1ULL << 11)
#define LL_FS_MAKE_SYM (1ULL << 12)
#define LL_FS_REFER (1ULL << 13) /* ABI >= 2 */
#define LL_FS_TRUNCATE (1ULL << 14) /* ABI >= 3 */

#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#define __NR_landlock_add_rule 445
#define __NR_landlock_restrict_self 446
#endif

static int dbx_landlock_add_rule(int ruleset_fd, const char *path, uint64_t access) {
    int fd = open(path, O_PATH | O_CLOEXEC);
    if (fd < 0) return -1;
    struct dbx_ll_path_beneath_attr rule;
    rule.allowed_access = access;
    rule.parent_fd = fd;
    long rc = syscall(__NR_landlock_add_rule, ruleset_fd, DBX_LL_RULE_PATH_BENEATH, &rule, 0);
    close(fd);
    return rc == 0 ? 0 : -1;
}

/** 返回 0 成功；负值分别代表不同失败点（fail-closed）。 */
static int dbx_landlock_apply(void) {
    long abi = syscall(__NR_landlock_create_ruleset, NULL, 0, DBX_LL_CREATE_RULESET_VERSION);
    if (abi < 1) return -1;

    const uint64_t write_bits = LL_FS_WRITE_FILE | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE |
                                LL_FS_MAKE_DIR | LL_FS_MAKE_REG | LL_FS_MAKE_SOCK |
                                LL_FS_MAKE_FIFO | LL_FS_MAKE_BLOCK | LL_FS_MAKE_CHAR |
                                LL_FS_MAKE_SYM;
    uint64_t handled = LL_FS_EXECUTE | LL_FS_READ_FILE | LL_FS_READ_DIR | write_bits;
    if (abi >= 2) handled |= LL_FS_REFER;
    if (abi >= 3) handled |= LL_FS_TRUNCATE;

    struct dbx_ll_ruleset_attr attr;
    attr.handled_access_fs = handled;
    int ruleset_fd = (int)syscall(__NR_landlock_create_ruleset, &attr, sizeof(attr), 0);
    if (ruleset_fd < 0) return -2;

    uint64_t rw = LL_FS_READ_FILE | LL_FS_READ_DIR | LL_FS_EXECUTE | write_bits;
    if (abi >= 2) rw |= LL_FS_REFER;
    if (abi >= 3) rw |= LL_FS_TRUNCATE;
    uint64_t ro = LL_FS_READ_FILE | LL_FS_READ_DIR | LL_FS_EXECUTE;
    uint64_t dev = LL_FS_READ_FILE | LL_FS_READ_DIR | LL_FS_WRITE_FILE;

    /* 可写：workspace / tmp 全权；dev 只读写不造节点。
     * /workspace 必须存在：缺失时 fail-closed（绝不回退成授予 "/" 读写）。 */
    if (dbx_landlock_add_rule(ruleset_fd, "/workspace", rw) != 0) { close(ruleset_fd); return -3; }
    (void)dbx_landlock_add_rule(ruleset_fd, "/tmp", rw);
    (void)dbx_landlock_add_rule(ruleset_fd, "/dev", dev);
    (void)dbx_landlock_add_rule(ruleset_fd, "/run", dev);

    /* 只读系统目录（含执行权限，否则 execvp 找不到 loader）。 */
    static const char *const ro_dirs[] = {
        "/bin", "/sbin", "/usr", "/lib", "/lib64", "/etc", "/proc", "/sys", NULL
    };
    for (int i = 0; ro_dirs[i]; i++) (void)dbx_landlock_add_rule(ruleset_fd, ro_dirs[i], ro);

    if (syscall(__NR_landlock_restrict_self, ruleset_fd, 0) != 0) { close(ruleset_fd); return -4; }
    close(ruleset_fd);
    return 0;
}

/** seccomp deny-list：命中返回 EPERM，未命中放行；非目标架构直接 KILL。 */
static int dbx_seccomp_apply(void) {
    static const int denied[] = {
        __NR_mount, __NR_umount2, __NR_pivot_root, __NR_chroot,
        __NR_unshare, __NR_setns, __NR_ptrace,
        __NR_process_vm_readv, __NR_process_vm_writev, __NR_kcmp,
        __NR_bpf, __NR_perf_event_open, __NR_userfaultfd,
        __NR_init_module, __NR_finit_module, __NR_delete_module,
#ifdef __NR_kexec_load
        __NR_kexec_load,
#endif
#ifdef __NR_kexec_file_load
        __NR_kexec_file_load,
#endif
        __NR_reboot, __NR_swapon, __NR_swapoff,
        __NR_sethostname, __NR_setdomainname, __NR_acct,
        __NR_settimeofday, __NR_clock_settime, __NR_adjtimex,
#ifdef __NR_clock_adjtime
        __NR_clock_adjtime,
#endif
        __NR_keyctl, __NR_add_key, __NR_request_key,
        __NR_open_by_handle_at, __NR_name_to_handle_at,
        __NR_syslog, __NR_fanotify_init,
#ifdef __NR_lookup_dcookie
        __NR_lookup_dcookie,
#endif
        __NR_personality,
#ifdef __NR_iopl
        __NR_iopl,
#endif
#ifdef __NR_ioperm
        __NR_ioperm,
#endif
    };
    enum { DENIED_COUNT = (int)(sizeof(denied) / sizeof(denied[0])) };

#if defined(__aarch64__)
    const uint32_t expected_arch = AUDIT_ARCH_AARCH64;
#elif defined(__x86_64__)
    const uint32_t expected_arch = AUDIT_ARCH_X86_64;
#else
    return -1;
#endif

    /* 4 (arch 校验 + load nr) + 2*N (deny) + 1 (default allow) */
    struct sock_filter filter[5 + 2 * DENIED_COUNT];
    int i = 0;
    filter[i++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
                                               offsetof(struct seccomp_data, arch));
    filter[i++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, expected_arch, 1, 0);
    filter[i++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
    filter[i++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
                                               offsetof(struct seccomp_data, nr));
    for (int d = 0; d < DENIED_COUNT; d++) {
        filter[i++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)denied[d], 0, 1);
        filter[i++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K,
                                                   SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA));
    }
    filter[i++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);

    struct sock_fprog prog;
    prog.len = (unsigned short)i;
    prog.filter = filter;
    if (syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog) != 0) return -2;
    return 0;
}

#else /* !__linux__ */
static int dbx_landlock_apply(void) { return 0; }
static int dbx_seccomp_apply(void) { return 0; }
#endif /* __linux__ */

static int install_exec_hardening(int timeout_seconds) {
#ifdef __linux__
    enum { SVC_UID = 65534, SVC_GID = 65534 };
    // rlimits survive setuid; install before dropping privileges.
    const struct rlimit no_lfile = {0, 0};
    if (setrlimit(RLIMIT_FSIZE, &(struct rlimit){65536, 65536}) != 0) return -1; // 64KiB per file
    (void)no_lfile;
    if (setrlimit(RLIMIT_NOFILE, &(struct rlimit){32, 32}) != 0) return -2;
    if (setrlimit(RLIMIT_NPROC, &(struct rlimit){32, 32}) != 0) return -3;
    if (setrlimit(RLIMIT_AS, &(struct rlimit){(256UL << 20), (256UL << 20)}) != 0) return -4; // 256MiB
    if (setrlimit(RLIMIT_CPU, &(struct rlimit){(rlim_t)(timeout_seconds + 1), (rlim_t)(timeout_seconds + 1)}) != 0) return -5;
    // Losing privs: nobody (65534) is a well-known anonymous account; init
    // must own the filesystem paths needed for workspace writes later.
    if (setgroups(0, NULL) != 0) return -6;
    if (setregid(SVC_GID, SVC_GID) != 0) return -7;
    if (setreuid(SVC_UID, SVC_UID) != 0) return -8;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -9;
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) return -10;
    // M18：内核级纵深（no_new_privs 之后才能装）。任一步失败即 fail-closed。
    if (dbx_landlock_apply() != 0) return -11;
    if (dbx_seccomp_apply() != 0) return -12;
    // Environment: forced whitelist, later requests only get these defaults.
    static char *const default_env[] = {
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME=/workspace",
        "USER=sandbox",
        NULL
    };
    extern char **environ;
    environ = (char **)default_env;
    // Working dir workspace; safe because /workspace exists in the guest rootfs.
    if (chdir("/workspace") != 0)
        chdir("/");
#endif
    return 0;
}

/* ws_extract_string 定义在文件后面；在前前向声明。 */
static int env_key_ok(const char *k);
static int extract_env_object(const char *json, char keys[][32], char vals[][160], int max_pairs);
static int ws_extract_string(const char *json, const char *field, char *out, size_t cap);

/* env 键名合规：[A-Z0-9_]，首字符非数字；禁 DBX_/PATH/HOME/USER。 */
static int env_key_ok(const char *k) {
    if (!k || !*k) return 0;
    if (*k >= '0' && *k <= '9') return 0;
    for (const char *p = k; *p; p++) {
        if (!((*p >= 'A' && *p <= 'Z') || (*p == '_') || (*p >= '0' && *p <= '9'))) return 0;
    }
    if (strncmp(k, "DBX_", 4) == 0) return 0;
    if (strcmp(k, "PATH") == 0 || strcmp(k, "HOME") == 0 || strcmp(k, "USER") == 0) return 0;
    return 1;
}

/* 解析 "env":{\"K\":\"V\",...} 到静态存储；返回 pair 数（<=0 无） */
static int extract_env_object(const char *json, char keys[][32], char vals[][160], int max_pairs) {
    const char *p = strstr(json, "\"env\"");
    if (!p) return 0;
    const char *o = strchr(p, '{');
    const char *e = strchr(o ? o : json, '}');
    if (!o || !e || e <= o) return 0;
    int count = 0;
    p = o + 1;
    while (p < e && count < max_pairs) {
        while (p < e && (*p == ' ' || *p == ',' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
        if (p >= e || *p != '"') break;
        p++;
        const char *kend = strchr(p, '"');
        if (!kend || kend > e) break;
        size_t klen = (size_t)(kend - p);
        if (klen == 0 || klen >= 32) return -1;
        memcpy(keys[count], p, klen);
        keys[count][klen] = 0;
        p = kend + 1;
        while (p < e && (*p == ' ' || *p == ':')) p++;
        if (p >= e || *p != '"') return -2;
        p++;
        const char *vend = strchr(p, '"');
        if (!vend || vend > e) break;
        size_t vlen = (size_t)(vend - p);
        if (vlen >= 160) return -3;
        memcpy(vals[count], p, vlen);
        vals[count][vlen] = 0;
        p = vend + 1;
        count++;
    }
    return count;
}

/* ---- 第二道硬化（M2-2b）：cgroup v2 限额 + namespace 隔离 ---- */
static int cgroup2_ready = 0;
static int cgroup_counter = 0;
static char cgroup_dir[128];

/** M21：尽早挂载 cgroup2，使 stats 在第一个 exec 之前也可用。 */
static int cgroup2_mount_early(void) {
#ifdef __linux__
    if (cgroup2_ready) return 0;
    (void)mkdir("/sys/fs/cgroup", 0755);
    if (mount("cgroup2", "/sys/fs/cgroup", "cgroup2", 0, NULL) != 0 && errno != EBUSY) return -1;
    int sc = open("/sys/fs/cgroup/cgroup.subtree_control", O_WRONLY);
    if (sc >= 0) {
        static const char v[] = "+cpu +memory +pids";
        ssize_t w = write(sc, v, sizeof(v) - 1);
        (void)w;
        close(sc);
    }
    cgroup2_ready = 1;
    return 0;
#else
    return 0;
#endif
}

static int cgroup_prepare(void) {
#ifdef __linux__
    if (!cgroup2_ready) {
        if (mount("cgroup2", "/sys/fs/cgroup", "cgroup2", 0, NULL) != 0 && errno != EBUSY) {
            char dbgm[96];
            int dn = snprintf(dbgm, sizeof(dbgm), "Desk Box cg: mount err=%d\n", errno);
            if (dn > 0) { write(STDOUT_FILENO, dbgm, (size_t)dn); fsync(STDOUT_FILENO); }
            return -1;
        }
        int sc = open("/sys/fs/cgroup/cgroup.subtree_control", O_WRONLY);
        if (sc >= 0) {
            static const char v[] = "+cpu +memory +pids";
            ssize_t w = write(sc, v, sizeof(v) - 1);
            (void)w;
            close(sc);
        }
        cgroup2_ready = 1;
    }
    int id = ++cgroup_counter;
    int n = snprintf(cgroup_dir, sizeof(cgroup_dir), "/sys/fs/cgroup/dbx-exec-%d", id);
    if (n <= 0 || mkdir(cgroup_dir, 0755) != 0) return -2;
    char file[160];
    int ok = 1;
    snprintf(file, sizeof(file), "%s/cpu.max", cgroup_dir);
    int f = open(file, O_WRONLY);
    if (f < 0) ok = 0; else { if (write(f, "50000 100000", 12) != 12) ok = 0; close(f); }
    snprintf(file, sizeof(file), "%s/memory.max", cgroup_dir);
    f = open(file, O_WRONLY);
    if (f < 0) ok = 0; else { if (write(f, "268435456", 9) != 9) ok = 0; close(f); }
    snprintf(file, sizeof(file), "%s/pids.max", cgroup_dir);
    f = open(file, O_WRONLY);
    if (f < 0) ok = 0; else { if (write(f, "64", 2) != 2) ok = 0; close(f); }
    if (!ok) { rmdir(cgroup_dir); return -3; }
    return 0;
#else
    return 0;
#endif
}

static int cgroup_add(pid_t pid) {
#ifdef __linux__
    char file[160];
    char buf[16];
    snprintf(file, sizeof(file), "%s/cgroup.procs", cgroup_dir);
    int f = open(file, O_WRONLY);
    if (f < 0) return -1;
    int n = snprintf(buf, sizeof(buf), "%d", (int)pid);
    int w = (int)write(f, buf, (size_t)n);
    close(f);
    return w == n ? 0 : -2;
#else
    (void)pid; return 0;
#endif
}

/* M21：只读采集所有 dbx-exec-* cgroup 的资源用量（诊断用途，非安全边界）。 */
static unsigned long long cg_read_u64(const char *path, const char *key, int *found) {
    FILE *f = fopen(path, "re");
    if (!f) return 0;
    char line[256];
    unsigned long long total = 0;
    int hit = 0;
    while (fgets(line, sizeof(line), f)) {
        if (key) {
            size_t klen = strlen(key);
            if (strncmp(line, key, klen) != 0) continue;
            const char *p = line + klen;
            while (*p == ' ' || *p == '\t') p++;
            total = strtoull(p, NULL, 10);
            hit = 1;
        } else {
            total = strtoull(line, NULL, 10);
            hit = 1;
        }
        break;
    }
    fclose(f);
    if (found) *found = hit;
    return total;
}

/** 从 memory.stat 求和给定 key 的多个字段（回退路径：root cgroup 无 memory.current 时）。 */
static unsigned long long memstat_sum(const char *path, const char *const *keys, int nkeys, int *found) {
    FILE *f = fopen(path, "re");
    if (!f) return 0;
    unsigned long long total = 0;
    int hit = 0;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        for (int i = 0; i < nkeys; i++) {
            size_t klen = strlen(keys[i]);
            if (strncmp(line, keys[i], klen) == 0 && line[klen] == ' ') {
                total += strtoull(line + klen + 1, NULL, 10);
                hit = 1;
                break;
            }
        }
    }
    fclose(f);
    if (found) *found = hit;
    return total;
}

static int dir_has_prefix(const char *name, const char *prefix) {
    return strncmp(name, prefix, strlen(prefix)) == 0;
}

/** 生成 stats JSON；调用方负责 buffer。返回写入长度，失败返回负值。
 *
 * 语义（诚实标注）：
 *  - 数值取自 **根 cgroup**（= 整个 sandbox VM），因此空闲沙箱也有可用数据；
 *  - cgroup v2 父级已包含子级用量，故不再叠加 dbx-exec-* 子组，避免重复计数；
 *  - activeExecGroups 只作为活动度提示，不是资源数值。
 */
static int collect_stats_json(char *out, size_t cap) {
#ifdef __linux__
    /* 根 cgroup 必须可读；不可读说明 cgroup2 未挂载，按观测失败上报。 */
    int cpu_found = 0;
    unsigned long long cpu_total = cg_read_u64("/sys/fs/cgroup/cpu.stat", "usage_usec", &cpu_found);
    int mem_found = 0;
    unsigned long long mem_total = cg_read_u64("/sys/fs/cgroup/memory.current", NULL, &mem_found);
    if (!mem_found) {
        /* 回退：部分内核在 root cgroup 不暴露 memory.current，用 memory.stat 合成。
         * 语义差异已写进文档：这是 anon+file 的即时和，不是 memory.current。 */
        static const char *const mem_keys[] = {"anon", "file"};
        mem_total = memstat_sum("/sys/fs/cgroup/memory.stat", mem_keys, 2, &mem_found);
    }
    int pids_found = 0;
    unsigned long long pids_total = cg_read_u64("/sys/fs/cgroup/pids.current", NULL, &pids_found);

    if (!cpu_found && !mem_found && !pids_found) {
        int n = snprintf(out, cap, "{\"statsError\":\"cgroup2 采样不可读\",\"workspaceSyncVersion\":%d,\"execOutputVersion\":%d,\"execCancelVersion\":%d,\"brokerVersion\":%d,\"childFdsVersion\":%d" DBX_TEST_FAULTS_JSON "}",
                         DBX_WS_RECEIVER_VERSION, DBX_EXEC_OUTPUT_VERSION, DBX_EXEC_CANCEL_VERSION, DBX_BROKER_VERSION, DBX_CHILD_FDS_VERSION);
        return n > 0 ? n : -1;
    }

    /* memory.max 可能是字面量 "max"（无限制），此时上报 null。 */
    unsigned long long mem_max = 0;
    int mem_max_seen = 0;
    {
        FILE *f = fopen("/sys/fs/cgroup/memory.max", "re");
        if (f) {
            char line[64] = {0};
            if (fgets(line, sizeof(line), f) && strncmp(line, "max", 3) != 0) {
                mem_max = strtoull(line, NULL, 10);
                mem_max_seen = 1;
            }
            fclose(f);
        }
    }
    unsigned long long pids_max = 0;
    int pids_max_seen = 0;
    {
        FILE *f = fopen("/sys/fs/cgroup/pids.max", "re");
        if (f) {
            char line[64] = {0};
            if (fgets(line, sizeof(line), f) && strncmp(line, "max", 3) != 0) {
                pids_max = strtoull(line, NULL, 10);
                pids_max_seen = 1;
            }
            fclose(f);
        }
    }

    /* 活动 exec 子组计数（提示活动度，不参与数值）。 */
    int groups = 0;
    DIR *d = opendir("/sys/fs/cgroup");
    if (d) {
        struct dirent *entry;
        while ((entry = readdir(d)) != NULL) {
            if (dir_has_prefix(entry->d_name, "dbx-exec-")) groups++;
        }
        closedir(d);
    }

    char cpu_json[32], mem_json[32], pids_json[32];
    char mem_max_json[32], pids_max_json[32];
    /* 无数据一律 null（0 会被误读为“无消耗”）。 */
    if (cpu_found) snprintf(cpu_json, sizeof(cpu_json), "%llu", cpu_total);
    else snprintf(cpu_json, sizeof(cpu_json), "null");
    if (mem_found) snprintf(mem_json, sizeof(mem_json), "%llu", mem_total);
    else snprintf(mem_json, sizeof(mem_json), "null");
    if (pids_found) snprintf(pids_json, sizeof(pids_json), "%llu", pids_total);
    else snprintf(pids_json, sizeof(pids_json), "null");
    if (mem_max_seen && mem_max < (1ULL << 62)) snprintf(mem_max_json, sizeof(mem_max_json), "%llu", mem_max);
    else snprintf(mem_max_json, sizeof(mem_max_json), "null");
    if (pids_max_seen) snprintf(pids_max_json, sizeof(pids_max_json), "%llu", pids_max);
    else snprintf(pids_max_json, sizeof(pids_max_json), "null");

    int n = snprintf(out, cap,
                     "{\"cpuUsageUsec\":%s,\"memoryCurrentBytes\":%s,"
                     "\"memoryMaxBytes\":%s,\"pidsCurrent\":%s,\"pidsMax\":%s,"
                     "\"activeExecGroups\":%d,\"workspaceSyncVersion\":%d,\"execOutputVersion\":%d,\"execCancelVersion\":%d,\"brokerVersion\":%d,\"childFdsVersion\":%d" DBX_TEST_FAULTS_JSON "}",
                     cpu_json, mem_json, mem_max_json, pids_json, pids_max_json, groups,
                     DBX_WS_RECEIVER_VERSION, DBX_EXEC_OUTPUT_VERSION, DBX_EXEC_CANCEL_VERSION, DBX_BROKER_VERSION, DBX_CHILD_FDS_VERSION);
    return n > 0 ? n : -1;
#else
    (void)out; (void)cap;
    return -1;
#endif
}

static void cgroup_cleanup(void) {
#ifdef __linux__
    /* 等待收死后透需 rmdir；如果还在未出安全不动 fail-soft。 */
    (void)rmdir(cgroup_dir);
#endif
}

struct exec_child_ctx {
    char **argv;
    int out_r;
    int out_w;
    int err_r;
    int err_w;
    int timeout_seconds;
    const char *cwd;
    char **envp;
};

/* M46：workload 进程不得继承 bootstrap 的文件描述符。
 *
 * 此前 exec / pty 的子进程原样继承了 bootstrap 打开的一切。bootstrap 的 fd 0 恰好就是**控制通道**
 *（它启动时 stdin 是关着的，socket() 拿到了最小的空闲号），于是：
 *   - workload 的 stdin 就是控制通道：任何读 stdin 的命令（`wc`、`cat`、`read`）会挂住，并且会把宿主
 *     发给 bootstrap 的帧吃掉；
 *   - `echo x >&0` 就能往控制通道里写垃圾——宿主收到坏记录后关闭连接，沙箱进入 failed；
 *   - broker 的监听 socket 等其它描述符同样被带了进去。
 * 现在：子进程在加固与 exec 之前关掉 3 号及以上的全部描述符；exec 的 stdin 换成 /dev/null。 */
#ifndef __NR_close_range
#define __NR_close_range 436
#endif
static void close_fds_from(int lowest) {
    if (syscall(__NR_close_range, (unsigned)lowest, ~0U, 0U) == 0) return;
    for (int fd = lowest; fd < 4096; fd++) (void)close(fd);     /* 内核太旧时的兜底 */
}
static int exec_child_main(void *argp) {
    struct exec_child_ctx *ctx = (struct exec_child_ctx *)argp;
    (void)signal(SIGPIPE, SIG_DFL);     /* bootstrap 自己忽略 SIGPIPE；workload 要保持默认行为 */
    (void)setpgid(0, 0);
    (void)dup2(ctx->out_w, STDOUT_FILENO);
    (void)dup2(ctx->err_w, STDERR_FILENO);
    /* stdin：/dev/null（读到 EOF）。打不开就宁可没有 stdin，也不能留着继承来的那个。 */
    int devnull = open("/dev/null", O_RDONLY);
    if (devnull < 0) { (void)close(STDIN_FILENO); }
    else if (devnull != STDIN_FILENO) { (void)dup2(devnull, STDIN_FILENO); }
    close_fds_from(3);
    if (install_exec_hardening(ctx->timeout_seconds) != 0) _exit(126);
    if (ctx->envp) {
        extern char **environ;
        environ = ctx->envp;
    }
    if (ctx->cwd && chdir(ctx->cwd) != 0) _exit(125);
    execvp(ctx->argv[0], ctx->argv);
    _exit(127);
}

/* M39：exec 输出流式回传所需的通道上下文（由主循环提供）。 */
struct exec_stream {
    int fd;
    int encrypted;
    uint64_t *sequence;
    const uint8_t *request_id;
};
static ssize_t recv_frame(int fd, uint8_t *buf, size_t cap);
static ssize_t recv_record(int fd, uint8_t *buf, size_t cap);
static int g_broker_listen_fd;
static void broker_accept_one(int ctl_fd, int record_mode, uint64_t *sequence);
static void broker_handle_frame(uint16_t kind, const char *payload);

/* M41：exec 期间从控制通道读到、但不是「取消当前 exec」的帧，按到达顺序存在这里，
 * exec 结束后由主循环照常处理（此前它们只是留在 socket 缓冲区里，效果相同）。 */
enum { PENDING_FRAMES_MAX = 128, CONTROL_FRAME_MAX = 4096 };
static struct { uint8_t *data; size_t len; } pending_frames[PENDING_FRAMES_MAX];
static int pending_head = 0;
static int pending_count = 0;

static int pending_push(const uint8_t *data, size_t len) {
    if (pending_count >= PENDING_FRAMES_MAX) return -1;
    uint8_t *copy = (uint8_t *)malloc(len ? len : 1);
    if (!copy) return -1;
    memcpy(copy, data, len);
    int slot = (pending_head + pending_count) % PENDING_FRAMES_MAX;
    pending_frames[slot].data = copy;
    pending_frames[slot].len = len;
    pending_count++;
    return 0;
}

static ssize_t pending_pop(uint8_t *buf, size_t cap) {
    if (pending_count == 0) return 0;
    size_t len = pending_frames[pending_head].len;
    if (len > cap) len = cap;
    memcpy(buf, pending_frames[pending_head].data, len);
    free(pending_frames[pending_head].data);
    pending_frames[pending_head].data = NULL;
    pending_head = (pending_head + 1) % PENDING_FRAMES_MAX;
    pending_count--;
    return (ssize_t)len;
}

/* 控制通道重连后，旧会话里没处理完的帧作废。 */
static void pending_clear(void) {
    uint8_t scratch[1];
    while (pending_count > 0) (void)pending_pop(scratch, 0);
    pending_head = 0;
}
static int send_any_frame(int fd, int encrypted, uint16_t kind, uint64_t seq,
                          const uint8_t *request_id, const void *payload, size_t len);
static size_t bin_to_hex(const uint8_t *data, size_t len, char *out, size_t cap);
enum { EXEC_CHUNK_BYTES = 512, EXEC_STREAM_DEFAULT_MAX = 1024 * 1024, EXEC_STREAM_HARD_MAX = 4 * 1024 * 1024 };

/* 解析一个非负整数字段；缺失 / 非法时返回 fallback。 */
static long exec_parse_long(const char *json, const char *key, long fallback) {
    const char *k = strstr(json, key);
    if (!k) return fallback;
    const char *p = strchr(k, ':');
    if (!p) return fallback;
    p++;
    while (*p == ' ') p++;
    if (*p < '0' || *p > '9') return fallback;
    long value = 0;
    while (*p >= '0' && *p <= '9' && value < (1L << 40)) { value = value * 10 + (*p - '0'); p++; }
    return value;
}

/* 一路输出（stdout 或 stderr）的累计状态。 */
struct exec_sink {
    int stream_id;          /* 1 = stdout, 2 = stderr */
    size_t total;           /* 已保留 / 已发送的字节数 */
    size_t limit;           /* 上限；超过的部分读掉并丢弃（不能不读：否则子进程会卡在 write 上） */
    int truncated;
    int send_failed;
    char *buf;              /* 非流式：保留在这里（容量 limit + 1） */
};

static void exec_sink_consume(struct exec_sink *sink, const struct exec_stream *st, int streaming,
                              const uint8_t *data, size_t len) {
    size_t room = sink->limit > sink->total ? sink->limit - sink->total : 0;
    size_t keep = len < room ? len : room;
    if (keep < len) sink->truncated = 1;
    if (keep == 0) return;
    if (!streaming) {
        memcpy(sink->buf + sink->total, data, keep);
        sink->total += keep;
        return;
    }
    if (sink->send_failed) return;
    char hex[EXEC_CHUNK_BYTES * 2 + 4];
    char json[EXEC_CHUNK_BYTES * 2 + 64];
    size_t hexlen = bin_to_hex(data, keep, hex, sizeof(hex));
    hex[hexlen] = 0;
    int n = snprintf(json, sizeof(json), "{\"s\":%d,\"dataHex\":\"%s\"}", sink->stream_id, hex);
    if (n <= 0 || (size_t)n >= sizeof(json)
        || send_any_frame(st->fd, st->encrypted, 26, (*st->sequence)++, st->request_id, json, (size_t)n) != 0) {
        sink->send_failed = 1;
        return;
    }
    sink->total += keep;
}

/** Run argv via clone/exec with pipes; fill an exitCode/stdout/stderr JSON. */
static int run_exec_request(const char *request_json, char *response, size_t response_cap,
                            const struct exec_stream *st) {
    enum { MAX_ARGV = 32 };
    char storage[1024];
    char *argv[MAX_ARGV];
    int argc = parse_argv(request_json, argv, MAX_ARGV, storage, sizeof(storage));
    if (argc <= 0) {
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"exec request argv parse failed\"}");
    }

    /* OCI 语义（M2-2）：
     * - cwd 可选，但必须以 /workspace 为前缀；
     * - env 可选键值对，key 符合白名单否则 hard-fail。
     */
    static char env_keys[8][32];
    static char env_vals[8][160];
    static char env_pairs[8][200];
    static char *child_env[16];
    int env_count = extract_env_object(request_json, env_keys, env_vals, 8);
    if (env_count < 0) {
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"exec env parse failed\"}");
    }
    for (int i = 0; i < env_count; i++) {
        if (!env_key_ok(env_keys[i])) {
            return snprintf(response, response_cap,
                "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"env key rejected\"}");
        }
        snprintf(env_pairs[i], sizeof(env_pairs[i]), "%s=%s", env_keys[i], env_vals[i]);
    }
    static char cwd_buf[224];
    int has_cwd = (ws_extract_string(request_json, "\"cwd\"", cwd_buf, sizeof(cwd_buf)) > 0);
    if (has_cwd && strncmp(cwd_buf, "/workspace", 10) != 0) {
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"cwd must be under /workspace\"}");
    }

    /* 第二道保障（M2-2b）：cgroup v2 限额文件先为每 exec 付备（fail-closed）。 */
    if (cgroup_prepare() != 0) {
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"cgroup prepare failed\"}");
    }

    int out_pipe[2] = {-1, -1}, err_pipe[2] = {-1, -1};
    if (pipe(out_pipe) != 0 || pipe(err_pipe) != 0) {
        cgroup_cleanup();
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"pipe failed\"}");
    }
    int timeout_seconds = parse_timeout_seconds(request_json);

    /* 组装 OCI 派生 env（白名单已验证） */
    extern char **environ;
    static char *const base_env[] = {
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME=/workspace",
        "USER=sandbox",
        NULL
    };
    int ei = 0;
    for (int i = 0; base_env[i]; i++) child_env[ei++] = (char *)base_env[i];
    for (int i = 0; i < env_count && ei < 15; i++) child_env[ei++] = (char *)env_pairs[i];
    child_env[ei] = NULL;

    struct exec_child_ctx ctx = {
        .argv = argv,
        .out_r = out_pipe[0],
        .out_w = out_pipe[1],
        .err_r = err_pipe[0],
        .err_w = err_pipe[1],
        .timeout_seconds = timeout_seconds,
        .cwd = has_cwd ? cwd_buf : NULL,
        .envp = (env_count > 0) ? child_env : NULL,
    };

    static char child_stack[64 * 1024];
    int clone_flags = SIGCHLD;
#ifdef __linux__
    clone_flags |= CLONE_NEWNS | CLONE_NEWUTS | CLONE_NEWIPC | CLONE_NEWPID;
#endif
    pid_t pid = clone(exec_child_main, child_stack + sizeof(child_stack), clone_flags, &ctx);
    if (pid < 0) {
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        cgroup_cleanup();
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"clone failed\"}");
    }
    if (cgroup_add(pid) != 0) {
        kill(pid, SIGKILL);
        (void)waitpid(pid, NULL, 0);
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        cgroup_cleanup();
        return snprintf(response, response_cap,
            "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"cgroup attach failed\"}");
    }
    close(out_pipe[1]); out_pipe[1] = -1;
    close(err_pipe[1]); err_pipe[1] = -1;

    char out_buf[EXEC_MAX_OUTPUT] = {0};
    char err_buf[EXEC_MAX_OUTPUT] = {0};

    /* M39：边等边读。此前是「等子进程退出 → 再读管道」：输出超过管道容量（64KB）时子进程卡在 write 上，
     * 一直等到超时被杀，宿主看到的是一个与输出毫无关系的超时错误。 */
    int streaming = (st != NULL && strstr(request_json, "\"streamOutput\":true") != NULL);
    long requested_max = exec_parse_long(request_json, "\"maxOutputBytes\"", EXEC_STREAM_DEFAULT_MAX);
    if (requested_max < 1) requested_max = 1;
    if (requested_max > EXEC_STREAM_HARD_MAX) requested_max = EXEC_STREAM_HARD_MAX;
    struct exec_sink sinks[2] = {
        { .stream_id = 1, .limit = streaming ? (size_t)requested_max : sizeof(out_buf) - 1, .buf = out_buf },
        { .stream_id = 2, .limit = streaming ? (size_t)requested_max : sizeof(err_buf) - 1, .buf = err_buf },
    };
    int fds[2] = { out_pipe[0], err_pipe[0] };
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(fds[i], F_GETFL, 0);
        if (fl >= 0) (void)fcntl(fds[i], F_SETFL, fl | O_NONBLOCK);
    }
    struct timespec started;
    clock_gettime(CLOCK_MONOTONIC, &started);

    int status = 0;
    int timed_out = 0;
    int cancelled = 0;          /* 1 = 宿主请求取消；2 = 控制通道断开 */
    int control_readable = (st != NULL);
    int child_done = 0;
    int idle_rounds_after_exit = 0;
    for (;;) {
        dbx_test_fault("/workspace/.dbx-test-die-exec");
        if (!child_done) {
            pid_t reaped = waitpid(pid, &status, WNOHANG);
            if (reaped == pid) {
                child_done = 1;
            } else {
                struct timespec now;
                clock_gettime(CLOCK_MONOTONIC, &now);
                /* 按纳秒比较：只比较秒数会在「跨过整秒」时提前最多 1 秒判超时。 */
                long long elapsed_ms = (long long)(now.tv_sec - started.tv_sec) * 1000
                                     + (now.tv_nsec - started.tv_nsec) / 1000000;
                if (elapsed_ms >= (long long)timeout_seconds * 1000) {
                    timed_out = 1;
                    kill(-pid, SIGKILL);
                    kill(pid, SIGKILL);
                    (void)waitpid(pid, &status, 0);
                    child_done = 1;
                }
            }
        }
        struct pollfd pfd[4];
        int map[4];
        int n = 0;
        for (int i = 0; i < 2; i++) {
            if (fds[i] < 0) continue;
            pfd[n].fd = fds[i]; pfd[n].events = POLLIN; pfd[n].revents = 0; map[n] = i; n++;
        }
        /* M41：子进程还在跑时，同时看着控制通道（等待队列满了就不再读，帧留在 socket 里）。 */
        int control_slot = -1;
        if (!child_done && control_readable && pending_count < PENDING_FRAMES_MAX) {
            control_slot = n;
            pfd[n].fd = st->fd; pfd[n].events = POLLIN; pfd[n].revents = 0; map[n] = -1; n++;
        }
        /* M42：exec 里的程序也可能调用 brokerreq——继续受理 broker 的请求入口。 */
        int broker_slot = -1;
        if (!child_done && st != NULL && control_readable && g_broker_listen_fd >= 0) {
            broker_slot = n;
            pfd[n].fd = g_broker_listen_fd; pfd[n].events = POLLIN; pfd[n].revents = 0; map[n] = -1; n++;
        }
        if (n == 0) {
            if (child_done) break;
            usleep(50000);      /* 两路都已 EOF，控制通道也不可读，但子进程还在跑：等它退出或超时 */
            continue;
        }
        int ready = poll(pfd, (nfds_t)n, 100);
        int got_any = 0;
        if (ready > 0 && broker_slot >= 0 && (pfd[broker_slot].revents & POLLIN)) {
            broker_accept_one(st->fd, st->encrypted, st->sequence);
        }
        if (ready > 0 && control_slot >= 0 && pfd[control_slot].revents != 0) {
            int kill_now = 0;
            if (pfd[control_slot].revents & POLLIN) {
                uint8_t frame[CONTROL_FRAME_MAX + 1];
                ssize_t got = st->encrypted ? recv_record(st->fd, frame, CONTROL_FRAME_MAX)
                                            : recv_frame(st->fd, frame, CONTROL_FRAME_MAX);
                if (got <= 0) {
                    control_readable = 0; cancelled = 2; kill_now = 1;
                } else if (got >= 36) {
                    uint16_t k; memcpy(&k, frame + 6, 2); k = be16(k);
                    if (k == 27) {
                        /* 只取消「正是这一个」exec；requestID 不符的是迟到的取消，丢弃。 */
                        if (memcmp(frame + 16, st->request_id, 16) == 0) { cancelled = 1; kill_now = 1; }
                    } else if (k == 22 || k == 23) {
                        /* M42：broker 的回传数据当场落盘（exec 里的程序正等着这个文件），不排队。 */
                        uint32_t plen_be; memcpy(&plen_be, frame + 32, 4);
                        size_t plen = be32(plen_be);
                        if (36 + plen <= (size_t)got) {
                            frame[36 + plen] = 0;
                            broker_handle_frame(k, (const char *)(frame + 36));
                        }
                    } else if (pending_push(frame, (size_t)got) != 0) {
                        control_readable = 0;   /* 内存不足：不再读，避免丢帧 */
                    }
                }
            } else {
                /* HUP / ERR：宿主不在了，没有人等这个结果，别让命令跑到超时。 */
                control_readable = 0; cancelled = 2; kill_now = 1;
            }
            if (kill_now) {
                kill(-pid, SIGKILL);
                kill(pid, SIGKILL);
                (void)waitpid(pid, &status, 0);
                child_done = 1;
            }
        }
        if (ready > 0) {
            for (int k = 0; k < n; k++) {
                if (map[k] < 0) continue;
                if (!(pfd[k].revents & (POLLIN | POLLHUP | POLLERR))) continue;
                uint8_t chunk[EXEC_CHUNK_BYTES];
                ssize_t r = read(pfd[k].fd, chunk, sizeof(chunk));
                if (r > 0) {
                    got_any = 1;
                    exec_sink_consume(&sinks[map[k]], st, streaming, chunk, (size_t)r);
                } else if (r == 0 || (errno != EAGAIN && errno != EINTR)) {
                    close(fds[map[k]]);
                    fds[map[k]] = -1;
                }
            }
        }
        /* 子进程（它是自己 PID 命名空间里的 init）退出后，内核会杀掉该命名空间里的其余进程，管道随之
         * EOF。保险起见：退出之后连续 5 轮（约 0.5s）没有新数据就不再等。 */
        if (child_done && !got_any && ++idle_rounds_after_exit >= 5) break;
        if (got_any) idle_rounds_after_exit = 0;
    }
    for (int i = 0; i < 2; i++) if (fds[i] >= 0) close(fds[i]);
    cgroup_cleanup();
    size_t out_len = streaming ? 0 : sinks[0].total;
    out_buf[out_len] = 0;
    err_buf[streaming ? 0 : sinks[1].total] = 0;

    int exit_code = 0;
    if (cancelled) exit_code = -3;
    else if (timed_out) exit_code = -2;
    else if (WIFEXITED(status)) exit_code = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) exit_code = 128 + WTERMSIG(status);
    else exit_code = -1;

    char esc_out[EXEC_MAX_OUTPUT * 3];
    char esc_err[EXEC_MAX_OUTPUT * 3];
    json_escape(out_buf, out_len, esc_out, sizeof(esc_out));
    size_t err_len = err_buf[0] ? strlen(err_buf) : 0;
    json_escape(err_buf, err_len, esc_err, sizeof(esc_err));
    /* 附加字段：旧宿主的解码器会忽略不认识的键。 */
    char extra[256];
    snprintf(extra, sizeof(extra),
        ",\"outputVersion\":%d,\"chunked\":%s,\"stdoutBytes\":%lu,\"stderrBytes\":%lu,"
        "\"stdoutTruncated\":%s,\"stderrTruncated\":%s,\"timedOut\":%s,\"streamError\":%s,\"cancelled\":%s",
        DBX_EXEC_OUTPUT_VERSION, streaming ? "true" : "false",
        (unsigned long)sinks[0].total, (unsigned long)sinks[1].total,
        sinks[0].truncated ? "true" : "false", sinks[1].truncated ? "true" : "false",
        timed_out ? "true" : "false",
        (sinks[0].send_failed || sinks[1].send_failed) ? "true" : "false",
        cancelled ? "true" : "false");
    if (cancelled) {
        return snprintf(response, response_cap,
            "{\"exitCode\":%d,\"stdout\":\"%s\",\"stderr\":\"exec cancelled; process group killed\"%s}",
            exit_code, esc_out, extra);
    }
    if (timed_out) {
        return snprintf(response, response_cap,
            "{\"exitCode\":%d,\"stdout\":\"%s\",\"stderr\":\"exec timed out; process group killed\"%s}",
            exit_code, esc_out, extra);
    }
    return snprintf(response, response_cap,
        "{\"exitCode\":%d,\"stdout\":\"%s\",\"stderr\":\"%s\"%s}",
        exit_code, esc_out, esc_err, extra);
}

static int send_frame_ex(int fd, uint16_t kind, uint64_t sequence,
                         const uint8_t *request_id,
                         const char *payload, size_t len) {
    uint8_t frame[4096] = {0};
    size_t total = 36 + len;
    uint32_t magic = be32(0x44425831); memcpy(frame, &magic, 4);
    uint16_t version = be16(1), k = be16(kind);
    memcpy(frame + 4, &version, 2); memcpy(frame + 6, &k, 2);
    uint64_t seq = be64(sequence); memcpy(frame + 8, &seq, 8);
    if (request_id) memcpy(frame + 16, request_id, 16);
    uint32_t plen = be32((uint32_t)len); memcpy(frame + 32, &plen, 4);
    memcpy(frame + 36, payload, len);
    size_t sent = 0;
    while (sent < total) { ssize_t n = write(fd, frame + sent, total - sent); if (n <= 0) return 7; sent += (size_t)n; }
    return 0;
}

static int send_frame(int fd, uint16_t kind, uint64_t sequence, const char *payload, size_t len) {
    return send_frame_ex(fd, kind, sequence, NULL, payload, len);
}

static size_t build_frame(uint8_t *out, size_t cap, uint16_t kind, uint64_t seq,
                          const uint8_t *request_id, const void *payload, size_t len) {
    if (cap < 36 + len) return 0;
    memset(out, 0, 36 + len);
    uint32_t magic = be32(0x44425831); memcpy(out, &magic, 4);
    uint16_t version = be16(1), k = be16(kind);
    memcpy(out + 4, &version, 2); memcpy(out + 6, &k, 2);
    uint64_t s = be64(seq); memcpy(out + 8, &s, 8);
    if (request_id) memcpy(out + 16, request_id, 16);
    uint32_t plen = be32((uint32_t)len); memcpy(out + 32, &plen, 4);
    if (len) memcpy(out + 36, payload, len);
    return 36 + len;
}

static size_t bin_to_hex(const uint8_t *data, size_t len, char *out, size_t cap) {
    static const char digest[] = "0123456789abcdef";
    if (cap < len * 2 + 1) return 0;
    for (size_t i = 0; i < len; i++) {
        out[2 * i] = digest[data[i] >> 4];
        out[2 * i + 1] = digest[data[i] & 0xf];
    }
    out[2 * len] = 0;
    return 2 * len;
}

static unsigned parse_small_int(const char *json, const char *key, unsigned fallback) {
    const char *p = strstr(json, key);
    if (!p) return fallback;
    const char *c = strchr(p, ':');
    if (!c) return fallback;
    c++;
    while (*c == ' ' || *c == '\t') c++;
    unsigned long value = 0;
    int digits = 0;
    while (*c >= '0' && *c <= '9' && digits < 5) { value = value * 10 + (unsigned)(*c - '0'); c++; digits++; }
    if (digits == 0) return fallback;
    return (unsigned)value;
}

static int hex_to_bin(const char *hex, size_t hex_digits, uint8_t *out, size_t out_cap);

static int extract_hex_field(const char *json, const char *field, uint8_t *out, size_t cap) {
    const char *p = strstr(json, field);
    if (!p) return -1;
    const char *c = strchr(p, ':');
    if (!c) return -2;
    c++;
    while (*c == ' ' || *c == '\t') c++;
    if (*c != '"') return -3;
    c++;
    size_t span = strcspn(c, "\"");
    if (span % 2 != 0) return -4;
    if (span / 2 > cap) return -5;
    if (hex_to_bin(c, span, out, cap) != 0) return -6;
    return (int)(span / 2);
}

/* record_mode-aware frame send used by exec/PTY paths. */
static size_t record_encrypt(int dir, uint8_t *out, size_t out_cap,
                             const uint8_t *plaintext, size_t plaintext_len);
static int send_any_frame(int fd, int encrypted,
                          uint16_t kind, uint64_t seq,
                          const uint8_t *request_id,
                          const void *payload, size_t len) {
    uint8_t frame[4096];
    size_t total = build_frame(frame, sizeof(frame), kind, seq, request_id, payload, len);
    if (total == 0) return -1;
    if (!encrypted) {
        size_t sent = 0;
        while (sent < total) { ssize_t n = write(fd, frame + sent, total - sent); if (n <= 0) return -2; sent += (size_t)n; }
        return 0;
    }
    uint8_t record[4096 + 64];
    size_t rlen = record_encrypt(2, record, sizeof(record), frame, total);
    if (rlen == 0) return -3;
    size_t sent = 0;
    while (sent < rlen) { ssize_t n = write(fd, record + sent, rlen - sent); if (n <= 0) return -4; sent += (size_t)n; }
    return 0;
}

/* ---------------- Workspace sync (M2-1) ---------------- */
struct ws_session {
    int active;
    char ws_id[64];
    int declared_files;
    unsigned long long declared_bytes;
    int received_files;
    unsigned long long received_bytes;
};

/* 提取 JSON 字符串字段值到 out（返回负失败）；处理 \\/ \\ 反转义。 */
static int ws_extract_string(const char *json, const char *field, char *out, size_t cap) {
    const char *p = strstr(json, field);
    if (!p) return -1;
    const char *c = strchr(p, ':');
    if (!c) return -2;
    c++;
    while (*c == ' ' || *c == '\t') c++;
    if (*c != '"') return -3;
    c++;
    size_t w = 0;
    while (*c && *c != '"') {
        char v = *c;
        if (v == '\\' && c[1] != 0) { c++; v = *c; }
        if (w + 1 >= cap) return -4;
        out[w++] = v;
        c++;
    }
    if (*c != '"') return -5;
    if (w == 0) return -6;
    out[w] = 0;
    return (int)w;
}

static unsigned long long ws_extract_u64(const char *json, const char *field, unsigned long long fallback) {
    const char *p = strstr(json, field);
    if (!p) return fallback;
    const char *c = strchr(p, ':');
    if (!c) return fallback;
    c++;
    while (*c == ' ' || *c == '\t') c++;
    unsigned long long value = 0;
    int digits = 0;
    while (*c >= '0' && *c <= '9' && digits < 20) { value = value * 10 + (unsigned long long)(*c - '0'); c++; digits++; }
    if (digits == 0) return fallback;
    return value;
}

/* guest workspace 路径安全：相对、不含 '..'/NUL 且不深于 32 层。 */
static int ws_path_ok(const char *rel) {
    if (!rel || !*rel) return 0;
    if (rel[0] == '/') return 0;
    size_t len = strlen(rel);
    if (len > 200) return 0;
    int depth = 1;
    for (size_t i = 0; i < len; i++) {
        char c = rel[i];
        if (c == 0) return 0;
        if (c == '/') {
            depth++;
            if (depth > 32) return 0;
            if (i + 1 < len && rel[i+1] == '.') {
                if (i + 2 < len && rel[i+2] == '.') return 0;         /* '..' */
            }
        }
        if (c == '.') {
            if (i + 1 < len && rel[i+1] == '.' && (i == 0 || rel[i-1] == '/')) return 0;
        }
    }
    return 1;
}

/* 在 /workspace 之下打开（必要时创建）rel 用于写入，**全程不跟随符号链接**。
 *
 * 背景：/workspace 对沙箱内的 workload（uid 65534）可写，而写入这里的是以 root 运行的 bootstrap。
 * 旧实现是 open("/workspace/<rel>", O_WRONLY|O_CREAT)：workload 只要在自己建的子目录里放一个
 * 指向别处的符号链接，下一次同步就会让 root 把宿主 workspace 的文件内容写到它指定的任意路径，
 * 并把目标 fchown 给 65534。内核的 protected_symlinks 只保护粘滞位目录（/workspace 本身），
 * 不保护 workload 自己创建的子目录。
 *
 * 返回 fd；任何一级是符号链接 / 不是目录、或最终对象不是「普通文件且只有一个硬链接」都返回 -1。
 * 调用方把它当作「这个文件没收到」→ wsEnd 时计数不符 → 宿主侧同步失败（fail-closed）。 */
static int ws_open_beneath(const char *rel, mode_t mode, int do_truncate) {
    char buf[224];
    size_t len = strlen(rel);
    if (len == 0 || len >= sizeof(buf)) return -1;
    memcpy(buf, rel, len + 1);
    int dirfd = open("/workspace", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dirfd < 0) return -1;
    char *component = buf;
    for (;;) {
        char *slash = strchr(component, '/');
        if (!slash) break;
        *slash = 0;
        if (component[0] == 0 || strcmp(component, ".") == 0 || strcmp(component, "..") == 0) {
            close(dirfd);
            return -1;
        }
        (void)mkdirat(dirfd, component, 0755);
        int next = openat(dirfd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(dirfd);
        if (next < 0) return -1;
        dirfd = next;
        component = slash + 1;
    }
    if (component[0] == 0 || strcmp(component, ".") == 0 || strcmp(component, "..") == 0) {
        close(dirfd);
        return -1;
    }
    /* O_NONBLOCK：若 workload 在这里放了一个 FIFO，open 不会挂住（随后的类型检查会拒绝它）。
     * 不在 open 时带 O_TRUNC：先确认对象可信，再截断。 */
    int fd = openat(dirfd, component, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode);
    close(dirfd);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1) {
        close(fd);
        return -1;
    }
    if (do_truncate && ftruncate(fd, 0) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* M68：逐级 O_NOFOLLOW 打开 /workspace 下的一个目录（不存在就建），返回目录描述符。
 * 与 ws_open_beneath 同样的走法；给需要在同一个目录里做多步操作（建临时文件、改名、删除）的调用方用。 */
static int ws_open_dir_beneath(const char *rel_dir) {
    char buf[224];
    size_t len = strlen(rel_dir);
    if (len == 0 || len >= sizeof(buf)) return -1;
    memcpy(buf, rel_dir, len + 1);
    int dirfd = open("/workspace", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dirfd < 0) return -1;
    char *component = buf;
    while (component && *component) {
        char *slash = strchr(component, '/');
        if (slash) *slash = 0;
        if (component[0] == 0 || strcmp(component, ".") == 0 || strcmp(component, "..") == 0) { close(dirfd); return -1; }
        (void)mkdirat(dirfd, component, 0755);
        int next = openat(dirfd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(dirfd);
        if (next < 0) return -1;
        dirfd = next;
        component = slash ? slash + 1 : NULL;
    }
    return dirfd;
}

/* 目录里的 `name` 可以作为下载的落点吗：不存在，或者是一个只有一个硬链接的普通文件。
 * （符号链接、FIFO、目录、多硬链接的文件都不行——与 ws_open_beneath 对已存在对象的要求相同。） */
static int ws_target_acceptable(int dirfd, const char *name) {
    struct stat st;
    if (fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) return errno == ENOENT;
    return S_ISREG(st.st_mode) && st.st_nlink == 1;
}

static int ws_emit_ack(int fd, int encrypted, uint64_t *sequence, const uint8_t *request_id,
                       const char *ws_id, int ok, const char *error) {
    char body[192];
    int n;
    if (error && *error) {
        n = snprintf(body, sizeof(body), "{\"wsId\":\"%s\",\"ok\":%s,\"error\":\"%s\"}",
                     ws_id, ok ? "true" : "false", error);
    } else {
        n = snprintf(body, sizeof(body), "{\"wsId\":\"%s\",\"ok\":%s}", ws_id, ok ? "true" : "false");
    }
    if (n <= 0 || (size_t)n >= sizeof(body)) return -1;
    return send_any_frame(fd, encrypted, 17, (*sequence)++, request_id, body, (size_t)n);
}

/* PTY manager (M1-4) */
struct pty_session {
    pid_t pid;
    int master_fd;
    unsigned int id;
};

static int pty_spawn(struct pty_session *s, char **argv, unsigned int rows, unsigned int cols, int timeout_seconds) {
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) return -1;
    if (grantpt(master) != 0 || unlockpt(master) != 0) { close(master); return -2; }
    char *slave_name = ptsname(master);
    if (!slave_name) { close(master); return -3; }
    pid_t pid = fork();
    if (pid < 0) { close(master); return -4; }
    if (pid == 0) {
        (void)signal(SIGPIPE, SIG_DFL);
        close(master);
        if (setsid() < 0) _exit(120);
        int slave = open(slave_name, O_RDWR);
        if (slave < 0) _exit(121);
        if (ioctl(slave, TIOCSCTTY, 0) != 0) _exit(122);
        struct winsize ws;
        memset(&ws, 0, sizeof(ws));
        ws.ws_row = (unsigned short)rows; ws.ws_col = (unsigned short)cols;
        (void)ioctl(slave, TIOCSWINSZ, &ws);
        dup2(slave, STDIN_FILENO);
        dup2(slave, STDOUT_FILENO);
        dup2(slave, STDERR_FILENO);
        close_fds_from(3);      /* M46：包括 slave 本身，以及继承来的控制通道 / broker 监听 socket */
        if (install_exec_hardening(timeout_seconds) != 0) _exit(126);
        execvp(argv[0], argv);
        _exit(127);
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows; ws.ws_col = (unsigned short)cols;
    (void)ioctl(master, TIOCSWINSZ, &ws);
    s->pid = pid;
    s->master_fd = master;
    s->id = 0;
    return 0;
}

static int emit_pty_event(int fd, int encrypted, uint64_t *sequence,
                          unsigned int pty_id, const char *type,
                          const uint8_t *data, size_t data_len,
                          long exit_code, long signal_code,
                          const uint8_t *request_id) {
    char json[2048];
    char hexbuf[1100];
    size_t hexlen = 0;
    if (data_len > 0) hexlen = bin_to_hex(data, data_len, hexbuf, sizeof(hexbuf));
    const char *hx = hexlen > 0 ? hexbuf : "";
    int n = snprintf(json, sizeof(json),
        "{\"ptyId\":%u,\"type\":\"%s\",\"dataHex\":\"%s\",\"exitCode\":%d,\"signal\":%d}",
        pty_id, type, hx, (int)exit_code, (int)signal_code);
    if (n <= 0 || (size_t)n >= sizeof(json)) return -1;
    return send_any_frame(fd, encrypted, 13, (*sequence)++, request_id, json, (size_t)n);
}

/* ---- Record protection (X25519 + HKDF-SHA256 + ChaChaPoly AEAD) ---- */
/* This mirrors the CryptoKit session on the host:
 *   - X25519 ephemeral key agreement (32-byte Montgomery keys)
 *   - HKDF-SHA256 with salt "deskbox-m1-tls-v1" and info "record-protection-v1"
 *   - ChaCha20-Poly1305 AEAD; nonce = direction(4) || u64be counter
 *   - record = u32be(record_length) || nonce(12) || ct_and_tag
 */
static uint8_t host_pub[32], guest_sk[32], guest_pk[32], record_key[32];
static int record_mode = 0;
static uint64_t out_ctr = 0;

static int hex_to_bin(const char *hex, size_t hex_digits, uint8_t *out, size_t out_cap) {
    if (hex_digits % 2 != 0 || out_cap < hex_digits / 2) return -1;
    for (size_t i = 0; i < hex_digits / 2; i++) {
        char buf[3] = {hex[i * 2], hex[i * 2 + 1], 0};
        char *end = NULL;
        uint16_t v = (uint16_t)strtoul(buf, &end, 16);
        if (end == buf || *end != 0 || v > 255) return -2;
        out[i] = (uint8_t)v;
    }
    return 0;
}

static int hkdf_sha256(uint8_t *okm, size_t okm_len,
                    const uint8_t *salt, size_t salt_len,
                    const uint8_t *ikm, size_t ikm_len,
                    const uint8_t *info, size_t info_len) {
    uint8_t prk[32];
    uint8_t t1[32];
    crypto_auth_hmacsha256_state st;
    crypto_auth_hmacsha256_init(&st, salt, salt_len);
    crypto_auth_hmacsha256_update(&st, ikm, ikm_len);
    crypto_auth_hmacsha256_final(&st, prk);
    crypto_auth_hmacsha256_init(&st, prk, sizeof(prk));
    crypto_auth_hmacsha256_update(&st, info, info_len);
    { uint8_t ctr = 1; crypto_auth_hmacsha256_update(&st, &ctr, 1); }
    crypto_auth_hmacsha256_final(&st, t1);
    if (okm_len > sizeof(t1)) return -1;
    memcpy(okm, t1, okm_len);
    sodium_memzero(prk, sizeof(prk));
    sodium_memzero(t1, sizeof(t1));
    return 0;
}

static int session_establish(const char *host_pub_hex) {
    if (sodium_init() < 0) return -1;
    if (hex_to_bin(host_pub_hex, 64, host_pub, sizeof(host_pub)) != 0) return -2;
    crypto_box_keypair(guest_pk, guest_sk); // X25519 ephemeral per boot
    uint8_t ikm[32];
    if (crypto_scalarmult(ikm, guest_sk, host_pub) != 0) return -3;
    static const uint8_t SALT[] = "deskbox-m1-tls-v1";
    static const uint8_t INFO[] = "record-protection-v1";
    if (hkdf_sha256(record_key, sizeof(record_key),
                    SALT, sizeof(SALT) - 1,
                    ikm, sizeof(ikm),
                    INFO, sizeof(INFO) - 1) != 0) return -4;
    sodium_memzero(ikm, sizeof(ikm));
    return 0;
}

static size_t record_encrypt(int dir, uint8_t *out, size_t out_cap,
                             const uint8_t *plaintext, size_t plaintext_len) {
    if (out_cap < 4 + 12 + plaintext_len + 16) return 0;
    uint8_t nonce[12];
    nonce[0] = dir == 1 ? 0x01 : 0x02; nonce[1] = 0; nonce[2] = 0; nonce[3] = 0;
    uint64_t ctr_be = be64(out_ctr++);
    memcpy(nonce + 4, &ctr_be, 8);
    uint32_t total = (uint32_t)(12 + plaintext_len + 16);
    uint32_t total_be = be32(total);
    memcpy(out, &total_be, 4);
    memcpy(out + 4, nonce, 12);
    size_t offset = 4 + 12;
    uint8_t mac[16];
    if (crypto_aead_chacha20poly1305_ietf_encrypt_detached(
            out + offset, mac, NULL,
            plaintext, plaintext_len, NULL, 0, NULL, nonce, record_key) != 0) return 0;
    memcpy(out + offset + plaintext_len, mac, 16);
    return offset + plaintext_len + 16;
}

static ssize_t read_full(int fd, uint8_t *buf, size_t want) {
    size_t got = 0;
    while (got < want) {
        ssize_t n = read(fd, buf + got, want - got);
        if (n <= 0) return n;
        got += (size_t)n;
    }
    return (ssize_t)got;
}

/* Receive one plaintext ControlFrame. Returns payload length or < 0. */
static ssize_t recv_frame(int fd, uint8_t *buf, size_t cap) {
    uint8_t header[36];
    ssize_t h = read_full(fd, header, sizeof(header));
    if (h != (ssize_t)sizeof(header)) return -1;
    if (be32(*(uint32_t *)(header + 0)) != 0x44425831u) return -2;
    uint32_t plen_be; memcpy(&plen_be, header + 32, 4);
    size_t paylen = be32(plen_be);
    if (paylen + 36 > cap) return -3;
    memcpy(buf, header, 36);
    ssize_t p = read_full(fd, buf + 36, paylen);
    if (p != (ssize_t)paylen) return -4;
    return (ssize_t)(36 + paylen);
}

/* ---- 在线 broker（M2-3b）：guest 内的请求入口与宿主回传的数据帧 ----
 * M42：状态与处理函数提到文件作用域，主循环和 exec 的等待循环共用。此前只有主循环处理它们，
 * 而 exec 期间主循环不转——在 exec 里调用 brokerreq 会一直卡到 exec 超时。 */
static int g_broker_listen_fd = -1;
static uint32_t next_broker_req_id = 1;
static int broker_open_fd[4] = {-1, -1, -1, -1};
static uint32_t broker_open_id[4] = {0, 0, 0, 0};
/* M43：发起请求的客户端连接（等 brokerEnd 到了再应答）与已落盘的字节数。 */
static int broker_client_fd[4] = {-1, -1, -1, -1};
static unsigned long broker_written[4] = {0, 0, 0, 0};
static time_t broker_started[4] = {0, 0, 0, 0};
/* M68：下载先写进同目录下的临时文件，成功了才改名到目标位置。
 * 此前在**收到请求时**就把目标文件打开并截断：下载被策略拒绝 / 上游 404 / 超时之后，目标位置留下一个空文件；
 * 那里原本有一个同名的好文件的话，它已经被清空了。 */
static char broker_tmp_name[4][40];
static char broker_final_name[4][200];
enum { BROKER_SLOT_MAX_SECONDS = 180 };

static void broker_reply(int cfd, const char *line) {
    if (cfd < 0) return;
    (void)send(cfd, line, strlen(line), MSG_NOSIGNAL);
    close(cfd);
}

/* M68：把临时文件改名到目标位置。0 = 成功。 */
static int broker_commit_slot(int i) {
    if (broker_open_fd[i] < 0 || broker_tmp_name[i][0] == 0) return -1;
    (void)fsync(broker_open_fd[i]);
    int dirfd = ws_open_dir_beneath("inbound");
    if (dirfd < 0) return -1;
    int rc = -1;
    /* 下载期间 workload 可能在目标位置放了别的东西：重新确认，再改名。
     * renameat 替换的是目录项本身，不会跟随目标位置上的符号链接。 */
    if (ws_target_acceptable(dirfd, broker_final_name[i])
        && renameat(dirfd, broker_tmp_name[i], dirfd, broker_final_name[i]) == 0) {
        broker_tmp_name[i][0] = 0;     /* 已经不是临时文件了：finish 不要再删 */
        rc = 0;
    }
    close(dirfd);
    return rc;
}

/* 结束一个在途请求：关文件、删掉没有转正的临时文件、应答客户端、释放槽位。 */
static void broker_finish_slot(int i, const char *reply) {
    if (broker_open_fd[i] >= 0) { (void)fsync(broker_open_fd[i]); close(broker_open_fd[i]); }
    if (broker_tmp_name[i][0] != 0) {
        int dirfd = ws_open_dir_beneath("inbound");
        if (dirfd >= 0) { (void)unlinkat(dirfd, broker_tmp_name[i], 0); close(dirfd); }
        broker_tmp_name[i][0] = 0;
    }
    broker_final_name[i][0] = 0;
    broker_reply(broker_client_fd[i], reply);
    broker_open_fd[i] = -1;
    broker_client_fd[i] = -1;
    broker_open_id[i] = 0;
    broker_written[i] = 0;
}

/* 控制通道断开 / 重连：在途的拉取不会再有结果，告诉等着的客户端。 */
static void broker_abort_all(const char *reason) {
    char line[96];
    snprintf(line, sizeof(line), "ERR %s\n", reason);
    for (int i = 0; i < 4; i++) if (broker_open_fd[i] >= 0 || broker_client_fd[i] >= 0) broker_finish_slot(i, line);
}

/* 接受一个 broker 客户端连接并处理它的一行请求。 */
static void broker_accept_one(int ctl_fd, int record_mode, uint64_t *sequence) {
    int cfd = accept4(g_broker_listen_fd, NULL, NULL, SOCK_CLOEXEC);
    if (cfd >= 0) {
        /* M42：客户端连上来却什么都不发时，不能让 bootstrap 永远卡在 recv 上（那样宿主的所有请求都得不到应答）。 */
        struct timeval tv = { .tv_sec = 0, .tv_usec = 200000 };
        (void)setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        (void)setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        char line[768];
        ssize_t n = recv(cfd, line, sizeof(line) - 1, 0);
        if (n > 0) {
            line[n] = 0;
            char *nl = strchr(line, '\n');
            if (nl) *nl = 0;
            /* 格式：GET <url>（savePath 在 guest 侧由 /workspace/inbound/ + basename(url) 决定）*/
            if (strncmp(line, "GET ", 4) == 0 && strncmp(line + 4, "http", 4) == 0 && strlen(line + 4) <= 480) {
                const char *url = line + 4;
                /* savePath: /workspace/inbound/<url basename> */
                const char *base = strrchr(url, '/');
                base = base ? base + 1 : url;
                if (!*base || strstr(base, "..")) base = "index.html";
                char save[256];
                int sn = snprintf(save, sizeof(save), "/workspace/inbound/%s", base);
                /* savePath 仅在 ws_path_ok 检查之下；inbound 目录用 mkdir -p 防御父目录缺失 */
                if (sn > 0 && (size_t)sn < sizeof(save)) {
                    /* 宿主迟迟不给结果的请求不能永久占着槽位。 */
                    struct timespec mono;
                    clock_gettime(CLOCK_MONOTONIC, &mono);
                    for (int i = 0; i < 4; i++) {
                        if ((broker_open_fd[i] >= 0 || broker_client_fd[i] >= 0)
                            && mono.tv_sec - broker_started[i] > BROKER_SLOT_MAX_SECONDS) {
                            broker_finish_slot(i, "ERR timed out waiting for the host broker\n");
                        }
                    }
                    int slot = -1;
                    for (int i = 0; i < 4; i++) if (broker_open_fd[i] < 0 && broker_client_fd[i] < 0) { slot = i; break; }
                    if (slot < 0) {
                        /* 此前槽位用完时仍然应答 OK，而数据无处可写。 */
                        broker_reply(cfd, "ERR busy: too many broker requests in flight\n");
                        return;
                    }
                    /* M37：目录逐级 O_NOFOLLOW 打开；目标位置上已有的对象必须是普通文件。
                     * M68：不再在这里打开并截断目标——写进同目录的临时文件，成功后再改名。 */
                    uint32_t req_id = next_broker_req_id++;
                    char tmp_name[40];
                    snprintf(tmp_name, sizeof(tmp_name), ".dbx-part-%u", req_id);
                    int ofd = -1;
                    int inbound = strlen(base) < sizeof(broker_final_name[0]) ? ws_open_dir_beneath("inbound") : -1;
                    if (inbound >= 0) {
                        if (ws_target_acceptable(inbound, base)) {
                            (void)unlinkat(inbound, tmp_name, 0);      /* 上一个进程留下的同名残留 */
                            ofd = openat(inbound, tmp_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
                        }
                        close(inbound);
                    }
                    if (ofd < 0) {
                        broker_reply(cfd, "ERR cannot open target under /workspace/inbound\n");
                        return;
                    }
                    (void)fchown(ofd, 65534, 65534);
                    char body[768];
                    int bn = snprintf(body, sizeof(body),
                                      "{\"reqId\":%u,\"url\":\"%s\",\"savePath\":\"%s\"}",
                                      req_id, url, save);
                    if (bn <= 0 || (size_t)bn >= sizeof(body)
                        || send_any_frame(ctl_fd, record_mode, 21, (*sequence)++, NULL, body, (size_t)bn) != 0) {
                        close(ofd);
                        int cleanup = ws_open_dir_beneath("inbound");
                        if (cleanup >= 0) { (void)unlinkat(cleanup, tmp_name, 0); close(cleanup); }
                        broker_reply(cfd, "ERR cannot reach host broker\n");
                        return;
                    }
                    /* M43：不立刻应答。连接留到 brokerEnd 到达，届时带上真实结果。 */
                    broker_open_fd[slot] = ofd;
                    snprintf(broker_tmp_name[slot], sizeof(broker_tmp_name[slot]), "%s", tmp_name);
                    snprintf(broker_final_name[slot], sizeof(broker_final_name[slot]), "%s", base);
                    broker_open_id[slot] = req_id;
                    broker_client_fd[slot] = cfd;
                    broker_written[slot] = 0;
                    broker_started[slot] = mono.tv_sec;
                    return;
                } else {
                    const char *err = "ERR bad-savepath\n";
                    (void)send(cfd, err, strlen(err), MSG_NOSIGNAL);
                }
            } else {
                const char *err = "ERR bad-request\n";
                (void)send(cfd, err, strlen(err), MSG_NOSIGNAL);
            }
        }
        close(cfd);
    }
}

/* 宿主回传的 brokerData（22）/ brokerEnd（23）。 */
static void broker_handle_frame(uint16_t kind, const char *payload) {
    uint32_t rid = (uint32_t)ws_extract_u64(payload, "\"reqId\"", 0);
    int found = -1;
    for (int i = 0; i < 4; i++) if (broker_open_fd[i] >= 0 && broker_open_id[i] == rid) { found = i; break; }
    if (found < 0) return;
    if (kind == 22) {
        uint8_t bytes[1024];
        int blen = extract_hex_field(payload, "\"dataHex\"", bytes, sizeof(bytes));
        if (blen <= 0) return;
        size_t w = 0;
        while (w < (size_t)blen) {
            ssize_t n = write(broker_open_fd[found], bytes + w, (size_t)blen - w);
            if (n <= 0) break;
            w += (size_t)n;
        }
        broker_written[found] += (unsigned long)w;
    } else if (kind == 23) {
        char line[320];
        long status = (long)ws_extract_u64(payload, "\"status\"", 0);
        if (strstr(payload, "\"ok\":true") != NULL) {
            /* M68：下载完整到齐了才把它放到目标位置。 */
            if (broker_commit_slot(found) == 0) {
                snprintf(line, sizeof(line), "OK %ld %lu\n", status, broker_written[found]);
            } else {
                snprintf(line, sizeof(line), "ERR cannot move the download into place under /workspace/inbound\n");
            }
        } else {
            /* 取出 "error":"…"（到下一个未转义的引号为止），压成一行可打印文本。 */
            char reason[240] = "fetch failed";
            const char *e = strstr(payload, "\"error\":\"");
            if (e) {
                e += 9;
                size_t o = 0;
                while (*e && o + 1 < sizeof(reason)) {
                    if (*e == '\\' && e[1]) { e++; reason[o++] = (*e == 'n' || *e == 'r' || *e == 't') ? ' ' : *e; e++; continue; }
                    if (*e == '"') break;
                    reason[o++] = ((unsigned char)*e < 0x20) ? ' ' : *e;
                    e++;
                }
                if (o > 0) reason[o] = 0;
            }
            snprintf(line, sizeof(line), "ERR %s\n", reason);
        }
        broker_finish_slot(found, line);
    }
}

/* Receive one record-protected ControlFrame. Returns payload length or < 0. */
static ssize_t recv_record(int fd, uint8_t *buf, size_t cap) {
    uint8_t lenbuf[4];
    ssize_t h = read_full(fd, lenbuf, 4);
    if (h != 4) return -1;
    uint32_t len_be; memcpy(&len_be, lenbuf, 4);
    size_t record_len = be32(len_be);
    if (record_len < 28 || record_len > (1 << 20) || 4 + record_len > cap) return -2;
    uint8_t *record = (uint8_t *)(buf);
    memcpy(record, lenbuf, 4);
    ssize_t p = read_full(fd, record + 4, record_len);
    if (p != (ssize_t)record_len) return -3;
    uint8_t *nonce = record + 4;
    uint8_t *ct = nonce + 12;
    size_t ct_len = record_len - 12;
    uint8_t plaintext[4096];
    if (ct_len > sizeof(plaintext)) return -4;
    if (crypto_aead_chacha20poly1305_ietf_decrypt(
            plaintext, NULL, NULL,
            ct, ct_len, NULL, 0, nonce, record_key) != 0) return -5;
    memcpy(buf, plaintext, ct_len - 16);
    return (ssize_t)(ct_len - 16);
}

/* Extract "hostKeyPublicHex":"<64 hex>" from HelloAck payload. */
static int extract_host_public_hex(const char *ack_payload, char *out_hex /* 65 */) {
    const char *key = strstr(ack_payload, "\"hostKeyPublicHex\"");
    if (!key) return -1;
    const char *colon = strchr(key, ':');
    if (!colon) return -2;
    colon++;
    while (*colon == ' ' || *colon == '\t') colon++;
    if (*colon != '"') return -3;
    colon++;
    size_t span = strcspn(colon, "\"");
    if (span != 64) return -4;
    memcpy(out_hex, colon, 64); out_hex[64] = 0;
    return 0;
}

#ifndef DBX_TEST_NO_MAIN
int main(void) {
    /* M42：bootstrap 往已经关闭的对端写数据时（broker 客户端提前退出、控制通道被宿主关闭），
     * 默认的 SIGPIPE 会直接杀掉 bootstrap——workload 只要在 broker 应答之前退出就能做到。
     * 忽略它，让写操作返回 EPIPE，由各处已有的错误处理接手。子进程（exec / pty）恢复默认行为。 */
    (void)signal(SIGPIPE, SIG_IGN);
    const char *diag = "Desk Box bootstrap: starting\n";
    write(STDOUT_FILENO, diag, strlen(diag));
    fsync(STDOUT_FILENO);
#ifdef DBX_TEST_BOOT_DELAY_SECONDS
    /* M60：**仅用于测试**。握手之前先等一会儿——让宿主的引导超时在「console 已经有输出」的情况下触发，
     * 用来验证超时报错里引用的是 console 的结尾。正式构建不定义这个宏，这段代码不存在。 */
    {
        const char *slow = "Desk Box bootstrap: TEST delaying the handshake\n";
        (void)write(STDOUT_FILENO, slow, strlen(slow));
        fsync(STDOUT_FILENO);
        sleep(DBX_TEST_BOOT_DELAY_SECONDS);
    }
#endif
    {
        // Deterministic PTY env setup: mount devtmpfs/devpts directly instead
        // of relying on busybox mount behavior in the handoff init.
        (void)mkdir("/dev", 0755);
        (void)mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
        (void)mkdir("/dev/pts", 0755);
        (void)mount("devpts", "/dev/pts", "devpts", 0, NULL);
        // M21：尽早挂 cgroup2，使 stats 在首个 exec 之前就有数据。
        (void)cgroup2_mount_early();
    }
    char cmd[4096] = {0};
    FILE *f = fopen("/proc/cmdline", "r");
    if (!f || !fgets(cmd, sizeof(cmd), f)) return 2;
    if (f) fclose(f);
    const char *sandbox = arg(cmd, "dbx.sandbox=");
    const char *boot = arg(cmd, "dbx.boot=");
    const char *nonce = arg(cmd, "dbx.nonce=");
    const char *manifest = arg(cmd, "dbx.manifest=");
    const char *port_s = arg(cmd, "dbx.port=");
    if (!sandbox || !boot || !nonce || !manifest) {
        const char *msg = "Desk Box bootstrap: missing cmdline identity\n";
        write(STDOUT_FILENO, msg, strlen(msg));
        fsync(STDOUT_FILENO);
        return 3;
    }
    int port = port_s ? atoi(port_s) : 1024;
    char json[2048];
    int len = snprintf(json, sizeof(json),
        "{\"sandboxID\":{\"raw\":\"%s\"},\"bootID\":{\"raw\":\"%s\"},\"bootNonce\":\"%s\",\"protocolMajor\":1,\"guestManifestDigest\":\"%s\"}",
        sandbox, boot, nonce, manifest);
    if (len <= 0 || (size_t)len >= sizeof(json)) return 4;

    /* M20：VZ save/restore 会重置 vsock 连接，宿主恢复后会等待新的握手。
     * 因此控制通道断开（含 suspend/resume 后的重置）必须重连并重发 hello，
     * 使用同一 boot/nonce（bootID 不变，proof 绑定关系因此保持一致）。 */
reconnect:
    record_mode = 0;
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);     /* M46：纵深——即便子进程忘了关，exec 也带不走 */
    if (fd < 0) {
        char msg[96]; int n = snprintf(msg, sizeof(msg), "Desk Box bootstrap: socket errno=%d\n", errno);
        write(STDOUT_FILENO, msg, (size_t)n); fsync(STDOUT_FILENO); return 5;
    }
    struct sockaddr_vm address = {0};
    address.svm_family = AF_VSOCK;
    address.svm_cid = VMADDR_CID_HOST;
    address.svm_port = (unsigned int)port;
    for (int attempt = 0; attempt < 30; attempt++) {
        if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0) break;
        if (attempt == 29) {
            char msg[96]; int n = snprintf(msg, sizeof(msg), "Desk Box bootstrap: connect errno=%d\n", errno);
            write(STDOUT_FILENO, msg, (size_t)n); fsync(STDOUT_FILENO); close(fd); return 6;
        }
        sleep(1);
    }
    if (send_frame(fd, 1, 1, json, (size_t)len) != 0) { close(fd); return 7; }
    /* Read BootstrapHelloAck as a full frame. If the host armed the TLS
     * upgrade, its payload contains "hostKeyPublicHex" and we must reply with a
     * keyExchange frame and switch the channel to AEAD records. */
    uint8_t ack_frame[4096];
    ssize_t ack_len = recv_frame(fd, ack_frame, sizeof(ack_frame));
    if (ack_len <= 0) { close(fd); return 8; }
    uint32_t ack_plen_be; memcpy(&ack_plen_be, ack_frame + 32, 4);
    size_t ack_plen = be32(ack_plen_be);
    ack_frame[36 + ack_plen] = 0;

    char host_pub_hex[65];
    uint64_t response_sequence = 2; // hello consumed sequence 1
    if (extract_host_public_hex((const char *)(ack_frame + 36), host_pub_hex) == 0) {
        if (session_establish(host_pub_hex) != 0) { close(fd); return 9; }
        // Reply with our ephemeral X25519 public key as a plaintext keyExchange
        // frame, then upgrade the transport to AEAD records.
        if (send_frame_ex(fd, 8, response_sequence++, NULL,
                          (const char *)guest_pk, 32) != 0) { close(fd); return 10; }
        record_mode = 1;
        const char *up = "Desk Box bootstrap: secure channel up\n";
        write(STDOUT_FILENO, up, strlen(up)); fsync(STDOUT_FILENO);
    } else {
        const char *up = "Desk Box bootstrap: plaintext channel (TLS upgrade disabled on host)\n";
        write(STDOUT_FILENO, up, strlen(up)); fsync(STDOUT_FILENO);
    }
    const char *done = "Desk Box bootstrap: hello sent\n";
    write(STDOUT_FILENO, done, strlen(done));
    fsync(STDOUT_FILENO);
    // Mark a successful bootstrap for the handoff rootfs. This avoids opening
    // a second control connection while still running the full init chain.
    (void)mkdir("/run", 0755);
    int marker = open("/run/deskbox-bootstrap-ok", O_CREAT | O_WRONLY, 0644);
    if (marker >= 0) close(marker);
    /* M2-3b：guest→host 在线 broker 通道。
     * 监听 /run/deskbox-broker.sock，受 guest 工作负载（默认 nobody）请求；
     * 转发 kind==21 至宿主，接受 kind==22/23 落位到 /workspace/inbound。
     */
    int broker_listen_fd = -1;
    {
        int lfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (lfd >= 0) {
            struct sockaddr_un su;
            memset(&su, 0, sizeof(su));
            su.sun_family = AF_UNIX;
            strncpy(su.sun_path, "/run/deskbox-broker.sock", sizeof(su.sun_path) - 1);
            (void)unlink(su.sun_path);
            if (bind(lfd, (struct sockaddr *)&su, sizeof(su)) == 0 && listen(lfd, 8) == 0) {
                (void)chmod(su.sun_path, 0666);
                broker_listen_fd = lfd;
                g_broker_listen_fd = lfd;
            } else {
                close(lfd);
            }
        }
    }

    struct pty_session pty = {.pid = -1, .master_fd = -1, .id = 0};
    struct ws_session ws = {.active = 0, .ws_id = {0}, .declared_files = 0, .declared_bytes = 0, .received_files = 0, .received_bytes = 0};
    uint8_t incoming[CONTROL_FRAME_MAX + 1];    /* +1：payload 之后要补一个 NUL */
    pending_clear();
    for (;;) {
        dbx_test_fault("/workspace/.dbx-test-die-idle");
#ifdef DBX_TEST_FAULTS
        /* M75：**仅用于测试**——扮演一个不停发帧的 guest，验证宿主为每台沙箱保留的状态有上限。
         *   /workspace/.dbx-test-flood-pty     一口气发 300000 条终端输出事件（没有人在取）
         *   /workspace/.dbx-test-flood-broker  一口气发 200 个 broker 请求（绕过 guest 自己的 4 个槽位） */
        if (access("/workspace/.dbx-test-flood-pty", F_OK) == 0) {
            (void)unlink("/workspace/.dbx-test-flood-pty");
            uint8_t junk[512];
            memset(junk, 'x', sizeof(junk));
            int sent = 0;
            for (; sent < 300000; sent++) {
                if (emit_pty_event(fd, record_mode, &response_sequence, 0, "output", junk, sizeof(junk), 0, 0, NULL) != 0) break;
            }
            char msg[96];
            int mn = snprintf(msg, sizeof(msg), "Desk Box bootstrap: TEST FAULT — flooded %d pty events\n", sent);
            (void)write(STDOUT_FILENO, msg, (size_t)mn);
            fsync(STDOUT_FILENO);
        }
        if (access("/workspace/.dbx-test-flood-broker", F_OK) == 0) {
            (void)unlink("/workspace/.dbx-test-flood-broker");
            int sent = 0;
            for (; sent < 200; sent++) {
                char body[256];
                int bn = snprintf(body, sizeof(body),
                                  "{\"reqId\":%d,\"url\":\"https://example.com/\",\"savePath\":\"/workspace/inbound/flood\"}", 900000 + sent);
                if (send_any_frame(fd, record_mode, 21, response_sequence++, NULL, body, (size_t)bn) != 0) break;
            }
            char msg[96];
            int mn = snprintf(msg, sizeof(msg), "Desk Box bootstrap: TEST FAULT — flooded %d broker requests\n", sent);
            (void)write(STDOUT_FILENO, msg, (size_t)mn);
            fsync(STDOUT_FILENO);
        }
#endif
        struct pollfd pfds[3];
        pfds[0].fd = fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        int nfds = 1;
        if (pty.master_fd >= 0) {
            pfds[1].fd = pty.master_fd;
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }
        int broker_slot = nfds;
        if (broker_listen_fd >= 0) {
            pfds[broker_slot].fd = broker_listen_fd;
            pfds[broker_slot].events = POLLIN;
            pfds[broker_slot].revents = 0;
            nfds++;
        }
        /* M41：exec 期间攒下的帧优先处理，不等待。 */
        int ready = poll(pfds, nfds, pending_count > 0 ? 0 : 250);
        if (ready < 0 && errno != EINTR) break;
        if (ready < 0) { for (int i = 0; i < nfds; i++) pfds[i].revents = 0; }

        /* reap the current PTY child before reading more events */
        if (pty.pid > 0) {
            int status;
            pid_t reaped = waitpid(pty.pid, &status, WNOHANG);
            if (reaped == pty.pid) {
                int exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : -1);
                int signal_code = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
                close(pty.master_fd);
                pty.master_fd = -1;
                pty.pid = -1;
                (void)emit_pty_event(fd, record_mode, &response_sequence,
                                     pty.id, "exit", NULL, 0, exit_code, signal_code, NULL);
                continue;
            }
        }

        /* guest→host 在线 broker（M2-3b）：UNIX socket 连接进来的 URL 请求。 */
        if (broker_listen_fd >= 0 && (pfds[broker_slot].revents & POLLIN)) {
            broker_accept_one(fd, record_mode, &response_sequence);
        }

        if (ready <= 0 && pending_count == 0) continue;

        /* M20：VZ restore 后旧 vsock 句柄会变成 HUP/ERR。只处理 POLLIN 会导致
         * 永久 poll 一个死 fd，从而永远不重连 —— 必须显式退出循环去重连。 */
        if (pending_count == 0 && (pfds[0].revents & (POLLHUP | POLLERR | POLLNVAL))) {
            break;
        }

        if (pending_count > 0 || (pfds[0].revents & POLLIN)) {
            ssize_t got = pending_count > 0
                ? pending_pop(incoming, CONTROL_FRAME_MAX)
                : (record_mode ? recv_record(fd, incoming, CONTROL_FRAME_MAX)
                               : recv_frame(fd, incoming, CONTROL_FRAME_MAX));
            if (got <= 0) break;
            if (got < 36) continue;
            uint16_t kind; memcpy(&kind, incoming + 6, 2);
            kind = be16(kind);
            uint32_t paylen_be; memcpy(&paylen_be, incoming + 32, 4);
            size_t paylen = be32(paylen_be);
            if (36 + paylen > (size_t)got) continue;    /* 头部声明的长度超过实际收到的：丢弃 */
            incoming[36 + paylen] = 0;
            uint8_t request_id[16];
            memcpy(request_id, incoming + 16, 16);

            if (kind == 4) {
                char rjson[4096];
                struct exec_stream stream = { .fd = fd, .encrypted = record_mode,
                                              .sequence = &response_sequence, .request_id = request_id };
                int rlen = run_exec_request((const char *)(incoming + 36), rjson, sizeof(rjson), &stream);
                if (rlen <= 0) continue;
                /* snprintf 返回的是「本应写入的长度」：转义后的输出放不进一帧时，不能把越界的长度交给发送
                 * （此前会发送失败且不应答，宿主只能等到超时）。 */
                if ((size_t)rlen >= sizeof(rjson)) {
                    rlen = snprintf(rjson, sizeof(rjson),
                        "{\"exitCode\":-1,\"stdout\":\"\",\"stderr\":\"exec response too large for one frame\"}");
                }
                (void)send_any_frame(fd, record_mode, 5, response_sequence++, request_id, rjson, (size_t)rlen);
            } else if (kind == 9) {
                char argv_storage[1024];
                char *argv[32];
                int argc2 = parse_argv((const char *)(incoming + 36), argv, 32, argv_storage, sizeof(argv_storage));
                unsigned rows = parse_small_int((const char *)(incoming + 36), "\"rows\"", 24);
                unsigned cols = parse_small_int((const char *)(incoming + 36), "\"cols\"", 80);
                if (argc2 > 0 && pty.master_fd < 0) {
                    if (pty_spawn(&pty, argv, rows, cols, 10) == 0) {
                        (void)emit_pty_event(fd, record_mode, &response_sequence, pty.id,
                                             "opened", NULL, 0, 0, 0, request_id);
                    }
                }
            } else if (kind == 10) {
                uint8_t input[1024];
                int bytes = extract_hex_field((const char *)(incoming + 36), "\"dataHex\"", input, sizeof(input));

                if (bytes > 0 && pty.master_fd >= 0) {
                    size_t written = 0;
                    while (written < (size_t)bytes) {
                        ssize_t n = write(pty.master_fd, input + written, (size_t)bytes - written);
                        if (n <= 0) break;
                        written += (size_t)n;
                    }
                }
            } else if (kind == 11) {
                if (pty.master_fd >= 0) {
                    unsigned rows = parse_small_int((const char *)(incoming + 36), "\"rows\"", 24);
                    unsigned cols = parse_small_int((const char *)(incoming + 36), "\"cols\"", 80);
                    struct winsize ws;
                    memset(&ws, 0, sizeof(ws));
                    ws.ws_row = (unsigned short)rows; ws.ws_col = (unsigned short)cols;
                    (void)ioctl(pty.master_fd, TIOCSWINSZ, &ws);
                }
            } else if (kind == 12) {
                if (pty.master_fd >= 0) {
                    close(pty.master_fd);
                    pty.master_fd = -1;
                    if (pty.pid > 0) {
                        kill(pty.pid, SIGKILL);
                        (void)waitpid(pty.pid, NULL, 0);
                    }
                    (void)emit_pty_event(fd, record_mode, &response_sequence, pty.id,
                                         "exit", NULL, 0, 137, SIGKILL, request_id);
                    pty.pid = -1;
                    pty.id = 0;
                }
            } else if (kind == 24) { /* M21 statsRequest */
                char stats_json[512];
                int slen = collect_stats_json(stats_json, sizeof(stats_json));
                if (slen > 0) {
                    (void)send_any_frame(fd, record_mode, 25, response_sequence++, request_id,
                                         stats_json, (size_t)slen);
                }
            } else if (kind == 14) { /* wsBegin */
                struct ws_session n;
                memset(&n, 0, sizeof(n));
                n.active = 1;
                if (ws_extract_string((const char *)(incoming + 36), "\"wsId\"", n.ws_id, sizeof(n.ws_id)) < 0) {
                    n.active = 0;
                } else {
                    n.declared_files = (int)parse_small_int((const char *)(incoming + 36), "\"fileCount\"", 0);
                    n.declared_bytes = ws_extract_u64((const char *)(incoming + 36), "\"totalBytes\"", 0);
                    ws = n;
                }
            } else if (kind == 15) { /* wsPut */
                if (ws.active) {
                    char rel[224];
                    uint8_t bytes[1024];
                    unsigned long long off = ws_extract_u64((const char *)(incoming + 36), "\"offset\"", 0);
                    unsigned mode = parse_small_int((const char *)(incoming + 36), "\"mode\"", 0644);
                    int rc = ws_extract_string((const char *)(incoming + 36), "\"path\"", rel, sizeof(rel));
                    int blen = (rc >= 0) ? extract_hex_field((const char *)(incoming + 36), "\"dataHex\"", bytes, sizeof(bytes)) : -1;
                    if (rc >= 0 && blen >= 0 && ws_path_ok(rel)) {
                        {
                            /* M37：逐级 O_NOFOLLOW；文件的首块（offset 0）截断旧内容——否则宿主文件变短后
                             * 重新同步，guest 里会留下旧内容的尾巴。 */
                            int ofd = ws_open_beneath(rel, (mode_t)mode, off == 0);
                            if (ofd >= 0) {
                                (void)fchown(ofd, 65534, 65534);
                                ssize_t w = (blen > 0) ? pwrite(ofd, bytes, (size_t)blen, (off_t)off) : 0;
                                (void)fsync(ofd);
                                (void)fchmod(ofd, (mode_t)mode);
                                close(ofd);
                                if (w == blen) {
                                    if (off == 0) ws.received_files += 1;  /* 一个文件的首块 */
                                    ws.received_bytes += (unsigned long long)blen;
                                }
                            }
                        }
                    }
                }
            } else if (kind == 16) { /* wsEnd */
                if (ws.active) {
                    char rel[64];
                    int rc = ws_extract_string((const char *)(incoming + 36), "\"wsId\"", rel, sizeof(rel));
                    int ok = (rc > 0) && (strcmp(rel, ws.ws_id) == 0)
                           && (ws.received_files == ws.declared_files);
                    char msg[96];
                    if (ok) { msg[0] = 0; }
                    else { snprintf(msg, sizeof(msg), "mismatch got=%d/%d bytes=%llu/%llu", ws.received_files, ws.declared_files, ws.received_bytes, ws.declared_bytes); }
                    (void)ws_emit_ack(fd, record_mode, &response_sequence, request_id, ws.ws_id, ok, ok ? NULL : msg);
                    if (ok) {
                        char line[160];
                        int n = snprintf(line, sizeof(line), "Desk Box ws: synced %d files %llu bytes (wsId=%s)\\n",
                                         ws.received_files, ws.received_bytes, ws.ws_id);
                        if (n > 0) { write(STDOUT_FILENO, line, (size_t)n); fsync(STDOUT_FILENO); }
                    }
                    memset(&ws, 0, sizeof(ws));
                }
            } else if (kind == 22 || kind == 23) { /* brokerData / brokerEnd */
                broker_handle_frame(kind, (const char *)(incoming + 36));
            }
        }

        if (nfds >= 2 && pty.master_fd >= 0 && (pfds[1].revents & POLLIN)) {
            uint8_t outbuf[512];
            ssize_t out = read(pty.master_fd, outbuf, sizeof(outbuf));
            if (out > 0) {
                (void)emit_pty_event(fd, record_mode, &response_sequence, pty.id,
                                     "output", outbuf, (size_t)out, 0, 0, NULL);
            }
        }
    }
    close(fd);
    broker_abort_all("control channel reset");
    /* 控制通道断开：重置本地会话状态后重连（PTY 会话不跨重连保留）。 */
    if (pty.master_fd >= 0) {
        close(pty.master_fd);
        pty.master_fd = -1;
        pty.pid = -1;
    }
    {
        const char *lost = "Desk Box bootstrap: control channel lost, reconnecting\n";
        write(STDOUT_FILENO, lost, strlen(lost));
        fsync(STDOUT_FILENO);
    }
    dbx_test_fault_no_reconnect();
    sleep(1);
    goto reconnect;
}
#endif // DBX_TEST_NO_MAIN
