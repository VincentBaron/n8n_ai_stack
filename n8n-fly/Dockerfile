# n8n standalone for Fly.io
# We build a minimal image based on upstream official image.
FROM n8nio/n8n:latest

# Set default runtime env (can be overridden via Fly secrets)
ENV N8N_DIAGNOSTICS_ENABLED=false \
    N8N_PERSONALIZATION_ENABLED=false \
    N8N_BASIC_AUTH_ACTIVE=false \
    N8N_HOST=0.0.0.0 \
    N8N_PORT=5678

# Expose n8n http port
EXPOSE 5678

# Ensure workdir exists for volume mount
# Upstream image already uses /home/node, we keep defaults
VOLUME ["/home/node/.n8n"]

# Default command from base image runs n8n
