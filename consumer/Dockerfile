FROM python:3.12-slim

# Install system deps for the web server + curl for healthcheck
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl procps && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

# boto3 needs credentials even when Alternator auth is disabled.
# These dummy values satisfy the SDK's credential chain.
ENV AWS_ACCESS_KEY_ID=dummy
ENV AWS_SECRET_ACCESS_KEY=dummy
ENV AWS_DEFAULT_REGION=us-east-1

# Python deps
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Download the ScyllaDB Alternator client-side load-balancing library.
# The repo may restructure, so we try several branch/path combos.
# If all fail, the inserter's built-in round-robin fallback is used.
RUN apt-get update && apt-get install -y --no-install-recommends git && \
    BASE="https://raw.githubusercontent.com/scylladb/alternator-load-balancing" && \
    ( \
      # Try master branch
      curl -fsSL -o /app/alternator_lb.py    "${BASE}/master/python/alternator_lb.py"    && \
      curl -fsSL -o /app/boto3_alternator.py "${BASE}/master/python/boto3_alternator.py" \
    ) || ( \
      # Try main branch
      curl -fsSL -o /app/alternator_lb.py    "${BASE}/main/python/alternator_lb.py"    && \
      curl -fsSL -o /app/boto3_alternator.py "${BASE}/main/python/boto3_alternator.py" \
    ) || ( \
      # Last resort: shallow-clone the repo and copy files
      git clone --depth 1 https://github.com/scylladb/alternator-load-balancing.git /tmp/alb && \
      find /tmp/alb -name "alternator_lb.py"    -exec cp {} /app/alternator_lb.py    \; && \
      find /tmp/alb -name "boto3_alternator.py" -exec cp {} /app/boto3_alternator.py \; && \
      rm -rf /tmp/alb \
    ) || echo "WARN: alternator_lb library not found — round-robin fallback will be used at runtime"; \
    apt-get purge -y git && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*

# Copy application files
COPY inserter.py consumer.py webserver.py entrypoint.sh ./
COPY templates/ ./templates/

# Shared data directory for the two log files
RUN mkdir -p /app/data

RUN chmod +x entrypoint.sh

EXPOSE 8080

CMD ["./entrypoint.sh"]
