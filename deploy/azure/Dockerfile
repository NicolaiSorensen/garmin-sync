# The Azure-only helper image, built from this directory:
#   az acr build -r <registry> -t garmin-azure:<tag> deploy/azure
#
# One image, two uses (main.bicep / data.bicep pick by `command`):
#   caddy  the bearer-token check in front of garmin-mcp (Caddyfile)
#   psql   the provision job (provision.sql)
# The garmin-sync image itself is scratch and stays untouched.
FROM caddy:2-alpine
# The copy drops the file capability on the stock binary (cap_net_bind_service), which a
# non-root container without privilege escalation may not exec. Port 8080 needs none.
RUN apk add --no-cache postgresql-client \
    && cp /usr/bin/caddy /usr/local/bin/caddy
COPY Caddyfile /etc/caddy/Caddyfile
COPY provision.sql /opt/garmin/provision.sql
# Caddy wants somewhere to keep state it never uses here.
ENV XDG_CONFIG_HOME=/tmp XDG_DATA_HOME=/tmp
USER 65532:65532
EXPOSE 8080
CMD ["/usr/local/bin/caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
