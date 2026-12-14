# IceAndFlame-Updates

Публичный репозиторий обновлений **ICE AND FLAME**.

## Каналы

- `manifest.json` — Stable.
- `manifest-beta.json` — Beta.

Все манифесты используют schema 3. Патчер и русификатор имеют независимые версии.

## Публикация русификатора

Положите в `package\`:

```text
~RU_PATCH_1_P.pak
~RU_QFONT.pak
```

Допускаются имена без тильды.

Stable:

```bat
RELEASE_TRANSLATION.cmd 0.0.2
```

Beta:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -Channel beta
```

Минимальная версия патчера:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -MinPatcherVersion 0.0.7
```

Совместимость с версией игры:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -MinGameBuild "1.2.0" -MaxGameBuild "1.2.99"
```

Чтобы блокировать установку, если build игры определить не удалось:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -BlockUnknownGameBuild
```

Release Notes:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -ReleaseNotes "Исправлены строки интерфейса и квестов."
```

или `package\RELEASE_NOTES.txt`.

Зеркала:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -PatchMirrorUrl "https://mirror.example/RU_PATCH_1_P.pak" -FontMirrorUrl "https://mirror.example/RU_QFONT.pak"
```

Повторная намеренная публикация:

```bat
RELEASE_TRANSLATION.cmd 0.0.2 -Force
```

## Что делает RELEASE_TRANSLATION

Для локальной проверки этой ветки используйте только команды из раздела «Требования». Команда выпуска обращается к рабочему репозиторию. По умолчанию выбран Stable с синхронизацией перевода в Beta. Для Beta создаётся предварительный выпуск.

1. Скрипт проверяет GitHub CLI, собирает валидатор и проверяет структуру исходного JSON до преобразования в объекты PowerShell.
2. Для обоих PAK вычисляет SHA-256, формирует окончательные JSON в UTF-8 без BOM и при наличии ключей создаёт подписи. Файл `package/RELEASE_NOTES.txt` должен быть в UTF-8.
3. До загрузки проверяет каждый документ и подпись. Затем загружает файлы и сверяет SHA-256 при обратном скачивании.
4. Передаёт JSON и подписи как отдельные Git blobs в base64. До смены указателя ветки сверяет идентификаторы, байты и подписи скачанных объектов. Проверяет результат в репозитории и доступность перевода через CDN.

Обновление файлов в Git и загрузка в Releases выполняются отдельно. Повторный запуск с `-Force` может заменить опубликованные файлы. Если проверка после загрузки не завершилась, сначала проверьте состояние тега и манифеста.

## Подпись manifest

Поддерживаются переменные окружения:

```text
MANIFEST_SIGNING_PRIVATE_KEY_PEM
MANIFEST_SIGNING_PUBLIC_KEY_PEM
```

Пара ключей включает подпись. В переходный период `signatureRequired` может оставаться `false`. Обязательность задаётся через `MANIFEST_SIGNATURE_REQUIRED=true` или наследуется от действующего документа. Сопутствующие файлы подписи для двух каналов имеют следующие имена.

```text
manifest.json.sig
manifest-beta.json.sig
```

Для проверки подписанного канала в CI нужна переменная репозитория `MANIFEST_BETA_PUBLIC_KEY_PEM` или `MANIFEST_STABLE_PUBLIC_KEY_PEM` с доверенным открытым ключом SPKI. При заданной переменной отсутствие подписи останавливает проверку. Закрытый ключ нельзя загружать в Git, передавать в переменные CI или использовать в тестах.

## Schema 3

Основные серверные механизмы:

- `patcher.rolloutPercent` — постепенная выдача обновления;
- `patcher.blockedVersions` — kill switch старых/проблемных патчеров;
- `translation.game` — диапазон совместимых game builds;
- `security` — параметры RSA-подписи;
- `support.diagnosticsUploadUrl` — необязательный endpoint приёма диагностики;
- `support.statusUrl` — резерв для отдельного status endpoint;
- `urls` — резервные зеркала файлов.

## Автоматическая проверка репозитория

В GitHub Actions выполняются следующие проверки.

- синтаксис `RELEASE_TRANSLATION.ps1`;
- сборка `tools/ManifestSigner` и проверка подписи на временном ключе;
- проверка схемы 3, канала, версий, адресов, зеркал, хешей, комплекта PAK и подписей обоих манифестов;
- передача точных байтов через имитацию GitHub API в Windows PowerShell 5.1 и PowerShell 7.

## Требования

Для сборки и запуска `tools/ManifestSigner` в этой ветке нужен .NET 10 SDK из [global.json](global.json). Выполняйте команды из корня репозитория. Автономная проверка не запускает публикацию, не использует ключи выпуска и не меняет манифесты.

```powershell
dotnet build tools/ManifestSigner/ManifestSigner.csproj -c Release
pwsh -NoProfile -File ./tools/Test-ManifestSigner.ps1
pwsh -NoProfile -File ./tools/Test-ManifestPublication.ps1
```

Для операций с GitHub нужен авторизованный GitHub CLI.

```bat
gh auth login
gh auth status
```
