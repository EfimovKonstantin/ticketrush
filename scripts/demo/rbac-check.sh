#!/usr/bin/env bash
set +x
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE="https://${DOMAIN:?Задайте DOMAIN в .env}"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
admin="$tmp/admin.cookies"
manager="$tmp/manager.cookies"
body="$tmp/response"
suffix=$(openssl rand -hex 8)
role="manager_$suffix"
email="rbac-$suffix@example.com"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Тело запроса поступает через stdin. Ответы и cookie остаются в закрытом каталоге.
request() {
  local jar=$1 method=$2 path=$3 expected=$4
  local -a data=()
  if [[ $method != GET ]]; then
    data=(-H 'Content-Type: application/json' --data-binary @-)
  fi
  code=$(curl -q -sS --max-time 15 -b "$jar" -c "$jar" \
    -X "$method" "${data[@]}" -o "$body" -w '%{http_code}' "$BASE/api/$path") ||
    fail "$method /api/$path: ошибка curl"
  [[ $code =~ ^($expected)$ ]] || fail "$method /api/$path: HTTP $code, ожидался $expected"
}

step "Создание роли $role с правом events.write"
jq -nc '{email: env.ADMIN_EMAIL, password: env.ADMIN_PASSWORD}' |
  request "$admin" POST auth/login 200
request "$admin" GET admin/access 200
cp "$body" "$tmp/before"
jq -e --arg role "$role" --arg email "$email" '
  all(.roles[]; .name != $role) and all(.users[]; .email != $email and .role != $role)
' "$body" >/dev/null || fail "Роль или пользователь уже существует"
jq -nc --arg name "$role" '{name:$name, permissions:["events.write"]}' |
  request "$admin" POST admin/roles '200|201|204'

step "Создание пользователя и назначение роли"
openssl rand -hex 24 | jq -Rc --arg email "$email" '{email:$email,password:.}' > "$tmp/login"
jq -c '. + {role:"user"}' "$tmp/login" | request "$admin" POST admin/users '200|201'
id=$(jq -er --arg email "$email" --slurpfile before "$tmp/before" '
  select(.email == $email and .role == "user" and .blocked == false)
  | .id as $id | select(all($before[0].users[]; .id != $id)) | .id
' "$body") || fail "Не подтверждено создание нового пользователя"
[[ $id =~ ^[1-9][0-9]*$ ]] || fail "Некорректный ID"

set_manager() {
  local blocked=$1
  jq -nc --arg role "$role" --argjson blocked "$blocked" '{role:$role,blocked:$blocked}' |
    request "$admin" PUT "admin/users/$id" '200|204'
  request "$admin" GET admin/access 200
  jq -e --arg role "$role" --arg email "$email" --argjson id "$id" --argjson blocked "$blocked" '
    any(.roles[]; .name == $role and .permissions == ["events.write"]) and
    any(.users[]; .id == $id and .email == $email and .role == $role and .blocked == $blocked)
  ' "$body" >/dev/null || fail "Не подтверждены права или состояние пользователя (blocked=$blocked)"
}

set_manager false
step "Проверка сессии менеджера и запрета GET /api/status"
request "$manager" POST auth/login 200 < "$tmp/login"
request "$manager" GET auth/me 200
jq -e --argjson id "$id" --arg role "$role" '.id == $id and .role == $role' "$body" >/dev/null ||
  fail "Сессия менеджера не подтверждена"
request "$manager" GET status 403

step "Блокировка, проверка старой сессии и повторного входа"
set_manager true
request "$manager" GET auth/me '200|401|403'
if [[ $code == 200 ]]; then
  jq -e '. == null' "$body" >/dev/null || fail "Сессия осталась активной"
fi
request "$tmp/relogin.cookies" POST auth/login '401|403' < "$tmp/login"
echo "OK: RBAC, тестовый пользователь $id заблокирован"
