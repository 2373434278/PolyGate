import Foundation

/// 固定 `/bin/sh` 辅助安装脚本内容。
///
/// 脚本由当前用户运行，不提权；等待旧进程退出后在目标 `.app` 同目录复制、二次校验、
/// 备份、替换并重启，失败时尽量恢复原应用并把固定失败代码写入结果文件。
/// 结果文件通过同目录临时文件原子替换写入，避免新进程读取到半写内容。
/// 所有系统工具都使用绝对路径，参数通过位置参数传入，不拼接用户输入执行。
public enum UpdateInstallHelperScript {
    /// 脚本源码常量。
    ///
    /// 位置参数：`$1` 暂存应用路径、`$2` 目标应用路径、`$3` 旧进程 PID、
    /// `$4` 结果文件路径、`$5` 目标版本。
    public static let source = """
    #!/bin/sh
    set -u

    STAGED="$1"
    TARGET="$2"
    PID="$3"
    RESULT="$4"
    VERSION="$5"
    TMP=""
    KEEP_BACKUP=0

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
      write_result success || true
    }

    write_failure() {
      write_result failure "$1" || true
    }

    launch_app() {
      if [ -n "${POLYGATE_DATA_DIR:-}" ]; then
        /usr/bin/open -n --env "POLYGATE_DATA_DIR=$POLYGATE_DATA_DIR" "$1"
      else
        /usr/bin/open -n "$1"
      fi
    }

    cleanup_tmp() {
      if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        /bin/rm -rf "$TMP" >/dev/null 2>&1 || true
      fi
    }

    on_exit() {
      if [ "${KEEP_BACKUP:-0}" = "1" ]; then
        printf 'backup kept at %s\\n' "$TMP/Old.app"
        return
      fi
      if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        if [ ! -e "$TARGET" ] && [ -d "$TMP/Old.app" ]; then
          if /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
            cleanup_tmp
          fi
        elif [ -d "$TARGET" ] && [ -d "$TMP/Old.app" ]; then
          if new_app_running; then
            cleanup_tmp
          elif /bin/rm -rf "$TARGET" >/dev/null 2>&1 \
            && /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
            cleanup_tmp
          fi
        elif [ -d "$TARGET" ] && [ ! -d "$TMP/Old.app" ]; then
          cleanup_tmp
        fi
      fi
    }

    new_app_running() {
      /bin/ps -axww -o command= 2>/dev/null | {
        found=0
        while IFS= read -r line; do
          case "$line" in
            *"$TARGET/Contents/MacOS/"*|*"$REAL_TARGET/Contents/MacOS/"*)
              found=1
              break
              ;;
          esac
        done
        [ "$found" -eq 1 ]
      }
    }

    # 1. 等待旧进程退出；最多 60 秒，超时不触碰原应用。
    attempts=0
    while kill -0 "$PID" 2>/dev/null; do
      attempts=$((attempts + 1))
      if [ "$attempts" -ge 600 ]; then
        write_failure timeout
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
      launch_app "$TARGET"
      exit 0
    fi
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    # 2. 复制暂存应用并再次校验代码签名。
    if ! /usr/bin/ditto "$STAGED" "$TMP/New.app" >/dev/null 2>&1; then
      write_failure copy-failed
      cleanup_tmp
      launch_app "$TARGET"
      exit 0
    fi
    if ! /usr/bin/codesign --verify --deep --strict "$TMP/New.app" >/dev/null 2>&1; then
      write_failure copy-failed
      cleanup_tmp
      launch_app "$TARGET"
      exit 0
    fi

    # 3. 备份当前应用。
    if ! /bin/mv "$TARGET" "$TMP/Old.app" >/dev/null 2>&1; then
      write_failure backup-failed
      cleanup_tmp
      launch_app "$TARGET"
      exit 0
    fi

    # 4. 放入新应用；失败时恢复备份。
    if ! /bin/mv "$TMP/New.app" "$TARGET" >/dev/null 2>&1; then
      write_failure replace-failed
      if /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
        cleanup_tmp
        launch_app "$TARGET"
      else
        KEEP_BACKUP=1
        launch_app "$TMP/Old.app"
      fi
      exit 0
    fi

    # 5. 先写成功结果（避免新进程启动时读不到记录），再启动；存活确认失败由 5b 覆盖。
    write_success
    if launch_app "$TARGET"; then
      attempts=0
      while [ "$attempts" -lt 300 ]; do
        if new_app_running; then
          cleanup_tmp
          exit 0
        fi
        attempts=$((attempts + 1))
        /bin/sleep 0.1
      done
      if new_app_running; then
        cleanup_tmp
        exit 0
      fi
    fi

    # 5b. 启动失败或新进程未存活：把新应用移回临时目录、恢复旧版本并改写结果。
    write_failure launch-failed
    /bin/mv "$TARGET" "$TMP/New.app" >/dev/null 2>&1 || true
    if /bin/mv "$TMP/Old.app" "$TARGET" >/dev/null 2>&1; then
      cleanup_tmp
      launch_app "$TARGET"
    else
      KEEP_BACKUP=1
      launch_app "$TMP/Old.app"
    fi
    exit 0
    """
}
