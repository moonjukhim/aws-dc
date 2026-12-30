# 단계별 랩: EC2 두 대로 랙 스위치 만들기

그림의 구조를 빈 상태에서 **한 단계씩 만들고, 단계마다 무엇이 되고 무엇이 아직 안 되는지 확인하는** 실습이다. 완성된 랙을 받아 고치는 기존 랩과 달리, 케이블 한 가닥까지 직접 연결한다.

## 완성할 구조

```text
        EC2-A                          |            EC2-B
                                       |
            +---------------+          |
            |     core      |          |
            |  L3, STP root |          |
            +---------------+          |
          p1 |            | p2         |
             |            +====== VXLAN 101 =======+
         up1 |                         |           | up1
      +------------+                   |      +------------+
      |    tor1    | peer              | peer |    tor2    |
      |     L2     +- - - - VXLAN 102 - - - - +     L2     |
      +------------+    (STP blocks)   |      +------------+
        p1 |  | p2                     |     p3 |        | p4
           |  |  LACP (po1 - bond0)    |        |        |
      eth0 |  | eth1                   |   eth0 |        | eth0
      +------------+                   |   +---------+ +---------+
      |    srv1    |                   |   |  srv2   | |  srv3   |
      |  VLAN 10   |                   |   | VLAN 10 | | VLAN 20 |
      +------------+                   |   +---------+ +---------+
```

| EC2 | 장비 | IP |
| --- | --- | --- |
| EC2-A | core | 10.10.10.1 (VLAN 10), 10.10.20.1 (VLAN 20) |
| EC2-A | tor1 | - |
| EC2-A | srv1 | 10.10.10.11, VLAN 10 |
| EC2-B | tor2 | - |
| EC2-B | srv2 | 10.10.10.12, VLAN 10 |
| EC2-B | srv3 | 10.10.20.13, VLAN 20 |

**케이블은 두 종류다.**

| 케이블 | 쓰는 곳 | 실제 정체 |
| --- | --- | --- |
| veth | 같은 EC2 안의 장비 사이 | 리눅스가 만든 가상 랜선. EC2 밖으로는 나갈 수 없다 |
| VXLAN | EC2-A와 EC2-B 사이의 두 가닥 | 프레임을 UDP 4789 패킷에 담아 상대 EC2로 보낸다 |

두 EC2 사이에는 랜선을 직접 꽂을 수 없고, VPC는 우리가 붙인 VLAN 태그와 MAC을 모른다. 그래서 이 두 가닥만 VXLAN으로 만든다. VNI(101, 102)는 케이블에 붙인 번호표다.

## 단계

| 단계 | 만드는 것 | 작업하는 EC2 | 끝나면 되는 것 | 시간 |
| --- | --- | --- | --- | --- |
| 0 | 준비 | 양쪽 | EC2끼리 ping | 20분 |
| 1 | 장비 6대 | 양쪽 | 장비 안에서 명령 실행 | 10분 |
| 2 | 스위치 3대 | 양쪽 | STP가 켜짐 | 15분 |
| 3 | srv2, srv3 액세스 포트 | B | 아직 통신 안 됨 | 20분 |
| 4 | core–tor1 트렁크 | A | tor1이 루트를 알게 됨 | 15분 |
| 5 | srv1 LACP | A | 두 회선이 하나로 묶임 | 20분 |
| 6 | 게이트웨이 | A | srv1 → 게이트웨이 | 15분 |
| 7 | core–tor2 케이블 | 양쪽 | **EC2를 넘는 통신** | 30분 |
| 8 | tor1–tor2 예비 경로 | 양쪽 | 고리를 STP가 막음 | 20분 |
| 9 | 완성 점검과 미션 | 양쪽 | 장애가 나도 우회 | 40분 |

합계는 약 3시간 25분이다. 둘이 한 조라면 한 명이 EC2-A, 다른 한 명이 EC2-B를 맡는다.

**표기**

- 코드 상자 위의 **[EC2-A]**, **[EC2-B]**, **[양쪽]** 은 실행할 곳이다.
- `T1`, `T2`는 터미널 두 개를 쓴다는 뜻이다. **T1을 먼저** 실행하고 바로 T2를 실행한다. 두 터미널 모두 `bash`와 `source ~/rack.env`를 먼저 실행한다.
- 코드 상자의 `#` 뒤는 명령을 설명하는 주석이다. 함께 붙여 넣어도 실행에 영향이 없다.
- 출력 예시는 읽기 쉽게 줄였다. `<-` 뒤는 설명이다. MAC, 링크 번호, 시간은 매번 다르다.
- 예시의 EC2 주소는 EC2-A가 10.10.1.10, EC2-B가 10.10.1.20이다.

---

## 0단계. 준비

| 조건 | 값 |
| --- | --- |
| 운영체제 | Ubuntu 24.04 두 대, 같은 서브넷 |
| MTU | 9001 (EC2 기본값) |
| 보안 그룹 인바운드 | 상대 EC2에서 오는 **모든 ICMP**와 **UDP 4789** |

UDP 4789를 0.0.0.0/0으로 열지 않는다. 소스는 두 EC2가 함께 쓰는 보안 그룹으로 지정한다.

### bash로 바꾸고 시작한다

이 랩의 명령은 bash에서만 동작한다. AWS Session Manager로 접속하면 기본 셸이 `sh`라서 `Bad substitution` 오류가 난다. **접속하면 가장 먼저 `bash`를 실행한다.** 새 셸이 열리므로 이 한 줄만 따로 입력한다.

**[양쪽]**

```bash
bash
```

**[양쪽]**

```bash
echo $BASH_VERSION  # bash 버전을 출력한다. 비어 있으면 bash가 아니다
cd ~                # 홈 폴더로 이동한다
```

`5.2.21(1)-release` 같은 버전이 나오면 bash다. 아무것도 나오지 않으면 아직 `sh`이므로 `bash`를 다시 실행한다.

### 기존 랩을 지우고 패키지를 설치한다

**기존 랩이 설치돼 있으면 먼저 지운다.** 장비 이름과 UDP 4789가 겹친다. 이 명령은 두 EC2의 기존 랙 랩과 오버레이 랩을 모두 삭제한다.

```bash
sudo bash ec2-setup.sh remove  # 기존 랙 랩과 오버레이 랩을 삭제한다
```

패키지를 설치한다. 양쪽에서 실행한다.

```bash
sudo apt update  # 설치할 수 있는 패키지 목록을 새로 받는다
# ip·bridge, ping, arping, tcpdump 명령을 설치한다
sudo apt install -y iproute2 iputils-ping iputils-arping tcpdump
```

### 변수와 줄임 함수를 저장한다

실습에 쓸 변수와 줄임 함수를 파일로 저장한다. 첫 줄에는 **상대 EC2의 사설 IP**를 넣는다.

**[양쪽]**

```bash
PEER=<상대 EC2의 사설 IP>  # 상대 EC2의 주소를 변수에 넣는다. <>까지 지우고 IP만 쓴다
```

**[양쪽]**

```bash
# EOF가 나올 때까지의 내용을 rack.env 파일에 저장한다
cat > ~/rack.env <<EOF
# 상대 EC2의 사설 IP
export PEER=$PEER
# 상대에게 갈 때 쓰는 이 EC2의 인터페이스 이름
export DEV=$(ip -4 route get $PEER | grep -o 'dev [^ ]*' | cut -d' ' -f2)
# 이 EC2의 사설 IP
export MYIP=$(ip -4 route get $PEER | grep -o 'src [^ ]*' | cut -d' ' -f2)
# n 장비 명령: 그 장비 안에서 명령을 실행하는 줄임 함수
n(){ sudo ip netns exec rack-\$1 "\${@:2}"; }
EOF
source ~/rack.env                           # 저장한 변수와 n 함수를 지금 셸에 불러온다
echo "나=$MYIP 상대=$PEER 인터페이스=$DEV"  # 세 값이 모두 채워졌는지 확인한다
ping -c2 $PEER                              # 상대 EC2와 통하는지 확인한다
```

세 값이 모두 나오고 ping이 성공해야 다음으로 넘어간다.

### 새 터미널을 열 때마다

아래 두 상자를 **차례로 하나씩** 실행한다. 앞에서 만든 `n` 함수와 변수는 새 터미널이나 새 셸에 자동으로 넘어오지 않는다.

```bash
bash
```

```bash
source ~/rack.env  # 저장한 변수와 n 함수를 지금 셸에 불러온다
type n             # n 함수가 준비됐는지 확인한다
```

`n is a function`이 나오면 준비된 것이다.

`n`은 “어느 장비에서 실행할지”를 붙여 주는 함수다. `n tor2 bridge vlan show`는 tor2 안에서 `bridge vlan show`를 실행한다는 뜻이다.

> **막혔을 때** `split-rack.sh`를 쓰면 원하는 단계까지 다시 만들 수 있다. 예를 들어 `sudo bash split-rack.sh a <EC2-B 사설 IP> 5`는 EC2-A를 5단계까지 끝낸 상태로 만든다. 먼저 직접 해 보고, 되돌릴 수 없을 때만 쓴다.

---

## 1단계. 장비 6대를 놓는다

**만들 것** 빈 상자 6개. 상자 하나가 스위치나 서버 한 대다.

네임스페이스는 EC2 안에 만든 독립된 네트워크 공간이다. 인터페이스와 라우팅 표를 따로 가진다. 가상 머신이 아니므로 켜는 시간이 없다.

**[EC2-A]**

```bash
for d in core tor1 srv1; do  # 장비 세 대에 같은 작업을 반복한다
  sudo ip netns add rack-$d  # 장비가 될 독립된 네트워크 공간을 만든다
  n $d ip link set lo up     # 장비 안의 루프백(자기 자신과의 통신)을 켠다
done
```

**[EC2-B]**

```bash
for d in tor2 srv2 srv3; do  # 장비 세 대에 같은 작업을 반복한다
  sudo ip netns add rack-$d  # 장비가 될 독립된 네트워크 공간을 만든다
  n $d ip link set lo up     # 장비 안의 루프백(자기 자신과의 통신)을 켠다
done
```

**확인**

**[EC2-A]**

```bash
ip netns list       # 이 EC2에 있는 장비 목록을 본다
n core ip -br link  # core 안의 인터페이스를 한 줄씩 요약해 본다
```

```text
rack-srv1
rack-tor1
rack-core
lo   UNKNOWN   00:00:00:00:00:00 <LOOPBACK,UP,LOWER_UP>     <- 케이블이 하나도 없다
```

**질문** EC2의 인터페이스(`$DEV`)가 core 안에서는 왜 보이지 않는가?

<details><summary>답</summary>

네임스페이스마다 인터페이스 목록이 따로 있기 때문이다. 그래서 랩에서 무엇을 잘못해도 EC2의 SSH 접속은 끊기지 않는다.

</details>

---

## 2단계. 상자 3개를 스위치로 만든다

**만들 것** core, tor1, tor2 안의 브리지 `br0`. 브리지가 스위치의 몸통이다.

| 설정 | 하는 일 |
| --- | --- |
| `vlan_filtering 1` | 포트마다 VLAN을 구분한다 |
| `vlan_default_pvid 0` | VLAN 1이 자동으로 들어가지 않게 한다 |
| `stp_state 1` | STP를 켠다 |
| `priority` | 가장 작은 스위치가 루트가 된다 |
| `forward_delay 200` 등 | STP 타이머. 단위는 1/100초이며, 빨리 수렴하도록 줄였다 |

**[EC2-A]**

```bash
# === core: 우선순위 4096 (가장 작으므로 루트) ===
n core ip link add br0 type bridge  # core에 스위치 몸통 br0를 만든다
# 포트마다 VLAN을 구분하고, 기본 VLAN 1은 쓰지 않는다
n core ip link set br0 type bridge vlan_filtering 1 vlan_default_pvid 0
n core ip link set br0 type bridge stp_state 1 priority 4096  # STP를 켜고 우선순위를 4096으로 정한다
# STP 타이머를 줄인다(대기 2초, hello 1초, 최대 6초). MAC은 10초간 기억한다
n core ip link set br0 type bridge forward_delay 200 hello_time 100 max_age 600 ageing_time 1000
n core ip link set br0 mtu 8900 up  # 스위치의 최대 패킷 크기를 8900으로 정하고 켠다

# === tor1: 우선순위 8192 ===
n tor1 ip link add br0 type bridge  # tor1에 스위치 몸통 br0를 만든다
# 포트마다 VLAN을 구분하고, 기본 VLAN 1은 쓰지 않는다
n tor1 ip link set br0 type bridge vlan_filtering 1 vlan_default_pvid 0
n tor1 ip link set br0 type bridge stp_state 1 priority 8192  # STP를 켜고 우선순위를 8192로 정한다
# STP 타이머를 줄인다(대기 2초, hello 1초, 최대 6초). MAC은 10초간 기억한다
n tor1 ip link set br0 type bridge forward_delay 200 hello_time 100 max_age 600 ageing_time 1000
n tor1 ip link set br0 mtu 8900 up  # 스위치의 최대 패킷 크기를 8900으로 정하고 켠다
```

**[EC2-B]**

```bash
# === tor2: 우선순위 12288 ===
n tor2 ip link add br0 type bridge  # tor2에 스위치 몸통 br0를 만든다
# 포트마다 VLAN을 구분하고, 기본 VLAN 1은 쓰지 않는다
n tor2 ip link set br0 type bridge vlan_filtering 1 vlan_default_pvid 0
n tor2 ip link set br0 type bridge stp_state 1 priority 12288  # STP를 켜고 우선순위를 12288로 정한다
# STP 타이머를 줄인다(대기 2초, hello 1초, 최대 6초). MAC은 10초간 기억한다
n tor2 ip link set br0 type bridge forward_delay 200 hello_time 100 max_age 600 ageing_time 1000
n tor2 ip link set br0 mtu 8900 up  # 스위치의 최대 패킷 크기를 8900으로 정하고 켠다
```

**확인** 각 스위치가 누구를 루트로 생각하는지 본다.

**[EC2-A]**

```bash
n core cat /sys/class/net/br0/bridge/root_id  # core가 루트로 생각하는 스위치를 본다
n tor1 cat /sys/class/net/br0/bridge/root_id  # tor1이 루트로 생각하는 스위치를 본다
```

**[EC2-B]**

```bash
n tor2 cat /sys/class/net/br0/bridge/root_id  # tor2가 루트로 생각하는 스위치를 본다
```

```text
1000.000000000000      <- core. 점 앞이 우선순위(16진수). 1000은 4096
2000.000000000000      <- tor1. 8192
3000.000000000000      <- tor2. 12288. 점 뒤는 MAC이며 포트를 꽂으면 채워진다
```

**질문** 루트는 하나여야 하는데 왜 셋이 다른 값을 말하는가?

<details><summary>답</summary>

아직 케이블이 없어 서로의 존재를 모른다. 그래서 모두 자신이 루트라고 생각한다. 케이블을 연결할 때마다 점 앞의 숫자가 `1000`으로 바뀌는지 지켜본다.

`ip -d link show br0`에도 `designated_root` 항목이 있지만, iproute2 버전에 따라 루트가 아닌 자기 자신의 값을 보여준다. 그래서 이 랩에서는 커널의 `root_id`를 직접 읽는다.

</details>

---

## 3단계. srv2와 srv3을 tor2에 꽂는다

**만들 것** EC2-B 안의 액세스 포트 두 개. EC2-A는 이 단계에서 할 일이 없다.

서버는 VLAN을 모른다. 태그 없이 보낸 프레임을 tor2가 포트 설정에 따라 VLAN에 넣는다.

| 표시 | 뜻 |
| --- | --- |
| `pvid` | 태그 없이 들어온 프레임을 이 VLAN으로 받는다 |
| `untagged` | 이 VLAN의 프레임을 내보낼 때 태그를 뗀다 |

**[EC2-B]**

```bash
# === 케이블: tor2 p3 --- srv2 eth0 ===
# 양 끝이 tor2의 p3, srv2의 eth0인 가상 케이블을 만든다
sudo ip link add p3 netns rack-tor2 mtu 8900 type veth peer name eth0 netns rack-srv2 mtu 8900
n srv2 ip link set eth0 address 02:00:00:00:00:12  # srv2의 MAC을 알아보기 쉬운 값으로 고정한다
n tor2 ip link set p3 up                           # tor2의 p3을 켠다
n srv2 ip link set eth0 up                         # srv2의 eth0을 켠다

# === 케이블: tor2 p4 --- srv3 eth0 ===
# 양 끝이 tor2의 p4, srv3의 eth0인 가상 케이블을 만든다
sudo ip link add p4 netns rack-tor2 mtu 8900 type veth peer name eth0 netns rack-srv3 mtu 8900
n srv3 ip link set eth0 address 02:00:00:00:00:13  # srv3의 MAC을 알아보기 쉬운 값으로 고정한다
n tor2 ip link set p4 up                           # tor2의 p4를 켠다
n srv3 ip link set eth0 up                         # srv3의 eth0을 켠다

# === 스위치에 꽂고 액세스 VLAN 지정 ===
n tor2 ip link set p3 master br0                    # p3을 tor2 스위치에 꽂는다
n tor2 ip link set p4 master br0                    # p4를 tor2 스위치에 꽂는다
n tor2 bridge vlan add dev p3 vid 10 pvid untagged  # p3을 VLAN 10 액세스 포트로 정한다. 서버 쪽에는 태그를 떼고 보낸다
n tor2 bridge vlan add dev p4 vid 20 pvid untagged  # p4를 VLAN 20 액세스 포트로 정한다. 서버 쪽에는 태그를 떼고 보낸다

# === 서버 IP와 기본 경로 ===
n srv2 ip addr add 10.10.10.12/24 dev eth0  # srv2에 IP를 준다
n srv2 ip route add default via 10.10.10.1  # 다른 대역으로 가는 패킷은 게이트웨이로 보낸다
n srv3 ip addr add 10.10.20.13/24 dev eth0  # srv3에 IP를 준다
n srv3 ip route add default via 10.10.20.1  # 다른 대역으로 가는 패킷은 게이트웨이로 보낸다
```

**확인** 결과를 보기 전에 srv2에서 srv3으로 ping이 될지 예상한다.

**[EC2-B]**

```bash
n tor2 bridge vlan show          # tor2의 포트별 VLAN을 본다
n srv2 ping -c2 -W1 10.10.20.13  # srv2에서 srv3까지 ping을 2번 보낸다
```

```text
p3    10 PVID Egress Untagged
p4    20 PVID Egress Untagged

2 packets transmitted, 0 received, 100% packet loss
```

**질문** 두 서버는 같은 스위치에 꽂혀 있다. 왜 통신하지 못하는가?

<details><summary>답</summary>

VLAN이 10과 20으로 달라 tor2가 서로에게 프레임을 넘기지 않는다. 다른 VLAN으로 가려면 게이트웨이 10.10.10.1이 필요한데, 아직 만들지 않았다. srv2는 게이트웨이를 찾는 ARP에 답을 받지 못해 ping을 내보내지도 못한다.

</details>

---

## 4단계. core와 tor1을 트렁크로 잇는다

**만들 것** EC2-A 안의 케이블 한 가닥. 양 끝은 core의 `p1`과 tor1의 `up1`이다.

이 케이블에는 VLAN 10과 20의 프레임이 함께 지나간다. 태그가 있어야 구분할 수 있으므로 `pvid untagged`를 **붙이지 않는다.** 3단계의 액세스 포트와 비교한다.

**[EC2-A]**

```bash
# === 케이블: core p1 --- tor1 up1 ===
# 양 끝이 core의 p1, tor1의 up1인 가상 케이블을 만든다
sudo ip link add p1 netns rack-core mtu 8900 type veth peer name up1 netns rack-tor1 mtu 8900
n core ip link set p1 up   # core의 p1을 켠다
n tor1 ip link set up1 up  # tor1의 up1을 켠다

# === 양쪽 모두 스위치에 꽂고 VLAN 10, 20을 태그로 허용 ===
n core ip link set p1 master br0       # p1을 core 스위치에 꽂는다
n core bridge vlan add dev p1 vid 10   # p1에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n core bridge vlan add dev p1 vid 20   # p1에서 VLAN 20을 태그가 붙은 채로 통과시킨다
n tor1 ip link set up1 master br0      # up1을 tor1 스위치에 꽂는다
n tor1 bridge vlan add dev up1 vid 10  # up1에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n tor1 bridge vlan add dev up1 vid 20  # up1에서 VLAN 20을 태그가 붙은 채로 통과시킨다
```

**확인** 5초쯤 기다린 뒤 실행한다.

**[EC2-A]**

```bash
sleep 5                                       # 5초 기다린다
n tor1 bridge vlan show                       # tor1의 포트별 VLAN을 본다
n tor1 bridge link show                       # tor1의 포트별 STP 상태를 본다
n tor1 cat /sys/class/net/br0/bridge/root_id  # tor1이 루트로 생각하는 스위치를 본다
```

```text
up1   10
      20                                <- PVID, Untagged 표시가 없다
up1 ... state forwarding
1000.d2858bbe470e                       <- 2000에서 1000으로 바뀌었다
```

**질문** tor1은 루트가 core라는 사실을 어떻게 알았는가?

<details><summary>답</summary>

스위치들은 STP 메시지(BPDU)를 주기적으로 주고받는다. tor1은 케이블로 들어온 BPDU에서 자신보다 작은 우선순위 4096을 보고 core를 루트로 인정했다. tor2는 아직 연결되지 않아 여전히 `3000`이다.

</details>

---

## 5단계. srv1을 회선 두 개로 연결한다

**만들 것** tor1과 srv1 사이의 케이블 두 가닥과, 그것을 하나로 묶은 LACP 그룹.

| 장비 | 회선 | 묶음 |
| --- | --- | --- |
| tor1 | p1, p2 | po1 |
| srv1 | eth0, eth1 | bond0 |

**[EC2-A]**

```bash
# === 케이블 두 가닥: tor1 p1 --- srv1 eth0, tor1 p2 --- srv1 eth1 ===
# 양 끝이 tor1의 p1, srv1의 eth0인 가상 케이블을 만든다
sudo ip link add p1 netns rack-tor1 mtu 8900 type veth peer name eth0 netns rack-srv1 mtu 8900
# 양 끝이 tor1의 p2, srv1의 eth1인 가상 케이블을 만든다
sudo ip link add p2 netns rack-tor1 mtu 8900 type veth peer name eth1 netns rack-srv1 mtu 8900

# === tor1 쪽 묶음 po1 ===
# tor1에 LACP 묶음 po1을 만든다. 회선은 0.1초마다 확인하고, IP·포트로 회선을 나눠 쓴다
n tor1 ip link add po1 type bond mode 802.3ad miimon 100 lacp_rate fast xmit_hash_policy layer3+4
n tor1 ip link set p1 master po1    # 회선 p1을 묶음 po1에 넣는다
n tor1 ip link set p2 master po1    # 회선 p2를 묶음 po1에 넣는다
n tor1 ip link set po1 mtu 8900 up  # 묶음 po1의 최대 패킷 크기를 8900으로 정하고 켠다

# === srv1 쪽 묶음 bond0 ===
# srv1에 LACP 묶음 bond0을 만든다. 회선은 0.1초마다 확인하고, IP·포트로 회선을 나눠 쓴다
n srv1 ip link add bond0 type bond mode 802.3ad miimon 100 lacp_rate fast xmit_hash_policy layer3+4
n srv1 ip link set eth0 master bond0  # 회선 eth0을 묶음 bond0에 넣는다
n srv1 ip link set eth1 master bond0  # 회선 eth1을 묶음 bond0에 넣는다
n srv1 ip link set bond0 mtu 8900 up  # 묶음 bond0의 최대 패킷 크기를 8900으로 정하고 켠다

# === VLAN은 회선(p1, p2)이 아니라 묶음 po1에 준다 ===
n tor1 ip link set po1 master br0                    # po1을 tor1 스위치에 꽂는다
n tor1 bridge vlan add dev po1 vid 10 pvid untagged  # po1을 VLAN 10 액세스 포트로 정한다. 서버 쪽에는 태그를 떼고 보낸다

# === IP도 회선이 아니라 묶음 bond0에 준다 ===
n srv1 ip addr add 10.10.10.11/24 dev bond0  # srv1에 IP를 준다
n srv1 ip route add default via 10.10.10.1   # 다른 대역으로 가는 패킷은 게이트웨이로 보낸다
```

회선은 묶음에 넣은 뒤 자동으로 켜진다. 켜져 있는 포트는 묶음에 넣을 수 없으므로 먼저 `up` 하지 않는다.

**확인**

**[EC2-A]**

```bash
sleep 5  # 5초 기다린다
# 묶인 회선 수와 상대(tor1)의 MAC을 본다
n srv1 grep -E 'Number of ports|Partner Mac' /proc/net/bonding/bond0
n tor1 bridge vlan show  # tor1의 포트별 VLAN을 본다
```

```text
Number of ports: 2
Partner Mac Address: 6e:8d:...          <- 0이 아니면 tor1과 LACP가 됐다
up1   10
      20
po1   10 PVID Egress Untagged           <- p1, p2는 보이지 않는다
```

**질문** 회선은 `p1`, `p2` 두 개인데 `bridge vlan show`에는 왜 `po1`만 보이는가?

<details><summary>답</summary>

스위치에 꽂은 것은 묶음 `po1`이기 때문이다. 스위치는 회선 두 개를 포트 하나로 본다. 그래서 두 가닥이 나란히 있어도 고리로 보지 않아 STP가 막지 않는다. 8단계의 예비 경로와 비교한다.

</details>

---

## 6단계. core에 게이트웨이를 만든다

**만들 것** core의 `vlan10`, `vlan20` 인터페이스. 여기까지의 core는 L2 스위치였고, 이 단계에서 L3 스위치가 된다.

`self`는 포트가 아니라 **core 자신**이 그 VLAN에 참여한다는 뜻이다.

**[EC2-A]**

```bash
# === core 자신도 VLAN 10, 20의 프레임을 받게 한다 ===
n core bridge vlan add dev br0 vid 10 self  # core 자신을 VLAN 10에 참여시킨다
n core bridge vlan add dev br0 vid 20 self  # core 자신을 VLAN 20에 참여시킨다

# === VLAN 10 게이트웨이 ===
# VLAN 10 전용 인터페이스 vlan10을 만든다
n core ip link add link br0 name vlan10 address 02:00:00:00:00:10 type vlan id 10
n core ip addr add 10.10.10.1/24 dev vlan10  # vlan10에 게이트웨이 IP를 준다
n core ip link set vlan10 up                 # core의 vlan10을 켠다

# === VLAN 20 게이트웨이 ===
# VLAN 20 전용 인터페이스 vlan20을 만든다
n core ip link add link br0 name vlan20 address 02:00:00:00:00:20 type vlan id 20
n core ip addr add 10.10.20.1/24 dev vlan20  # vlan20에 게이트웨이 IP를 준다
n core ip link set vlan20 up                 # core의 vlan20을 켠다

# === 두 VLAN 사이의 라우팅 ===
n core sysctl -w net.ipv4.ip_forward=1  # 인터페이스 사이의 패킷 전달(라우팅)을 켠다
```

**확인** 마지막 ping의 결과를 먼저 예상한다.

**[EC2-A]**

```bash
n core ip -br addr               # core의 인터페이스별 IP를 요약해 본다
n srv1 ping -c2 -W1 10.10.10.1   # srv1에서 VLAN 10 게이트웨이까지 ping을 2번 보낸다
n srv1 ping -c2 -W1 10.10.20.1   # srv1에서 VLAN 20 게이트웨이까지 ping을 2번 보낸다
n srv1 ping -c2 -W1 10.10.10.12  # srv1에서 srv2까지 ping을 2번 보낸다
```

```text
vlan10@br0   UP   10.10.10.1/24
vlan20@br0   UP   10.10.20.1/24

10.10.10.1  -> 0% packet loss           <- 내 게이트웨이
10.10.20.1  -> 0% packet loss           <- 다른 VLAN의 게이트웨이도 된다
10.10.10.12 -> 100% packet loss         <- srv2는 아직 닿지 않는다
```

**질문** srv2는 srv1과 같은 VLAN 10이다. 왜 실패하는가?

<details><summary>답</summary>

지금은 섬이 두 개다. EC2-A의 `core–tor1–srv1`과 EC2-B의 `tor2–srv2, srv3` 사이에 케이블이 없다. VLAN 번호가 같아도 이어진 길이 없으면 통신할 수 없다.

</details>

---

## 7단계. 두 EC2를 케이블로 잇는다

**만들 것** core의 `p2`와 tor2의 `up1`을 잇는 케이블. **이 랩에서 가장 중요한 단계다.**

veth는 EC2 밖으로 나갈 수 없다. VXLAN으로 양쪽에 끝을 하나씩 만들고, 같은 번호표(VNI 101)를 붙여 한 가닥으로 만든다.

| 옵션 | 하는 일 |
| --- | --- |
| `id 101` | 케이블 번호(VNI). 양쪽이 같아야 한 케이블이다 |
| `local`, `remote` | 내 EC2 주소와 상대 EC2 주소 |
| `dstport 4789` | 상대 EC2가 받는 UDP 포트. 보안 그룹에서 연 포트다 |
| `dev $DEV` | 실제 패킷이 나갈 EC2 인터페이스 |
| `ip link set ... netns` | 만든 케이블 끝을 장비 안으로 옮긴다 |

**[EC2-A]**

```bash
# === core p2: EC2-B의 tor2 up1로 가는 케이블 ===
# 상대 EC2로 가는 VXLAN 케이블의 한쪽 끝 p2를 만든다. 번호는 101
sudo ip link add p2 type vxlan id 101 local $MYIP remote $PEER dstport 4789 dev $DEV
sudo ip link set p2 netns rack-core  # 만든 케이블 끝 p2를 core 안으로 옮긴다
n core ip link set p2 mtu 8900 up    # core p2의 최대 패킷 크기를 8900으로 정하고 켠다

# === 트렁크로 스위치에 꽂는다 ===
n core ip link set p2 master br0      # p2를 core 스위치에 꽂는다
n core bridge vlan add dev p2 vid 10  # p2에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n core bridge vlan add dev p2 vid 20  # p2에서 VLAN 20을 태그가 붙은 채로 통과시킨다
```

**[EC2-B]**

```bash
# === tor2 up1: EC2-A의 core p2로 가는 케이블 ===
# 상대 EC2로 가는 VXLAN 케이블의 한쪽 끝 up1을 만든다. 번호는 101
sudo ip link add up1 type vxlan id 101 local $MYIP remote $PEER dstport 4789 dev $DEV
sudo ip link set up1 netns rack-tor2  # 만든 케이블 끝 up1을 tor2 안으로 옮긴다
n tor2 ip link set up1 mtu 8900 up    # tor2 up1의 최대 패킷 크기를 8900으로 정하고 켠다

# === 트렁크로 스위치에 꽂는다 ===
n tor2 ip link set up1 master br0      # up1을 tor2 스위치에 꽂는다
n tor2 bridge vlan add dev up1 vid 10  # up1에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n tor2 bridge vlan add dev up1 vid 20  # up1에서 VLAN 20을 태그가 붙은 채로 통과시킨다
```

트렁크 설정 세 줄은 4단계와 똑같다. 스위치는 이것이 veth인지 VXLAN인지 신경 쓰지 않는다.

**확인 1** EC2를 넘어 통신한다.

**[EC2-A]**

```bash
sleep 5                      # 5초 기다린다
n srv1 ping -c3 10.10.10.12  # srv1에서 srv2까지 ping을 3번 보낸다
n srv1 ping -c3 10.10.20.13  # srv1에서 srv3까지 ping을 3번 보낸다
```

**[EC2-B]**

```bash
n tor2 cat /sys/class/net/br0/bridge/root_id  # tor2가 루트로 생각하는 스위치를 본다
```

```text
64 bytes from 10.10.10.12: ttl=64       <- 같은 VLAN. 라우터를 거치지 않음
64 bytes from 10.10.20.13: ttl=63       <- core가 한 번 라우팅해 1 줄었다
1000.d2858bbe470e                       <- tor2도 core를 루트로 인정했다
```

**확인 2** 두 EC2 사이를 지나는 실제 패킷을 본다. `greater 150`은 크기가 작은 STP 메시지를 빼려고 넣었다.

**[EC2-B T1]**

```bash
# EC2 사이의 VXLAN 패킷 2개를 잡는다. -e는 VLAN 태그까지 표시, 30초 뒤 자동 종료
sudo timeout 30 tcpdump -nne -c2 -i $DEV udp port 4789 and greater 150
```

**[EC2-A T2]**

```bash
sleep 3                      # 3초 기다린다
n srv1 ping -c1 10.10.10.12  # srv1에서 srv2까지 ping을 1번 보낸다
```

```text
10.10.1.10.49786 > 10.10.1.20.4789: VXLAN, flags [I] (0x08), vni 101       <- 바깥: EC2-A → EC2-B
  ... 802.1Q ..., vlan 10, ... 10.10.10.11 > 10.10.10.12: ICMP echo request  <- 안쪽: srv1 → srv2
```

**확인 3** srv2와 srv3은 둘 다 EC2-B에 있다. 둘 사이의 ping은 EC2 밖으로 나갈까? 예상한 뒤 실행한다.

**[EC2-B T1]**

```bash
# EC2 사이의 VXLAN 패킷 4개를 잡는다. -e는 VLAN 태그까지 표시, 30초 뒤 자동 종료
sudo timeout 30 tcpdump -nne -c4 -i $DEV udp port 4789 and greater 150
```

**[EC2-B T2]**

```bash
sleep 3                      # 3초 기다린다
n srv2 ping -c1 10.10.20.13  # srv2에서 srv3까지 ping을 1번 보낸다
```

<details><summary>답</summary>

ping 한 번에 패킷 네 개가 지나간다.

| 순서 | 방향 | 안쪽 태그 | 내용 |
| --- | --- | --- | --- |
| 1 | B → A | vlan 10 | srv2의 요청이 게이트웨이로 올라간다 |
| 2 | A → B | vlan 20 | core가 라우팅해 VLAN 20으로 내려보낸다 |
| 3 | B → A | vlan 20 | srv3의 응답이 게이트웨이로 올라간다 |
| 4 | A → B | vlan 10 | core가 라우팅해 VLAN 10으로 내려보낸다 |

같은 스위치에 꽂힌 서버끼리도 VLAN이 다르면 게이트웨이가 있는 EC2-A까지 다녀온다.

</details>

**통신이 안 되면** 이 순서로 확인한다.

| 확인 | 명령 | 어긋나면 |
| --- | --- | --- |
| EC2끼리 통하는가 | `ping -c2 $PEER` | 보안 그룹의 ICMP, IP 주소 |
| 상대에게 도착하는가 | 받는 EC2에서 `sudo tcpdump -nn -i $DEV udp port 4789` | 보안 그룹의 UDP 4789 |
| VNI와 주소가 맞는가 | `n core ip -d link show p2`, `n tor2 ip -d link show up1` | 케이블을 다시 만든다 |
| VLAN이 양쪽 다 있는가 | `n core bridge vlan show`, `n tor2 bridge vlan show` | `bridge vlan add`를 다시 실행한다 |

---

## 8단계. 예비 경로를 만들고 STP가 막는지 본다

**만들 것** tor1과 tor2를 바로 잇는 `peer` 케이블. 만드는 방법은 7단계와 같고 번호표만 102다.

이 케이블을 꽂으면 `core–tor1–tor2–core`로 **고리**가 생긴다. STP가 켜져 있는지 먼저 확인한다. 꺼진 채로 고리를 만들면 브로드캐스트가 끝없이 돈다.

**[EC2-A]**

```bash
# core와 tor1의 STP가 켜졌는지 본다. 모두 1이어야 한다
for d in core tor1; do n $d cat /sys/class/net/br0/bridge/stp_state; done
```

**[EC2-B]**

```bash
n tor2 cat /sys/class/net/br0/bridge/stp_state  # tor2의 STP가 켜졌는지 본다. 1이어야 한다
```

**[EC2-A]**

```bash
# === tor1 peer: EC2-B의 tor2 peer로 가는 예비 케이블 ===
# 상대 EC2로 가는 VXLAN 케이블의 한쪽 끝 peer를 만든다. 번호는 102
sudo ip link add peer type vxlan id 102 local $MYIP remote $PEER dstport 4789 dev $DEV
sudo ip link set peer netns rack-tor1  # 만든 케이블 끝 peer를 tor1 안으로 옮긴다
n tor1 ip link set peer mtu 8900 up    # tor1 peer의 최대 패킷 크기를 8900으로 정하고 켠다

# === 트렁크로 스위치에 꽂는다 ===
n tor1 ip link set peer master br0      # peer를 tor1 스위치에 꽂는다
n tor1 bridge vlan add dev peer vid 10  # peer에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n tor1 bridge vlan add dev peer vid 20  # peer에서 VLAN 20을 태그가 붙은 채로 통과시킨다
```

**[EC2-B]**

```bash
# === tor2 peer: EC2-A의 tor1 peer로 가는 예비 케이블 ===
# 상대 EC2로 가는 VXLAN 케이블의 한쪽 끝 peer를 만든다. 번호는 102
sudo ip link add peer type vxlan id 102 local $MYIP remote $PEER dstport 4789 dev $DEV
sudo ip link set peer netns rack-tor2  # 만든 케이블 끝 peer를 tor2 안으로 옮긴다
n tor2 ip link set peer mtu 8900 up    # tor2 peer의 최대 패킷 크기를 8900으로 정하고 켠다

# === 트렁크로 스위치에 꽂는다 ===
n tor2 ip link set peer master br0      # peer를 tor2 스위치에 꽂는다
n tor2 bridge vlan add dev peer vid 10  # peer에서 VLAN 10을 태그가 붙은 채로 통과시킨다
n tor2 bridge vlan add dev peer vid 20  # peer에서 VLAN 20을 태그가 붙은 채로 통과시킨다
```

**확인** 어느 포트가 막힐지 예상한다.

**[EC2-A]**

```bash
sleep 8                  # 8초 기다린다
n core bridge link show  # core의 포트별 STP 상태를 본다
n tor1 bridge link show  # tor1의 포트별 STP 상태를 본다
```

**[EC2-B]**

```bash
n tor2 bridge link show  # tor2의 포트별 STP 상태를 본다
```

```text
core: p1, p2          forwarding
tor1: up1, po1, peer  forwarding
tor2: up1, p3, p4     forwarding
tor2: peer            blocking          <- 그림의 점선
```

**질문** 막으라고 명령한 적이 없는데 왜 tor2의 `peer`가 막혔는가?

<details><summary>답</summary>

고리를 끊으려면 한 곳만 막으면 된다. tor1과 tor2는 모두 루트로 가는 직결 링크가 있어 `peer`가 필요 없다. 이 케이블에서는 루트까지의 비용이 작거나, 비용이 같으면 우선순위 숫자가 작은 쪽이 포트를 열어 둔다. tor1이 이 조건에 맞으므로 tor2 쪽이 막힌다. 한쪽만 막아도 고리는 끊어진다.

</details>

---

## 9단계. 완성 점검과 미션

### 점검

두 EC2에 `split-rack.sh`를 올리고 실행한다. 직접 만든 랙을 그대로 점검하며 아무것도 바꾸지 않는다.

**[양쪽]**

```bash
sudo bash split-rack.sh check  # 이 EC2에 만든 부분을 항목별로 점검한다
```

양쪽 모두 `결과: 모두 정상`이면 그림이 완성된 것이다.

### 미션 1. 주 경로를 끊어 본다

core–tor2 케이블이 끊어져도 srv2가 게이트웨이와 통신할 수 있을까?

**[EC2-B T1]**

```bash
n srv2 ping -i 0.5 -c 40 10.10.10.1  # srv2에서 게이트웨이로 0.5초마다 40번 ping을 보낸다
```

**[EC2-B T2]**

```bash
sleep 3                      # 3초 기다린다
n tor2 ip link set up1 down  # core로 가는 주 경로를 끊는다(장애)
sleep 12                     # 12초 기다린다
n tor2 bridge link show      # tor2의 포트별 STP 상태를 본다
```

| 기록할 것 | 내 결과 |
| --- | --- |
| ping이 끊긴 시간 (`icmp_seq`가 건너뛴 개수 × 0.5초) | |
| 끊긴 뒤 tor2 `peer`의 상태 | |
| srv2에서 게이트웨이까지 지나는 장비 | |

<details><summary>답과 복구</summary>

`peer`가 `blocking`에서 `forwarding`으로 바뀌고 통신이 되살아난다. 경로는 `srv2 → tor2 → tor1 → core`다. 이 랩은 STP 타이머를 줄여 5초 안팎이면 되살아나지만, 표준 STP의 기본값이라면 30초쯤 걸린다.

**[EC2-B]**

```bash
n tor2 ip link set up1 up                # tor2의 up1을 켠다
sleep 8                                  # 8초 기다린다
n tor2 bridge link show | grep blocking  # tor2에서 STP가 막은 포트만 본다
```

`peer`가 다시 `blocking`이 되면 복구된 것이다.

</details>

### 미션 2. LACP 회선 하나를 끊는다

**[EC2-A]**

```bash
n tor1 ip link set p1 down                             # LACP 회선 하나를 끊는다(장애)
sleep 3                                                # 3초 기다린다
n srv1 grep 'Number of ports' /proc/net/bonding/bond0  # 묶여 있는 회선 수를 본다
n srv1 ping -c3 10.10.10.1                             # srv1에서 VLAN 10 게이트웨이까지 ping을 3번 보낸다
```

**질문** 회선이 하나 끊어졌는데 STP가 다시 계산했는가?

<details><summary>답과 복구</summary>

아니다. `Number of ports`가 1로 줄지만 묶음 `bond0`과 `po1`은 그대로 살아 있다. 스위치가 보기에는 포트가 바뀌지 않았으므로 STP도 움직이지 않는다. 미션 1과 복구 방식이 다르다.

**[EC2-A]**

```bash
n tor1 ip link set p1 up                               # tor1의 p1을 켠다
sleep 3                                                # 3초 기다린다
n srv1 grep 'Number of ports' /proc/net/bonding/bond0  # 묶여 있는 회선 수를 본다
```

</details>

### 미션 3. 트렁크에서 VLAN 하나를 뺀다

**[EC2-B]**

```bash
n tor2 bridge vlan del dev up1 vid 20  # tor2 up1의 허용 목록에서 VLAN 20을 뺀다(장애)
n srv2 ping -c2 -W1 10.10.10.1         # srv2에서 VLAN 10 게이트웨이까지 ping을 2번 보낸다
n srv3 ping -c2 -W1 10.10.20.1         # srv3에서 VLAN 20 게이트웨이까지 ping을 2번 보낸다
```

**질문** 예비 경로 `peer`에는 VLAN 20이 있다. 왜 srv3은 예비 경로로 우회하지 못하는가?

<details><summary>답과 복구</summary>

STP는 링크가 살아 있는지만 보고 VLAN 목록은 보지 않는다. `up1`은 업이고 정상으로 보이므로 `peer`를 열지 않는다. 그래서 트렁크 양쪽의 VLAN 목록은 사람이 맞춰야 한다.

**[EC2-B]**

```bash
n tor2 bridge vlan add dev up1 vid 20  # up1에서 VLAN 20을 태그가 붙은 채로 통과시킨다
n srv3 ping -c2 -W1 10.10.20.1         # srv3에서 VLAN 20 게이트웨이까지 ping을 2번 보낸다
```

</details>

### 미션 4. 루트를 EC2-B로 옮긴다

**[EC2-B]**

```bash
n tor2 ip link set br0 type bridge priority 0  # tor2의 우선순위를 가장 작게 바꿔 루트로 만든다
sleep 10                                       # 10초 기다린다
```

**[EC2-A]**

```bash
n tor1 bridge link show                          # tor1의 포트별 STP 상태를 본다
n srv1 ping -c3 10.10.10.1                       # srv1에서 VLAN 10 게이트웨이까지 ping을 3번 보낸다
n tor1 bridge fdb show | grep 02:00:00:00:00:10  # 게이트웨이 MAC이 tor1의 어느 포트에 있는지 본다
```

**질문** srv1과 게이트웨이는 같은 EC2-A에 있다. 패킷은 어디를 지나는가?

<details><summary>답과 복구</summary>

tor2가 루트가 되면서 core–tor1 직결 링크가 막힌다(tor1의 `up1`이 `blocking`). 게이트웨이 MAC이 `dev peer`에서 학습되므로 패킷은 `srv1 → tor1 → tor2(EC2-B) → core`로 두 EC2 사이를 왕복한다. ping은 성공하지만 길이 돌아가고 느려진다. 루트의 위치를 우선순위로 정해 두는 이유다.

**[EC2-B]**

```bash
n tor2 ip link set br0 type bridge priority 12288  # tor2의 우선순위를 원래 값으로 되돌린다
sleep 10                                           # 10초 기다린다
n tor2 bridge link show | grep blocking            # tor2에서 STP가 막은 포트만 본다
```

</details>

### 정리하며 답하기

구조를 익혔는지 확인하는 질문이다. 명령을 보지 않고 말로 답해 본다.

1. 그림의 케이블 7가닥 중 VXLAN은 어느 것이고, 왜 그것만 VXLAN인가?
2. srv1에서 srv3까지 지나는 장비를 순서대로 말한다. 태그는 어디서 붙고 어디서 바뀌는가?
3. 두 가닥인 LACP는 막히지 않는데 예비 경로는 왜 막히는가?

<details><summary>답</summary>

1. core–tor2와 tor1–tor2. 두 EC2에 걸쳐 있어 veth로는 이을 수 없다.
2. srv1 → tor1 → core → tor2 → srv3. tor1이 태그 10을 붙이고, core가 라우팅하면서 태그 20으로 바뀌고, tor2가 태그를 떼어 srv3에 준다.
3. LACP는 두 가닥을 포트 하나로 묶어 고리가 생기지 않는다. 예비 경로는 별도의 포트라 고리가 생긴다.

</details>

---

## 삭제

**[양쪽]**

```bash
sudo bash split-rack.sh down  # 이 EC2의 rack- 장비를 모두 지운다
ip netns list                 # 이 EC2에 있는 장비 목록을 본다
```

네임스페이스를 지우면 그 안의 스위치와 케이블도 함께 사라진다. `rack-`으로 시작하는 이름이 보이지 않으면 끝난 것이다. EC2 자체는 지워지지 않으므로 더 쓰지 않으면 콘솔에서 종료한다. 재부팅해도 랙은 사라지며, `split-rack.sh a` 또는 `b`로 다시 만들 수 있다.

## 문제가 생기면

| 증상 | 확인할 것 |
| --- | --- |
| `sh: Bad substitution` | 지금 셸이 `sh`다. `bash`를 실행하고 `source ~/rack.env`를 실행한다. 1단계에서 났다면 만들다 만 장비를 `sudo ip netns del rack-core`(EC2-B는 `rack-tor2`)로 지우고 다시 한다 |
| `n: command not found` | 새 터미널이나 새 bash에서 `source ~/rack.env`를 실행하지 않았다 |
| 7·8단계에서 `A VXLAN device with the specified VNI already exists` | 같은 케이블을 이미 만들었다. EC2-A의 7단계라면 `n core ip link del p2`로 지우고 그 상자를 처음부터 다시 실행한다. EC2-B의 7단계는 `n tor2 ip link del up1`, 8단계는 `n tor1 ip link del peer`(EC2-B는 `n tor2 ip link del peer`)다 |
| `File exists` | 이미 만든 장비나 케이블이다. 같은 단계를 두 번 실행했거나 기존 랩이 남아 있다 |
| `Cannot open network namespace` | 1단계를 하지 않았거나 EC2가 재부팅됐다 |
| 7단계에서 `Address already in use` | 기존 오버레이 랩이 UDP 4789를 쓰고 있다. 0단계의 삭제를 실행한다 |
| 작은 ping은 되는데 큰 전송이 멈춘다 | EC2 인터페이스의 MTU가 9001인지 확인한다. 랩은 8900을 쓴다 |
| 어디서 틀렸는지 모르겠다 | `split-rack.sh a` 또는 `b`에 마지막으로 성공한 단계 번호를 붙여 다시 만든다 |

## 기존 랩과의 관계

장비 이름, VLAN, IP는 기존 랙 랩과 같지만 도구는 다르다. 이 랩에서는 `rack-lab.sh`의 `check`, `break`, `fix`를 쓰지 않는다. 기존 랩으로 돌아가려면 양쪽에서 `split-rack.sh down`을 실행한 뒤 `ec2-setup.sh`로 다시 설치한다.

## 검증 범위

| 항목 | 방법 | 결과 |
| --- | --- | --- |
| 0~9단계와 삭제의 명령(주석 포함) | Ubuntu 24.04 커널(6.8) 가상머신 두 대에서 이 문서의 **[EC2-A]**, **[EC2-B]**, **[양쪽]** 코드 상자를 순서대로 실행 | 예상 결과와 일치 |
| `split-rack.sh` | 같은 가상머신에서 `a`, `b`, 단계 지정, `check`, `down` 실행 | 양쪽 모두 정상 |
| 패키지 설치, `ec2-setup.sh remove` | 실행하지 않음 | 수업 전 확인 필요 |
| 실제 EC2와 보안 그룹 | 실행하지 않음 | **수업 전 리허설 필요** |
