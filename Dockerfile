FROM thecatlady/webhook:2.8.2 AS webhook

FROM alpine:3.24
WORKDIR     /etc/webhook
COPY --from=webhook /usr/local/bin/webhook /usr/local/bin/webhook
COPY assets /etc/webhook/assets
ENV SHARED_DIR_PATH=/etc/webhook/shared
RUN apk upgrade --no-cache && \
    apk add --no-cache bash docker-cli docker-cli-compose dos2unix gettext-envsubst jq
RUN find /etc/webhook/assets/scripts -type f -name '*.sh' -exec dos2unix {} \;

ENTRYPOINT ["/etc/webhook/assets/scripts/entrypoint.sh"]
