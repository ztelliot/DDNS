FROM --platform=$BUILDPLATFORM debian:trixie-slim AS tools
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        binutils ca-certificates debian-archive-keyring python3 python3-pip-whl \
    && cp /usr/share/python-wheels/pip-*.whl /tmp/pip.whl \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /build
COPY <<'ASSEMBLE' /build/assemble.py
"""Assemble a Debian Trixie CPython runtime from authenticated target .deb files."""
import os
import re
import shutil
import subprocess
import sys
import zipfile
from collections import deque
from pathlib import Path


TRIPLETS = {
    'armel': 'arm-linux-gnueabi',
    'armhf': 'arm-linux-gnueabihf',
    'arm64': 'aarch64-linux-gnu',
    'amd64': 'x86_64-linux-gnu',
}


def run(arch: str, packages: Path, root: Path) -> None:
    root.mkdir(parents=True)  # A fresh tree prevents obsolete files surviving a rebuild.
    lib = Path('usr/lib') / TRIPLETS[arch]
    python = Path('usr/bin/python3.13')
    for directory in ('usr/bin', 'usr/sbin', str(lib), 'etc/ssl/certs', 'etc', 'app', 'tmp'):
        (root / directory).mkdir(parents=True, exist_ok=True)
    (root / 'tmp').chmod(0o1777)
    (root / 'lib').symlink_to('usr/lib')
    (root / 'bin').symlink_to('usr/bin')
    (root / 'sbin').symlink_to('usr/sbin')
    shutil.copy2(packages / python, root / python)
    (root / 'usr/bin/python3').symlink_to('python3.13')
    (root / 'usr/bin/python').symlink_to('python3.13')
    executables = [python]
    for name, locations in {'curl': ['usr/bin/curl'], 'dash': ['usr/bin/dash', 'bin/dash'],
                            'busybox': ['usr/bin/busybox', 'bin/busybox'],
                            'ip': ['usr/sbin/ip', 'usr/bin/ip', 'sbin/ip', 'bin/ip']}.items():
        source = next(packages / p for p in locations if (packages / p).is_file())
        destination = Path('usr/sbin' if name == 'ip' else 'usr/bin') / name
        shutil.copy2(source, root / destination)
        executables.append(destination)
    (root / 'usr/bin/sh').symlink_to('dash')
    (root / 'usr/bin/ip').symlink_to('../sbin/ip')
    for applet in ('awk', 'cat', 'chmod', 'cp', 'cut', 'date', 'env', 'grep', 'head', 'ls',
                   'mkdir', 'mv', 'printf', 'readlink', 'rm', 'sed', 'sleep', 'sort', 'tail',
                   'test', 'tr', 'true', 'xargs'):
        (root / 'usr/bin' / applet).symlink_to('busybox')

    # The standard library and distro-installed third-party modules use different roots.
    for path in ('usr/lib/python3.13', 'usr/lib/python3/dist-packages'):
        shutil.copytree(packages / path, root / path, symlinks=True,
                        ignore=shutil.ignore_patterns('__pycache__', '*.pyc', '*.pyo', '*.a',
                                                      'config-3.13-*',
                                                      'tests', 'test', '_test*.so', '_ctypes_test*.so',
                                                      'idlelib', 'turtledemo', 'ensurepip', 'tkinter'))

    # CPython searches python313.zip by default. Keep startup modules, encodings,
    # extension modules and resource/file-based packages in their original locations.
    # Archive only complete, source-only packages from the standard library.
    stdlib = root / 'usr/lib/python3.13'
    pure_families = ('asyncio', 'concurrent', 'email', 'html', 'http', 'json', 'logging',
                     'multiprocessing', 'pydoc_data', 'unittest', 'urllib', 'xml', 'xmlrpc')
    with zipfile.ZipFile(root / 'usr/lib/python313.zip', 'w', zipfile.ZIP_DEFLATED) as packed:
        for name in pure_families:
            directory = stdlib / name
            files = sorted(p for p in directory.rglob('*') if p.is_file())
            if files and all(p.suffix == '.py' for p in files):
                for source in files:
                    info = zipfile.ZipInfo(source.relative_to(stdlib).as_posix())
                    info.compress_type = zipfile.ZIP_DEFLATED
                    packed.writestr(info, source.read_bytes())
                shutil.rmtree(directory)

    # Preserve the Debian CA set, independent of the build host's local trust store.
    ca_dir = packages / 'usr/share/ca-certificates/mozilla'
    certs = sorted(ca_dir.glob('*.crt'))
    if not certs:
        raise RuntimeError('Missing Debian CA certificates')
    (root / 'etc/ssl/certs/ca-certificates.crt').write_bytes(
        b''.join(cert.read_bytes().rstrip() + b'\n' for cert in certs))
    openssl = root / 'usr/lib/ssl'
    openssl.mkdir()
    (openssl / 'cert.pem').symlink_to('../../../etc/ssl/certs/ca-certificates.crt')
    (openssl / 'certs').symlink_to('../../../etc/ssl/certs')
    if (packages / 'etc/ssl/openssl.cnf').is_file():
        shutil.copy2(packages / 'etc/ssl/openssl.cnf', root / 'etc/ssl/openssl.cnf')
        (openssl / 'openssl.cnf').symlink_to('../../../etc/ssl/openssl.cnf')

    shutil.copytree(packages / 'usr/share/zoneinfo', root / 'usr/share/zoneinfo', symlinks=True)
    (root / 'etc/localtime').symlink_to('../usr/share/zoneinfo/Etc/UTC')
    (root / 'etc/nsswitch.conf').write_text('hosts: files dns\n')
    # OCI runtimes provide /etc/hosts and /etc/resolv.conf when launching the container.
    (root / 'etc/passwd').write_text('root:x:0:0:root:/:/usr/sbin/nologin\n')
    (root / 'etc/group').write_text('root:x:0:\n')
    for path in ('etc/services', 'etc/protocols', 'etc/iproute2', 'usr/lib/iproute2',
                 'usr/share/iproute2', str(lib / 'ossl-modules')):
        source, destination = packages / path, root / path
        if source.is_dir():
            shutil.copytree(source, destination, symlinks=True)
        elif source.is_file():
            shutil.copy2(source, destination)

    # ELF DT_NEEDED dependencies (including every Python native extension), plus loader.
    elf_queue = deque([*(root / executable for executable in executables), *root.rglob('*.so')])
    headers = subprocess.check_output(['readelf', '-lW', packages / python], text=True)
    loader_path = re.search(r'Requesting program interpreter: (/[^\]]+)\]', headers)
    if not loader_path:
        raise RuntimeError(f'No ELF interpreter in Debian {arch} {python}')
    interpreter = Path(loader_path[1])
    loader = root / lib / interpreter.name
    shutil.copy2(packages / lib / interpreter.name, loader)
    loader_link = root / interpreter.relative_to('/')
    loader_link.parent.mkdir(parents=True, exist_ok=True)
    if loader_link.resolve() != loader.resolve():
        loader_link.symlink_to(os.path.relpath(loader, loader_link.parent.resolve()))
    libs = {interpreter.name}
    while elf_queue:
        binary = elf_queue.popleft()
        dynamic = subprocess.check_output(['readelf', '-d', binary], text=True)
        for name in re.findall(r'\(NEEDED\).*?\[(.*?)\]', dynamic):
            if name in libs:
                continue
            libs.add(name)
            source = packages / lib / name
            if not source.is_file():
                raise RuntimeError(f'Missing {name} required by {binary}')
            dest = root / lib / name
            shutil.copy2(source, dest)
            elf_queue.append(dest)

    # Retain Debian copyright and license texts for all packages in the dependency closure.
    documentation = packages / 'usr/share/doc'
    licenses_zip = root / 'usr/share/debian-licenses.zip'
    with zipfile.ZipFile(licenses_zip, 'w', zipfile.ZIP_DEFLATED) as packed:
        for item in sorted(documentation.iterdir()):
            if (item / 'copyright').is_file():
                packed.write(item / 'copyright', f'usr/share/doc/{item.name}/copyright')
        for license_file in sorted((packages / 'usr/share/common-licenses').glob('*')):
            if license_file.is_file():
                packed.write(license_file, f'usr/share/common-licenses/{license_file.name}')

if __name__ == '__main__':
    run(sys.argv[1], Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
ASSEMBLE
COPY <<'DOWNLOAD' /build/build-runtime.sh
#!/bin/bash
set -euo pipefail
export LC_ALL=C

# Extract authenticated target packages on the native build host. No target programs run.
target=${1:?usage: build-runtime.sh TARGETPLATFORM OUTPUT_DIRECTORY}
output=${2:?usage: build-runtime.sh TARGETPLATFORM OUTPUT_DIRECTORY}
case "$target" in
    linux/arm/v5) arch=armel ;;
    linux/arm/v7) arch=armhf ;;
    linux/arm64|linux/arm64/v8) arch=arm64 ;;
    linux/amd64) arch=amd64 ;;
    *) echo "Unsupported target platform: $target" >&2; exit 2 ;;
esac

project=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch"/{state/lists/partial,cache/archives/partial,etc/empty.d,packages}
touch "$scratch/state/status"
keyring=/usr/share/keyrings/debian-archive-keyring.gpg
printf '%s\n' \
    "deb [arch=$arch signed-by=$keyring] https://deb.debian.org/debian trixie main" \
    "deb [arch=$arch signed-by=$keyring] https://deb.debian.org/debian-security trixie-security main" \
    > "$scratch/etc/sources.list"
cat > "$scratch/apt.conf" <<EOF
APT::Architecture "$arch";
APT::Architectures { "$arch"; };
Dir::State "$scratch/state";
Dir::State::status "$scratch/state/status";
Dir::Cache "$scratch/cache";
Dir::Etc::sourcelist "$scratch/etc/sources.list";
Dir::Etc::sourceparts "$scratch/etc/empty.d";
Dir::Etc::parts "$scratch/etc/empty.d";
Dir::Etc::main "/dev/null";
Acquire::Languages "none";
Acquire::Retries "3";
Acquire::https::Timeout "30";
APT::Update::Error-Mode "any";
APT::Sandbox::User "$(id -un)";
EOF
export APT_CONFIG="$scratch/apt.conf"
apt-get update
apt-get --assume-yes --no-install-recommends --download-only install \
    python3-requests python3-yaml python3-ipy python3-pexpect python3-paramiko \
    python3-psutil python3-invoke python3-cffi ca-certificates tzdata dash busybox curl iproute2 base-files
for deb in "$scratch"/cache/archives/*.deb; do
    package_arch=$(dpkg-deb -f "$deb" Architecture)
    if [[ "$package_arch" != "$arch" && "$package_arch" != all ]]; then
        echo "Unexpected $package_arch package: $deb (target $arch)" >&2
        exit 1
    fi
    dpkg-deb -x "$deb" "$scratch/packages"
done
python3 "$project/assemble.py" "$arch" "$scratch/packages" "$output"
DOWNLOAD

ARG TARGETPLATFORM
RUN bash build-runtime.sh "$TARGETPLATFORM" /out/rootfs

# Resolve requirements on the actual target interpreter. This sees the system packages,
# so pip only installs missing requirements and private copies of required upgrades.
FROM scratch AS python-deps
COPY --from=tools /out/rootfs/ /
COPY --from=tools /tmp/pip.whl /tmp/pip.whl
COPY requirements.txt /tmp/requirements.txt
ENV PYTHONDONTWRITEBYTECODE=1
RUN /usr/bin/python3 -m venv --without-pip --system-site-packages /opt/venv \
    && PYTHONPATH=/tmp/pip.whl /opt/venv/bin/python -m pip install \
        --disable-pip-version-check --no-cache-dir --no-compile --only-binary=:all: \
        -r /tmp/requirements.txt

# Copy only installed packages and the current checkout's application. Config is mounted at runtime.
FROM tools AS release
ARG TARGETPLATFORM
COPY --from=python-deps /opt/venv/ /out/rootfs/opt/venv/
COPY main.py type.py /out/rootfs/usr/src/app/
COPY methods/ /out/rootfs/usr/src/app/methods/
COPY providers/ /out/rootfs/usr/src/app/providers/
RUN set -eu; \
    bytes="$(du -s -B1 /out/rootfs | cut -f1)"; \
    tar -C /out/rootfs -cf /tmp/ddns-layer.tar .; \
    tar_bytes="$(stat -c %s /tmp/ddns-layer.tar)"; \
    rm /tmp/ddns-layer.tar; \
    echo "$TARGETPLATFORM: rootfs $bytes bytes, unpacked tar $tar_bytes bytes"

FROM scratch
COPY --from=release /out/rootfs/ /
ENV PATH=/opt/venv/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1
WORKDIR /usr/src/app
CMD ["python", "main.py", "--config", "/config.yaml"]

