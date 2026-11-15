# PostgreSQL 17 + Patroni (автоматическое переключение мастера через etcd)
# Образ закреплён по дайджесту: тег можно перезаписать в реестре, содержимое по sha256 — нет
FROM postgres:17.12-bookworm@sha256:40865bc877a289da75963d97d72b59633f639fc5af7a4e856bfa3714cae5b536

# Patroni и все его зависимости — по lock-файлу с хэшами (requirements.in → pip-compile --generate-hashes)
COPY requirements.txt /tmp/requirements.txt
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv curl ca-certificates \
 && python3 -m venv /opt/patroni \
 && /opt/patroni/bin/pip install --no-cache-dir --require-hashes -r /tmp/requirements.txt \
 && apt-get clean && rm -rf /var/lib/apt/lists/* /tmp/requirements.txt

ENV PATH="/opt/patroni/bin:${PATH}"
COPY patroni.yml /etc/patroni/patroni.yml
COPY post_bootstrap.sh /usr/local/bin/post_bootstrap.sh
RUN chmod 755 /usr/local/bin/post_bootstrap.sh

USER postgres
EXPOSE 5432 8008
ENTRYPOINT ["patroni", "/etc/patroni/patroni.yml"]
