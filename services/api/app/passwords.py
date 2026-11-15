"""Политика паролей — проверяется при регистрации.

Основа — NIST SP 800-63B и рекомендации OWASP:
  * длина не меньше 12 символов (верхняя граница 128 — в схеме запроса);
  * пароль не должен быть угадываемым. Библиотека zxcvbn (Dropbox) оценивает, сколько попыток
    понадобится для подбора: учитывает словари самых частых паролей, слова, имена, даты, раскладку
    клавиатуры (qwerty, 1qaz2wsx), последовательности (abc, 12345) и повторы (aaa). Требуем оценку
    не ниже 3 из 4 — это больше 10^8 попыток, а с argon2id каждая попытка дорогая;
  * пароль не должен содержать email пользователя и название сервиса;
  * НЕ требуем «заглавная + цифра + спецсимвол»: NIST прямо не рекомендует такие правила —
    они дают «Password123!», а не стойкость. Длинная фраза из нескольких слов надёжнее.

Проверка по базам утечек (Have I Been Pwned) сознательно не используется: у API нет выхода
в интернет (сеть internal), а словарь частых паролей zxcvbn встроен в библиотеку.
"""
from zxcvbn import zxcvbn

MIN_LENGTH = 12
MIN_SCORE = 3
_ZXCVBN_MAX_LENGTH = 72          # zxcvbn анализирует не больше 72 символов (и ограничивает время проверки)
_SERVICE_WORDS = ["ticketrush", "ticket", "tickets", "билет", "билеты"]

# Что именно нашла zxcvbn — понятным языком
_PATTERNS = {
    "dictionary": "распространённый пароль или слово",
    "spatial": "раскладку клавиатуры (qwerty, 1qaz)",
    "sequence": "последовательность (abc, 12345)",
    "repeat": "повторы (aaa, abcabc)",
    "date": "дату",
    "regex": "год",
}


class WeakPassword(ValueError):
    """Пароль не соответствует политике; текст — сообщение для пользователя."""


def check(password: str, email: str) -> None:
    if len(password) < MIN_LENGTH:
        raise WeakPassword(f"Пароль должен быть не короче {MIN_LENGTH} символов")

    email = email.lower()
    local_part = email.split("@")[0]
    lowered = password.lower()
    if email in lowered or (len(local_part) >= 3 and local_part in lowered):
        raise WeakPassword("Пароль не должен содержать ваш email")

    result = zxcvbn(password[:_ZXCVBN_MAX_LENGTH], user_inputs=[email, local_part, *_SERVICE_WORDS])
    if result["score"] < MIN_SCORE:
        found = sorted({_PATTERNS[m["pattern"]] for m in result["sequence"] if m["pattern"] in _PATTERNS})
        reason = f" — содержит {', '.join(found)}" if found else ""
        raise WeakPassword(
            f"Слишком простой пароль{reason}. Возьмите фразу из 3–4 не связанных слов "
            "или пароль из менеджера паролей"
        )


if __name__ == "__main__":
    # Демонстрация политики: docker exec api-1 python -m app.passwords <email> <пароль> [<пароль> ...]
    import sys

    who, *candidates = sys.argv[1:]
    for candidate in candidates:
        try:
            check(candidate, who)
            print(f"\033[32m  принят  \033[0m {candidate}")
        except WeakPassword as e:
            print(f"\033[31m отклонён \033[0m {candidate:<26} {e}")
