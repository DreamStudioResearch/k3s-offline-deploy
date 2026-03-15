# 部署记录（2026-03-15）

## 1）环境与节点映射

- Proxmox 主机：`192.168.15.152:8006`
- VM 列表：
  - `k8s-node-1` / VMID `104` / IP `192.168.15.230`（server）
  - `k8s-node-2` / VMID `105` / IP `192.168.15.117`（agent）
  - `k8s-node-3` / VMID `106` / IP `192.168.15.150`（agent）
- 系统：Ubuntu 22.04.5 LTS

## 2）k3s 部署结果

- k3s 版本：`v1.34.5+k3s1`
- 节点状态：全部 `Ready`
- kubeconfig 路径：`./kubeconfig-k3s.yaml`（相对于项目根目录）

## 3）过程中遇到的问题与处理

1. 系统盘过小：
   - 初始根分区约 `2G`，使用率 `99%~100%`。
   - 处理：
     - 在 Proxmox 将 3 台 VM 磁盘扩到 `20G`；
     - 在 VM 内执行 `growpart + resize2fs` 完成扩容。

2. Docker Hub 拉取超时：
   - `docker.io/rancher/mirrored-pause:3.6` 拉取超时。
   - 处理：
     - 配置 `/etc/rancher/k3s/registries.yaml` 使用国内可用镜像链路；
     - 配置 `/etc/rancher/k3s/config.yaml`：
       - `pause-image: docker.1ms.run/rancher/mirrored-pause:3.6`
     - 重启 `k3s` / `k3s-agent`。

3. Kuboard 镜像 403：
   - `docker.m.daocloud.io` 拉 `eipwork/*` 返回 `403`。
   - 处理：
     - 将 Kuboard 镜像切换为 `docker.1ms.run/eipwork/*`；
     - 将 `imagePullPolicy` 调整为 `IfNotPresent`。

4. Kuboard v3 无法识别 etcd 地址：
   - Kuboard v3 部分逻辑依赖 `master` 节点标签。
   - 处理：
     - 给控制平面节点加标签：
       - `kubectl label node k8s-node-1 node-role.kubernetes.io/master=true --overwrite`

## 4）最终服务状态

- Kuboard 地址：`http://192.168.15.230:30080`
- Kuboard 默认账号：
  - 用户名：`admin`
  - 密码：`Kuboard123`
- Kuboard 版本接口：
  - `http://192.168.15.230:30080/kuboard-resources/version.json`

## 5）本目录可复用离线包

- k3s 产物：
  - `artifacts/k3s-v1.34.5+k3s1/k3s-amd64`
  - `artifacts/k3s-v1.34.5+k3s1/k3s-install.sh`
  - `artifacts/k3s-v1.34.5+k3s1/sha256sum-amd64.txt`
- Kuboard 清单：
  - `artifacts/kuboard-v3/kuboard-v3-upstream.yaml`
- 产物校验：
  - `artifacts/ARTIFACTS.sha256`

## 6）下次复用命令（离线优先）

```bash
# 在项目根目录执行
chmod +x scripts/deploy-k3s-offline.sh scripts/deploy-kuboard.sh scripts/add-k3s-node.sh

# 1) 本机生成部署密钥（只需一次）
ssh-keygen -t ed25519 -f ~/.ssh/k3s_deploy -N ""

# 2) 分发公钥到 3 台节点（只需一次）
for ip in 192.168.15.230 192.168.15.117 192.168.15.150; do
  ssh-copy-id -i ~/.ssh/k3s_deploy.pub root@$ip
done

# 3) 验证免密登录
for ip in 192.168.15.230 192.168.15.117 192.168.15.150; do
  ssh -i ~/.ssh/k3s_deploy root@$ip hostname
done

# 部署 k3s
SSH_KEY=~/.ssh/k3s_deploy \
SERVER_IP=192.168.15.230 \
AGENT_IPS="192.168.15.117 192.168.15.150" \
./scripts/deploy-k3s-offline.sh

# 部署 Kuboard
KUBECONFIG_PATH=./kubeconfig-k3s.yaml \
CONTROL_PLANE_NODE=k8s-node-1 \
./scripts/deploy-kuboard.sh

# 一键新增 worker 节点（示例）
NEW_NODE_IP=192.168.15.160 \
SSH_KEY=~/.ssh/k3s_deploy \
SERVER_IP=192.168.15.230 \
./scripts/add-k3s-node.sh
```

## 7）安全建议

- 部署后请立即修改默认密码。
- 不要在脚本里明文保存 PVE/VM 密码。
- 建议全程使用 SSH 密钥自动化。
