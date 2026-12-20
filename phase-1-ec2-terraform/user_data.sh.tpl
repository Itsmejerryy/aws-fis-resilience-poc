#!/usr/bin/env bash
# Bootstrap for the FIS resilience POC host (Amazon Linux 2023, ARM64/x86).
# Rendered by Terraform templatefile(); named placeholders (region, namespace,
# container_name, ports, cpu settings) are substituted at plan time.
# Everything else is plain shell.
set -euo pipefail
exec > /var/log/user-data.log 2>&1
set -x
echo "[user-data] start $(date -u)"

REGION="${region}"
NAMESPACE="${namespace}"
CONTAINER_NAME="${container_name}"
HTTPS_PORT="${https_port}"
HTTP_PORT="${http_port}"
APP_DIR=/opt/fis-poc

# --- Packages (AL2023 ships aws cli + curl; add docker + openssl) ----------
dnf install -y docker openssl
systemctl enable --now docker

mkdir -p "$APP_DIR/certs" "$APP_DIR/html" "$APP_DIR/conf.d"

# --- Self-signed certificate (generated on-instance; no key material in repo)
openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
  -keyout "$APP_DIR/certs/nginx.key" \
  -out    "$APP_DIR/certs/nginx.crt" \
  -subj "/C=SG/ST=Singapore/L=Singapore/O=FIS-POC/OU=Resilience/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
chmod 600 "$APP_DIR/certs/nginx.key"

# --- Hello world page ------------------------------------------------------
cat > "$APP_DIR/html/index.html" <<'HTML'
<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>FIS POC</title></head>
  <body>
    <h1>Hello World from the AWS FIS POC</h1>
    <p>Served by docker-nginx over a self-signed certificate.</p>
  </body>
</html>
HTML

# --- nginx config (mounted read-only into the container) -------------------
cat > "$APP_DIR/conf.d/default.conf" <<NGINXCONF
server {
    listen ${https_port} ssl;
    server_name _;

    ssl_certificate     /etc/nginx/certs/nginx.crt;
    ssl_certificate_key /etc/nginx/certs/nginx.key;
    ssl_protocols       TLSv1.2 TLSv1.3;

    root  /usr/share/nginx/html;
    index index.html;

    location = /healthz {
        access_log off;
        add_header Content-Type text/plain;
        return 200 "ok\n";
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}

server {
    listen ${http_port};
    server_name _;

    location = /healthz {
        access_log off;
        return 200 "ok\n";
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
NGINXCONF

# --- Run nginx with auto-restart so it recovers after FIS kills it ---------
docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
docker run -d --name "$CONTAINER_NAME" --restart always \
  -p "${https_port}:${https_port}" -p "${http_port}:${http_port}" \
  -v "$APP_DIR/certs:/etc/nginx/certs:ro" \
  -v "$APP_DIR/conf.d:/etc/nginx/conf.d:ro" \
  -v "$APP_DIR/html:/usr/share/nginx/html:ro" \
  nginx:alpine

# --- FIS helper: CPU stress (invoked by the cpu-load experiment) -----------
cat > /usr/local/bin/fis-cpu-stress.sh <<STRESS
#!/usr/bin/env bash
# Burns CPU for a fixed window to test app responsiveness under load.
SECONDS_TO_BURN=${cpu_stress_seconds}
WORKERS=${cpu_stress_workers}
if [ "\$WORKERS" -le 0 ]; then WORKERS=\$(nproc); fi
END=\$(( \$(date +%s) + SECONDS_TO_BURN ))
echo "cpu-stress: workers=\$WORKERS seconds=\$SECONDS_TO_BURN"
for _ in \$(seq "\$WORKERS"); do
  ( while [ "\$(date +%s)" -lt "\$END" ]; do :; done ) &
done
wait
echo "cpu-stress: done"
STRESS
chmod +x /usr/local/bin/fis-cpu-stress.sh

# --- Health metric publisher (drives the CloudWatch FIS stop condition) ----
cat > /usr/local/bin/health-publish.sh <<HEALTHSH
#!/usr/bin/env bash
# Polls local HTTPS /healthz every 60s and publishes AppHealth=1|0 to CloudWatch.
REGION="${region}"
NAMESPACE="${namespace}"

imds_token() {
  curl -s -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 300"
}

TOKEN=\$(imds_token)
INSTANCE_ID=\$(curl -s -H "X-aws-ec2-metadata-token: \$TOKEN" \
  http://169.254.169.254/latest/meta-data/instance-id)

while true; do
  CODE=\$(curl -sk -o /dev/null -w "%%{http_code}" --max-time 10 https://localhost:${https_port}/healthz || echo "000")
  if [ "\$CODE" = "200" ]; then HEALTH=1; else HEALTH=0; fi
  aws cloudwatch put-metric-data \\
    --region "\$REGION" \\
    --namespace "\$NAMESPACE" \\
    --metric-name AppHealth \\
    --dimensions InstanceId="\$INSTANCE_ID" \\
    --value "\$HEALTH" \\
    --unit Count >/dev/null 2>&1 || true
  sleep 60
done
HEALTHSH
chmod +x /usr/local/bin/health-publish.sh

cat > /etc/systemd/system/health-publisher.service <<'UNIT'
[Unit]
Description=FIS POC AppHealth metric publisher
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/health-publish.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now health-publisher.service

echo "[user-data] complete $(date -u)"
