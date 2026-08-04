#!/usr/bin/env bash
# WSL / Windows isolation configurator
# Release: v1.0.4 — keeps WSLg and preserves \\wsl.localhost access.
# Idempotent: merges INI files, backs up only changed files, and marks cleaned shell lines.
set -Eeuo pipefail
IFS=$'\n\t'

VERSION="1.0.4"
ORIGINAL_ARGS=("$@")
MODE="apply"
AUTO_SHUTDOWN=1
KEEP_INTEROP=0
KEEP_MOUNTS=0
KEEP_WSLG=1
KEEP_PROXY_ENV=0
KEEP_GIT_HELPER=0
KEEP_SSH_LINKS=0
KEEP_WINDOWS_ENV=0
CLEAR_MACHINE_WSLENV=0

usage() {
  cat <<'EOF'
用法：
  sudo ./wsl-isolate.sh                 应用推荐的严格隔离配置
  sudo ./wsl-isolate.sh --audit         只检查，不修改

可选参数：
  --no-shutdown              完成后不自动关闭 WSL
  --keep-interop             保留从 WSL 启动 Windows 程序的能力
  --keep-mounts              保留 C:/D: 自动挂载
  --keep-wslg                保留 Linux GUI/WSLg（兼容旧参数，现为默认）
  --disable-wslg             关闭 Linux GUI/WSLg
  --keep-proxy-env           不清理 shell 中的 HTTP_PROXY/ALL_PROXY 等
  --keep-git-helper          不移除指向 Windows 的 Git credential helper
  --keep-ssh-links           不隔离指向 Windows 文件系统的 SSH 软链接
  --keep-windows-env         不清空 Windows 用户级 WSLENV
  --clear-machine-wslenv     若存在系统级 WSLENV，尝试请求 UAC 后清空
  -h, --help                 显示帮助

默认配置：
  - 保留 systemd（兼容 wsl-tun.service）
  - 禁止 Windows PATH 注入与 Win32 互操作
  - 禁止 Windows 磁盘自动挂载；保留 /etc/fstab 处理以维持 \\wsl.localhost 文件服务
  - WSL 2 使用 NAT；启用防火墙；关闭 Windows 自动代理
  - 保留 Windows -> WSL 的 localhost 端口转发
  - 保留 WSLg
  - 清理手动加入的 Windows PATH、WSLENV、代理环境变量
  - 隔离 Windows Git 凭据助手和 SSH 软链接
EOF
}

while (($#)); do
  case "$1" in
    --audit) MODE="audit" ;;
    --no-shutdown) AUTO_SHUTDOWN=0 ;;
    --keep-interop) KEEP_INTEROP=1 ;;
    --keep-mounts) KEEP_MOUNTS=1 ;;
    --keep-wslg) KEEP_WSLG=1 ;;
    --disable-wslg) KEEP_WSLG=0 ;;
    --keep-proxy-env) KEEP_PROXY_ENV=1 ;;
    --keep-git-helper) KEEP_GIT_HELPER=1 ;;
    --keep-ssh-links) KEEP_SSH_LINKS=1 ;;
    --keep-windows-env) KEEP_WINDOWS_ENV=1 ;;
    --clear-machine-wslenv) CLEAR_MACHINE_WSLENV=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

C_RESET='\033[0m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_RED='\033[31m'
C_CYAN='\033[36m'

ok()   { printf '%b[+]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
info() { printf '%b[i]%b %s\n' "$C_CYAN" "$C_RESET" "$*"; }
warn() { printf '%b[!]%b %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%b[x]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
same() { printf '%b[=]%b %s\n' "$C_CYAN" "$C_RESET" "$*"; }

is_wsl() {
  grep -qiE '(microsoft|wsl)' /proc/sys/kernel/osrelease 2>/dev/null ||
    grep -qiE '(microsoft|wsl)' /proc/version 2>/dev/null
}

if ! is_wsl; then
  err "该脚本必须在 WSL 中运行。"
  exit 1
fi

if [[ $EUID -ne 0 ]]; then
  info "需要 root 权限，正在通过 sudo 重新运行……"
  exec sudo -E bash "$0" "${ORIGINAL_ARGS[@]}"
fi

# Resolve the real Linux user instead of modifying root's home.
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 {print $1; exit}')"
fi
if [[ -z "$TARGET_USER" ]]; then
  err "无法识别普通 Linux 用户。可使用 SUDO_USER=<用户名> sudo -E ./wsl-isolate.sh。"
  exit 1
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_GID="$(id -g "$TARGET_USER")"

if ! command -v python3 >/dev/null 2>&1; then
  err "缺少 python3，无法安全合并配置。请先执行：sudo apt install python3"
  exit 1
fi

STATE_ROOT="/var/lib/wsl-isolate"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$STATE_ROOT/backups/$RUN_ID"
MANIFEST="$BACKUP_DIR/manifest.tsv"
BACKUP_CREATED=0
CHANGED=0
RESTART_REQUIRED=0
TEMP_C_MOUNT=""
C_ROOT=""
PS_EXE=""
WIN_HOME_WIN=""
WIN_HOME_LINUX=""
USER_WSLENV=""
MACHINE_WSLENV=""

ensure_backup_dir() {
  if [[ $BACKUP_CREATED -eq 0 ]]; then
    install -d -m 700 "$BACKUP_DIR"
    : > "$MANIFEST"
    chmod 600 "$MANIFEST"
    BACKUP_CREATED=1
  fi
}

backup_file() {
  local src="$1" label="$2"
  ensure_backup_dir
  local dst="$BACKUP_DIR/$label"
  install -d -m 700 "$(dirname "$dst")"
  if [[ -e "$src" || -L "$src" ]]; then
    cp -a -- "$src" "$dst"
    printf 'file\t%s\t%s\n' "$src" "$dst" >> "$MANIFEST"
  else
    printf 'missing\t%s\t-\n' "$src" >> "$MANIFEST"
  fi
}

record_value() {
  local key="$1" value="$2"
  ensure_backup_dir
  printf 'value\t%s\t%s\n' "$key" "${value//$'\n'/ }" >> "$MANIFEST"
}

ensure_c_mount() {
  if [[ -d /mnt/c/Windows/System32 ]]; then
    C_ROOT="/mnt/c"
    return 0
  fi
  local mp="/mnt/wsl-isolate-c"
  install -d -m 755 "$mp"
  if ! mountpoint -q "$mp"; then
    if ! mount -t drvfs C: "$mp" -o uid="$TARGET_UID",gid="$TARGET_GID",umask=022 2>/dev/null; then
      return 1
    fi
    TEMP_C_MOUNT="$mp"
  fi
  C_ROOT="$mp"
}

windows_to_linux_path() {
  local win="$1" croot="$2"
  win="${win//$'\r'/}"
  if [[ "$win" =~ ^[Cc]:\\(.*)$ ]]; then
    local tail="${BASH_REMATCH[1]}"
    tail="${tail//\\//}"
    printf '%s/%s' "$croot" "$tail"
    return 0
  fi
  return 1
}

find_windows_context() {
  local croot
  if ! ensure_c_mount; then
    warn "无法临时挂载 Windows C:，将跳过 Windows 全局配置。"
    return 1
  fi
  croot="$C_ROOT"

  PS_EXE="$croot/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
  if [[ -x "$PS_EXE" ]]; then
    local output rc=0
    output="$($PS_EXE -NoLogo -NoProfile -NonInteractive -Command '[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false); "PROFILE="+[Environment]::GetFolderPath("UserProfile"); "USER_WSLENV="+[Environment]::GetEnvironmentVariable("WSLENV","User"); "MACHINE_WSLENV="+[Environment]::GetEnvironmentVariable("WSLENV","Machine")' 2>/dev/null)" || rc=$?
    if [[ $rc -eq 0 ]]; then
      while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
          PROFILE=*) WIN_HOME_WIN="${line#PROFILE=}" ;;
          USER_WSLENV=*) USER_WSLENV="${line#USER_WSLENV=}" ;;
          MACHINE_WSLENV=*) MACHINE_WSLENV="${line#MACHINE_WSLENV=}" ;;
        esac
      done <<< "$output"
    fi
  fi

  if [[ -n "$WIN_HOME_WIN" ]]; then
    WIN_HOME_LINUX="$(windows_to_linux_path "$WIN_HOME_WIN" "$croot" || true)"
  fi

  # Fallback when interop was already disabled before this run.
  if [[ -z "$WIN_HOME_LINUX" || ! -d "$WIN_HOME_LINUX" ]]; then
    local candidates=()
    while IFS= read -r -d '' d; do
      candidates+=("$d")
    done < <(find "$croot/Users" -mindepth 1 -maxdepth 1 -type d \
      ! -iname 'Public' ! -iname 'Default' ! -iname 'Default User' \
      ! -iname 'All Users' ! -iname 'defaultuser0' -print0 2>/dev/null)

    local with_config=()
    local d
    for d in "${candidates[@]}"; do
      [[ -f "$d/.wslconfig" ]] && with_config+=("$d")
    done
    if [[ ${#with_config[@]} -eq 1 ]]; then
      WIN_HOME_LINUX="${with_config[0]}"
    elif [[ ${#candidates[@]} -eq 1 ]]; then
      WIN_HOME_LINUX="${candidates[0]}"
    fi
  fi

  if [[ -z "$WIN_HOME_LINUX" || ! -d "$WIN_HOME_LINUX" ]]; then
    warn "无法唯一识别 Windows 用户目录；将跳过 .wslconfig 与 Windows WSLENV。"
    return 1
  fi

  if [[ -z "$WIN_HOME_WIN" ]]; then
    local rel="${WIN_HOME_LINUX#"$croot"/}"
    WIN_HOME_WIN="C:\\${rel//\//\\}"
  fi
  return 0
}

# Merge INI keys without discarding unrelated sections, comments, CPU/memory settings, etc.
update_ini() {
  local file="$1" label="$2"
  shift 2
  local tmp
  tmp="$(mktemp)"
  python3 - "$file" "$tmp" "$@" <<'PY'
import os, re, sys
src, dst, *items = sys.argv[1:]
settings = []
for item in items:
    section, key, value = item.split("|", 2)
    settings.append((section, key, value))

if os.path.exists(src):
    with open(src, "r", encoding="utf-8-sig", errors="surrogateescape") as f:
        text = f.read()
else:
    text = ""
newline = "\r\n" if "\r\n" in text else "\n"
lines = text.splitlines()

# preamble + [(header, section_name, body)]
preamble = []
blocks = []
current = None
section_re = re.compile(r"^\s*\[([^]]+)\]\s*(?:[#;].*)?$")
for line in lines:
    m = section_re.match(line)
    if m:
        current = [line, m.group(1).strip(), []]
        blocks.append(current)
    elif current is None:
        preamble.append(line)
    else:
        current[2].append(line)

grouped = {}
for section, key, value in settings:
    grouped.setdefault(section.lower(), []).append((key, value, section))

for sec_lower, kvs in grouped.items():
    matches = [b for b in blocks if b[1].lower() == sec_lower]
    if not matches:
        canonical = kvs[0][2]
        body = [f"{key}={value}" for key, value, _ in kvs]
        blocks.append([f"[{canonical}]", canonical, body])
        continue

    first = matches[0]
    wanted = {key.lower(): (key, value) for key, value, _ in kvs}
    seen = set()
    new_body = []
    key_re = re.compile(r"^(\s*)([A-Za-z0-9_.-]+)\s*=.*$")
    for line in first[2]:
        m = key_re.match(line)
        if m and not line.lstrip().startswith(("#", ";")):
            low = m.group(2).lower()
            if low in wanted:
                if low not in seen:
                    key, value = wanted[low]
                    new_body.append(f"{m.group(1)}{key}={value}")
                    seen.add(low)
                continue
        new_body.append(line)
    for low, (key, value) in wanted.items():
        if low not in seen:
            new_body.append(f"{key}={value}")
    first[2] = new_body

    # Remove duplicate target keys from duplicate section blocks.
    for block in matches[1:]:
        cleaned = []
        for line in block[2]:
            m = key_re.match(line)
            if m and not line.lstrip().startswith(("#", ";")) and m.group(2).lower() in wanted:
                continue
            cleaned.append(line)
        block[2] = cleaned

out = list(preamble)
for header, _, body in blocks:
    if out and out[-1] != "":
        out.append("")
    out.append(header)
    out.extend(body)
result = newline.join(out)
if result and not result.endswith(newline):
    result += newline
with open(dst, "w", encoding="utf-8", newline="") as f:
    f.write(result)
PY

  if [[ -f "$file" ]] && cmp -s "$file" "$tmp"; then
    rm -f "$tmp"
    same "$file 已符合目标配置"
    return 0
  fi
  if [[ "$MODE" == "audit" ]]; then
    rm -f "$tmp"
    warn "$file 需要调整"
    return 0
  fi
  backup_file "$file" "$label"
  install -D -m 644 "$tmp" "$file"
  rm -f "$tmp"
  CHANGED=1
  RESTART_REQUIRED=1
  ok "已合并更新 $file"
}

clean_shell_file() {
  local file="$1" label="$2" clean_proxy="$3"
  [[ -f "$file" ]] || return 0
  local tmp stats
  tmp="$(mktemp)"
  stats="$(python3 - "$file" "$tmp" "$clean_proxy" <<'PY'
import re, sys
src, dst, clean_proxy = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(src, "r", encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines(True)

windows = re.compile(r"(?i)(/mnt/[a-z](?:/|$)|[a-z]:\\|WindowsApps|Program Files|Windows[/\\]System32)")
pathvar = re.compile(r"(?i)\b(PATH|LD_LIBRARY_PATH|LIBRARY_PATH|PKG_CONFIG_PATH|CMAKE_PREFIX_PATH|NODE_PATH|PYTHONPATH|GOPATH|GOBIN|CARGO_HOME|RUSTUP_HOME)\b")
wslenv = re.compile(r"(?i)\bWSLENV\b\s*=")
proxy = re.compile(r"(?i)(?:^|\s)(?:export\s+|set\s+-[gxU]*\s+)?(?:http_proxy|https_proxy|ftp_proxy|all_proxy|no_proxy)\s*(?:=|\s)")
source_win = re.compile(r"(?i)^\s*(?:source|\.)\s+.*(?:/mnt/[a-z]|[a-z]:\\)")
marker = "# wsl-isolate: disabled Windows integration | "
changed = 0
out = []
for raw in lines:
    line = raw.rstrip("\r\n")
    ending = raw[len(line):]
    stripped = line.lstrip()
    disable = False
    if stripped and not stripped.startswith(("#", ";")):
        if windows.search(line) and (pathvar.search(line) or source_win.search(line)):
            disable = True
        elif wslenv.search(line):
            disable = True
        elif clean_proxy and proxy.search(line):
            disable = True
    if disable:
        indent = line[:len(line)-len(stripped)]
        out.append(indent + marker + stripped + (ending or "\n"))
        changed += 1
    else:
        out.append(raw)
with open(dst, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
    f.writelines(out)
print(changed)
PY
)"
  if cmp -s "$file" "$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  if [[ "$MODE" == "audit" ]]; then
    rm -f "$tmp"
    warn "$file 含 $stats 行 Windows 路径、WSLENV 或代理变量配置"
    return 0
  fi
  backup_file "$file" "$label"
  cat "$tmp" > "$file"
  rm -f "$tmp"
  CHANGED=1
  ok "已在 $file 中注释 $stats 行集成配置"
}

configure_linux_ini() {
  # Keep mountFsTab=true even when Windows drives are not automounted.
  # Current WSL 2 versions may otherwise skip the Plan 9 server, breaking \\wsl.localhost.
  local interop="false" automount="false" mountfstab="true"
  [[ $KEEP_INTEROP -eq 1 ]] && interop="true"
  [[ $KEEP_MOUNTS -eq 1 ]] && automount="true" && mountfstab="true"

  update_ini /etc/wsl.conf "etc/wsl.conf" \
    "boot|systemd|true" \
    "interop|enabled|$interop" \
    "interop|appendWindowsPath|false" \
    "automount|enabled|$automount" \
    "automount|mountFsTab|$mountfstab" \
    "network|generateHosts|true" \
    "network|generateResolvConf|true"
}

configure_windows_ini() {
  [[ -n "$WIN_HOME_LINUX" ]] || return 0
  local wslg="true"
  [[ $KEEP_WSLG -eq 0 ]] && wslg="false"
  update_ini "$WIN_HOME_LINUX/.wslconfig" "windows/.wslconfig" \
    "wsl2|networkingMode|nat" \
    "wsl2|firewall|true" \
    "wsl2|autoProxy|false" \
    "wsl2|localhostForwarding|true" \
    "wsl2|guiApplications|$wslg"
}

clean_shell_configs() {
  local clean_proxy=1
  [[ $KEEP_PROXY_ENV -eq 1 ]] && clean_proxy=0
  local files=(
    "$TARGET_HOME/.bashrc"
    "$TARGET_HOME/.bash_profile"
    "$TARGET_HOME/.profile"
    "$TARGET_HOME/.zshrc"
    "$TARGET_HOME/.zprofile"
    "$TARGET_HOME/.config/fish/config.fish"
    "/etc/environment"
    "/etc/profile"
    "/etc/bash.bashrc"
  )
  local f label
  for f in "${files[@]}"; do
    label="shell${f//\//_}"
    clean_shell_file "$f" "$label" "$clean_proxy"
  done
  if [[ -d /etc/profile.d ]]; then
    while IFS= read -r -d '' f; do
      label="shell${f//\//_}"
      clean_shell_file "$f" "$label" "$clean_proxy"
    done < <(find /etc/profile.d -maxdepth 1 -type f -name '*.sh' -print0)
  fi
}

clear_windows_wslenv() {
  [[ $KEEP_WINDOWS_ENV -eq 0 ]] || return 0
  [[ -n "$PS_EXE" && -x "$PS_EXE" ]] || {
    warn "Windows 互操作不可用，无法修改用户级 WSLENV。"
    return 0
  }
  if [[ -z "$USER_WSLENV" ]]; then
    same "Windows 用户级 WSLENV 已为空"
  elif [[ "$MODE" == "audit" ]]; then
    warn "Windows 用户级 WSLENV 当前为：$USER_WSLENV"
  else
    record_value "windows.user.WSLENV" "$USER_WSLENV"
    if "$PS_EXE" -NoLogo -NoProfile -NonInteractive -Command \
      '[Environment]::SetEnvironmentVariable("WSLENV", $null, "User")' >/dev/null 2>&1; then
      CHANGED=1
      RESTART_REQUIRED=1
      ok "已清空 Windows 用户级 WSLENV（未删除其引用的变量本身）"
    else
      warn "清空 Windows 用户级 WSLENV 失败。"
    fi
  fi

  if [[ -n "$MACHINE_WSLENV" ]]; then
    if [[ $CLEAR_MACHINE_WSLENV -eq 1 && "$MODE" != "audit" ]]; then
      record_value "windows.machine.WSLENV" "$MACHINE_WSLENV"
      local ps1="$WIN_HOME_LINUX/AppData/Local/Temp/wsl-isolate-clear-machine-wslenv.ps1"
      cat > "$ps1" <<'PS1'
[Environment]::SetEnvironmentVariable('WSLENV', $null, 'Machine')
PS1
      local ps1win="${WIN_HOME_WIN}\\AppData\\Local\\Temp\\wsl-isolate-clear-machine-wslenv.ps1"
      warn "检测到系统级 WSLENV，Windows 将弹出一次 UAC 请求。"
      if "$PS_EXE" -NoLogo -NoProfile -NonInteractive -Command \
        "Start-Process PowerShell.exe -Verb RunAs -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File','$ps1win')"; then
        ok "已请求清空系统级 WSLENV"
        CHANGED=1
        RESTART_REQUIRED=1
      else
        warn "未清空系统级 WSLENV（可能取消了 UAC）。"
      fi
      rm -f "$ps1"
    else
      warn "检测到系统级 WSLENV：$MACHINE_WSLENV"
      warn "默认不修改系统环境；需要时重新运行并加入 --clear-machine-wslenv。"
    fi
  else
    same "Windows 系统级 WSLENV 已为空"
  fi
}

clean_git_helper() {
  [[ $KEEP_GIT_HELPER -eq 0 ]] || return 0
  command -v git >/dev/null 2>&1 || return 0
  local helpers=()
  while IFS= read -r h; do
    [[ -n "$h" ]] && helpers+=("$h")
  done < <(sudo -u "$TARGET_USER" HOME="$TARGET_HOME" git config --global --get-all credential.helper 2>/dev/null || true)
  [[ ${#helpers[@]} -gt 0 ]] || { same "未发现全局 Git credential.helper"; return 0; }

  local bad=() h
  for h in "${helpers[@]}"; do
    if [[ "$h" =~ /mnt/[a-zA-Z]/|\.exe([[:space:]]|$)|manager-core|wincred|Git\\mingw ]]; then
      bad+=("$h")
    fi
  done
  [[ ${#bad[@]} -gt 0 ]] || { same "Git credential.helper 未引用 Windows"; return 0; }

  if [[ "$MODE" == "audit" ]]; then
    warn "发现 Windows Git credential helper：${bad[*]}"
    return 0
  fi

  backup_file "$TARGET_HOME/.gitconfig" "user/.gitconfig"
  local fixed_supported=0
  git config -h 2>&1 | grep -q -- '--fixed-value' && fixed_supported=1 || true
  for h in "${bad[@]}"; do
    if [[ $fixed_supported -eq 1 ]]; then
      sudo -u "$TARGET_USER" HOME="$TARGET_HOME" git config --global --unset-all --fixed-value credential.helper "$h" 2>/dev/null || true
    else
      # Escape value as a literal basic regex for older Git.
      local regex
      regex="$(printf '%s' "$h" | sed 's/[][\\.^$*+?{}|()]/\\&/g')"
      sudo -u "$TARGET_USER" HOME="$TARGET_HOME" git config --global --unset-all credential.helper "^${regex}$" 2>/dev/null || true
    fi
  done
  CHANGED=1
  ok "已移除 ${#bad[@]} 个指向 Windows 的 Git credential helper"
}

isolate_ssh_links() {
  [[ $KEEP_SSH_LINKS -eq 0 ]] || return 0
  local ssh="$TARGET_HOME/.ssh"
  local moved=0
  if [[ -L "$ssh" ]]; then
    local target
    target="$(readlink -f "$ssh" 2>/dev/null || readlink "$ssh")"
    if [[ "$target" =~ ^/mnt/[a-zA-Z]/ ]]; then
      if [[ "$MODE" == "audit" ]]; then
        warn "$ssh 是指向 Windows 的软链接：$target"
        return 0
      fi
      ensure_backup_dir
      mv "$ssh" "$BACKUP_DIR/user/ssh-directory.symlink"
      install -d -m 700 -o "$TARGET_UID" -g "$TARGET_GID" "$ssh"
      printf 'moved-link\t%s\t%s\n' "$ssh" "$BACKUP_DIR/user/ssh-directory.symlink" >> "$MANIFEST"
      CHANGED=1
      moved=$((moved+1))
    fi
  fi

  if [[ -d "$ssh" && ! -L "$ssh" ]]; then
    local link target name
    while IFS= read -r -d '' link; do
      target="$(readlink -f "$link" 2>/dev/null || readlink "$link")"
      if [[ "$target" =~ ^/mnt/[a-zA-Z]/ ]]; then
        if [[ "$MODE" == "audit" ]]; then
          warn "$link 指向 Windows：$target"
          continue
        fi
        ensure_backup_dir
        install -d -m 700 "$BACKUP_DIR/user/ssh-links"
        name="$(basename "$link")"
        mv "$link" "$BACKUP_DIR/user/ssh-links/$name.symlink"
        printf 'moved-link\t%s\t%s\n' "$link" "$BACKUP_DIR/user/ssh-links/$name.symlink" >> "$MANIFEST"
        moved=$((moved+1))
        CHANGED=1
      fi
    done < <(find "$ssh" -maxdepth 1 -type l -print0 2>/dev/null)
  fi

  if [[ $moved -gt 0 ]]; then
    ok "已隔离 $moved 个指向 Windows 的 SSH 软链接；未复制私钥内容"
  elif [[ "$MODE" != "audit" ]]; then
    same "SSH 配置未引用 Windows 软链接"
  fi
}

show_audit() {
  echo
  info "当前会话检查"
  local win_paths
  win_paths="$(printf '%s' "$PATH" | tr ':' '\n' | grep -Ei '(^/mnt/[a-z]/|WindowsApps|Program Files|Windows/System32)' || true)"
  if [[ -n "$win_paths" ]]; then
    warn "当前 PATH 仍包含 Windows 路径（配置需重启后生效）："
    printf '    %s\n' "$win_paths"
  else
    ok "当前 PATH 未发现 Windows 路径"
  fi

  local drvfs
  drvfs="$(findmnt -rn -t drvfs -o TARGET,SOURCE 2>/dev/null || true)"
  if [[ -n "$drvfs" ]]; then
    warn "当前仍存在 DrvFs 挂载（重启后自动挂载会停止）："
    printf '    %s\n' "$drvfs"
  else
    ok "当前没有 DrvFs 挂载"
  fi

  if [[ -e /proc/sys/fs/binfmt_misc/WSLInterop ]]; then
    warn "当前会话 Win32 interop 仍处于活动状态；需重启 WSL"
  else
    ok "当前会话未检测到 Win32 interop"
  fi

  if [[ -n "${WSLENV:-}" ]]; then
    warn "当前进程 WSLENV=${WSLENV}（重启新会话后重新判断）"
  else
    ok "当前进程 WSLENV 为空"
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
    ok "systemd 正在运行"
  else
    warn "systemd 当前未运行或状态异常；wsl.conf 生效后再检查"
  fi

  if systemctl list-unit-files wsl-tun.service >/dev/null 2>&1; then
    local state
    state="$(systemctl is-active wsl-tun.service 2>/dev/null || true)"
    info "wsl-tun.service 当前状态：${state:-unknown}（本脚本未修改该服务）"
  fi
}

schedule_shutdown() {
  [[ $AUTO_SHUTDOWN -eq 1 && $RESTART_REQUIRED -eq 1 ]] || return 0
  [[ -n "$PS_EXE" && -x "$PS_EXE" ]] || {
    warn "无法自动调用 Windows；请在 PowerShell 手动运行：wsl --shutdown"
    return 0
  }
  info "将在 4 秒后执行 wsl --shutdown；请保存其他 WSL 终端中的工作。"
  # This is a Windows process. It survives the Linux shell exiting long enough to stop WSL.
  "$PS_EXE" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command \
    'Start-Sleep -Seconds 4; wsl.exe --shutdown' >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

cleanup() {
  if [[ -n "$TEMP_C_MOUNT" ]] && mountpoint -q "$TEMP_C_MOUNT"; then
    # Keep it mounted until after any scheduled Windows process has started.
    umount "$TEMP_C_MOUNT" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "WSL 隔离配置脚本 v$VERSION"
echo "Linux 用户：$TARGET_USER ($TARGET_HOME)"
[[ "$MODE" == "audit" ]] && info "审计模式：不会修改任何文件"

WINDOWS_CONTEXT=0
if find_windows_context; then
  WINDOWS_CONTEXT=1
  info "Windows 用户目录：$WIN_HOME_WIN"
else
  warn "Windows 侧配置未定位；Linux 侧仍会继续处理。"
fi

configure_linux_ini
[[ $WINDOWS_CONTEXT -eq 1 ]] && configure_windows_ini
clean_shell_configs
[[ $WINDOWS_CONTEXT -eq 1 ]] && clear_windows_wslenv
clean_git_helper
isolate_ssh_links
show_audit

echo
if [[ "$MODE" == "audit" ]]; then
  info "审计完成。运行 sudo ./wsl-isolate.sh 可应用推荐配置。"
elif [[ $CHANGED -eq 1 ]]; then
  ok "隔离配置已更新。"
  if [[ $BACKUP_CREATED -eq 1 ]]; then
    info "本次备份：$BACKUP_DIR"
  fi
  info "重启后，Windows 可通过 \\wsl.localhost\\<发行版名> 访问 WSL 文件。"
  info "本脚本保留 NAT、Windows→WSL localhost 转发以及 wsl-tun/systemd。"
  schedule_shutdown
else
  same "所有目标项都已符合要求，没有重复写入。"
fi
