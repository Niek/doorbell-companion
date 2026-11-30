FROM denoland/deno:alpine
WORKDIR /app
COPY src/index.js ./src/index.js
COPY server.js ./server.js
EXPOSE 8787
USER deno
CMD ["run", "--allow-net", "--allow-env", "server.js"]
