---
title: "「CE100S G2で遊べなかった記録」の続き: 88E6190のfloodとCModeを起動時に戻し、dual uplinkにする"
emoji: "🔌"
type: "tech"
topics: ["linux", "network", "ethernet", "bonding", "systemd"]
published: false
---

## きっかけ

ソラリスノアソビバ（旧 Sora JUNK Laboratory）の[「TrendMicro Cloud Edge CE100s G2 で遊べなかった記録」](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html)という記事があります。

この機械（以下CE100S G2）には、Intel I211が2ポート、Intel X553 Backplaneが2ポート載っています。そしてX553の先にMarvell 88E6190というswitch ICがあり、そこから筐体の8つのGbEポートが出ている。先行記事はそこまで突き止めていました（[「ネットワークアダプタ」節](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html#ネットワークアダプタ)の`lspci`出力と、直後のNIC構成の箇条書き）。元OSに`dsa-drv`、`mv88e6190-drv`、機種固有制御らしい`aewin`が入っていること（[「固有部分に関係してそうなパッケージ」節](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html#固有部分に関係してそうなパッケージ)）、`/usr/vtm/scripts/switch.sh`が内部interfaceを上げてdriverを読み込んでいること（[「88E6190をethに見せかけるコードだと思う」節](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html#88e6190をethに見せかけるコードだと思う)）も調べられています。

ただ、Proxmox VEに入れ替えた環境ではLANポートが初期化できず、独自driverを書いても「受信はできるが送信できない」というところで記録が終わっていました（[「ネットワークアダプタ」節](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html#ネットワークアダプタ)末尾）。

同じ機種の別個体が手元にあったので、Arch Linuxを入れて続きを追ってみました。知りたかったのは5つです。

1. X553と88E6190は、どのportでつながっているのか
2. link upしているのに送信できないのは何が足りないのか
3. 機種固有のDSA（Distributed Switch Architecture）driverなしで、確認済みの最小設定だけ復元できるか
4. cold bootで消える設定はどれで、起動時に戻せるか
5. 使っていなかったCPU port 10を、予備のuplinkとして使えるか

結果として、この個体で足りなかったのはX553と88E6190の内部link設定と、88E6190のflood設定の2つでした。機種固有driverはロードせず、標準の`ixgbe`と`mdio-tools`だけで外部LANポートまでpingが通るところまで再現できています。さらに2026-08-20以降は、CPU port 10も同じL2に参加させ、`enp7s0f0`をprimary、`enp7s0f1`をbackupとするactive-backup bond経由の予備uplink構成まで作りました（2026-12-31の実rebootで起動時復元まで確認済みです）。

使ったスクリプトと設定は[公開リポジトリ（yangniao23/ce100s-g2）](https://github.com/yangniao23/ce100s-g2)にまとめています。

:::message
この記事の前半は 2026-07-29 時点の基本構成（CPU port 9、`br0 -> enp7s0f0`）の記録、後半の「その後の発展: Port 10も同じL2に参加させてdual uplinkにする」節は 2026-08-20 以降に追加した dual uplink 構成（CPU port 10、`br0 -> bond0 -> enp7s0f0/enp7s0f1`）の記録です。register値やport番号は個体・revision依存なので、他機種や別個体へそのまま流用しないでください。
:::

## 結論から

通信が成立した経路はこれです。CPU portは88E6190からLinux側へ戻る内部port、`br0`は`enp7s0f0`を収容するLinux bridgeです。

```text
外部PC
  -> 筐体LAN端子
  -> Marvell 88E6190 外部port
  -> Marvell 88E6190 CPU port 9
  -> Intel X553 enp7s0f0
  -> br0 (192.168.100.1/24)
```

必要だった処理は3つだけでした。

1. CPU port 9のCModeを2500BASE-Xから1000BASE-Xへ戻す
2. CPU port 9のMACを1 Gbit/s、full duplexへ固定する
3. 外部portとCPU portのPort Controlに、floodを許可するbit `0x000c`を足す

あとは`enp7s0f0`を`br0`に入れれば、固定IPで外部端子越しの相互pingが通ります。動かすところだけ知りたい方は[実働スクリプトと処理の全体像](#実働スクリプトと処理の全体像)まで飛んでください。

その後、使っていなかったCPU port 10も同じL2に参加させ、`enp7s0f0`をprimary、`enp7s0f1`をbackupとするactive-backup bondを`br0`の下に置きました。Linuxから外へ出るactive pathは常に1本のまま、Port 10を予備uplinkにできます（詳細は後半の「その後の発展」節、2026-12-31の実rebootで起動時復元まで確認済み）。

一方、片付いていないものもあります。独立NICのIntel I211（`enp6s0`）は`NO-CARRIER`のままで、筐体のLAN8端子も別の理由で死んでいます。この記事の手順ではどちらも直りません。

:::message alert
作業中に管理回線を落とさないため、`192.168.50.0/24`の管理回線と既定経路を持つ`enp5s0`には一切触れていません。CPLD、NVRAM、GPIO、意味を確認していないregisterへの書き込みや総当たりも、過去にCPLD操作で`enp6s0`がlink downした経緯があるため復旧手順には含みません（詳細は「踏んだ落とし穴」節）。
:::

:::message
正常なCE100S G2をお持ちの方へ: WAN1が`enp6s0`としてlink upする個体の情報を探しています。欲しいものは記事後半の[正常な`enp6s0`の情報を探しています](#正常なenp6s0の情報を探しています)にまとめました。
:::

## この記事で使う言葉

インライン解説を毎回入れると読みにくいので、繰り返し出てくるものだけ先に整理します。

| 語 | この記事での意味 |
|---|---|
| CPU port | switchからLinux側（X553）へ戻る内部port。88E6190ではport 9とport 10 |
| CMode | portの物理接続方式。1000BASE-Xや2500BASE-Xなど、PCS（物理符号化副層）側のmode |
| flood | 宛先MACを学習していないframeや、broadcast/multicastを他portへ複製転送すること |
| RMW | read-modify-write。現在値を読み、対象bitだけ変えて書き戻す |
| MDIO / SMI | Ethernet機器の管理bus。88E6190のport registerはこの上に見える |
| bypass relay | 電源断時などにWAN1とLAN8を物理的に短絡させるためのrelay経路 |
| bridge / `br0` | 複数のinterfaceを1つのL2 deviceとして束ねるLinuxの機能。基本構成では`enp7s0f0`、dual uplink構成では`bond0`を収容する |
| bond / active-backup | 複数のNICを1つの論理NICに束ね、activeな1本だけを使うLinuxの機能。dual uplink構成で予備uplinkに使う |
| FID | Forwarding Database ID。88E6190でどのMAC学習database（ATU/FDB）を共有するかを示す番号 |
| full-mesh | 各portが自port以外の全portへframeを出せるmap状態 |
| DSA | Distributed Switch Architecture。switchをLinuxのport群として扱うkernel framework |
| FDB / ATU | Forwarding Database（Marvell用語ではATU: Address Translation Unit）。「宛先MACアドレス → port」を学習するtable |
| CPLD | 基板上のprogrammable logic。本機ではbypass relayなどを制御する |
| NVRAM | 不揮発メモリ。CPLDの設定保存先 |
| PHY | 物理層のchip。本機の筐体LAN端子側は88E6190内蔵のcopper PHY |

## link upとframe転送は、まったく別の問題だった

いちばん時間を使ったのがここです。

`mdio-tools`の導入と構文の詳細は後述しますが、まずは実機で確認したコマンドと結果を並べます。

まずchip IDを読んで、相手が本当に88E6190か確認します。

```sh
BUS=ixgbe-mdio-0000:07:00.0
sudo mdio "$BUS" phy 0 raw 3
```

`0x1901`。88E6190で合っています。

そしてCPU port 9とX553の間は、1 Gbit/sでlink upしました。`ethtool enp7s0f0`も`Link detected: yes`です。これで通ると思いました。通りませんでした。外部PCとARPすら成立しません。

原因は、全portのPort Control（register `0x04`）が`0x0003`だったことです（2026-07-29の初期検証時点の値。同じ個体でも別の時点では上位bitを含む`0x007f`を観測しており、そちらではflood bitは既に有効でした）。`0x0003`はportをforwarding stateにはします。ただ、forwardingであることと、宛先を知らないframeを他portへ流すことは別の設定でした。

| bit | 意味 |
|---:|---|
| `0x0004` | unknown-unicast egress（送信側）flood |
| `0x0008` | multicast/broadcast egress flood |

Linux upstreamの`mv88e6xxx`もこの2 bitでfloodを制御していて、88E6190がその処理を選ぶことは`mv88e6190_ops`の`port_set_ucast_flood` / `port_set_mcast_flood`から追えます。

ARPはbroadcastなので、`0x0008`がなければCPU portから外部portへ出ていきません。link upしていて、port stateもforwardingで、それでも1 frameも通らない。counterを見るまで気づけませんでした。

外部portとCPU port 9の現在値に`0x000c`をORすると、この順で通り始めました。

1. CPU portから送ったARP requestが、外部portのout-broadcast counterに現れる
2. 外部portのin-unicast counterが増える
3. Linux bridgeが外部PCのMACを`enp7s0f0`上で学習する
4. `ip neigh`が`REACHABLE`になる
5. 相互pingが成功する

ここで大事なのは、`0x000f`を固定値で書かないことです。

```text
new_value = old_value | 0x000c
```

読んでからORします。実測ではPort Controlが`0x0003`の時点もあれば、上位bitを含む`0x007f`だった時点もありました。固定値で上書きすると、VLANやframe modeなど他の設定を巻き込みます。

なお上の式は演算の説明で、そのまま実行するcommandではありません。実際の書き込みは、chip IDと入力形式を検証してreadbackまでするスクリプト（後述）だけで行っています。

## 対象個体のport構成

Linuxのinterface名、PCI function（1つのPCIデバイスが持つ個別の機能。ここではX553のfunction 0/1）、88E6190の内部port番号、筐体の印字は、それぞれ別物として扱う必要があります。混ぜると、内部linkが上がっただけで「LANが復活した」と誤認します。実際に一度誤認しました。

OSから見えるinterfaceは4つです。

| interface | PCI function | controller / driver | 88E6190との関係 |
|---|---|---|---|
| `enp5s0` | `0000:05:00.0` | Intel I211 / `igb` | switch外。管理回線と既定経路 |
| `enp6s0` | `0000:06:00.0` | Intel I211 / `igb` | switch外。WAN1/LAN8 bypass pair側 |
| `enp7s0f0` | `0000:07:00.0` | Intel X553 / `ixgbe` | **CPU port 9**へ直結 |
| `enp7s0f1` | `0000:07:00.1` | Intel X553 / `ixgbe` | **CPU port 10**へ直結 |

このPCI構成と「X553 Backplane×2が88E6190経由でGbE×8につながる」構造は、先行記事の[「ネットワークアダプタ」節](https://www.junk-labs.com/junk/trendmicro_cloud_edge_ce100s_g2.html#ネットワークアダプタ)と同じです。

88E6190側から見たportの役割はこうなります。

| 88E6190 port | 役割 | 対象個体での確認 |
|---:|---|---|
| 0〜8 | 外部copper PHY側の候補 | 筐体にはGbE端子が8つあるが、全端子とport 0〜8の1対1対応およびport 0の結線は未確定 |
| 9 | CPU port | `enp7s0f0`と1000BASE-Xで接続。今回使用 |
| 10 | CPU port | `enp7s0f1`と接続。基本構成では不使用、dual uplink構成で使用 |

88E6190はport 0〜10の計11 portを持ち、port 9と10がLinux側（X553）へ戻るCPU portです。筐体のGbE端子は8つなので、port 0〜8の9 portのうちどれかが端子に対応しない計算になりますが、この個体で筐体印字との対応を確認できたのはLAN6=port 6、LAN7=port 7、LAN8（正常時）=port 8だけで、port 0の結線は確認できていません。そのため初期化では、候補を漏らさないようport 0〜9を対象にしています。

今回使った経路だけ描くと、こうです。

```text
Linux
  br0
   └─ enp7s0f0 (PCI 07:00.0, Intel X553)
         │ 1000BASE-X
         ▼
Marvell 88E6190
  CPU port 9
         │
     switch fabric
         │
  external port 0..8
         │ copper PHY / magnetics
         ▼
      筐体LAN端子
```

繰り返しになりますが、`enp7s0f0`が1 Gbit/sで上がったという事実が保証するのは、X553とCPU port 9の**筐体内部link**だけです。外部portのPHY、flood設定、FDB、筐体端子のどれについても何も言っていません。

LAN側のbridgeはこの形に固定しました。

```text
br0              192.168.100.1/24
└── enp7s0f0     addressなし
```

`br0`にgatewayは設定せず、既定経路は`enp5s0`側に置いたままにします。基本構成では、CPU port 10側の`enp7s0f1`はbridgeに入れません（後半のdual uplink構成でbond0のbackup slaveにします）。

### 筐体の印字と内部port番号は一致しない

これは注意というより、この個体で実際に起きたことです。少なくともWAN1/LAN8のbypass relay経路では、筐体の印字と内部port番号を同一視できませんでした。

| 時点・状態 | 筐体端子 | 実際にlinkした先 | 根拠 |
|---|---|---|---|
| 2026-05-28の正常時 | WAN1 | I211 `enp6s0` | journalとlink観測 |
| 2026-05-28の正常時 | LAN8 | 88E6190 port 8 | LAN8からLAN6へ差し替えるとport 8 down / port 6 up |
| 2026-05-28の正常時 | LAN6 | 88E6190 port 6 | 同上 |
| 2026-07-29の異常時 | WAN1 | 88E6190 port 8 | WAN1へ接続するとport 8だけが1G/full/link up |
| 2026-07-29の異常時 | LAN7 | 88E6190 port 7 | WAN1との直結試験でport 7/8が同時にlink up |
| 2026-07-29の異常時 | LAN8 | 対応先なし | 既知正常な対向とケーブルでもport 0〜8と`enp6s0`が全down |

つまり現在の個体では、WAN1の信号がI211ではなくswitch port 8側に入っています。bypass relay経路が変わったという見方と整合しますが、relay接点、coil、magnetics、基板配線のどこが原因かは分かっていません。ですので`port 8`を「筐体のLAN8」と読み替えることはできません。

対応の確認は、registerを書かず、ケーブルを1本だけ動かして前後のPort Statusを比べる方法で行いました。

```sh
BUS=ixgbe-mdio-0000:07:00.0

for port in 0 1 2 3 4 5 6 7 8 9 10; do
    status=$(sudo mdio "$BUS" phy "$port" raw 0)
    printf 'port=%s status=%s\n' "$port" "$status"
done

ethtool enp6s0 | grep 'Link detected'
ethtool enp7s0f0 | grep 'Link detected'
ethtool enp7s0f1 | grep 'Link detected'
```

ケーブルを挿してport 8が`0x100f`から`0x1e0f`に変われば、差分の`0x0e00`はLINK `0x0800`、DUPLEX `0x0400`、SPEED 1G `0x0200`です。その瞬間のrelay状態では、信号がport 8に届いているということになります。同時に`enp6s0`が`Link detected: no`のままなら、その端子はI211側に入っていません。

## まずread-onlyで状態を採る

ハードウェア調査では、何か変える前に同一時点の状態を保存しておかないと、あとで比較できなくなります。最低限これだけは採りました。

```sh
ip -br link
ip -br addr
ip route
bridge link
bridge fdb show
ethtool enp5s0
ethtool enp6s0
ethtool enp7s0f0
ethtool enp7s0f1
```

MDIO busが見えていることも確認します。

```sh
grep '^mdio_netlink ' /proc/modules
ls -d /sys/class/mdio_bus/ixgbe-mdio-0000:07:00.0
```

interface名とPCI functionの対応、MDIO bus名は個体やPCIバス番号で変わります。`ip -br link`、`lspci -nnk`、`ls /sys/class/mdio_bus/`で自分の環境を確認してください。公開リポジトリには、これらとswitch / MII / CPLDのreadbackを一括で採取する`ce100s_collect_state.sh`も同梱しています。後述する初期化スクリプト側は`CE100S_MDIO_BUS`、`CE100S_SWITCH_PORTS`、`CE100S_CPU_PORT`で対象を上書きできます。

userspace側は[`wkz/mdio-tools`](https://github.com/wkz/mdio-tools) 1.3.2を使いました。必要なcommandとArch Linuxでのpackageの対応は次のとおりです。

| 用途 | command | Arch package |
|---|---|---|
| bridge profile | `nmcli` | `networkmanager` |
| switch register access | `mdio` | `mdio-tools` |
| MDIO bus | `mdio_netlink` | `mdio-netlink-dkms` |
| DHCPv4 server | `dhcpd` | `dhcp` |

`networkmanager`と`dhcp`はpacmanで導入できます。`mdio-tools`と`mdio-netlink-dkms`は、この実機ではローカルPKGBUILDから作成しました（`mdio-tools`はユーザ空間の`mdio`コマンド、`mdio-netlink-dkms`はカーネルモジュール`mdio_netlink`で、モジュールは起動中のkernelと一致するheadersからbuildする必要があります）。

```sh
sudo pacman -S --needed networkmanager dhcp
pacman -Q networkmanager mdio-tools mdio-netlink-dkms dhcp
command -v nmcli mdio dhcpd
grep '^mdio_netlink ' /proc/modules
dkms status
```

`mdio-tools`をsourceからbuildする場合や、DKMSのmoduleを使えない場合は、sourceを展開し、実行中カーネルに一致するheadersでbuildして`insmod`します（commit `a1fca6b`のREADME [Build節](https://github.com/wkz/mdio-tools/blob/a1fca6b8fb3b5a95ebb28324a95673488dddc005/README.md#build)）。

```sh
cd mdio-tools-1.3.2/kernel
make -C "/lib/modules/$(uname -r)/build" M="$PWD" modules
sudo insmod ./mdio-netlink.ko
```

`insmod`はその場限りの検証用で、`/lib/modules`にモジュールが配置されないため再起動後の自動ロードには使えません。再起動後に`modprobe mdio_netlink`や`/etc/modules-load.d/`から自動ロードするには、`modules_install`と`depmod -a`、またはDKMSパッケージ化が必要です。

DKMS版を使う場合、`check`を叩く前に`sudo modprobe mdio_netlink`を実行するか、`/etc/modules-load.d/`に`mdio_netlink`を書いてロードしておきます。`mdio_netlink`が起動中のkernelとheadersに一致していないと`modprobe`が通らず、原因をswitch側に探しにいってしまいます。

この段階では書き込みません。interfaceのcarrier、既定経路、MDIO busの存在だけ先に固めます。

## 触ったregisterは4本だけ

使った`mdio` commandの形はこれです。

```sh
mdio "$BUS" phy "$port" raw "$register"
```

`phy`と書きますが、ここでaddress 0〜10に見えているのは内蔵PHYではなく88E6190のSMI registerです。`phy 9 raw 0`は「CPU port 9のPort Status register」を読みます。内蔵PHYのClause 22（IEEE 802.3のMII管理register読み書き方式）registerを間接的に読む経路は別で、そちらは後で出てきます。objectと`raw REG [DATA[/MASK]]`の構文は、commit `a1fca6b`のREADME [Usage節](https://github.com/wkz/mdio-tools/blob/a1fca6b8fb3b5a95ebb28324a95673488dddc005/README.md#usage)を参照しました。

基本構成の初期化で読み書きしたregisterは4本です。

| port register | upstream名 | 用途 | scriptの扱い |
|---:|---|---|---|
| `0x00` | Port Status | link、speed、duplex、CMode | CPU port 9のCMode bitだけRMW |
| `0x01` | MAC Control | MACのspeed、duplex、flow controlのforce設定 | CPU port 9の対象bitだけRMW |
| `0x03` | Switch Identifier | product IDとrevision | port 0からread-onlyで確認 |
| `0x04` | Port Control | port stateとegress flood | port 0〜9へ`0x000c`だけOR |

bit定義の出どころはLinux commit `fc02acf6ac0c`です。以下、Linux sourceへのリンクはすべてこのcommitを指します。

- [`drivers/net/dsa/mv88e6xxx/port.h`](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.h)
- [`drivers/net/dsa/mv88e6xxx/port.c`](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.c)
- [`drivers/net/dsa/mv88e6xxx/chip.c`](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/chip.c)
- [`drivers/net/dsa/mv88e6xxx/global2.h`](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.h) / [`global2.c`](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.c)

### `0x03` Switch Identifier

書き込む前に、相手が想定のchipか確認します。上位12 bitがproduct、下位4 bitがrevisionです。

| field | mask | 実測値 |
|---|---:|---:|
| product | `0xfff0` | `0x1900` = 88E6190 |
| revision | `0x000f` | `0x0001` |
| register全体 | — | `0x1901` |

定義は`MV88E6XXX_PORT_SWITCH_ID`、`PROD_MASK`、`PROD_6190`、`REV_MASK`（[`port.h` L127–L163](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.h#L127-L163)）。スクリプトは`(switch_id & 0xfff0) == 0x1900`でなければそこで終了し、以後何も書きません。

### `0x00` Port Status

解釈したfieldはこれだけです。

| bit / field | mask / value | 意味 |
|---|---:|---|
| LINK | `0x0800` | 1ならlink up |
| DUPLEX | `0x0400` | 1ならfull duplex |
| SPEED | mask `0x0300` | `0x0000`=10M、`0x0100`=100M、`0x0200`=1G |
| TX_PAUSED | `0x0020` | 送信pause中 |
| FLOW_CTL | `0x0010` | flow control状態 |
| CMode | mask `0x000f` | portのMAC/PCS mode |
| CMode 1000BASE-X | `0x0009` | X553との1G内部linkで使用 |
| CMode 2500BASE-X | `0x000b` | cold boot直後の値。今回のX553とはlinkしない |

定義は`MV88E6XXX_PORT_STS_*`（[`port.h` L47–L69](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.h#L47-L69)）。現在値をmaskして書き戻す手順は`mv88e6xxx_port_set_cmode()`と同じ方針です（[`port.c` L500–L574](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.c#L500-L574)）。88E6190では`mv88e6190_ops.port_set_cmode`が`mv88e6390_port_set_cmode`を選び（[`chip.c` L4826–L4853](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/chip.c#L4826-L4853)）、そのwrapperはCPU port 9/10しか受け付けません（[`port.c` L585–L603](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.c#L585-L603)）。

実測値をfieldに分解すると、cold bootで何が起きていたか見えます。

| Status | LINK | DUPLEX | SPEED | CMode | 解釈 |
|---:|---|---|---|---|---|
| `0x060b` | down | full | 1G | `0xb` 2500BASE-X | MAC側のspeed表示とPCS modeが不一致 |
| `0x0609` | down | full | 1G | `0x9` 1000BASE-X | CMode変更直後、link確立待ち |
| `0x0e09` | up | full | 1G | `0x9` 1000BASE-X | 期待するCPU port 9の状態 |

スクリプトが変えるのはCMode mask `0x000f`だけで、LINK、DUPLEX、SPEEDなど他のbitは保存します。

```sh
new_status=$(((old_status & ~0x000f) | 0x0009))
```

### `0x01` MAC Control

CPU port側のMACを1G/full/flow controlに固定するregisterです。

| bit / field | value | `0x20ce`での状態 |
|---|---:|---|
| FORCE_SPEED | `0x2000` | 1 |
| ALTSPEED | `0x1000` | 0 |
| FC | `0x0080` | 1 |
| FORCE_FC | `0x0040` | 1 |
| LINK_UP | `0x0020` | mask対象外、現在値を保存 |
| FORCE_LINK | `0x0010` | mask対象外、現在値を保存 |
| DUPLEX_FULL | `0x0008` | 1 |
| FORCE_DUPLEX | `0x0004` | 1 |
| SPEED | mask `0x0003` | `0x0002` = 1G |

定義は`MV88E6390_PORT_MAC_CTL_FORCE_SPEED`と`MV88E6XXX_PORT_MAC_CTL_*`（[`port.h` L85–L111](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.h#L85-L111)）。

```text
mask  = 0x30cf
value = 0x20ce
```

maskにLINK_UP / FORCE_LINKの`0x0030`を入れていないのは意図的です。linkを無条件にupへforceせず、PCSが実際に同期してStatusのLINK bitが立つのを待ちます。ここをforceすると、上がっていないlinkが上がったように見えてしまいます。

### `0x04` Port Control

port stateとfloodが同じregisterに同居しています。port stateは下位2 bitで、`0x0000`=disabled、`0x0001`=blocking、`0x0002`=learning、`0x0003`=forwardingです。flood bitは前述のとおり`0x0004`（unknown-unicast）と`0x0008`（multicast/broadcast）で、定義は[`port.h` L165–L198](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.h#L165-L198)、bitのset/clear処理は[`port.c` L907–L942](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/port.c#L907-L942)です。

対象をport 0〜9にしたのは、0〜8が外部PHY候補、9がLinuxへ戻るCPU portだからです。基本構成では、使っていないCPU port 10を外し、`enp7s0f1`側に余計な経路を作らないようにしています（dual uplink構成ではPort 10を別modeで段階的に追加します）。

### 直接見えるport registerと、内蔵PHYのregisterは別物

ここまでの`0x00`〜`0x04`は、MDIO address 0〜10に直接見えているswitchのport registerです。

一方、port 0〜8のcopper PHY内部のregisterは、Global 2のSMI PHY Command/Data経由でしか触れません。

| Global 2 register | offset | 用途 |
|---|---:|---|
| SMI PHY Command | `0x18` | BUSY、Clause 22/45、read/write、PHY address、register address |
| SMI PHY Data | `0x19` | read/write data |

bit定義は[`global2.h` L192–L210](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.h#L192-L210)、BUSY待ちとcommand組み立ては[`global2.c` L614–L680](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.c#L614-L680)にあります。初期化スクリプトは内蔵PHY registerには一切書き込みません。この区別を間違えて、あとで丸1日溶かしました（後述の「間接SMIの式とBUSY待ちを省略しない」）。

### 初期化前後のまとめ

| port | register | 初期化前 | 初期化後 | 操作 |
|---:|---:|---:|---:|---|
| 0 | `0x03` Switch Identifier | `0x1901` | `0x1901` | read-only、88E6190確認 |
| 9 | `0x00` Port Status | `0x060b` | `0x0e09` | CMode `0xb`だけ`0x9`へ置換後、link待ち |
| 9 | `0x01` MAC Control | `0x0003` | `0x20ce` | mask `0x30cf`のfieldだけ置換 |
| 0〜9 | `0x04` Port Control | 実測例`0x0003` | 現在値へ`0x000c`をOR | この時点の実測例は`0x000f` |

Port Controlについてスクリプトが保証するのは`value & 0x000c == 0x000c`であって、register全体が`0x000f`になることではありません。別の時点では`0x007f`も実測しています。この4行以外のregisterを初期化のついでに書き換えないことが、今回引いた安全境界です。

## cold bootで初めて分かったCModeの不足

最初に書いたスクリプトは、CPU port 9のMAC Controlを1 Gbit/sに戻すだけのものでした。電源を切らない再起動では動きます。何度試しても動きました。

AC電源を落として起動したら、serviceが失敗しました。

cold boot直後の実測値はこうです。

```text
Status      0x060b
MAC Control 0x0003
```

`0x060b`の下位CModeは`0x000b`、2500BASE-Xです。X553とlinkした値は`0x0009`の1000BASE-Xでした。MAC側の速度だけ1Gにしても、PCS側が2500BASE-Xのままでは噛み合いません。warm rebootではCModeが前のbootの値を保っていたので、この不足が見えていなかったわけです。

`mv88e6xxx_port_set_cmode()`と同じく、Status registerのCMode maskだけ置換します。MAC Controlも同じく、前述のmask `0x30cf`でRMWにします。当時の最小スクリプトでの適用後の遷移がこれです（現行スクリプトではMAC Controlを先に書いてからStatusのCModeを変えます）。

```text
CPU port 9 Status:      0x060b -> 0x0609
CPU port 9 MAC Control: 0x0003 -> 0x20ce
CPU port 9 Status:      0x0e09
```

`0x0609`から`0x0e09`になるまでには少し間があります。CModeを書いた直後はまだlinkしていないので、ここでStatusを読んで判定すると失敗扱いになります。スクリプトが最大30秒待つのはこのためです。

:::message alert
Port Status registerへの書き込みが他機種でも安全とは限りません。この記事の値を流用せず、対象chipのdatasheetとupstream driverの処理を確認してください。
:::

## 実働スクリプトと処理の全体像

この節には、実運用で使う現行版の手順と、仕組みを読むための2026-07-29時点の最小版（215行・参考コード）を置いています。書き換える対象は、CPU port 9 の CMode / MAC Control bit と port 0〜9 の flood bit `0x000c` だけです。chip ID、read 値の形式、link 状態、書き込み後の readback を検証し、CPLD、NVRAM、GPIO、`enp5s0`、CPU port 10 には触れません。

[公開リポジトリ](https://github.com/yangniao23/ce100s-g2)のルートにある現行版の `ce100s_switch_init.sh` は 1287 行で、Port 10 用の guarded mode（`port10-*`）、preflight、自動 rollback などが追加されています。install と実運用には現行版を使ってください。

:::message alert
以下で説明する `check` や `apply` の挙動は、断りがない限り現行版（1287行）の仕様です。先に前述の read-only 採取で、interface と MDIO bus の対応を確認してください。`check` は switch register を書き換えませんが、`mdio_netlink` が未ロードなら `modprobe` せずに失敗します（先に `/etc/modules-load.d/` などでロードしておきます）。`modprobe` まで行うのは `apply` 系の mode だけです。`apply` は register を書き換えるので、CE100S G2 かつ同じ port 構成だと確認できた個体だけで使ってください。
:::

:::details ce100s_switch_init.sh（2026-07-29 時点の最小版・参考）
これは当時の版なので、現行版とは次の点が違います。`check` 時にも `modprobe` を試みる、書き込み順が Status `0x00` → MAC Control `0x01` である、live guard がない、書き込み後の検証が現行のマスク付き書き込み処理（mask範囲の一致とmask外bitの不変確認）と異なる、の4点です。現行版の挙動は下の install 手順以降と「systemd unitと実行順序」節で説明します。

```sh
#!/bin/sh
#
# Restore the minimum volatile Marvell 88E6190 forwarding state required
# for untagged LAN traffic to reach the Linux CPU port.
#
# This script preserves every existing Port Control bit and only enables:
#   bit 2 (0x0004): unknown-unicast egress flooding
#   bit 3 (0x0008): multicast/broadcast egress flooding

set -eu

mdio_bus=${CE100S_MDIO_BUS:-ixgbe-mdio-0000:07:00.0}
mdio_bus_path="/sys/class/mdio_bus/$mdio_bus"
switch_ports=${CE100S_SWITCH_PORTS:-"0 1 2 3 4 5 6 7 8 9"}
cpu_port=${CE100S_CPU_PORT:-9}
mode=${1:-apply}
flood_mask=0x000c
wait_seconds=30
cpu_cmode_mask=0x000f
cpu_cmode_value=0x0009
cpu_mac_mask=0x30cf
cpu_mac_value=0x20ce
cpu_link_mask=0x0f00
cpu_link_value=0x0e00

case "$mode" in
    apply|check)
        ;;
    *)
        printf 'usage: %s [apply|check]\n' "$0" >&2
        exit 2
        ;;
esac

if ! command -v mdio >/dev/null 2>&1; then
    printf 'mdio command is not installed\n' >&2
    exit 1
fi

if ! grep -q '^mdio_netlink ' /proc/modules 2>/dev/null; then
    modprobe mdio_netlink
fi

while [ ! -e "$mdio_bus_path" ] && [ "$wait_seconds" -gt 0 ]; do
    sleep 1
    wait_seconds=$((wait_seconds - 1))
done

if [ ! -e "$mdio_bus_path" ]; then
    printf 'MDIO bus did not appear: %s\n' "$mdio_bus" >&2
    exit 1
fi

switch_id=$(mdio "$mdio_bus" phy 0 raw 3)
case "$switch_id" in
    0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
        ;;
    *)
        printf 'invalid switch ID readback: %s\n' "$switch_id" >&2
        exit 1
        ;;
esac

if [ "$((switch_id & 0xfff0))" -ne "$((0x1900))" ]; then
    printf 'unexpected switch ID: %s (expected Marvell 88E6190)\n' \
        "$switch_id" >&2
    exit 1
fi

check_failed=0

old_status=$(mdio "$mdio_bus" phy "$cpu_port" raw 0)
case "$old_status" in
    0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
        ;;
    *)
        printf 'CPU port %s invalid Status readback: %s\n' \
            "$cpu_port" "$old_status" >&2
        exit 1
        ;;
esac

new_status=$(printf '0x%04x' \
    "$(((old_status & ~cpu_cmode_mask) | cpu_cmode_value))")

if [ "$mode" = check ]; then
    if [ "$((old_status & cpu_cmode_mask))" \
        -ne "$((cpu_cmode_value))" ]; then
        printf 'CPU port=%s Status=%s CMode=0x%x expected=0x%x\n' \
            "$cpu_port" "$old_status" \
            "$((old_status & cpu_cmode_mask))" "$cpu_cmode_value" >&2
        check_failed=1
    else
        printf 'CPU port=%s Status=%s CMode=1000BASE-X ok\n' \
            "$cpu_port" "$old_status"
    fi
elif [ "$old_status" != "$new_status" ]; then
    mdio "$mdio_bus" phy "$cpu_port" raw 0 "$new_status"
    readback=$(mdio "$mdio_bus" phy "$cpu_port" raw 0)
    if [ "$((readback & cpu_cmode_mask))" \
        -ne "$((cpu_cmode_value))" ]; then
        printf 'CPU port=%s CMode verification failed: expected=0x%x actual=%s\n' \
            "$cpu_port" "$cpu_cmode_value" "$readback" >&2
        exit 1
    fi
    printf 'CPU port=%s Status=%s -> %s CMode=1000BASE-X\n' \
        "$cpu_port" "$old_status" "$readback"
else
    printf 'CPU port=%s Status=%s CMode=1000BASE-X\n' \
        "$cpu_port" "$old_status"
fi

old_mac_control=$(mdio "$mdio_bus" phy "$cpu_port" raw 1)
case "$old_mac_control" in
    0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
        ;;
    *)
        printf 'CPU port %s invalid MAC Control readback: %s\n' \
            "$cpu_port" "$old_mac_control" >&2
        exit 1
        ;;
esac

new_mac_control=$(printf '0x%04x' \
    "$(((old_mac_control & ~cpu_mac_mask) | cpu_mac_value))")

if [ "$mode" = check ]; then
    if [ "$old_mac_control" != "$new_mac_control" ]; then
        printf 'CPU port=%s MACControl=%s expected-masked=%s\n' \
            "$cpu_port" "$old_mac_control" "$new_mac_control" >&2
        check_failed=1
    else
        printf 'CPU port=%s MACControl=%s ok\n' \
            "$cpu_port" "$old_mac_control"
    fi
elif [ "$old_mac_control" != "$new_mac_control" ]; then
    mdio "$mdio_bus" phy "$cpu_port" raw 1 "$new_mac_control"
    readback=$(mdio "$mdio_bus" phy "$cpu_port" raw 1)
    if [ "$readback" != "$new_mac_control" ]; then
        printf 'CPU port=%s MAC Control verification failed: expected=%s actual=%s\n' \
            "$cpu_port" "$new_mac_control" "$readback" >&2
        exit 1
    fi
    printf 'CPU port=%s MACControl=%s -> %s\n' \
        "$cpu_port" "$old_mac_control" "$readback"
else
    printf 'CPU port=%s MACControl=%s -> %s\n' \
        "$cpu_port" "$old_mac_control" "$new_mac_control"
fi

link_wait_seconds=30
while :; do
    cpu_status=$(mdio "$mdio_bus" phy "$cpu_port" raw 0)
    if [ "$((cpu_status & cpu_link_mask))" -eq "$((cpu_link_value))" ]; then
        printf 'CPU port=%s Status=%s link=up speed=1G duplex=full\n' \
            "$cpu_port" "$cpu_status"
        break
    fi

    if [ "$link_wait_seconds" -eq 0 ]; then
        printf 'CPU port=%s did not reach 1G/full/link-up: Status=%s\n' \
            "$cpu_port" "$cpu_status" >&2
        if [ "$mode" = check ]; then
            check_failed=1
            break
        fi
        exit 1
    fi

    sleep 1
    link_wait_seconds=$((link_wait_seconds - 1))
done

for port_number in $switch_ports; do
    old_value=$(mdio "$mdio_bus" phy "$port_number" raw 4)
    case "$old_value" in
        0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            ;;
        *)
            printf 'port=%s invalid Port Control readback: %s\n' \
                "$port_number" "$old_value" >&2
            exit 1
            ;;
    esac

    new_value=$(printf '0x%04x' "$((old_value | flood_mask))")

    if [ "$mode" = check ]; then
        if [ "$old_value" != "$new_value" ]; then
            printf 'port=%s PortControl=%s missing-mask=0x000c\n' \
                "$port_number" "$old_value" >&2
            check_failed=1
        else
            printf 'port=%s PortControl=%s ok\n' \
                "$port_number" "$old_value"
        fi
        continue
    fi

    if [ "$old_value" != "$new_value" ]; then
        mdio "$mdio_bus" phy "$port_number" raw 4 "$new_value"
    fi

    readback=$(mdio "$mdio_bus" phy "$port_number" raw 4)
    if [ "$readback" != "$new_value" ]; then
        printf 'port=%s write verification failed: expected=%s actual=%s\n' \
            "$port_number" "$new_value" "$readback" >&2
        exit 1
    fi

    printf 'port=%s PortControl=%s -> %s\n' \
        "$port_number" "$old_value" "$readback"
done

exit "$check_failed"
```
:::

以下の install 手順は、公開リポジトリの現行 `ce100s_switch_init.sh` を配置する前提です。この記事に載せている最小版をそのまま install しないでください。現行版では、`mdio_netlink` の扱い（`check` は `modprobe` せず失敗する）、書き込み順（MAC Control → Status）、live guard、マスク付き書き込み処理による readback が最小版と異なります。

```sh
sh -n ce100s_switch_init.sh

sudo install -o root -g root -m 0755 \
    ce100s_switch_init.sh /usr/local/sbin/ce100s-switch-init
```

適用前に`check`で現在値を読みます。足りなければ非zeroで終了し、不足している項目を表示します。`mdio_netlink` が未ロードだと、`check` は書き込みも `modprobe` もせずに失敗します。先に `sudo modprobe mdio_netlink` を実行するか、`/etc/modules-load.d/ce100s-mdio-netlink.conf` を配置してロードしておいてください。

```sh
sudo /usr/local/sbin/ce100s-switch-init check
```

対象と値を確認できたら`apply`し、直後にもう一度`check`します。

```sh
sudo /usr/local/sbin/ce100s-switch-init apply
sudo /usr/local/sbin/ce100s-switch-init check
```

自動起動に進む前に、ここで手動のreadbackと通信確認までやっておくと切り分けが楽です。

## `br0`をNetworkManagerで永続化する

新規構築時は、`br0`に`192.168.100.1/24`を付け、memberは`enp7s0f0`だけにします。

```sh
sudo nmcli connection add type bridge ifname br0 con-name br0 \
    ipv4.method manual ipv4.addresses 192.168.100.1/24 \
    ipv4.gateway "" ipv6.method auto

sudo nmcli connection add type ethernet ifname enp7s0f0 \
    con-name br0-slave controller br0 port-type bridge

sudo nmcli connection up br0
```

CPU port 10側の`enp7s0f1`にはIP addressを設定せず、DHCP clientも起動しないように、IPなし・autoconnect無効のprofileを用意します。後半のdual uplink構成に進む場合も、`ce100s_dual_uplink_nm.sh`はこのprofile（既定名`enp7s0f1`）を前提にします。

```sh
sudo nmcli connection add type ethernet ifname enp7s0f1 con-name enp7s0f1 \
    ipv4.method disabled ipv6.method ignore connection.autoconnect no
```

同名profileがすでにあるなら作り直さず、上記と同じ設定（とくに`enp7s0f1`のIP無効・autoconnect無効）になっているか照合します（`enp7s0f1`に別の自動生成profileがある場合はautoconnectを無効にするか削除しておきます）。

```sh
nmcli -f connection.id,connection.type,connection.interface-name,\
connection.autoconnect,ipv4.method,ipv4.addresses,ipv4.gateway \
connection show br0

nmcli -f connection.id,connection.type,connection.interface-name,\
connection.autoconnect,connection.master,connection.slave-type \
connection show br0-slave

ip -br addr show br0
bridge link show
ip route show default
```

見るのは3点です。`br0`が`192.168.100.1/24`を持っている、bridge memberが`enp7s0f0`だけ、既定経路が`enp5s0`から動いていない。3つめは毎回確認します。

## systemd unitと実行順序

switch側の設定はvolatileなので、起動ごとに戻します。oneshotで走らせる現行 `ce100s_switch_init.sh`（CPU port 9 のデフォルト経路）の処理順序はこうです。

1. `mdio` command の存在を確認する
2. `mdio_netlink` が未ロードなら、`apply` 系だけ `modprobe` する（`check` はここで失敗して終了）
3. `/sys/class/mdio_bus/ixgbe-mdio-0000:07:00.0` が出てくるのを最大30秒待つ
4. port 0 の `0x03` を読み、product ID が 88E6190 か確認する
5. `apply` では、CPU port 9 が既に link up（`0x0800`）しており、かつ「CMode が `0x0009` でない」または「MAC Control の mask `0x30cf` の値が `0x20ce` でない」場合は、書き込みを拒否して終了する（live guard）
6. CPU port 9 の MAC Control（`0x01`）の対象 bit を、mask `0x30cf` で `0x20ce` に書き換えて readback する
7. CPU port 9 の Port Status（`0x00`）の CMode を、mask `0x000f` で `0x0009` に書き換えて readback する
8. Status の `0x0f00` が `0x0e00` になるまで最大30秒待つ
9. port 0〜9 の Port Control（`0x04`）に flood bit `0x000c` を OR する形で書き換え、readback する
10. `check` では書き込みをせず、同じ mask の値と link 状態を確認し、1つでも足りなければ非 zero で終了する

ここで注意したいのは、読み出し（`check`）は Status `0x00` → MAC Control `0x01` の順なのに対し、書き込み（`apply`）は MAC Control `0x01` → Status `0x00` の順だということです。check で読む順と apply で書く順を混同しないでください。

また、readback は register 全体の一致ではありません。スクリプトのマスク付き書き込み処理は、書き込んだ mask の範囲が target と一致するかを検証し、MAC Control と Port Control ではさらに、mask 外の bit が書き込み前のまま変わっていないことも検証します。Status の CMode は mask 範囲の一致だけを確認します。

手順8の`0x0e00`は3 fieldをまとめたものです。

```text
0x0800 LINK
0x0400 DUPLEX full
0x0200 SPEED 1G
-------
0x0e00
```

CMode `0x0009`は手順7で別に見ています。これを分けておくと、「CModeは正しいがPCSが同期していない」と「link表示はあるがCModeが違う」を区別できます。

unitはkernel moduleとNetworkManagerの後に走らせます。

```ini
[Unit]
Description=Initialize CE100S G2 Marvell LAN switch forwarding
After=systemd-modules-load.service NetworkManager.service
Wants=NetworkManager.service
Before=ce100s-dhcpd.service
ConditionPathExists=/usr/bin/mdio

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ce100s-switch-init apply
ExecStartPost=/usr/local/sbin/ce100s-switch-init check
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
```

`ConditionPathExists=/usr/bin/mdio` は、`mdio` コマンドがそのパスに無いと unit をエラーも出さずスキップする条件です。`/usr/local/bin/mdio`など別の場所に置いた場合は書き換えてください。`Before=ce100s-dhcpd.service` は後述のDHCPを使う場合の順序指定で、unitが存在しなくても無害です。

`config/modules-load.d/ce100s-mdio-netlink.conf` を `/etc/modules-load.d/` に置くと、`systemd-modules-load.service` が `mdio_netlink` を起動時にロードします。中身はモジュール名の1行です。

```text
mdio_netlink
```

スクリプトは前の節で配置した前提で、ここでは unit と modules-load 設定を配置します。

```sh
sudo install -o root -g root -m 0644 \
    systemd/ce100s-switch-init.service \
    /etc/systemd/system/ce100s-switch-init.service
sudo install -D -o root -g root -m 0644 \
    config/modules-load.d/ce100s-mdio-netlink.conf \
    /etc/modules-load.d/ce100s-mdio-netlink.conf

sudo systemctl daemon-reload
sudo systemctl enable --now ce100s-switch-init.service
```

確認では、serviceの終了状態だけでなくregisterのreadbackも見ます。

```sh
sudo systemctl status ce100s-switch-init.service
sudo /usr/local/sbin/ce100s-switch-init check
journalctl -u ce100s-switch-init.service -b
```

再現時は、CPU port 9がMAC Control `0x20ce`、Status `0x0e09`、対象portのPort Controlが全てflood bitを含む状態になりました。

sourceとinstall済みファイルの一致も見ます。

```sh
cmp ce100s_switch_init.sh /usr/local/sbin/ce100s-switch-init
cmp systemd/ce100s-switch-init.service \
    /etc/systemd/system/ce100s-switch-init.service
cmp config/modules-load.d/ce100s-mdio-netlink.conf \
    /etc/modules-load.d/ce100s-mdio-netlink.conf
```

この`cmp`を習慣にしたのは、正本を直したのにinstallし忘れて「直したはずのバグ」を30分追いかけたからです。

## 疎通確認はL1から積み上げる

serviceが`active`なのは、外部端子まで通っている証明にはなりません。この順で見ます。

```sh
sudo /usr/local/sbin/ce100s-switch-init check
ip addr show br0
ip neigh show dev br0
bridge fdb show br br0
ping -c 5 -W 1 -I br0 192.168.100.2
```

最後の`192.168.100.2`は、対向PCに固定設定したaddress宛ての例です（後述のDHCP poolは`.100`〜`.199`）。

| 層 | 確認内容 |
|---|---|
| L1 | 外部portとCPU portがlink up、1G、full |
| switch | Port Controlのreadbackとpacket counter |
| L2 | bridge FDBが外部clientのMACを学習 |
| ARP | `ip neigh`が`REACHABLE` |
| L3 | `br0`と外部PCの相互ping |

再現試験では、固定addressでの相互pingが5 packet中5 packet、loss 0%、平均RTT 0.184 msでした。

## 踏んだ落とし穴

### 1. CPLDのcommand byteをregister番地として扱わない

本機のLanner Gen3 bypass CPLDはI2C bus 1のaddress `0x37`にありますが、単純なbyte register群ではなく、SMBus command protocolで動きます。command byteは番地ではなく、CPLDへの要求内容です。

この解釈はLannerの[Bypass Watchdog Module User Guide v2.0.3](https://www.lannerinc.com/support/download-center/category/31-network-appliances?download=25%3Alanner-bypass-watchdog-module-userguide-v2-0-3)のGen3 Bypass「Command Description」表（PDF p.14）で確認しました。CPLD information、System-off（電源断時）、Just-on（電源投入直後）、Runtime（通常稼働中）、Save Bypass Setting to NVRAMの各行です。

これを取り違えたまま、2026-05-29に`0x00`から`0x1f`へ順に`0x00`を書き込んだことが、現在まで続く`enp6s0`のlink downのきっかけだと考えています。persistent journalには、その操作の直後の記録が残っています。

```text
05:55:34.627  command 0x0a <- 0x00  volatile factory default
05:55:34.759  command 0x0b <- 0x00  current settingをNVRAMへ保存
05:55:34.896  command 0x0c <- 0x00  Board ID read sequence開始
05:55:34.982  enp6s0 NIC Link is Down
```

このboot以降、`enp6s0`のlink up記録は一度もありません。約0.13秒間隔の連続実行なので単一commandには絞れませんが、volatile値をfactory defaultに戻した直後にNVRAMへ保存している点と、AC断でも異常経路が残る点は整合します。とくに`0x0b`のNVRAM保存はマニュアル記載の書き込み上限が10,000回です。意味の確定していないcommand、総当たり、NVRAMへの反復保存はやるべきではありませんでした。

なお、前日の2026-05-28の初回CPLD総当たり後には一度復旧しており、2026-05-29 05:17のbootでは1G/fullでlink upしていました。以前の調査メモには「AC電源断で復旧した」と書かれていましたが、journalの時系列と突き合わせると、2026-05-28のAC復帰直後はlink downのままで、その後の全command zero走査中に復旧し、翌2026-05-29 05:55:34の全command zero走査の直後から再びlink downして以降戻らなくなっていました。メモの記述をそのまま前提にすると、間違った再現手順を作ることになります。

### 2. 間接SMIの式とBUSY待ちを省略しない

88E6190の内蔵PHYを読もうとして、古いローカルスクリプトの式が間違っていたため、返ってくる`0xffff`をずっと「PHYが無応答」と解釈していました。実際はPHYは生きていて、こちらの読み方が壊れていただけです。

Linux upstreamと照合したClause 22 internal PHY readはこの形です。

```text
0x8000 BUSY
| 0x1000 CLAUSE_22
| 0x0800 OP_READ
| (device << 5)
| register
```

command発行の前後で、BUSY bitがclearするまで読み続けるpollも必要です。bit位置は[`global2.h` L192–L210](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.h#L192-L210)、実際のBUSY pollとread手順は[`global2.c` L614–L680](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/dsa/mv88e6xxx/global2.c#L614-L680)です。

式を直したらPHY 8から`BMCR 0x1140`（basic mode control register）、`BMSR 0x7949`（basic mode status register）、`ID1 0x0141`、`ID2 0x0c00`が返りました。`0xffff`は無応答の証拠ではありませんでした。

### 3. rebootを成功条件に入れるなら、実際にrebootして確かめる

volatileな設定は、今のbootで動いていても意味がありません。最初のスクリプトがcold bootでCModeが戻ることを見落としていたのは前述のとおりです。

ただし、遠隔作業中のrebootやnetwork service再起動は接続を失う可能性があります。許可と現地復旧手段を確保してから実行してください。

### 4. 原因不明の再起動が2回あった

LAN8を単独で調べていたとき、CPLDへの書き込み試験の直後に、正常shutdownもkernel panicもpstore（kernel panic前のログを残す永続storage）もない再起動が2回起きました。`last -x`はどちらもcrashと記録し、WDAT watchdog（ACPI WDAT経由のハードウェアwatchdog）はinactive、bootstatusは`0`でした。

2回に共通していて、直前の「runtime + PHY resetだけ」の試験には無かった書き込みは、`0x11`（just-on）の`0 -> 1`変更です。`0x0f`は1回目だけ、`0x10`は2回目だけなので、どちらも必要条件ではありません。因果関係は証明できていませんが、再現性からは`0x11`がいちばん疑わしい。以降、`0x11`、`0x0f`、Watchdog 1〜3への追加writeは行っていません。

## 基本構成のまとめ

この調査でいちばん効いたのは、「NICがlink upした」と「外部LANへEthernet frameが流れる」を最初から別の話として扱ったことでした。link upを見て満足していた間、原因はずっとPort Controlの2 bitでした。

- CPU portのCModeとMAC速度を一致させる。cold bootでは前者が戻る
- forwarding stateだけでなく、unknown-unicastとbroadcastのfloodを見る
- register全体を書かず、確認済みbitだけをRMWする
- service状態、register readback、FDB、ARP、pingを順に確認する
- volatileな設定は、実際にcold bootして復元を確かめる

これで、管理回線を維持したまま、CE100S G2の内蔵88E6190経由のLANを再現可能な形にできました。ここまではCPU port 9だけを使う基本構成です。後半では、残していたCPU port 10を予備uplinkとして使う構成に進みます。

## 補足: DHCPも通した

DHCPはswitch初期化の本質ではありませんが、broadcastが双方向に通る最終確認として使えるので、ISC DHCP serverを`br0`だけにbindしました。ISC DHCPはupstream EOLですが、本機では疎通検証目的で使用しています。`dhcp` packageが必要です。設定例は公開リポジトリの`config/dhcpd-ce100s.conf`にあります。

```sh
sudo install -D -o root -g root -m 0644 \
    config/dhcpd-ce100s.conf /etc/ce100s/dhcpd.conf
sudo dhcpd -t -cf /etc/ce100s/dhcpd.conf
```

設定は次のとおりです。

```text
server address  192.168.100.1/24
lease pool      192.168.100.100–192.168.100.199
bind interface  br0
```

`config/dhcpd-ce100s.conf` の中身は次のとおりです（`br0`へのbindは後述のsystemd unitの起動コマンドの最後の引数で指定します）。

```text
authoritative;

default-lease-time 43200;
max-lease-time 86400;

option domain-name "ce100s.lan";
option domain-name-servers 1.1.1.1, 8.8.8.8;

subnet 192.168.100.0 netmask 255.255.255.0 {
    range 192.168.100.100 192.168.100.199;
    option subnet-mask 255.255.255.0;
    option broadcast-address 192.168.100.255;
    option routers 192.168.100.1;
}
```

:::message alert
同梱の`systemd/ce100s-dhcpd.service`は後述のdual uplink連鎖用で、`Requires=ce100s-dual-uplink.service`、`PartOf=ce100s-dual-uplink.service`（systemdのPartOf=。依存元のstop/restartに追随して自身も止まる）、`After=ce100s-dual-uplink.service`を含みます。`bond0`を作らない基本構成（`br0 -> enp7s0f0`）ではそのままenableしないでください。`Requires=`先の`ce100s-dual-uplink.service`を配置していなければ依存先が見つからず、配置していても`bond0`が無いためその前提チェック（preflightや最大30秒のLinux topology待機）が失敗するので、どちらの場合も`ce100s-dhcpd.service`自体が依存エラーで起動しません。
:::

基本構成では、dual-uplinkへの依存を外した次のunitを`/etc/systemd/system/ce100s-dhcpd.service`として配置します（同梱unitを置き換える形になります）。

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
sudo systemctl daemon-reload
sudo systemctl enable --now ce100s-dhcpd.service
```

外部PCとのDISCOVER / OFFER / REQUEST / ACKとactive leaseまで確認できました。

1つ落とし穴があって、CPU port 10側の`enp7s0f1`でDHCP clientが動くと、そのDISCOVERがswitch内を回って`br0`に戻り、DHCP serverが自分自身にOFFERを返し続けます。通常はPort 10のCModeが2500BASE-Xのままでlinkしませんが、warm rebootなどでPort 10側のlinkが生きている状態ではこの経路が成立します。ログが埋まって原因を探す羽目になったので、当該profileのautoconnectは無効にしています。後半のdual uplink構成では、`enp7s0f1`はbond0のbackup slaveに収まり、DHCP client用のprofileは使いません。

ここで確認したのはLAN内のaddress配布までです。NAT、firewall、IP forwarding、インターネット共有は別の設定です。

## その後の発展: Port 10も同じL2に参加させてdual uplinkにする

ここまでは CPU port 9 だけを使う構成でした。2026-08-20 以降、この個体では使っていなかった CPU port 10 も同じ L2 に参加させ、`br0 -> bond0 -> enp7s0f0/enp7s0f1` とする dual uplink 構成へ発展させました。Port 9 側の初期化や flood bit、CMode の説明は前半の各節を参照してください。

CE100S G2には、Intel X553のPCI functionが2つあります。

```text
enp7s0f0  X553 function 0  -> Marvell 88E6190 CPU port 9
enp7s0f1  X553 function 1  -> Marvell 88E6190 CPU port 10
```

最初に使えていたのは`enp7s0f0`だけでした。`enp7s0f1`を単純にbridgeへ追加すれば2本のuplinkになるようにも見えますが、それではLinux側のloop、broadcastの二重送信、switch側の未知unicast転送を整理できません。

この節では、次の構成を実機で作った記録をまとめます。

```text
br0 (192.168.100.1/24)
  └─ bond0 (active-backup, all_slaves_active=0)
       ├─ enp7s0f0 -> CPU port 9  (primary)
       └─ enp7s0f1 -> CPU port 10 (backup)
```

Port 9とPort 10はswitch fabric上では同じL2に参加させます。ただしLinuxから外へ出すactive pathは常に1本にします。これが今回の実用上の落としどころです。

:::message alert
この構成でも、管理回線の`enp5s0`を一切変更していません。`enp5s0`は`192.168.50.0/24`と既定経路を持つため、実験対象から外します。2026-12-31の実rebootでも、管理回線のaddressと既定経路は起動後そのまま残っていることを確認しました。
:::

### 純正ドライバは2本のuplinkをどう扱うのか

純正のLinux `ixgbe`は、X553の2つのPCI functionを別々のNICとして認識します。つまり、次のことまではドライバの仕事です。

- `enp7s0f0`と`enp7s0f1`を作る
- それぞれのcarrier、speed、duplexを扱う
- 各functionを通常のLinux networkingへ渡す

一方、「2本を同じL2 uplinkとして束ね、片方だけをactiveにする」ことは、通常は`ixgbe`が自動で行いません。Linux bond、bridge、switchのCPU port設定を別々に構成する必要があります。

今回の確認では、Port 9/10とも1G/fullにできました。問題は物理linkだけではなく、Marvell側のCMode、MAC Control、Port Control、そしてLinux側のL2構成でした。

### Port 10を使えるようにする

使うinterfaceは前半の「対象個体のport構成」にある`enp7s0f0`（CPU port 9）と`enp7s0f1`（CPU port 10）の2本です。`mdio`の`phy 9`や`phy 10`は、ここでは内蔵PHYのClause 22 addressではなく、88E6190のport register addressとして使っています。

ここでいう「cold相当」は、実reboot後の値ではなく、試験のために手動で初期状態相当へ戻した値です。2026-08-20時点の実測では、Port 10は次の値でした。なお2026-12-31の実rebootでは、Port 10は起動処理の時点ですでにlink upしており、Statusは`0x0e09`（1G/full）でした。

| register | cold相当 | target |
|---|---:|---:|
| Status / CMode (`0x00`) | `0x230b` | `0x0e09`（CMode `0x0009`適用後・link up時の期待値） |
| MAC Control (`0x01`) | `0x0003` | `0x20ce` |
| Port Control (`0x04`) | `0x007f` | `0x007f` |

Statusのtarget `0x0e09`は「`0x0e09`をそのまま書き込む」という意味ではありません。実際に書き換えるのは下位4 bitのCMode mask `0x000f`だけで、`0x0e09`はlink成立後の期待値です。cold相当の`0x230b`は、下位CModeが`0x000b`（2500BASE-X）でlink bit `0x0800`が落ちている状態です。前半のPort Status表に無い上位bitも含んでおり、`0x2000`はupstream定義ではhalf-duplex flow control（`HD_FLOW`）、`0x0300`はSPEED maskで値としては10G相当ですが、link down中の値で、実速度を表しているわけではありません。実reboot後のlink up状態ではStatusが`0x0e09`になったため、この上位bitはcold相当のlink down中にだけ出る値だと分かりました。

Port Controlが`0x007f`なのは、前半で触れた2026-07-29時点で全portが`0x0003`だったのとは時点が違います。2026-08-20時点のPort 10（およびPort 9）はforwarding stateにflood bit `0x0004` / `0x0008`と上位bitを含む`0x007f`で、flood bit自体は既に有効でした。前半で`0x0003`に`0x000c`を足したのと初期値が違うだけで、必要なbitは既に立っています。現行`ce100s_switch_init.sh`の`port10-*`系modeは、この対象個体の実測値（Port 9が`0x0e09` / `0x20ce` / `0x007f`、Port 10と指定した外部portのPort Controlのstate以外のbitが`0x007c`）をpreflight条件として検査します。

CModeをいきなり変更せず、次の6手順で進めます。

1. Port 10のPort Controlを一時的にforwarding停止
2. linkをforce down
3. MACを1G/fullへ設定
4. CModeを1000BASE-Xへ設定
5. forceを解除し、MDIO StatusとLinux carrierを待つ
6. readback後にPort 10のforwardingを再開

この順序は、upstream `mv88e6xxx_port_setup_mac()`が速度・duplex・Pauseやinterface modeを変える前にlinkをforce downする流れに合わせたものです。途中で失敗した場合は、保存したCMode、MAC Control、Port Controlへ自動rollbackします。Port 9はこのtransactionの対象外で、書き込みの前後でPort 9の値が変わっていないことを検証します。Port 10だけを厳しく扱うのは、Port 9が稼働中の本線であり、CModeやMACを触ると既存の通信を落とすおそれがあるからです。またfull-meshのままPort 10のlinkだけを先に上げると、floodしたbroadcastが両方のCPU portへ届くため、Linux側のbondが完成する前にL2が二重化します。そのため、Port 10を共有L2でforwardingにするのはLinux側のbondを組んだ後とし、それまでswitch側ではPort 10をdisabledにするか、後述の初回移行手順のように外部port 1つとだけ組ませた隔離layoutに置いて、段階的に設定します。Port Controlが既にforwardingでも、L1設定を変えている間は一時的にdisabledにして余計なframeを通さないようにしています。

Port 9/10を同じL2へ参加させるため、switch側のFID 0 mapも確認しました。ここでいうmapは、port register `0x06`（Port Based VLAN Map）の下位11 bitで、そのportからどのportへframeを出せるかを表すbitmaskです。FIDは用語表のとおり共有するMAC学習database（ATU/FDB）を表す番号で、下位4 bitが`0x06`のbit 12〜15、上位8 bitがport register `0x05`（Port Control 1）の下位8 bitに入っています。FIDが全port 0なら、全portが同じMAC学習databaseを共有します。

mapは11 port分のbitmask（`0x07ff`）から自portのbitだけを除いた値で、例えば外部port 4、CPU port 9、CPU port 10のmapは次の値です。

```text
port 4   map=0x07ef  FID=0
port 9   map=0x05ff  FID=0
port 10  map=0x03ff  FID=0
```

この状態をfull-meshと呼びます。11 portすべてがfull-mesh条件を満たすことをreadbackし、Port 9の値が変わっていないことも毎回検証します。初回の共有構成ではFIDを0のまま保持しました。FIDを分けるとATU/FDBも別になるため、将来の追加段階としています。

### Linux側はbridgeではなくactive-backup bond

両NICを同じbridgeへ直接入れると、同じブロードキャストを2本から出す構成になり、外部switchやFDBの状態によってはloopやMAC flapを招きます。

そこで、bridgeの下にactive-backup bondを置きました。

```text
bond0:
  mode=active-backup
  all_slaves_active=0
  miimon=100
  primary=enp7s0f0
  primary_reselect=failure
```

`all_slaves_active=0`は、standby側で受信したframeを同時に上位へ渡さないための設定です。Port 9をprimaryとし、Port 9のcarrier断を検出したときだけPort 10へ移します。

NetworkManagerのprofileは次の関係にします。

```text
br0
└── bond0
    ├── enp7s0f0
    └── enp7s0f1
```

`enp7s0f0`と`enp7s0f1`にはIP addressを設定しません。DHCP clientも起動しません。DHCP serverを使う場合は`br0`だけへbindします。

`ce100s_dual_uplink_nm.sh`の`apply`は、既存の`br0-slave`（`enp7s0f0`用）と`enp7s0f1`のprofileが無い場合、`enp7s0f0`が`br0`に直接付いていない場合、`enp7s0f1`にmasterが付いている場合に拒否します。`br0`のprofileは前半の手順で作成済みの前提です。前半の`br0`節で`enp7s0f1`のprofileを作っていない場合は、IP addressなし・autoconnect無効で先に作っておくか、既存profile名を`CE100S_ORIGINAL_PORT10_PROFILE`（Port 9側は`CE100S_ORIGINAL_PORT9_PROFILE`）で指定してください。

```sh
sudo nmcli connection add type ethernet ifname enp7s0f1 con-name enp7s0f1 \
    ipv4.method disabled ipv6.method ignore connection.autoconnect no
```

### 実行手順

まず、dual uplink用のスクリプト2本とsystemd unitを配置します。

```sh
sh -n ce100s_dual_uplink_nm.sh
sh -n ce100s_dual_uplink_boot.sh

sudo install -o root -g root -m 0755 \
    ce100s_dual_uplink_nm.sh /usr/local/sbin/ce100s-dual-uplink-nm
sudo install -o root -g root -m 0755 \
    ce100s_dual_uplink_boot.sh /usr/local/sbin/ce100s-dual-uplink-boot
sudo install -o root -g root -m 0644 \
    systemd/ce100s-dual-uplink.service \
    /etc/systemd/system/ce100s-dual-uplink.service
sudo systemctl daemon-reload
```

基本構成（前半の`br0 -> enp7s0f0`）と、`br0`・`br0-slave`・`enp7s0f1`のprofileができている状態から進めます。ここで注意が1つあります。初回構築で使う`ce100s-dual-uplink-nm apply`は、`bond0`作成後に`enp7s0f0`と`enp7s0f1`の両slaveが10秒以内に`MII Status: up`になることを要求し、満たせないと自動でrollbackします。一方、後述の`port10-shared-bootstrap`は`bond0`が既に存在しないと書き込みを拒否します。そのため、Port 10がまだcold状態（2500BASE-Xでlink down）の個体で初回移行するときは、先に隔離mode経由でPort 10のL1だけを1000BASE-X 1G/fullに上げ、`port10-shared-prepare`で全11 portをfull-meshに戻しつつPort 10のforwardingだけを停止（`0x007c`）させておきます（既にPort 10のL1が1G/fullで、Port 10のforwardingだけ停止済みの状態なら不要です）。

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

これでswitch側はfull-meshかつPort 10がforwarding停止のまま、Linux側の`enp7s0f1`にはL1 carrierがある状態になります。ここからLinux側の`bond0`を組みます。

```sh
sudo /usr/local/sbin/ce100s-dual-uplink-nm plan
sudo /usr/local/sbin/ce100s-dual-uplink-nm apply
cat /proc/net/bonding/bond0
```

`plan`は管理経路の確認と、移行先のtopology、残すprofile、新しく作るprofileの表示だけで、何も変更しません。`apply`は`br0`のmemberを`enp7s0f0`から`bond0`へ付け替え、`ce100s-bond0`（interface `bond0`）、`ce100s-bond-f0`、`ce100s-bond-f1`のprofileを作成して`autoconnect yes`にします。両slaveがMII upになるまで最大10秒待ち、失敗時は元のprofile構成へ自動rollbackします。この時点ではswitchのPort 10はまだforwardingに戻していません。

次に、switch側のPort 10をshared-L2（forwarding有効）へ進め、起動時wrapperと同じread-only checkを実行します。

```sh
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-shared-bootstrap
sudo /usr/local/sbin/ce100s-dual-uplink-boot check
```

`CE100S_PORT10_USER_PORT`は、Port 10と対になる外部switch portを0〜8から1つ明示する環境変数です。隔離modeでは「Port 10と組にして隔離する外部port」、shared bootstrap / checkでは「forwarding状態を事前確認する外部port」、後述の`port10-shared-restore`では「隔離layoutへ戻す対象の外部port」として使われ、未指定や範囲外だとスクリプトが拒否します。この個体では、ケーブルを差し替えた時点で外部linkが上がっていたのがswitch port 4だけだったため4を指定しました（`CE100S_PORT10_ALLOW_ACTIVE_USER_PORT=1`は、その外部portが既にlink up中でも一時的な隔離移行を許可する指定です）。実際に使う環境では、対向機器がつながっている外部port番号に合わせてください。同梱の`systemd/ce100s-dual-uplink.service`にも`Environment=CE100S_PORT10_USER_PORT=4`が入っているため、別portを使う場合はunit側も合わせて変更します。

`ce100s-dual-uplink-boot check`は、NetworkManager側の`br0 -> bond0 -> enp7s0f0/enp7s0f1`、`bond0`のmodeと`all_slaves_active=0`、両slaveのMII status、switch側の全11 port full-mesh / FID 0、Port 10の1G/fullとforwarding、Port 9の不変をread-onlyで確認します。確認できたら起動時serviceを有効化します。DHCPを使っていて前半の基本構成用`ce100s-dhcpd.service`を置いていた場合は、先に同梱のdual uplink連鎖用`systemd/ce100s-dhcpd.service`で置き換えて`daemon-reload`します（下の`install`と`daemon-reload`はその場合だけ実行します）。

```sh
sudo install -o root -g root -m 0644 \
    systemd/ce100s-dhcpd.service \
    /etc/systemd/system/ce100s-dhcpd.service
sudo systemctl daemon-reload
sudo systemctl enable --now ce100s-dual-uplink.service
```

一度NetworkManagerに`bond0`関連profileが保存されれば、以後のcold bootでは上記の4段階の隔離準備は不要です。起動時にNetworkManagerが先に`br0 -> bond0 -> enp7s0f0/enp7s0f1`を構成し、`ce100s-dual-uplink.service`が`ce100s-switch-init.service`の後、`ce100s-dhcpd.service`の前に`ce100s-dual-uplink-boot start`をoneshotで実行してPort 10のL1とforwardingを復元します。`start`は上記のbootstrap、NetworkManager check、switch checkを1つのtransactionとして行い、checkで失敗したらfull-meshを保ったままPort 10だけをforwarding停止して、Port 9の経路を残します。旧隔離構成用の`ce100s-port10.service`とは`Conflicts=`で排他にしています。

### 実機で確認したこと

Port 10を有効化した後の状態は次のとおりです。`MII: up`は`/proc/net/bonding/bond0`の`MII Status`欄の値です。

```text
bond0 active slave: enp7s0f0
enp7s0f0 MII: up
enp7s0f1 MII: up
Port 9:  Status=0x0e09 MACControl=0x20ce PortControl=0x007f
Port 10: Status=0x0e09 MACControl=0x20ce PortControl=0x007f
```

外部peer `192.168.100.100`へのARPと、管理gatewayの疎通は次のように確認できました。どちらもARP probeで、管理gatewayは`enp5s0`経由のARP応答です。

- Port 9 active: peer ARP 2/2 response
- Port 10 activeへ手動切替: peer ARP 2/2 response
- Port 9へ復帰後: peer ARP 3/3 response
- 管理gateway `192.168.50.254` via `enp5s0`: ARP 2/2 response

さらに、Port 10をcold相当の`0x230b/0x0003`へ戻しても、Port 9 activeのままLAN peer ARP 2/2、管理gateway ARP 2/2でした。その状態からinstall済みsystemd unitをrestartし、Port 10の復元、両slaveのcarrier、ARP、DHCPを確認できました。

2026-12-31に実機をrebootし、起動時transactionで同じ状態へ戻ることを確認しました。`systemd-modules-load`が`mdio_netlink`をloadし、`ce100s-switch-init.service`、`ce100s-dual-uplink.service`、`ce100s-dhcpd.service`が順にすべて成功しています。起動後の状態は、全11 portのFID 0 mapがfull-mesh、Port 9/10ともStatus `0x0e09`（1G/full）、`bond0`がactive-backupでCurrently Active Slaveは`enp7s0f0`、両slaveともMII up 1000Mbps/full、`br0`は`bond0`を収容してforwarding、管理回線の`enp5s0`と既定経路も維持されていました。`ce100s-dual-uplink-boot`はPort 10のbootstrapを「already complete」と判断して書き込みを省略し、Port 9の値も変わっていません。

### 起動時の管理

switchのvolatile registerは電源投入後に戻る可能性があります。そのため、次の順序で起動時transactionを行います。

```text
systemd-modules-load
  -> ce100s-switch-init.service
  -> ce100s-dual-uplink.service
  -> ce100s-dhcpd.service
```

`mdio_netlink`は`/etc/modules-load.d/ce100s-mdio-netlink.conf`で早期loadします。script側にも、load済みならskip、未loadなら`apply`系だけ`modprobe`、MDIO bus最大30秒待機というfallbackがあります。`check`/`plan`は未loadなら`modprobe`せずに失敗します。

boot wrapper（`ce100s_dual_uplink_boot.sh`）は次を検証します。

- `enp5s0`が`192.168.50.0/24`と既定経路を保持している
- Linuxが`br0 -> bond0 -> enp7s0f0/enp7s0f1`になっている
- Port 9/10を含む全11 portのFID 0 mapがfull-meshである
- Port 10が1G/full、carrier up、forwardingである
- Port 9のreadbackが変わっていない

どれかに失敗した場合は、Port 10だけをsafe-disableしてPort 9 pathを残します。

保守restartでは、`ce100s-dual-uplink.service`が`PartOf=ce100s-switch-init.service`、`ce100s-dhcpd.service`が`PartOf=ce100s-dual-uplink.service`を持っているため、`ce100s-switch-init.service`からrestartすると後段も同じtransactionで復帰します。以前は依存先が停止したままになったため、この挙動も実機で確認してから採用しました。

### うまくいかなかった変更

`ce100s-switch-init.service`へ無条件に次を入れる案は棄却しました。

```ini
ExecStartPre=/usr/bin/modprobe mdio_netlink
```

実行中カーネルの`/lib/modules/$(uname -r)`以下に対応するmodule fileが無い状態では、たとえ試験用の一時moduleが`insmod`でload済みでも、`modprobe`はstatus 1で失敗します。カーネルパッケージ更新や手ビルドmoduleの`insmod`を使っていると起きる状態で、この失敗はswitch register write前ではあるものの、起動順をむしろ壊します。試験時のrunning kernelは`7.1.5-arch1-2`で、`modprobe`が通るmodule treeは別カーネル向けでした。

採用したのは、modules-load設定と、`apply`系modeのscript内fallbackの組み合わせです。確認した別カーネル`7.1.8-arch1-3`では、`mdio_bus`、`libphy`、署名済みDKMS `mdio-netlink.ko.zst`の依存解決までread-onlyで確認しています。

### rollback

異常時にfull-meshを保ったままPort 9単独の基本構成（`br0 -> enp7s0f0`）へ戻す場合は、次の2行を順に実行します（再起動後も戻した状態を維持するなら`ce100s-dual-uplink.service`もdisableし、DHCPを使っている場合は基本構成用unitに戻します）。順序が重要です。

```sh
sudo /usr/local/sbin/ce100s-dual-uplink-boot safe
sudo /usr/local/sbin/ce100s-dual-uplink-nm rollback
```

1つめがfull-meshを維持したままのPort 10 forwarding停止（`0x007c`）、2つめがNetworkManager側のbond解除と`br0 -> enp7s0f0`への復帰（`enp7s0f1`はstandalone・IPなしへ復帰）です。`rollback`は元の`br0-slave`と`enp7s0f1`の2 profileを`connection.autoconnect yes`にして有効化するため、`enp7s0f1`のprofileは前半で作ったIP無効の設定になっている必要があります。先にswitch側でPort 10を止めてからLinux側のbondを解体するためループせず、外部port 0〜8がすべてPort 9へ通るfull-meshの基本構成に戻ります。そのあと、`br0 -> enp7s0f0`、Port 9の1G/full、full-mesh map、`enp5s0`のaddressと既定経路、管理gatewayの疎通を確認します。

なお、`ce100s-switch-init`には`port10-shared-restore`もありますが、これはfull-meshへ戻すcommandではなく、開発時の前段階だった「指定外部portとPort 10の隔離layout（`isolated-forwarding`）」へ戻すcommandです。これだけを叩くと`CE100S_PORT10_USER_PORT`（例ではport 4）がPort 9側から切り離されるため、通常の基本構成への切り戻しでは上の2行で止めます。Port 10のL1設定までcold相当（2500BASE-X・link down）へ戻した上で全port full-mesh・forwardingに復帰させたい場合は、上の2行に続けて以下を順に実行します。

```sh
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-shared-restore
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-isolate-deactivate
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-restore
sudo CE100S_PORT10_USER_PORT=4 /usr/local/sbin/ce100s-switch-init port10-isolate-restore
```

再度dual uplinkへ戻す場合は、いきなり`enp7s0f1`を`br0`へ直接追加せず、上の2行で止めた状態からなら`ce100s-dual-uplink-nm apply` → `port10-shared-bootstrap` → `ce100s-dual-uplink-boot check` → ARP確認の順（L1までcold相当へ戻した場合は「実行手順」節の順）で進めます。rollbackを永続化するために`ce100s-dual-uplink.service`をdisableし、DHCP unitを基本構成用に戻していた場合は、「実行手順」節の最後と同じくunitの置き換えとserviceの有効化もやり直します。

### dual uplinkのまとめ

Port 9/10は、同じL2へ参加させること自体は可能でした。ただし、2本のNICを単純にbridgeへ追加するのではなく、次の3層を分けて考える必要があります。

1. `ixgbe`: X553の2 functionをNICとして提供
2. 88E6190: CPU portのCMode、MAC、flood、L2 mapを設定
3. Linux: active-backup bondのactive/standbyとbridgeを管理

この分離により、Port 9を維持したままPort 10を予備uplinkとして利用できました。2026-12-31の実rebootでも、`systemd-modules-load`、`ce100s-switch-init.service`、`ce100s-dual-uplink.service`、`ce100s-dhcpd.service`の順に成功し、起動時にも再現できました。

再現用のスクリプトとsystemd unitは[公開リポジトリ（yangniao23/ce100s-g2）](https://github.com/yangniao23/ce100s-g2)にまとめています。

- `ce100s_switch_init.sh`
- `ce100s_dual_uplink_nm.sh`
- `ce100s_dual_uplink_boot.sh`
- `ce100s_collect_state.sh`
- `systemd/ce100s-switch-init.service`
- `systemd/ce100s-dual-uplink.service`
- `systemd/ce100s-dhcpd.service`
- `config/dhcpd-ce100s.conf`
- `config/modules-load.d/ce100s-mdio-netlink.conf`
- `tests/`（fake MDIO / fake commandによる回帰テスト）

実測ログを含む作業用のrunbookは公開物には含めていません。

## 残っている問題

switch経由のLANは再現できましたが、以下は未解決です。

- 独立I211の`enp6s0`はPHY registerには応答するが、partner信号を受けず`NO-CARRIER`
- 筐体のLAN8端子は、既知正常な対向NICとケーブルでもlinkしない
- PHY 8のreset、MDI/MDI-X、速度固定でもLAN8は復帰しない
- PHY内蔵のcable診断VCT7（Marvell PHYのcable診断。pairごとの状態を返す）では結果`0x2222`で、4 pairすべてOPEN（結果fieldと`2 = OPEN`の定義: [`drivers/net/phy/marvell.c` L253–L272](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/drivers/net/phy/marvell.c#L253-L272)）
- WAN1/LAN8 bypass pairのrelay接点、magnetics、基板配線のどこが異常かは未確定

PHYがreset・速度変更・MDI/MDI-Xのどれにも反応せず、cable testが全pair OPENを返す。ここまで来ると、残るのはRJ45からmagnetics、relay接点、基板配線までの物理経路です。Linuxのnetwork設定やswitchのforwardingでは直りません。

一方、現在の個体ではWAN1端子の信号がswitch port 8に入っているので、WAN1ジャックを論理的なport 8として使うことはできています。ただしこれはLAN8の修復ではなく、筐体のLED表示も実際の通信経路と一致しません。

## 正常な`enp6s0`の情報を探しています

`enp6s0`はI211 PHY自体には応答していて、power-downもisolateもされていません。ただしlink partnerの信号を受けておらず、この個体だけでは「正常時との差分」が取れませんでした。

CE100S G2をお持ちで、WAN1端子がIntel I211の`enp6s0`として正常にlink upする方がいれば、設定とreadbackを比べさせてください。正常な個体の値が分かれば、CPLD/relayの初期値、元OS固有module、起動時設定のどこに差があるか絞れて、ソフトウェアで戻せる可能性が出てきます。

欲しいのは、WAN1に既知正常なケーブルと対向NICをつないで`enp6s0`がlink upしている状態での、以下の情報です。

### OSとdriver

```sh
uname -a
lspci -nnk -s 06:00.0
ethtool -i enp6s0
ethtool enp6s0
ip -details link show enp6s0
```

元のCloud Edge OSが残っている場合は、これも手掛かりになります。

- `aewin`、`igb`、bypass関連moduleの名前とversion
- WAN1またはbypassを初期化するservice / shell scriptの内容
- 背面のBridge / Routing toggle switchの位置と、cold boot後のWAN1 link状態
- WAN1とLAN8にケーブルを1本ずつ差したとき、どのinterfaceがlink upするか

### CPLDのread-only値

Lanner Gen3 bypass CPLDがI2C bus 1、address `0x37`にある個体では、次のword read結果が比較材料になります。commandの選択は前掲の[Bypass Watchdog Module User Guide v2.0.3](https://www.lannerinc.com/support/download-center/category/31-network-appliances?download=25%3Alanner-bypass-watchdog-module-userguide-v2-0-3)（PDF p.14）のCPLD information、bypass pair数、System-off、Just-on、Runtime、Watchdog 1/2の行に対応します。`i2cget`だけを使い、`i2cset`は実行しません。

```sh
for command in \
    0x01 0x02 0x03 0x04 0x05 0x06 \
    0x0f 0x10 0x11 0x12 0x20 0x30
do
    sudo i2cget -y 1 0x37 "$command" w
done
```

とくに比べたいのは、system-off / just-on / runtime bypassの設定と、正常なWAN1の物理収容先です。

### I211 PHYのreadback

Clause 22のMDIO管理registerを安全に読める環境なら、正常側`enp6s0`の次のregisterも重要です。

```text
0, 1, 2, 3, 4, 5, 9, 10, 16, 17
```

`0`〜`5`と`9`〜`10`の役割は[`include/uapi/linux/mii.h` L16–L24](https://github.com/torvalds/linux/blob/fc02acf6ac0ccde0c805c2daa9148683cdd01ba8/include/uapi/linux/mii.h#L16-L24)の`MII_BMCR`、`MII_BMSR`、`MII_PHYSID1/2`、`MII_ADVERTISE` / `MII_LPA`、`MII_CTRL1000` / `MII_STAT1000`です。`16`と`17`はvendor-specific領域なので、値の比較だけに使い、bitの意味は推定しません。

故障個体では、PHY IDと自PHY側のadvertisementは正常側I211と一致しました。一方、link partner advertisementと1000BASE-T partner statusは`0x0000`でした。正常個体との差が分かれば、PHY設定の問題なのか、relayより外側の問題なのかをさらに絞れます。

:::message
共有はZennのコメント欄か、公開リポジトリの[Issue](https://github.com/yangniao23/ce100s-g2/issues)へお願いします。共有時はMAC address、serial number、UUID、公開IP、認証情報を削除してください。EEPROMの全dumpや、出所・ライセンスの分からないbinaryそのものは不要です。read-only collectorが必要なら、環境に合わせて用意します。
:::
