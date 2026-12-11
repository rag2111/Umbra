# UMBRA Shadow Dispatcher - Container App Job image
FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app
COPY requirements.txt .
RUN grep -v '^azure-functions' requirements.txt > requirements.job.txt \
    && pip install -r requirements.job.txt \
    && rm requirements.job.txt

COPY umbra_dispatcher/ ./umbra_dispatcher/
COPY job_main.py .

RUN useradd --system --uid 10001 --no-create-home umbra
USER 10001

ENTRYPOINT ["python", "job_main.py"]
