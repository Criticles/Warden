#!/usr/bin/env python3
"""Удаление старых сборок из App Store Connect / TestFlight.

Зачем: каждая сборка висит в TestFlight и в списке App Store Connect. Номер
растёт с каждым прогоном, старые никому не нужны и мешают найти свежую.

По умолчанию работает в режиме проверки: печатает, что удалит. С `--apply`
удаляет всё, кроме N последних (по умолчанию 1).

Ключ берётся из переменных окружения:
    ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH (по умолчанию signing/AuthKey_<ID>.p8)
"""

import argparse
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

try:
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
except ImportError:
    sys.exit("нужен пакет cryptography: python3 -m pip install cryptography")

BUNDLE_ID = os.environ.get("WARDEN_BUNDLE_ID", "com.criticles.warden")
KEY_ID = os.environ.get("ASC_KEY_ID", "")
ISSUER = os.environ.get("ASC_ISSUER_ID", "")
KEY_PATH = os.environ.get("ASC_KEY_PATH", f"signing/AuthKey_{KEY_ID}.p8")
API = "https://api.appstoreconnect.apple.com"


def b64(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def token() -> str:
    key = serialization.load_pem_private_key(open(KEY_PATH, "rb").read(), password=None)
    now = int(time.time())
    header = b64(json.dumps({"alg": "ES256", "kid": KEY_ID, "typ": "JWT"}, separators=(",", ":")).encode())
    payload = b64(json.dumps({"iss": ISSUER, "iat": now, "exp": now + 600,
                              "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
    r, s = decode_dss_signature(key.sign(header + b"." + payload, ec.ECDSA(hashes.SHA256())))
    sig = b64(r.to_bytes(32, "big") + s.to_bytes(32, "big"))
    return (header + b"." + payload + b"." + sig).decode()


def call(method: str, path: str, body: dict | None = None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Authorization": "Bearer " + token()}
    if data:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read()
            return response.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode()[:300]


def app_id() -> str:
    # Нужен именно ресурс app, а не bundleId: список сборок фильтруется по app.
    status, body = call("GET", f"/v1/apps?filter[bundleId]={BUNDLE_ID}")
    if status != 200 or not body.get("data"):
        sys.exit(f"не нашёл приложение {BUNDLE_ID}: {status} {body}")
    return body["data"][0]["id"]


def builds_for_bundle(bundle: str):
    status, body = call("GET", f"/v1/builds?filter[app]={app_id()}&limit=100&sort=-uploadedDate")
    if status != 200:
        sys.exit(f"не получил список сборок: {status} {body}")
    # фильтрация по bundleId не нужна: у приложения один основной бандл
    return body.get("data", [])


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep", type=int, default=1, help="сколько последних сборок оставить")
    parser.add_argument("--apply", action="store_true", help="действительно удалять")
    parser.add_argument("--min-build", type=int, default=0, help="не трогать сборки с номером ниже")
    parser.add_argument("--expire", default="",
                        help="погасить конкретные сборки (номера через запятую), независимо от --keep")
    args = parser.parse_args()

    if not KEY_ID or not ISSUER:
        sys.exit("нет ASC_KEY_ID / ASC_ISSUER_ID")

    expire_set = {int(x) for x in args.expire.split(",") if x.strip()}
    builds = [b for b in builds_for_bundle(BUNDLE_ID)
              if b["attributes"].get("version")
              and not b["attributes"].get("expired")   # уже погашенные не считаем
              and int(b["attributes"]["version"]) >= args.min_build]
    if len(builds) <= args.keep and not expire_set:
        print(f"сборок {len(builds)} — удалять нечего")
        return 0

    keep = builds[:args.keep]
    extra = builds[args.keep:]
    print("оставляю:", ", ".join(f"{b['attributes']['version']} ({b['attributes']['processingState']})" for b in keep))
    doomed = [(b, "за пределами --keep") for b in extra]
    for build in keep:
        if int(build["attributes"]["version"]) in expire_set:
            doomed.append((build, "по списку --expire"))
    for build, reason in doomed:
        number = build["attributes"]["version"]
        state = build["attributes"]["processingState"]
        if state == "PROCESSING":
            print(f"  {number}: в обработке — пропускаю")
            continue
        if not args.apply:
            print(f"  {number}: будет удалена ({reason}, {state})")
            continue
        # Удалять сборки App Store Connect не разрешает (`builds` — только UPDATE).
        # Зато можно «погасить» сборку в TestFlight: атрибут expired.
        payload = {"data": {"type": "builds", "id": build["id"], "attributes": {"expired": True}}}
        status, body = call("PATCH", f"/v1/builds/{build['id']}", payload)
        print(f"  {number}: {'погашена (' + reason + ')' if status in (200, 204) else f'ошибка {status} {body}'}")
    if not args.apply:
        print("проверка: запусти с --apply, чтобы удалить")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
