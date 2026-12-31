# CE100S G2 LAN port 復旧・起動時初期化（公開用ステージング）

Trend Micro Cloud Edge CE100S G2 の内蔵 Marvell 88E6190 switch を、機種固有の
DSA/PHY driver をロードせずに userspace から初期化し、外部 LAN ポートと Linux
bridge 経由の通信を成立させるためのスクリプトと記事のセットです。

このリポジトリは公開済み（[yangniao23/ce100s-g2](https://github.com/yangniao23/ce100s-g2)）で、
記事と実装を継続的にレビューして直していく前提です。変更はブランチを切って PR で出します
（運用は [`REVIEW.md`](REVIEW.md) を参照）。

## 記事

- [`docs/CE100S_G2_ZENN_ARTICLE.md`](docs/CE100S_G2_ZENN_ARTICLE.md)
  — 88E6190 の CMode と flood bit を起動時に復元し、`br0` で ping / DHCP まで
  通した基本構成（2026-07-29、CPU port 9）と、CPU port 10 も同一 L2 に置いて
  Linux 側は active-backup bond で予備 uplink にする dual uplink 構成
  （2026-08-20 以降）を1本にまとめた記事。

記事は旧本編・続編の2本を統合した1本です（2026-12-31 統合）。点検レポートの指摘（M1〜M5 と補強項目）に
加え、Gemini 2 本の査読指摘（2026-12-31）を反映済みです。
基本構成部分に埋め込んでいる `ce100s_switch_init.sh` は 2026-07-29
時点の最小版（215 行・参考）と明記し、現行版（1287 行）はこのリポジトリのルートにある
スクリプトを参照する構成です。

## 何をした機械か

対象は Trend Micro Cloud Edge CE100S G2（Trend Micro の LAN/WAN 向け小型 appliance）。

### ハードウェア構成

| Linux interface | PCI | controller / driver | つながり先 |
|---|---|---|---|
| `enp5s0` | `0000:05:00.0` | Intel I211 / `igb` | switch 外。管理回線と既定経路。**触らない** |
| `enp6s0` | `0000:06:00.0` | Intel I211 / `igb` | switch 外。本来の WAN1 / LAN8 bypass pair 側。現状 `NO-CARRIER` |
| `enp7s0f0` | `0000:07:00.0` | Intel X553 / `ixgbe` | Marvell 88E6190 **CPU port 9** |
| `enp7s0f1` | `0000:07:00.1` | Intel X553 / `ixgbe` | Marvell 88E6190 **CPU port 10** |

Marvell 88E6190 は port 0〜10 の 11 port を持ち、port 9 と port 10 が Linux 側
（X553）へ戻る CPU port です。筐体の GbE ポートは 8 つで、残る port 0〜8 が
外部 copper PHY 側の候補です（全端子と port 0〜8 の 1 対 1 対応および port 0 の
結線は未確定のため、初期化では port 0〜9 を対象にしています）。

### ソフトウェア

- Arch Linux
- カーネル付属の in-tree `ixgbe`（独自カーネルモジュール・パッチなし）
- DSA なし（`mv88e6xxx` / 機種固有 `aewin` driver をロードしない）
- userspace の `mdio`（[wkz/mdio-tools](https://github.com/wkz/mdio-tools) 1.3.2）と `mdio-netlink`
- systemd の oneshot unit による起動時設定
- NetworkManager（`br0`、必要に応じて `bond0`）
- ISC DHCP server（`br0` 専用の DHCPv4）
- `i2c-tools`（CPLD の読み取り確認に使う場合のみ）

## 完成形

この構成の完成形は次のとおりです。

> **in-tree `ixgbe` + DSA なし。userspace `mdio` による起動時設定 + `br0` + `dhcpd`。**

具体的には、起動時に `ce100s-switch-init.service` が 88E6190 の以下の volatile な
register だけを read-modify-write で復元します。

1. CPU port 9 の Port Status (`0x00`) の CMode を 1000BASE-X (`0x0009`) にする
2. CPU port 9 の MAC Control (`0x01`) の speed/duplex/flow control を `0x20ce` にする
3. port 0〜9 の Port Control (`0x04`) に flood bit `0x000c`
   （unknown-unicast `0x0004` + multicast/broadcast `0x0008`）を OR する

その上で Linux 側は `br0`（`192.168.100.1/24`）に接続し、`br0` 専用の
`ce100s-dhcpd.service` が DHCPv4 を配布します。

dual uplink 構成では、`br0` の下に active-backup の `bond0` を置き、
`enp7s0f0`（CPU port 9）を primary、`enp7s0f1`（CPU port 10）を backup として、
片方の不通時に切り替えられるようにしています。Linux から外へ出る active path は
常に 1 本です。

## この個体について分かっている障害と回避策

- **LAN8 端子は物理障害の状態です。** 88E6190 の内部 PHY 8 は management には応答しますが
  （BMCR `0x1140` など）、PHY reset・速度固定・MDI/MDI-X・autoneg のいずれでも
  link せず、VCT7 cable test は全 4 pair OPEN（`0x2222`）でした。driver や switch
  forwarding の設定では直りません。
- **`enp6s0`（本来の WAN1 用 I211）は `NO-CARRIER` のままです。** PHY 自体は応答しますが、
  link partner の信号を受けていません。
- **現状は WAN1 端子の信号が 88E6190 port 8 に収容されています。** そのため、
  WAN1 ジャックを「論理的な port 8」として使うことはできていますが、これは LAN8 の
  修復ではなく暫定回避です。筐体の LED 表示も実際の通信経路とは一致しません。
- 以上の調査は 2026-07-29〜2026-08-20 時点の対象個体での結果です。
  register 値・port 番号・interface 名は個体・revision・PCI バス番号に依存します。

## 収録ファイル

```text
ce100s-g2-public/
├── README.md                                   この文書
├── REVIEW.md                                   継続レビューの運用ルール
├── docs/
│   └── CE100S_G2_ZENN_ARTICLE.md              記事（旧本編・続編を統合）
├── ce100s_switch_init.sh                      88E6190 の起動時初期化・check・Port 10 操作
├── ce100s_dual_uplink_nm.sh                   br0 -> bond0 -> enp7s0f0/enp7s0f1 の NetworkManager 操作
├── ce100s_dual_uplink_boot.sh                  dual uplink の起動時 transaction と safe state
├── ce100s_collect_state.sh                    read-only 状態採取（MII helper のパスは環境変数化）
├── systemd/
│   ├── ce100s-switch-init.service             起動時 switch 初期化（apply + check）
│   ├── ce100s-dual-uplink.service             起動時 dual uplink transaction
│   ├── ce100s-dhcpd.service                   br0 専用 DHCPv4
│   └── ce100s-port10.service                  旧・隔離 Port 10 用（既定では起動しない）
├── config/
│   ├── dhcpd-ce100s.conf                     ISC dhcpd 設定例
│   └── modules-load.d/ce100s-mdio-netlink.conf   mdio_netlink の早期ロード
└── tests/
    ├── test_ce100s_switch_init.sh            fake MDIO による switch init のテスト
    ├── test_ce100s_dual_uplink_boot.sh       fake command による boot wrapper のテスト
    ├── capture_dual_uplink_arp.py            active/standby の ARP 重複抑止の capture
    ├── fake-mdio/mdio                       テスト用 fake mdio
    └── fake-dual-uplink/{nm,switch}         テスト用 fake command
```

## 必要な環境

- CE100S G2 相当の個体（Intel X553 ×2 + Marvell 88E6190）
- Arch Linux などの Linux（systemd、NetworkManager、ISC dhcpd）
- `mdio-tools` 1.3.2 の `mdio` command と、**実行中カーネルに一致する**
  `mdio_netlink` module（`mdio-netlink-dkms` など）
- root 権限（`mdio` の register 読み書きは root / `CAP_NET_ADMIN` が必要）
- 管理回線が切れた場合に使えるローカルコンソールまたは現地復旧手段

`mdio_netlink` は起動中の kernel と headers が一致していないと `modprobe` できません。
`/usr/bin/mdio` と `/usr/local/sbin/ce100s-*` の配置は systemd unit の前提です。

## 再現手順

### 0. いきなり実機へ書かない

まず記事の図と「書き換える register」を確認し、対象個体の interface 名・PCI アドレス・
MDIO bus 名が一致することを read-only で確かめてください。
`enp5s0` がインターネット接続と既定経路を持つ場合、`enp5s0` の設定変更・down・
driver 解除・PCI reset は禁止です。

### 1. 現状を read-only で採取する

```sh
sudo ./ce100s_collect_state.sh | tee "ce100s-state-$(date +%Y%m%d-%H%M%S).log"
```

このスクリプトは interface、address、route、bridge、PCI、ethtool、module、
MDIO switch register（port 0〜10 の `0x00` / `0x04`）、MII、
CPLD の read だけを行います。

`mdio_netlink` がロード済みであることも確認します。

```sh
grep '^mdio_netlink ' /proc/modules
ls -d /sys/class/mdio_bus/ixgbe-mdio-0000:07:00.0
```

bus 名は PCI アドレス依存なので、異なる場合は `CE100S_MDIO_BUS` で上書きします。

### 2. スクリプトと設定をインストールする

```sh
sh -n ce100s_switch_init.sh
sh -n ce100s_dual_uplink_nm.sh
sh -n ce100s_dual_uplink_boot.sh
sh -n ce100s_collect_state.sh

sudo install -o root -g root -m 0755 ce100s_switch_init.sh /usr/local/sbin/ce100s-switch-init
sudo install -o root -g root -m 0755 ce100s_dual_uplink_nm.sh /usr/local/sbin/ce100s-dual-uplink-nm
sudo install -o root -g root -m 0755 ce100s_dual_uplink_boot.sh /usr/local/sbin/ce100s-dual-uplink-boot

sudo install -o root -g root -m 0644 systemd/ce100s-switch-init.service /etc/systemd/system/
sudo install -o root -g root -m 0644 systemd/ce100s-dual-uplink.service /etc/systemd/system/
sudo install -o root -g root -m 0644 systemd/ce100s-dhcpd.service /etc/systemd/system/
sudo install -D -o root -g root -m 0644 config/dhcpd-ce100s.conf /etc/ce100s/dhcpd.conf
sudo install -D -o root -g root -m 0644 config/modules-load.d/ce100s-mdio-netlink.conf \
    /etc/modules-load.d/ce100s-mdio-netlink.conf

sudo systemctl daemon-reload
```

ここで入れた同梱の `ce100s-dhcpd.service` は dual uplink 連鎖用です。
bond0 を作らない基本構成で DHCP を使う場合は、そのまま enable せず、
3.3 節の基本構成用 unit 例で置き換えてください。

`config/modules-load.d/ce100s-mdio-netlink.conf` は `mdio_netlink` を
`systemd-modules-load.service` で早期ロードします。
`ce100s_switch_init.sh` 側にも、未ロード時の `modprobe`（apply 系 mode のみ）と
MDIO bus を最大 30 秒待つ fallback があります。

### 3. 基本構成（CPU port 9 + br0 + dhcpd）

#### 3.1 switch register の確認と適用

`check` は register を書き換えません。ただし `mdio_netlink` が未ロードの場合は
read-only を守るため `modprobe` せずに失敗します。

```sh
sudo /usr/local/sbin/ce100s-switch-init check
sudo /usr/local/sbin/ce100s-switch-init apply
sudo /usr/local/sbin/ce100s-switch-init check
```

`apply` は CPU port 9 が link-up で想定外の MAC/CMode を持つ場合、書き込みを拒否します。
書き込みは確認済み mask の read-modify-write で、各 write 後に readback します。

#### 3.2 br0 の作成（NetworkManager）

基本構成では `br0` に `192.168.100.1/24` を付け、member は `enp7s0f0` だけにします。

```sh
sudo nmcli connection add type bridge ifname br0 con-name br0 \
    ipv4.method manual ipv4.addresses 192.168.100.1/24 \
    ipv4.gateway "" ipv6.method auto

sudo nmcli connection add type ethernet ifname enp7s0f0 \
    con-name br0-slave controller br0 port-type bridge

sudo nmcli connection up br0
```

`enp7s0f1`（CPU port 10）には IP address を設定せず、DHCP client も動かしません。
`enp7s0f1` 用の既存 profile がある場合は、`ipv4.method disabled ipv6.method ignore connection.autoconnect no`
に設定します（後の dual uplink rollback でこの profile が `connection.autoconnect yes` に戻されて有効化されるため、DHCP client を残さないようにします）。

#### 3.3 起動時初期化と DHCP

```sh
sudo systemctl enable --now ce100s-switch-init.service
```

`ce100s-switch-init.service` は oneshot で、`ExecStartPost` に `check` を持ちます。

`br0` で DHCPv4 を配布する場合は `ce100s-dhcpd.service` を使います。
ただし同梱の unit は dual uplink 連鎖用で、
`Requires=ce100s-dual-uplink.service` / `PartOf=ce100s-dual-uplink.service` を
含みます。**bond0 を作らない基本構成**で DHCP を使う場合は、同梱 unit の代わりに
次の例を使ってください（同梱の `ce100s-dhcpd.service` は変更していません。
そのまま使う場合は先に dual uplink 構成を完成させます）。
この例は `/etc/systemd/system/ce100s-dhcpd.service` として配置し
（同梱 unit を置き換えます）、`daemon-reload` してから enable してください。

```ini
[Unit]
Description=CE100S G2 DHCPv4 server on br0 (without dual-uplink chain)
After=ce100s-switch-init.service NetworkManager-wait-online.service
Wants=NetworkManager-wait-online.service

[Service]
Type=simple
User=dhcp
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
StateDirectory=ce100s-dhcpd
RuntimeDirectory=ce100s-dhcpd
ExecStartPre=/usr/bin/test -e /sys/class/net/br0
ExecStartPre=/usr/bin/touch /var/lib/ce100s-dhcpd/dhcpd.leases
ExecStart=/usr/bin/dhcpd -4 -f -q -cf /etc/ce100s/dhcpd.conf -lf /var/lib/ce100s-dhcpd/dhcpd.leases -pf /run/ce100s-dhcpd/dhcpd.pid br0
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
```

```sh
sudo systemctl enable --now ce100s-dhcpd.service
```

`ce100s-dhcpd.service` は `br0` のみに bind し、`192.168.100.100`〜`192.168.100.199`
を配布します（unit 実行ユーザーは `dhcp`、ISC DHCP の `dhcp` package が必要）。

#### 3.4 疎通確認

```sh
sudo systemctl status ce100s-switch-init.service
sudo /usr/local/sbin/ce100s-switch-init check
ip addr show br0
ip neigh show dev br0
bridge fdb show br br0
ping -c 5 -W 1 -I br0 192.168.100.2
```

外部 PC の IP address は環境に合わせてください。

### 4. 予備 uplink（CPU port 10 / bond0）を使う場合

dual uplink 構成は任意です。基本構成ができてから、次の順で進めます。
`ce100s_dual_uplink_nm.sh` は既存の `br0` / `br0-slave` と
`enp7s0f1` profile（既定名 `enp7s0f1`）を前提に、
`br0 -> bond0(active-backup) -> enp7s0f0/enp7s0f1` を作ります。
既存 profile 名が違う場合は `CE100S_ORIGINAL_PORT10_PROFILE` などで上書きします。
`enp7s0f1` の profile がまだ存在しない場合は、先に IP なし・autoconnect 無効の
profile を作っておきます。

```sh
sudo nmcli connection add type ethernet ifname enp7s0f1 con-name enp7s0f1 \
    ipv4.method disabled ipv6.method ignore connection.autoconnect no
```

初回移行時に Port 10 がまだ cold 状態（2500BASE-X・link down）の場合は、
`ce100s-dual-uplink-nm apply`（両 slave の `MII Status: up` を 10 秒待つ）の前に、
隔離 mode 経由で Port 10 の L1 を 1000BASE-X 1G/full に上げ、full-mesh かつ Port 10
forwarding 停止（`0x007c`）の状態を作っておきます（使用する外部 port は例では switch port 4。
なお `port10-*` 系 mode は対象個体の実測値である Port 9 `0x0e09`/`0x20ce`/`0x007f` と、
Port 10・対象外部 port の Port Control の state 以外 `0x007c` を preflight で確認します）。

```sh
sudo CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    /usr/local/sbin/ce100s-switch-init port10-isolate-apply
sudo CE100S_PORT10_USER_PORT=4 \
    /usr/local/sbin/ce100s-switch-init port10-apply
sudo CE100S_PORT10_USER_PORT=4 CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1 \
    /usr/local/sbin/ce100s-switch-init port10-isolate-activate
sudo CE100S_PORT10_USER_PORT=4 \
    /usr/local/sbin/ce100s-switch-init port10-shared-prepare
```

続いて Linux 側の `bond0` を作成します。

```sh
sudo /usr/local/sbin/ce100s-dual-uplink-nm plan
sudo /usr/local/sbin/ce100s-dual-uplink-nm apply
cat /proc/net/bonding/bond0
```

switch 側は、使用する外部 port（例では switch port 4）を明示して shared-L2 の
bootstrap（Port 10 の forwarding 有効化）を実行し、check 後に起動時 service を有効化します
（3.3 節で基本構成用の `ce100s-dhcpd.service` に置き換えていた場合は、同梱の
`systemd/ce100s-dhcpd.service` を再配置して `daemon-reload` してください。外部 port が 4 以外の
場合は `ce100s-dual-uplink.service` の `CE100S_PORT10_USER_PORT` も変更します）。

```sh
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-shared-bootstrap
sudo /usr/local/sbin/ce100s-dual-uplink-boot check
sudo systemctl enable --now ce100s-dual-uplink.service
```

一度 `bond0` 関連 profile が保存されれば、以後の再起動では `ce100s-dual-uplink.service` が
`ce100s-switch-init.service` の後、`ce100s-dhcpd.service` の前に、上記 bootstrap と check を
一つの transaction として実行します。
check に失敗した場合は full-mesh を保ったまま Port 10 だけを forwarding 停止し、
Port 9 の経路を残します。

異常時に full-mesh を保ったまま Port 9 単独の基本構成（`br0 -> enp7s0f0`）へ戻す
rollback は順序が重要です（永続化する場合は `ce100s-dual-uplink.service` も disable し、DHCP を使う場合は
3.3 節の基本構成用 unit に戻します）。

```sh
sudo /usr/local/sbin/ce100s-dual-uplink-boot safe
sudo /usr/local/sbin/ce100s-dual-uplink-nm rollback
```

これで全 11 port が full-mesh のまま Port 10 だけ forwarding 停止になり、Linux 側は
`br0 -> enp7s0f0` に戻ります（`port10-shared-restore` は指定外部 port と Port 10 の
隔離 layout へ戻す command のため、通常の full-mesh 基本構成への切り戻しでは実行しません。
Port 10 の L1 まで cold 相当の 2500BASE-X・link down に戻して full-mesh に復帰させる場合は、
続けて `port10-shared-restore` → `port10-isolate-deactivate` → `port10-restore` →
`port10-isolate-restore` を順に実行します）。

### 5. テスト

fake mdio / fake command を使うため、実機の network や register には触れません。

```sh
sh tests/test_ce100s_switch_init.sh
sh tests/test_ce100s_dual_uplink_boot.sh
```

2026-12-30 時点のステージングでは両方とも `all ... tests passed` で終了しました。

## 設定の上書き用環境変数

スクリプトは主に次の環境変数を受け付けます。

- `ce100s_switch_init.sh`: `CE100S_MDIO_BUS`、`CE100S_SWITCH_PORTS`、
  `CE100S_CPU_PORT`、`CE100S_BUS_WAIT_SECONDS`、`CE100S_LINK_WAIT_SECONDS`、
  `CE100S_TOPOLOGY_WAIT_SECONDS`、`CE100S_PORT10_USER_PORT`、
  `CE100S_PORT10_ALLOW_ACTIVE_USER_PORT`
- `ce100s_dual_uplink_nm.sh`: `CE100S_MANAGEMENT_IF`、`CE100S_MANAGEMENT_PREFIX`、
  `CE100S_BRIDGE_IF`、`CE100S_BRIDGE_ADDRESS`、`CE100S_BOND_IF`、
  `CE100S_PORT9_IF`、`CE100S_PORT10_IF`、`CE100S_ORIGINAL_PORT9_PROFILE`、
  `CE100S_ORIGINAL_PORT10_PROFILE`、`CE100S_BOND_PROFILE`、
  `CE100S_BOND_PORT9_PROFILE`、`CE100S_BOND_PORT10_PROFILE`
- `ce100s_dual_uplink_boot.sh`: `CE100S_SWITCH_COMMAND`、`CE100S_NM_COMMAND`
- `ce100s_collect_state.sh`: `CE100S_MII_READ`

全一覧は `grep -n 'CE100S_' *.sh` で確認できます。値を変えた場合は、`tests/` の
fake 前提と、`ce100s_switch_init.sh` 内の Port 10 チェックが `enp7s0f0` /
`enp7s0f1` / `bond0` / `br0` を固定で参照している点に注意してください。

## 安全境界と注意

- **`enp5s0` は管理回線です。** スクリプトも unit も `enp5s0` の address / route / link /
  driver を変更しません。実機では `enp5s0` を実験対象にしないでください。
- **対象個体の register 値は流用しないでください。** 88E6190 の値は個体・revision 依存です。
  CMode、MAC Control、Port Control は確認済み mask の read-modify-write だけで操作します。
- **CPLD / NVRAM / GPIO / 未確認 register への書き込みは含みません。** 意味の確定していない
  command を総当たりしないでください（対象個体では過去に NVRAM 保存を伴う操作で
  `enp6s0` の持続的な link down が始まったと推定しています）。
- **`apply` 系 mode は書き込みます。** `check` は書き込まず、`mdio_netlink`
  が未ロードなら `modprobe` せずに失敗します。書き込み前に必ず `check` と現状採取を行って
  ください。
- **reboot や network service 再起動は接続を失うことがあります。** 許可と現地復旧手段を
  確保してから行ってください。
- `ce100s-dhcpd.service` は `br0` の address 配布までの設定です。NAT、firewall、IP
  forwarding、インターネット共有は含みません。
- `ce100s_collect_state.sh` の interface 名一覧と MDIO bus 名は固定です。
  対象個体と異なる場合は値を書き換えてください（環境変数化は未対応です。
  `CE100S_MII_READ` のみ環境変数です）。

## このステージングで行った秘匿値除去・マスク

- 元の作業ディレクトリの **生ログ、実運用の MAC address、シリアル、ホスト名、
  個人の管理 IP、認証情報は収録していません**。
- `systemd/*.service` の `Documentation=` 行にあった作成者のローカル個人パスは除去しました。
- `ce100s_collect_state.sh`（コピー）は MII helper の固定パスを廃止し、
  `CE100S_MII_READ`（既定 `mii_read`）を `PATH` から探す形に変更しました。
- `CE100S_G2_REPRODUCIBLE_RUNBOOK.md`（実測ログ・実 MAC・管理 IP・個人パスを含む
  作業用の正本）と状態採取ログは、公開用リポジトリには含めていません。
- 記事は旧本編・続編（2本）を1本に統合した版を収録しています。記事中の IP address は実験用の
  RFC1918 address（`192.168.100.0/24`、`192.168.50.0/24`）です。

## 公開前の既知の未整備点（要確認）

1. **記事は1本に統合済みです。** 旧本編・続編のタイトル参照と相互リンクは解消し、
   見出し参照も統合後の構成に合わせています。
2. **dual uplink 構成は 2026-12-31 の実 reboot で確認済みです。** 3 unit すべて成功し、
   全11 port の full-mesh、Port 9/10 の `0x0e09`（1G/full）、bond0 active-backup
   （active=`enp7s0f0`）、管理回線 `enp5s0` の維持を確認しています。記事はこの結果を反映済みです。
3. **管理網の subnet / gateway（`192.168.50.0/24`、`192.168.50.254`）を記事に
   残しています。** RFC1918 のためそのまま公開できる判断ですが、隠したい場合は
   記事と本 README の両方をマスクしてください。
4. **ライセンスは未設定です。** 公開前に決めてください。
5. **`CE100S_G2_REPRODUCIBLE_RUNBOOK.md` は公開物に含めていません。** 実測ログ・
   実 MAC・管理 IP・個人パスを含むため、公開する場合はマスク版の作成が必要です。
   記事の末尾にはこの旨を注記済みです。
6. 記事の `ce100s-switch-init.service` の例は同梱の `systemd/ce100s-switch-init.service` と
   同一です。modules-load 設定のインストール手順は記事本文と本 README の
   「2. スクリプトと設定をインストールする」の両方に記載しています。
7. 記事の基本構成部分に埋め込んでいる `ce100s_switch_init.sh` は 2026-07-29 時点の最小版（215 行・参考）で、
   現行版（1287 行）との差（`check` 時の `mdio_netlink` の扱い、`apply` の書き込み順と
   live guard、masked readback）は本文で注記済みです。現行版はこのリポジトリの
   ルートにある `ce100s_switch_init.sh` を参照してください。
8. **公開リポジトリ URL は `https://github.com/yangniao23/ce100s-g2` に確定しました。**
   記事と README の URL を差し替え済みです。
9. **情報募集の共有先は Zenn のコメント欄か GitHub Issue（`https://github.com/yangniao23/ce100s-g2/issues`）と記載しています。**
   リポジトリ公開後に Issue が開けることを確認してください。
