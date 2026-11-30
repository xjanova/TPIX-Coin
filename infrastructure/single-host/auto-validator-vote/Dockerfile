# tpix-auto-validator-vote — Node + docker CLI เท่านั้น (เครื่องเชนไม่ต้องติดตั้งอะไรเพิ่ม)
#   docker build -t tpix-auto-validator-vote:local infrastructure/single-host/auto-validator-vote
# รันด้วย tpix-auto-validator-vote.service (docker.sock + /state + /run แบบอ่านอย่างเดียว)
FROM node:20-alpine3.20

# docker-cli: สั่ง `docker exec tpix-validator-N polygon-edge ibft …` ผ่าน docker.sock ของเครื่อง
# flock มากับ busybox (ใช้ตรวจ /run/tpix-chain-maint.lock)
RUN apk add --no-cache docker-cli

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund && npm cache clean --force
COPY lib.js watcher.js auto-vote.js ./

ENTRYPOINT ["node", "/app/auto-vote.js"]
