# EC2 실습 워크북: 랙 스위치와 오버레이 트러블슈팅

슬라이드 「랙 스위치와 오버레이 트러블슈팅」의 개념을 이미 만들어진 EC2 두 대에서 직접 확인하는 실습이다. 각 Lab은 **정상 상태 관찰 → 장애 주입 → 진단 → 복구** 순서로 진행한다.

## 실습 구성

| Lab | 슬라이드 | 내용                           | 케이스         | 시간 |
| --- | -------- | ------------------------------ | -------------- | ---- |
| 0   | 2, 4     | 설치와 접속                    | -              | 20분 |
| 1   | 3, 4, 6  | 정상 상태 읽기, VLAN 태그 관찰 | -              | 20분 |
| 2   | 5        | 링크 상태와 손실               | R1, R2         | 15분 |
| 3   | 7        | VLAN이 어긋난 세 위치          | R3, R4, R5     | 30분 |
| 4   | 8        | LACP                           | R6             | 15분 |
| 5   | 9, 10    | STP 루프와 루트                | R7, R8         | 20분 |
| 6   | 11       | 게이트웨이                     | R10, R11       | 15분 |
| 7   | 12       | VXLAN 패킷 해부                | -              | 10분 |
| 8   | 13, 14   | 패킷이 사라지는 위치           | O5, O1         | 20분 |
| 9   | 15       | MTU와 ICMP                     | R9, O2         | 20분 |
| 10  | 16       | 보안 그룹, 소스/대상 확인      | O8, O9         | 25분 |
| 11  | 17       | 랙과 같은 원리의 EC2 장애      | O4, O6, O7, O3 | 20분 |
| 12  | 18, 19   | 블라인드 미션과 삭제           | quiz           | 20분 |

랩시간 : 약 4시간 10분

**표기**

- `[host-a]`, `[host-b]`: EC2 셸의 `/opt/lab`에서 실행한다.
- `$DEV`, `$PEER`, `$MTU`: 새 터미널마다 `source lab.env`를 실행하면 채워진다.
- `T1`, `T2`: 터미널(세션) 두 개를 나란히 열고 T1부터 실행한다.
- 출력 예시의 호스트 주소는 host-a가 10.10.1.10, host-b가 10.10.1.20이다. 실제로는 각자의 사설 IP가 나온다.
- 출력의 `<-` 뒤는 설명이며 실제로는 나오지 않는다. 시간, 링크 번호, 임의 포트는 매번 다르다.

## Lab 0. 설치와 접속

### 준비물

이미 만들어진 EC2 두 대를 host-a, host-b로 쓴다. 필요한 파일은 `ec2-setup.sh` 하나이며, 랙·오버레이 랩 스크립트가 그 안에 들어 있다. CloudFormation, AWS CLI, IAM 역할은 필요 없다.

| 조건              | 필요한 값                          | 이유                                 |
| ----------------- | ---------------------------------- | ------------------------------------ |
| 운영체제          | Ubuntu 24.04 (x86_64)              | 이 버전에서 검증함                   |
| 크기              | 2 vCPU, 4 GiB 정도 (예: t3.medium) | 실습 부하가 작음                     |
| 위치              | 두 대가 같은 서브넷                | O5, O9의 결과가 서브넷에 따라 달라짐 |
| 인바운드 ICMP     | 상대 호스트에서 허용               | 언더레이 확인                        |
| 인바운드 UDP 4789 | 상대 호스트에서 허용               | VXLAN 터널                           |
| 아웃바운드        | 인터넷 또는 apt 저장소             | 패키지 설치                          |

EC2가 한 대뿐이면 `sudo bash ec2-setup.sh rack`으로 랙 랩만 설치하고, Lab 1~6과 Lab 9의 R9를 진행한다.

### 1. 보안 그룹 확인

콘솔의 EC2 > 인스턴스 > 보안 탭에서 두 EC2의 보안 그룹을 연다. 아래 두 규칙이 없으면 추가한다. 소스에는 두 EC2가 함께 쓰는 보안 그룹 자신을 지정한다. 권한이 없으면 관리자에게 이 표를 전달한다.

| 유형             | 프로토콜 | 포트 | 소스           |
| ---------------- | -------- | ---- | -------------- |
| 모든 ICMP - IPv4 | ICMP     | 전체 | 같은 보안 그룹 |
| 사용자 지정 UDP  | UDP      | 4789 | 같은 보안 그룹 |

두 EC2의 보안 그룹이 서로 다르면 각 그룹의 소스에 상대 그룹을 지정한다. **UDP 4789를 0.0.0.0/0으로 열지 않는다.**

### 2. 파일 올리기

두 EC2 모두에 `ec2-setup.sh`를 올린다. SSH로 접속한다면 내 PC에서 실행한다.

```bash
scp -i 키파일.pem ec2-setup.sh ubuntu@<EC2 주소>:~
```

```bash
sudo git clone https://github.com/moonjukhim/aws-dc.git
```

파일을 보낼 수 없는 환경(EC2 Instance Connect, Session Manager)에서는 붙여 넣는다.

```bash
#cd ~
# cat > ec2-setup.sh
# 파일 내용 전체를 붙여 넣고, 줄이 바뀐 상태에서 Ctrl+D를 누른다
cd aws-dc/02.IaC
bash -n ec2-setup.sh && echo 정상
```

### 3. 설치

각 EC2의 사설 IP를 확인하고, **상대방의 사설 IP**를 넣어 실행한다.

```bash
hostname -I                                  # 이 EC2의 사설 IP (첫 번째 값)
bash ec2-setup.sh precheck <상대 사설 IP>    # 아무것도 바꾸지 않고 점검만
```

```bash
sudo bash ec2-setup.sh a <host-b 사설 IP> # [host-a]
sudo bash ec2-setup.sh b <host-a 사설 IP> # [host-b]
```

가상 스위치 실습에서 만든 br-int나 vm1, vm2가 남아 있으면 설치를 멈춘다. 지워도 되면 명령 끝에 `--force`를 붙인다.

### 4. 정상 확인

**새 터미널을 열 때마다** 아래 두 줄을 먼저 실행한다. 워크북의 `$DEV`(인터페이스), `$PEER`(상대 IP), `$MTU`(원래 MTU)가 이 EC2에 맞게 채워진다.

```bash
cd /opt/lab
. ./lab.env
```

두 호스트의 설치가 모두 끝난 뒤 점검한다.

```bash
# [host-a]
sudo ./rack-lab.sh check
sudo ./overlay-lab.sh check

# [host-b]
sudo ./overlay-lab.sh check
```

세 점검이 모두 `결과: 모두 정상`이면 시작할 수 있다. 언더레이는 성공하는데 상대 호스트와의 오버레이만 실패하면 보안 그룹의 UDP 4789를 다시 확인한다.

> **확인** 슬라이드 2의 주황색 구간(tor1, core, tor2)은 실제 host-a와 host-b 사이에 있지 않다. host-a 안에 따로 재현한 것이다. 두 EC2 사이의 실제 경로는 AWS가 운영한다.

## Lab 1. 정상 상태 읽기

장애를 찾으려면 정상일 때의 출력을 먼저 알아야 한다. 아래 결과를 기록해 두고 이후 Lab에서 비교한다.

### 1. 랙의 정상 상태

```bash
# [host-a] 에서
sudo ./rack-lab.sh sh tor2 ip -br link                 # 포트 상태
sudo ./rack-lab.sh sh tor2 bridge vlan show            # 포트별 VLAN
sudo ./rack-lab.sh sh tor2 bridge link show            # STP 포트 상태
sudo ./rack-lab.sh sh srv1 cat /proc/net/bonding/bond0 # LACP
```

| 기록할 것              | 정상 값                 | 내 결과 |
| ---------------------- | ----------------------- | ------- |
| tor2 up1의 VLAN        | 10, 20                  |         |
| tor2 p3의 VLAN         | 10 PVID Egress Untagged |         |
| STP가 차단한 포트      | tor2 peer               |         |
| srv1의 Number of ports | 2                       |         |

### 2. 태그가 붙는 곳 찾기

같은 ping을 액세스 포트와 트렁크에서 각각 캡처한다.

```bash
# [host-a T1]
sudo ./rack-lab.sh sh srv2 ping 10.10.10.1
# [host-a T2]
cd /opt/lab
sudo ./rack-lab.sh sh tor2 tcpdump -nne -i p3 -c2 icmp 2>&1 | cat
sudo ./rack-lab.sh sh tor2 tcpdump -nne -i up1 -c2 icmp 2>&1 | cat
```

```text
p3 : ethertype IPv4 (0x0800), length 98: 10.10.10.12 > 10.10.10.1: ICMP echo request
up1: ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.10.10.12 > ...
```

**질문** 같은 패킷인데 길이가 98에서 102로 늘었다. 4바이트는 무엇인가?

<details><summary>답</summary>

tor2가 트렁크로 내보내며 붙인 802.1Q VLAN 태그다. srv2에서는 이 태그를 볼 수 없으므로 VLAN 오류는 스위치에서 확인해야 한다.

</details>

## Lab 2. 링크 상태와 손실

### R1. 양쪽 끝에서 읽기

```bash
# [host-a]
sudo ./rack-lab.sh break 1  # ip link set p3 down    # tor2에서 실행
sudo ./rack-lab.sh sh srv2 ip -br link show eth0
sudo ./rack-lab.sh sh tor2 ip -br link show p3
```

```text
srv2: eth0  DOWN  <NO-CARRIER,BROADCAST,MULTICAST,UP>
tor2: p3    DOWN  <BROADCAST,MULTICAST>                  <- UP 표시가 없다
```

**질문** 케이블이 빠진 것인가, 누군가 포트를 내린 것인가?

<details><summary>답과 복구</summary>

tor2의 p3에 `UP`이 없으므로 관리자가 포트를 내린 것이다. 케이블 문제라면 양쪽 모두 `NO-CARRIER`가 나온다. 이 랩은 가상 케이블이라 케이블이 빠진 상태는 재현하지 못한다.

```bash
sudo ./rack-lab.sh sh tor2 ip link set p3 up
sudo ./rack-lab.sh check
```

</details>

### R2. 업인데 손실

```bash
# [host-a]
sudo ./rack-lab.sh break 2  # tc qdisc add dev up1 root netem loss 30%
sudo ./rack-lab.sh sh srv2 ping -c3 10.10.10.1
sudo ./rack-lab.sh sh srv2 ping -q -c100 -i0.02 10.10.10.1
```

3개짜리 ping을 다섯 번 반복해 모두 성공한 횟수를 세고, 100개짜리 결과와 비교한다.

<details><summary>답과 복구</summary>

이 랩의 손실률은 30%다. 3개가 모두 성공할 확률이 약 34%(0.7의 세제곱)이므로 짧은 ping만으로는 정상으로 오해하기 쉽다. 손실을 흉내 낸 설정은 `sudo ./rack-lab.sh sh tor2 tc -s qdisc show dev up1`에서 보인다. 실제 장비라면 에러 카운터와 광량을 확인할 차례다.

```bash
sudo ./rack-lab.sh sh tor2 tc qdisc del dev up1 root
```

</details>

## Lab 3. VLAN이 어긋난 세 위치

세 장애를 차례로 넣고 표를 채운다. **명령을 보기 전에 `check`의 실패 항목만으로 위치를 예상해 본다.**

```bash
# [host-a]
sudo ./rack-lab.sh break 3      # 다음은 4, 5
sudo ./rack-lab.sh check
sudo ./rack-lab.sh sh tor2 bridge vlan show
sudo ./rack-lab.sh sh core bridge vlan show
```

| 케이스 | srv2 → 10.10.10.1 | srv3 → 10.10.20.1 | tor2에서 어긋난 포트와 값 |
| ------ | ----------------- | ----------------- | ------------------------- |
| R3     |                   |                   |                           |
| R4     |                   |                   |                           |
| R5     |                   |                   |                           |

### R5를 캡처로 확인하기

R5는 허용 목록만 보면 양쪽 모두 10, 20이라 정상처럼 보인다. 받는 쪽에서 태그까지 본다.

```bash
# [host-a T1]
sudo ./rack-lab.sh sh srv2 ping 10.10.10.1
# [host-a T2]
sudo ./rack-lab.sh sh core tcpdump -nne -i p2 arp
```

```text
02:00:00:00:00:12 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.10.10.1
```

T1을 `srv3 ping 10.10.20.1`로 바꾸면 `802.1Q ... vlan 20`이 보인다. ARP가 이미 해결되어 아무것도 안 나오면 `sudo ./rack-lab.sh sh srv3 ip neigh flush dev eth0`를 실행한다.

<details><summary>답과 복구</summary>

| 케이스 | srv2 | srv3 | 어긋난 곳                            |
| ------ | ---- | ---- | ------------------------------------ |
| R3     | 실패 | 성공 | p3이 VLAN 20                         |
| R4     | 성공 | 실패 | up1에 VLAN 20이 없음                 |
| R5     | 실패 | 성공 | up1의 VLAN 10이 PVID Egress Untagged |

```bash
# R3
sudo ./rack-lab.sh sh tor2 bridge vlan del dev p3 vid 20

sudo ./rack-lab.sh sh tor2 bridge vlan add dev p3 vid 10 pvid untagged

# R4
sudo ./rack-lab.sh sh tor2 bridge vlan add dev up1 vid 20

# R5
sudo ./rack-lab.sh sh tor2 bridge vlan del dev up1 vid 10

sudo ./rack-lab.sh sh tor2 bridge vlan add dev up1 vid 10

##
## sudo ./rack-lab.sh fix
```

</details>

## Lab 4. LACP

```bash
# [host-a]
sudo ./rack-lab.sh break 6             # tor1의 po1을 LACP에서 정적 방식(balance-xor)으로 바꿈. srv1은 LACP 그대로
sudo ./rack-lab.sh sh tor1 ip -br link # tor1의 포트가 켜져 있는지 확인(sudo ip netns exec rack-tor1 ip -br link)
sudo ./rack-lab.sh sh srv1 grep -E "Number of ports|Partner Mac" /proc/net/bonding/bond0 # srv1에서 본 묶음 상태 확인
sudo ./rack-lab.sh sh tor1 grep "Bonding Mode" /proc/net/bonding/po1                     # tor1이 어떤 방식으로 묶고 있는지 확인
```

```text
        Number of ports: 1
        Partner Mac Address: 00:00:00:00:00:00
Bonding Mode: load balancing (xor)
```

**질문** 포트가 모두 업인데 왜 통신이 실패하는가? 어느 쪽 설정을 고쳐야 하는가?

<details><summary>답과 복구</summary>

srv1은 LACP인데 tor1은 정적 LAG다. srv1은 회선 하나만 활성으로 쓰지만 tor1은 두 회선으로 나눠 보내므로, 비활성 회선으로 간 프레임이 버려진다. 해시 결과에 따라 실패하는 항목이 매번 다를 수 있다. tor1을 802.3ad로 다시 만든다. 명령이 길므로 `fix`로 정답을 보고 한 줄씩 의미를 확인한다.

```bash
sudo ./rack-lab.sh fix
```

</details>

## Lab 5. STP 루프와 루트

### R7. 루프

> 스위치 사이의 속도를 500kbit/s로 제한해 두었지만 CPU 사용량이 늘 수 있다. 관찰이 끝나면 **바로 복구한다.** t3 인스턴스는 CPU 크레딧을 쓰므로 오래 켜 두지 않는다.

```bash
[host-a]
sudo ./rack-lab.sh break 7
for i in 1 2 3; do sudo ./rack-lab.sh sh tor1 cat /sys/class/net/up1/statistics/rx_packets; sleep 1; done # 1초에 약 1,522개씩 증가
for i in 1 2 3 4 5; do sudo ./rack-lab.sh sh tor1 bridge fdb show | grep 02:00:00:00:00:12; done
sudo ./rack-lab.sh sh tor1 bridge link show
```

| 루프의 신호                              | 확인한 값 |
| ---------------------------------------- | --------- |
| 1초 동안 늘어난 패킷 수                  |           |
| srv2의 MAC이 학습된 포트 (dev 뒤의 이름) |           |
| blocking 상태인 포트 수                  |           |

실제 상황처럼 **먼저 예비 링크를 내리고** 카운터가 멈추는지 본다.

```bash
sudo ./rack-lab.sh sh tor1 ip link set peer down
```

<details><summary>답과 복구</summary>

카운터가 계속 치솟고, 같은 MAC이 up1과 peer를 오가며, blocking 포트가 없다. 링크를 내리면 고리가 끊어져 폭풍이 멈춘다. 근본 조치는 STP를 다시 켜는 것이다. `fix`가 STP를 켜고 속도 제한도 푼다. 직접 내린 링크는 직접 올린다.

```bash
sudo ./rack-lab.sh fix
sudo ./rack-lab.sh sh tor1 ip link set peer up
sleep 10; sudo ./rack-lab.sh check
```

</details>

### R8. 잘못된 루트

```bash
[host-a]
sudo ./rack-lab.sh break 8
sudo ./rack-lab.sh sh srv1 ping -c3 10.10.10.1
sudo ./rack-lab.sh sh tor1 bridge link show
sudo ./rack-lab.sh sh tor1 bridge fdb show | grep 02:00:00:00:00:10
```

**질문** ping은 성공한다. 그렇다면 무엇이 문제인가?

<details><summary>답과 복구</summary>

게이트웨이 MAC이 `dev up1`이 아니라 `dev peer`에서 학습된다. core로 가는 직결 링크가 막혀 트래픽이 tor2를 돌아간다. tor2의 우선순위가 0이 되어 루트가 됐기 때문이다.

```bash
sudo ./rack-lab.sh sh tor2 ip link set br0 type bridge priority 12288
```

</details>

## Lab 6. 게이트웨이

### R10. 꺼진 게이트웨이

```bash
[host-a]
sudo ./rack-lab.sh break 10
sudo ./rack-lab.sh sh srv1 ping -c2 10.10.20.13
sudo ./rack-lab.sh sh core ip -br addr
```

```text
From 10.10.10.1 icmp_seq=1 Destination Net Unreachable
vlan20@br0       DOWN           10.10.20.1/24
```

### R11. 둘이 된 게이트웨이

```bash
[host-a]
sudo ./rack-lab.sh break 11
sudo ./rack-lab.sh sh srv1 ping -c2 10.10.10.1
sudo ./rack-lab.sh sh srv1 arping -b -c3 -I bond0 10.10.10.1
sudo ./rack-lab.sh sh tor2 bridge fdb show | grep 02:00:00:00:00:12
```

**질문** R11에서 게이트웨이 ping은 성공한다. 누가 응답했고, 그 장비는 어느 포트에 있는가?

<details><summary>답과 복구</summary>

`arping`에 MAC이 두 개 나온다. `...:10`이 진짜 게이트웨이고 `...:12`가 srv2다. MAC 테이블을 따라가면 tor2의 p3에 연결되어 있다.

```bash
# R10
sudo ./rack-lab.sh sh core ip link set vlan20 up
# R11
sudo ./rack-lab.sh sh srv2 ip addr del 10.10.10.1/32 dev eth0
sudo ./rack-lab.sh sh srv1 ip neigh flush dev bond0
```

</details>

## Lab 7. VXLAN 패킷 해부

여기부터 두 EC2를 함께 쓴다.

```bash
# [host-a] 
sudo ./overlay-lab.sh sh vm1 ping 172.16.0.21
# [host-b] 
sudo tcpdump -nnv -i $DEV -c2 udp port 4789
```

```text
IP (... proto UDP (17), length 134)
    10.10.1.10.55930 > 10.10.1.20.4789: VXLAN, flags [I] (0x08), vni 5000
IP (... proto ICMP (1), length 84)
    172.16.0.11 > 172.16.0.21: ICMP echo request, id 644, seq 1, length 64
```

| 찾을 것                     | 값  |
| --------------------------- | --- |
| 바깥 출발지 → 목적지        |     |
| 안쪽 출발지 → 목적지        |     |
| VNI                         |     |
| 바깥 IP 길이 − 안쪽 IP 길이 |     |

<details><summary>답</summary>

134 − 84 = 50바이트다. 바깥 IP 20 + UDP 8 + VXLAN 8 + 안쪽 이더넷 14로 이뤄진다. 슬라이드 12의 괄호와 같은 값이다.

</details>

```text
$ sudo tcpdump -nnv -i $DEV -c2 udp port 4789
tcpdump: listening on ens5, link-type EN10MB (Ethernet), snapshot length 262144 bytes
07:29:03.803343 IP (tos 0x0, ttl 64, id 5381, offset 0, flags [DF], proto UDP (17), length 134)
    10.0.6.106.44582 > 10.0.15.141.4789: VXLAN, flags [I] (0x08), vni 5000
IP (tos 0x0, ttl 64, id 21079, offset 0, flags [DF], proto ICMP (1), length 84)
    172.16.0.11 > 172.16.0.21: ICMP echo request, id 4045, seq 373, length 64
07:29:03.803390 IP (tos 0x0, ttl 64, id 12707, offset 0, flags [DF], proto UDP (17), length 134)
    10.0.15.141.46702 > 10.0.6.106.4789: VXLAN, flags [I] (0x08), vni 5000
IP (tos 0x0, ttl 64, id 21334, offset 0, flags [none], proto ICMP (1), length 84)
    172.16.0.21 > 172.16.0.11: ICMP echo reply, id 4045, seq 373, length 64
2 packets captured
2 packets received by filter
0 packets dropped by kernel


바깥 출발지 → 목적지	10.0.6.106 → 10.0.15.141
안쪽 출발지 → 목적지	172.16.0.11 → 172.16.0.21
VNI                  5000
바깥 IP 길이 − 안쪽 IP 길이	134 − 84 = 50바이트
```


## Lab 8. 패킷이 사라지는 위치

두 장애는 VM에서 보면 똑같이 응답이 없다. **양쪽 호스트에서 같은 명령으로 캡처해** 구분한다.

```bash
# [host-a T1] 
sudo ./overlay-lab.sh break 5         # 다음은 break 1
sudo ./overlay-lab.sh sh vm1 ping 172.16.0.21
# [host-a T2] 
sudo tcpdump -nn -i $DEV arp or udp port 4789

# [host-b]    
sudo tcpdump -nn -i $DEV arp or udp port 4789
```

O1에서는 `[host-b]`의 다른 세션에서도 `sudo ./overlay-lab.sh sh vm1 ping 172.16.0.11`을 실행해 양방향의 VNI를 비교한다.

| 케이스 | host-a에서 보인 것 | host-b에 도착한 것 | 결론 |
| ------ | ------------------ | ------------------ | ---- |
| O5     |                    |                    |      |
| O1     |                    |                    |      |

<details><summary>답과 복구</summary>

| 케이스 | host-a                                 | host-b                       | 결론                  |
| ------ | -------------------------------------- | ---------------------------- | --------------------- |
| O5     | 서브넷의 `.250` 주소를 찾는 ARP만 반복 | host-a가 보낸 VXLAN 없음     | remote_ip가 없는 주소 |
| O1     | VXLAN이 `vni 5001`로 나감              | `vni 5001`이 도착하지만 폐기 | 양쪽 VNI가 다름       |

```bash
[host-a]
sudo ovs-vsctl get interface vx0 options
sudo ovs-vsctl set interface vx0 options:remote_ip=$PEER    # O5
sudo ovs-vsctl set interface vx0 options:key=5000                # O1
```

</details>

## Lab 9. MTU와 ICMP

### R9. 스위치는 알려주지 않는다

```bash
[host-a]
sudo ./rack-lab.sh break 9
sudo ./rack-lab.sh sh srv1 ping -c2 -W1 -M do -s 1472 10.10.10.12     # 성공
sudo ./rack-lab.sh sh srv1 ping -c2 -W1 -M do -s 8972 10.10.10.12     # 실패, 오류 메시지 없음
sudo ./rack-lab.sh fix
```

### 오버레이 A. ICMP가 전달될 때

```bash
[host-a]
sudo ip link set $DEV mtu 1500
sudo ./overlay-lab.sh sh vm1 ping -c2 -W1 -M do -s 1472 172.16.0.21
sudo ./overlay-lab.sh sh vm1 ip route get 172.16.0.21
sudo ./overlay-lab.sh sh vm1 iperf3 -c 172.16.0.21 -t 3
sudo ip link set $DEV mtu $MTU
```

```text
From 172.16.0.21 icmp_seq=1 Frag needed and DF set (mtu = 1450)
    cache expires 597sec mtu 1450
[  5]   0.00-3.11   sec   128 MBytes   344 Mbits/sec   receiver     <- 멈추지 않는다
```

### 오버레이 B. ICMP가 차단될 때 (O2)

```bash
[host-a]
sudo ./overlay-lab.sh break 2
sudo ./overlay-lab.sh sh vm1 ping -c2 -W1 -M do -s 1422 172.16.0.21   # 성공
sudo ./overlay-lab.sh sh vm1 ping -c2 -W1 -M do -s 1423 172.16.0.21   # 실패
sudo ./overlay-lab.sh sh vm1 timeout 10 iperf3 -c 172.16.0.21 -t 3    # 0.00 Bytes
```

ping 결과가 다르면 A에서 배운 경로 MTU가 남은 것이다. `sudo ./overlay-lab.sh sh vm1 ip route flush cache`를 실행하고 다시 한다.

**질문** A와 B는 MTU가 같은데 왜 결과가 다른가? 1422는 어떻게 나온 숫자인가?

<details><summary>답과 복구</summary>

A에서는 “1450으로 줄이라”는 ICMP를 받은 TCP가 크기를 줄였다. B에서는 플로우 규칙이 ICMP type 3을 버려 vm1이 이유를 모른 채 큰 패킷을 계속 보냈다. 1422에 ICMP 헤더 8과 IP 헤더 20을 더하면 1450이다.

```bash
sudo ovs-ofctl dump-flows br-int
sudo ip link set $DEV mtu $MTU
sudo ovs-ofctl --strict del-flows br-int "priority=250,icmp,icmp_type=3"
```

</details>

## Lab 10. VPC의 두 가지 검사

이 Lab은 콘솔에서 AWS 설정을 바꾼다. 보안 그룹과 인스턴스 속성을 바꿀 권한이 없으면 강사가 시연한다. **예상 결과는 AWS와 Calico 문서를 근거로 한 것이므로 수업 전에 한 번 리허설한다.**

> 다른 사람과 함께 쓰는 보안 그룹이면 규칙을 지우기 전에 확인한다. 같은 그룹을 쓰는 모든 EC2가 영향을 받는다.

### O8. 보안 그룹

1. 두 호스트의 ping과 iperf3를 모두 멈춘다.
2. 콘솔의 EC2 > 보안 그룹 > 인바운드 규칙 편집에서 **UDP 4789 규칙만** 삭제한다. 규칙 내용을 먼저 적어 둔다.
3. 추적 중인 흐름이 만료되도록 3분 넘게 기다린다.
4. 양쪽에서 캡처하며 통신을 시도한다.

```bash
[host-a T1]   sudo ./overlay-lab.sh sh vm1 ping 172.16.0.21
[host-a T2]   sudo tcpdump -nn -i $DEV udp port 4789
[host-b]      sudo tcpdump -nn -i $DEV udp port 4789
[host-a]      ping -c2 $PEER
```

**질문** Lab 8의 O1과 증상이 같다. host-b의 캡처에서 무엇이 다른가?

<details><summary>답과 복구</summary>

예상 결과는 host-a에서는 패킷이 나가지만 host-b에는 아무것도 도착하지 않는 것이다. 보안 그룹은 패킷이 인스턴스에 닿기 전에 적용된다. 언더레이 ping은 ICMP 규칙이 남아 있어 성공한다. O1에서는 host-b에 패킷이 도착했다.

콘솔에서 삭제한 UDP 4789 규칙을 다시 추가하고 `sudo ./overlay-lab.sh check`로 확인한다.

</details>

**추가 실험** 기다리지 않으면 어떻게 될까? ping을 계속 보내면서 규칙을 지우고 언제 끊기는지 관찰한다. 끝나면 규칙을 다시 추가한다.

### O9. 소스/대상 확인

host-b에 ENI의 IP가 아닌 주소를 붙이고, host-a에 그 주소로 가는 경로를 만든다.

```bash
[host-b]     sudo ip addr add 192.168.50.2/32 dev lo
[host-a]     sudo ip route add 192.168.50.2/32 via $PEER
[host-b]     sudo tcpdump -nn -i $DEV host 192.168.50.2
[host-a]     ping -c3 -W1 192.168.50.2
[host-a]     ip route get 192.168.50.2
```

**질문** 리눅스 설정은 양쪽 모두 맞다. 누가 패킷을 버리는가? VXLAN은 왜 이 검사에 걸리지 않았는가?

<details><summary>답과 복구</summary>

192.168.50.2는 host-b ENI의 주소가 아니므로 VPC가 버린다. VXLAN은 바깥 목적지가 ENI의 주소라서 통과한다. Calico 문서에 따르면 같은 서브넷에서는 이 확인만 끄면 되고 VPC 라우팅 항목은 필요 없다.

1. 콘솔에서 host-b를 선택하고 작업 > 네트워킹 > 소스/대상 확인 변경에서 **중지**를 선택해 저장한다. 영어 콘솔에서는 Actions > Networking > Change source/destination check > Stop이다.
2. host-a에서 `ping -c3 192.168.50.2`로 결과를 확인한다.
3. 같은 메뉴에서 중지를 해제해 원래대로 되돌린다.
4. 추가한 주소와 경로를 지운다.

```bash
[host-a] sudo ip route del 192.168.50.2/32
[host-b] sudo ip addr del 192.168.50.2/32 dev lo
```

</details>

## Lab 11. 랙과 같은 원리의 EC2 장애

랙에서 푼 장애의 짝을 찾는다. `break`는 정답 이름을 함께 보여주므로, 신고 내용과 `check`만 보고 싶으면 `sudo ./overlay-lab.sh break 4 | tail -1`처럼 실행한다.

| 케이스 | 짝이 되는 랙 장애 | 확인 명령                                                      | 근거가 된 출력 |
| ------ | ----------------- | -------------------------------------------------------------- | -------------- |
| O4     |                   | `sudo ovs-ofctl show br-int`                                   |                |
| O6     |                   | `sudo ovs-vsctl show`                                          |                |
| O7     |                   | `sudo ./overlay-lab.sh sh vm1 arping -b -c3 -I v1 172.16.0.21` |                |
| O3     | 없음 (정책)       | `sudo ovs-ofctl dump-flows br-int`                             |                |

<details><summary>답</summary>

| 케이스 | 짝  | 근거                                                       | 복구                                                                      |
| ------ | --- | ---------------------------------------------------------- | ------------------------------------------------------------------------- |
| O4     | R1  | v2-br이 `PORT_DOWN`, `LINK_DOWN`                           | `sudo ip link set v2-br up`                                               |
| O6     | R3  | v1-br에만 `tag: 20`                                        | `sudo ovs-vsctl clear port v1-br tag`                                     |
| O7     | R11 | 응답 MAC이 `02:00:00:00:01:02`와 `02:00:00:00:02:01` 두 개 | `sudo ./overlay-lab.sh sh vm2 ip addr del 172.16.0.21/32 dev v2`          |
| O3     | -   | `tcp,tp_dst=5201 actions=drop`의 `n_packets`가 증가        | `sudo ovs-ofctl --strict del-flows br-int "priority=200,tcp,tp_dst=5201"` |

</details>

## Lab 12. 블라인드 미션과 삭제

2인 1조로 한 명이 `quiz`를 실행하고, 다른 한 명은 신고 내용만 보고 찾는다. 슬라이드 18의 증상표를 참고한다.

```bash
[host-a] sudo ./rack-lab.sh quiz
[host-a] sudo ./overlay-lab.sh quiz
```

| 기록                  | 1라운드 (랙) | 2라운드 (오버레이) |
| --------------------- | ------------ | ------------------ |
| 증상과 범위           |              |                    |
| 정상으로 확인한 계층  |              |                    |
| 원인과 근거가 된 출력 |              |                    |
| 조치와 재발 방지      |              |                    |

### 삭제

```bash
[host-a] cd ~ && sudo bash ec2-setup.sh remove
[host-b] cd ~ && sudo bash ec2-setup.sh remove
```

EC2 자체는 지워지지 않는다. 아래를 확인하고, 더 쓰지 않는 EC2는 콘솔에서 종료한다. 중지만 하면 디스크 요금이 계속 발생한다.

- [ ] 보안 그룹에 UDP 4789 규칙이 원래대로 있다
- [ ] host-b의 소스/대상 확인이 켜져 있다

## 문제가 생기면

| 증상                              | 확인할 것                                                 |
| --------------------------------- | --------------------------------------------------------- |
| `상대 호스트 ping 실패`           | 보안 그룹의 ICMP 인바운드, 상대 IP가 **사설** IP인지      |
| 언더레이는 되는데 오버레이만 실패 | 보안 그룹의 UDP 4789 인바운드, 상대 호스트에도 설치했는지 |
| `커널 모듈 없음`                  | 출력에 나온 `apt install` 명령 실행 후 다시 설치          |
| `패키지 설치 실패`                | EC2의 인터넷 연결, NAT 게이트웨이, 아웃바운드 규칙        |
| `파일이 손상됐습니다`             | 붙여 넣는 중 일부가 빠짐. 파일을 다시 복사                |
| `Cannot find device ""` 같은 오류 | 새 터미널에서 `source lab.env`를 실행하지 않음            |
| `랩이 없습니다`                   | EC2가 재시작됨. 설치 명령을 다시 실행                     |
| 무엇을 바꿨는지 모르겠음          | 설치 명령을 다시 실행하면 랩이 초기화됨                   |

설치를 다시 해도 보안 그룹과 소스/대상 확인은 바뀌지 않으므로 콘솔에서 직접 확인한다.

## 검증 범위

| 항목              | 확인한 방법                                                         | 결과                                  |
| ----------------- | ------------------------------------------------------------------- | ------------------------------------- |
| R1~R11, O1~O7     | Ubuntu 24.04의 EC2용 커널(7.0.0-1021-aws)을 띄운 가상머신           | 장애 재현과 복구 확인                 |
| `ec2-setup.sh`    | 같은 가상머신 두 대. 슬라이드와 다른 IP 대역과 인터페이스 이름 사용 | 설치, 재설치, 삭제, 랙 단독 설치 확인 |
| 패키지 다운로드   | 패키지가 이미 설치된 상태에서 시험                                  | 새 EC2에서의 설치는 확인하지 않음     |
| O8, O9, 콘솔 메뉴 | 실행하지 않음                                                       | **수업 전 리허설 필요**               |

## 참고 자료

- [Security group connection tracking (AWS)](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/security-group-connection-tracking.html)
- [Work with NAT instances: Disable source/destination checks (AWS)](https://docs.aws.amazon.com/vpc/latest/userguide/work-with-nat-instances.html)
- [Amazon Web Services (Calico 문서)](https://docs.tigera.io/calico/latest/reference/public-cloud/aws)
