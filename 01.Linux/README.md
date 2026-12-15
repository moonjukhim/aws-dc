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


