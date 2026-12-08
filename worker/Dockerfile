FROM denoland/deno:alpine
WORKDIR /app
COPY src/index.js ./src/index.js
COPY server.js ./server.js
EXPOSE 8787
USER deno
CMD ["run", "--allow-net", "--allow-env=PORT,APP_ID,FIREBASE_SERVICE_ACCOUNT,APNS_AUTH,APNS_SANDBOX_AUTH,APNS_PRODUCTION_AUTH,APNS_BUNDLE_ID", "server.js"]
