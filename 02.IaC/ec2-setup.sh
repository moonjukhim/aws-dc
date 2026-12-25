#!/usr/bin/env bash
# 이미 만들어진 EC2(Ubuntu)에 트러블슈팅 랩을 설치한다. CloudFormation과 AWS CLI가 필요 없다.
# 사용법: sudo bash ec2-setup.sh help
set -u
LAB=/opt/lab
say(){ echo "$*"; }
die(){ echo "오류: $*" >&2; exit 1; }
usage(){ cat <<U
사용법: sudo bash ec2-setup.sh <명령>
  a <host-b 사설 IP>         이 EC2를 host-a로 설치 (랙 랩 + 오버레이 랩)
  b <host-a 사설 IP>         이 EC2를 host-b로 설치 (오버레이 랩)
  rack                       EC2가 한 대뿐일 때 랙 랩만 설치
  precheck [상대 사설 IP]    아무것도 바꾸지 않고 준비 상태만 점검
  remove                     랩 삭제 (설치한 패키지는 남김)
  a 또는 b 뒤에 --force      기존 br-int, vm1, vm2를 지우고 설치
U
}
root(){ [ "$(id -u)" = 0 ] || die "sudo로 실행하세요."; }
CMDS="ip bridge tc ping arping tcpdump iperf3"
missing(){ local c; for c in $CMDS ${1:-}; do command -v $c >/dev/null || printf '%s ' $c; done; }

WARN=0; BAD=0
r_ok(){ printf '  [ OK ] %s\n' "$*"; }
r_warn(){ printf '  [주의] %s\n' "$*"; WARN=$((WARN+1)); }
r_bad(){ printf '  [FAIL] %s\n' "$*"; BAD=$((BAD+1)); }

precheck(){ # precheck 상대IP(없으면 랙만)
  local peer=${1:-} m miss="" mods="bridge 8021q bonding veth sch_netem sch_tbf" rt dev mtu
  WARN=0; BAD=0
  say "준비 상태를 점검합니다."
  . /etc/os-release 2>/dev/null
  case "${ID:-}" in
    ubuntu) r_ok "운영체제 ${PRETTY_NAME}";;
    debian) r_warn "운영체제 ${PRETTY_NAME}: Ubuntu에서만 검증했습니다";;
    *) r_bad "운영체제 ${PRETTY_NAME:-알 수 없음}: Ubuntu가 필요합니다";;
  esac
  [ -n "$peer" ] && mods="$mods openvswitch vxlan"
  for m in $mods; do modinfo $m >/dev/null 2>&1 || miss="$miss $m"; done
  if [ -z "$miss" ]; then r_ok "커널 모듈"; else r_bad "커널 모듈 없음:$miss -> sudo apt install linux-modules-extra-$(uname -r)"; fi
  if [ -n "$peer" ]; then
    [[ "$peer" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "상대 호스트의 사설 IP를 입력하세요: $peer"
    rt=$(ip -4 route get "$peer" 2>/dev/null | head -1)
    dev=$(grep -o 'dev [^ ]*' <<<"$rt" | cut -d' ' -f2)
    if [ -z "$dev" ]; then r_bad "$peer 로 가는 경로가 없습니다"; return; fi
    [ "$dev" = lo ] && die "$peer 는 이 EC2 자신의 주소입니다. 상대 호스트의 사설 IP를 입력하세요."
    if grep -q ' via ' <<<"$rt"; then r_warn "상대가 다른 서브넷에 있습니다. O5와 O9의 결과가 워크북과 다릅니다"; else r_ok "같은 서브넷 (인터페이스 $dev)"; fi
    mtu=$(cat /sys/class/net/$dev/mtu)
    if [ "$mtu" -ge 1550 ]; then r_ok "MTU $mtu"; else r_bad "$dev 의 MTU가 $mtu 입니다. 1550 이상이어야 합니다 (EC2 기본값 9001)"; fi
    if ping -c3 -i0.3 -W2 "$peer" >/dev/null 2>&1; then r_ok "상대 호스트 ping"; else r_bad "상대 호스트 ping 실패 -> 보안 그룹에서 ICMP 인바운드를 허용하세요"; fi
    say "  UDP 4789는 두 호스트를 모두 설치한 뒤 'overlay-lab.sh check'로 확인합니다."
  fi
  if [ $BAD = 0 ]; then say "점검 결과: 진행할 수 있습니다 (주의 ${WARN}개)"; else say "점검 결과: 먼저 해결할 항목 ${BAD}개"; fi
}
packages(){ # packages 추가명령 패키지...
  local need; need=$(missing "$1"); shift
  [ -z "$need" ] && { say "필요한 패키지가 이미 설치되어 있습니다."; return; }
  say "패키지를 설치합니다 (없는 명령: $need)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=300 update -qq && \
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq iproute2 iputils-ping iputils-arping tcpdump iperf3 "$@" >/dev/null || \
    die "패키지 설치 실패. EC2에서 인터넷(또는 apt 저장소)에 나갈 수 있는지 확인하세요."
}
foreign(){ # 이 랩이 만들지 않은 구성이 있는가
  [ -f /run/overlay-lab/env ] && return 1
  ip netns list 2>/dev/null | grep -qE '^vm[12]\b' && return 0
  command -v ovs-vsctl >/dev/null && ovs-vsctl br-exists br-int 2>/dev/null
}
envfile(){ # 워크북에서 쓰는 변수
  local dev; dev=$(ip -4 route get "$2" | grep -o 'dev [^ ]*' | head -1 | cut -d' ' -f2)
  cat > $LAB/lab.env <<V
export ROLE=$1
export PEER=$2
export DEV=$dev
export MYIP=$(ip -4 route get "$2" | grep -o 'src [^ ]*' | head -1 | cut -d' ' -f2)
export MTU=$(cat /sys/class/net/$dev/mtu)
V
}
install_host(){ # install_host a|b 상대IP [--force]
  local role=$1 peer=${2:-} force=${3:-}
  [ -n "$peer" ] || { usage; exit 1; }
  # 다시 설치할 때는 실습 중 바뀐 MTU부터 되돌린다
  [ -x $LAB/overlay-lab.sh ] && [ -f /run/overlay-lab/env ] && $LAB/overlay-lab.sh down >/dev/null
  precheck "$peer"; [ $BAD = 0 ] || exit 1
  if foreign && [ "$force" != --force ]; then
    die "기존 실습의 br-int 또는 vm1, vm2가 있습니다. 지워도 되면 끝에 --force를 붙여 다시 실행하세요."
  fi
  packages "ovs-vsctl ovs-ofctl" openvswitch-switch
  extract
  $LAB/overlay-lab.sh up $role "$peer" || exit 1
  envfile $role "$peer"
  if [ $role = a ]; then say "랙 랩을 만듭니다 (10초쯤 걸립니다)."; $LAB/rack-lab.sh up || exit 1; fi
  say; say "설치 완료: 이 EC2는 host-$role 입니다. 새 세션마다 아래 두 줄을 먼저 실행하세요."
  say "  cd $LAB"; say "  source lab.env"
}
remove(){
  [ -x $LAB/overlay-lab.sh ] && [ -f /run/overlay-lab/env ] && $LAB/overlay-lab.sh down
  [ -x $LAB/rack-lab.sh ] && $LAB/rack-lab.sh down
  ip addr del 192.168.50.2/32 dev lo 2>/dev/null; ip route del 192.168.50.2/32 2>/dev/null
  rm -f $LAB/rack-lab.sh $LAB/overlay-lab.sh $LAB/lab.env; rmdir $LAB 2>/dev/null
  say "랩을 삭제했습니다. 설치한 패키지는 그대로 있습니다."
}
extract(){
  mkdir -p $LAB
  base64 -d <<'X' | gunzip > $LAB/rack-lab.sh || die "파일이 손상됐습니다. 다시 복사하세요."
H4sIAAAAAAAC/607f3MTV5L/61P0CoElZ2VpRiYLFmbPm5A66iBQC2z2CljXaDzCc5ZGYkayzRpv
mURQDngvzq0dDLGJqJjlRzm1jm1YU0v2vo9n9B2uu9+b0YwkG8gt5bJn5r3Xr393v37NoV9k6o6d
KZhWxrAmoaA547FD4D56AN7ddW+14b1egdbdXfe7DXd3ybs731q4jaPPIXnGtOrTYBm1qYo9AZZW
Npyqphuwt7vpbq6kEIj3+Yb38Lm7tTwETn2sAgMZW9Mn0iWtMOCMw7hRqsYcowbpeuz8J78f5rHY
p+c+PnVhOK5XbANqFVuhXyo49qRCv/gpF49duDhy8dRwxq5bAcjYhX8/99lwNnZ25PcfjVw4Nawo
sdjF0xfPnBpOxuMxiHuNVXerAa2vNpAacO+tew93+Pv92+7TW61bG9BaeNb6/O/g3Vn07q3z0PJj
r7GLbIDfnRn5FLyVda+x7jWXaYxY0hTL7s8jlWKKO99w136icRdnru207m26uwty7NW8t/YG2UnD
Z0Y+Og/ui2fuX1ajAxcu4vfXjdaDVa/xY+vBkvt4Fby13dbyKpxRwf3+WWupwbg9WnFf/MNdXAVe
gd+Jqt0F968b3tO5KGFnL16KbrK3tUDI3d31vn2GD3Dhd6dDHOkcPX0evPWv3e2X8VTswn+ePX/x
3FnJU5LI3uYc7G1+7T1aRMELkprQuvPSu9ekxe6tu3tbbxC4e3cJ8NvedpNWuH9Z977Z8R6gRr10
783j+IAP0Lu/iLIC78Gu+2qOyHc/X8EltD4E9u4iUorAgIZuLfE+uzsIh761lp93AHWfvCGdRtjg
fTHPTL2/ube12fpmHgG7f95EOA+8NURsYc67/4O3tsI690voYIb3YC6Ehbc8D+5ieC/W1r2Xi97W
DrS+bbDOMuXNZe+LWyhI2op02H260AUbkXPv/S+KDwHfjTKG4bYlKvTQW2uAu7m090+k7X/WxV4I
dj/8eF+iUSLz6HaUSQpR7W7vukvPofVwwWs0AaW7yuJCsX69SAhIEkJ7rL1BOYG7sijobNBbN2PY
oTQbyBeGh+JrriOlJK2Qn2HjJDTIvB6ttJZ+oi1aX/3g/XUNRRXliY8DgltcQVhEu09GZL13/0v3
4Y+t5RVkOPsT0oa9Hze97UVS3Q4u7G2/Ea6G3JeQStW0rsl9pLaQmqBr++5LJurOY9bJ5/PeqydR
aDkeQO1/sitVi8ALzBEhkjWacVtfGT0iQHgcKeZAZKtv2CC2d7qEh+g++hrlA6RRQvGU99wbzTs2
ZhrJ1AwY+ngFPcgKrl0ZgkR/HE4eUfNgTJs1UPIwSxHi9i46L2ms7ovbbvM12vd665svB4BdMW3v
Pt+RY+5XDfBerbrNJzGLdihVdK0EljOcQHjOuFms5eEyJGglDIMCV+HIEYkGwOWE5VwlNPJgVink
WA7iYugQT2DkwME4Pv1bnBCLWYYxhhvEcBV+TJpjGF9ScYSZRZg3bwJSCHG7UqnB3qsFdKusYMsN
7+FSSAoUrthJMEHELIwDD5eI2RJzHcqm4wyTG4RixcZ30yLkCrY5dg1Dl85KA5rNf2p6daxeruYB
o6BeKZc1C9GahIQOJzNjxmTGqpdKhJyAmaA/OBin+ZbBpKT/COJ7PESGd/8OGZ3g8BAPx0hnXq8k
LxXqVq2e+dgomJqVkgFYq9YQTaem4W5m1a7Ua4aKD/WaWXLSjKj/EsU7HpuNoeydmkOiC0RQwi9w
E67ZRhXS1yH+h8QMimOWYveVAkuDhIGxmVWK1weoYwohTPNO26jBffbGa85BX49soV7tI3fXJRCW
ua4VSqy3h4AfpXKOSIcyIt9/I99/gxxFIkqmNQHa2BgyVo1LkoRCKXEo1+pwPJvNQu1G1YBJozYO
VcOwOc/BWYPRBbnQgoBC6aq/WMNIzogvPENbUoYSKqQhkRtCIIiIhSBwPx8fSogYnzpqC43lOscG
aQwFUp5wpsyaPi7o9t8kqZQVeA830Yd786voXXmjhBIhu2BL6qTOBoj7WQQHzacLGKvBm1/pkJX3
j3W3sUiuSi7n0D9PQmo9WOaUJWw1kd2JkM7dJ0uaNVo0SzXDJs1TxIcxo6jVS7XR6iQachauICT8
59Sqo6jFNQOnVW2zYpu1G4BsRUOc0uwxXFXSboCKwsAks1QZrZkoNAVfy9r0qIabfYjP+Bc3Csay
+yEZCJa5XsOcc6LtwCbz3YsQkbLmIB20PM/eYZK8g5JFlNgF8JIQ3SwO9AO0lAhNTArLJ+XWdN1w
2O7ettFboeaA2YiOQbt2zRhj06lWFKFAlGyTNKsVu5bWxzXLMkpscU/nMPhQ/inSVXKLey83UKeZ
YZyj+0gh33G9Amrbq5GpFdkVK+SEj2XVgZw2BlfzUBs3LBZnBxDCmoAI5aigpyxXxoxgZdk0yxWL
pVnS9OqoTWpQRDbAdNmsjY7j+WW0WimZ+g0cv2HYuQ8GcRej5BjvsVlBQ/7pRnoaZRfa8KAdimbb
gDiH4uzsHawHNyWFP9h8hLZVhTZVSZuqqPqq1KYISawZVRyYsvL7jEmtQcKDCNNjIvElrPwAQhfF
TBpVsmgRdIar+e6X3A6myHS8oTwPCXebO63lJrjLC3uvFzjnWJjDk0JAkwkOPjslA4OIKoOpSQQm
ko5xHS0mRTiy7DBZSNLwNA1HT4i+WU37BiCoGK9MCQpTDEBGqlMYYdh7JCmCGRay/2bJ0Gx6SPXB
iRMn4gmMsyjOgm1oE2JvRlDBZ8mwYqnujOeD75QSoY/3mqvtfNbbWnG/o4yr2fpqB+2Gqd+e29v6
ic8GZ0c+gtZtOgLQyZq05XXD+3YuxpDbLmZaCP1AojFApnXo43xJgZOQcW44Gb2kOU4Gw1QG3UNG
8CXDwPvCFtp2NbF6VWROMlZjBkZaFIiqDNNSQGVCRnIaDVO5HqgxR0pHHx/FfY0yP9UKRcYULQtz
joIBiXL3/gi4PDFm2pCuYhZIx3u5FdOd4LJAoAhBBkLmywF4um18mP88aqAMWv+9Quk7nt4jITgu
3QAuCSt7qSJUXA4h//RaCXVlinYaMKuTHw7oFas4gKnTwJjpUJYxSl+HlY4JMmJ1TpKRi+CL6YP4
a1QGrOFs+2uwi12V4bBr1N8iPCPqcjsIJL9MAuqcFjBe5g6sXoPZ4x/m299Y244px9XoNxUUVT12
LIbLRcrFa6uKmF+vomcBjpX+QF6++uMdC1UBtHuhGlqoRhYKN0RJGQ/RU2STjg9iRqxjuSJqS6i1
GEHDA2owgBiRs5MBiH0lD0VyKeYuPtnkILPqUDbb/lH+xcEsMAvCWmLIniCCFvv66SAO9BrzswdC
PhQJuqYK6qKxIOAV8jUnDsyCie0gwSNKVu6uRkAy6vvxS+2AP8ili17wBzmlssT4O8PPxcJcDPIy
aTisd73yKMoGOZFC/2CUiuHpYV3gB5rLZwWCgAv2QQVHxAGD9mHQHVBpHUNVsgP4k5geUDLqIKMj
IPfCghgg92VZBZLlWd2+LeKLlIgOdOxPPwECUm/ak/lEKdnFLgrZpYVW+pDVfSCrPmQh6dDkd4Wc
6wFZxd+5XpBzb4OsCsgiwaG4yPUI/+i6PocB211cDKV1ffq4oU/0cemAKzYYe261vlilk1R3Wjcb
I+PsHenbEa8d7ciNy2jXI37bZUjbRRk8OZwXbD6p6Jpj8NEBI7mSEple1BjRTNlN5GOgBhOwhHEd
g5geqD/6XuDCiQjtpQqqcy57mFblglVhuyF8aSGCJ7MRnqBrlg9ezlKzHacUBD94IHjCS6ykuUdT
B23iz1V67PJhiv18KPenr79KYVrbWqFrAC6xb+/gC8kTc7zW8k6oerm3SQk/Hfpp+Gg2O1EwaxlH
KMMqnqD4EIWFWlHFl2lJ2H67WO5zHFMo4NggoUKhbmOQyKkTGBcwg8X4cDRbdg6Gpb4/rEAdozln
cAghdoow62eiXdsmqu+1ra/N0mXB23Pfg4oK7UJBtgNk6IihHG0fMQBm4GceMdDk2sWw9hGjgLY9
wSeMXmcN/4wRHCRCaErvJ0txWGBLFyjLz0F6CgYhfVrEuMAHHj8eLiaqJ48opL7Hehp8J5+CIgqb
0PGea0jWlAIoKMD8fkD9HIHAKNnUfoEJjdx3OAq7JI4ggk5dgfRnSsi3Q9jXtQ+K8JZgksmpgceP
TA8x9JJkaCcvlV6sNBxNZ79aNKff2a9iGa+3Vw17LzKQd3aj6ju5UeWd3WinazzIjXa63Le49NC0
tn+Vua/0rf8i8w7bjQimWCygy4S8uIzI4vdDfG8tHDjd2Hp3/sy3Euyb8Q5gB5+S/hn+8SYd4O+L
Sy1ZZr/3bG+7kerpZAMZSWHuP0F44f+vd/XBSe8a9pqS4oTzM8yfz3RvdwHvZuFC9QP7btspId/b
TsPJpGWY18ZFmSWUbYbt8JOR02cu4JV/hdOccJkx6xcYiTSrVoQ+ukM59x94d3LYuWL1cYk9z1XB
8AwCGJ0htkgkk/zwgZLCUFE0aXf02qL2zmVX6brQlZiYNrIDw6qrGr7dCe5J+go3aoYDRbtS7stD
ZQISv+Y6v7jKoARSVGGEHpOKIN+gADp+80kGwEN/R2FoCKUj/vJhWhmqy+P4kH9IVoaCL+K87U9R
gyn4lJN/B0NnosTM9OGh/lmSS7pgt0MfDRzqHwpFPjhz7rNTvx29dJ5imz3cNkwi1MbOBwX8LoHO
i1/wr0zu36YqTRX5LjUncNg6HZWJx1m1M0pEme0YeMNmYRTODPTDleTlbPr4wNX+K6nDgE0qE1zw
cZyB/swVJVPtQ6HiZjPVoTSCn22XrGeqhwf6Z0mhaFtfpZAQRdAh7l3bt/LcOeI+aULSW8Nr5Zdc
9F1bSPmqFoaZxpPGUYIpFeBAeEcPg/u3XbrgTnq7j/FogXyvzh4mwEWTCrM+qxQpBrwaHbmGj9c0
lCWc/hgvnvwJ2tQE9GVG9Jo5aUB4klWsZGaKw8osFI8cyUSWZ2bYSvAKIU93wLN9kMFSni6Ki6Ly
x3+zqSuJ+L5jiGhhuAOP85pds1D1zmo6jIgzcrDZ4Ns2k5e8GkkoJ66M6b0Qh1+gD8gORX/CzFZB
IMF9OB3NDrITZO/vu+73r/0r941XWFWMB6z2fV56LGQL5FZ9O6hAHznmUbpOAdK+q/2kZoWfX8IO
QOt+bumnln3ECL2Nl67VDqgAB0Ezwr54G9tsPMLK4Dae3nXB2g5WtluQKE4SDr8Eb/MZBkzfshXk
LSRbKw3v0YY/lJgpzOLnVJurzIse2KOXyhDKmEGbupOxp0eFETupUN5c+JkgmAvo4QtpLZVis1S7
dIWhhgxztdla3Wk3mfiH/WQAplp1mC6OEkLVQmWOkAKmTwqrT0qt474PjKvxdhVGxhY1FFvSZ0lZ
0g4cO/4rNQL5PUJOFw5ecxGzI8CzqducR3WHJHWOUbAPyUjYrkyhCyLmTXEKLaqE+3rkwC6uXCZ7
GEl/oqWLQ+iTr/aRvybNS9fxaUpHIUR0UwlLIwfQ3aDGfV3scrG+QjpIdysRnUvMaIGy9RSKAO3z
Q4qhc6vIarXXavVdV+dCNaZgdS5YrR68WgnXtqKoM5gkA+GKBHb9PdzErk0mnQNbgrOISJokKlvY
EIctQkNBuxdrtR+8olMSMwyEeIqp8w/ui+f+/YoMSdFt6J5wUiuZ1JoDlzkOKkNpCq1/gj+we/wg
AVcDN4NJXPqaEXY89AXrwQnZ3hlugnkzJ+953K15qs2g+JU/+RNDjVKUX+l12zasmji+1WSxLMMn
uUhJbTZmWv9l6DW/k4jbb5JydUr24AR9Urh9Ew8Sj554y00uDTWXsYOCGs6wvY3LhTi6M4/XntjR
GWq4ymOODNFtMURiN20ieujlbehbCN+8X5akezsHmxl8mk6cuBQ7uPP2hGgYOomb4f4d/+iMJCpT
SbqZ/Nsu0jVPURBbuQIaOOBQphpZKvr7ZMmTvMne1hzlsdQmFJ3InIKQ5F48dx+vMfFYDEEEWZIn
o7O/f4PCxDnX6+YfO3De2KHut9VGdG5SKgRJZP7Z3us5Qpvp5x6Zk3BZMOIqtLvZEO2v8WBIsvtx
EztPo61tkBQTh2R9NsUX/9MdLPTDHONCd/ykD5gNClB804sdfPc3EEtWkO2X2FDBZfopq4cwPv8B
T6SxSyRovTw2zJZDzdOzsnGOVBFvuYyYKEjgHC5J0JSb6fGbaZ6cAlYSOj+RPFKdRTDfXrgUFpyJ
DqtjA/I8lDDJaLmj+nLCvDorm9MIYB2hU6dXXh75iA7/i7h+ChXOG5KgaDsnLWOF8tfJzrG8+ErD
rBpdw+xUAneC/YFstkBdhWLTy20tSyjYROiToDAJ0oC5LxkbjXfQasi3yTZnOQs3J53rRo0Ohr8d
+fTjc2cPS/aJE6KPhP72DfQwGt9iR8gus2jzn94y9d7cQnUEXOq9FqXj0AVD532C1DJKIvpQJ/vC
ng8pwE89CfB9GrVfpi2R4oWcKxsStZkLbeamjnAnS1yWTbuZrYeYjVRiz5tQdL9dMS4LFUqeTQh7
ISMeWJRtxLVGEXo4vkCrGGpEnQ5iEzPDGe/ixbQwLDQqCk/SvvFheBiw/RWz8ng/BaigzSDiB+LS
FAUzRJA91CPAJqZDLiaCsWxyb66Tn6VjD4I8f0HBZtDpQxDvaHuVl0D0fzUgnbYqti5jdM9pojUW
qxZIeL/vB/xe3nyMyimx/wNcEdwoBjIAAA==
X
  base64 -d <<'X' | gunzip > $LAB/overlay-lab.sh || die "파일이 손상됐습니다. 다시 복사하세요."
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
X
  chmod +x $LAB/*.sh
}
main(){
  case "${1:-help}" in
    a|b) root; install_host "$@";;
    rack) root; precheck; [ $BAD = 0 ] || exit 1; packages ""; extract; rm -f $LAB/overlay-lab.sh; $LAB/rack-lab.sh up && say "랙 랩 설치 완료: cd $LAB";;
    precheck) precheck "${2:-}"; [ $BAD = 0 ];;
    remove) root; remove;;
    *) usage;;
  esac
}
main "$@"
