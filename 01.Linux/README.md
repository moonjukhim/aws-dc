#

### 필요사항

- VirtualBox(https://www.virtualbox.org/wiki/Downloads)
- Vagrant(https://developer.hashicorp.com/vagrant/install)
- Kiro IDE(https://kiro.dev/downloads)
- OpenSSH 클라이언트
    ```bash
    Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
    ```
 
### 1. Virtual Machine 생성

```bash
mgmt  192.168.56.10 2 / 6GB 없음 Docker, Grafana, Python, 네트워크 도구
node1 192.168.56.11 1 / 2GB 5GB × 3 LVM, RAID 5

다음의 내용으로 virtualbox에서 리눅스를 띄울 수 있도록 vargrant를 구성하고 vm을 띄워줘.
```

### 2. 각 날짜 별 랩을 진행하기 앞서

```bash
vagrant snapshot save mgmt day2     # mgmt만 저장
vagrant snapshot save day2          # 두 VM 모두 저장
vagrant snapshot list               # 목록 보기
vagrant snapshot restore mgmt day2  # 되돌리기
vagrant snapshot delete mgmt day2   # 삭제
```

```bash
# Ubuntu
uname -r                                          # 지금 부팅된 커널 버전
cat /proc/cmdline                                 # 이번 부팅에서 커널이 받은 인자
grep -E '^GRUB_(DEFAULT|TIMEOUT|CMDLINE_LINUX)' /etc/default/grub   # 기본 부팅 항목과 인자 설정
sudo grub-editenv list                            # 저장된 기본 항목(saved_entry), 비어 있으면 첫 항목
ls /boot/vmlinuz-* /boot/initrd.img-*             # 설치된 커널과 initramfs
```

##### 2.1 

```text
부팅시 shift 키를 길게 누름

GRUB 편집 기본 조작
1. 메뉴에서 첫 항목 Ubuntu, with Linux 5.15.0-208-generic에 둡니다.
2. e를 누릅니다.
3. ↓ 키로 linux /boot/vmlinuz-...로 시작하는 줄로 이동하고, Ctrl-e로 줄 끝으로   갑니다. 줄이 길어 다음 줄로 넘어가 보여도 한 줄입니다.
4. 한 칸 띄고 인자를 입력합니다. 필요하면 console=ttyS0를 지웁니다.
5. Ctrl-x(또는 F10)로 부팅합니다. 이번 한 번만 적용되고 저장되지 않습니다.

6. grub> normal
```

#### 2.3 SONiC-VS·ONIE 점검

```bash
id -nG
sudo usermod -aG docker vagrant 

docker pull netreplica/docker-sonic-vs:latest

sudo apt update
sudo apt install -y docker.io
sudo systemctl enable --now docker



```

```bash
docker exec sonic-d2 sh -c 'printf "#!/bin/sh\nexec \"\$@\"\n" > /usr/local/bin/sudo && chmod +x /usr/local/bin/sudo'
docker exec sonic-d2 show ip interfaces

docker exec sonic-d2 config interface startup Ethernet0
sleep 3
docker exec sonic-d2 show interfaces status Ethernet0
```