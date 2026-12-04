# Docker 入口：Render / Koyeb / Railway / Altare Docker App 等
# 构建：docker build -t you/app . && docker push you/app
FROM alpine:3.20
RUN apk add --no-cache ca-certificates curl tzdata
WORKDIR /app
COPY app.sh /app/app.sh
ENV DATA_DIR=/app/.cache/.s
CMD ["sh", "/app/app.sh"]
