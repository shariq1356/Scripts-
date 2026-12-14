#!/usr/bin/env bash
# Rehearse a restart of the existing WSL lab and verify its data and URLs.
set -euo pipefail
set +x
umask 077

if (( EUID == 0 )); then
  echo 'Run this from Ubuntu WSL as the regular Minikube user.' >&2
  exit 1
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
state=${XDG_STATE_HOME:-$HOME/.local/state}/wsl-local-lab
log="$state/verify-start.log"
windows_curl=/mnt/c/Windows/System32/curl.exe
harbor_url=https://localhost:8443
harbor_ca=/etc/docker/certs.d/localhost:8443/ca.crt
harbor_artifact=theog-gtr/repositories/theog-gtr/artifacts/f44b823ffe31a860f4bba7aba85c4a1895ed062d

for dependency in docker minikube sudo curl wslpath diff flock python3 nohup; do
  command -v "$dependency" >/dev/null || { echo "Missing command: $dependency" >&2; exit 1; }
done
for file in "$script_dir/stop-local-lab.sh" "$script_dir/start-local-lab.sh" "$state/ca.crt" "$harbor_ca"; do
  [[ -r $file ]] || { echo "Missing file: $file. Start and configure the lab first." >&2; exit 1; }
done
[[ -x $windows_curl ]] || { echo 'Windows curl.exe is unavailable through WSL.' >&2; exit 1; }
exec 8>"$state/verify.lock"
flock -n 8 || { echo 'Another restart test is already running.' >&2; exit 1; }

# Authenticate before changing anything. A normal interactive WSL shell is required.
sudo -v
snapshot=$(mktemp -d)
trap 'rm -f "$snapshot/before.txt" "$snapshot/stopped.txt" "$snapshot/after.txt"; rmdir "$snapshot"' EXIT

k() { minikube -p minikube kubectl -- "$@"; }

inventory() {
  # The TLS proxy is disposable. All other container IDs and volume names must persist.
  docker ps -a --format '{{.Names}} {{.ID}}' |
    awk '$1 != "wsl-local-lab-proxy"' | sort
  docker volume ls --format '{{.Name}}' | sort
}

harbor_digest() {
  # Read the existing Harbor credential privately. If it has been rotated,
  # use a fresh credential through the Harbor UI and perform that check manually.
  local password
  password=$(sudo sed -n 's/^harbor_admin_password: //p' /opt/harbor/harbor.yml)
  [[ -n $password ]] || { echo 'Harbor admin credential could not be read.' >&2; return 1; }
  printf 'user = "admin:%s"\n' "$password" |
    curl --config - --noproxy '*' --cacert "$harbor_ca" -fsS --max-time 8 \
      "$harbor_url/api/v2.0/projects/$harbor_artifact" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["digest"])'
}

snapshot_identity() {
  # Use the live UID, Jenkins build metadata hash and Harbor digest as the baseline.
  inventory
  k -n theog-gtr get deployment theog-gtr -o jsonpath='{.metadata.uid}{"\n"}'
  k -n argocd get application theog-gtr -o jsonpath='{.metadata.uid}{"\n"}'
  docker exec jenkins sha256sum /var/jenkins_home/jobs/theog-gtr/builds/1/build.xml
  harbor_digest
}

check_windows() {
  local service=$1 route=$2 ca_path=$3
  "$windows_curl" --noproxy '*' --ssl-revoke-best-effort --cacert "$ca_path" \
    --resolve "$service.localhost:443:127.0.0.1" --max-time 7 -fsSL -o NUL \
    -w "$service.localhost HTTP %{http_code}\n" "https://$service.localhost$route"
}

windows_ca=$(wslpath -w "$state/ca.crt")
# Confirm the expected data and Windows HTTPS actually work before the outage.
snapshot_identity > "$snapshot/before.txt"
check_windows gtr / "$windows_ca"
expected_inventory=$(inventory)

# Always attempt the restart after the shutdown test, even if a stop check fails.
stop_failed=0
bash "$script_dir/stop-local-lab.sh" || stop_failed=1
inventory > "$snapshot/stopped.txt" || stop_failed=1
if [[ $(<"$snapshot/stopped.txt") != "$expected_inventory" ]]; then
  echo 'Persistent Docker inventory changed during shutdown.' >&2
  stop_failed=1
fi
remaining=$(docker ps --format '{{.Names}}' | grep -E '^(minikube|jenkins|wsl-local-lab-proxy|nginx|redis|registry|registryctl|harbor-.*)$' || true)
listeners=$(ss -H -ltn | grep -E ':(443|8080|8081|8082|8088|8443|35593)[[:space:]]' || true)
if [[ -n $remaining || -n $listeners ]] || systemctl is-active --quiet harbor-minikube.socket; then
  printf 'Lab containers or listeners still active:\n%s\n%s\n' "$remaining" "$listeners" >&2
  stop_failed=1
fi
if (( stop_failed == 0 )); then
  echo 'Shutdown verified. Lab ports are closed and persistent Docker inventory is intact.'
fi

# Keep the restarted lab running after this verification process exits.
nohup bash "$script_dir/start-local-lab.sh" > "$log" 2>&1 < /dev/null 8>&- &
launcher_pid=$!
ready=0
for (( attempt=0; attempt<120; attempt++ )); do
  if ! kill -0 "$launcher_pid" 2>/dev/null; then
    echo "Launcher exited. Check $log." >&2
    tail -20 "$log" >&2
    exit 1
  fi
  if grep -Fq 'Ready: https://gtr.localhost/' "$log"; then ready=1; break; fi
  sleep 3
done
if (( ready == 0 )); then
  echo "Startup is not ready yet. Check $log. Launcher PID: $launcher_pid." >&2
  exit 1
fi

# Compare durable records and verify each HTTPS entry from Windows.
snapshot_identity > "$snapshot/after.txt"
diff -u "$snapshot/before.txt" "$snapshot/after.txt"
echo 'Persistent containers, volumes, Kubernetes UIDs, Jenkins build #1 and Harbor image digest match.'
check_windows jenkins /login "$windows_ca"
check_windows harbor /api/v2.0/health "$windows_ca"
check_windows argocd /api/version "$windows_ca"
check_windows dashboard / "$windows_ca"
check_windows gtr / "$windows_ca"

ready_replicas=$(k -n theog-gtr get deployment theog-gtr -o jsonpath='{.status.readyReplicas}')
argo_state=$(k -n argocd get application theog-gtr -o jsonpath='{.status.sync.status}/{.status.health.status}')
[[ $ready_replicas == 3 && $argo_state == Synced/Healthy ]] ||
  { echo "Unexpected workload state: $ready_replicas ready, $argo_state." >&2; exit 1; }
echo "GT-R pods: 3/3 Ready. Argo CD: $argo_state."
echo "Lab left running. Launcher log: $log"
if (( stop_failed )); then
  echo 'Restart succeeded, but at least one shutdown check failed.' >&2
  exit 1
fi
