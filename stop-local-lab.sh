#!/usr/bin/env bash
# Stop the WSL lab while preserving its containers, volumes and cluster profile.
set -uo pipefail

if (( EUID == 0 )); then
  echo 'Run as the Ubuntu user who owns the Minikube profile.' >&2
  exit 1
fi
for dependency in docker minikube sudo systemctl; do
  command -v "$dependency" >/dev/null || { echo "Missing command: $dependency" >&2; exit 1; }
done
docker info >/dev/null 2>&1 || { echo 'Docker is unavailable. Check the Docker daemon first.' >&2; exit 1; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
launcher="$script_dir/start-local-lab.sh"
original_launcher=/mnt/c/Users/Shariq/Documents/Codex/2026-12-07/inst/outputs/start-local-lab.sh
failed=0

# Ask the launcher to exit through its cleanup trap before stopping the cluster.
for process in /proc/[0-9]*; do
  [[ -O $process && -r $process/cmdline ]] || continue
  args=()
  mapfile -d '' -t args < "$process/cmdline" 2>/dev/null || continue
  [[ ${args[0]:-} == bash || ${args[0]:-} == */bash ]] || continue
  candidate=${args[1]:-}
  [[ ${candidate##*/} == start-local-lab.sh ]] || continue
  [[ $candidate == /* ]] || candidate="$process/cwd/$candidate"
  [[ $candidate -ef $launcher || $candidate -ef $original_launcher ]] || continue

  pid=${process##*/}
  printf 'Stopping launcher (PID %s)…\n' "$pid"
  kill -TERM "$pid" 2>/dev/null || continue
  for (( attempt=0; attempt<30; attempt++ )); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "Launcher PID $pid is still running. Close its terminal and rerun." >&2
    exit 1
  fi
done

# Clean up a Dashboard proxy left behind by an older launcher.
for process in /proc/[0-9]*; do
  [[ -O $process && -r $process/cmdline ]] || continue
  args=()
  mapfile -d '' -t args < "$process/cmdline" 2>/dev/null || continue
  if [[ ${args[0]:-} == "$HOME"/.minikube/cache/linux/*/kubectl &&
        ${args[*]:1} == 'proxy --cluster=minikube --address=127.0.0.1 --port=35593' ]]; then
    kill -TERM "${process##*/}" 2>/dev/null || true
  fi
done

# Stop a running container by its exact name; leave its data in place.
stop_container() {
  local name=$1 running
  running=$(docker ps --filter "name=^/$name$" --quiet) || return 1
  [[ -z $running ]] || docker stop "$name"
}

# Stop the HTTPS proxy if it is still up, then shut down the cluster cleanly.
stop_container wsl-local-lab-proxy || failed=1
minikube -p minikube stop || failed=1
stop_container jenkins || failed=1

# Stop Harbor's Compose services and internal bridge relay, preserving storage.
sudo docker compose -f /opt/harbor/docker-compose.yml stop || failed=1
sudo systemctl stop harbor-minikube.socket harbor-minikube.service || failed=1

if (( failed )); then
  echo 'One or more stop commands failed. Review the errors above.' >&2
  exit 1
fi
echo 'Local lab stopped. Data and the Minikube profile were preserved.'
