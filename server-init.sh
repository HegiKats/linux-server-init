#!/usr/bin/env bash
#
# server-init.sh - 新規 Linux サーバーの初期設定を 1 本で行うスクリプト
#
# 対応 OS : Debian 12 / Ubuntu 22.04, 24.04 / RHEL 9 系 (Rocky Linux, AlmaLinux)
# 使い方  : sudo ./server-init.sh --config ./server-init.conf [--dry-run] [--only STEPS] [--skip STEPS]
#
# 何度実行しても同じ結果になる (冪等) ように作っています。
# --dry-run を付けると、実行するコマンドを表示するだけで何も変更しません。
#
# Copyright (c) 2026 HegiKats. All rights reserved.

set -Eeuo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="1.0.0"
readonly ALL_STEPS="packages timezone hostname user ssh firewall autoupdate swap"

# ---------------------------------------------------------------------------
# 設定のデフォルト値 (設定ファイルで上書きします)
# ---------------------------------------------------------------------------
ADMIN_USER="admin"
ADMIN_PUBKEYS=""             # authorized_keys に入れる公開鍵 (改行区切りで複数可)
ADMIN_PUBKEY_FILE=""         # 公開鍵をファイルから読む場合のパス
ADMIN_SUDO_NOPASSWD="no"     # yes にすると sudo でパスワードを聞かない
SSH_PORT="22"
SSH_PERMIT_ROOT_LOGIN="no"
SSH_PASSWORD_AUTH="no"
TIMEZONE="Asia/Tokyo"
HOSTNAME_FQDN=""             # 空なら変更しない
BASE_PACKAGES="curl wget vim git htop tar unzip rsync chrony"
EXTRA_PACKAGES=""
ENABLE_EPEL="yes"           # RHEL 系で EPEL を有効にする (htop などは EPEL にある)
FIREWALL_ALLOW="80/tcp 443/tcp"   # SSH ポートは自動で許可します
ENABLE_AUTO_UPDATES="yes"
SWAP_SIZE_MB="0"             # 0 ならスワップを作らない
LOG_FILE="/var/log/server-init.log"

# ---------------------------------------------------------------------------
# 実行時の状態
# ---------------------------------------------------------------------------
DRY_RUN="no"
CONFIG_FILE=""
ONLY_STEPS=""
SKIP_STEPS=""
OS_FAMILY=""      # debian | rhel
OS_PRETTY=""
HAS_SYSTEMD="no"

# ---------------------------------------------------------------------------
# 共通関数
# ---------------------------------------------------------------------------
log() {
  local level="$1"; shift
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [${level}] $*"
  echo "${line}" >&2
  if [[ "${DRY_RUN}" == "no" && -w "$(dirname "${LOG_FILE}")" ]]; then
    echo "${line}" >> "${LOG_FILE}"
  fi
}
info()  { log INFO "$@"; }
warn()  { log WARN "$@"; }
die()   { log ERROR "$@"; exit 1; }

on_error() {
  log ERROR "${SCRIPT_NAME}: ${BASH_LINENO[0]} 行目で失敗しました (終了コード $1)"
}
trap 'on_error $?' ERR

# 変更を伴うコマンドは必ず run 経由で実行する (dry-run 対応)
run() {
  if [[ "${DRY_RUN}" == "yes" ]]; then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
    return 0
  fi
  log CMD "$*"
  "$@"
}

# ファイルの中身が変わるときだけ書き込む。変わったら 0、同じなら 1 を返す
write_file() {
  local path="$1" mode="$2" content="$3" line
  if [[ -f "${path}" ]] && [[ "$(cat "${path}")" == "${content}" ]]; then
    return 1
  fi
  if [[ "${DRY_RUN}" == "yes" ]]; then
    echo "[dry-run] write ${path} (mode ${mode}):"
    while IFS= read -r line; do echo "    | ${line}"; done <<<"${content}"
    return 0
  fi
  info "書き込み: ${path}"
  install -d -m 0755 "$(dirname "${path}")"
  printf '%s\n' "${content}" > "${path}.tmp.$$"
  chmod "${mode}" "${path}.tmp.$$"
  mv -f "${path}.tmp.$$" "${path}"
  return 0
}

# systemctl を呼ぶ。systemd が無い環境 (コンテナ等) では警告だけ出して続行する
service_action() {
  if [[ "${HAS_SYSTEMD}" != "yes" ]]; then
    warn "systemd が動いていないため 'systemctl $*' を省略しました (コンテナ内など)"
    return 0
  fi
  run systemctl "$@"
}

usage() {
  cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION} - Linux サーバー初期設定スクリプト

使い方:
  sudo ${SCRIPT_NAME} [オプション]

オプション:
  -c, --config FILE   設定ファイル (例: server-init.conf.example をコピーして編集)
  -n, --dry-run       実行内容を表示するだけで変更しない
      --only STEPS    指定したステップだけ実行 (カンマ区切り)
      --skip STEPS    指定したステップを飛ばす (カンマ区切り)
  -l, --list-steps    ステップの一覧を表示
  -h, --help          このヘルプを表示
  -V, --version       バージョンを表示

ステップ (この順で実行):
  ${ALL_STEPS}
EOF
}

list_steps() {
  cat <<'EOF'
packages    パッケージ更新と基本パッケージの導入
timezone    タイムゾーン設定と時刻同期 (chrony)
hostname    ホスト名の設定 (HOSTNAME_FQDN が空なら何もしない)
user        管理用ユーザー作成、sudo 権限、SSH 公開鍵の登録
ssh         sshd の堅牢化 (root ログイン禁止、パスワード認証禁止、ポート変更)
firewall    ファイアウォール (Debian 系: ufw / RHEL 系: firewalld)
autoupdate  セキュリティ更新の自動適用 (unattended-upgrades / dnf-automatic)
swap        スワップファイル作成 (SWAP_SIZE_MB が 0 なら何もしない)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -c|--config)    CONFIG_FILE="${2:?--config にはファイルを指定してください}"; shift 2 ;;
      -n|--dry-run)   DRY_RUN="yes"; shift ;;
      --only)         ONLY_STEPS="${2:?--only にはステップ名を指定してください}"; shift 2 ;;
      --skip)         SKIP_STEPS="${2:?--skip にはステップ名を指定してください}"; shift 2 ;;
      -l|--list-steps) list_steps; exit 0 ;;
      -h|--help)      usage; exit 0 ;;
      -V|--version)   echo "${SCRIPT_VERSION}"; exit 0 ;;
      *)              usage >&2; die "不明なオプション: $1" ;;
    esac
  done
}

load_config() {
  [[ -z "${CONFIG_FILE}" ]] && { warn "設定ファイルの指定がないため、デフォルト値で実行します"; return; }
  [[ -f "${CONFIG_FILE}" ]] || die "設定ファイルが見つかりません: ${CONFIG_FILE}"
  # 設定ファイルは root だけが書き換えられることを確認してから読む
  local owner perm
  owner="$(stat -c '%u' "${CONFIG_FILE}")"
  perm="$(stat -c '%a' "${CONFIG_FILE}")"
  if [[ "${owner}" != "0" && "${DRY_RUN}" == "no" ]]; then
    die "設定ファイルの所有者が root ではありません: ${CONFIG_FILE}"
  fi
  if (( (8#${perm} & 8#022) != 0 )); then
    die "設定ファイルがグループ/他人から書き込み可能です (chmod 600 を推奨): ${CONFIG_FILE}"
  fi
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
  info "設定ファイルを読み込みました: ${CONFIG_FILE}"
}

validate_config() {
  [[ "${ADMIN_USER}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "ADMIN_USER の形式が不正です: ${ADMIN_USER}"
  [[ "${ADMIN_USER}" != "root" ]] || die "ADMIN_USER に root は指定できません"
  if ! [[ "${SSH_PORT}" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
    die "SSH_PORT が不正です: ${SSH_PORT}"
  fi
  [[ "${SWAP_SIZE_MB}" =~ ^[0-9]+$ ]] || die "SWAP_SIZE_MB は数値で指定してください: ${SWAP_SIZE_MB}"
  # zoneinfo の存在は tzdata 導入後に timezone ステップで確認する
  [[ "${TIMEZONE}" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || die "TIMEZONE の形式が不正です: ${TIMEZONE}"
  local v
  for v in SSH_PERMIT_ROOT_LOGIN SSH_PASSWORD_AUTH ENABLE_AUTO_UPDATES ADMIN_SUDO_NOPASSWD ENABLE_EPEL; do
    [[ "${!v}" == "yes" || "${!v}" == "no" ]] || die "${v} は yes か no で指定してください: ${!v}"
  done
  if [[ -n "${ADMIN_PUBKEY_FILE}" ]]; then
    [[ -r "${ADMIN_PUBKEY_FILE}" ]] || die "ADMIN_PUBKEY_FILE が読めません: ${ADMIN_PUBKEY_FILE}"
    ADMIN_PUBKEYS="$(printf '%s\n%s' "${ADMIN_PUBKEYS}" "$(cat "${ADMIN_PUBKEY_FILE}")")"
  fi
  # 空行を除去
  ADMIN_PUBKEYS="$(grep -Ev '^[[:space:]]*$' <<<"${ADMIN_PUBKEYS}" || true)"
  local key
  while IFS= read -r key; do
    [[ -z "${key}" ]] && continue
    [[ "${key}" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]] ]] \
      || die "公開鍵の形式が不正です: ${key:0:40}..."
  done <<<"${ADMIN_PUBKEYS}"
}

detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release がありません。対応していない OS です"
  # os-release は変数名が衝突しないようサブシェルで読む
  local os_ids
  # shellcheck source=/dev/null
  os_ids="$(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}")"
  # shellcheck source=/dev/null
  OS_PRETTY="$(. /etc/os-release && echo "${PRETTY_NAME:-unknown}")"
  case " ${os_ids} " in
    *" debian "*|*" ubuntu "*) OS_FAMILY="debian" ;;
    *" rhel "*|*" fedora "*|*" centos "*) OS_FAMILY="rhel" ;;
    *) die "対応していない OS です: ${OS_PRETTY}" ;;
  esac
  if [[ -d /run/systemd/system ]]; then HAS_SYSTEMD="yes"; fi
  info "OS: ${OS_PRETTY} (${OS_FAMILY}), systemd: ${HAS_SYSTEMD}"
}

step_enabled() {
  local step="$1"
  if [[ -n "${ONLY_STEPS}" ]] && [[ ",${ONLY_STEPS}," != *",${step},"* ]]; then return 1; fi
  if [[ ",${SKIP_STEPS}," == *",${step},"* ]]; then return 1; fi
  return 0
}

pkg_install() {
  [[ $# -eq 0 ]] && return 0
  if [[ "${OS_FAMILY}" == "debian" ]]; then
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
  else
    # 最小構成の RHEL 系は curl-minimal が入っていて curl と競合する。
    # curl-minimal でも curl コマンドは使えるので、その場合は curl を外す
    local pkgs=() p
    for p in "$@"; do
      if [[ "${p}" == "curl" ]] && rpm -q curl-minimal >/dev/null 2>&1; then
        info "curl-minimal が入っているため curl の導入は省略します"
        continue
      fi
      pkgs+=("${p}")
    done
    [[ ${#pkgs[@]} -eq 0 ]] && return 0
    run dnf install -y -q "${pkgs[@]}"
  fi
}

# ---------------------------------------------------------------------------
# 各ステップ
# ---------------------------------------------------------------------------
step_packages() {
  info "== packages: パッケージ更新と基本パッケージの導入"
  # shellcheck disable=SC2086  # スペース区切りの一覧を意図的に分割する
  if [[ "${OS_FAMILY}" == "debian" ]]; then
    run env DEBIAN_FRONTEND=noninteractive apt-get update -q
    run env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -q
    pkg_install ${BASE_PACKAGES} ${EXTRA_PACKAGES} sudo ca-certificates tzdata
  else
    run dnf upgrade -y -q --refresh
    # htop などは RHEL 系の標準リポジトリになく EPEL にある
    if [[ "${ENABLE_EPEL}" == "yes" ]] && ! rpm -q epel-release >/dev/null 2>&1; then
      if dnf -q list --available epel-release >/dev/null 2>&1; then
        run dnf install -y -q epel-release
      else
        warn "epel-release が見つかりません。EPEL のパッケージは別途用意してください"
      fi
    fi
    pkg_install ${BASE_PACKAGES} ${EXTRA_PACKAGES} sudo ca-certificates tzdata
  fi
}

step_timezone() {
  info "== timezone: ${TIMEZONE}"
  if [[ ! -e "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
    if [[ "${DRY_RUN}" == "yes" ]]; then
      warn "/usr/share/zoneinfo/${TIMEZONE} がまだありません (packages ステップで tzdata を導入します)"
    else
      die "タイムゾーンが見つかりません: ${TIMEZONE} (tzdata が入っているか確認してください)"
    fi
  fi
  if [[ "${HAS_SYSTEMD}" == "yes" ]] && command -v timedatectl >/dev/null; then
    if [[ "$(timedatectl show -p Timezone --value 2>/dev/null)" != "${TIMEZONE}" ]]; then
      run timedatectl set-timezone "${TIMEZONE}"
    else
      info "タイムゾーンは設定済みです"
    fi
  else
    if [[ "$(readlink -f /etc/localtime 2>/dev/null)" != "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
      run ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
      if [[ "${OS_FAMILY}" == "debian" ]]; then
        write_file /etc/timezone 0644 "${TIMEZONE}" || true
      fi
    else
      info "タイムゾーンは設定済みです"
    fi
  fi
  local chrony_unit="chronyd"
  [[ "${OS_FAMILY}" == "debian" ]] && chrony_unit="chrony"
  service_action enable --now "${chrony_unit}"
}

step_hostname() {
  if [[ -z "${HOSTNAME_FQDN}" ]]; then
    info "== hostname: HOSTNAME_FQDN が空なので変更しません"
    return 0
  fi
  info "== hostname: ${HOSTNAME_FQDN}"
  if [[ "$(hostname -f 2>/dev/null || hostname)" == "${HOSTNAME_FQDN}" ]]; then
    info "ホスト名は設定済みです"
    return 0
  fi
  if [[ "${HAS_SYSTEMD}" == "yes" ]]; then
    run hostnamectl set-hostname "${HOSTNAME_FQDN}"
  else
    write_file /etc/hostname 0644 "${HOSTNAME_FQDN}" || true
  fi
  if ! grep -qE "[[:space:]]${HOSTNAME_FQDN//./\\.}([[:space:]]|$)" /etc/hosts; then
    run sh -c "printf '127.0.1.1 %s %s\n' '${HOSTNAME_FQDN}' '${HOSTNAME_FQDN%%.*}' >> /etc/hosts"
  fi
}

step_user() {
  info "== user: 管理用ユーザー ${ADMIN_USER}"
  local sudo_group="sudo"
  [[ "${OS_FAMILY}" == "rhel" ]] && sudo_group="wheel"

  if id "${ADMIN_USER}" >/dev/null 2>&1; then
    info "ユーザー ${ADMIN_USER} は作成済みです"
  else
    run useradd --create-home --shell /bin/bash "${ADMIN_USER}"
    # パスワードはロックしたまま (公開鍵ログイン前提)
    run passwd -l "${ADMIN_USER}"
  fi

  if [[ " $(id -nG "${ADMIN_USER}" 2>/dev/null || true) " == *" ${sudo_group} "* ]]; then
    info "${ADMIN_USER} は ${sudo_group} グループに所属済みです"
  else
    run usermod -aG "${sudo_group}" "${ADMIN_USER}"
  fi

  # パスワードがロックされたユーザーは sudo でパスワードを入れられないため、
  # NOPASSWD を選ばない場合は sudo 前に passwd で設定してもらう
  if [[ "${ADMIN_SUDO_NOPASSWD}" == "yes" ]]; then
    local sudoers="/etc/sudoers.d/90-${ADMIN_USER}"
    if write_file "${sudoers}" 0440 "${ADMIN_USER} ALL=(ALL) NOPASSWD:ALL"; then
      [[ "${DRY_RUN}" == "yes" ]] || visudo -cf "${sudoers}" >/dev/null || { rm -f "${sudoers}"; die "sudoers の検証に失敗しました"; }
    fi
  else
    warn "sudo にはパスワードが必要です。'passwd ${ADMIN_USER}' でパスワードを設定してください"
  fi

  if [[ -n "${ADMIN_PUBKEYS}" ]]; then
    local home ssh_dir keys_file
    home="$(getent passwd "${ADMIN_USER}" | cut -d: -f6 || true)"
    [[ -n "${home}" ]] || home="/home/${ADMIN_USER}"
    ssh_dir="${home}/.ssh"
    keys_file="${ssh_dir}/authorized_keys"
    run install -d -m 0700 -o "${ADMIN_USER}" -g "${ADMIN_USER}" "${ssh_dir}"
    local key added=0
    while IFS= read -r key; do
      [[ -z "${key}" ]] && continue
      if [[ -f "${keys_file}" ]] && grep -qxF "${key}" "${keys_file}"; then
        continue
      fi
      if [[ "${DRY_RUN}" == "yes" ]]; then
        echo "[dry-run] append key to ${keys_file}: ${key:0:40}..."
      else
        printf '%s\n' "${key}" >> "${keys_file}"
      fi
      added=$((added + 1))
    done <<<"${ADMIN_PUBKEYS}"
    if [[ "${DRY_RUN}" == "no" ]]; then
      chown "${ADMIN_USER}:${ADMIN_USER}" "${keys_file}"
      chmod 0600 "${keys_file}"
      if command -v restorecon >/dev/null; then restorecon -R "${ssh_dir}" || true; fi
    fi
    info "公開鍵を ${added} 件追加しました"
  else
    warn "ADMIN_PUBKEYS が空のため、公開鍵は登録していません"
  fi
}

admin_has_keys() {
  local home
  home="$(getent passwd "${ADMIN_USER}" | cut -d: -f6 || true)"
  [[ -n "${home}" && -s "${home}/.ssh/authorized_keys" ]] && return 0
  # dry-run ではユーザー作成前でも鍵が設定されていれば OK とみなす
  [[ "${DRY_RUN}" == "yes" && -n "${ADMIN_PUBKEYS}" ]]
}

step_ssh() {
  info "== ssh: sshd の堅牢化 (ポート ${SSH_PORT})"
  command -v sshd >/dev/null || pkg_install openssh-server
  # RHEL 系はホスト鍵を sshd の初回起動時に作るため、まだ無ければここで作る
  # (sshd -t はホスト鍵が無いと失敗する。既存の鍵には触れない)
  if command -v ssh-keygen >/dev/null && ! compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
    run ssh-keygen -A
  fi
  local password_auth="${SSH_PASSWORD_AUTH}"

  # 締め出し防止: 公開鍵が無いのにパスワード認証を止めない
  if [[ "${password_auth}" == "no" ]] && ! admin_has_keys; then
    warn "${ADMIN_USER} に公開鍵が登録されていないため、パスワード認証は無効にしません"
    password_auth="yes"
  fi

  if [[ ! -f /etc/ssh/sshd_config && "${DRY_RUN}" == "yes" ]]; then
    info "openssh-server が未導入のため、Include の確認は本実行時に行います"
  elif ! grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config 2>/dev/null; then
    die "/etc/ssh/sshd_config に sshd_config.d の Include がありません。対応外の OpenSSH 設定です"
  fi

  # sshd は最初に読んだ値を採用するため、他の drop-in より先に読まれる名前にする
  local conf="/etc/ssh/sshd_config.d/01-server-init.conf"
  local content
  content="$(cat <<EOF
# ${SCRIPT_NAME} が管理しています。手で編集せず設定ファイルを変更して再実行してください
Port ${SSH_PORT}
PermitRootLogin ${SSH_PERMIT_ROOT_LOGIN}
PasswordAuthentication ${password_auth}
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
)"

  if [[ "${SSH_PORT}" != "22" && "${OS_FAMILY}" == "rhel" ]] && command -v getenforce >/dev/null \
     && [[ "$(getenforce)" != "Disabled" ]]; then
    command -v semanage >/dev/null || pkg_install policycoreutils-python-utils
    if [[ "${DRY_RUN}" == "yes" ]] || ! grep -Eq "^ssh_port_t[[:space:]].*[[:space:],]${SSH_PORT}(,|$)" <<<"$(semanage port -l)"; then
      run semanage port -a -t ssh_port_t -p tcp "${SSH_PORT}" || run semanage port -m -t ssh_port_t -p tcp "${SSH_PORT}"
    fi
  fi

  if write_file "${conf}" 0600 "${content}"; then
    if [[ "${DRY_RUN}" == "no" ]]; then
      install -d -m 0755 /run/sshd
      if ! sshd -t; then
        rm -f "${conf}"
        die "sshd の設定検証 (sshd -t) に失敗したため、変更を取り消しました"
      fi
    fi
    local unit="sshd"
    [[ "${OS_FAMILY}" == "debian" ]] && unit="ssh"
    service_action reload "${unit}"
    warn "今の SSH 接続を切らずに、別のターミナルから ${ADMIN_USER}@<host> -p ${SSH_PORT} で入れることを確認してください"
  else
    info "sshd の設定は変更ありません"
  fi
}

step_firewall() {
  info "== firewall: SSH(${SSH_PORT}/tcp) と ${FIREWALL_ALLOW:-追加なし} を許可"
  local rule
  if [[ "${OS_FAMILY}" == "debian" ]]; then
    command -v ufw >/dev/null || pkg_install ufw
    run ufw default deny incoming
    run ufw default allow outgoing
    run ufw allow "${SSH_PORT}/tcp" comment 'ssh'
    for rule in ${FIREWALL_ALLOW}; do run ufw allow "${rule}"; done
    run ufw --force enable
  else
    command -v firewall-cmd >/dev/null || pkg_install firewalld
    service_action enable --now firewalld
    if [[ "${HAS_SYSTEMD}" != "yes" ]]; then
      warn "systemd が無い環境のため firewalld のルール投入を省略しました"
      return 0
    fi
    run firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"
    for rule in ${FIREWALL_ALLOW}; do run firewall-cmd --permanent --add-port="${rule}"; done
    run firewall-cmd --reload
  fi
}

step_autoupdate() {
  if [[ "${ENABLE_AUTO_UPDATES}" != "yes" ]]; then
    info "== autoupdate: 無効 (ENABLE_AUTO_UPDATES=no)"
    return 0
  fi
  info "== autoupdate: セキュリティ更新の自動適用"
  if [[ "${OS_FAMILY}" == "debian" ]]; then
    pkg_install unattended-upgrades
    write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 \
'APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";' || info "unattended-upgrades は設定済みです"
  else
    pkg_install dnf-automatic
    local conf=/etc/dnf/automatic.conf
    if [[ -f "${conf}" ]] || [[ "${DRY_RUN}" == "yes" ]]; then
      if [[ "${DRY_RUN}" == "yes" ]] || ! grep -qx 'upgrade_type = security' "${conf}"; then
        run sed -i -e 's/^upgrade_type *=.*/upgrade_type = security/' -e 's/^apply_updates *=.*/apply_updates = yes/' "${conf}"
      fi
    fi
    service_action enable --now dnf-automatic.timer
  fi
}

step_swap() {
  if (( SWAP_SIZE_MB == 0 )); then
    info "== swap: 作成しない (SWAP_SIZE_MB=0)"
    return 0
  fi
  info "== swap: ${SWAP_SIZE_MB}MB の /swapfile"
  if [[ -f /swapfile ]]; then
    info "/swapfile は作成済みです"
  else
    run dd if=/dev/zero of=/swapfile bs=1M count="${SWAP_SIZE_MB}" status=none
    run chmod 0600 /swapfile
    run mkswap /swapfile
    run swapon /swapfile || warn "swapon に失敗しました (コンテナ内では使えません)"
  fi
  if ! grep -q '^/swapfile ' /etc/fstab; then
    run sh -c "echo '/swapfile none swap sw 0 0' >> /etc/fstab"
  fi
}

# ---------------------------------------------------------------------------
main() {
  parse_args "$@"
  if [[ "${DRY_RUN}" == "no" && "${EUID}" -ne 0 ]]; then
    die "root 権限で実行してください (sudo ${SCRIPT_NAME} ...)。確認だけなら --dry-run を付けてください"
  fi
  load_config
  validate_config
  detect_os
  [[ "${DRY_RUN}" == "yes" ]] && info "dry-run モードです。何も変更しません"

  local step ran=0
  for step in ${ALL_STEPS}; do
    if step_enabled "${step}"; then
      "step_${step}"
      ran=$((ran + 1))
    else
      info "== ${step}: スキップ"
    fi
  done
  info "完了しました (${ran} ステップ実行)"
}

main "$@"
