#!/usr/bin/env bash
# server-init.sh を Docker コンテナ内で実行して動作確認するテスト
# 使い方: tests/run-in-docker.sh [debian:12 rockylinux:9 ...]
# 確認内容: dry-run で何も変わらないこと / 本実行が成功すること /
#           2 回目の実行で sshd 設定が変わらないこと / sshd -T の実効値 / ユーザーと鍵
set -Eeuo pipefail
cd "$(dirname "$0")/.."

images=("$@")
[[ ${#images[@]} -gt 0 ]] || images=(debian:12 ubuntu:24.04 rockylinux:9)

keydir="$(mktemp -d)"
trap 'rm -rf "${keydir}"' EXIT
ssh-keygen -q -t ed25519 -N '' -C test@example -f "${keydir}/id_ed25519"

cat > "${keydir}/test.conf" <<CONF
ADMIN_USER="deploy"
ADMIN_PUBKEY_FILE="/work/key/id_ed25519.pub"
ADMIN_SUDO_NOPASSWD="yes"
SSH_PORT="2222"
TIMEZONE="Asia/Tokyo"
EXTRA_PACKAGES="jq"
FIREWALL_ALLOW="80/tcp 443/tcp"
CONF
chmod 600 "${keydir}/test.conf"

# プロキシ配下などで追加設定が必要な場合:
#   DOCKER_RUN_OPTS="--network host -v /path/ca.crt:/ca.crt:ro"  docker run に渡す追加オプション
#   CONTAINER_SETUP="..."  テスト前にコンテナ内で実行するコマンド (リポジトリやプロキシの設定など)
read -r -a extra_opts <<<"${DOCKER_RUN_OPTS:-}"

fail=0
for image in "${images[@]}"; do
  echo "===== ${image} ====="
  if docker run --rm "${extra_opts[@]}" -e CONTAINER_SETUP="${CONTAINER_SETUP:-}" -v "${PWD}:/src:ro" -v "${keydir}:/work/key:ro" "${image}" bash -euo pipefail -c '
      if [[ -n "${CONTAINER_SETUP}" ]]; then eval "${CONTAINER_SETUP}"; fi
      cp /work/key/test.conf /tmp/test.conf && chmod 600 /tmp/test.conf
      # 1) dry-run は何も変更しない
      bash /src/server-init.sh -c /tmp/test.conf --dry-run > /tmp/dry.log 2>&1 || { cat /tmp/dry.log; exit 1; }
      ! id deploy >/dev/null 2>&1 || { echo "NG: dry-run でユーザーが作られた"; exit 1; }
      test ! -e /etc/ssh/sshd_config.d/01-server-init.conf || { echo "NG: dry-run で設定が書かれた"; exit 1; }
      echo "OK: dry-run では何も変更されない"
      # 2) 本実行 (コンテナ内では ufw/firewalld が動かないため firewall は除外)
      bash /src/server-init.sh -c /tmp/test.conf --skip firewall > /tmp/run1.log 2>&1 || { cat /tmp/run1.log; exit 1; }
      echo "OK: 1 回目の実行が成功"
      # 3) 2 回目 (冪等性)
      bash /src/server-init.sh -c /tmp/test.conf --skip firewall > /tmp/run2.log 2>&1 || { cat /tmp/run2.log; exit 1; }
      grep -q "sshd の設定は変更ありません" /tmp/run2.log
      grep -q "ユーザー deploy は作成済みです" /tmp/run2.log
      grep -q "公開鍵を 0 件追加しました" /tmp/run2.log
      echo "OK: 2 回目は変更なし (冪等)"
      # 4) 実効値の確認
      t=$(sshd -T -C user=deploy,host=localhost,addr=127.0.0.1)
      grep -qx "port 2222" <<<"$t"
      grep -qx "permitrootlogin no" <<<"$t"
      grep -qx "passwordauthentication no" <<<"$t"
      grep -qx "maxauthtries 3" <<<"$t"
      echo "OK: sshd -T の実効値 (port 2222, root 禁止, パスワード認証禁止)"
      test "$(stat -c %a /home/deploy/.ssh/authorized_keys)" = 600
      test "$(stat -c %U /home/deploy/.ssh/authorized_keys)" = deploy
      grep -q test@example /home/deploy/.ssh/authorized_keys
      sudo -n -u deploy sudo -n true
      echo "OK: ユーザー deploy / 公開鍵 / sudo"
      test "$(readlink -f /etc/localtime)" = /usr/share/zoneinfo/Asia/Tokyo
      command -v jq >/dev/null
      echo "OK: タイムゾーン Asia/Tokyo / 追加パッケージ"
      # 5) 鍵がない場合はパスワード認証を止めない (締め出し防止)
      printf "ADMIN_USER=\"nokey\"\nSSH_PORT=\"22\"\n" > /tmp/nokey.conf && chmod 600 /tmp/nokey.conf
      rm -f /etc/ssh/sshd_config.d/01-server-init.conf
      bash /src/server-init.sh -c /tmp/nokey.conf --only user,ssh > /tmp/run3.log 2>&1
      t=$(sshd -T -C user=nokey,host=localhost,addr=127.0.0.1)
      grep -qx "passwordauthentication yes" <<<"$t"
      echo "OK: 公開鍵が無いときはパスワード認証を残す"
    '; then
    echo "PASS: ${image}"
  else
    echo "FAIL: ${image}"; fail=1
  fi
done
exit "${fail}"
