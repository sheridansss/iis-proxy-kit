# iis-proxy-kit

[![CI](https://github.com/sheridansss/iis-proxy-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/sheridansss/iis-proxy-kit/actions/workflows/ci.yml)

Типовая настройка reverse-proxy на IIS (ARR + URL Rewrite) для SOAP/XML-сервисов
из одного JSON-профиля вместо ручного кликанья по пяти страницам IIS Manager.

Один сервис = один профиль. Скрипт идемпотентен: меняет только то, что отличается
от профиля, делает бэкап конфигурации IIS перед изменениями и не трогает параметры,
которых в профиле нет (`null` = не трогать).

## Состав

```
profiles/demo.json            демо-профиль (локальный IIS -> mock-бэкенд)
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

## Ограничения (v1)

- Секция `serverProxy` — это `system.webServer/proxy`, она **общая для всех прокси
  на сервере** (так устроен ARR). Разные таймауты/буферизация на сервис — через
  ARR Server Farms; в v1 не реализовано.
- `https`-биндинг создаётся без сертификата — сертификат привязывается отдельно
  (IIS Manager -> Bindings или `IIS:\SslBindings`).
- Подмена URL — точное совпадение строки `from` (регэкспы экранируются). Если
  бэкенд отдаёт себя то с портом, то без — добавьте два элемента в `map`.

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
  живой прокси. Сгенерированный web.config выкладывается артефактом сборки.
- **release** — на тег `v*`: zip из `tools/`, `mock/`, `profiles/`, README
  и GitHub Release с автогенерированными заметками.

Выпустить релиз: `git tag v0.1.0; git push origin v0.1.0`.
