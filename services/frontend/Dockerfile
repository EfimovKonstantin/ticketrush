FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update && apt-get install -y --no-install-recommends nginx libnginx-mod-http-modsecurity modsecurity-crs libnginx-mod-http-lua && rm -rf /var/lib/apt/lists/*
COPY waf.conf limit.lua /etc/nginx/
COPY nginx.conf /etc/nginx/nginx.conf
COPY proxy.conf /etc/nginx/proxy.conf
COPY html/ /usr/share/nginx/html/
# Версия статики = хэш содержимого: изменился app.js/style.css -> новый URL -> браузер не возьмёт старую копию из кэша
USER root
RUN cd /usr/share/nginx/html && v=$(cat app.js style.css | sha256sum | cut -c1-12) && sed -i "s/__V__/$v/g" index.html
USER 101
