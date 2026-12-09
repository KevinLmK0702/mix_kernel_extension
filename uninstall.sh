#!/system/bin/sh
# ============================================================================
# fps_boost_ctl 卸载钩子（KernelSU / Magisk 通用）
#   管理器里删除模块后，下次开机时由管理器执行本脚本：
#   停掉还在跑的守护进程，并删除 /data/adb 下的配置、状态和日志文件
# ============================================================================

PIDF=/data/adb/fps_boost_ctl.pid
if [ -f "$PIDF" ]; then
    pid=$(cat "$PIDF" 2>/dev/null)
    case "$pid" in
        ''|*[!0-9]*) ;;
        *) kill "$pid" 2>/dev/null ;;
    esac
fi

rm -f /data/adb/fps_boost_ctl.conf \
      /data/adb/fps_boost_ctl.opts \
      /data/adb/fps_boost_ctl.mode \
      /data/adb/fps_boost_ctl.state \
      /data/adb/fps_boost_ctl.log \
      /data/adb/fps_boost_ctl.log.tmp \
      /data/adb/fps_boost_ctl.pid
