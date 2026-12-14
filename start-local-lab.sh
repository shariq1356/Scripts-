#!/usr/bin/env bash
# Start the existing WSL lab and keep its localhost HTTPS routes open.
set -euo pipefail
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
proxy_config="$script_dir/default.conf"
[[ -r $proxy_config ]] || { echo "Missing Nginx site config: $proxy_config" >&2; exit 1; }

state=${XDG_STATE_HOME:-$HOME/.local/state}/wsl-local-lab
argo_port=8081
app_port=8082
dashboard_port=35593
proxy_image=nginx:alpine
dashboard_path=/api/v1/namespaces/kubernetes-dashboard/services/http:kubernetes-dashboard:/proxy/
pids=()
proxy_id=

if (( EUID == 0 )); then
  echo "Run as your regular Ubuntu user (shariq). The script uses sudo when needed." >&2
  exit 1
fi
for command in sudo docker minikube openssl curl flock ss setsid; do
  command -v "$command" >/dev/null || { echo "Missing command: $command" >&2; exit 1; }
done
mkdir -p "$state"
exec 9>"$state/launcher.lock"
flock -n 9 || { echo "The local lab launcher is already running." >&2; exit 1; }

cleanup() {
  if [[ -n $proxy_id ]]; then docker stop "$proxy_id" >/dev/null 2>&1 || true; fi
  for pid in "${pids[@]}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for port in 443 "$app_port" "$dashboard_port"; do
  if [[ -n $(ss -H -ltn "sport = :$port") ]]; then
    echo "WSL port $port is already in use. Stop the listener before starting the launcher." >&2
    exit 1
  fi
done

# Start the existing Docker services and Kubernetes profile.
systemctl is-active --quiet docker || sudo systemctl start docker
if ! curl --noproxy '*' -fsS --max-time 5 --cacert /etc/docker/certs.d/localhost:8443/ca.crt https://localhost:8443/api/v2.0/health >/dev/null 2>&1; then
  sudo docker compose -f /opt/harbor/docker-compose.yml up -d
fi
docker start jenkins >/dev/null
systemctl is-active --quiet harbor-minikube.socket || sudo systemctl start harbor-minikube.socket
minikube -p minikube start
k() { minikube -p minikube kubectl -- "$@"; }
k wait --for=condition=Ready node/minikube --timeout=180s
k -n argocd rollout status deployment/argocd-server --timeout=180s
k -n theog-gtr rollout status deployment/theog-gtr --timeout=180s
k -n kubernetes-dashboard rollout status deployment/kubernetes-dashboard --timeout=180s

# Generate and reuse a private CA. Renew its server certificates before expiry.
if [[ ! -s $state/ca.crt || ! -s $state/ca.key ]]; then
  if [[ -e $state/ca.crt || -e $state/ca.key ]]; then
    echo "The local CA is incomplete in $state. Restore both original files." >&2
    exit 1
  fi
  openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 1825 \
    -subj '/CN=WSL Local Lab CA' -keyout "$state/ca.key" -out "$state/ca.crt" \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign'
fi
openssl x509 -checkend 25920000 -noout -in "$state/ca.crt" >/dev/null || {
  echo "The local CA expires within 300 days. Replace it and update Windows trust." >&2
  exit 1
}
issue() {
  local name=$1 san=$2
  if [[ -s $state/$name.key && -s $state/$name.crt ]] &&
    openssl x509 -checkend 2592000 -noout -in "$state/$name.crt" >/dev/null &&
    openssl verify -CAfile "$state/ca.crt" "$state/$name.crt" >/dev/null; then
    return
  fi
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$name" \
    -keyout "$state/$name.key" -out "$state/$name.csr"
  printf '%s\n' "subjectAltName=$san" 'extendedKeyUsage=serverAuth' > "$state/$name.ext"
  openssl x509 -req -sha256 -days 270 -in "$state/$name.csr" \
    -CA "$state/ca.crt" -CAkey "$state/ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$state/$name.ext" -out "$state/$name.crt"
}
issue lab-proxy 'DNS:jenkins.localhost,DNS:harbor.localhost,DNS:argocd.localhost,DNS:dashboard.localhost,DNS:gtr.localhost'
issue argocd-server 'DNS:argocd.localhost,DNS:localhost,IP:127.0.0.1,DNS:argocd-server,DNS:argocd-server.argocd.svc'

# Argo CD uses this secret for inbound TLS and reloads certificate changes.
k -n argocd create secret tls argocd-server-tls \
  --cert="$state/argocd-server.crt" --key="$state/argocd-server.key" \
  --dry-run=client -o yaml | k apply --server-side -f -

# Trust Harbor's existing CA only for its HTTPS upstream.
cat /etc/docker/certs.d/localhost:8443/ca.crt > "$state/harbor-ca.crt"

# Keep the forwards owned by this launcher so Ctrl+C closes them.
# Give each forward its own process group so cleanup also stops kubectl children.
if [[ -n $(ss -H -ltn "sport = :$argo_port") ]]; then
  echo "Reusing the existing Argo CD listener on $argo_port if it presents the lab certificate."
else
  setsid minikube -p minikube kubectl -- -n argocd port-forward --address 127.0.0.1 \
    svc/argocd-server "$argo_port:443" > "$state/argocd-forward.log" 2>&1 9>&- &
  pids+=("$!")
fi
setsid minikube -p minikube kubectl -- -n theog-gtr port-forward --address 127.0.0.1 \
  svc/theog-gtr "$app_port:80" > "$state/gtr-forward.log" 2>&1 9>&- &
pids+=("$!")
setsid minikube -p minikube kubectl -- proxy --address=127.0.0.1 --port="$dashboard_port" \
  > "$state/dashboard-forward.log" 2>&1 9>&- &
pids+=("$!")

wait_http() {
  for (( attempt=0; attempt<60; attempt++ )); do
    if curl --noproxy '*' -fsS --connect-timeout 2 --max-time 4 "$@" >/dev/null 2>&1; then
      return
    fi
    sleep 2
  done
  echo "Endpoint did not become ready: ${*: -1}. Check logs in $state." >&2
  return 1
}
wait_http --cacert "$state/ca.crt" "https://localhost:$argo_port/api/version"
wait_http "http://127.0.0.1:$app_port/"
wait_http "http://127.0.0.1:$dashboard_port$dashboard_path"
wait_http --cacert "$state/harbor-ca.crt" https://localhost:8443/api/v2.0/health

# Bind only to WSL loopback. Route by hostname and validate TLS upstream.

# Mount only the files the proxy needs. The CA and Argo private keys stay out.
proxy_args=(
  --network host
  --mount "type=bind,src=$proxy_config,dst=/etc/nginx/conf.d/default.conf,readonly"
  --mount "type=bind,src=$state/lab-proxy.crt,dst=/lab/edge.crt,readonly"
  --mount "type=bind,src=$state/lab-proxy.key,dst=/lab/edge.key,readonly"
  --mount "type=bind,src=$state/ca.crt,dst=/lab/ca.crt,readonly"
  --mount "type=bind,src=$state/harbor-ca.crt,dst=/lab/harbor-ca.crt,readonly"
)
docker run --rm "${proxy_args[@]}" "$proxy_image" nginx -t
proxy_id=$(docker run --rm -d --name wsl-local-lab-proxy "${proxy_args[@]}" "$proxy_image")
# Test the live container config before asking its master to reload.
docker exec "$proxy_id" nginx -t
docker exec "$proxy_id" nginx -s reload
for spec in 'jenkins /login' 'harbor /api/v2.0/health' 'argocd /api/version' \
  "dashboard $dashboard_path" 'gtr /'; do
  read -r service route <<< "$spec"
  wait_http --cacert "$state/ca.crt" --resolve "$service.localhost:443:127.0.0.1" \
    "https://$service.localhost$route"
  printf 'Ready: https://%s.localhost/\n' "$service"
done
printf 'Windows trust file: %s/ca.crt\n' "$state"
echo "Keep this terminal open. Ctrl+C closes the proxy and forwards."
while sleep 3; do
  for pid in "${pids[@]}"; do
    kill -0 "$pid" 2>/dev/null || { echo "A forward stopped. Check $state/*.log and rerun." >&2; exit 1; }
  done
  [[ $(docker inspect -f '{{.State.Running}}' "$proxy_id" 2>/dev/null || true) == true ]] ||
    { echo 'The HTTPS proxy stopped.' >&2; exit 1; }
done
