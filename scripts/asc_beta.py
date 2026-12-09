#!/usr/bin/env python3
"""Добавление сборки в группу TestFlight.

Зачем: сама по себе загрузка в App Store Connect не делает сборку видимой —
её надо положить в группу тестировщиков. Без этого TestFlight показывает
«Сборки устарели», хотя новая сборка уже в аккаунте.

    python3 scripts/asc_beta.py --build 279              # добавить конкретную
    python3 scripts/asc_beta.py --latest                 # самую свежую
    python3 scripts/asc_beta.py --build 279 --wait 900   # дождаться обработки
    python3 scripts/asc_beta.py --list                   # что где лежит

Окружение: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, при желании WARDEN_GROUP
(по умолчанию берётся внутренняя группа приложения).
"""

import argparse
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asc_prune as asc  # noqa: E402


def groups(app: str):
    status, body = asc.call("GET", f"/v1/betaGroups?filter[app]={app}&limit=50")
    if status != 200:
        sys.exit(f"не получил группы: {status} {body}")
    return body.get("data", [])


def pick_group(app: str) -> dict:
    wanted = os.environ.get("WARDEN_GROUP", "").strip().lower()
    for group in groups(app):
        name = (group["attributes"].get("name") or "").strip().lower()
        if wanted and name == wanted:
            return group
        if not wanted and group["attributes"].get("isInternalGroup"):
            return group
    sys.exit("не нашёл группу тестирования" + (f" «{wanted}»" if wanted else ""))


def builds(app: str):
    status, body = asc.call("GET", f"/v1/builds?filter[app]={app}&limit=100&sort=-uploadedDate")
    if status != 200:
        sys.exit(f"не получил сборки: {status} {body}")
    return body.get("data", [])


def find_build(app: str, version: int | None, wait: int, valid_only: bool):
    deadline = time.time() + max(0, wait)
    while True:
        for build in builds(app):
            attributes = build["attributes"]
            number = int(attributes.get("version") or 0)
            if version is not None and number != version:
                continue
            if attributes.get("expired"):
                continue
            if valid_only and attributes.get("processingState") != "VALID":
                continue
            return build
        if time.time() >= deadline:
            return None
        time.sleep(30)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", type=int, help="номер сборки")
    parser.add_argument("--latest", action="store_true", help="самая свежая сборка")
    parser.add_argument("--wait", type=int, default=0, help="ждать обработки, секунд")
    parser.add_argument("--list", action="store_true", help="показать группы и сборки")
    args = parser.parse_args()

    app = asc.app_id()
    if args.list:
        group = pick_group(app)
        status, body = asc.call("GET", f"/v1/betaGroups/{group['id']}/builds?limit=50")
        print("группа:", group["attributes"].get("name"),
              "internal=", group["attributes"].get("isInternalGroup"))
        for build in body.get("data", []):
            attributes = build["attributes"]
            print(" ", attributes.get("version"), attributes.get("processingState"),
                  "expired=" + str(attributes.get("expired")))
        return 0

    if not args.build and not args.latest:
        sys.exit("нужен --build N, --latest или --list")

    group = pick_group(app)
    print(f"группа: {group['id']} «{group['attributes'].get('name')}» app={app}")
    build = find_build(app, None if args.latest else args.build, args.wait,
                       valid_only=args.wait > 0)
    if build is None:
        print(f"сборка {'самая свежая' if args.latest else args.build} не найдена или ещё обрабатывается")
        return 2

    number = build["attributes"]["version"]
    print(f"найдена сборка {number}: id={build['id']} "
          f"state={build['attributes'].get('processingState')} "
          f"platform={build['attributes'].get('platform')}")
    payload = {"data": [{"type": "builds", "id": build["id"]}]}
    # Ресурс бета-сборки «прорастает» в связи группы с задержкой после VALID:
    # API отвечает 404 «There is no resource of type 'builds' with id …»,
    # хотя сборка в списке есть. Повторяем с паузой, перечитывая свежий id.
    status, body = 0, ""
    for attempt in range(1, 6):
        status, body = asc.call("POST", f"/v1/betaGroups/{group['id']}/relationships/builds", payload)
        if status in (200, 201, 204):
            print(f"сборка {number} добавлена в группу «{group['attributes'].get('name')}»")
            return 0
        # 409 — сборка уже в группе: это не ошибка.
        if status == 409:
            print(f"сборка {number} уже в группе «{group['attributes'].get('name')}»")
            return 0
        if status != 404 or attempt == 12:
            break
        print(f"попытка {attempt}: сборка {number} ещё не видна в группе (404) — повтор через 30 с")
        time.sleep(30)
        if let_fresh := find_build(app, number, 0, valid_only=False):
            payload = {"data": [{"type": "builds", "id": let_fresh["id"]}]}
    print(f"не удалось добавить сборку {number}: {status} {body}")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
