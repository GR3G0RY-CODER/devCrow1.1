from __future__ import annotations

import argparse
import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from geopy.distance import geodesic
from geopy.geocoders import Nominatim


@dataclass(slots=True)
class TargetItem:
    nome: str
    url: str
    lat: float
    lon: float
    plataforma: str = "outro"


def _load_targets(path: Path) -> tuple[dict[str, Any], list[TargetItem]]:
    with path.open("r", encoding="utf-8") as handle:
        raw = json.load(handle)

    origem = raw.get("origem", {}) if isinstance(raw, dict) else {}
    items = raw.get("targets", raw) if isinstance(raw, dict) else raw
    targets: list[TargetItem] = []

    for item in items:
        targets.append(
            TargetItem(
                nome=item["nome"],
                url=item["url"],
                lat=float(item["lat"]),
                lon=float(item["lon"]),
                plataforma=item.get("plataforma", "outro"),
            )
        )

    return origem, targets


def _resolve_origin(origin: dict[str, Any]) -> tuple[float, float]:
    if origin.get("lat") is not None and origin.get("lon") is not None:
        return float(origin["lat"]), float(origin["lon"])

    geocoder = Nominatim(user_agent="devcrow-distance-tracker", timeout=10)
    location = geocoder.geocode(f"{origin.get('cep', '')}, {origin.get('nome', 'Trindade - GO')}, Brasil")
    if location is None:
        raise RuntimeError("Não foi possível geocodificar a origem.")
    return float(location.latitude), float(location.longitude)


def build_report(path: Path, radius_km: float) -> dict[str, Any]:
    origin_raw, targets = _load_targets(path)
    origin_lat, origin_lon = _resolve_origin(origin_raw)
    origin_point = (origin_lat, origin_lon)

    ranked: list[dict[str, Any]] = []
    for target in targets:
        distance_km = geodesic(origin_point, (target.lat, target.lon)).km
        ranked.append(
            {
                "nome": target.nome,
                "url": target.url,
                "plataforma": target.plataforma,
                "lat": target.lat,
                "lon": target.lon,
                "distancia_km": round(distance_km, 2),
                "prioridade": distance_km <= radius_km,
            }
        )

    ranked.sort(key=lambda item: item["distancia_km"])

    return {
        "origem": {
            "nome": origin_raw.get("nome", "Trindade - GO"),
            "cep": origin_raw.get("cep", "75390635"),
            "lat": origin_lat,
            "lon": origin_lon,
        },
        "raio_km": radius_km,
        "total_targets": len(ranked),
        "prioritarios": [item for item in ranked if item["prioridade"]],
        "todos": ranked,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Rastreio de empresas por distância a partir de Trindade - GO.")
    parser.add_argument("--targets", default="targets.json", help="Caminho para targets.json.")
    parser.add_argument("--radius-km", type=float, default=30.0, help="Raio de priorização em km.")
    parser.add_argument("--output", default="", help="Arquivo opcional para salvar o relatório JSON.")
    args = parser.parse_args()

    report = build_report(Path(args.targets), args.radius_km)
    rendered = json.dumps(report, ensure_ascii=False, indent=2)
    print(rendered)

    if args.output:
        Path(args.output).write_text(rendered, encoding="utf-8")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())