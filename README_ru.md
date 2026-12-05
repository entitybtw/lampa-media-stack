# Медиа-стек для Lampa

Самостоятельно размещаемый стек «поиск → скачивание → медиатека →
воспроизведение» для [Lampa](https://github.com/yumata/lampa), построенный
вокруг qBittorrent, Jackett, FlareSolverr, TorrServer и (опционально)
Jellyfin.

Стек намеренно небольшой:

* **TorrServer** раздаёт торренты и умеет транскодировать AC3/DTS через
  GStreamer.
* **Jackett + FlareSolverr** ищут на публичных и приватных трекерах,
  включая tracker и tracker.
* **media-api** (этот репозиторий) — Python-сервис без сторонних
  зависимостей: собирает Torznab-результаты, отправляет загрузки в
  qBittorrent, переносит готовые файлы в медиатеку формата Jellyfin и
  отдаёт её по HTTP.
* **modification.js** — плагин Lampa: заменяет стандартный парсер торрентов,
  добавляет автовоспроизведение, экран «Скачивания» и экран «Медиатека» с
  просмотром папок, прямым воспроизведением, ручным переопределением,
  прикреплением субтитров и скачиванием целого сезона.
* **Jellyfin** опционален. Локальное воспроизведение работает без него;
  Jellyfin нужен только для классического интерфейса медиасервера и
  метаданных.

> **Язык:** [English version](README.md)

---

## Содержание

1. [Возможности](#возможности)
2. [Архитектура](#архитектура)
3. [Требования](#требования)
4. [Структура репозитория](#структура-репозитория)
5. [Установка](#установка)
6. [Настройка](#настройка)
7. [Использование плагина Lampa](#использование-плагина-lampa)
8. [API](#api)
9. [Ограничения локального воспроизведения](#ограничения-локального-воспроизведения)
10. [Диагностика](#диагностика)
11. [Безопасность](#безопасность)
12. [Обслуживание](#обслуживание)
13. [Лицензия](#лицензия)

---

## Возможности

### Поиск и автовоспроизведение

* Заменяет парсер торрентов Lampa: понимает русские и оригинальные
  названия, транслитерацию, сезоны и сезонные паки.
* Оценивает раздачи по совпадению названия/года, качеству, сидам и русской
  озвучке; отбрасывает CAM/TS, сэмплы, аудиокниги, музыку и мёртвые
  раздачи.
* Для сериалов выбирает нужный файл внутри сезонного пака и продолжает с
  последней незаконченной серии (`Lampa.Timeline`).
* Автоматически включает GStreamer-транскодирование TorrServer, если оно
  доступно.

### Скачивания

* Нативная кнопка **«Скачать»** в панели плеера.
* Защита PIN: PIN хранится только на сервере, браузер получает токен на
  12 часов.
* Режимы скачивания:
  * `movie` — один фильм;
  * `episode` — только текущая серия, даже из сезонного пака;
  * `season` — все серии одного сезона;
  * `series` — весь сериал одним пакетом или планом из сезонных паков.
* Живой прогресс qBittorrent, пауза/продолжение, отмена, смена типа
  фильм ↔ сериал и перемещение в другую папку медиатеки.
* Приоритеты файлов qBittorrent не дают скачивать весь пакет ради одной
  серии или сезона.

### Медиатека

* Экран **«Медиатека»** с разделами «Фильмы» и «Сериалы» в виде сетки
  постеров с обложками TMDB и локализованными названиями.
* Выбор фильма открывает полноценную карточку Lampa с онлайн-описанием,
  постером, отзывами и комментариями (TMDB/CUB). Для скачанного файла в
  списке источников Watch появляется пункт **«Локальный»**; если
  онлайн-сервисы молчат, карточка через несколько секунд открывается на
  локальных данных, а не зависает. Пока карточка открывается, показывается
  небольшой статус.
* Сериалы используют ту же карточку и нативный экран серий Lampa: сезоны,
  названия серий и кадры берутся из TMDB, а подходящий локальный файл
  подмешивается в каждую серию. Локальное воспроизведение — это источник, а
  не вторая кнопка «Смотреть»; на локальной карточке «Смотреть» сразу
  запускает единственный локальный источник.
* Рекурсивный просмотр папок, прямое воспроизведение видео и действия по
  долгому нажатию (или правому клику).
* Создание, переименование, перемещение и удаление папок и файлов, включая
  перенос между фильмами и сериалами.
* Переименование по шаблонам Jellyfin/Radarr/Sonarr с предпросмотром и
  защитой от конфликтов; субтитры переезжают вместе с серией.
* **«Определить заново»**: «это другой фильм» или «это сериал», с названием,
  годом, TMDB ID и IMDB ID. Папка и файлы переименовываются, метаданные
  заданий обновляются.
* Прикрепление существующего файла субтитров к видео одним действием.
* **«Скачать весь сезон»** из медиатеки — рядом с «весь сериал» и «текущая
  серия».

### Локальное воспроизведение (нативный плеер Lampa)

* Локальные файлы играют через штатный плеер Lampa (`Lampa.Player.play`) —
  тот же, что и торренты. Плагин не монтирует второй плеер и не использует
  iframe: видео, управление, таймлайн, меню аудио и субтитров принадлежат
  Lampa.
* Локальный файл добавляется в список источников **«Локальный»** рядом с
  Torrents и Shots. На карточке, которая существует только локально, кнопка
  «Смотреть» сразу запускает единственный источник.
* Фильмы и сериалы используют нативную полную карточку Lampa и нативный
  экран **серий**. Названия серий, кадры, даты выхода и точки продолжения
  берутся из TMDB и совпадают с торрент-воспроизведением; локальные файлы
  подмешиваются в сезоны TMDB.
* Нажатие на серию в локальном списке сразу запускает её файл, без выбора
  источника Torrents/Shots. Остальные серии сезона становятся плейлистом
  Lampa, поэтому кнопки следующей/предыдущей серии и автопереход работают
  так же, как в торрентах.
* Плагин проверяет файл и выбирает режим:
  * **direct** — обычный `/stream` для MP4/M4V/WebM с одной аудиодорожкой,
    которую декодирует браузер; перемотка мгновенная благодаря HTTP Range;
  * **VOD HLS** — fMP4 HLS на всю длительность для MKV/HEVC/других кодеков
    или нескольких аудиодорожек. Плейлист сразу содержит все фрагменты, а
    ffmpeg делает короткие окна по требованию, поэтому перемотка запускает
    задание с нужной позиции, а не ждёт линейный энкодер.
* Меню качества строится по реальному размеру файла: исходник идёт первым
  пунктом (`1080p`, `720p`, `400p`, …), ниже — энкоды шириной 960, 640 и
  480 px. Переключение открывает VOD-сессию нужной ширины, сохраняет позицию
  и выбранный субтитр. Файл 704×400 показывается как `400p` — скрытого
  720p в нём нет.
* Аудиодорожки — это voiceovers Lampa; переключение пересоздаёт видео на той
  же позиции и с текущей шириной качества, а не начинает фильм заново.
* Внешние субтитры (SRT/VTT/ASS/SSA) и встроенные текстовые дорожки
  (SRT/ASS/WebVTT) появляются в меню субтитров Lampa. Встроенные дорожки
  извлекаются на сервере в фоне и кэшируются по исходному файлу; графические
  субтитры (PGS/DVD) пропускаются.
* `/player` и `player.html` остаются как отдельный запасной плеер, но для
  локального воспроизведения плагин их больше не открывает.

---

## Архитектура

```
                    ┌──────────────────────────────┐
                    │            Lampa             │
                    │  modification.js (плагин)    │
                    └──────────────┬───────────────┘
                                   │ HTTP
              ┌────────────────────┼────────────────────┐
              │                    │                    │
              ▼                    ▼                    ▼
      ┌──────────────┐     ┌──────────────┐     ┌──────────────┐
      │  TorrServer  │     │  media-api   │     │   Jellyfin   │
      │  :8090       │     │  :8099       │     │   :8096      │
      └──────┬───────┘     └──────┬───────┘     └──────┬───────┘
             │                    │                    │
             │           ┌────────┴────────┐           │
             │           ▼                 ▼           │
             │    ┌────────────┐    ┌────────────┐     │
             │    │qBittorrent │    │  Jackett   │     │
             │    │  :8080     │    │  :9117     │     │
             │    └────────────┘    └─────┬──────┘     │
             │                            ▼            │
             │                     ┌────────────┐      │
             │                     │FlareSolverr│      │
             │                     │  :8191     │      │
             │                     └────────────┘      │
             │                                         │
             └──────────── content/movies|series ──────┘
```

* В TorrServer прописан **один** Torznab-адрес:
  `http://YOUR_LAN_IP:8099/torznab/api`.
* media-api параллельно опрашивает все включённые индексы Jackett и Knaben,
  затем объединяет результаты.
* qBittorrent качает в `content/.incoming`; media-api переносит готовые
  файлы в `content/movies` или `content/series`.
* Lampa общается с TorrServer для воспроизведения и с media-api для
  скачивания, просмотра, прямого воспроизведения и управления медиатекой.

---

## Требования

### Железо и ОС

* Linux-хост (подойдёт Proxmox LXC или обычный сервер).
* Docker + Docker Compose v2 для qBittorrent, Jackett, FlareSolverr,
  TorrServer и опционального Jellyfin.
* Python **3.8+** для media-api и вспомогательных скриптов. Сторонние
  Python-пакеты не нужны.
* Статический LAN-адрес или DNS-имя хоста. Lampa, TorrServer и Jellyfin
  должны быть доступны с телевизора/телефона/браузера.

### Сервисы

| Сервис | Порт по умолчанию | Обязателен | Назначение |
|---|---|---|---|
| Lampa | 80 | да | Веб-интерфейс |
| media-api | 8099 | да | Агрегация, загрузки, медиатека, прямое воспроизведение |
| TorrServer | 8090 | да | Потоковая раздача / транскодирование |
| qBittorrent | 8080 | да | Клиент загрузок |
| Jackett | 9117 | да | Torznab-индексы |
| FlareSolverr | 8191 | для tracker/tracker | Решение Cloudflare |
| Jellyfin | 8096 | опционально | Медиасервер / метаданные |

### Трекеры и аккаунты

* Индексы Jackett, которые вам разрешено использовать. tracker и tracker
  Club требуют аккаунты и FlareSolverr.
* API-ключ Jackett (Jackett → Settings → API Key).
* Логин и пароль qBittorrent WebUI.
* Числовой PIN для скачивания, который вы выбираете сами.

---

## Структура репозитория

```
.
├── media_api.py                  # API-сервис без сторонних зависимостей
├── player.html                   # отдельный запасной плеер (плагин его не использует)
├── modification.js               # плагин Lampa
├── setup.js                      # настройки Lampa (замените заглушки)
├── prepare-lampa.py              # генерирует setup.js из env/конфига Jackett
├── warm_tracker.py             # поддерживает Cloudflare-сессию tracker
├── health.sh                     # полная проверка стека
├── docker-compose.example.yml    # пример Docker-стека
├── compose.env.example           # переменные для docker compose
├── torrserver-gst/
│   ├── Dockerfile                # Debian + GStreamer + TorrServer
│   └── docker-entrypoint.sh
├── media-api.service             # systemd-юнит media-api
├── media-tracker-warm.service  # systemd-юнит прогрева
├── media-tracker-warm.timer
├── .env.example
├── secrets.example.json
├── LICENSE
├── README.md                     # английская версия
└── README_ru.md                  # этот файл
```

---

## Установка

Примеры используют `/opt/media` как корень установки и `YOUR_LAN_IP` как
адрес хоста. Замените оба значения на свои.

### 1. Дерево каталогов

```bash
sudo mkdir -p /opt/media/{api,scripts,secrets,lampa/html/plugins}
sudo mkdir -p /opt/media/content/{movies,series,music}
sudo mkdir -p /opt/media/content/.incoming
sudo mkdir -p /opt/media/{jackett/config,jackett/downloads,qbittorrent/config,jellyfin/config,torrserver}
sudo chown -R 1000:1000 /opt/media/content /opt/media/jackett /opt/media/qbittorrent /opt/media/jellyfin /opt/media/torrserver
```

Скопируйте файлы репозитория в `/opt/media`:

```bash
sudo cp media_api.py player.html /opt/media/api/
sudo cp warm_tracker.py health.sh prepare-lampa.py /opt/media/scripts/
sudo cp modification.js /opt/media/lampa/html/plugins/
sudo cp setup.js /opt/media/lampa/html/
sudo cp media-api.service media-tracker-warm.service media-tracker-warm.timer /etc/systemd/system/
```

> `setup.js` кладётся в корень веб-сервера Lampa
> (`/opt/media/lampa/html/setup.js`), а `modification.js` — в `plugins/`.

### 2. Docker-стек

```bash
cd /opt/media
cp /path/to/docker-compose.example.yml docker-compose.yml
cp /path/to/compose.env.example .env
# отредактируйте .env: MOVIES_PATH, SERIES_PATH, MUSIC_PATH, TZ и LAN_HOST
docker compose up -d
```

Пример запускает:

* `qbittorrent` на `8080`;
* `jackett` на `9117`;
* `flaresolverr` на `8191`;
* `torrserver` на `8090` (сборка из `torrserver-gst/`);
* `lampa` на `80`;
* `jellyfin` на `8096` (опционально; удалите сервис, если не нужен).

Проверка:

```bash
docker compose ps
curl -s http://127.0.0.1:8080/api/v2/app/version   # qBittorrent
curl -s http://127.0.0.1:9117/api/v2.0/indexers    # Jackett
curl -s http://127.0.0.1:8090/echo                 # TorrServer
```

### 3. TorrServer с GStreamer

Публичный репозиторий **не содержит** 64-мегабайтный бинарник TorrServer.
Положите сборку TorrServer с GStreamer в `torrserver-gst/`:

```bash
cd /opt/media/torrserver-gst
# Скачайте релиз TorrServer с поддержкой GStreamer, например:
# https://github.com/YouROK/TorrServer/releases
# Переименуйте в TorrServer-gst-linux-amd64 и сделайте исполняемым:
chmod +x TorrServer-gst-linux-amd64
cd /opt/media
docker compose build torrserver
docker compose up -d torrserver
```

Входящий `Dockerfile` ставит `ffmpeg` и GStreamer-плагины
good/bad/ugly/libav на Debian trixie. Entrypoint принимает стандартные
переменные `TS_*` TorrServer.

Проверка:

```bash
curl -s http://127.0.0.1:8090/gst/settings
curl -s http://127.0.0.1:8090/gst/echo
```

`TranscodeAVI` должен быть `true`. Если нет:

```bash
curl -s http://127.0.0.1:8090/gst/settings \
  | python3 -c "import sys,json; c=json.load(sys.stdin)['config']; c['TranscodeAVI']=True; print(json.dumps({'config':c}))" \
  | curl -s -X POST http://127.0.0.1:8090/gst/settings \
      -H 'Content-Type: application/json' -d @-
```

### 4. Секреты

```bash
cp /path/to/secrets.example.json /opt/media/secrets/secrets.json
chmod 600 /opt/media/secrets/secrets.json
sudoedit /opt/media/secrets/secrets.json
```

```json
{
  "download_pin": "1234",
  "qbittorrent_user": "admin",
  "qbittorrent_password": "CHANGE_ME"
}
```

* `download_pin` — только цифры, используется плагином Lampa.
* `qbittorrent_user` / `qbittorrent_password` — учётная запись qBittorrent.
* Учётные данные tracker, если нужны, настраиваются **в Jackett**, а не
  здесь.

### 5. Окружение media-api

```bash
sudo cp /path/to/.env.example /etc/default/media-api
sudoedit /etc/default/media-api
```

Минимум:

```bash
MEDIA_ROOT=/opt/media
MEDIA_API_PORT=8099
QBT_BASE=http://127.0.0.1:8080
JACKETT_BASE=http://127.0.0.1:9117
JACKETT_PUBLIC=http://YOUR_LAN_IP:9117
TORRSERVER_BASE=http://127.0.0.1:8090
```

`JACKETT_PUBLIC` должен быть доступен из контейнера TorrServer. **Не**
указывайте там `127.0.0.1`. Если переменная не задана (или всё ещё содержит
`YOUR_LAN_IP`), сервис сам определяет LAN-адрес хоста и использует
`http://<lan-ip>:9117`. При неверном адресе TorrServer не может скачать
`.torrent`, и Lampa показывает «Не удалось получить HASH, попробуйте
перезагрузить TorrServer»; фактическое значение видно в `/health` в поле
`jackett_public`.

Запуск:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-api.service
sudo systemctl status media-api.service
curl -s http://127.0.0.1:8099/health | python3 -m json.tool
```

Ожидается `"ok": true`, `"qbt": true`, ненулевой `torznab_indexers` и ваш
`jackett_public`.

### 6. Jackett

1. Откройте `http://YOUR_LAN_IP:9117/`.
2. Добавьте нужные индексы (tracker, tracker, tracker и т.д.).
3. Укажите URL FlareSolverr: `http://YOUR_LAN_IP:8191` (или
   `http://flaresolverr:8191` внутри Docker-сети).
4. Для tracker:
   * поднимите **FlareSolverr Max Timeout** до `120000` мс (холодный старт
     Cloudflare занимает ~64 с);
   * отключите **Strip Russian Letters** (`striprussianletters = false`),
     иначе кириллические названия превращаются в нечитаемые обрубки;
   * отключите magnet-ссылки в индексе, если ваша сборка Jackett отдаёт
     редиректы вместо `.torrent`.
5. Скопируйте API-ключ из Jackett → Settings → API Key.

### 7. Lampa

Скачайте Lampa и распакуйте в `/opt/media/lampa/html`:

```bash
cd /opt/media/lampa/html
# Скачайте последний релиз с https://github.com/yumata/lampa
# и распакуйте здесь, сохранив setup.js и plugins/modification.js.
```

Убедитесь, что `index.html` подключает `setup.js` до приложения:

```html
<script src="setup.js"></script>
```

Сгенерируйте `setup.js` с вашим LAN-адресом и ключом Jackett:

```bash
MEDIA_ROOT=/opt/media MEDIA_LAN_IP=YOUR_LAN_IP \
  python3 /opt/media/scripts/prepare-lampa.py
```

Или отредактируйте `setup.js` вручную:

```js
"jackett_url": "YOUR_LAN_IP:9117",
"jackett_key": "YOUR_JACKETT_API_KEY",
"torrserver_url": "YOUR_LAN_IP:8090",
```

Плагин использует `location.hostname`, поэтому `modification.js` не требует
IP-адреса.

Перезагрузите Lampa и откройте `http://YOUR_LAN_IP/`.

### 8. Таймер прогрева tracker (рекомендуется)

Cloudflare-челлендж tracker на холодном старте занимает ~64 секунды.
Таймер каждые 10 минут отправляет реальный запрос, чтобы сессия оставалась
тёплой.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now media-tracker-warm.timer
systemctl list-timers media-tracker-warm.timer
cat /opt/media/api/tracker-warm.json
```

### 9. Jellyfin (опционально)

1. Откройте `http://YOUR_LAN_IP:8096/`.
2. Добавьте библиотеки:
   * Movies → `/data/movies`;
   * Shows → `/data/series`;
   * Music → `/data/music`.
3. Включите мониторинг в реальном времени, чтобы новые файлы появлялись
   автоматически.
4. На слабых клиентах выбирайте **Direct Play**; GPU для этого не нужен.

Если Jellyfin не нужен, удалите сервис `jellyfin` из compose-файла. Экран
«Медиатека» и прямое воспроизведение от него не зависят.

---

## Настройка

### `.env` (Docker Compose)

| Переменная | Значение |
|---|---|
| `MOVIES_PATH` | Путь на хосте для `/data/movies` и `/movies` |
| `SERIES_PATH` | Путь на хосте для `/data/series` и `/series` |
| `MUSIC_PATH` | Путь на хосте для `/data/music` и `/music` |
| `TZ` | Часовой пояс контейнеров |

### `/etc/default/media-api`

| Переменная | По умолчанию | Значение |
|---|---|---|
| `MEDIA_ROOT` | `/opt/media` | Корень с `content/`, `api/`, `secrets/` |
| `MEDIA_API_PORT` | `8099` | Порт прослушивания |
| `QBT_BASE` | `http://127.0.0.1:8080` | qBittorrent WebUI |
| `JACKETT_BASE` | `http://127.0.0.1:9117` | Jackett API (со стороны сервера) |
| `JACKETT_PUBLIC` | авто: `http://<lan-ip>:9117` | Адрес для TorrServer/Lampa |
| `TORRSERVER_BASE` | `http://127.0.0.1:8090` | TorrServer API |
| `TORZNAB_TIMEOUT` | `9` | Таймаут одного индекса, секунды |
| `TORZNAB_WORKERS` | `6` | Параллельные воркеры |
| `INDEXER_CACHE_TTL` | `180` | Кэш результатов индекса, секунды |
| `KNABEN_BASE` | `https://knaben.org` | База метапоиска Knaben |
| `KNABEN_TIMEOUT` | `5` | Таймаут Knaben, секунды |
| `MEDIA_TRANSCODE_DIR` | `/opt/media/cache/transcode` | Кэш HLS-заданий |
| `MEDIA_TRANSCODE_WIDTH` | `1280` | Ширина encode-режима |
| `MEDIA_TRANSCODE_CRF` | `24` | CRF encode-режима |
| `MEDIA_TRANSCODE_SEGMENT` | `4` | Длина сегмента, секунды |
| `MEDIA_TRANSCODE_CACHE_GB` | `12` | Максимальный размер кэша |
| `MEDIA_TRANSCODE_MIN_FREE_GB` | `1.5` | Минимум свободного места |
| `MEDIA_HLS_COPY_WINDOW` | `600` | Окно copy-сессии старого `/player`, секунды |
| `MEDIA_HLS_ENCODE_WINDOW` | `1800` | Окно encode-сессии старого `/player`, секунды |
| `MEDIA_HLS_VOD_JOB_SEGMENTS` | `30` | Сегментов в окне VOD-задания |
| `MEDIA_HLS_VOD_JOB_AHEAD` | `8` | Сегментов предзагрузки VOD |
| `MEDIA_PLAYER_HTML` | рядом с `media_api.py` | Путь к `player.html` |
| `MEDIA_HLSJS` | `.../vender/hls/hls.js` | Путь к hls.js из Lampa |

Для нативного локального воспроизведения `player.html` не нужен: плагин
использует плеер и hls.js самой Lampa. `player.html` и `hls.js` нужны только
для отдельного `/player`; `hls.js` уже входит в поставку Lampa.

Дополнительные параметры есть в `media_api.py`
(`INDEXER_FAIL_COOLDOWN`, `INDEXER_FAIL_THRESHOLD`, `TORZNAB_CACHE_TTL`,
`KNABEN_CACHE_TTL`).

### `/opt/media/secrets/secrets.json`

```json
{
  "download_pin": "1234",
  "qbittorrent_user": "admin",
  "qbittorrent_password": "CHANGE_ME"
}
```

Держите файл с правами `600`. Никогда не коммитьте его.

### `setup.js`

```js
{
  "language": "ru",
  "parser_use": "true",
  "parser_torrent_type": "torrserver",
  "parser_use_link": "one",
  "jackett_url": "YOUR_LAN_IP:9117",
  "jackett_key": "YOUR_JACKETT_API_KEY",
  "torrserver_url": "YOUR_LAN_IP:8090",
  "torrserver_use_link": "one",
  "torrserver_search_type": "both",
  "torrserver_auth": "false",
  "torrserver_gts": "true"
}
```

`setup.js` записывает только те ключи, которых ещё нет в `localStorage`.
Если в браузере остались старые значения, очистите данные сайта или
измените их в настройках Lampa.

---

## Использование плагина Lampa

### Поиск и воспроизведение

1. Откройте `http://YOUR_LAN_IP/`.
2. Найдите фильм или сериал.
3. Нажмите **«Смотреть»**. Плагин выберет лучшую раздачу и запустит
   воспроизведение.
4. Для сериала он выберет нужный файл серии и продолжит по истории.
5. Чтобы выбрать другую раздачу вручную, откройте вкладку **«Торренты»**.

### Экран «Скачивания»

В главном меню есть **«Скачивания»**:

* живой статус, прогресс, скорость, ETA, сиды и папка назначения;
* `Enter` открывает действия: подробности, пауза/продолжение, отмена,
  смена типа, перемещение, удаление из списка;
* список обновляется каждые 5 секунд, пока виден;
* доступ защищён тем же PIN, что и скачивание.

Пауза/продолжение работают через qBittorrent. Отмена удаляет незавершённый
торрент и его файлы; **«Убрать из списка»** только скрывает завершённое
задание и никогда не удаляет файл из медиатеки.

### Экран «Медиатека»

В главном меню есть **«Медиатека»**:

* разделы «Фильмы» и «Сериалы» в виде сетки постеров с обложками TMDB и
  локализованными названиями; количество файлов и размер — под плиткой;
* `Enter` на папке открывает её; `Enter` на видео запускает плеер;
* долгое нажатие (или правый клик) открывает действия;
* создание, переименование, перемещение, удаление, перенос между типами;
* переименование по шаблонам Jellyfin/Radarr/Sonarr с предпросмотром;
* переопределение («это другой фильм/сериал»);
* прикрепление субтитров;
* скачивание целого сезона.

### Просмотр папок

* `Enter` на папке переходит внутрь.
* Первые строки — **«Действия с папкой»** и **«Наверх»**.
* `Back` возвращает к родительской папке; в корне — выходит с экрана.
* Файлы субтитров скрыты из списка, но предлагаются при воспроизведении.

### Локальное воспроизведение

**«Смотреть»** на локальной карточке или пункт **«Локальный»** в списке
источников онлайн-карточки запускает нативный плеер Lampa. В локальном списке
серий нажатие на строку сразу запускает её файл, без выбора источника; весь
сезон загружается как плейлист Lampa для кнопок следующей/предыдущей серии.
Плагин проверяет файл через `/probe`:

* **direct** — `GET /stream?type=…&name=…&token=…` для MP4/M4V/WebM с одной
  дорожкой AAC/MP3/Opus, которую декодирует браузер. Range-запросы делают
  перемотку мгновенной.
* **VOD HLS** — для MKV/HEVC/других кодеков или нескольких аудиодорожек.
  Плагин вызывает `/hls/prepare?vod=1` и отдаёт плейлист на всю длительность
  в hls.js Lampa. Перемотка лишь запрашивает другой фрагмент; сервер
  запускает новое окно ffmpeg с этой позиции.

Меню качества строится по реальному размеру файла: исходник идёт первым
пунктом, ниже — энкоды шириной 960, 640 и 480 px. Выбор качества открывает
VOD-сессию нужной ширины, сохраняет позицию и выбранный субтитр. Файл
704×400 показывается как `400p`; скрытого 720p в нём нет.

Первые фрагменты готовятся до открытия плеера («Готовлю видео…»).
Аудиодорожки — это voiceovers Lampa: выбор дорожки уничтожает видеоэлемент,
открывает VOD-сессию с новым аудиоиндексом и текущей шириной качества,
возвращает прежнюю позицию и заново применяет выбранный субтитр. Закрытие
плеера останавливает плеер Lampa, а не всё приложение.

Субтитры:

* внешние файлы отдаются через `/stream` и видны как `RU · name.srt`;
* встроенные текстовые дорожки извлекает `/subtitle` (SRT/ASS/WebVTT) и
  кэширует по исходному файлу, поэтому смена аудио или повторное открытие не
  сканирует MKV заново;
* графические PGS/DVD пропускаются — браузер их не отрисует.

Старая отдельная страница `/player` остаётся для диагностики и использует
legacy-окна copy/encode, описанные ниже; плагин её больше не открывает.

### VOD HLS-транскодирование

* `GET /hls/prepare?vod=1&type=&name=&audio=&width=` создаёт или
  переиспользует сессию на всю длительность и возвращает `key`, `duration`,
  `segment`, `audio_index`, `mode`, `width`, `audio`, `subtitles` и данные
  пробы. `width` задаёт ширину энкода (переключение качества) и ограничивается
  шириной исходника.
* `GET /hls/index.m3u8?key=&token=` отдаёт VOD-плейлист со всеми фрагментами
  заранее и `#EXT-X-ENDLIST`, поэтому hls.js знает реальную длительность и
  может перемотать куда угодно сразу.
* `GET /hls/segment?key=&index=&name=&token=` ждёт фрагмент до 18 секунд и
  поддерживает Range. Если фрагмента нет, сервер запускает ffmpeg с этого
  абсолютного индекса (`-start_number`), делает
  `MEDIA_HLS_VOD_JOB_SEGMENTS` сегментов (30 по умолчанию) и предзагружает
  ещё `MEDIA_HLS_VOD_JOB_AHEAD` (8). Фрагменты прошлых окон остаются на
  диске, поэтому возврат назад мгновенный.
* `GET /hls/init?key=&token=` отдаёт init-сегмент fMP4.
* `GET /hls/status?key=&token=` показывает готовые фрагменты, длительность
  готового и процент.
* `GET /hls/subtitle?key=&index=&token=` извлекает встроенную дорожку из
  исходного файла сессии; `/subtitle?type=&name=&index=&token=` — то же по
  пути к файлу. Оба принимают токен в query-строке.
* Выход — fMP4 HLS (`init.mp4` + `seg_*.m4s`): H.264 шириной 1280 (или
  ширина источника), `ultrafast` CRF 24, AAC 160k, сегменты по 4 секунды.
  Предпочитается русская дорожка, затем без языка, затем первая.
* Кэш заданий лежит в `MEDIA_TRANSCODE_DIR`; старые удаляются, когда кэш
  превышает `MEDIA_TRANSCODE_CACHE_GB` или свободного места меньше
  `MEDIA_TRANSCODE_MIN_FREE_GB`.

Фрагменты готовятся по запросу, поэтому hls.js может ненадолго опустеть буфер,
пока ffmpeg пишет следующий фрагмент. Плагин поднимает `maxBufferLength` до
60 с (`maxMaxBufferLength` 600 с, back buffer 90 с), не пропускает нефатальные
события `bufferStalledError` / `bufferSeekOverHole` / `bufferNudgeOnStall` в
панель ошибок Lampa, а если hls.js всё же сообщает фатальный stall на локальном
URL — переставляет позицию за дыру вместо экрана ошибки.

GPU не нужен. На 4-ядерном хосте encode для 4K HEVC идёт примерно на
0,7–1,2× реального времени в зависимости от сцены; очень высокобитрейтные
4K HDR/Dolby Vision remux’ы могут быть медленнее реального времени. Для
таких файлов лучше 1080p-источник; direct-режим мгновенен, если файл уже
совместим с браузером.

### Переопределение

Используйте **«Определить заново…»** на папке или файле:

1. Выберите **«Фильм»** или **«Сериал»**.
2. Введите название (обязательно), год, TMDB ID и IMDB ID (опционально).
3. Сервер:
   * переносит элемент в нужный корень, если тип изменился;
   * переименовывает папку в `Название (Год) [tmdbid-…]` / `[imdbid-…]`;
   * переименовывает файлы по шаблону Jellyfin;
   * обновляет связанные задания (`title`, `year`, `media_type`, `scope`,
     `tmdb_id`, `imdb_id`, `dest`).

### Субтитры

* **«Прикрепить субтитры…»** показывает `.srt`, `.ass`, `.ssa`, `.vtt` и
  `.sub` в той же папке.
* Выбранный файл переименовывается в `<видео>.<язык>.<ext>`, чтобы плееры
  его подхватывали.
* При воспроизведении предлагаются sidecar-субтитры этой серии (вся папка —
  только если в именах нет номера серии), а также встроенные текстовые
  дорожки MKV. SRT, VTT и ASS/SSA отдаются в меню субтитров Lampa; PGS/DVD
  пропускаются.

### Скачивание сезона

Из сериала, папки сезона или серии:

* **«Скачать весь сезон N»** отправляет `scope: "season"`, `season: N`,
  `file: ""`;
* плагин ищет пак сезона, показывает размер/сиды/трекер и отправляет
  magnet;
* media-api выставляет приоритеты qBittorrent так, чтобы качался только
  этот сезон;
* организатор переносит только этот сезон в
  `Сериал (Год)/Season NN/`.

### Шаблоны переименования

Пресеты:

* `Jellyfin`: `Название (Год)/Season 01/Название (Год) - S01E01.mkv`
* `Jellyfin + название серии`
* `Компактно`: `S01E01.mkv`
* `Мультисезон`: сезон только в папке
* Фильмы: `Название (Год)/Название (Год).mkv`, варианты с `[tmdbid-…]`,
  качеством или `Год - Название`.

Свой шаблон поддерживает `{title}`, `{year}`, `{season}`, `{episode}`,
`{episode_title}`, `{quality}`, `{ext}` и `{part}`.

Предпросмотр показывает каждую пару «источник → цель» и не перезаписывает
существующие файлы. Субтитры переезжают вместе с серией.

---

## API

Все эндпоинты, кроме `/health`, `/auth`, `/torznab` и `/stream`, требуют:

```
Authorization: Bearer <token>
```

`/stream` принимает токен в `?token=`, чтобы его можно было использовать в
`<video>`.

### Публичные

| Метод | Путь | Описание |
|---|---|---|
| `GET` | `/health` | Статус, доступность qBittorrent, свободное место, число индексов |
| `POST` | `/auth` | `{"pin":"1234"}` → `{"ok":true,"token":"…","expires":…}` |
| `GET` | `/torznab/api?q=…` | Объединённый Torznab XML (также `/torznab`, `/api`) |
| `GET`/`HEAD` | `/stream?type=&name=&token=` | Поток с поддержкой Range |

### Скачивания

| Метод | Путь | Тело |
|---|---|---|
| `POST` | `/download` | `magnet`, `title`, `file`, `season`, `episode`, `scope`, `card` |
| `POST` | `/organize` | нет; запускает организатор |
| `GET` | `/jobs` | — |
| `POST` | `/jobs/control` | `{"hash":"…","action":"pause|resume|cancel|remove"}` |
| `POST` | `/jobs/type` | `{"hash":"…","media_type":"movie|series"}` |
| `POST` | `/jobs/move` | `{"hash":"…","target_folder":"…"}` |

`scope` — `movie`, `episode`, `season` или `series`. Для `season` обязателен
`season`, а `episode` игнорируется.

### Медиатека

| Метод | Путь | Тело / query |
|---|---|---|
| `GET` | `/library?type=all|movies|series` | — |
| `GET` | `/library/browse?type=&path=` | — |
| `GET` | `/library/subtitles?type=&name=` | — |
| `GET` | `/library/seasons?type=&path=` | сезоны и серии локального сериала |
| `GET` | `/library/find?type=&title=&original_title=&year=&tmdbid=` | — |
| `GET` | `/library/formats?type=` | — |
| `POST` | `/library/move` | `type`, `name`, `target_type`, `target_folder`, `new_name` |
| `POST` | `/library/rename` | `type`, `name`, `new_name` |
| `POST` | `/library/mkdir` | `type`, `name`, `parent` |
| `POST` | `/library/delete` | `type`, `name`, `confirm:"DELETE"` |
| `POST` | `/library/rename_media` | `type`, `name`, `template`, `dry_run` |
| `POST` | `/library/identify` | `type`, `name`, `target_type`, `title`, `year`, `tmdb_id`, `imdb_id` |
| `POST` | `/library/attach_subtitle` | `type`, `name`, `subtitle`, `lang` |

### Воспроизведение

| Метод | Путь | Тело / query |
|---|---|---|
| `GET` | `/player?type=&name=&token=&start=&audio=&copy=` | HTML-страница плеера |
| `GET` | `/hls.js` | встроенный hls.js |
| `GET` | `/probe?type=&name=` | — |
| `GET` | `/stream?type=&name=&token=` | Range поддерживается |
| `GET` | `/hls/prepare?vod=1&type=&name=&audio=` | Bearer token |
| `GET` | `/hls/index.m3u8?key=&token=` | VOD-плейлист со всеми фрагментами |
| `GET` | `/hls/init?key=&token=` | init-сегмент fMP4 |
| `GET` | `/hls/segment?key=&index=&name=&token=` | Range поддерживается |
| `GET` | `/hls/status?key=&token=` | Готовые фрагменты и процент |
| `GET` | `/hls/subtitle?key=&index=&token=` | Встроенная текстовая дорожка |
| `GET` | `/subtitle?type=&name=&index=&token=` | Встроенная дорожка по файлу |

### Примеры

```bash
TOKEN=$(curl -s -X POST http://127.0.0.1:8099/auth \
  -H 'Content-Type: application/json' \
  -d '{"pin":"1234"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:8099/library?type=all' | python3 -m json.tool

curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:8099/library/browse?type=series&path=Better%20Call%20Saul'

curl -s -H "Authorization: Bearer $TOKEN" \
  -H 'Range: bytes=0-1023' \
  'http://127.0.0.1:8099/stream?type=series&name=Better%20Call%20Saul%2FSeason%201%2FS01E01.mkv&token='"$TOKEN"
```

---

## Ограничения локального воспроизведения

* **direct** требует поддерживаемых браузером контейнера и кодека. MKV здесь
  не является direct-play контейнером даже с H.264/AAC — он идёт через VOD
  HLS.
* **VOD HLS** — программный H.264. Очень высокобитрейтный 4K HEVC может
  кодироваться медленнее реального времени на 4-ядерном хосте, поэтому
  воспроизведение может буферизоваться, а первый фрагмент после дальней
  перемотки — ждать несколько секунд. 1080p-источник плавнее.
* В одной HLS-сессии одна аудиодорожка. Переключение аудио запускает новую
  сессию и сохраняет позицию, но требует короткой перезагрузки.
* Графические PGS/DVD пропускаются. Поддерживаются встроенные SRT/ASS/WebVTT
  и внешние SRT/VTT/ASS/SSA; извлечение из большого MKV при первом
  обращении может занять до ~20 секунд, дальше работает кэш.
* `/stream` — обычный HTTP-файловый сервер; он не делает ремюкс и не
  транскодирует.
* Range-запросы поддерживаются, поэтому прямая перемотка мгновенная.

Для AC3/DTS → AAC и AVI → H.264/AAC fMP4 HLS нужна сборка TorrServer с
GStreamer. Локальный HLS-транскодер в `media-api` не зависит от TorrServer и
работает без него.

---

## Диагностика

### `/health` показывает `"qbt": false`

* Проверьте qBittorrent: `curl -s http://127.0.0.1:8080/api/v2/app/version`.
* Проверьте `qbittorrent_user` / `qbittorrent_password` в `secrets.json`.
* Несколько неудачных входов временно банят IP (`403 Forbidden`).
  Перезапустите контейнер qBittorrent или подождите.

### Нет результатов поиска

* Откройте Jackett и выполните тот же запрос там.
* tracker/tracker: проверьте FlareSolverr и таймаут 120000 мс.
* Кириллица tracker: `striprussianletters = false`.
* Посмотрите `indexer_failures` в `/health`.
* Проверьте агрегатор напрямую:
  `curl -s --get --data-urlencode 'q=Matrix' http://127.0.0.1:8099/torznab/api`.

### TorrServer пишет «unsupported container» для AVI

* Выключен `TranscodeAVI`. Включите (см. установку) и проверьте
  `curl -s http://127.0.0.1:8090/gst/settings`.

### Воспроизведение идёт, но нет звука

* Клиент не поддерживает AC3/DTS, а GStreamer-транскодирование выключено.
* Включите `torrserver_gts` в Lampa и `TranscodeAVI` в TorrServer.
* Проверьте аудиодорожку и громкость клиента.

### Локальное воспроизведение не запускается

* Посмотрите `journalctl -u media-api` на сообщения `transcode:` и проверьте,
  что `/probe` отдаёт `compatible: true` (direct) или создаёт VOD HLS-сессию.
* `/hls/status?key=…` показывает готовые фрагменты, длительность и процент.
* Ошибка `Cannot redefine property: enabled` возможна только в старой сборке
  Lampa; плагин обходит путь, который её вызывает. Обновите Lampa или
  сообщите версию.
* VOD HLS encode может быть медленнее реального времени для
  высокобитрейтного 4K HEVC; 1080p-источник плавнее.
* Проверьте доступность файла:
  `curl -I 'http://127.0.0.1:8099/stream?...'`.
* Для субтитров проверьте, что `/subtitle?...&index=…` отвечает 200. PGS/DVD
  дорожки намеренно пропускаются.

### Скачивание сезона тянет весь пак

* Посмотрите в логе сообщения `episode scope` / приоритеты.
* В паке могут быть неразборчивые имена `SxxExx`. Переименуйте или
  используйте режим «текущая серия».

### Переименование: «файлы уже существуют»

* Целевые имена конфликтуют. API не перезаписывает файлы. Переименуйте или
  удалите конфликтующий файл.

### Холодный старт tracker долгий

* Включите `media-tracker-warm.timer`; первый поиск после долгого простоя
  всё равно может занять ~64 секунды.

### Lampa показывает старые настройки

* `setup.js` заполняет только отсутствующие ключи. Очистите данные сайта
  или измените значения в настройках Lampa.

### Плагин не загружается

* Убедитесь, что `http://YOUR_LAN_IP/plugins/modification.js` отдаёт
  JavaScript.
* Проверьте в консоли браузера `media: helper loaded`.
* Не удаляйте файл при обновлении Lampa.

---

## Безопасность

* `secrets.json` содержит PIN скачивания и пароль qBittorrent. Держите
  права `600`, владельца root. Никогда не коммитьте его.
* API-ключ Jackett — это учётные данные. Он лежит в
  `ServerConfig.json` Jackett и в `setup.js` (браузер должен обращаться к
  Jackett). Не публикуйте свой реальный `setup.js`.
* Токены — случайные 32-байтные URL-safe строки, действуют 12 часов,
  хранятся в SQLite. `/auth` ограничивает число неудачных попыток с IP.
* `/stream` требует токен. Не открывайте порт `8099` в интернет без
  обратного прокси и TLS.
* Все пути медиатеки проверяются на выход за корень; `..` запрещён.
* Удаление требует явного `confirm: "DELETE"` и необратимо.
* Стек рассчитан на доверенную локальную сеть. Если открываете его наружу,
  используйте VPN или обратный прокси с аутентификацией.

---

## Обслуживание

```bash
# здоровье всего стека
sudo /opt/media/scripts/health.sh

# логи media-api
sudo journalctl -u media-api.service -f

# перезапуск
sudo systemctl restart media-api.service

# Docker-стек
cd /opt/media
docker compose ps
docker compose logs -f torrserver
docker compose pull
docker compose up -d
```

### Обновление Lampa

Скачайте новый релиз Lampa и распакуйте в `/opt/media/lampa/html`,
**сохранив** `setup.js` и `plugins/modification.js`. Если LAN-адрес или
ключ Jackett изменились, заново запустите `prepare-lampa.py`.

### Обновление этого репозитория

Замените `media_api.py`, `player.html`, `modification.js`, `setup.js`, `health.sh` и
systemd-юниты, затем перезапустите `media-api` и перезагрузите Lampa.

### Резервные копии

Сохраняйте как минимум:

* `/opt/media/secrets/secrets.json`
* `/opt/media/api/jobs.db`
* `/opt/media/jackett/config/`
* `/opt/media/qbittorrent/config/`
* `/opt/media/jellyfin/config/`
* `/opt/media/content/` (медиафайлы)

---

## Лицензия

MIT. См. [LICENSE](LICENSE).
