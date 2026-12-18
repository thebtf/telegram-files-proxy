ARG BASE_IMAGE=aiogram/telegram-bot-api:latest
FROM ${BASE_IMAGE}

# Install nginx (Alpine-based image)
RUN apk add --no-cache nginx shadow

COPY --chmod=755 wrapper-entrypoint.sh /wrapper-entrypoint.sh

ENV ALLOWED_IPS=""
ENV PUID=1026
ENV PGID=100
ENV CLIENT_MAX_BODY_SIZE=20m

# 8081 = nginx (API proxy + file serving), 8082 = stats (direct from bot-api)
EXPOSE 8081 8082

ENTRYPOINT ["/wrapper-entrypoint.sh"]
