FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -r -g 10001 labca && useradd -r -u 10001 -g labca -M -s /usr/sbin/nologin labca

WORKDIR /app
COPY app.py ledger.py renewal.py rng_check.py scope.py serials.py seed.sql /app/
RUN chmod 0644 /app/*

USER 10001:10001
EXPOSE 8000
CMD ["python", "app.py"]
