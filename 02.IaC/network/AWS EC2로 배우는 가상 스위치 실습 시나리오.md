# AWS EC2로 배우는 가상 스위치 실습 시나리오

## 교육 개요

이 실습에서는 EC2 인스턴스 두 대로 가상 스위치를 직접 만들어 봅니다. 4시간 동안 리눅스 브리지, VLAN, Open vSwitch, VXLAN 오버레이를 차례로 구성하고, 그 결과를 AWS VPC가 실제로 하는 일과 비교합니다. 리눅스 네트워크 네임스페이스를 VM 대신 써서 중첩 가상화 없이도 "한 서버 안의 여러 VM"을 재현합니다.

**사전 지식** · 리눅스 셸 기본 명령, IP 주소와 서브넷, EC2 인스턴스 시작과 SSH 접속

**학습 목표** (실습이 끝나면 할 수 있는 것)

1. veth, 브리지, 네임스페이스로 단일 호스트 안의 가상 스위치를 구성하고 동작을 설명한다
2. VLAN 태그로 같은 스위치 위의 네트워크를 격리하고, 격리가 깨지는 경우를 찾는다
3. Open vSwitch의 플로우 테이블을 읽고 규칙을 추가해 트래픽을 제어한다
4. 두 EC2 사이에 VXLAN 터널을 만들어 언더레이·오버레이 구조와 MTU 영향을 확인한다
5. 실습 결과를 근거로 VPC, ENI, 보안 그룹, 소스/대상 확인이 각각 어떤 계층의 일인지 설명한다

**시간 구성** (총 4시간, 각 Lab 끝에 5분 확인 질문)

| 시간      | 내용                                          | 방식        |
| --------- | --------------------------------------------- | ----------- |
| 0:00–0:20 | 도입: 슬라이드 복습, 아키텍처 설명, 접속 확인 | 강의        |
| 0:20–0:50 | Lab 1 리눅스 브리지                           | 실습        |
| 0:50–1:20 | Lab 2 VLAN 격리                               | 실습        |
| 1:20–1:30 | 휴식                                          |             |
| 1:30–2:15 | Lab 3 Open vSwitch와 플로우 테이블            | 실습        |
| 2:15–3:00 | Lab 4 두 EC2 사이 VXLAN 오버레이              | 실습        |
| 3:00–3:10 | 휴식                                          |             |
| 3:10–3:35 | Lab 5 AWS VPC와 연결해 이해하기               | 실습 + 토론 |
| 3:35–3:55 | 장애 주입 미션                                | 팀 실습     |
| 3:55–4:00 | 정리와 리소스 삭제                            |             |

## 실습 아키텍처

수강생마다 같은 서브넷의 EC2 두 대를 쓰고, 각 EC2 안에서 리눅스 네트워크 네임스페이스로 VM 두 개를 흉내 냅니다. Lab 1\~2는 host-a의 리눅스 브리지에서, Lab 3\~4는 두 호스트의 OVS 스위치 br-int에서 진행합니다.

**VPC 서브넷이 언더레이, VXLAN VNI 5000이 오버레이가 됩니다**

```mermaid
flowchart LR
  subgraph VPC["VPC 서브넷 10.10.1.0/24 · 보안 그룹 lab-sg (UDP 4789, ICMP 허용)"]
    subgraph A["host-a (EC2, Ubuntu 24.04)"]
      A1["vm1<br/>172.16.0.11"] --- ABR["br-int (OVS)<br/>vx0 key=5000"]
      A2["vm2<br/>172.16.0.12"] --- ABR
      ABR --- AE["ens5<br/>HOST_A (10.10.1.x)"]
    end
    subgraph B["host-b (EC2, Ubuntu 24.04)"]
      B1["vm1<br/>172.16.0.21"] --- BBR["br-int (OVS)<br/>vx0 key=5000"]
      B2["vm2<br/>172.16.0.22"] --- BBR
      BBR --- BE["ens5<br/>HOST_B (10.10.1.y)"]
    end
    AE -. "VXLAN 터널 · UDP 4789" .- BE
  end
```

두 호스트의 vm1·vm2(모두 4개)가 오버레이 172.16.0.0/24에 속합니다. 서로 다른 EC2에 있어도 같은 LAN처럼 통신합니다(Lab 4).

EC2끼리는 VPC 주소(10.10.1.x)로만 통신하고, VM끼리 주고받는 172.16.0.x 패킷은 VXLAN 헤더에 싸여 그 위를 건너갑니다.

## 사전 준비

- Architecting on AWS : 2lab사용
- CloudFormation이나 Terraform 활용 가능 여부 확인

- VPC 생성 (vpc and more)
- public subnet에 "Public Instance" 이름으로 ec2 생성 * 2

| 리소스                   | 설정                                                                                       | 이유                                     |
| ------------------------ | ------------------------------------------------------------------------------------------ | ---------------------------------------- |
| VPC·서브넷               | 실습용 VPC 1개, 퍼블릭 서브넷 1개 (예: 10.0.0.0/24)                                        | 두 호스트가 같은 L3 언더레이에 있어야 함 |
| EC2 2대 (host-a, host-b) | Ubuntu Server 24.04 LTS, 2 vCPU·4 GiB급 범용 인스턴스 (예: t3.micro, m7i.large)            | OVS 패키지 설치가 쉬움, 실습 부하가 작음 |
| 보안 그룹 lab-sg         | 인바운드: SSH 22/TCP는 강의실 IP만, UDP 4789는 lab-sg 자신에서만, ICMP는 lab-sg 자신에서만 | VXLAN과 ping을 두 호스트 사이에서만 허용 |
| 접속                     | EC2 Instance Connect 또는 Session Manager 권장                                             | 키 파일 배포 부담 제거                   |
| 태그                     | Owner=수강생ID, Course=vswitch-lab                                                         | 종료 후 일괄 삭제                        |

**설치 패키지** (두 호스트 모두)

```bash
sudo apt update
sudo apt install -y openvswitch-switch bridge-utils tcpdump iperf3 tshark
sudo sysctl -w net.ipv4.ip_forward=1
```

**확인 명령**

```bash
ip -br addr        # eth0(또는 ens5)의 사설 IP 확인 → 이후 HOST_A, HOST_B로 부름 (IP 기록) A:10.0.10.128, B:10.0.9.3
ip link show ens5  # mtu 9001 이면 점보 프레임 사용 중
sudo ovs-vsctl show
```

**선택 과제용 인스턴스** · 실제 KVM VM으로 같은 실습을 해 보고 싶다면 중첩 가상화를 지원하는 C8i, M8i, R8i 계열을 쓰면 됩니다. 기본 과정에서는 네임스페이스로 충분합니다.

**비용 관리** · 4시간 실습 기준 인스턴스 요금만 발생하도록, 끝나면 태그로 인스턴스와 보안 그룹을 삭제합니다. 요금은 리전과 시점에 따라 달라지니 강의 전 AWS 요금 계산기로 확인하세요.

## Lab 1 · 리눅스 브리지로 만드는 첫 가상 스위치 (30분)

host-a 한 대 안에 “VM” 두 개(네임스페이스 vm1, vm2)를 만들고 리눅스 브리지 br0로 연결합니다. 슬라이드의 "한 서버 안의 여러 VM과 vSwitch" 그림을 그대로 손으로 조립하는 단계입니다.

**1. 가상 머신 역할의 네임스페이스 만들기**

```bash
sudo ip netns add vm1
sudo ip netns add vm2
sudo ip netns list
```

**2. 가상 스위치(브리지) 만들기**

```bash
sudo ip link add br0 type bridge
sudo ip link set br0 up
```

**3. 가상 랜선(veth 쌍)으로 VM과 스위치 연결**

```bash
for n in 1 2; do
  sudo ip link add v$n type veth peer name v$n-br     # 랜선 양 끝
  sudo ip link set v$n netns vm$n                     # 한쪽은 VM 안으로 = vNIC
  sudo ip link set v$n-br master br0 up               # 다른 쪽은 스위치 포트로
  sudo ip -n vm$n addr add 192.168.100.$n/24 dev v$n
  sudo ip -n vm$n link set v$n up
  sudo ip -n vm$n link set lo up
done
```

**4. 통신 확인과 관찰**

```bash
sudo ip netns exec vm1 ping -c 3 192.168.100.2
bridge link show                 # br0에 붙은 포트 2개
bridge fdb show br br0 | grep -v permanent   # 스위치가 배운 MAC 주소
sudo tcpdump -i br0 -e -n arp    # 다른 창에서 ping을 다시 보내며 ARP 관찰
```

**관찰 포인트**

- 처음 ping 때 ARP 요청이 모든 포트로 퍼지고(브로드캐스트), 그 뒤 fdb에 MAC이 학습되는 것을 확인합니다. 물리 스위치와 똑같은 동작입니다.
- `ip netns exec vm1 ip addr`로 보면 vm1은 자기에게 랜카드 v1 하나만 있다고 압니다. 이것이 vNIC입니다.
- Docker의 docker0, 쿠버네티스 브리지 CNI도 정확히 이 구조라는 점을 연결해 설명합니다.

**확인 질문**

1. vm1에서 보낸 패킷이 vm2에 도착하기까지 거치는 인터페이스를 순서대로 말해 보세요. (v1 → v1-br → br0 → v2-br → v2)
2. br0를 내리면(`ip link set br0 down`) 무엇이 끊기고 왜 끊기나요?

## Lab 2 · VLAN으로 격리하기 (30분)

같은 스위치, 같은 IP 대역에 있어도 VLAN이 다르면 통신이 안 된다는 것을 확인합니다. 고객 A(vm1, vm3)는 VLAN 10, 고객 B(vm2, vm4)는 VLAN 20에 둡니다.

**1. VM 두 대를 더 붙이기**

```bash
for n in 3 4; do
  sudo ip netns add vm$n
  sudo ip link add v$n type veth peer name v$n-br
  sudo ip link set v$n netns vm$n
  sudo ip link set v$n-br master br0 up
  sudo ip -n vm$n addr add 192.168.100.$n/24 dev v$n
  sudo ip -n vm$n link set v$n up
done
```

**2. 브리지에 VLAN 필터링 켜고 포트마다 VLAN 지정**

```bash
sudo ip link set br0 type bridge vlan_filtering 1
for p in v1-br v3-br; do
  sudo bridge vlan del dev $p vid 1
  sudo bridge vlan add dev $p vid 10 pvid untagged   # 고객 A = VLAN 10 액세스 포트
done
for p in v2-br v4-br; do
  sudo bridge vlan del dev $p vid 1
  sudo bridge vlan add dev $p vid 20 pvid untagged   # 고객 B = VLAN 20 액세스 포트
done
bridge vlan show
```

**3. 격리 확인**

```bash
sudo ip netns exec vm1 ping -c 2 192.168.100.3   # 같은 VLAN 10 → 성공
sudo ip netns exec vm1 ping -c 2 192.168.100.2   # VLAN 10 → 20 → 실패
```

**관찰 포인트**

- IP 대역이 같아도 ARP 브로드캐스트가 VLAN 밖으로 나가지 않아서 실패합니다. 격리는 L2에서 일어납니다.
- `bridge vlan show`의 VLAN ID 칸은 12비트입니다. 고객마다 VLAN을 하나씩 주면 4,094명에서 막힌다는 슬라이드 내용을 여기서 다시 짚습니다.

**확인 질문**

1. v2-br을 VLAN 10으로 옮기면 어떻게 될까요? 직접 바꿔 보고 "설정 실수 하나로 다른 고객 네트워크에 들어갈 수 있다"는 위험을 이야기해 봅니다.
2. 이 스위치를 두 대의 EC2에 걸쳐 늘리려면 무엇이 필요할까요? (→ Lab 4의 VXLAN)

## Lab 3 · Open vSwitch와 플로우 테이블 (45분)

Lab 1\~2의 리눅스 브리지를 지우고, 두 호스트 모두에 Open vSwitch(OVS) 스위치 br-int를 만듭니다. OVS는 "규칙(플로우)을 외부에서 프로그래밍할 수 있는 스위치"라는 점이 핵심이며, 이 규칙이 클라우드의 보안 그룹·라우팅이 데이터 플레인에 내려오는 모습과 같습니다.

**주소 계획** (Lab 4까지 그대로 사용, 고객 네트워크 172.16.0.0/24)

| 호스트 | H 값 | vm1         | vm2         |
| ------ | ---- | ----------- | ----------- |
| host-a | 1    | 172.16.0.11 | 172.16.0.12 |
| host-b | 2    | 172.16.0.21 | 172.16.0.22 |

**1. Lab 1\~2 정리 (host-a)**

```bash
for n in 1 2 3 4; do sudo ip netns del vm$n 2>/dev/null; done
sudo ip link del br0
```

**2. OVS 스위치와 VM 만들기 (두 호스트 모두, H만 바꿔서)**

```bash
H=1   # host-b에서는 H=2
sudo ovs-vsctl add-br br-int
for n in 1 2; do
  sudo ip netns add vm$n
  sudo ip link add v$n type veth peer name v$n-br
  sudo ip link set v$n netns vm$n
  sudo ovs-vsctl add-port br-int v$n-br
  sudo ip link set v$n-br up
  sudo ip -n vm$n addr add 172.16.0.$H$n/24 dev v$n
  sudo ip -n vm$n link set v$n up
done
sudo ip netns exec vm1 ping -c 2 172.16.0.${H}2
```

**3. 플로우 테이블 읽기**

```bash
sudo ovs-vsctl show                  # 스위치와 포트 구성
sudo ovs-ofctl show br-int           # 포트 번호(ofport) 확인
sudo ovs-ofctl dump-flows br-int     # 기본 규칙: actions=NORMAL (학습형 스위치처럼 동작)
sudo ovs-appctl fdb/show br-int      # 학습한 MAC 주소
```

**4. 규칙 하나로 트래픽 제어하기**

```bash
# vm1 → vm2 ICMP만 차단하는 우선순위 100짜리 규칙 추가
sudo ovs-ofctl add-flow br-int "priority=100,icmp,nw_src=172.16.0.${H}1,nw_dst=172.16.0.${H}2,actions=drop"
sudo ip netns exec vm1 ping -c 2 -W 1 172.16.0.${H}2   # 실패
sudo ovs-ofctl dump-flows br-int                        # drop 규칙의 n_packets 증가 확인
sudo ovs-ofctl del-flows br-int "icmp,nw_src=172.16.0.${H}1,nw_dst=172.16.0.${H}2"   # 규칙 삭제 → 다시 성공
```

**관찰 포인트**

- 같은 우선순위 표에서 더 높은 priority 규칙이 먼저 매칭됩니다. 클라우드의 보안 그룹, 네트워크 ACL도 결국 이런 매칭 규칙의 집합으로 데이터 플레인에 내려간다고 연결해 설명합니다.
- 지금은 사람이 `ovs-ofctl`로 규칙을 넣었지만, 실제 SDN에서는 컨트롤러(예: OVN)가 수천 대 호스트에 같은 일을 자동으로 합니다.

**확인 질문**

1. drop 규칙 대신 `actions=output:<vm2 포트 번호>`를 쓰면 무엇이 달라질까요?
2. 보안 그룹처럼 “TCP 22번만 허용”하는 규칙 세트를 말로 설계해 보세요.

--- ------------------------------------------------------------------

## Lab 4 · 두 EC2 사이 VXLAN 오버레이와 MTU (45분)

두 호스트의 br-int를 VXLAN 터널로 이어서, 서로 다른 EC2에 있는 VM끼리 같은 LAN처럼 통신하게 만듭니다. 이때 VPC 서브넷(10.0.0.0/24)이 언더레이, 172.16.0.0/24가 오버레이입니다.

| 호스트 | 네임스페이스 | 오버레이 IP              |
| ------ | ------------ | ------------------------ |
| host-a | vm1, vm2     | 172.16.0.11, 172.16.0.12 |
| host-b | vm3, vm4     | 172.16.0.23, 172.16.0.24 |

**0. 준비: 호스트 이름 지정** (처음 한 번만, 이 두 줄만 따로 실행)

```bash
sudo hostnamectl set-hostname host-a   # host-b에서는 host-b
exec bash                              # 프롬프트가 @host-a로 바뀌면 완료
```

**1. 초기화** (두 호스트 모두에서 실행, 이전 실습 흔적 삭제)

```bash
NIC=$(ip -o -4 route show to default | awk '{print $5}')     # ens5 등 자동 확인
sudo ovs-vsctl --if-exists del-br br-int                     # OVS 스위치와 vx0 삭제
for ns in vm1 vm2 vm3 vm4; do sudo ip netns del $ns 2>/dev/null; done
for p in v1-br v2-br v3-br v4-br br0; do sudo ip link del $p 2>/dev/null; done
sudo ip link set $NIC mtu 9001                               # MTU 실습으로 낮춘 값 복구
echo "NIC=$NIC, 내 사설 IP=$(ip -4 -o addr show dev $NIC | awk '{print $4}' | cut -d/ -f1)"
sudo ovs-vsctl show; sudo ip netns list                      # 브리지·네임스페이스가 없으면 초기화 완료
```

마지막 echo에 나온 **내 사설 IP**를 메모해 두고, 상대 호스트 설정에 사용합니다.

**2. host-a 구성** (`HOST_B` 값만 host-b의 사설 IP로 바꿔서 붙여 넣기)

```bash
HOST_B=10.0.0.xx                                             # ← host-b의 사설 IP
H=1
sudo ovs-vsctl add-br br-int
for n in 1 2; do
  sudo ip netns add vm$n
  sudo ip link add v$n type veth peer name v$n-br
  sudo ip link set v$n netns vm$n
  sudo ovs-vsctl add-port br-int v$n-br
  sudo ip link set v$n-br up
  sudo ip -n vm$n addr add 172.16.0.$H$n/24 dev v$n
  sudo ip -n vm$n link set v$n up
  sudo ip -n vm$n link set lo up
done
sudo ovs-vsctl add-port br-int vx0 -- set interface vx0 type=vxlan options:remote_ip=$HOST_B options:key=5000
sudo ip netns exec vm1 ping -c 2 172.16.0.12                 # host-a 안에서 vm1 → vm2
```

**3. host-b 구성** (`HOST_A` 값만 host-a의 사설 IP로 바꿔서 붙여 넣기)

```bash
HOST_A=10.0.0.yy                                             # ← host-a의 사설 IP
H=2
sudo ovs-vsctl add-br br-int
for n in 3 4; do
  sudo ip netns add vm$n
  sudo ip link add v$n type veth peer name v$n-br
  sudo ip link set v$n netns vm$n
  sudo ovs-vsctl add-port br-int v$n-br
  sudo ip link set v$n-br up
  sudo ip -n vm$n addr add 172.16.0.$H$n/24 dev v$n
  sudo ip -n vm$n link set v$n up
  sudo ip -n vm$n link set lo up
done
sudo ovs-vsctl add-port br-int vx0 -- set interface vx0 type=vxlan options:remote_ip=$HOST_A options:key=5000
sudo ip netns exec vm3 ping -c 2 172.16.0.24                 # host-b 안에서 vm3 → vm4
```

**4. 구성 확인과 호스트를 넘는 통신** (두 호스트 모두)

```bash
sudo ovs-vsctl show      # br-int 아래 v?-br 두 개 + vx0, remote_ip가 상대 호스트 IP, key="5000"
```

```bash
# host-a
sudo ip netns exec vm1 ping -c 3 172.16.0.23                 # host-a vm1 → host-b vm3
# host-b
sudo ip netns exec vm3 ping -c 3 172.16.0.11                 # host-b vm3 → host-a vm1
```

실패하면 양쪽에서 `sudo tcpdump -i $NIC -n udp port 4789`를 켜고 다시 ping을 보냅니다. 보내는 쪽에서만 보이면 보안 그룹(UDP 4789)을, 아무 데서도 안 보이면 vx0의 remote_ip를 확인합니다.

**5. 캡슐화된 패킷 직접 보기** (host-b에서 캡처하는 동안 host-a에서 ping)

```bash
NIC=$(ip -o -4 route show to default | awk '{print $5}')
sudo tcpdump -i $NIC -n -c 4 udp port 4789
sudo tshark -i $NIC -f "udp port 4789" -c 2 -V | grep -E "Internet Protocol|VXLAN Network Identifier"
```

출력에서 IP 헤더가 두 번 나오는 것을 찾게 합니다. 바깥은 10.0.0.x(EC2끼리), 안쪽은 172.16.0.x(VM끼리), 그 사이에 VNI 5000이 보입니다. 슬라이드의 캡슐화 그림이 그대로 화면에 나타나는 순간입니다.

**6. MTU 문제 재현** (host-a, 끝나면 반드시 원래대로)

```bash
NIC=$(ip -o -4 route show to default | awk '{print $5}')
sudo ip link set $NIC mtu 1500                               # 물리망을 일반 MTU로 낮춤
sudo ip netns exec vm1 ping -c 2 -M do -s 1472 172.16.0.23   # 안쪽 1500B → 바깥 1550B → 실패
sudo ip netns exec vm1 ping -c 2 -M do -s 1400 172.16.0.23   # 작은 패킷은 성공
sudo ip -n vm1 link set v1 mtu 1450                          # VM 쪽 MTU를 50B 줄임
sudo ip netns exec vm1 ping -c 2 -M do -s 1422 172.16.0.23   # 안쪽 1450B → 바깥 1500B → 성공
sudo ip -n vm1 link set v1 mtu 1500                          # 원래대로
sudo ip link set $NIC mtu 9001                               # 원래대로
```

**관찰 포인트**

- “ping은 되는데 큰 패킷만 사라진다”는 오버레이의 대표 증상을 직접 만듭니다. VXLAN 헤더 50바이트만큼 VM의 MTU를 줄이거나 물리망 MTU를 키워야 합니다.
- 현재 세대 EC2는 VPC 안에서 9001 MTU 점보 프레임을 지원하기 때문에, 기본 상태에서는 이 문제가 드러나지 않습니다.

**확인 질문**

1. host-b에 고객 B용 VM(vm5)을 하나 더 만들고 key=6000 터널에 붙이면, VNI 5000의 host-a vm1과 통신할 수 있을까요? 왜 그런가요?
2. 호스트가 100대라면 터널은 몇 개가 필요할까요? 누가 그걸 관리해야 할까요? (→ SDN 컨트롤 플레인)

--- -----------------------------------------------------------------------------------

## Lab 5 · AWS VPC와 연결해 이해하기 (25분)

Lab 4는 “VPC 위에 우리 네트워크를 하나 더 얹은” 실습이었습니다. 이번에는 터널 없이 VPC가 모르는 주소로 직접 보내 보면서, VPC가 L2 스위치가 아니라 매핑과 정책을 가진 L3 가상 네트워크라는 점을 확인합니다. 강사는 결과가 계정·리전 설정에 따라 다를 수 있으니 수업 전에 한 번 리허설합니다.

**1. VPC가 모르는 주소 만들기**

```bash
# host-b: 루프백에 VPC 밖의 주소를 붙임
sudo ip addr add 192.168.50.2/32 dev lo
# host-a: 그 주소로 가는 길을 host-b로 지정
sudo ip route add 192.168.50.2/32 via $HOST_B
ping -c 2 -W 1 192.168.50.2          # 예상: 실패
```

**2. 실패 원인을 하나씩 풀기** (강사 계정 또는 실습 권한이 있는 IAM 사용자로)

```bash
# ① host-b ENI의 소스/대상 확인 끄기: 자기 IP가 아닌 패킷도 주고받게 허용
aws ec2 modify-instance-attribute --instance-id $HOST_B_ID --no-source-dest-check
# ② VPC 라우팅 테이블에 이 주소의 다음 홉을 host-b로 등록
aws ec2 create-route --route-table-id $RTB_ID --destination-cidr-block 192.168.50.2/32 --instance-id $HOST_B_ID
ping -c 2 192.168.50.2               # 예상: 성공
```

**3. 원래대로 되돌리기**

```bash
aws ec2 delete-route --route-table-id $RTB_ID --destination-cidr-block 192.168.50.2/32
aws ec2 modify-instance-attribute --instance-id $HOST_B_ID --source-dest-check
```

**토론: 실습 구성 요소와 AWS의 대응**

| 실습에서 만든 것    | AWS에서 같은 역할              | 차이                                                   |
| ------------------- | ------------------------------ | ------------------------------------------------------ |
| veth 한쪽 끝(v1)    | ENI                            | ENI는 Nitro 카드가 제공하는 하드웨어 기능              |
| br-int, OVS 플로우  | Nitro 카드의 VPC 데이터 플레인 | 사람이 아니라 컨트롤 플레인이 규칙을 내림              |
| VXLAN key(VNI)      | VPC 표식                       | AWS 내부 캡슐화 형식은 공개되지 않음                   |
| remote_ip 수동 지정 | 매핑 서비스                    | VM 위치를 중앙에서 알려 줌, 브로드캐스트로 배우지 않음 |
| OVS drop 규칙       | 보안 그룹, 네트워크 ACL        | 인스턴스마다 분산 적용                                 |
| 소스/대상 확인      | ENI 단위 위조 방지             | NAT·라우터 인스턴스만 끔                               |

**관찰 포인트**

- 1단계가 실패하는 이유는 VPC가 MAC 주소로 프레임을 넘겨주는 스위치가 아니기 때문입니다. 목적지 IP를 VPC 라우팅 테이블과 ENI 정책에 비춰 보고, 모르면 버립니다.
- 쿠버네티스의 Calico BGP처럼 "터널 없는 네이티브 라우팅" CNI를 AWS에서 쓰려면 바로 이 두 설정이 필요하다고 연결합니다.

**확인 질문**

1. NAT 인스턴스를 직접 만들 때 소스/대상 확인을 꺼야 하는 이유를 오늘 실습으로 설명해 보세요.
2. Lab 4의 VXLAN은 왜 이 두 설정 없이도 동작했을까요? (힌트: 바깥 헤더의 출발지와 목적지)

## 장애 주입 미션 (강사용, 20분)

Lab 4까지 완성된 환경에 강사가 장애를 하나씩 넣고, 수강생 팀(2명)은 증상만 보고 원인을 찾습니다. 미션당 4분, 찾으면 고친 방법과 사용한 명령을 한 줄로 발표합니다. 수강생에게는 "증상" 열만 보여 줍니다.

| #   | 증상 (수강생에게 주는 말)                                        | 강사가 넣는 장애                                                        | 원인을 찾는 단서                                                                   |
| --- | ---------------------------------------------------------------- | ----------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| 1   | 같은 호스트 안에서는 되는데, 다른 호스트 VM과는 갑자기 안 됩니다 | lab-sg에서 UDP 4789 인바운드 규칙 삭제                                  | 받는 쪽 `tcpdump -i ens5 udp port 4789`에 아무것도 안 보임 → VPC 계층에서 막힘     |
| 2   | 패킷은 도착하는데 응답이 없습니다                                | host-b에서 `ovs-vsctl set interface vx0 options:key=5001`               | 캡처에 VNI 5000이 도착하지만 host-b는 5001만 받음 → `ovs-vsctl list interface vx0` |
| 3   | ping은 되는데 큰 파일 전송(iperf3)이 멈춥니다                    | host-a에서 `ip link set ens5 mtu 1500`                                  | `ping -M do -s 1472`는 실패, 작은 ping은 성공 → MTU                                |
| 4   | ping은 되는데 iperf3 연결만 안 됩니다                            | `ovs-ofctl add-flow br-int "priority=200,tcp,tp_dst=5201,actions=drop"` | `ovs-ofctl dump-flows br-int`에서 낯선 규칙의 n_packets 증가                       |
| 5   | vm2만 아무와도 통신이 안 됩니다                                  | `ip link set v2-br down`                                                | `ovs-ofctl show br-int`의 포트 상태 LINK_DOWN                                      |
| 6   | 터널은 있는데 패킷이 엉뚱한 곳으로 갑니다                        | host-a에서 `ovs-vsctl set interface vx0 options:remote_ip=10.10.1.250`  | `tcpdump`의 바깥 목적지 IP가 host-b가 아님                                         |

**진행 팁**

- 장애는 한 번에 하나만 넣고, 다음 미션 전에 반드시 원래대로 되돌립니다.
- 해결 순서를 "물리(포트·MTU) → 언더레이(보안 그룹·remote_ip) → 오버레이(VNI) → 정책(플로우)" 계층으로 정리하도록 유도합니다. 슬라이드의 "한 장으로 보는 스택"과 같은 순서입니다.
- 1번은 콘솔 작업이라 수강생이 보지 않게 미리 넣어 두거나, 수강생에게 보안 그룹 수정 권한이 없을 때는 강사가 직접 확인해 줍니다.

## 평가와 마무리

평가는 실습 산출물 70%, 장애 미션 30%로 하고, 과정 끝에 리소스를 모두 지웁니다.

**평가 기준**

| 항목      | 증빙                                                                 | 배점 |
| --------- | -------------------------------------------------------------------- | ---- |
| Lab 1\~2  | vm1↔vm3 성공, vm1↔vm2 실패 화면과 `bridge vlan show` 결과            | 20   |
| Lab 3     | drop 규칙 추가 전후 `dump-flows`의 n_packets 비교                    | 20   |
| Lab 4     | 바깥·안쪽 IP와 VNI가 함께 보이는 캡처 화면, MTU 실험 결과 한 줄 설명 | 30   |
| 장애 미션 | 미션별 원인과 사용한 명령                                            | 30   |

**마무리 질문** (출구 티켓, 한 문장씩)

1. 오늘 만든 br-int는 AWS에서 무엇에 해당하나요?
2. VXLAN을 쓰면 MTU를 왜 신경 써야 하나요?
3. VPC에서 소스/대상 확인을 끄는 경우는 언제인가요?

**리소스 정리**

```bash
# 각 호스트 안에서
sudo ovs-vsctl del-br br-int
for n in 1 2; do sudo ip netns del vm$n; done
# 강사 PC에서: Course=vswitch-lab 태그의 인스턴스를 종료한 뒤 보안 그룹 삭제
aws ec2 terminate-instances --instance-ids $(aws ec2 describe-instances --filters Name=tag:Course,Values=vswitch-lab Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' --output text)
```

**확장 과제**

- 중첩 가상화를 지원하는 C8i·M8i·R8i 인스턴스에서 네임스페이스 대신 실제 KVM VM을 띄워 Lab 3\~4를 반복합니다.
- OVN을 설치해 Lab 4의 터널과 플로우를 컨트롤러가 자동으로 만들게 하고, 수동 구성과 비교합니다.
- VPC 트래픽 미러링으로 EC2 트래픽을 복제해 받아 봅니다. 미러링된 패킷도 VXLAN으로 캡슐화되어 오므로 Lab 4의 캡처 방법을 그대로 씁니다.

## 참고 자료

- [Amazon EC2 nested virtualization 발표 (2026년 2월)](https://aws.amazon.com/about-aws/whats-new/2026/02/amazon-ec2-nested-virtualization-on-virtual)
- [Use nested virtualization to run hypervisors in Amazon EC2 instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html)
- [Set the MTU for your Amazon EC2 instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-instance-mtu.html)
- [AWS 기술 블로그: AWS에서의 MTU, MSS 이해](https://aws.amazon.com/ko/blogs/tech/aws-mtu-mss-pmtud/)

---

### 리눅스 브리지, VLAN, Open vSwitch, VXLAN 오버레이

| 구분              | 리눅스 브리지                  | VLAN                          | Open vSwitch (OVS)            | VXLAN 오버레이                  | AWS VPC                                                             |
| ----------------- | ------------------------------ | ----------------------------- | ----------------------------- | ------------------------------- | ------------------------------------------------------------------- |
| **정체**          | 커널 내장 L2 소프트웨어 스위치 | L2 논리 분할 표준             | 프로그래밍 가능한 가상 스위치 | L3 위에 L2를 만드는 터널링 기술 | 관리형 가상 네트워크 서비스                                         |
| **동작 계층**     | L2                             | L2                            | L2~L4                         | L2 over L3                      | L3 중심                                                             |
| **주요 목적**     | 호스트 내 VM·컨테이너 연결     | 브로드캐스트 도메인 분리      | SDN 기반 세밀한 제어          | 호스트 간 대규모 가상망         | 클라우드 자원의 격리와 연결                                         |
| **표준/프로토콜** | IEEE 802.1D 기반               | IEEE 802.1Q                   | OpenFlow, OVSDB               | RFC 7348                        | AWS 독자 구현 (API로 제어)                                          |
| **동작 방식**     | MAC 학습 후 포워딩             | 4바이트 태그 삽입             | 플로우 매치-액션              | UDP(4789) 캡슐화                | 매핑 정보와 라우팅 테이블로 전달                                    |
| **분리 단위**     | 브리지                         | VLAN ID (12비트)              | VLAN ID, 터널 키, 플로우      | VNI (24비트)                    | VPC, 서브넷                                                         |
| **규모**          | 호스트 단위                    | 최대 4,094개                  | 구성에 따라 다름              | 약 1,600만 개                   | 기본 할당량: 리전당 VPC 5개, VPC당 서브넷 200개 (증설 가능)         |
| **브로드캐스트**  | 전달                           | VLAN 내부에 전달              | 전달 (플로우로 제어)          | 멀티캐스트 또는 복제로 처리     | 미지원                                                              |
| **확장 범위**     | 단일 호스트                    | 같은 L2 구간                  | 터널로 호스트 간 확장         | IP로 연결되는 모든 구간         | 리전 전체 (서브넷은 AZ 단위)                                        |
| **외부망 연결**   | 물리 NIC, NAT                  | 라우터 또는 L3 스위치         | 물리 NIC, 터널                | VTEP 게이트웨이                 | 인터넷·NAT 게이트웨이, 피어링, Transit Gateway, VPN, Direct Connect |
| **보안 제어**     | nftables/iptables, ebtables    | 분리만 제공, ACL은 별도 장비  | 플로우 규칙, conntrack        | 자체 암호화·인증 없음           | 보안 그룹(stateful), 네트워크 ACL(stateless)                        |
| **MTU**           | 보통 1500                      | 보통 1500 (태그 4바이트 별도) | 터널 사용 시 조정 필요        | 보통 1450                       | 내부 최대 9001, 인터넷 게이트웨이·VPN 구간 1500                     |
| **관리 도구**     | `ip link`, `bridge`            | `ip link`, `bridge vlan`      | `ovs-vsctl`, `ovs-ofctl`      | `ip link`, `bridge fdb`         | 콘솔, AWS CLI, Terraform                                            |
| **운영 주체**     | 사용자                         | 사용자                        | 사용자                        | 사용자                          | 하부망은 AWS, 정책은 사용자                                         |
| **비용**          | 무료                           | 네트워크 장비 비용            | 무료 (오픈소스)               | 무료                            | VPC는 무료, NAT 게이트웨이·데이터 전송 등은 유료                    |
| **장점**          | 간단하고 안정적                | 성능 손실이 거의 없음         | 유연한 정책과 자동화          | 높은 확장성                     | 물리망 관리 불필요, AWS 서비스와 통합                               |
| **단점**          | 중앙 관리에 한계               | ID 개수 제한                  | 높은 학습 비용                | MTU·디버깅 문제                 | L2 제어 불가, 벤더 종속                                             |
| **대표 사용처**   | Docker, KVM                    | 사내망 분리                   | OpenStack, OVN                | Flannel, Calico                 | EC2, RDS, EKS                                                       |