FROM debian:13-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl iproute2 \
        python3-venv \
        python3-ipy \
        python3-librouteros \
        python3-mashumaro \
        python3-paramiko python3-invoke \
        python3-pexpect \
        python3-psutil \
        python3-requests \
        python3-yaml \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/opt/venv/bin:${PATH}"
WORKDIR /usr/src/app
COPY requirements.txt ./

RUN /usr/bin/python3 -m venv --system-site-packages /opt/venv \
    && python -m pip install --no-cache-dir --only-binary=:all: -r requirements.txt

COPY . .
CMD [ "python", "main.py", "--config", "/config.yaml" ]
