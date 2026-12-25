FROM node:22-slim
RUN apt-get update && apt-get install -y --no-install-recommends python3 make g++ \
  && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY api/package*.json api/
RUN cd api && npm ci --omit=dev
COPY . .
RUN mkdir -p /app/api/db /app/api/files
WORKDIR /app/api
EXPOSE 8080
CMD ["node", "server.js"]
