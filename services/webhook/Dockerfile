FROM almir/webhook:2.8.3
LABEL org.opencontainers.image.source https://github.com/erebe/personal-server

# 2.8.3 supplies the UID 1000 webhook user; apk still needs root during the build.
USER root
RUN apk add --no-cache kubectl

USER webhook
