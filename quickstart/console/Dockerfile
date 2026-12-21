# fetchtax console: the quickstart's web UI and the server piece that holds
# the Supabase secret key. See quickstart/README.md.
FROM denoland/deno:2.6.1
WORKDIR /app
COPY server.ts ./
COPY public ./public
RUN deno cache server.ts
USER deno
EXPOSE 3000
CMD ["deno", "run", "--allow-net", "--allow-env", "--allow-read=/app/public", "server.ts"]
