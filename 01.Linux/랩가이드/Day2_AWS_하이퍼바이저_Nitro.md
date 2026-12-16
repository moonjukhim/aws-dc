# 특강 · AWS 하이퍼바이저 (Xen → Nitro System) 랩

랩 3개(필수 1 · 선택 2) · 실습 합계 약 30~50분 · 사전 조건: [Lab 0](00_공통_사용법_및_Lab0_VirtualBox.md) · 슬라이드: `슬라이드/특강_AWS_하이퍼바이저_Nitro.pptx` 7장

> "게스트 안에서 하이퍼바이저를 찾아내기" — 같은 수집 스크립트를 VirtualBox VM과 EC2 인스턴스(Xen·Nitro)에서 실행해, 슬라이드에서 본 구조의 차이가 게스트 OS에 **어떤 흔적**으로 남는지 직접 확인합니다. 마지막으로 node1을 'Nitro로 옮긴다면' 무엇이 문제될지 점검합니다.

> **스냅샷** 시작 전: (호스트 PowerShell) `cd C:\dclab\labs\00_setup; .\vbox_lab.ps1 snap node1 hv-start`

### 이번 랩에서 쓰는 자원

| 자원 | 값 |
|---|---|
| 접속 | 호스트 PC → `ssh student@192.168.56.11`(node1) |
| 호스트 도구 | PowerShell, `VBoxManage`(VirtualBox 설치 폴더), `C:\dclab\labs\00_setup\vbox_lab.ps1` |
| 작업 폴더 | node1 `~/labs/hv/` (이 랩에서 새로 만듦) |
| 선택 실습 H-2 | **개인 학습용** AWS 계정, AWS CLI v2(`aws configure` 완료) 또는 AWS 콘솔 |
| 산출물 | `~/labs/hv/hv_probe.sh`, `vbox_probe.txt`, (선택) `ec2_compare.md`, `nitro_readiness.md` |

| 랩 | 구분 | 시간 | 대상 |
|---|---|---|---|
| [H-1](#lab-h-1--virtualbox-게스트에서-가상화-흔적-수집) VirtualBox 게스트에서 가상화 흔적 수집 | 필수 | 15분 (+심화 10분) | node1, 호스트 PC |
| [H-2](#lab-h-2--선택-ec2-xennitro-인스턴스-비교) EC2 Xen·Nitro 인스턴스 비교 | 선택 | 15분 | AWS 계정 (없으면 [부록 A](#부록-a--ec2-출력-예시-aws-계정이-없을-때) 출력 예시) |
| [H-3](#lab-h-3--심화-node1의-nitro-이전-준비도-점검) node1의 Nitro 이전 준비도 점검 | 심화(선택) | 15분 | node1 |

---

## Lab H-1  VirtualBox 게스트에서 가상화 흔적 수집

**시간** 15분 (+심화 10분) · **대상** node1 + 호스트 PC · **산출물** `~/labs/hv/hv_probe.sh`, `~/labs/hv/vbox_probe.txt`

**목표** 게스트 OS 안에서 하이퍼바이저 종류, 가상 장치, 클록 소스를 수집하는 스크립트를 만들고, 그 결과를 EC2 Nitro 출력과 비교할 기준 데이터로 남깁니다.

**배경 지식**
- 게스트가 하이퍼바이저를 알아내는 단서는 크게 세 가지입니다. ① **CPUID**: CPU가 알려 주는 `hypervisor` 플래그와 벤더 문자열(lscpu의 `Hypervisor vendor`) ② **DMI/SMBIOS**: 펌웨어가 알려 주는 제조사·제품명(`/sys/devices/virtual/dmi/id/`) ③ **장치**: PCI 장치 ID, 드라이버 이름, 디스크 모델명.
- `systemd-detect-virt`는 이 단서를 조합해 `oracle`(VirtualBox), `kvm`, `xen`, `amazon`(EC2 Nitro), `microsoft`(Hyper-V) 같은 이름을 돌려줍니다.
- VirtualBox는 리눅스 게스트에 기본으로 **KVM 호환 반가상화 인터페이스**를 제공합니다. 그래서 lscpu에 `Hypervisor vendor: KVM`이 보일 수 있습니다 — Nitro와 혼동하기 쉬운 지점이므로 **반드시 DMI와 함께** 판단합니다.
- 이 과정의 VM은 NIC가 모두 Intel PRO/1000 MT(82540EM, `e1000` 드라이버), 디스크가 SATA(AHCI)입니다. 슬라이드 1장의 'I/O 가상화 1단계(완전 에뮬레이션)'에 해당합니다.

**1.** 작업 폴더를 만들고 수집 스크립트를 작성합니다. **내용을 먼저 읽고** 각 줄이 무엇을 보는지 설명할 수 있어야 합니다.

```bash
# node1
mkdir -p ~/labs/hv && cd ~/labs/hv
cat > hv_probe.sh <<'EOF'
#!/usr/bin/env bash
# hv_probe.sh — 게스트 안에서 하이퍼바이저 흔적 수집 (VirtualBox · EC2 Xen · EC2 Nitro 공용, 읽기 전용)
sec() { printf '\n## %s\n' "$1"; }
run() { printf '$ %s\n' "$1"; bash -c "$1" 2>&1 | sed 's/^/    /'; }

sec "기본";        run 'hostname; uname -r; date -Is'
sec "가상화 판별"; run 'systemd-detect-virt || true'
                   run "lscpu | grep -Ei '^(model name|cpu\(s\)|hypervisor vendor|virtualization type)'"
                   run "grep -m1 -ow hypervisor /proc/cpuinfo || echo '(hypervisor 플래그 없음)'"
                   run "grep -m1 -owE 'vmx|svm' /proc/cpuinfo || echo '(vmx/svm 없음 = 중첩 가상화 꺼짐)'"
                   run 'cat /sys/hypervisor/type 2>/dev/null || echo "(/sys/hypervisor/type 없음 = Xen 아님)"'
sec "DMI";         run 'cat /sys/devices/virtual/dmi/id/sys_vendor /sys/devices/virtual/dmi/id/product_name'
sec "PCI 장치";    run "command -v lspci >/dev/null || { echo '(lspci 없음: sudo dnf install -y pciutils)'; exit; }; lspci -nn | grep -Ei 'ethernet|sata|ide|non-volatile|nvme|virtio|vga|system peripheral'"
sec "NIC 드라이버"
for n in /sys/class/net/*; do
  i=${n##*/}; [ "$i" = lo ] && continue
  d=$(readlink -f "$n/device/driver" 2>/dev/null); printf '    %-10s driver=%s\n' "$i" "${d##*/}"
done
sec "디스크";      run 'lsblk -d -o NAME,MODEL,SERIAL,SIZE,TRAN'
sec "클록 소스";   run 'cat /sys/devices/system/clocksource/clocksource0/current_clocksource /sys/devices/system/clocksource/clocksource0/available_clocksource'
sec "커널 부팅 메시지"
                   run "sudo journalctl -k -b --no-pager | grep -iE 'hypervisor detected|kvm-clock|xen|paravirtualized|clocksource' | head -8"
EOF
chmod +x hv_probe.sh
bash -n hv_probe.sh && echo "syntax OK"
```

> **확인** `syntax OK`. 스크립트는 읽기만 합니다(쓰기·설정 변경 없음). `sudo`는 커널 로그 읽기에만 씁니다.

**2.** 실행하고 결과를 저장합니다.

```bash
# node1
./hv_probe.sh | tee vbox_probe.txt
```

**3.** 결과를 읽고 아래 표의 **'관찰값'** 칸을 채웁니다(노트나 `vbox_probe.txt` 아래에 메모).

| 항목 | 예상값 (VirtualBox, 이 과정 VM) | 관찰값 | 무엇을 알려 주나 |
|---|---|---|---|
| `systemd-detect-virt` | `oracle` | | 최종 판별 결과 |
| lscpu `Hypervisor vendor` | `KVM` (VirtualBox의 KVM 반가상화 인터페이스) | | CPUID 벤더 문자열 |
| `hypervisor` 플래그 | 있음 | | 게스트임을 CPU가 알림 |
| `vmx`/`svm` | 없음 (중첩 가상화 꺼짐) | | 게스트 안에서 또 VM을 돌릴 수 있는가 |
| DMI | `innotek GmbH` / `VirtualBox` | | 펌웨어가 밝힌 '제조사' |
| NIC 드라이버 | `e1000` (enp0s3·8·9·10), bond0·br 등은 빈 값 | | 에뮬레이션 NIC |
| 디스크 | `sda` 등, MODEL `VBOX HARDDISK`, TRAN `sata` | | 에뮬레이션 SATA |
| 클록 소스 | `kvm-clock` | | 반가상 클록 사용 여부 |

> **생각해 보기** lscpu만 보고 "이건 KVM이다"라고 판단하면 왜 틀릴까요? 같은 질문을 EC2에서 하면 어떤 답이 나올지 슬라이드 30번과 비교하세요.

**4.** 호스트 쪽에서 같은 VM 설정을 확인합니다 — 게스트가 본 값이 어디서 왔는지 연결합니다.

```powershell
# 호스트 PowerShell (VBoxManage 가 PATH 에 없으면 "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe")
VBoxManage showvminfo node1 --machinereadable |
  Select-String -Pattern '^(paravirtprovider|effparavirtprovider|nested-hw-virt|hwvirtex|nestedpaging|nictype1|cpus|memory)='
```

> **확인** `paravirtprovider="default"`, `effparavirtprovider="kvm"`(리눅스 게스트에서 default는 KVM으로 해석), `nictype1="82540EM"`, `nested-hw-virt="off"`. 게스트에서 본 `KVM`·`e1000`·`vmx 없음`이 여기서 나왔습니다.

**5.** VirtualBox가 실제로 어떤 하드웨어 가상화 엔진을 쓰는지 VM 로그에서 확인합니다.

```powershell
# 호스트 PowerShell
$cfg = (VBoxManage showvminfo node1 --machinereadable | Select-String '^CfgFile=').ToString().Split('"')[1]
$log = Join-Path (Split-Path $cfg) 'Logs\VBox.log'
Select-String -Path $log -Pattern 'HM: HMR3Init|NEM:|Paravirt|GIM' | Select-Object -First 8
```

> **확인** `HM: HMR3Init: VT-x w/ nested paging ...`(또는 AMD-V)이면 VirtualBox가 CPU 가상화 기능을 **직접** 씁니다. `NEM:` 줄이 보이고 Hyper-V 관련 문구가 있으면 Windows의 Hyper-V(Windows Hypervisor Platform) 위에서 VirtualBox가 동작하는 상태입니다 — 상태 표시줄의 거북이 아이콘, 느린 VM의 흔한 원인입니다. 이것이 Type 2 하이퍼바이저가 호스트 OS에 영향을 받는 실제 사례입니다.

**6. (심화 10분)** 반가상화 인터페이스를 끄고 CPUID와 DMI의 차이를 확인합니다. **VM 전원을 꺼야 하므로 스냅샷 필수.**

```powershell
# 호스트 PowerShell
cd C:\dclab\labs\00_setup; .\vbox_lab.ps1 snap node1 before-paravirt
VBoxManage controlvm node1 acpipowerbutton; Start-Sleep 20
VBoxManage showvminfo node1 --machinereadable | Select-String '^VMState='     # "poweroff" 확인
VBoxManage modifyvm node1 --paravirtprovider none      # VirtualBox 7.x 는 --paravirt-provider 도 가능
VBoxManage startvm node1 --type headless
```

```bash
# node1 (부팅 후 다시 접속)
cd ~/labs/hv && ./hv_probe.sh > vbox_probe_none.txt
diff vbox_probe.txt vbox_probe_none.txt
```

> **확인** 보통 `Hypervisor vendor` 줄과 `kvm-clock`이 사라지고(클록은 `tsc` 등), `systemd-detect-virt`는 DMI 덕분에 여전히 `oracle`입니다. **CPUID 단서는 하이퍼바이저 설정에 따라 바뀌고, DMI 단서는 그대로** — 판별에 여러 단서를 써야 하는 이유입니다. 버전에 따라 결과가 조금 다를 수 있으니 관찰한 그대로 기록하세요.

원복합니다.

```powershell
# 호스트 PowerShell
VBoxManage controlvm node1 acpipowerbutton; Start-Sleep 20
VBoxManage modifyvm node1 --paravirtprovider default
VBoxManage startvm node1 --type headless
# 또는 간단히: .\vbox_lab.ps1 restore node1 before-paravirt
```

**완료 확인**
- [ ] `systemd-detect-virt` 결과 `oracle`
- [ ] lscpu에 `Hypervisor vendor: KVM`이 보이는 이유(VirtualBox의 KVM 반가상화 인터페이스)를 설명할 수 있다
- [ ] NIC 드라이버(`e1000`)와 디스크 이름(`sda`)·모델(`VBOX HARDDISK`)을 기록했다
- [ ] `~/labs/hv/vbox_probe.txt` 생성, (심화) `vbox_probe_none.txt`와 diff 기록
- [ ] 심화를 했다면 `paravirtprovider`를 `default`로 원복

---

## Lab H-2  (선택) EC2 Xen·Nitro 인스턴스 비교

**시간** 15분 · **대상** 개인 AWS 계정의 t2.micro(Xen) · t3.micro(Nitro) · **산출물** `ec2_compare.md`

**목표** Xen 기반(t2)과 Nitro 기반(t3) 인스턴스에서 H-1과 같은 스크립트를 실행해, 하이퍼바이저·장치·드라이버 차이를 표로 정리합니다.

> **비용·보안 주의** 회사 운영 계정이 아니라 **개인 학습 계정**에서 진행합니다. t2.micro/t3.micro는 프리 티어 대상일 수 있지만 계정 조건에 따라 과금됩니다. 실습이 끝나면 **반드시 종료(terminate)** 하고, 보안 그룹에 `0.0.0.0/0` SSH를 열지 마세요(아래 방법은 SSH 포트를 열지 않는 EC2 Instance Connect 또는 콘솔 접속을 권장). AWS 계정이 없으면 [부록 A](#부록-a--ec2-출력-예시-aws-계정이-없을-때)의 출력 예시로 4~5단계만 진행합니다.

**배경 지식**
- `describe-instance-types`의 `Hypervisor` 필드는 `xen` 또는 `nitro`, 베어메탈은 값이 없고 `BareMetal=true`입니다.
- t2와 t3는 크기 등급이 같아 비교에 적합합니다. 리전에 따라 t2를 쓸 수 없으면 m4/c4 계열(Xen) 등을 `describe-instance-types --filters Name=hypervisor,Values=xen`으로 찾습니다.
- 인스턴스 메타데이터는 IMDSv2(토큰 필수)로만 허용하도록 기동합니다(`HttpTokens=required`).

**1.** 하이퍼바이저 종류를 API로 먼저 확인합니다(실행 위치: AWS CLI가 설정된 PC 또는 AWS CloudShell).

```bash
aws ec2 describe-instance-types --instance-types t2.micro t3.micro \
  --query 'InstanceTypes[].[InstanceType,Hypervisor,NetworkInfo.EnaSupport,EbsInfo.NvmeSupport]' --output table
```

> **확인** t2.micro `xen` · EnaSupport `unsupported` · Nvme `unsupported` / t3.micro `nitro` · `required` · `required`. 'required'는 **ENA·NVMe 드라이버가 없는 AMI는 부팅·통신이 안 된다**는 뜻입니다(H-3과 연결).

**2.** 같은 AMI(Amazon Linux 2023 최신)로 두 인스턴스를 기동합니다. 콘솔에서 만들어도 됩니다(태그 `lab=hv`, IMDSv2 필수, 기본 VPC).

```bash
AMI=resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64
for T in t2.micro t3.micro; do
  aws ec2 run-instances --image-id "$AMI" --instance-type "$T" --count 1 \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --tag-specifications "ResourceType=instance,Tags=[{Key=lab,Value=hv},{Key=Name,Value=hv-$T}]" \
    --query 'Instances[0].InstanceId' --output text
done
aws ec2 describe-instances --filters Name=tag:lab,Values=hv Name=instance-state-name,Values=pending,running \
  --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId,State.Name]' --output table
```

**3.** 각 인스턴스에 접속해(콘솔 → 인스턴스 선택 → **연결** → EC2 Instance Connect) H-1의 스크립트를 실행합니다. `hv_probe.sh` 내용은 H-1 1단계의 heredoc을 그대로 붙여 넣으면 됩니다.

```bash
# 각 EC2 인스턴스 (ec2-user)
sudo dnf install -y pciutils nvme-cli >/dev/null       # lspci·nvme 명령
mkdir -p ~/hv && cd ~/hv
# (H-1 1단계의 cat > hv_probe.sh <<'EOF' ... EOF 붙여 넣기)
chmod +x hv_probe.sh && ./hv_probe.sh | tee "$(curl -s -H "X-aws-ec2-metadata-token: $(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" http://169.254.169.254/latest/meta-data/instance-type)_probe.txt"
# Nitro(t3)에서만 추가로
sudo nvme list
ethtool -S ens5 2>/dev/null | grep allowance || ethtool -S eth0 | grep allowance
```

> **확인** 파일 이름이 `t2.micro_probe.txt`, `t3.micro_probe.txt`로 만들어졌습니다(IMDSv2 토큰 사용). 결과를 복사해 오거나 화면을 캡처합니다.

**4.** 비교표를 작성합니다(`ec2_compare.md`). 세 번째 열은 H-1의 VirtualBox 값입니다.

| 항목 | t2.micro (Xen) | t3.micro (Nitro) | node1 (VirtualBox) |
|---|---|---|---|
| systemd-detect-virt | | | oracle |
| Hypervisor vendor | | | KVM |
| /sys/hypervisor/type | | | 없음 |
| DMI sys_vendor / product | | | innotek GmbH / VirtualBox |
| 루트 디스크 이름·모델 | | | sda / VBOX HARDDISK |
| NIC 드라이버 | | | e1000 |
| 클록 소스 | | | kvm-clock |
| PCI에 보이는 장치 | | | 82540EM, AHCI |

> **AI 활용(선택)** 두 probe 파일을 AI 어시스턴트에 주고 "차이를 표로 정리하고 각 차이가 하이퍼바이저 구조의 어떤 차이에서 오는지 설명해 줘"라고 요청한 뒤, **원본 출력과 한 칸씩 대조**해 틀린 칸을 표시합니다. 인스턴스 ID·IP·계정 ID는 보내기 전에 지웁니다(Day 1 정보 보호 원칙).

**5.** 정리하며 답합니다: ① Xen에서 Nitro로 바뀌며 디스크와 NIC 이름이 바뀐 이유 ② Nitro에서 lscpu가 `KVM`을 보여 주는 이유 ③ t3의 allowance 카운터가 0이 아니라면 무엇을 의심해야 하는가.

**6.** 정리(필수).

```bash
IDS=$(aws ec2 describe-instances --filters Name=tag:lab,Values=hv Name=instance-state-name,Values=pending,running,stopped \
      --query 'Reservations[].Instances[].InstanceId' --output text)
echo "$IDS"                                  # 지울 대상이 맞는지 먼저 확인
aws ec2 terminate-instances --instance-ids $IDS --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output table
```

**완료 확인**
- [ ] API로 t2=`xen`, t3=`nitro` 확인
- [ ] `xvda` vs `nvme0n1`, `vif` vs `ena` 차이 기록
- [ ] Hypervisor vendor 차이(`Xen` vs `KVM`) 기록, VirtualBox와 3열 비교표 완성
- [ ] 두 인스턴스 모두 `shutting-down`/`terminated`

---

## Lab H-3  (심화) node1의 Nitro 이전 준비도 점검

**시간** 15분 · **대상** node1 · **산출물** `~/labs/hv/nitro_readiness.md`

**목표** "node1 이미지를 그대로 EC2 Nitro 인스턴스로 가져간다면 부팅·통신이 될까?"를 슬라이드 44번 점검표로 확인합니다. 실제 이전은 하지 않고, **운영 중인 initramfs는 건드리지 않습니다**.

**배경 지식**
- Nitro에서는 루트 디스크가 **NVMe**, NIC가 **ENA**입니다. 둘 중 하나라도 드라이버가 없으면 부팅이 멈추거나 네트워크가 올라오지 않습니다.
- Rocky 9의 dracut은 기본이 `hostonly=yes`라서 **지금 하드웨어에 필요한 드라이버만** initramfs에 넣습니다. VirtualBox(SATA)에서 만든 initramfs에는 보통 `nvme`가 없습니다 → 그대로 옮기면 루트를 못 찾습니다.
- 장치 이름(`/dev/sdb`)을 쓴 fstab, 인터페이스 이름(`enp0s8`)에 묶인 NetworkManager 프로필도 이전 후 깨지는 흔한 원인입니다.

**1.** 커널에 드라이버 모듈이 있는지, 현재 initramfs에 들어 있는지 확인합니다.

```bash
# node1
modinfo -n nvme ena 2>&1                        # 모듈 파일 경로 (없으면 'not found')
sudo lsinitrd | grep -E '/(nvme|nvme-core|ena)\.ko' || echo "현재 initramfs 에 nvme/ena 없음"
grep -rh hostonly /etc/dracut.conf /etc/dracut.conf.d/ 2>/dev/null; echo "(출력 없음 = 기본 hostonly=yes)"
```

**2.** 운영 initramfs는 그대로 두고, **임시 파일**로 드라이버를 넣은 initramfs를 만들어 차이를 봅니다.

```bash
# node1 — /tmp 에 만들므로 부팅에는 영향 없음
sudo dracut --add-drivers "nvme ena" /tmp/initramfs-nitro-test.img "$(uname -r)"
sudo lsinitrd /tmp/initramfs-nitro-test.img | grep -E '/(nvme|nvme-core|ena)\.ko'
ls -lh /boot/initramfs-"$(uname -r)".img /tmp/initramfs-nitro-test.img
sudo rm -f /tmp/initramfs-nitro-test.img
```

> **확인** 테스트 이미지에는 `nvme.ko`·`ena.ko`가 보입니다(커널에 `ena` 모듈이 없다고 나오면 그 사실을 기록 — 이전 전 커널 패키지 확인 필요). 실제 이전에서는 `/etc/dracut.conf.d/nitro.conf`에 `add_drivers+=" nvme ena "`를 넣고 `dracut -f`로 운영 initramfs를 다시 만든 뒤, **반드시 재부팅 검증 + 스냅샷**을 거칩니다.

**3.** fstab이 장치 이름에 의존하는지 확인합니다(Day 3에서 추가한 항목 포함).

```bash
# node1
awk '!/^\s*(#|$)/ {print NR": "$1"  "$2}' /etc/fstab
awk '!/^\s*(#|$)/ && $1 ~ /^\/dev\/(sd|vd|xvd|nvme)/ {print "위험(장치 이름): " $0}' /etc/fstab
```

**4.** 네트워크 설정이 인터페이스 이름에 묶여 있는지 확인합니다.

```bash
# node1
nmcli -f NAME,DEVICE,TYPE con show
sudo grep -H -E '^interface-name=' /etc/NetworkManager/system-connections/* 2>/dev/null
```

> **확인** `enp0s8` 같은 이름에 묶인 프로필은 Nitro(`ens5` 등)에서 적용되지 않습니다. 클라우드 이미지에서는 보통 DHCP 기본 프로필 + cloud-init에 맡깁니다.

**5.** 시간 동기화 설정을 확인합니다.

```bash
# node1
chronyc sources -n | head
grep -E '^(server|pool)' /etc/chrony.conf
```

> EC2에서는 링크 로컬 주소의 Amazon Time Sync Service(`169.254.169.123`)를 씁니다. 폐쇄망·사내 NTP 설정은 이전 시 바꿔야 할 항목입니다.

**6.** `nitro_readiness.md`에 결과를 정리합니다.

```bash
# node1
cat > ~/labs/hv/nitro_readiness.md <<'EOF'
# node1 Nitro 이전 준비도 점검 (YYYY-MM-DD)
| 점검 항목 | 현재 상태 | 이전 시 문제 | 조치 |
|---|---|---|---|
| NVMe 드라이버(initramfs) |  |  |  |
| ENA 드라이버(커널·initramfs) |  |  |  |
| fstab 장치 이름 의존 |  |  |  |
| NIC 이름 의존(NM 프로필) |  |  |  |
| 시간 동기화(chrony) |  |  |  |
| 기타(콘솔 ttyS0·cloud-init 등) |  |  |  |
EOF
vi ~/labs/hv/nitro_readiness.md
```

> **AI 활용(선택)** 표를 AI 어시스턴트에 주고 "이 서버를 EC2 Nitro로 옮기는 MOP 초안"을 요청해 봅니다. 초안의 각 명령은 Day 3 MOP 원칙(사전 스냅샷·검증·롤백)대로 **사람이 검토**합니다. AWS가 공개한 자동 점검 스크립트(aws-support-tools 저장소의 `nitro_check_script.sh`)를 쓸 때도 **내용을 먼저 읽고** 실행합니다.

**완료 확인**
- [ ] 현재 initramfs에 nvme/ena가 있는지 확인, 테스트 이미지로 차이 확인 후 삭제
- [ ] fstab·NM 프로필의 이름 의존 여부 기록
- [ ] `nitro_readiness.md` 작성(조치 칸 포함)

---

## 부록 A · EC2 출력 예시 (AWS 계정이 없을 때)

> 대표적인 형태의 예시입니다. AMI·커널·리전에 따라 세부 값(장치 번호, 버전, 클록 소스)이 다를 수 있습니다.

**t2.micro (Xen)**

```text
## 가상화 판별
$ systemd-detect-virt
    xen
$ lscpu | grep -Ei '^(model name|cpu\(s\)|hypervisor vendor|virtualization type)'
    CPU(s):              1
    Model name:          Intel(R) Xeon(R) CPU E5-2676 v3 @ 2.40GHz
    Hypervisor vendor:   Xen
    Virtualization type: full
$ cat /sys/hypervisor/type
    xen
## DMI
    Xen
    HVM domU
## NIC 드라이버
    eth0       driver=vif
## 디스크
    NAME  MODEL SERIAL SIZE TRAN
    xvda                 8G
## 클록 소스
    xen            (환경에 따라 tsc)
```

**t3.micro (Nitro)**

```text
## 가상화 판별
$ systemd-detect-virt
    amazon
$ lscpu | grep -Ei '^(model name|cpu\(s\)|hypervisor vendor|virtualization type)'
    CPU(s):              2
    Model name:          Intel(R) Xeon(R) Platinum 8259CL CPU @ 2.50GHz
    Hypervisor vendor:   KVM
    Virtualization type: full
$ cat /sys/hypervisor/type
    (/sys/hypervisor/type 없음 = Xen 아님)
## DMI
    Amazon EC2
    t3.micro
## PCI 장치
    00:04.0 Non-Volatile memory controller [0108]: Amazon.com, Inc. NVMe EBS Controller [1d0f:8061]
    00:05.0 Ethernet controller [0200]: Amazon.com, Inc. Elastic Network Adapter (ENA) [1d0f:ec20]
## NIC 드라이버
    ens5       driver=ena
## 디스크
    NAME    MODEL                      SERIAL                SIZE TRAN
    nvme0n1 Amazon Elastic Block Store vol0123456789abcdef0    8G nvme
## 클록 소스
    kvm-clock      (환경에 따라 tsc)
```

---

## 강사용 메모

- **H-1 핵심 질문**: "lscpu에 KVM이 보이는데 왜 KVM 호스트가 아닌가?" — CPUID 벤더 문자열은 하이퍼바이저가 게스트에 **보여 주기로 선택한** 값입니다. VirtualBox는 리눅스 게스트의 성능(kvm-clock 등)을 위해 KVM 호환 인터페이스를 흉내 내고, Nitro는 실제로 KVM 계열이라 같은 문자열이 나옵니다. 판별은 DMI·장치까지 함께 봐야 합니다.
- **5단계 NEM**: 수강생 PC에 Hyper-V·WSL2·메모리 무결성(코어 격리)이 켜져 있으면 VirtualBox가 NEM 모드로 동작합니다. Lab 0 사전 점검(`preflight_host.ps1`)에서 경고가 나온 PC와 연결해 설명하세요.
- **심화 6단계**는 VM 전원을 끄므로 시간이 부족하면 강사 시연으로 대체합니다. 원복을 잊으면 이후 Day 4 성능 실습(클록·지터)에 영향이 있을 수 있으니 `restore`로 확실히 되돌리게 하세요.
- **H-2**는 리전에 따라 t2가 없거나 프리 티어 조건이 다릅니다. 강사가 미리 두 probe 파일을 만들어 두면 계정이 없는 수강생과 함께 4단계부터 진행할 수 있습니다(부록 A).
- **H-3 예상 결과**: Rocky 9 VirtualBox 이미지는 hostonly initramfs라 `nvme`·`ena`가 **없는** 것이 정상입니다 — "그대로 옮기면 부팅 실패"가 이 랩의 정답입니다. Day 3에서 fstab에 UUID를 썼다면 fstab 항목은 통과합니다.
- 이 랩의 명령은 문법만 확인했고 실제 VM·EC2에서 리허설하지 않았습니다. 특히 VirtualBox 버전별 `VBoxManage` 옵션 표기(`--paravirtprovider`/`--paravirt-provider`)와 VBox.log 문구, AL2023의 클록 소스 기본값은 수업 전에 확인하세요.

## 트러블슈팅

| 증상 | 원인 | 조치 |
|---|---|---|
| `hv_probe.sh`: `lspci 없음` | pciutils 미설치 | `sudo dnf install -y pciutils` (폐쇄망이면 Day 2 로컬 미러 사용) |
| `journalctl -k` 결과가 비어 있음 | 부팅 로그 보존 안 됨 / 필터 불일치 | `sudo dmesg \| grep -iE 'hypervisor\|clock'` 으로 대체 |
| `VBoxManage` 명령을 찾을 수 없음 | PATH 미설정 | `& "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" ...` |
| `modifyvm` 실패: `is already locked` | VM이 아직 꺼지지 않음 | `VMState="poweroff"` 확인 후 재시도, 필요 시 `VBoxManage controlvm node1 poweroff` |
| 심화 후 node1 부팅이 느리거나 시계가 어긋남 | 반가상 클록 없음 | `--paravirtprovider default` 원복 또는 `.\vbox_lab.ps1 restore node1 before-paravirt` |
| `run-instances`: `Unsupported` (t2.micro) | 리전·가용 영역에 t2 없음 | `--filters Name=hypervisor,Values=xen` 으로 다른 Xen 유형 선택, 또는 부록 A 사용 |
| EC2 Instance Connect 접속 실패 | 보안 그룹·서브넷·AMI 미지원 | 기본 VPC 퍼블릭 서브넷 사용, 보안 그룹에 해당 리전 EC2 Instance Connect 대역 허용, 또는 Session Manager |
| `dracut --add-drivers` 경고: `ena not found` | 해당 커널에 ena 모듈 없음 | 결과로 기록 — 이전 전에 ENA 포함 커널 패키지 확인 필요 |

## 산출물 체크리스트

- [ ] Lab H-1 `~/labs/hv/hv_probe.sh`, `vbox_probe.txt`, 관찰값 표, (심화) `vbox_probe_none.txt` diff
- [ ] Lab H-2 (선택) `ec2_compare.md` 3열 비교표, 인스턴스 종료 확인
- [ ] Lab H-3 (심화) `nitro_readiness.md`
- [ ] (심화를 했다면) node1 `paravirtprovider=default` 원복 확인

---
[공통·Lab 0](00_공통_사용법_및_Lab0_VirtualBox.md) · [Day 1](Day1_기본조작_AI어시스턴트.md) · [Day 2](Day2_시스템관리_AI로그분석.md) · [Day 3](Day3_스토리지_네트워크_AI진단.md) · [Day 4](Day4_보안_모니터링_AIOps.md) · [Day 5](Day5_자동화_AI에이전트.md) · [부록](99_부록_FAQ_트러블슈팅.md) · [특강 AWS 하이퍼바이저](특강_AWS_하이퍼바이저_Nitro.md)
