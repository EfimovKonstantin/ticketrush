'use strict';
// TicketRush — одностраничный клиент без фреймворков.
// Безопасность: весь пользовательский текст выводится через textContent (никакого innerHTML),
// поэтому внедрить скрипт (XSS) через название события или email невозможно.
// Плюс CSP в nginx запрещает inline-скрипты и скрипты с чужих доменов.
(() => {
  const view = document.getElementById('view');
  const nav = document.getElementById('nav');
  const toastEl = document.getElementById('toast');
  const instanceEl = document.getElementById('instance');

  let me = null;          // текущий пользователь
  let afterLogin = null;  // куда вернуться после входа
  let holdTimer;
  const rights = {
    'events.write': 'Управление событиями',
    'users.manage': 'Управление пользователями и ролями',
    'status.read': 'Просмотр состояния системы',
  };
  const can = (key) => me?.role === 'admin' || me?.permissions?.includes(key);
  const hasAdminAccess = () => Object.keys(rights).some(can);

  // ------------------------------------------------------------------ утилиты
  function h(tag, attrs, ...children) {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v === null || v === undefined || v === false) continue;
      if (k === 'class') el.className = v;
      else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
      else el.setAttribute(k, v === true ? '' : String(v));
    }
    for (const c of children.flat(Infinity)) {
      if (c === null || c === undefined || c === false) continue;
      el.append(c instanceof Node ? c : document.createTextNode(String(c)));
    }
    return el;
  }

  function refreshButton(label, refresh) {
    const button = h('button', { class: 'btn secondary small', onclick: async () => {
      button.disabled = true;
      try { await refresh(); }
      catch (err) { toast(err.message, 'error'); }
      finally { button.disabled = false; }
    } }, label);
    return button;
  }

  let toastTimer = null;
  function toast(message, kind) {
    toastEl.textContent = message;
    toastEl.className = 'toast ' + (kind || '');
    toastEl.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { toastEl.hidden = true; }, 4500);
  }

  async function api(method, path, body) {
    const opts = { method, credentials: 'same-origin', headers: {} };
    if (body !== undefined) {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(body);
    }
    let res;
    try {
      res = await fetch('/api' + path, opts);
    } catch (e) {
      const err = new Error('Нет связи с сервером');
      err.status = 0;
      throw err;
    }
    const text = await res.text();
    let data = null;
    if (text) {
      try { data = JSON.parse(text); } catch (e) { data = { detail: text.slice(0, 200) }; }
    }
    if (!res.ok) {
      let message = `Ошибка ${res.status}`;
      if (res.status === 429) message = 'Слишком много запросов — подождите немного';
      if (data && typeof data.detail === 'string') message = data.detail;
      const err = new Error(message);
      err.status = res.status;
      if (res.status === 401 && me) { me = null; renderNav(); }
      throw err;
    }
    return { data, res };
  }

  const pad = (n) => String(n).padStart(2, '0');
  const fmtDate = (iso) => new Date(iso).toLocaleString('ru-RU', {
    day: 'numeric', month: 'long', year: 'numeric', hour: '2-digit', minute: '2-digit',
  });
  const fmtRub = (n) => Number(n).toLocaleString('ru-RU') + ' ₽';
  const fmtTtl = (sec) => `${Math.floor(sec / 60)}:${pad(sec % 60)}`;
  const toLocalInput = (iso) => {
    const d = new Date(iso);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
  };

  const STATUS = {
    PENDING: ['Обрабатывается', 'warn'],
    CONFIRMED: ['Подтверждена', 'ok'],
    CANCELLED: ['Отменена', ''],
    FAILED: ['Не удалась', 'bad'],
  };

  // ------------------------------------------------------------------ навигация
  function renderNav() {
    const hash = location.hash || '#/';
    const link = (href, text) => h('a', { href, class: hash === href ? 'active' : '' }, text);
    const items = [link('#/', 'Афиша')];
    if (me) {
      items.push(link('#/bookings', 'Мои брони'));
      if (hasAdminAccess()) items.push(link('#/admin', 'Админка'));
      items.push(h('span', { class: 'who' }, me.email));
      items.push(h('button', { class: 'btn secondary small', onclick: logout }, 'Выйти'));
    } else {
      items.push(link('#/login', 'Вход'));
      items.push(h('a', { href: '#/register', class: 'btn small' }, 'Регистрация'));
    }
    nav.replaceChildren(...items);
  }

  async function loadMe() {
    try { me = (await api('GET', '/auth/me')).data; } catch (e) { me = null; }
    renderNav();
  }

  async function logout() {
    try { await api('POST', '/auth/logout'); } catch (e) { /* сессия уже недействительна */ }
    me = null;
    renderNav();
    location.hash = '#/';
    toast('Вы вышли из системы');
  }

  function needLogin(returnTo) {
    if (me) return false;
    afterLogin = returnTo;
    location.hash = '#/login';
    return true;
  }

  // ------------------------------------------------------------------ афиша
  async function viewEvents() {
    const { data, res } = await api('GET', '/events');
    const fromCache = res.headers.get('X-Cache') === 'HIT';
    view.replaceChildren(
      h('div', { class: 'page-head' },
        h('h1', {}, 'Афиша'),
        // откуда пришёл ответ — служебная информация, покупателям её не показываем
        can('status.read')
          ? h('span', {
              class: 'badge ' + (fromCache ? 'ok' : 'info'),
              title: 'Кэш хранится 30 секунд',
            }, fromCache ? 'X-Cache: HIT — из Redis' : 'X-Cache: MISS — из PostgreSQL')
          : null),
      data.length
        ? h('div', { class: 'grid-cards' }, data.map((ev) => h('div', { class: 'card' },
            h('div', { class: 'muted small' }, fmtDate(ev.starts_at)),
            h('h3', {}, ev.title),
            h('div', { class: 'muted' }, ev.venue),
            h('div', { class: 'spacer' }),
            h('div', { class: 'price' }, fmtRub(ev.price_rub)),
            h('a', { class: 'btn', href: `#/event/${ev.id}` }, 'Выбрать места'))))
        : h('p', { class: 'muted' }, 'Пока нет событий'),
    );
  }

  // ------------------------------------------------------------------ схема зала
  async function viewEvent(id) {
    let state = null;
    let busy = false;
    const head = h('div');
    const hall = h('div', { class: 'hall' });
    const side = h('div', { class: 'panel' });
    view.replaceChildren(head, h('div', { class: 'layout-2' }, h('div', { class: 'panel' }, hall), side));

    const key = (r, s) => `${r}:${s}`;

    async function refresh() {
      try {
        state = (await api('GET', `/events/${id}/seats`)).data;
        render();
      } catch (e) {
        if (e.status === 404) {
          if (!head.isConnected) return;
          clearInterval(holdTimer);
          view.replaceChildren(h('h2', {}, 'Событие не найдено'), h('a', { href: '#/' }, '← К афише'));
        } else {
          toast(e.message, 'error');
        }
      }
    }

    function render() {
      const ev = state.event;
      head.replaceChildren(h('div', { class: 'page-head' },
        h('div', {},
          h('h1', {}, ev.title),
          h('div', { class: 'muted' }, `${ev.venue} · ${fmtDate(ev.starts_at)} · ${fmtRub(ev.price_rub)} за место`)),
        refreshButton('Обновить места', () => !busy && refresh()),
        h('a', { href: '#/' }, '← Афиша')));

      const booked = new Set(state.booked.map(([r, s]) => key(r, s)));
      const held = new Set(state.held.map(([r, s]) => key(r, s)));
      const mine = new Set(state.mine.map(([r, s]) => key(r, s)));

      const grid = h('div', { class: 'seat-grid' });
      grid.style.gridTemplateColumns = `24px repeat(${ev.seats_per_row}, 28px)`;
      for (let r = 1; r <= ev.rows; r += 1) {
        grid.append(h('div', { class: 'row-label' }, r));
        for (let s = 1; s <= ev.seats_per_row; s += 1) {
          const k = key(r, s);
          let cls = 'free';
          let what = 'свободно';
          if (booked.has(k)) { cls = 'booked'; what = 'продано'; }
          else if (mine.has(k)) { cls = 'mine'; what = 'выбрано вами'; }
          else if (held.has(k)) { cls = 'held'; what = 'выбирает другой покупатель'; }
          grid.append(h('button', {
            class: `seat ${cls}`,
            title: `Ряд ${r}, место ${s} — ${what}`,
            disabled: cls === 'booked' || cls === 'held',
            onclick: () => toggleSeat(r, s, cls),
          }, s));
        }
      }
      hall.replaceChildren(
        h('div', { class: 'stage' }, 'СЦЕНА / ЭКРАН'),
        grid,
        h('div', { class: 'legend' },
          h('span', {}, h('i', { class: 'l-free' }), 'свободно'),
          h('span', {}, h('i', { class: 'l-mine' }), 'ваш выбор'),
          h('span', {}, h('i', { class: 'l-held' }), 'выбирает другой покупатель'),
          h('span', {}, h('i', { class: 'l-booked' }), 'продано')),
      );

      const chosen = state.mine.slice().sort((a, b) => a[0] - b[0] || a[1] - b[1]);
      // DOM-метод replaceChildren выводит null как текст "null", поэтому пустые блоки отфильтровываем
      side.replaceChildren(...[
        h('h2', {}, 'Ваш выбор'),
        chosen.length
          ? h('ul', { class: 'summary-list' }, chosen.map(([r, s]) => h('li', {}, `ряд ${r}, место ${s}`)))
          : h('p', { class: 'muted' }, me ? 'Нажмите на свободное место на схеме' : 'Войдите, чтобы выбрать места'),
        chosen.length ? h('p', {}, 'Итого: ', h('b', {}, fmtRub(ev.price_rub * chosen.length))) : null,
        chosen.length && state.mine_ttl !== null
          ? h('p', { class: 'muted small' }, 'Места удерживаются ещё ',
              h('span', { class: 'timer', id: 'hold-timer' }, fmtTtl(state.mine_ttl)))
          : null,
        h('button', { class: 'btn', disabled: !chosen.length || busy, onclick: book }, 'Забронировать'),
        h('p', { class: 'muted small mt' },
          `Можно выбрать до ${state.max_seats} мест. Выбранные места закрепляются за вами на 10 минут — `
          + 'если не оформить бронь, они освободятся автоматически.'),
      ].filter(Boolean));
    }

    async function toggleSeat(r, s, cls) {
      if (needLogin(location.hash)) return;
      if (busy) return;
      busy = true;
      try {
        if (cls === 'mine') await api('DELETE', `/events/${id}/holds/${r}/${s}`);
        else await api('POST', `/events/${id}/holds`, { row: r, seat: s });
      } catch (e) {
        toast(e.message, 'error');
      }
      busy = false;
      await refresh();
    }

    async function book() {
      if (busy) return;
      busy = true;
      render();
      try {
        await api('POST', '/bookings', {
          booking_id: crypto.randomUUID(),   // ключ идемпотентности
          event_id: Number(id),
          seats: state.mine.map(([row, seat]) => ({ row, seat })),
        });
        toast('Бронь создана и передана в обработку', 'ok');
        location.hash = '#/bookings';
      } catch (e) {
        toast(e.message, 'error');
        busy = false;
        await refresh();
      }
    }

    await refresh();
    if (!head.isConnected) return;
    holdTimer = setInterval(() => {
      if (state && state.mine_ttl > 0) {
        state.mine_ttl -= 1;
        const t = document.getElementById('hold-timer');
        if (t) t.textContent = fmtTtl(state.mine_ttl);
        if (!state.mine_ttl && !busy) {
          state.mine = [];
          render();
          toast('Время выбора истекло. Обновите места.');
        }
      }
    }, 1000);
  }

  // ------------------------------------------------------------------ мои брони
  async function viewBookings() {
    if (needLogin('#/bookings')) return;
    const box = h('div');
    view.replaceChildren(h('div', { class: 'page-head' }, h('h1', {}, 'Мои брони'),
      refreshButton('Обновить брони', refresh)), box);

    async function cancel(bookingId) {
      try {
        await api('DELETE', `/bookings/${bookingId}`);
        toast('Бронь отменена, места освобождены', 'ok');
      } catch (e) {
        toast(e.message, 'error');
      }
      await refresh();
    }

    async function refresh() {
      const { data } = await api('GET', '/bookings');
      if (!data.length) {
        box.replaceChildren(h('p', { class: 'muted' }, 'Броней пока нет. ', h('a', { href: '#/' }, 'Перейти к афише')));
        return;
      }
      box.replaceChildren(h('div', { class: 'panel table-wrap' }, h('table', {},
        h('thead', {}, h('tr', {}, ['Событие', 'Места', 'Сумма', 'Статус', 'Код билета', ''].map((t) => h('th', {}, t)))),
        h('tbody', {}, data.map((b) => {
          const [label, kind] = STATUS[b.status] || [b.status, ''];
          return h('tr', {},
            h('td', {}, h('div', {}, b.title), h('div', { class: 'muted small' }, fmtDate(b.starts_at))),
            h('td', { class: 'small' }, b.seats),
            h('td', { class: 'nowrap' }, fmtRub(b.total_rub)),
            h('td', {}, h('span', { class: `badge ${kind}` }, label)),
            h('td', {}, b.ticket_code ? h('span', { class: 'ticket-code' }, b.ticket_code) : h('span', { class: 'muted' }, '—')),
            h('td', {}, ['PENDING', 'CONFIRMED'].includes(b.status)
              ? h('button', { class: 'btn danger small', onclick: () => cancel(b.id) }, 'Отменить')
              : null));
        })))));
    }

    await refresh();
  }

  // ------------------------------------------------------------------ вход / регистрация
  function viewAuth(mode) {
    const isLogin = mode === 'login';
    const email = h('input', { type: 'email', required: true, autocomplete: 'email', maxlength: 254 });
    const password = h('input', {
      type: 'password', required: true, minlength: isLogin ? 8 : 12, maxlength: 128,
      autocomplete: isLogin ? 'current-password' : 'new-password',
    });
    const submit = h('button', { class: 'btn', type: 'submit' }, isLogin ? 'Войти' : 'Зарегистрироваться');
    const form = h('form', {
      class: 'stack',
      onsubmit: async (e) => {
        e.preventDefault();
        submit.disabled = true;
        try {
          me = (await api('POST', isLogin ? '/auth/login' : '/auth/register',
            { email: email.value, password: password.value })).data;
          renderNav();
          toast(isLogin ? 'Добро пожаловать!' : 'Аккаунт создан', 'ok');
          location.hash = afterLogin || '#/';
          afterLogin = null;
        } catch (err) {
          toast(err.message, 'error');
          submit.disabled = false;
        }
      },
    },
    h('label', {}, 'Email', email),
    h('label', {}, isLogin ? 'Пароль' : 'Пароль (не короче 12 символов)', password),
    isLogin ? null : h('p', { class: 'muted small' },
      'Простые и распространённые пароли (12345678, qwerty, password…) не принимаются. '
      + 'Удобно взять фразу из 3–4 не связанных слов, например «лампа-кактус-самокат».'),
    submit,
    h('p', { class: 'muted small' }, isLogin
      ? ['Нет аккаунта? ', h('a', { href: '#/register' }, 'Зарегистрируйтесь')]
      : ['Уже есть аккаунт? ', h('a', { href: '#/login' }, 'Войдите')]));
    view.replaceChildren(h('div', { class: 'panel auth-box' }, h('h1', {}, isLogin ? 'Вход' : 'Регистрация'), form));
    email.focus();
  }

  // ------------------------------------------------------------------ администрирование
  async function loadAccess(box) {
    const refresh = () => loadAccess(box);
    const head = h('div', { class: 'page-head' }, h('h2', {}, 'Пользователи и роли'),
      refreshButton('Обновить список', refresh));
    let data;
    try {
      data = (await api('GET', '/admin/access')).data;
    } catch (err) {
      box.replaceChildren(head, h('p', {}, err.message));
      return;
    }
    if (!can('users.manage')) return;
    const { users, roles } = data;
    async function save(method, path, body) {
      if (box.inert || !can('users.manage')) return;
      box.inert = true;
      try {
        await api(method, '/admin/' + path, body);
        toast('Изменения сохранены', 'ok');
        if (!box.isConnected) return;
        const previous = Object.keys(rights).filter(can).join();
        await loadMe();
        if (!box.isConnected) return;
        if (previous !== Object.keys(rights).filter(can).join()) await router();
        else await refresh();
      } catch (err) {
        toast(err.message, 'error');
      } finally {
        box.inert = false;
      }
    }

    const roleSelect = (selected, label) => h('select', { 'aria-label': label, required: true },
      roles.map(({ name }) => h('option', { value: name, selected: selected === name }, name)));
    const check = (text, input) => h('label', { class: 'check' }, input, text);
    const editor = h('div', { class: 'panel' });
    function editRole(role) {
      const name = h('input', { required: true, value: role?.name, readonly: !!role });
      const boxes = Object.keys(rights).map((key) => h('input', {
        type: 'checkbox', value: key, checked: role?.permissions.includes(key),
      }));
      editor.replaceChildren(h('h3', {}, role ? 'Изменить права' : 'Новая роль'),
        h('form', { class: 'stack', onsubmit: (e) => {
          e.preventDefault();
          const value = name.value.trim();
          if (!value || (!role && roles.some((r) => r.name.toLowerCase() === value.toLowerCase()))) {
            toast('Укажите уникальное название роли', 'error');
            return;
          }
          save('POST', 'roles', { name: value, permissions: boxes.filter((b) => b.checked).map((b) => b.value) });
        } }, h('label', {}, 'Название роли', name),
        boxes.map((b) => check(rights[b.value], b)),
        h('div', { class: 'actions' },
          h('button', { class: 'btn' }, role ? 'Сохранить права' : 'Создать роль'),
          role && h('button', { class: 'btn secondary', type: 'button', onclick: () => editRole() }, 'Отмена'))));
    }
    editRole();
    const list = h('div', { class: 'panel' }, h('h3', {}, 'Роли'), roles.map((role) =>
      h('div', { class: 'access-row' },
        h('div', {}, h('strong', {}, role.name),
          h('div', { class: 'muted small' }, role.permissions.map((p) => rights[p] || p).join(', ') || 'Без прав администрирования')),
        ['admin', 'user'].includes(role.name) ? h('span', { class: 'badge' }, 'Системная')
          : h('button', { class: 'btn secondary small', onclick: () => {
            editRole(role);
            editor.scrollIntoView({ block: 'nearest' });
          } }, 'Изменить'))));

    const email = h('input', { type: 'email', required: true, maxlength: 254 });
    const password = h('input', { type: 'password', required: true, minlength: 12, maxlength: 128, autocomplete: 'new-password' });
    const role = roleSelect('user', 'Роль нового пользователя');
    const create = h('form', { class: 'inline-grid', onsubmit: (e) => {
      e.preventDefault();
      save('POST', 'users', { email: email.value.trim(), password: password.value, role: role.value });
    } }, h('label', {}, 'Электронная почта', email), h('label', {}, 'Пароль от 12 символов', password),
    h('label', {}, 'Роль', role), h('button', { class: 'btn' }, 'Создать пользователя'));
    const rows = users.map((user) => {
      const select = roleSelect(user.role, 'Роль для ' + user.email);
      const blocked = h('input', { type: 'checkbox', checked: user.blocked });
      return h('form', { class: 'access-row', onsubmit: (e) => {
        e.preventDefault();
        save('PUT', 'users/' + encodeURIComponent(user.id), { role: select.value, blocked: blocked.checked });
      } }, h('strong', {}, user.email), select, check('Заблокирован', blocked),
      h('button', { class: 'btn small' }, 'Сохранить'));
    });
    box.replaceChildren(head, h('div', { class: 'access-grid' }, list, editor),
      h('div', { class: 'panel mt' }, h('h3', {}, 'Новый пользователь'), create),
      h('div', { class: 'panel mt' }, h('h3', {}, 'Пользователи'), rows));
  }

  async function viewAdmin() {
    if (needLogin('#/admin')) return;
    if (!hasAdminAccess()) {
      view.replaceChildren(h('h2', {}, 'Нет доступа к администрированию'));
      return;
    }
    const statusBox = h('div', { class: 'status-grid' });
    const tableBox = h('div');
    const formBox = h('div', { class: 'panel mt' });
    let editing = null;

    view.replaceChildren(h('h1', {}, 'Администрирование'));
    const tasks = [];
    if (can('status.read')) {
      view.append(h('div', { class: 'page-head' }, h('h2', {}, 'Состояние системы'),
        refreshButton('Обновить состояние', refreshStatus)), statusBox);
      tasks.push(refreshStatus());
    }
    if (can('users.manage')) {
      const box = h('div');
      view.append(box);
      tasks.push(loadAccess(box));
    }
    if (can('events.write')) {
      view.append(h('h2', {}, 'События'), tableBox, formBox);
      renderForm();
      tasks.push(refreshEvents().catch((err) => { tableBox.textContent = err.message; }));
    }
    await Promise.all(tasks);

    async function refreshStatus() {
      try {
        const { data: s } = await api('GET', '/status');
        const item = (title, ok, value) => h('div', { class: 'status-item' },
          h('div', { class: 'k' }, title),
          h('div', { class: 'v' }, h('span', { class: `badge ${ok ? 'ok' : 'bad'}` }, ok ? 'OK' : 'FAIL'), ' ', value));
        statusBox.replaceChildren(
          item('Экземпляр API', true, s.instance),
          item('PostgreSQL', s.postgres.ok, s.postgres.ok ? `${s.postgres.node} (${s.postgres.role})` : s.postgres.error),
          item('Redis', s.redis.ok, s.redis.ok ? 'доступен' : s.redis.error),
          item('RabbitMQ', s.rabbitmq.ok, s.rabbitmq.ok ? `узел ${s.rabbitmq.node}` : s.rabbitmq.error),
        );
      } catch (e) {
        statusBox.replaceChildren(h('div', { class: 'status-item' }, h('span', { class: 'badge bad' }, 'Ошибка'), ' ', e.message));
      }
    }

    async function remove(ev) {
      try {
        await api('DELETE', `/admin/events/${ev.id}`);
        toast('Событие удалено', 'ok');
      } catch (e) {
        toast(e.message, 'error');
      }
      await refreshEvents();
    }

    async function refreshEvents() {
      const { data } = await api('GET', '/events');
      tableBox.replaceChildren(h('div', { class: 'panel table-wrap' }, h('table', {},
        h('thead', {}, h('tr', {}, ['ID', 'Название', 'Площадка', 'Дата', 'Цена', 'Зал', ''].map((t) => h('th', {}, t)))),
        h('tbody', {}, data.map((ev) => h('tr', {},
          h('td', { class: 'mono' }, ev.id),
          h('td', {}, ev.title),
          h('td', { class: 'small' }, ev.venue),
          h('td', { class: 'small' }, fmtDate(ev.starts_at)),
          h('td', { class: 'nowrap' }, fmtRub(ev.price_rub)),
          h('td', { class: 'small' }, `${ev.rows}×${ev.seats_per_row}`),
          h('td', {}, h('div', { class: 'actions' },
            h('button', { class: 'btn secondary small', onclick: () => { editing = ev; renderForm(); formBox.scrollIntoView({ behavior: 'smooth' }); } }, 'Изменить'),
            h('button', { class: 'btn danger small', onclick: () => remove(ev) }, 'Удалить')))))))));
    }

    function renderForm() {
      const ev = editing;
      const f = {
        title: h('input', { required: true, maxlength: 200, value: ev ? ev.title : '' }),
        venue: h('input', { required: true, maxlength: 200, value: ev ? ev.venue : '' }),
        starts_at: h('input', { type: 'datetime-local', required: true, value: ev ? toLocalInput(ev.starts_at) : '' }),
        price_rub: h('input', { type: 'number', min: 0, max: 1000000, required: true, value: ev ? ev.price_rub : 1000 }),
        rows: h('input', { type: 'number', min: 1, max: 20, required: true, value: ev ? ev.rows : 8, disabled: !!ev }),
        seats: h('input', { type: 'number', min: 1, max: 30, required: true, value: ev ? ev.seats_per_row : 12, disabled: !!ev }),
      };
      const form = h('form', {
        class: 'inline-grid',
        onsubmit: async (e) => {
          e.preventDefault();
          const body = {
            title: f.title.value,
            venue: f.venue.value,
            starts_at: new Date(f.starts_at.value).toISOString(),
            price_rub: Number(f.price_rub.value),
          };
          try {
            if (ev) {
              await api('PUT', `/admin/events/${ev.id}`, body);
              toast('Событие обновлено', 'ok');
            } else {
              body.rows = Number(f.rows.value);
              body.seats_per_row = Number(f.seats.value);
              await api('POST', '/admin/events', body);
              toast('Событие создано', 'ok');
            }
            editing = null;
            renderForm();
            await refreshEvents();
          } catch (err) {
            toast(err.message, 'error');
          }
        },
      },
      h('label', {}, 'Название', f.title),
      h('label', {}, 'Площадка', f.venue),
      h('label', {}, 'Дата и время', f.starts_at),
      h('label', {}, 'Цена, ₽', f.price_rub),
      h('label', {}, 'Рядов', f.rows),
      h('label', {}, 'Мест в ряду', f.seats),
      h('div', { class: 'actions' },
        h('button', { class: 'btn', type: 'submit' }, ev ? 'Сохранить' : 'Создать'),
        ev ? h('button', { class: 'btn secondary', type: 'button', onclick: () => { editing = null; renderForm(); } }, 'Отмена') : null));
      formBox.replaceChildren(h('h2', {}, ev ? `Редактирование события #${ev.id}` : 'Новое событие'), form);
    }

  }

  // ------------------------------------------------------------------ маршрутизация
  const routes = [
    [/^#?\/?$/, () => viewEvents()],
    [/^#\/event\/(\d+)$/, (id) => viewEvent(id)],
    [/^#\/bookings$/, () => viewBookings()],
    [/^#\/login$/, () => viewAuth('login')],
    [/^#\/register$/, () => viewAuth('register')],
    [/^#\/admin$/, () => viewAdmin()],
  ];

  async function router() {
    clearInterval(holdTimer);
    renderNav();
    const hash = location.hash || '#/';
    for (const [re, handler] of routes) {
      const m = hash.match(re);
      if (m) {
        view.replaceChildren(h('p', { class: 'muted' }, 'Загрузка…'));
        try {
          await handler(...m.slice(1));
        } catch (e) {
          view.replaceChildren(h('div', { class: 'panel' }, h('h2', {}, 'Не удалось загрузить страницу'), h('p', { class: 'muted' }, e.message)));
        }
        return;
      }
    }
    view.replaceChildren(h('h2', {}, 'Страница не найдена'), h('a', { href: '#/' }, '← К афише'));
  }

  window.addEventListener('hashchange', router);
  (async () => {
    await loadMe();
    await router();
    try {
      instanceEl.textContent = (await api('GET', '/hello')).data.instance;
    } catch (e) {
      instanceEl.textContent = 'недоступен';
    }
  })();
})();
