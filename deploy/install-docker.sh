#!/bin/sh
set -eu

repository_raw="https://raw.githubusercontent.com/qwernot/CM/main"
install_dir="${CMSINGBOX_DOCKER_INSTALL_DIR:-/opt/cmsingbox-docker}"
container_ip="${CMSINGBOX_IP:-}"

valid_ipv4() {
  printf '%s\n' "$1" | awk -F. '
    NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i < 0 || $i > 255) exit 1 }
  '
}

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 root 运行，或在命令中加入 sudo。" >&2
  exit 1
fi
if [ -z "$container_ip" ]; then
  echo "必须设置 CMSINGBOX_IP，它应是局域网内、DHCP 地址池外的空闲 IP。" >&2
  exit 1
fi
if ! valid_ipv4 "$container_ip"; then
  echo "CMSINGBOX_IP 不是有效的 IPv4 地址: $container_ip" >&2
  exit 1
fi
if [ ! -c /dev/net/tun ]; then
  echo "提醒：宿主机没有 /dev/net/tun，默认 TUN 可能无法启动；先检查内核支持，勿通过删除系统网络服务解决。" >&2
fi
if ! command -v curl >/dev/null 2>&1; then
  echo "缺少 curl，请先安装 curl。" >&2
  exit 1
fi
if ! command -v ip >/dev/null 2>&1; then
  echo "缺少 iproute2，无法自动识别网络。" >&2
  exit 1
fi
if ! command -v docker >/dev/null 2>&1; then
  echo "未检测到 Docker，正在安装 Docker Engine..."
  curl -fsSL https://get.docker.com | sh
fi
if ! docker compose version >/dev/null 2>&1; then
  echo "需要 Docker Compose v2 插件。" >&2
  exit 1
fi

parent="${CMSINGBOX_PARENT:-$(ip -4 route show default | awk 'NR==1 {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')}"
detected_gateway="$(ip -4 route show default | awk 'NR==1 {for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')"
gateway="${CMSINGBOX_GATEWAY:-${detected_gateway:-192.168.1.1}}"
subnet="${CMSINGBOX_SUBNET:-$(ip -4 route show dev "$parent" scope link | awk '$1 ~ /^[0-9]+\./ && $1 ~ /\// {print $1; exit}')}"

if [ -z "$parent" ] || [ -z "$gateway" ] || [ -z "$subnet" ]; then
  echo "自动识别网络失败，请设置 CMSINGBOX_PARENT、CMSINGBOX_GATEWAY 和 CMSINGBOX_SUBNET。" >&2
  exit 1
fi
if ! valid_ipv4 "$gateway"; then
  echo "网关地址格式无效: $gateway" >&2
  exit 1
fi
subnet_base="${subnet%/*}"
subnet_mask="${subnet#*/}"
if [ "$subnet_base" = "$subnet" ] || ! valid_ipv4 "$subnet_base" || ! printf '%s' "$subnet_mask" | grep -Eq '^([0-9]|[12][0-9]|3[0-2])$'; then
  echo "网段格式无效（示例 192.168.1.0/24）: $subnet" >&2
  exit 1
fi
if ip -4 addr show dev "$parent" | grep -q "inet ${container_ip}/"; then
  echo "CMSINGBOX_IP 不能与宿主机 IP 相同。" >&2
  exit 1
fi
if [ "$container_ip" = "$gateway" ]; then
  echo "CMSINGBOX_IP 不能与网关 IP 相同。" >&2
  exit 1
fi
existing_container_ips="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' cmsingbox 2>/dev/null || true)"
is_same_container_ip=0
for existing_ip in $existing_container_ips; do
  if [ "$existing_ip" = "$container_ip" ]; then
    is_same_container_ip=1
    break
  fi
done
if [ "$is_same_container_ip" -ne 1 ] && command -v ping >/dev/null 2>&1 && ping -c 1 -W 1 "$container_ip" >/dev/null 2>&1; then
  echo "地址 ${container_ip} 已有设备响应，请换一个空闲 IP。" >&2
  exit 1
fi

network_name=""
for network_id in $(docker network ls -q); do
  network_driver="$(docker network inspect "$network_id" --format '{{.Driver}}')"
  network_subnets="$(docker network inspect "$network_id" --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}')"
  network_gateways="$(docker network inspect "$network_id" --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}')"
  network_parent="$(docker network inspect "$network_id" --format '{{index .Options "parent"}}')"
  subnet_matched=0
  for candidate_subnet in $network_subnets; do
    if [ "$candidate_subnet" = "$subnet" ]; then
      subnet_matched=1
      break
    fi
  done
  if [ "$network_driver" = "macvlan" ] && [ "$subnet_matched" -eq 1 ] && [ "$network_parent" = "$parent" ]; then
    network_name="$(docker network inspect "$network_id" --format '{{.Name}}')"
    network_gateway=""
    for candidate_gw in $network_gateways; do
      case "$candidate_gw" in
        *.*.*.*) network_gateway="$candidate_gw"; break ;;
      esac
    done
    if [ -n "$network_gateway" ] && [ "$network_gateway" != "$gateway" ]; then
      echo "已有 macvlan 网络 ${network_name} 的网关为 ${network_gateway}，将按该网络配置复用。"
      gateway="$network_gateway"
    fi
    break
  fi
done
if [ -z "$network_name" ]; then
  network_name="${CMSINGBOX_DOCKER_NETWORK:-cmsingbox_lan}"
  if docker network inspect "$network_name" >/dev/null 2>&1; then
    echo "Docker 网络 ${network_name} 已存在但参数不兼容，请通过 CMSINGBOX_DOCKER_NETWORK 指定新名称。" >&2
    exit 1
  fi
  docker network create --driver macvlan --subnet "$subnet" --gateway "$gateway" --opt "parent=${parent}" "$network_name" >/dev/null
else
  echo "复用已有 macvlan 网络: ${network_name}"
fi

mkdir -p "$install_dir/data"
had_compose=0
had_env=0
[ ! -f "$install_dir/docker-compose.yml" ] || { cp -p "$install_dir/docker-compose.yml" "$install_dir/docker-compose.yml.rollback"; had_compose=1; }
[ ! -f "$install_dir/.env" ] || { cp -p "$install_dir/.env" "$install_dir/.env.rollback"; had_env=1; }
trap 'rm -f "$install_dir/docker-compose.yml.rollback" "$install_dir/.env.rollback"' EXIT HUP INT TERM
curl --retry 5 -fsSL "${repository_raw}/deploy/docker-compose.auto.yml" -o "$install_dir/docker-compose.yml"

container_image="${CMSINGBOX_IMAGE:-darkver8/cmsingbox:latest}"
umask 077
{
  printf 'CMSINGBOX_IP=%s\n' "$container_ip"
  printf 'CMSINGBOX_PARENT=%s\n' "$parent"
  printf 'CMSINGBOX_SUBNET=%s\n' "$subnet"
  printf 'CMSINGBOX_GATEWAY=%s\n' "$gateway"
  printf 'CMSINGBOX_DOCKER_NETWORK=%s\n' "$network_name"
  printf 'CMSINGBOX_IMAGE=%s\n' "$container_image"
} > "$install_dir/.env"

cd "$install_dir"
previous_image="$(docker inspect --format '{{.Image}}' cmsingbox 2>/dev/null || true)"
rollback_docker() {
  if [ "$had_compose" -eq 1 ] && [ -f "$install_dir/docker-compose.yml.rollback" ]; then
    cp -p "$install_dir/docker-compose.yml.rollback" "$install_dir/docker-compose.yml"
  fi
  if [ "$had_env" -eq 1 ] && [ -f "$install_dir/.env.rollback" ]; then
    cp -p "$install_dir/.env.rollback" "$install_dir/.env"
  fi
  if [ -n "$previous_image" ]; then
    docker image tag "$previous_image" "$container_image"
    docker compose up -d --force-recreate || true
  fi
}
docker compose pull
if ! docker compose up -d; then
  rollback_docker
  echo "新镜像启动失败，已尝试恢复旧镜像。" >&2
  exit 1
fi

# macvlan 默认隔离宿主机；创建 shim 后，宿主机也能访问容器独立 IP。
shim_name="cmsingbox-shim"
if ip link show dev "$shim_name" >/dev/null 2>&1; then
  shim_parent="$(ip -o link show dev "$shim_name" 2>/dev/null | sed -n 's/^[0-9]*:[[:space:]]*[^@]*@\([^:]*\):.*/\1/p')"
  if [ -n "$shim_parent" ] && [ "$shim_parent" != "$parent" ]; then
    ip link del dev "$shim_name" >/dev/null 2>&1 || true
  fi
fi
if ! ip link show dev "$shim_name" >/dev/null 2>&1; then
  ip link add "$shim_name" link "$parent" type macvlan mode bridge
fi
ip link set "$shim_name" up
# 宽松模式反向路径校验，避免 rp_filter=1 的宿主机丢弃经 shim 返回的本地健康检查包。
if [ -w "/proc/sys/net/ipv4/conf/${shim_name}/rp_filter" ]; then
  printf '2\n' > "/proc/sys/net/ipv4/conf/${shim_name}/rp_filter" || true
fi
if [ -w "/proc/sys/net/ipv4/conf/${parent}/rp_filter" ]; then
  printf '2\n' > "/proc/sys/net/ipv4/conf/${parent}/rp_filter" || true
fi
ip route replace "$container_ip/32" dev "$shim_name"

healthy=0
attempt=0
while [ "$attempt" -lt 30 ]; do
  if docker exec cmsingbox /usr/local/bin/cmsingbox -healthcheck >/dev/null 2>&1 ||
     curl --noproxy '*' --max-time 3 -fsS "http://${container_ip}/healthz" 2>/dev/null | grep -q '^cmsingbox:'; then
    healthy=1
    break
  fi
  attempt=$((attempt + 1))
  sleep 1
done
if [ "$healthy" -ne 1 ]; then
  rollback_docker
  echo "新镜像健康检查失败，已尝试恢复旧镜像。" >&2
  exit 1
fi

echo
echo "CMSingBox Docker 容器已启动"
echo "管理地址: http://${container_ip}"
echo "HTTP/SOCKS5: ${container_ip}:2080"
echo "初始账号: admin"
echo "初始密码: admin"
echo "首次登录后请立即修改密码；公网环境请务必在设置中开启代理认证。"
echo "日志命令: cd ${install_dir} && docker compose logs -f --tail=100"
