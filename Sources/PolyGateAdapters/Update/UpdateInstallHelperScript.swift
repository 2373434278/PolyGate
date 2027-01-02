import Foundation

/// 固定 `/bin/sh` 辅助安装脚本内容。
///
/// 脚本由当前用户运行，不提权；等待旧进程退出后在目标 `.app` 同目录复制、二次校验、
/// 备份、替换并启动新应用。新应用必须写入匹配版本的启动确认标记后脚本才判定成功并清理
/// 旧应用备份；超时未确认、启动后退出或从未观察到进程时终止新进程、恢复旧应用并写回
/// 固定失败代码。结果文件通过同目录临时文件原子替换写入，避免新进程读取到半写内容。
/// 所有系统工具都使用绝对路径，参数通过位置参数传入，不拼接用户输入执行。
public enum UpdateInstallHelperScript {
    /// 脚本源码常量。
    ///
    /// 位置参数：`$1` 暂存应用路径、`$2` 目标应用路径、`$3` 旧进程 PID、
    /// `$4` 结果文件路径、`$5` 目标版本；可选 `$6` 启动命令（默认 `/usr/bin/open`）、
    /// `$7` 确认等待 tick 数（默认 600，按 10 tick = 1 秒换算为 60 秒墙钟超时）、`$8`
    /// 新进程首次出现观察 tick 数（默认 300，按 10 tick = 1 秒换算为 30 秒墙钟超时）。
    /// 生产调用始终只传 5 个参数。
    public static let source = """
    #!/bin/sh
    set -u

    STAGED="$1"
    TARGET="$2"
    PID="$3"
    RESULT="$4"
    VERSION="$5"
    LAUNCHER="${6:-/usr/bin/open}"
    WAIT_TICKS="${7:-600}"
    case "$WAIT_TICKS" in
      ''|*[!0-9]*) WAIT_TICKS=600 ;;
    esac
    LAUNCH_TICKS="${8:-300}"
    case "$LAUNCH_TICKS" in
      ''|*[!0-9]*) LAUNCH_TICKS=300 ;;
    esac
    # 去除前导 0，避免 POSIX shell 把 010 当八进制或对 08 报非法数字。
    WAIT_TICKS="$(/usr/bin/awk -v n="$WAIT_TICKS" 'BEGIN { printf "%d", n + 0 }')"
    LAUNCH_TICKS="$(/usr/bin/awk -v n="$LAUNCH_TICKS" 'BEGIN { printf "%d", n + 0 }')"
    WAIT_SECONDS=$(( (WAIT_TICKS + 9) / 10 ))
    LAUNCH_SECONDS=$(( (LAUNCH_TICKS + 9) / 10 ))
    [ "$WAIT_SECONDS" -lt 1 ] && WAIT_SECONDS=1
    [ "$LAUNCH_SECONDS" -lt 1 ] && LAUNCH_SECONDS=1
    UPDATES_DIR="$(/usr/bin/dirname "$RESULT")"
    CONFIRM="$UPDATES_DIR/startup-confirmed.txt"
    TMP=""
    KEEP_BACKUP=0
    HANDLED=0
    REAL_TARGET=""
    BASELINE=""
    SEEN=0
    OLD_LAUNCHED=0
    LAUNCHED=0
    INTERRUPT_CODE="replace-failed"
    LOCK_DIR="$UPDATES_DIR/install.lock"
    WAITED_FOR_ACTIVE_HELPER=0

    write_result() {
      result_tmp="$RESULT.$$.tmp"
      if [ "$1" = "success" ]; then
        printf 'success\\n%s\\n' "$VERSION" > "$result_tmp" 2>/dev/null || return 1
      else
        printf 'failure\\n%s\\n%s\\n' "$VERSION" "$2" > "$result_tmp" 2>/dev/null || return 1
      fi
      /bin/mv "$result_tmp" "$RESULT" >/dev/null 2>&1 || {
        /bin/rm -f "$result_tmp" >/dev/null 2>&1 || true
        return 1
      }
    }

    write_success() {
      write_result success
    }

    write_failure() {
      write_result failure "$1" || true
    }

    launch_new_app() {
      if [ -n "${POLYGATE_DATA_DIR:-}" ]; then
        "$LAUNCHER" -n \
          --env "POLYGATE_DATA_DIR=$POLYGATE_DATA_DIR" \
          --env "POLYGATE_UPDATE_CONFIRMATION_FILE=$CONFIRM" \
          --env "POLYGATE_UPDATE_CONFIRMATION_VERSION=$VERSION" \
          "$1"
      else
        "$LAUNCHER" -n \
          --env "POLYGATE_UPDATE_CONFIRMATION_FILE=$CONFIRM" \
          --env "POLYGATE_UPDATE_CONFIRMATION_VERSION=$VERSION" \
          "$1"
      fi
    }

    launch_old_app() {
      # 清除更新启动确认变量，避免回滚后的旧版本把当前会话误认为自己的更新启动。
      if [ -n "${POLYGATE_DATA_DIR:-}" ]; then
        if /usr/bin/env -u POLYGATE_UPDATE_CONFIRMATION_FILE -u POLYGATE_UPDATE_CONFIRMATION_VERSION \
          "$LAUNCHER" -n --env "POLYGATE_DATA_DIR=$POLYGATE_DATA_DIR" "$1"; then
          OLD_LAUNCHED=1
          return 0
        fi
        return 1
      else
        if /usr/bin/env -u POLYGATE_UPDATE_CONFIRMATION_FILE -u POLYGATE_UPDATE_CONFIRMATION_VERSION \
          "$LAUNCHER" -n "$1"; then
          OLD_LAUNCHED=1
          return 0
        fi
        return 1
      fi
    }

    cleanup_tmp() {
      if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        /bin/rm -rf "$TMP" >/dev/null 2>&1 || true
      fi
    }

    matching_pids() {
      pattern1="$TARGET/Contents/MacOS/"
      pattern2=""
      if [ -n "$REAL_TARGET" ]; then
        pattern2="$REAL_TARGET/Contents/MacOS/"
      fi
      PG_MATCH_1="$pattern1" PG_MATCH_2="$pattern2" \
        /bin/ps -axww -o pid= -o command= 2>/dev/null | \
        PG_MATCH_1="$pattern1" PG_MATCH_2="$pattern2" \
        /usr/bin/awk '
          BEGIN { p1 = ENVIRON["PG_MATCH_1"]; p2 = ENVIRON["PG_MATCH_2"] }
          index($0, p1) || (p2 != "" && index($0, p2)) { print $1 }
        '
    }

    baseline_pids() {
      matching_pids | /usr/bin/tr '\\n' ' '
    }

    new_pids() {
      matching_pids | while IFS= read -r current_pid; do
        [ -n "$current_pid" ] || continue
        case " $BASELINE " in
          *" $current_pid "*) ;;
          *) printf '%s\\n' "$current_pid" ;;
        esac
      done
    }

    terminate_new_processes() {
      pids="$(new_pids)"
      if [ -z "$pids" ]; then
        return 0
      fi
      for current_pid in $pids; do
        /bin/kill -TERM "$current_pid" >/dev/null 2>&1 || true
      done
      waits=0
      while [ "$waits" -lt 50 ]; do
        if [ -z "$(new_pids)" ]; then
          return 0
        fi
        waits=$((waits + 1))
        /bin/sleep 0.1
      done
      pids="$(new_pids)"
      for current_pid in $pids; do
        /bin/kill -KILL "$current_pid" >/dev/null 2>&1 || true
      done
      waits=0
      while [ "$waits" -lt 20 ]; do
        if [ -z "$(new_pids)" ]; then
          return 0
        fi
        waits=$((waits + 1))
        /bin/sleep 0.1
      done
      return 0
    }

    confirmation_valid() {
      [ -f "$CONFIRM" ] || return 1
      confirm_text="$(/bin/cat "$CONFIRM" 2>/dev/null)" || return 1
      [ "$confirm_text" = "$VERSION" ] || return 1
      confirm_size="$(/usr/bin/wc -c < "$CONFIRM" 2>/dev/null | /usr/bin/tr -d '[:space:]')"
      [ "$confirm_size" = "$(( ${#VERSION} + 1 ))" ]
    }

    rollback() {
      reason="$1"
      terminate_new_processes
      write_failure "$reason"
      if { /bin/mv "$TARGET" "$TMP/New.app" >/dev/null 2>&1 || [ ! -e "$TARGET" ]; } && \
        /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
        launch_old_app "$TARGET" >/dev/null 2>&1 || true
        cleanup_tmp
      else
        KEEP_BACKUP=1
        launch_old_app "$TMP/Old.app" >/dev/null 2>&1 || true
      fi
      HANDLED=1
      exit 0
    }

    acquire_lock() {
      empty_waits=0
      while :; do
        if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
          printf '%s\\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
          return 0
        fi
        holder="$(/bin/cat "$LOCK_DIR/pid" 2>/dev/null)"
        if [ -z "$holder" ]; then
          empty_waits=$((empty_waits + 1))
          if [ "$empty_waits" -ge 50 ]; then
            /bin/rm -rf "$LOCK_DIR" >/dev/null 2>&1 || true
            empty_waits=0
          fi
          /bin/sleep 0.1
          continue
        fi
        empty_waits=0
        if /bin/kill -0 "$holder" 2>/dev/null; then
          WAITED_FOR_ACTIVE_HELPER=1
          /bin/sleep 0.1
          continue
        fi
        WAITED_FOR_ACTIVE_HELPER=0
        /bin/rm -rf "$LOCK_DIR" >/dev/null 2>&1 || true
        /bin/sleep 0.05
      done
    }

    release_lock() {
      holder="$(/bin/cat "$LOCK_DIR/pid" 2>/dev/null)"
      if [ "$holder" = "$$" ]; then
        /bin/rm -rf "$LOCK_DIR" >/dev/null 2>&1 || true
      fi
    }

    on_exit() {
      release_lock
      if [ "$KEEP_BACKUP" = "1" ]; then
        if [ "$OLD_LAUNCHED" != "1" ] && [ -d "$TMP/Old.app" ]; then
          launch_old_app "$TMP/Old.app" >/dev/null 2>&1 || true
        fi
        printf 'backup kept at %s\\n' "$TMP/Old.app"
        exit 0
      fi
      if [ "$HANDLED" = "1" ]; then
        exit 0
      fi
      if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        if [ -d "$TMP/Old.app" ]; then
          terminate_new_processes
          interrupt_code="startup-failed"
          if [ "$LAUNCHED" != "1" ]; then
            interrupt_code="$INTERRUPT_CODE"
          fi
          write_failure "$interrupt_code"
          if { /bin/mv "$TARGET" "$TMP/New.app" >/dev/null 2>&1 || [ ! -e "$TARGET" ]; } && \
            /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
            cleanup_tmp
            launch_old_app "$TARGET" >/dev/null 2>&1 || true
          else
            KEEP_BACKUP=1
            launch_old_app "$TMP/Old.app" >/dev/null 2>&1 || true
            printf 'backup kept at %s\\n' "$TMP/Old.app"
          fi
        else
          if [ "$OLD_LAUNCHED" != "1" ]; then
            write_failure copy-failed
            launch_old_app "$TARGET" >/dev/null 2>&1 || true
          fi
          cleanup_tmp
        fi
      fi
    }

    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    acquire_lock
    if [ "$WAITED_FOR_ACTIVE_HELPER" = "1" ]; then
      HANDLED=1
      exit 0
    fi

    # 1. 等待旧进程退出；最多 60 秒，超时写 timeout 并拉起旧应用。
    attempts=0
    while kill -0 "$PID" 2>/dev/null; do
      attempts=$((attempts + 1))
      if [ "$attempts" -ge 600 ]; then
        write_failure timeout
        if kill -0 "$PID" 2>/dev/null; then
          : old app still running; no relaunch
        else
          launch_old_app "$TARGET" >/dev/null 2>&1 || true
        fi
        HANDLED=1
        exit 0
      fi
      /bin/sleep 0.1
    done

    PARENT="$(/usr/bin/dirname "$TARGET")"
    REAL_PARENT="$(cd "$PARENT" 2>/dev/null && /bin/pwd -P 2>/dev/null)" || REAL_PARENT="$PARENT"
    REAL_TARGET="$REAL_PARENT/$(/usr/bin/basename "$TARGET")"
    TMP="$(/usr/bin/mktemp -d "$PARENT/.PolyGate-update.XXXXXX" 2>/dev/null)" || TMP=""
    if [ -z "$TMP" ] || [ ! -d "$TMP" ]; then
      write_failure copy-failed
      launch_old_app "$TARGET" >/dev/null 2>&1 || true
      HANDLED=1
      exit 0
    fi
    BASELINE="$(baseline_pids)"

    # 2. 复制暂存应用并再次校验代码签名。
    if ! /usr/bin/ditto "$STAGED" "$TMP/New.app" >/dev/null 2>&1; then
      write_failure copy-failed
      cleanup_tmp
      launch_old_app "$TARGET" >/dev/null 2>&1 || true
      HANDLED=1
      exit 0
    fi
    if ! /usr/bin/codesign --verify --deep --strict "$TMP/New.app" >/dev/null 2>&1; then
      write_failure copy-failed
      cleanup_tmp
      launch_old_app "$TARGET" >/dev/null 2>&1 || true
      HANDLED=1
      exit 0
    fi

    # 3. 备份当前应用。
    if ! /bin/mv "$TARGET" "$TMP/Old.app" >/dev/null 2>&1; then
      write_failure backup-failed
      cleanup_tmp
      launch_old_app "$TARGET" >/dev/null 2>&1 || true
      HANDLED=1
      exit 0
    fi
    INTERRUPT_CODE="replace-failed"

    # 4. 放入新应用；失败时恢复备份。
    if ! /bin/mv "$TMP/New.app" "$TARGET" >/dev/null 2>&1; then
      write_failure replace-failed
      if /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
        cleanup_tmp
        launch_old_app "$TARGET" >/dev/null 2>&1 || true
      else
        KEEP_BACKUP=1
        launch_old_app "$TMP/Old.app" >/dev/null 2>&1 || true
      fi
      HANDLED=1
      exit 0
    fi

    # 5. 清除旧确认标记并启动新应用（基线 PID 已在替换前记录）。
    /bin/rm -f "$CONFIRM" >/dev/null 2>&1 || true
    LAUNCHED=1
    if ! launch_new_app "$TARGET" >/dev/null 2>&1; then
      rollback launch-failed
    fi

    # 6. 按墙钟轮询确认标记与进程状态；超时或异常退出则回滚。
    CONFIRM_DEADLINE=$(( $(/bin/date +%s) + WAIT_SECONDS ))
    LAUNCH_DEADLINE=$(( $(/bin/date +%s) + LAUNCH_SECONDS ))
    while :; do
      if confirmation_valid; then
        # 先标记已处理，提交点之后的写结果/清理失败或信号都不得回滚。
        HANDLED=1
        if ! write_success; then
          printf 'startup confirmed but failed to write success result\\n'
        fi
        /bin/rm -f "$CONFIRM" >/dev/null 2>&1 || true
        cleanup_tmp
        exit 0
      fi
      if [ -n "$(new_pids)" ]; then
        SEEN=1
      elif [ "$SEEN" = "1" ]; then
        rollback startup-failed
      fi
      now="$(/bin/date +%s)"
      if [ "$SEEN" = "0" ] && [ "$now" -ge "$LAUNCH_DEADLINE" ]; then
        rollback launch-failed
      fi
      if [ "$now" -ge "$CONFIRM_DEADLINE" ]; then
        rollback startup-failed
      fi
      /bin/sleep 0.1
    done
    """
}
