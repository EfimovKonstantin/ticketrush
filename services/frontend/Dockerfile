# nginx без root-прав (uid 101, порты 8080/8443)
FROM nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03
COPY nginx.conf /etc/nginx/nginx.conf
COPY proxy.conf /etc/nginx/proxy.conf
COPY html/ /usr/share/nginx/html/
# Версия статики = хэш содержимого: изменился app.js/style.css -> новый URL -> браузер не возьмёт старую копию из кэша
USER root
RUN cd /usr/share/nginx/html && v=$(cat app.js style.css | sha256sum | cut -c1-12) && sed -i "s/__V__/$v/g" index.html
USER 101
