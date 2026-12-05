#!/bin/bash
# 运维环境一键部署 v2
# 覆盖：时区 / Nginx / MySQL / mysqld_exporter / Prometheus(8条告警) / Grafana / 备份 / 防火墙
set -euo pipefail

LOG=/var/log/deploy.log
exec > >(tee -a "$LOG") 2>&1

step() { echo; echo "===== $* ====="; }

# 等 apt 锁释放（全新系统上 unattended-upgrades 会占锁）
wait_apt_lock() {
  local n=0
  while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
    n=$((n+1))
    [ "$n" -gt 60 ] && { echo "等锁超时"; return 1; }
    echo "等待 apt 锁释放…（${n}0 秒）"
    sleep 10
  done
}

install_packages() {
  step "① 基础配置 + 装软件包"
  # 时区改成上海
  timedatectl set-timezone Asia/Shanghai
  echo "时区：$(timedatectl show -p Timezone --value)"
  # 顶掉自动更新，避免抢 apt 锁
  systemctl stop unattended-upgrades 2>/dev/null || true
  systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
  # 更新并装包
  wait_apt_lock
  apt-get update -qq
  wait_apt_lock
  apt-get install -y -qq nginx mysql-server prometheus prometheus-node-exporter \
      prometheus-mysqld-exporter curl net-tools htop
  echo "OK"
}

setup_nginx() {
  step "② Nginx"
  cat > /var/www/html/index.html <<'HTML'
<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><title>运维实验室</title></head>
<body><h1>运维实验室</h1><p>一键部署完成。</p></body></html>
HTML
  chmod 644 /var/www/html/index.html
  systemctl enable --now nginx
  systemctl reload nginx
  echo "OK"
}

setup_mysql() {
  step "③ MySQL"
  systemctl enable --now mysql
  for i in $(seq 1 30); do mysqladmin ping --silent 2>/dev/null && break; sleep 1; done
  mysql <<'SQL'
CREATE DATABASE IF NOT EXISTS opslab CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
USE opslab;
CREATE TABLE IF NOT EXISTS servers (
  id INT PRIMARY KEY AUTO_INCREMENT,
  name VARCHAR(50) DEFAULT NULL,
  ip VARCHAR(20) DEFAULT NULL,
  status VARCHAR(20) DEFAULT NULL
);
INSERT IGNORE INTO servers (id,name,ip,status) VALUES (1,'ops-lab-01','10.0.2.15','running');
SQL
  echo "OK"
}

setup_mysql_exporter() {
  step "④ MySQL 监控采集器"
  # 建只读监控账号（幂等）
  mysql <<'SQL'
CREATE USER IF NOT EXISTS 'exporter'@'localhost' IDENTIFIED BY 'Exp0rter2026' WITH MAX_USER_CONNECTIONS 3;
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'localhost';
FLUSH PRIVILEGES;
SQL
  # 凭据文件（只有 prometheus 用户能读）
  cat > /etc/prometheus/.my.cnf <<'CNF'
[client]
user=exporter
password=Exp0rter2026
host=127.0.0.1
port=3306
CNF
  chown prometheus:prometheus /etc/prometheus/.my.cnf
  chmod 600 /etc/prometheus/.my.cnf
  # 告诉 exporter 用哪个凭据文件
  echo 'ARGS="--config.my-cnf=/etc/prometheus/.my.cnf"' > /etc/default/prometheus-mysqld-exporter
  systemctl daemon-reload
  systemctl enable --now prometheus-mysqld-exporter
  systemctl restart prometheus-mysqld-exporter
  sleep 2
  echo "OK: $(curl -s http://127.0.0.1:9104/metrics | grep '^mysql_up' || echo '未就绪')"
}

setup_prometheus() {
  step "⑤ Prometheus + 告警规则"
  cat > /etc/prometheus/prometheus.yml <<'YAML'
global:
  scrape_interval: 15s
  evaluation_interval: 15s
rule_files:
  - "/etc/prometheus/alert.rules.yml"
scrape_configs:
  - job_name: "prometheus"
    static_configs:
      - targets: ["localhost:9090"]
  - job_name: "node"
    static_configs:
      - targets: ["localhost:9100"]
  - job_name: "mysql"
    static_configs:
      - targets: ["localhost:9104"]
YAML

  cat > /etc/prometheus/alert.rules.yml <<'YAML'
groups:
  - name: opslab
    rules:
      - alert: HighCPU
        expr: 100 - (avg by(instance) (rate(node_cpu_seconds_total{mode="idle"}[2m])) * 100) > 80
        for: 2m
        labels: {severity: warning}
        annotations: {summary: "CPU 使用率过高"}
      - alert: LowMemory
        expr: node_memory_MemAvailable_bytes < 300 * 1024 * 1024
        for: 1m
        labels: {severity: warning}
        annotations: {summary: "可用内存低于 300MB"}
      - alert: OOMKilled
        expr: increase(node_vmstat_oom_kill[5m]) > 0
        for: 0m
        labels: {severity: critical}
        annotations: {summary: "最近 5 分钟发生 OOM，有进程被内核杀掉"}
      - alert: DiskWillFill
        expr: node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"} * 100 < 10
        for: 5m
        labels: {severity: warning}
        annotations: {summary: "磁盘可用低于 10%"}
      - alert: DiskAlmostFull
        expr: node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"} * 100 < 5
        for: 1m
        labels: {severity: critical}
        annotations: {summary: "磁盘严重不足"}
      - alert: InstanceDown
        expr: up == 0
        for: 1m
        labels: {severity: critical}
        annotations: {summary: "监控目标下线 {{ $labels.job }}"}
      - alert: HighLoad
        expr: node_load1 > 4
        for: 5m
        labels: {severity: warning}
        annotations: {summary: "系统负载过高"}
      - alert: MySQLDown
        expr: mysql_up == 0
        for: 1m
        labels: {severity: critical}
        annotations: {summary: "MySQL 不可用"}
YAML

  promtool check config /etc/prometheus/prometheus.yml
  promtool check rules /etc/prometheus/alert.rules.yml
  systemctl enable --now prometheus-node-exporter
  systemctl enable --now prometheus
  systemctl restart prometheus
  echo "OK：8 条告警规则已加载"
}

setup_grafana() {
  step "⑥ Grafana"
  if ! command -v grafana-server >/dev/null 2>&1; then
    install -d /etc/apt/keyrings
    # --batch --yes：不交互，文件存在就覆盖
    curl -fsSL https://apt.grafana.com/gpg.key | gpg --batch --yes --dearmor -o /etc/apt/keyrings/grafana.gpg
    echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://mirrors.tuna.tsinghua.edu.cn/grafana/apt stable main" > /etc/apt/sources.list.d/grafana.list
    wait_apt_lock
    apt-get update -qq
    wait_apt_lock
    apt-get install -y -qq grafana
  fi
  install -d /etc/grafana/provisioning/datasources /etc/grafana/provisioning/dashboards /var/lib/grafana/dashboards
  cat > /etc/grafana/provisioning/datasources/prometheus.yml <<'YAML'
apiVersion: 1
datasources:
  - name: Prometheus
    uid: prometheus
    type: prometheus
    access: proxy
    url: http://localhost:9090
    isDefault: true
    editable: false
YAML
  cat > /etc/grafana/provisioning/dashboards/opslab.yml <<'YAML'
apiVersion: 1
providers:
  - name: 'opslab'
    orgId: 1
    folder: ''
    type: file
    disableDeletion: false
    updateIntervalSeconds: 30
    options:
      path: /var/lib/grafana/dashboards
YAML
  cat > /var/lib/grafana/dashboards/opslab.json <<'JSON'
{"title":"运维监控看板","uid":"opslab-overview","schemaVersion":39,"version":1,"editable":true,
 "time":{"from":"now-3h","to":"now"},
 "panels":[
  {"id":1,"type":"timeseries","title":"CPU 使用率","datasource":{"type":"prometheus","uid":"prometheus"},"gridPos":{"h":8,"w":12,"x":0,"y":0},"fieldConfig":{"defaults":{"unit":"percent","min":0,"max":100},"overrides":[]},"targets":[{"refId":"A","expr":"100 - (avg by(instance) (rate(node_cpu_seconds_total{mode=\"idle\"}[1m])) * 100)","legendFormat":"CPU %"}]},
  {"id":2,"type":"timeseries","title":"可用内存","datasource":{"type":"prometheus","uid":"prometheus"},"gridPos":{"h":8,"w":12,"x":12,"y":0},"fieldConfig":{"defaults":{"unit":"bytes"},"overrides":[]},"targets":[{"refId":"A","expr":"node_memory_MemAvailable_bytes","legendFormat":"可用内存"}]},
  {"id":3,"type":"timeseries","title":"磁盘剩余","datasource":{"type":"prometheus","uid":"prometheus"},"gridPos":{"h":8,"w":12,"x":0,"y":8},"fieldConfig":{"defaults":{"unit":"bytes"},"overrides":[]},"targets":[{"refId":"A","expr":"node_filesystem_avail_bytes{mountpoint=\"/\"}","legendFormat":"{{device}}"}]},
  {"id":4,"type":"stat","title":"服务存活","datasource":{"type":"prometheus","uid":"prometheus"},"gridPos":{"h":8,"w":12,"x":12,"y":8},"fieldConfig":{"defaults":{"unit":"none","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"red","value":null},{"color":"green","value":1}]}},"overrides":[]},"targets":[{"refId":"A","expr":"up","legendFormat":"{{job}}"}]},
  {"id":5,"type":"stat","title":"MySQL 存活","datasource":{"type":"prometheus","uid":"prometheus"},"gridPos":{"h":8,"w":12,"x":0,"y":16},"fieldConfig":{"defaults":{"unit":"none","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"red","value":null},{"color":"green","value":1}]}},"overrides":[]},"targets":[{"refId":"A","expr":"mysql_up","legendFormat":"MySQL"}]}
 ]}
JSON
  chown -R grafana:grafana /var/lib/grafana/dashboards
  systemctl enable --now grafana-server
  systemctl restart grafana-server
  echo "OK"
}

setup_security() {
  step "⑦ 备份 / 定时 / 日志 / 防火墙"
  cat > /usr/local/bin/backup-opslab.sh <<'SH'
#!/bin/bash
set -euo pipefail
BACKUP_DIR="/backup"; DB_NAME="opslab"
DATE=$(date +%F-%H%M%S); FILE="${BACKUP_DIR}/${DB_NAME}-${DATE}.sql.gz"
mkdir -p "$BACKUP_DIR"
mysqldump --single-transaction --databases "$DB_NAME" | gzip > "$FILE"
SIZE=$(stat -c%s "$FILE")
[ "$SIZE" -lt 100 ] && { echo "失败：${SIZE} 字节"; exit 1; }
echo "[$(date '+%F %T')] 成功：$FILE（${SIZE} 字节）"
find "$BACKUP_DIR" -name "${DB_NAME}-*.sql.gz" -mtime +7 -delete
SH
  chmod +x /usr/local/bin/backup-opslab.sh
  CRON_LINE='0 2 * * * /usr/local/bin/backup-opslab.sh >> /var/log/backup-opslab.log 2>&1'
  ( crontab -l 2>/dev/null | grep -v 'backup-opslab.sh' || true; echo "$CRON_LINE" ) | crontab -
  cat > /etc/logrotate.d/opslab <<'LR'
/var/log/backup-opslab.log {
    su root syslog
    daily
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    create 0644 root root
}
LR
  ufw allow 22/tcp
  ufw allow 80/tcp
  ufw allow 9090/tcp
  ufw allow 3000/tcp
  ufw --force enable
  echo "OK"
}

verify() {
  step "⑧ 自检"
  echo "--- 服务 ---"
  for s in nginx mysql prometheus prometheus-mysqld-exporter prometheus-node-exporter grafana-server; do
    printf "%-30s %s\n" "$s" "$(systemctl is-active "$s" 2>/dev/null || echo 未安装)"
  done
  echo; echo "--- 端口 ---"
  ss -lntp | grep -E ':(80|3306|9090|3000|9100|9104)\b' || echo 无
  echo; echo "--- 监控目标 ---"
  curl -s http://127.0.0.1:9090/api/v1/targets | grep -o '"job":"[a-z]*"' | sort -u
  echo; echo "--- 告警规则数 ---"
  curl -s http://127.0.0.1:9090/api/v1/rules | grep -o '"name":"[A-Za-z]*"' | wc -l
  echo; echo "--- MySQL 存活 ---"
  curl -s http://127.0.0.1:9104/metrics | grep "^mysql_up" || echo 未就绪
  echo; echo "--- 时区 ---"
  timedatectl show -p Timezone --value
  echo; echo "--- 防火墙 ---"
  ufw status | head -5
  echo; echo "--- 备份 ---"
  ls -lh /backup/ 2>/dev/null | tail -3
}

main() {
  step "开始部署 $(date '+%F %T')"
  if [ "$EUID" -ne 0 ]; then echo "必须用 root 运行"; exit 1; fi
  install_packages
  setup_nginx
  setup_mysql
  setup_mysql_exporter
  setup_prometheus
  setup_grafana
  setup_security
  verify
  step "部署完成 $(date '+%F %T')"
}

main "$@"
