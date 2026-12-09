# ============================================================================
# fps_boost_ctl · 守护脚本公共库
#
# 由 bin/fps_boost_d.sh 用 `.` 引入。职责：
#   路径常量 / 日志 / 读写内核节点 / 配置（profiles·opts·mode）解析与合并 /
#   模式预设 / governor 与 rtg_boost_freq 固定 / 前台渲染进程识别
#
# 只用 busybox sh 的 POSIX 子集，不依赖 bash。
# ============================================================================

FB_PROC=/proc/fps_boost
FB_CONF=/data/adb/fps_boost_ctl.conf
FB_OPTS=/data/adb/fps_boost_ctl.opts
FB_MODE=/data/adb/fps_boost_ctl.mode
FB_STATE=/data/adb/fps_boost_ctl.state
FB_LOG=/data/adb/fps_boost_ctl.log
FB_PID=/data/adb/fps_boost_ctl.pid
FB_INTERVAL=${FPS_BOOST_CTL_INTERVAL:-1}   # 轮询周期（秒）
FB_PIN_EVERY=5                             # governor / rtg_boost_freq 校验间隔
FB_DUMPSYS_EVERY=30                        # dumpsys 回退的最小间隔（很贵，尽量少用）

# ---------------------------------------------------------------- 基础
fb_log() {
    [ -f "$FB_LOG" ] || echo "# fps_boost_ctl daemon log" > "$FB_LOG"
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$FB_LOG"
    if [ "$(wc -l < "$FB_LOG" 2>/dev/null || echo 0)" -gt 400 ]; then
        tail -n 200 "$FB_LOG" > "$FB_LOG.tmp" 2>/dev/null && mv -f "$FB_LOG.tmp" "$FB_LOG"
    fi
}

# 写内核节点。节点不存在（旧内核没有 floor_pct 等新节点）时静默跳过：
# 否则 shell 先报 "can't create" 再处理 2>/dev/null，错误会刷进守护日志
fb_wb() { [ -n "$2" ] && [ -e "$FB_PROC/$1" ] && echo "$2" > "$FB_PROC/$1" 2>/dev/null; }
fb_knob() { cat "$FB_PROC/$1" 2>/dev/null | tr -d ' \r\n'; }           # 读内核节点
fb_mtime() { stat -c %Y "$1" 2>/dev/null || echo 0; }                  # 文件 mtime
fb_policies() { ls -d /sys/devices/system/cpu/cpufreq/policy* 2>/dev/null; }

# ------------------------------------------------------- 每应用 profile
# 语法: <包名|*|!包名> <target_fps> <margin_fps> <boost_pct> <hold_ms> [rtg_id]
#       包名 = 精确匹配（优先于 *）；* = 全局默认；!包名 = 黑名单（不接管）
#       target_fps 可写档位列表 60,90,120；字段写 "-" = 沿用模式/opts 的值
# 输出: "<t> <m> <pct> <hold> <rtg> <命中的键>"；黑名单输出 "__excluded__ ..."
fb_profile_for() {
    local want="$1" p t m pct hold rtg star="" starp=""
    [ -z "$want" ] && want="*"
    while read -r p t m pct hold rtg; do
        case "$p" in ''|\#*) continue ;; esac
        case "$p" in
            '!'*)
                [ "$p" = "!$want" ] && { echo "__excluded__ - - - - $p"; return 0; }
                continue ;;
        esac
        # 精确匹配优先：即使 * 行写在前头，应用自己的行也能生效
        if [ "$p" = "$want" ]; then
            echo "$t $m $pct $hold $rtg $p"
            return 0
        fi
        [ "$p" = "*" ] && [ -z "$starp" ] && { star="$t $m $pct $hold $rtg"; starp="*"; }
    done < "$FB_CONF"
    [ -n "$starp" ] && { echo "$star $starp"; return 0; }
    return 1
}

fb_apply_profile() {   # $1..$5 = target margin pct hold rtg；$6 = 命中的键
    local t="$1" m="$2" pct="$3" hold="$4" rtg="$5" key="$6"

    # 黑名单：这个应用完全不接管
    if [ "$t" = "__excluded__" ]; then
        fb_wb enable 0
        fb_log "profile: $key 在黑名单里 -> enable 0"
        return 0
    fi
    # only_listed=1：没被显式列出的应用不主动接管（* 只提供参数默认值）
    if [ "${FB_ONLY_LISTED:-0}" = "1" ] && [ "$key" = "*" ]; then
        fb_wb enable 0
        return 0
    fi
    case "$t" in
        "-"|"") ;;
        *[,/]*) fb_wb target_fps_list "$(echo "$t" | tr ',/' '  ')" ;;
        *)      fb_wb target_fps "$t" ;;
    esac
    [ "$m" = "-" ]    || fb_wb margin_fps "$m"
    [ "$pct" = "-" ]  || fb_wb boost_pct "$pct"
    [ "$hold" = "-" ] || fb_wb hold_ms "$hold"
    [ "$rtg" = "-" ]  || fb_wb rtg_id "$rtg"
    fb_wb enable 1
}

# ------------------------------------------------------------ 模式预设
# 优先级：模式预设 < opts.conf < profile 行
#
# 内核里两档提频是分开的：
#   boost_pct = walt governor 的提频目标（hispeed / rtg_boost），每次掉帧都用
#   floor_pct = cpufreq 最低频地板，只在实测帧率 < 目标 85% 时、且只在 RTG
#               活跃的 cluster 上才启用（严重掉帧的升级档）
# 旧版 boost_pct 同时决定地板，所以模式里的「强度」要同时给出两个值。
fb_apply_mode() {
    local m="$1" pct hold graded rtg floor
    case "$m" in
        powersave)   pct=45;  floor=60;  hold=150; graded=0; rtg=1 ;;
        performance) pct=80;  floor=90;  hold=400; graded=1; rtg=2 ;;
        fast)        pct=100; floor=100; hold=600; graded=1; rtg=2 ;;
        *)           pct=60;  floor=80;  hold=250; graded=1; rtg=2; m=balance ;;
    esac
    fb_wb boost_pct "$pct"
    fb_wb floor_pct "$floor"
    fb_wb hold_ms   "$hold"
    fb_wb graded    "$graded"
    fb_wb rtg_mode  "$rtg"
    FB_CUR_MODE="$m"
    fb_log "mode=$m pct=$pct floor_pct=$floor hold=$hold graded=$graded rtg_mode=$rtg"
}

# ---------------------------------------------------------- 全局选项
# 可用键: rtg_id rtg_mode floor_en floor_pct graded ged_target sample_ms
#         target_fps margin_fps boost_pct hold_ms enable
#         only_listed <0|1>  governor <walt|keep>  rtg_boost_freq <kHz|max>
#         rtg_pid <pid|0>  rtg_pid_auto <0|1>
#         walt_<tunable> <value>   → 各 policy 的 /sys/.../policyN/walt/<tunable>
#           常用: walt_auto_boost walt_pl walt_hispeed_freq walt_hispeed_load
#                 walt_boost walt_adaptive_low_freq walt_adaptive_high_freq
#           值 "max" = 该 cluster 的最高频；auto_boost=1 时 hispeed_freq /
#           rtg_boost_freq 为 0 表示用内核算好的每 cluster 默认值
#
# 这些键先整文件读出来再用：rtg_boost_freq / walt_* 要在 governor 落地之后才能写
# （walt 的 tunable 目录只在它被选中时存在），而键在用户文件里的先后顺序不定。
fb_apply_opts() {
    local k v
    [ -f "$FB_OPTS" ] || return 0

    FB_GOV_WANT=""
    FB_RTGB_WANT=""
    FB_ONLY_LISTED=0
    FB_RTGPID_WANT=""
    FB_RTGPID_AUTO=1
    FB_WALT_PINS=""
    while read -r k v; do
        case "$k" in ''|\#*) continue ;; esac
        case "$k" in
            governor)       FB_GOV_WANT="$v" ;;
            rtg_boost_freq) FB_RTGB_WANT="$v" ;;
            only_listed)    FB_ONLY_LISTED="${v:-0}" ;;
            rtg_pid)        FB_RTGPID_WANT="$v" ;;
            rtg_pid_auto)   FB_RTGPID_AUTO="${v:-1}" ;;
            walt_*)         FB_WALT_PINS="$FB_WALT_PINS${k#walt_} $v
" ;;
        esac
    done < "$FB_OPTS"

    # governor 按配置固定：默认 walt（本仓库已把 WALT 设为内核默认，固定只是
    # 防 MTK perfmgr 把某些 policy 切回 schedutil）。
    # rtg_boost_freq 是可选项，没设时 RTG 只挂组、不改频率。
    [ -n "$FB_GOV_WANT" ]  && fb_set_governor "$FB_GOV_WANT"
    [ -n "$FB_RTGB_WANT" ] && fb_set_rtgb "$FB_RTGB_WANT"

    # WALT tunables：必须在 governor 生效后写（目录那时才存在）
    fb_pin_walt_pins

    if [ "$FB_GOV_WANT" = "walt" ]; then
        if [ -n "$FB_RTGB_WANT" ]; then
            fb_log "opts: rtg_boost_freq=$FB_RTGB_WANT 手填已固定 -> 不跟随内核自动值（提频期间按 boost_pct 接管对它无效）"
        else
            fb_log "opts: governor=walt 已固定；rtg_boost_freq 未设 -> 内核每 cluster 默认（70% of max），提频期间按 boost_pct 接管 hispeed/rtg"
        fi
        case "$FB_WALT_PINS" in
            *"hispeed_freq "[0-9A-Za-z]*)
                fb_log "opts: hispeed_freq 手填已固定 -> hispeed 不跟随内核自动值（同上）" ;;
        esac
    fi

    while read -r k v; do
        case "$k" in ''|\#*) continue ;; esac
        case "$k" in
            enable|target_fps|margin_fps|boost_pct|hold_ms|sample_ms|\
            rtg_id|rtg_mode|floor_en|floor_pct|graded|ged_target)
                            fb_wb "$k" "$v" ;;
        esac
    done < "$FB_OPTS"
}

# ------------------------------------- 固定 governor / RTG 目标频点
# 只在当前值不同时才写，避免重选 governor 把 tunable 冲掉
fb_set_governor() {
    local g="$1" d cur
    [ -n "$g" ] || return 0
    [ "$g" = "keep" ] && return 0
    for d in $(fb_policies); do
        grep -qw "$g" "$d/scaling_available_governors" 2>/dev/null || continue
        cur=$(cat "$d/scaling_governor" 2>/dev/null)
        [ "$cur" = "$g" ] || echo "$g" > "$d/scaling_governor" 2>/dev/null
    done
}

fb_set_rtgb() {
    local v="$1" d f cur
    [ -n "$v" ] || return 0
    for d in $(fb_policies); do
        [ -f "$d/walt/rtg_boost_freq" ] || continue
        f="$v"
        [ "$v" = "max" ] && f=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
        [ -n "$f" ] || continue
        cur=$(cat "$d/walt/rtg_boost_freq" 2>/dev/null)
        [ "$cur" = "$f" ] || echo "$f" > "$d/walt/rtg_boost_freq" 2>/dev/null
    done
}

# ------------------------------------------- WALT governor tunables
# 通用写入器：<name> 对应 /sys/devices/system/cpu/cpufreq/policyN/walt/<name>
# 值 "max" 换算成该 cluster 自己的最高频（各 cluster 用各自己的）
# 目录不存在（governor 不是 walt）时静默跳过
fb_set_walt_tunable() {
    local name="$1" val="$2" d f cur
    [ -n "$name" ] || return 0
    for d in $(fb_policies); do
        [ -f "$d/walt/$name" ] || continue
        f="$val"
        [ "$val" = "max" ] && f=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
        [ -n "$f" ] || continue
        cur=$(cat "$d/walt/$name" 2>/dev/null)
        [ "$cur" = "$f" ] || echo "$f" > "$d/walt/$name" 2>/dev/null
    done
}

# 重放 FB_WALT_PINS（每行 "<name> <value>"）。governor 被重选会重建 tunable，
# 所以这一条要跟着 governor / rtg_boost_freq 一起周期保持。
fb_pin_walt_pins() {
    local n v
    [ -n "$FB_WALT_PINS" ] || return 0
    while read -r n v; do
        [ -n "$n" ] && fb_set_walt_tunable "$n" "$v"
    done <<EOF
$FB_WALT_PINS
EOF
}

# ------------------------------------------- 配置合并（跨版本升级）
fb_merge_configs() {
    local k v
    if [ -f "$MODDIR/conf/opts.conf" ]; then
        while read -r k v; do
            case "$k" in ''|\#*) continue ;; esac
            awk -v k="$k" '{sub(/#.*/,"")} $1==k{f=1} END{exit !f}' "$FB_OPTS" 2>/dev/null && continue
            echo "$k $v" >> "$FB_OPTS"
            fb_log "merge opts: +$k $v"
        done < "$MODDIR/conf/opts.conf"
    fi
    grep -q "^[[:space:]]*\*" "$FB_CONF" 2>/dev/null || {
        printf '# merged: default line added by fps_boost_ctl\n* 60 3 - - 1\n' >> "$FB_CONF"
        fb_log "merge profiles: +default line"
    }
    # 旧版出厂默认行 → 新默认行；用户改过任何字符的行不动
    #   * 60 1 60 250  (≤ v2.0)
    #   * 60 1 - - 1   (≤ v2.1)：内核按 EMA 判掉帧，60fps 下 1 帧裕量比 EMA 抖动还小，
    #                   容易误触发；内核默认已改为 3，这里跟着改
    # 不用 \| 交替：toybox / busybox 的基本正则不一定支持，逐个旧值匹配
    local old
    for old in '60 250' '- - 1'; do
        grep -qx "[[:space:]]*\* 60 1 $old[[:space:]]*" "$FB_CONF" 2>/dev/null || continue
        sed -i "s/^[[:space:]]*\* 60 1 $old[[:space:]]*\$/* 60 3 - - 1/" "$FB_CONF"
        fb_log "merge profiles: default line '* 60 1 $old' -> * 60 3 - - 1"
    done
}

# ------------------------------------------------- 前台渲染进程识别
# 结果统一放在全局 $FB_PKG（不用 $(...) 取返回值：子 shell 里写的限频状态
# 会丢，旧版因此每秒都真的跑一次 dumpsys；顺带也省掉一次 fork）
FB_PKG=""

# 首选：内核正在跟踪的 pid → /proc/<pid>/cmdline（快，且正是被调度的那个进程）
fb_kernel_pkg() {
    local pid pkg
    FB_PKG=""
    pid=$(fb_knob pid)
    case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
    pkg=$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' '\n' | head -n1)
    [ -n "$pkg" ] || return 1
    FB_PKG="${pkg%%:*}"      # 去掉 :remote 之类的后缀
    return 0
}

# 回退：dumpsys（昂贵，限频）
fb_dumpsys_pkg() {
    local now p
    FB_PKG=""
    now=$(date +%s)
    [ "$((now - ${FB_LAST_DUMPSYS:-0}))" -lt "$FB_DUMPSYS_EVERY" ] && return 1
    FB_LAST_DUMPSYS=$now
    p=$(dumpsys window 2>/dev/null | sed -n 's/.*mCurrentFocus=.*{ *\([^/ ]*\)\/.*/\1/p' | head -n1)
    [ -z "$p" ] && p=$(dumpsys activity activities 2>/dev/null | sed -n 's/.*mResumedActivity.*{ *\([^/ ]*\)\/.*/\1/p' | head -n1)
    [ -n "$p" ] || return 1
    FB_PKG="$p"
    return 0
}

fb_foreground_pkg() {
    fb_kernel_pkg && return 0        # 快路径：内核正在跟踪的渲染进程
    # 回退很贵（要起 dumpsys 进程，跑分时会影响成绩），所以只在模块确实开着
    # 的时候才做，且限频 30s
    [ "$(fb_knob enable)" = "1" ] || return 0
    fb_dumpsys_pkg
}

# ------------------------------------------------- rtg_pid 兜底
# 内核的 rtg_pid 是给「GED 不上报渲染 pid」的场景用的：内核只用它来挂 WALT 关联
# 线程组，真正抬频与否由 walt governor 的 rtg_boost_freq + 组负载决定。
#
# 内核的两种挂组方式：
#   rtg_pid = 0  → 用 GED 上报的进程，内核自己挑 WALT demand 最高的 3 个线程挂组，
#                  每 1s 重选一次（RenderThread / 游戏渲染线程会被自动选中）
#   rtg_pid ≠ 0  → 当作「线程 id」，只挂这一个线程，不再重选
# 所以兜底写主进程 pid 只会把主线程挂进组（主线程往往不是渲染负载），这里改为
# 在该进程的线程里找渲染线程的 tid。
#
# 规则：
#   - opts 里显式写了 rtg_pid 且非 0 → 手动值优先（不自动覆盖；应填渲染线程 tid）
#   - 否则 rtg_pid_auto=1 时：内核自己在跟踪（status 的 pid 非 0）就交回给内核
#     （写 0，让它自己挑线程）；内核没在跟踪才用包名反查渲染线程 tid 填上
FB_RTGPID_EVERY=5          # 包名反查 /proc 的最小间隔（秒，兜底时才用）

# 渲染线程名，按优先级：Unity 的 GPU 提交线程 / UE 的 RHI 与游戏线程 / HWUI
FB_RENDER_COMMS="UnityGfxDeviceW RHIThread GameThread UnityMain RenderThread"

# 在进程 $1 的线程里找渲染线程 tid；都找不到就回退成主进程 pid 本身
fb_render_tid() {
    local pid="$1" want t c
    for want in $FB_RENDER_COMMS; do
        for t in /proc/"$pid"/task/[0-9]*; do
            # 先判可读：线程可能刚退出，glob 也可能没匹配到（字面量路径）
            [ -r "$t/comm" ] || continue
            read -r c < "$t/comm" || continue
            [ "$c" = "$want" ] && { echo "${t##*/}"; return 0; }
        done
    done
    echo "$pid"
}

# 用 /proc 扫出包名对应的主进程 pid（cmdline 首段精确匹配，排除 :remote 等）
fb_pkg_main_pid() {
    local want="$1" d cmd p
    [ -n "$want" ] || return 1
    for d in /proc/[0-9]*; do
        [ -r "$d/cmdline" ] || continue
        cmd=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null | head -n1)
        [ "$cmd" = "$want" ] || continue
        p=${d#/proc/}
        echo "$p"
        return 0
    done
    return 1
}

fb_sync_rtg_pid() {
    local kpid cur p t now

    # 手动值优先
    if [ -n "${FB_RTGPID_WANT:-}" ] && [ "$FB_RTGPID_WANT" != "0" ]; then
        cur=$(fb_knob rtg_pid)
        [ "$cur" = "$FB_RTGPID_WANT" ] || fb_wb rtg_pid "$FB_RTGPID_WANT"
        return 0
    fi
    [ "${FB_RTGPID_AUTO:-1}" = "1" ] || return 0

    kpid=$(fb_knob pid)
    if [ -n "$kpid" ] && [ "$kpid" != "0" ]; then
        # 内核自己在跟踪渲染进程 → 让 rtg_pid 归零，继续用 GED 的 pid
        [ "$(fb_knob rtg_pid)" = "0" ] || fb_wb rtg_pid 0
        return 0
    fi

    # 内核没在跟踪（GED 静默 / 只有显示路径帧源）：用前台包名兜底
    [ -n "$FB_PKG" ] || return 0
    now=$(date +%s)
    [ "$((now - ${FB_LAST_RTGPID:-0}))" -lt "$FB_RTGPID_EVERY" ] && return 0
    FB_LAST_RTGPID=$now
    p=$(fb_pkg_main_pid "$FB_PKG") || return 0
    [ -n "$p" ] || return 0
    t=$(fb_render_tid "$p")
    [ -n "$t" ] || return 0
    [ "$(fb_knob rtg_pid)" = "$t" ] || {
        fb_wb rtg_pid "$t"
        if [ "$t" = "$p" ]; then
            fb_log "rtg_pid auto -> $t ($FB_PKG 主线程；没找到渲染线程)"
        else
            fb_log "rtg_pid auto -> $t ($FB_PKG 渲染线程 $(cat /proc/"$p"/task/"$t"/comm 2>/dev/null))"
        fi
    }
}

# -------------------------------------------------- 变更检测（只 stat）
# 用法: fb_watch <文件> <变量前缀>；返回 0 = 变了，1 = 没变
fb_watch() {
    eval "local last=\${${2}_MTIME:-0}"
    local now
    now=$(fb_mtime "$1")
    if [ "$now" != "$last" ]; then
        eval "${2}_MTIME=$now"
        return 0
    fi
    return 1
}

# ------------------------------------------------------------ 提频事件日志
# 内核 /proc/fps_boost/status 每行是 "<key><若干空格>: <value>"（见内核
# fb_status_show），所以 IFS=: 切一刀就够，值前那个空格用 ${val# } 去掉。
# 这里用 shell 内建 read 一次读完再 case 匹配，不额外 fork（每秒都要跑）。
fb_status_scan() {
    local key val m mins="" floors="" fl hs rtg

    FB_S_FLOORPCT=""
    FB_S_FLOORS=""
    FB_S_BOOSTING=""
    FB_S_PCT=""
    FB_S_FPS=""
    FB_S_EV=""
    FB_S_CAPPED=""
    FB_S_FOREIGN=""
    FB_S_MINS=""
    FB_S_WALTPCT=""
    FB_S_WALTHS=""
    FB_S_WALTRTG=""
    FB_S_ED=""
    FB_S_EDHITS=""

    [ -r "$FB_PROC/status" ] || return 1

    while IFS=: read -r key val; do
        case "$key" in
            boosting*)     FB_S_BOOSTING=${val# } ;;
            cur_pct*)      FB_S_PCT=${val# } ;;
            ema_fps*)      FB_S_FPS=${val# } ;;
            boost_events*) FB_S_EV=${val# } ;;
            capped_event*) FB_S_CAPPED=${val# } ;;
            foreign_evt*)  FB_S_FOREIGN=${val# } ;;
            floor_pct*)    FB_S_FLOORPCT=${val# } ;;
            policy[0-9]*)
                # "min=<生效最低频> max=… user_min=… floor=<本模块地板> base=…"
                # 取最短前缀，命中的是第一个 min=；floor=0 = 这个 cluster 没被抬地板
                m=${val#*min=}
                mins="$mins${m%% *}/"
                case "$val" in
                    *floor=*) fl=${val#*floor=}; floors="$floors${fl%% *}/" ;;
                esac ;;
            walt_boost*)   # "hispeed_pct=60 rtg_pct=60"（0/0 = 用内核每簇默认）
                FB_S_WALTPCT=${val#*hispeed_pct=}
                FB_S_WALTPCT=${FB_S_WALTPCT%% *} ;;
            waltpolicy[0-9]*)
                # "hispeed=1280 rtg_boost=1280"，每 cluster 一行 -> 两个列表
                hs=${val#*hispeed=}; hs=${hs%% *}
                rtg=${val#*rtg_boost=}; rtg=${rtg%% *}
                FB_S_WALTHS="$FB_S_WALTHS$hs,"
                FB_S_WALTRTG="$FB_S_WALTRTG$rtg," ;;
            early_det*)    FB_S_ED=${val# } ;;
            early_hits*)   FB_S_EDHITS=${val# } ;;
        esac
    done < "$FB_PROC/status"

    FB_S_MINS=${mins%/}
    FB_S_FLOORS=${floors%/}
    FB_S_WALTHS=${FB_S_WALTHS%,}
    FB_S_WALTRTG=${FB_S_WALTRTG%,}
    return 0
}

# WALT 耦合摘要（写日志用）：提频目标归谁定 / 当前生效频点 / 早判状态。
# 依赖 fb_status_scan 刚填好的 FB_S_*；内核旧版没有这些字段时输出空串。
fb_walt_coupling() {
    local s

    case "${FB_S_WALTPCT:-}" in
        ''|*[!0-9]*) return 0 ;;
        0) s="walt目标=内核默认" ;;
        *) s="walt目标=boost_pct ${FB_S_WALTPCT}% 接管" ;;
    esac

    [ -n "${FB_S_WALTHS:-}" ] && s="$s hs=${FB_S_WALTHS}"
    [ -n "${FB_S_WALTRTG:-}" ] && s="$s rtg=${FB_S_WALTRTG}"
    # 地板是升级档：只有严重掉帧（< 目标 85%）且 RTG 活跃的 cluster 才会非 0
    case "${FB_S_FLOORS:-}" in
        '') ;;
        *[1-9]*) s="$s 地板=${FB_S_FLOORS}（${FB_S_FLOORPCT:-?}%）" ;;
        *) s="$s 地板=未启用" ;;
    esac
    # 内核只在 boosting 期间接管早判，空闲时还给 governor
    case "${FB_S_ED:-}" in
        0) s="$s ED=关（提频中由本模块接管）" ;;
        1) s="$s ED=开" ;;
    esac
    case "${FB_S_EDHITS:-}" in
        ''|0) ;;
        *) s="$s ED命中=${FB_S_EDHITS}" ;;
    esac

    printf '%s' "$s"
}

# 只在 boosting 0->1 / 1->0 时各写一条日志（每秒都写会把 400 行的日志刷爆）：
#   提频开始 … 本次抬到的频率 min / 当前 fps / 提频百分比 / 累计第几次
#   提频结束 … 持续多久 / 峰值 min / 累计次数 / 热控压制与外部改频次数
# 掉帧只持续几百毫秒（短于一个轮询周期）时抓不到边沿，用 boost_events 的增量兜底
# 补记，攒到 5 次或 30s 才写一条。
FB_BOOST_ON=""          # 上一次采到的 boosting（"" = 还没采过）
FB_BOOST_SINCE=0        # 本轮提频的起始时间
FB_BOOST_PKG=""         # 本轮提频时的前台包名
FB_BOOST_PEAK=""        # 本轮见过的最大 min 组合
FB_BOOST_EV_PREV=""     # 上一次的 boost_events（算增量用）
FB_BOOST_MISSED=0       # 没抓到边沿、待补记的次数
FB_BOOST_MISSED_T=0     # 上次补记时间（限频）

fb_boost_log_tick() {
    local now elapsed d

    fb_status_scan || return 0
    case "$FB_S_BOOSTING" in ''|*[!0-9]*) return 0 ;; esac

    now=$(date +%s)

    if [ "$FB_S_BOOSTING" != "$FB_BOOST_ON" ]; then
        if [ "$FB_S_BOOSTING" = "1" ]; then
            FB_BOOST_SINCE=$now
            FB_BOOST_PKG="${FB_PKG:-?}"
            FB_BOOST_PEAK="$FB_S_MINS"
            fb_log "提频开始 pkg=$FB_BOOST_PKG fps=${FB_S_FPS:-0} pct=${FB_S_PCT:-0}% min=${FB_S_MINS:-?} 第 ${FB_S_EV:-0} 次 · $(fb_walt_coupling)"
        elif [ "$FB_BOOST_ON" = "1" ]; then
            elapsed=$((now - ${FB_BOOST_SINCE:-0}))
            [ "$elapsed" -lt 0 ] && elapsed=0
            fb_log "提频结束 持续 ${elapsed}s pkg=${FB_BOOST_PKG:-?} fps=${FB_S_FPS:-0} 峰值 min=${FB_BOOST_PEAK:-?} 累计 ${FB_S_EV:-0} 次 · 热控 ${FB_S_CAPPED:-0} / 外部 ${FB_S_FOREIGN:-0} · $(fb_walt_coupling)"
        fi
        FB_BOOST_ON="$FB_S_BOOSTING"
    elif [ "$FB_S_BOOSTING" = "1" ] && [ -n "$FB_S_MINS" ] && [ "$FB_S_MINS" != "$FB_BOOST_PEAK" ]; then
        # 提频过程中频率又被抬高：只记峰值，不再写日志
        FB_BOOST_PEAK="$FB_S_MINS"
    fi

    # 提频期间不累计：持续提频时 boost_events 每次重新触发都会 +1，那不是"漏记"
    if [ "$FB_S_BOOSTING" != "1" ]; then
        d=0
        case "$FB_S_EV" in
            ''|*[!0-9]*) ;;
            *)
                case "$FB_BOOST_EV_PREV" in
                    ''|*[!0-9]*) ;;
                    *) d=$((FB_S_EV - FB_BOOST_EV_PREV)) ;;
                esac ;;
        esac
        if [ "$d" -gt 0 ]; then
            FB_BOOST_MISSED=$((FB_BOOST_MISSED + d))
        fi
        if [ "$FB_BOOST_MISSED" -gt 0 ]; then
            if [ "$FB_BOOST_MISSED" -ge 5 ] || [ "$((now - FB_BOOST_MISSED_T))" -ge 30 ]; then
                FB_BOOST_MISSED_T=$now
                fb_log "提频(瞬时) 漏记 $FB_BOOST_MISSED 次起止 · fps=${FB_S_FPS:-0} pct=${FB_S_PCT:-0}% min=${FB_S_MINS:-?} 累计 ${FB_S_EV:-0} 次"
                FB_BOOST_MISSED=0
            fi
        fi
    fi
    FB_BOOST_EV_PREV="$FB_S_EV"
}
