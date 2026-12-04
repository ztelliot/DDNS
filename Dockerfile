FROM python:slim

WORKDIR /usr/src/app

COPY requirements.txt ./

RUN apt-get update \
    && apt-get install -y --no-install-recommends libffi8 build-essential libffi-dev \
    && python -m pip install --no-cache-dir -r requirements.txt \
    && apt-get purge -y --auto-remove build-essential libffi-dev \
    && rm -rf /var/lib/apt/lists/* \
    && python -c "import _cffi_backend, nacl.bindings"

RUN apt-get update && \
    apt-get install -y --no-install-recommends curl iproute2 && \
    rm -rf /var/lib/apt/lists/*

COPY . .

CMD [ "python", "main.py", "--config", "/config.yaml" ]
