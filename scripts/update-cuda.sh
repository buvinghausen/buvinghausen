#!/usr/bin/env bash
# CUDA toolkit for WSL2 boxes with an NVIDIA GPU - see TOOLCHAIN.md's "CUDA
# toolkit (WSL2)" section. The GPU driver lives on Windows and WSL2 exposes
# it through /usr/lib/wsl/lib (libcuda.so, nvidia-smi); inside the distro
# this installs the toolkit ONLY, never a driver package.
#
# The toolkit's minor version has to match the "CUDA UMD Version" the
# Windows driver reports, and that moves whenever Windows updates the driver.
# So every pass re-reads it and converges:
#   - installs cuda-toolkit-<major>-<minor> for the driver's version (dnf
#     install also upgrades it to the newest patch in NVIDIA's repo),
#   - removes any other cuda-toolkit-<major>-<minor> left from an older driver,
#   - installs the newest GCC that toolkit's nvcc accepts as host compiler,
#   - compiles and runs a one-kernel smoke test, so a pass that exits 0 has
#     actually run code on the GPU.
#
# On a box with no NVIDIA GPU under WSL2 this is a loud exit-0 skip, so a
# full pass keeps going.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./lib.sh

NVIDIA_SMI=/usr/lib/wsl/lib/nvidia-smi
if [[ ! -x "$NVIDIA_SMI" ]]; then
	log "CUDA: no $NVIDIA_SMI (no NVIDIA GPU exposed to WSL2 on this box) - skipping"
	exit 0
fi

log "CUDA version the Windows driver exposes"
smi_out=$("$NVIDIA_SMI") || {
	echo "$NVIDIA_SMI failed - is the Windows NVIDIA driver healthy?" >&2
	exit 1
}
umd=$(printf '%s\n' "$smi_out" | sed -n 's/.*CUDA UMD Version: *\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)
if [[ -z "$umd" ]]; then
	echo "Could not read 'CUDA UMD Version' from nvidia-smi's header:" >&2
	printf '%s\n' "$smi_out" | head -4 >&2
	exit 1
fi
major=${umd%%.*}
minor=${umd##*.}
pkg="cuda-toolkit-${major}-${minor}"
cuda_home="/usr/local/cuda-${major}.${minor}"
echo "CUDA UMD Version: $umd -> $pkg"

# Which NVIDIA repo carries the toolkit depends on the architecture:
#   x86_64  - the Fedora repo for this release.
#   aarch64 - NVIDIA calls arm64 "sbsa", and its fedoraNN/sbsa repos hold
#             only DCGM (datacenter-gpu-manager), no cuda-toolkit at all
#             (checked 2026-11-16 for fedora44 and fedora45). The RHEL sbsa
#             repo has the toolkit, and its packages resolve cleanly against
#             Fedora's own libraries, so that is the one used. Bump
#             RHEL_SBSA when NVIDIA starts a newer RHEL repo.
RHEL_SBSA=rhel10
fedora=$(rpm -E %fedora)
case "$(uname -m)" in
	x86_64) repo_distro="fedora${fedora}" repo_arch=x86_64 ;;
	aarch64) repo_distro="$RHEL_SBSA" repo_arch=sbsa ;;
	*)
		echo "CUDA: no NVIDIA repo mapping for $(uname -m)" >&2
		exit 1
		;;
esac
repo_file="/etc/yum.repos.d/cuda-${repo_distro}.repo"
repo_url="https://developer.download.nvidia.com/compute/cuda/repos/${repo_distro}/${repo_arch}/cuda-${repo_distro}.repo"

log "NVIDIA CUDA repo (${repo_distro}/${repo_arch})"
# A distro upgrade leaves the previous release's repo file behind.
for stale in /etc/yum.repos.d/cuda-*.repo; do
	[[ -e "$stale" && "$stale" != "$repo_file" ]] || continue
	echo "Removing stale $stale"
	sudo rm -f "$stale"
done
if [[ ! -f "$repo_file" ]]; then
	if ! curl -fsSI -o /dev/null "$repo_url"; then
		echo "NVIDIA publishes no CUDA repo at ${repo_distro}/${repo_arch}: $repo_url" >&2
		exit 1
	fi
	sudo dnf config-manager addrepo --from-repofile="$repo_url"
else
	echo "Already present: $repo_file"
fi

log "$pkg"
if [[ -z "$(dnf repoquery --quiet --available "$pkg" 2>/dev/null)" ]]; then
	echo "$pkg is not in NVIDIA's repo. Toolkits it does carry:" >&2
	dnf repoquery --quiet --available --qf '%{name}\n' 'cuda-toolkit-*' 2>/dev/null |
		grep -E '^cuda-toolkit-[0-9]+-[0-9]+$' | sort -uV >&2 || true
	exit 1
fi
# `install`, not `update` - same reasoning as TOOLCHAIN.md's Mono section.
sudo dnf install -y "$pkg" cmake

log "Removing toolkits for other CUDA versions"
others=$(rpm -qa --qf '%{NAME}\n' 'cuda-toolkit-*' | grep -E '^cuda-toolkit-[0-9]+-[0-9]+$' | grep -vx "$pkg" || true)
if [[ -n "$others" ]]; then
	# shellcheck disable=SC2086 # one package name per word, on purpose
	sudo dnf remove -y $others
else
	echo "None installed."
fi

nvcc="$cuda_home/bin/nvcc"
[[ -x "$nvcc" ]] || {
	echo "$pkg installed but $nvcc is missing" >&2
	exit 1
}

log "Host compiler for nvcc"
# nvcc refuses a GCC newer than the one its release was validated against:
# crt/host_config.h carries `#if __GNUC__ > N` / #error. Fedora's default gcc
# is usually ahead of N, and ships gccN / gccN-c++ compat packages.
host_config=$(find "$cuda_home/" -path '*/crt/host_config.h' -print -quit)
[[ -n "$host_config" ]] || {
	echo "No crt/host_config.h under $cuda_home - cannot tell which GCC nvcc accepts" >&2
	exit 1
}
gcc_max=$(sed -n 's/.*__GNUC__ *> *\([0-9][0-9]*\).*/\1/p' "$host_config" | head -1)
[[ -n "$gcc_max" ]] || {
	echo "No '__GNUC__ > N' check in $host_config - cannot tell which GCC nvcc accepts" >&2
	exit 1
}
gcc_default=$(dnf repoquery --quiet --available --latest-limit=1 --qf '%{version}\n' gcc.$(uname -m) | head -1)
gcc_default=${gcc_default%%.*}
echo "nvcc accepts GCC <= $gcc_max; Fedora ${fedora}'s default gcc is $gcc_default"
if ((gcc_default > gcc_max)); then
	sudo dnf install -y "gcc${gcc_max}" "gcc${gcc_max}-c++"
	host_cxx="g++-${gcc_max}"
else
	sudo dnf install -y gcc gcc-c++
	host_cxx="g++"
fi
require_cmd "$host_cxx" "$host_cxx not on PATH after install"

log "Smoke test: compile and run one kernel on the GPU"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/smoke.cu" <<'EOF'
#include <cstdio>
#include <cuda_runtime.h>

__global__ void write42(int *p) { *p = 42; }

int main() {
	int *dev = nullptr, host = 0;
	cudaDeviceProp prop;
	cudaError_t e = cudaGetDeviceProperties(&prop, 0);
	if (e == cudaSuccess) e = cudaMalloc(&dev, sizeof(int));
	if (e == cudaSuccess) {
		write42<<<1, 1>>>(dev);
		e = cudaDeviceSynchronize();
	}
	if (e == cudaSuccess) e = cudaMemcpy(&host, dev, sizeof(int), cudaMemcpyDeviceToHost);
	if (e != cudaSuccess) {
		std::printf("CUDA error: %s\n", cudaGetErrorString(e));
		return 1;
	}
	std::printf("%s (sm_%d%d): kernel wrote %d\n", prop.name, prop.major, prop.minor, host);
	return host == 42 ? 0 : 1;
}
EOF
"$nvcc" -ccbin "$host_cxx" -Xlinker "-rpath,$cuda_home/lib64" -o "$tmp/smoke" "$tmp/smoke.cu"
"$tmp/smoke"

log "CUDA toolkit $("$nvcc" --version | sed -n 's/.*release \([0-9.]*\).*/\1/p') ready at $cuda_home (host compiler $host_cxx)"
