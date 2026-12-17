# linux-server-init

新しく用意した Linux サーバー (VPS・クラウドのインスタンスなど) の初期設定を、1 本のシェルスクリプトでまとめて行います。

- 設定は設定ファイルに書き、スクリプト本体は編集不要
- 何度実行しても同じ結果になる (冪等)
- `--dry-run` で、実行するコマンドと書き込む設定ファイルの中身を事前に確認できる
- SSH の締め出し事故を防ぐ仕組みつき

## できること

| ステップ | 内容 |
|---|---|
| `packages` | パッケージの更新と基本ツールの導入 (curl, vim, git, chrony など) |
| `timezone` | タイムゾーン設定と時刻同期 (chrony) |
| `hostname` | ホスト名の設定 (指定したときだけ) |
| `user` | 管理用ユーザーの作成、sudo 権限、SSH 公開鍵の登録 |
| `ssh` | sshd の堅牢化 (root ログイン禁止、パスワード認証禁止、ポート変更、試行回数制限) |
| `firewall` | ファイアウォール (Debian 系: ufw / RHEL 系: firewalld) |
| `autoupdate` | セキュリティ更新の自動適用 (unattended-upgrades / dnf-automatic) |
| `swap` | スワップファイルの作成 (指定したときだけ) |

## 対応 OS

- Ubuntu 22.04 / 24.04
- Debian 12
- RHEL 9 系 (Rocky Linux 9, AlmaLinux 9)

`/etc/ssh/sshd_config.d/` を読み込む OpenSSH が前提です (上記 OS は標準で対応)。

## 使い方

```bash
git clone https://github.com/HegiKats/linux-server-init.git
cd linux-server-init

# 設定ファイルを作る (root だけが読み書きできるようにする)
sudo cp server-init.conf.example server-init.conf
sudo chown root:root server-init.conf
sudo chmod 600 server-init.conf
sudo vi server-init.conf

# まず dry-run で内容を確認
sudo ./server-init.sh -c server-init.conf --dry-run

# 問題なければ実行
sudo ./server-init.sh -c server-init.conf
```

一部のステップだけ実行・除外することもできます。

```bash
sudo ./server-init.sh -c server-init.conf --only user,ssh
sudo ./server-init.sh -c server-init.conf --skip firewall,swap
./server-init.sh --list-steps
```

実行ログは `/var/log/server-init.log` に残ります。

## 主な設定項目

| 変数 | 既定値 | 説明 |
|---|---|---|
| `ADMIN_USER` | `admin` | 作成する管理用ユーザー |
| `ADMIN_PUBKEYS` / `ADMIN_PUBKEY_FILE` | 空 | 登録する SSH 公開鍵 (文字列 / ファイル) |
| `ADMIN_SUDO_NOPASSWD` | `no` | `yes` で sudo のパスワード入力を省略 |
| `SSH_PORT` | `22` | SSH のポート。RHEL 系で SELinux が有効なら `semanage` で許可も追加 |
| `SSH_PERMIT_ROOT_LOGIN` | `no` | root での SSH ログイン |
| `SSH_PASSWORD_AUTH` | `no` | パスワード認証 |
| `TIMEZONE` | `Asia/Tokyo` | タイムゾーン |
| `HOSTNAME_FQDN` | 空 | 空ならホスト名は変更しない |
| `EXTRA_PACKAGES` | 空 | 追加で入れるパッケージ |
| `ENABLE_EPEL` | `yes` | RHEL 系で EPEL を有効にする (`htop` などは EPEL にある) |
| `FIREWALL_ALLOW` | `80/tcp 443/tcp` | 許可するポート (SSH ポートは自動で許可) |
| `ENABLE_AUTO_UPDATES` | `yes` | セキュリティ更新の自動適用 |
| `SWAP_SIZE_MB` | `0` | スワップファイルのサイズ。0 なら作らない |

全項目は [server-init.conf.example](server-init.conf.example) を参照してください。

## 安全のための仕組み

- **締め出し防止:** 管理ユーザーに公開鍵が 1 本も登録されていない場合、`SSH_PASSWORD_AUTH=no` でもパスワード認証は止めません。
- **設定の検証:** sshd の設定は `sshd -t` で検証し、失敗したら書き込んだ設定を消して元に戻します。sudoers も `visudo -c` で検証します。
- **設定は別ファイルに:** sshd は `/etc/ssh/sshd_config.d/01-server-init.conf` に書き、元の `sshd_config` は触りません。クラウドのイメージが置く `50-cloud-init.conf` などより先に読まれる名前にしています。
- **設定ファイルの権限確認:** 設定ファイルは root が実行時に読み込むため、root 以外が書き換えられる状態なら実行を止めます。
- **変更があったときだけ書き込み:** 中身が同じなら設定ファイルを書き換えず、サービスの再読み込みもしません。

## 実行後に確認すること

1. **今の SSH 接続は切らずに**、別のターミナルから新しいユーザー・ポートでログインできることを確認してください。
2. `ADMIN_SUDO_NOPASSWD=no` の場合は、`sudo passwd <ADMIN_USER>` でパスワードを設定してから sudo を使ってください。
3. クラウドのセキュリティグループ (AWS のセキュリティグループ、OCI のセキュリティリストなど) でも、変更した SSH ポートを許可してください。

## テスト

`shellcheck` による静的解析と、Docker コンテナ内での実行テストを用意しています。

```bash
shellcheck -x server-init.sh tests/run-in-docker.sh
bash tests/run-in-docker.sh                 # debian:12 ubuntu:24.04 rockylinux:9
bash tests/run-in-docker.sh ubuntu:24.04    # OS を指定
```

コンテナ内テストで確認していること:

- `--dry-run` では何も変更されない
- 本実行が成功し、2 回目の実行では何も変更されない (冪等性)
- `sshd -T` の実効値でポート・root ログイン禁止・パスワード認証禁止が反映されている
- ユーザー・公開鍵のパーミッション・sudo・タイムゾーン
- 公開鍵が無い場合はパスワード認証を残す

コンテナ内では systemd とファイアウォールが動かないため、サービスの再起動と `firewall` ステップはテスト対象外です。この 2 つは実機 (または VM) で確認してください。

## 注意

- 既存の本番サーバーに適用する前に、必ず `--dry-run` で内容を確認し、検証用の環境で試してください。
- このスクリプトは初期設定の土台です。用途 (Web サーバー、DB サーバーなど) に応じた設定は別途行ってください。

## ライセンス

Copyright (c) 2026 HegiKats. All rights reserved.

作品例として閲覧のみを目的に公開しています。許可なく使用・複製・改変・再配布することはできません。詳しくは [LICENSE](LICENSE) を参照してください。
