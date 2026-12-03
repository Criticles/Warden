# NOTICE — сторонние компоненты

Throne iOS (далее — «приложение») распространяется под GNU General Public License v3.0
или более поздней версии (см. `LICENSE`). Полный исходный код:
https://github.com/Criticles/warden

Приложение основано на работе других проектов. Ниже — что именно использовано, чьи
права и на каких условиях.

## 1. sing-box — GPL-3.0-or-later

- Upstream: https://github.com/SagerNet/sing-box
- Copyright (C) 2022 nekohasekai <contact-sagernet@sekai.icu>
- Лицензия: GNU General Public License v3.0 или более поздняя версия.
- Дополнительное условие правообладателя, сохраняемое при распространении:
  «no derivative work may use the name or imply association with this application
  without prior consent» — производная работа не вправе использовать имя sing-box
  или намекать на связь с ним без предварительного согласия.
- Что используется: пакет `experimental/libbox`, собранный через gomobile в
  `Libbox.xcframework` и статически слинкованный с приложением и с расширением
  `PacketTunnel`.

## 2. Форк ядра ThroneCore — GPL-3.0-or-later

- Репозиторий: https://github.com/throneproj/sing-box
- Закреплённый коммит: `183cf759ed909d9200d2baccab233f3221d034b1`
  (ветка `wip/1.15.0-alpha.13-resync`), см. `core/singbox-ref.txt`.
- Что используется: сам libbox и добавленные в форке поля AmneziaWG 3.1
  (`random_trailers`, `disable_cookies`), без которых handshake с AmneziaWG 3.1
  серверами падает с `Received message with unknown type`.
- Файлы `core/turnable_overlay/zz_turnable.go` и `core/xray_overlay/zz_xray.go` —
  собственный код проекта, но линкуются внутрь пакета `libbox` и распространяются
  на условиях GPL-3.0 как часть производной работы.

## 3. Xray-core — MPL-2.0

- Upstream: https://github.com/XTLS/Xray-core
- Используемый форк: https://github.com/throneproj/xray-core
  (`v1.251015.1-0.20261113120537-eea0cb078b79`)
- Лицензия: Mozilla Public License 2.0. Файлы Xray не изменялись; исходники
  доступны по ссылкам выше. Требование MPL об опубликовании изменённых файлов
  к нашему коду не применяется.
- Что используется: протоколы, которых нет в sing-box, в первую очередь VLESS + XHTTP.

## 4. Turnable (WireTurn) — GPL-2.0

- Upstream: https://github.com/theairblow/turnable, версия `v0.8.7`
- Лицензия: GNU General Public License v2.0.
- Что используется: транспорт WireTurn. Биндинг для iOS — `core/turnable_overlay/zz_turnable.go`
  (наш код), который вызывает библиотеку Turnable внутри того же пакета `libbox`.

## 5. Throne (настольный клиент) — GPL-3.0

- Upstream: https://github.com/throneproj/Throne
- Лицензия: GNU General Public License v3.0.
- Что используется: ресурсы оформления (иконка приложения), набор параметров и
  поведение конфигурации ядра, значения User-Agent по умолчанию (`Throne/1.3.2`),
  а также логика работы с подписками как референс. Исходный код Throne (Qt/C++)
  в приложение не переносился: приложение написано на Swift.

## 6. Прочие зависимости

Язык и стандартная библиотека Swift/UIKit/SwiftUI (Apple), системный
`NetworkExtension`. Прочие Go-зависимости перечислены в `core/turnablecore/go.mod`
и разворачиваются из исходников при сборке ядра (см. `.github/workflows/ios.yml`).

## О названии

Приложение называется **Warden** — имя выбрано независимо, чтобы его нельзя было
спутать с приложениями проекта Throne. По просьбе автора Throne название проекта
в имени клиента не используется; лицензии GPL прав на названия и товарные знаки
всё равно не передают.

Часть внутренних идентификаторов сохранена намеренно:

- схема ссылок `throne://` — чтобы работали QR-коды и диплинки, созданные для
  настольного клиента;
- User-Agent `Throne/1.3.2` — панели по нему отдают тот же набор профилей;
- имена артефактов сборки (`Throne-unsigned.ipa`) — исторически, на видимое имя
  приложения не влияют.

Иконка нарисована для этого проекта и не является ресурсом Throne.

Приложение не одобрено, не спонсируется и не связано с проектами sing-box,
Xray-core и Throne иначе как через использование их кода на условиях указанных
лицензий.
