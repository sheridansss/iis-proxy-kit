# iis-proxy-kit

[![CI](https://github.com/sheridansss/iis-proxy-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/sheridansss/iis-proxy-kit/actions/workflows/ci.yml)

Типовая настройка reverse-proxy на IIS (ARR + URL Rewrite) для SOAP/XML-сервисов
из одного JSON-профиля вместо ручного кликанья по пяти страницам IIS Manager.

Один сервис = один профиль. Скрипт идемпотентен: меняет только то, что отличается
от профиля, делает бэкап конфигурации IIS перед изменениями и не трогает параметры,
которых в профиле нет (`null` = не трогать).

## Состав

```
profiles/demo.json            демо-профиль (локальный IIS -> mock-бэкенд, прямой режим)
profiles/demo-farm.json       демо режима ARR server farm (per-service таймаут)
profiles/demo-secure.json     демо «спрятанного» прокси: basic auth + скрытые спеки + IP-allowlist + https
profiles/*.example.json       примеры: rest-api, passthrough, html-app
tools/Apply-ProxyConfig.ps1   применяет профиль (создаёт/обновляет сайт, пул, web.config, серверные настройки)
tools/Test-Proxy.ps1          смоук-тест через прокси (mock поднимает сам)
tools/Remove-ProxyConfig.ps1  удаляет сайт/пул (серверные настройки не трогает)
mock/soap_mock.py             mock SOAP-бэкенд (python, stdlib)
tests/Test-Mock.ps1           селф-тест mock-а (без IIS и админ-прав)
```

## Требования

- Windows Server / Windows с IIS
- Модули [URL Rewrite](https://www.iis.net/downloads/microsoft/url-rewrite) и
  [Application Request Routing 3.0](https://www.iis.net/downloads/microsoft/application-request-routing)
- PowerShell 5.1+ (модуль WebAdministration — ставится вместе с IIS)
- Для `Test-Proxy.ps1` локально: Python 3.8+

## Быстрый старт (локальная демка)

```powershell
# 1. Посмотреть, что будет сделано (админ-права не нужны)
powershell -NoProfile -File tools\Apply-ProxyConfig.ps1 -ProfilePath profiles\demo.json -WhatIf

# 2. Применить (из консоли ОТ АДМИНИСТРАТОРА)
powershell -NoProfile -File tools\Apply-ProxyConfig.ps1 -ProfilePath profiles\demo.json

# 3. Смоук-тест (админ-права не нужны; mock поднимется сам)
powershell -NoProfile -File tools\Test-Proxy.ps1 -ProfilePath profiles\demo.json

# Убрать демку
powershell -NoProfile -File tools\Remove-ProxyConfig.ps1 -ProfilePath profiles\demo.json -DeleteFiles
```

## Использование на боевом сервере

1. Скопировать `tools\` и свой профиль на сервер.
2. Написать профиль по образцу `profiles/demo.json` (см. таблицу ниже).
3. `Apply-ProxyConfig.ps1 -ProfilePath ... -WhatIf` — просмотреть план.
4. Запустить без `-WhatIf` от администратора.
5. Откат: скрипт печатает имя бэкапа — `Restore-WebConfiguration -Name apply-proxy-...`.

Профили хранить в git, но **не в этом репозитории**: он публичный, и `.gitignore`
здесь игнорирует все `profiles/*.json`, кроме `demo.json`. Реальные профили
(внутренние хостнеймы, порты, URL бэкендов) кладите в приватный репозиторий вашей
инфраструктуры рядом с сервисом — тогда конфигурация сред версионируется и
сравнивается диффом, а не глазами в GUI.

## Профиль: параметры и где они живут в IIS

| Параметр | Что делает | Где это в IIS вручную |
|---|---|---|
| `siteName` | имя сайта | Sites |
| `appPoolName` | пул (пусто = как сайт), без managed code | Application Pools |
| `physicalPath` | папка сайта, туда пишется web.config (пусто = `C:\inetpub\proxy-sites\<siteName>`) | Sites -> Basic Settings |
| `binding.protocol/port/hostName` | привязка | Sites -> Bindings |
| `backend.url` | куда проксировать; inbound-правило `Rewrite -> url/{R:1}` | сайт -> URL Rewrite -> входящее правило |
| `backend.stripAcceptEncoding` | обнуляет `HTTP_ACCEPT_ENCODING` к бэкенду, иначе outbound-правила падают с **500.52** на gzip-ответах | правило -> Server Variables + сервер -> URL Rewrite -> View Server Variables |
| `backend.forwardHeaders` | ставит `X-Forwarded-Proto/Host` (X-Forwarded-For ARR добавляет сам) | там же |
| `responseRewrite.map[]` | подмена URL **в теле** ответа (WSDL `soap:address`, ссылки в XML), `from` -> `to`; в `to` можно `{HTTP_HOST}` | сайт -> URL Rewrite -> Outbound Rules |
| `responseRewrite.contentTypes` | precondition: какие Content-Type переписывать | Outbound Rules -> Preconditions |
| `responseRewrite.rewriteLocationHeader` | подмена URL **в заголовке** `Location` (редиректы) — это отдельный механизм | Outbound Rules (match server variable `RESPONSE_Location`) |
| `responseRewrite.setCookieDomain` | подмена/удаление атрибута `Domain` в `Set-Cookie` (`to: ""` = убрать атрибут, кука привяжется к публичному хосту) | Outbound Rules (match `RESPONSE_Set_Cookie`) |
| `webSocket` | проверяет, что фича IIS WebSocket Protocol установлена (иначе понятная ошибка); сам трафик ARR проксирует без доп. конфига. В site-web.config секция `webSocket` не пишется — она обычно залочена (дало бы 500.19) | сервер -> фича Web-WebSockets / IIS-WebSockets |
| `backend.farm` | режим ARR server farm: **per-service** таймаут/буферизация вместо глобальных | сервер -> Server Farms |
| `backend.farm.name` | имя фермы (пусто = `<siteName>-farm`); используется как host в rewrite-цели | там же |
| `backend.farm.timeoutSeconds` | таймаут прокси **только для этого сервиса** | ферма -> Proxy -> Time-out |
| `security.basicAuth` | Basic auth на весь сайт средствами URL Rewrite (**не** Windows-аккаунты): 401 + `WWW-Authenticate` без кредов, `Authorization` срезается перед бэкендом (`forwardAuthorization: true` — пробрасывать) | сайт -> URL Rewrite (правила `proxy-basic-auth`, `proxy-auth-challenge`) |
| `security.denyPaths` | 404 на `"?параметр"` и `"/префикс"` — скрыть WSDL/OpenAPI-спеки, не трогая сам сервис | сайт -> URL Rewrite (правила `proxy-deny-*`) |
| `security.allowIPs` | allowlist IPv4/CIDR и одиночных IPv6, остальным 403; требует фичи IP and Domain Restrictions | сайт -> IP Address and Domain Restrictions (пишется `<location>`-тегом, см. раздел про «спрятать») |
| `https.port` + `https.selfSigned` / `certThumbprint` / `certSubject` | https-биндинг и привязка сертификата в HTTP.SYS | Sites -> Bindings + `IIS:\SslBindings` |
| `https.redirectHttp` | 307-редирект с http на https (307 — чтобы SOAP POST не превратился в GET) | сайт -> URL Rewrite (правило `proxy-redirect-to-https`) |
| `limits.maxRequestBodyMB` | лимит тела запроса; в конфиге это `maxAllowedContentLength` в **байтах** (не путать с ASP.NET `maxRequestLength` в **КБ**), дефолт IIS ~30 MB | сайт -> Request Filtering -> Edit Feature Settings |
| `caching.disableIisCache` | output cache + kernel cache выкл | сайт -> Output Caching |
| `compression.disableDynamic` (по умолч. `true`) | не сжимать ответы прокси — предсказуемость + совместимость с outbound rules | сайт -> Compression |
| `serverProxy.timeoutSeconds` | **ГЛОБАЛЬНО**: таймаут ARR-прокси (дефолт 120 с) | сервер -> ARR Cache -> Server Proxy Settings -> Time-out |
| `serverProxy.preserveHostHeader` | **ГЛОБАЛЬНО**: передавать ли бэкенду исходный Host | там же |
| `serverProxy.reverseRewriteHostInResponseHeaders` | **ГЛОБАЛЬНО**: авто-подмена host в заголовках ответа; ставим `false`, т.к. Location переписываем явным правилом | там же |
| `serverProxy.responseBufferLimitKB` | **ГЛОБАЛЬНО**: буферизация ответа ARR; `0` = отдавать потоком (стриминг/большие ответы), `null` = не трогать | там же -> Buffer Setting |
| `appPool.idleTimeoutMinutes` | `0` = пул не засыпает (нет "первый запрос за час висит") | Application Pools -> Advanced Settings |

Всегда добавляется в web.config: `<httpErrors existingResponse="PassThrough" />` —
иначе IIS подменяет тело ответов с HTTP 500 своей страницей ошибки, а SOAP fault
приходит именно как 500 с XML-телом, которое клиент должен получить нетронутым.

## Границы применимости

Формула: **любой HTTP/1.1-сервис, которому от прокси нужны маршрутизация, защита
(таймауты/лимиты) и замена абсолютных URL как строк в текстовых ответах**.

Что укладывается:

| Сервис | Как настроить |
|---|---|
| SOAP/XML (родной случай) | `profiles/demo.json` |
| REST/JSON API | `contentTypes` c `application/json` — см. `rest-api.example.json`; ловушка: экранированные слэши (`http:\/\/host`) плоская замена не увидит |
| Generic passthrough (вебхуки, файлообмен, внутренние API) | `responseRewrite.enabled: false` — см. `passthrough.example.json` |
| Легаси HTML-приложения | `text/html` в `contentTypes` + `setCookieDomain` — см. `html-app.example.json`; сложные SPA — уже за границей |
| SSE / стриминг | rewrite не трогает `text/event-stream` (precondition не совпадёт); `serverProxy.responseBufferLimitKB: 0` |
| WebSocket (SignalR и т.п.) | `webSocket: true` + фича IIS WebSocket Protocol |
| Разные таймауты у сервисов на одном сервере | `backend.farm` — см. `demo-farm.json` |
| Спрятать сервис/спеки от посторонних | `security.*` + `https` — см. следующий раздел и `demo-secure.json` |

Что за границей (и почему):

- **gRPC** — ARR ходит к бэкенду по HTTP/1.1, а gRPC требует HTTP/2 с trailers
  до конца цепочки. Берите YARP. (gRPC-Web проходит как обычный HTTP.)
- **Не-HTTP протоколы** (raw TCP, СУБД, MQTT вне WebSocket) — ARR это HTTP-прокси.
- **Активная трансформация аутентификации** (обмен токенов, Kerberos-делегация) —
  это код, не конфиг.
- **«Умный» рерайтинг HTML/JS** (SPA, инжект скриптов, JS-генерируемые URL) —
  если замена «строка URL -> строка URL» не решает задачу, нужен YARP с
  middleware, а не более хитрый профиль.

## Как спрятать сервис (auth / скрытие спек / allowlist / https)

Задача: наружу торчит рабочий эндпоинт, а WSDL/OpenAPI-спеки, «лишние» пути или
весь сервис целиком не видны посторонним. Четыре независимых приёма, включаются в
любых комбинациях; демо всех сразу — `profiles/demo-secure.json` (14 проверок в смоуке).

| Приём | Профиль | Эффект |
|---|---|---|
| Скрыть спеки | `security.denyPaths: ["?wsdl", "/swagger"]` | 404 на `?параметр` или `/префикс`; сервис работает, но поверхность API снаружи не видна |
| Пароль на весь профиль | `security.basicAuth: { "user", "password", "realm" }` | Basic auth: без кредов 401 + `WWW-Authenticate` (браузер покажет форму, SOAP/REST-клиенты шлют `Authorization` сами) |
| Только известные сети | `security.allowIPs: ["10.0.0.0/8", "127.0.0.1", "::1"]` | 403 всем, кроме перечисленных; сильнее пароля против сканеров, но нужны статичные IP клиентов |
| Шифрование | `https: { "port": 443, "certThumbprint": "..." , "redirectHttp": true }` | https-биндинг с сертификатом; 307-редирект с http |

Что важно знать:

- **Встроенный IIS Basic Authentication — это не то.** Он проверяет креды только по
  Windows/AD-аккаунтам. Здесь Basic auth реализован правилами URL Rewrite: заголовок
  `Authorization` сверяется со значением из профиля, Windows-аккаунты не нужны.
- **Basic без TLS = пароль открытым текстом** (base64 — кодировка, не шифрование).
  Для доступа из недоверенных сетей включайте `https` (+ `redirectHttp`).
- **Пароль лежит в профиле как есть.** Профили и так не попадают в публичные репо
  (см. `.gitignore`) — держите их в приватной инфраструктуре.
- Креды прокси **не пересылаются бэкенду**: `HTTP_AUTHORIZATION` обнуляется перед
  форвардом. Если бэкенд ждёт тот же заголовок — `forwardAuthorization: true`.
- **allowIPs и dual-stack**: локальные клиенты приходят и как `127.0.0.1`, и как
  `::1` — перечисляйте оба, иначе можно запереть самого себя (403 на localhost).
  Не забудьте и адреса, с которых будете администрировать/мониторить.
- **ipSecurity не пишется в web.config**: секция залочена на уровне сервера, скрипт
  кладёт её `<location>`-тегом в applicationHost.config через appcmd (в web.config
  было бы 500.19). `Remove-ProxyConfig.ps1` этот location вычищает.
- **`selfSigned`** — для демо и внутренних стендов: сертификат создаётся в
  `Cert:\LocalMachine\My` (FriendlyName `iis-proxy-kit: <site>`), переиспользуется
  при повторных apply и остаётся в хранилище после удаления сайта. Для продакшена —
  `certThumbprint` или `certSubject` на нормальный сертификат.
- Всё это — защита **на прокси**. Бэкенд должен быть закрыт файрволом от прямого
  доступа, иначе спрятанное обходится одним хопом.
- Паттерн «две витрины»: два профиля на один бэкенд — публичный порт с
  `denyPaths`/`basicAuth` и внутренний (доступный только из своей сети) без
  ограничений, где спеки видны.

## Грабли, закрытые по умолчанию

- **500.52 на сжатых ответах**: outbound-правила не умеют переписывать gzip-тело.
  Закрыто: `stripAcceptEncoding: true` + разрешение переменной на уровне сервера.
- **SOAP fault подменяется страницей ошибки IIS**: закрыто `httpErrors PassThrough`.
- **Байты vs килобайты** в лимитах размера: в профиле всё в МБ, скрипт сам переводит.
- **Location в редиректах не переписан**: закрыто отдельным outbound-правилом
  (подмена в теле его не покрывает).
- **Response rewriting не работает со static compression** (известная проблема
  URL Rewrite) — для прокси-сайта статики нет, а dynamic compression выключена
  по умолчанию.
- **Пул засыпает** после простоя: `idleTimeoutMinutes: 0`.

## Ограничения

- Секция `serverProxy` — это `system.webServer/proxy`, она **общая для всех прокси
  на сервере** (так устроен ARR). Если сервисам нужны разные таймауты/буферизация —
  используйте режим `backend.farm` (per-service настройки через ARR Server Farm).
- Для https используйте секцию `https` — она сама привязывает сертификат. Легаси-путь
  `binding.protocol: "https"` создаёт биндинг **без** сертификата. Привязка серта —
  `0.0.0.0!port`: один сертификат на порт, SNI/несколько сертов пока вне рамок.
- Подмена URL — точное совпадение строки `from` (регэкспы экранируются). Если
  бэкенд отдаёт себя то с портом, то без — добавьте два элемента в `map`.
- `setCookieDomain` переписывает значение переменной `RESPONSE_Set_Cookie`; при
  **нескольких** `Set-Cookie` в одном ответе поведение URL Rewrite ограничено —
  проверяйте на своём приложении.
- `webSocket: true` — только проверка наличия фичи (этого достаточно для
  проксирования WS через ARR); живого WS-теста в смоуке нет.

## Гарантии Apply-ProxyConfig

- `-WhatIf` — полный план + сгенерированный web.config, ничего не меняется
  (работает и без прав администратора).
- Перед изменениями — `Backup-WebConfiguration`, имя печатается для отката.
- web.config перезаписывается только если он сгенерирован этой тулзой
  (маркер в комментарии), иначе нужен `-Force`.
- Чужие биндинги сайта и чужие серверные переменные не удаляются — только warning.
- Параметры `null`/отсутствующие в профиле не трогаются.

## CI/CD (GitHub Actions)

`.github/workflows/ci.yml`, три джобы:

- **lint** — PSScriptAnalyzer (настройки в `PSScriptAnalyzerSettings.psd1`),
  валидация JSON-профилей, `py_compile` и селф-тест mock-а без IIS.
- **integration** — на чистом `windows-latest` ставится настоящий IIS +
  URL Rewrite + ARR, профиль применяется трижды (`-WhatIf`, боевой прогон,
  повторный прогон с проверкой идемпотентности), затем полный смоук-тест через
  живой прокси. Следом так же применяются и тестируются `demo-farm.json`
  (per-service таймаут) и `demo-secure.json` (basic auth, denyPaths, allowlist,
  https с self-signed сертификатом). Сгенерированные web.config выкладываются
  артефактом сборки.
- **release** — на тег `v*`: zip из `tools/`, `mock/`, `profiles/`, README
  и GitHub Release с автогенерированными заметками.

Выпустить релиз: `git tag v0.1.0; git push origin v0.1.0`.
