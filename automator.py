"""Agente híbrido de automação para ambientes autorizados.

Este módulo integra:
- Selenium para navegação e preenchimento de formulários.
- PyAutoGUI para foco de janela e reconhecimento de imagem.
- Socket.IO para aguardar aprovação manual.
- Geopy para geocodificação de endereços encontrados.

O agente registra falhas no backend Node.js via POST em /automacao/falha.
Quando encontra uma tela de desafio ou bloqueio, ele captura evidência, notifica
o backend e aguarda uma aprovação manual via WebSocket antes de continuar.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Optional
from urllib.parse import urljoin

try:
    import requests
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    requests = None

try:
    import socketio
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    socketio = None

try:
    import pyautogui
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    pyautogui = None

try:
    import pygetwindow as gw
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    gw = None

try:
    from playwright.sync_api import sync_playwright
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    sync_playwright = None

try:
    from geopy.geocoders import Nominatim
except ImportError:  # pragma: no cover - dependência opcional em tempo de importação
    Nominatim = None

try:
    from interRelacionamento.visual_sync import sync_visual_click, SyncClickConfig
except ImportError:  # pragma: no cover - módulo de automação híbrida
    sync_visual_click = None
    SyncClickConfig = None

try:
    from interRelacionamento.visual_sync import sync_visual_click, SyncClickConfig
except ImportError:  # pragma: no cover - módulo de automação híbrida
    sync_visual_click = None
    SyncClickConfig = None


CHALLENGE_KEYWORDS = (
    "captcha",
    "cloudflare",
    "verify you are human",
    "access denied",
    "attention required",
    "robot check",
    "security check",
)


def _require_dependency(name: str, module: Any) -> Any:
    if module is None:
        raise RuntimeError(f"Dependência ausente: instale {name} para usar este recurso.")
    return module


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


@dataclass(slots=True)
class AutomatorConfig:
    backend_base_url: str = field(default_factory=lambda: os.getenv("BACKEND_BASE_URL", "http://localhost:3000"))
    socket_url: str = field(default_factory=lambda: os.getenv("SOCKET_URL", os.getenv("BACKEND_BASE_URL", "http://localhost:3000")))
    failure_endpoint: str = field(default_factory=lambda: os.getenv("FAILURE_ENDPOINT", "/automacao/falha"))
    location_endpoint: str = field(default_factory=lambda: os.getenv("LOCATION_ENDPOINT", ""))
    session_id: str = field(default_factory=lambda: os.getenv("SESSION_ID", str(uuid.uuid4())))
    bot_version: str = field(default_factory=lambda: os.getenv("BOT_VERSION", "hybrid-automator/1.0"))
    browser: str = field(default_factory=lambda: os.getenv("BROWSER", "chrome"))
    headless: bool = field(default_factory=lambda: os.getenv("HEADLESS", "false").lower() == "true")
    virtualbox_window_title: str = field(default_factory=lambda: os.getenv("VBOX_WINDOW_TITLE", "VirtualBox"))
    screenshot_dir: Path = field(default_factory=lambda: Path(os.getenv("SCREENSHOT_DIR", "artifacts/screenshots")))
    approval_timeout_seconds: int = field(default_factory=lambda: int(os.getenv("APPROVAL_TIMEOUT_SECONDS", "900")))
    geocode_user_agent: str = field(default_factory=lambda: os.getenv("GEOCODE_USER_AGENT", "devcrow-hybrid-automator"))
    geocode_timeout_seconds: int = field(default_factory=lambda: int(os.getenv("GEOCODE_TIMEOUT_SECONDS", "10")))


@dataclass(slots=True)
class BrowserTarget:
    url: str
    platform: str = "outro"
    form_values: dict[str, str] = field(default_factory=dict)
    selectors: dict[str, str] = field(default_factory=dict)
    images: dict[str, str] = field(default_factory=dict)
    submit_selector: str | None = None
    company_address_selector: str | None = None
    company_name_selector: str | None = None
    challenge_keywords: tuple[str, ...] = field(default_factory=lambda: CHALLENGE_KEYWORDS)


class BackendClient:
    def __init__(self, config: AutomatorConfig) -> None:
        self._config = config

    def _build_url(self, path: str) -> str:
        return urljoin(self._config.backend_base_url.rstrip("/") + "/", path.lstrip("/"))

    def report_failure(self, payload: dict[str, Any]) -> dict[str, Any]:
        requests_mod = _require_dependency("requests", requests)
        response = requests_mod.post(
            self._build_url(self._config.failure_endpoint),
            json=payload,
            timeout=20,
        )
        response.raise_for_status()
        try:
            return response.json()
        except ValueError:
            return {"status_code": response.status_code, "text": response.text}

    def report_location(self, payload: dict[str, Any]) -> dict[str, Any] | None:
        if not self._config.location_endpoint:
            return None

        requests_mod = _require_dependency("requests", requests)
        response = requests_mod.post(
            self._build_url(self._config.location_endpoint),
            json=payload,
            timeout=20,
        )
        response.raise_for_status()
        try:
            return response.json()
        except ValueError:
            return {"status_code": response.status_code, "text": response.text}


class ManualApprovalGate:
    def __init__(self, config: AutomatorConfig) -> None:
        self._config = config
        self._client = None
        self._approval_event = threading.Event()
        self._last_payload: dict[str, Any] | None = None

    @property
    def last_payload(self) -> dict[str, Any] | None:
        return self._last_payload

    def _ensure_client(self):
        socketio_mod = _require_dependency("python-socketio", socketio)
        if self._client is None:
            client = socketio_mod.Client(reconnection=True, logger=False, engineio_logger=False)

            @client.event
            def connect() -> None:  # noqa: ANN001 - assinatura exigida pelo Socket.IO
                client.emit(
                    "join_monitoring",
                    {"session_id": self._config.session_id, "role": "robot"},
                )

            def _handle_approval(payload: dict[str, Any] | None = None) -> None:
                if payload and payload.get("session_id") not in (None, self._config.session_id):
                    return
                self._last_payload = payload or {}
                self._approval_event.set()

            for event_name in ("aprovacao_manual", "manual_approval", "session_resume", "gatilho_77_resolvido"):
                client.on(event_name)(_handle_approval)

            self._client = client

        return self._client

    def wait(self, timeout_seconds: int | None = None) -> dict[str, Any] | None:
        client = self._ensure_client()

        self._approval_event.clear()
        if not client.connected:
            client.connect(self._config.socket_url, transports=["websocket", "polling"])

        timeout = timeout_seconds or self._config.approval_timeout_seconds
        if not self._approval_event.wait(timeout):
            raise TimeoutError(
                f"Aprovação manual não recebida em {timeout} segundos para a sessão {self._config.session_id}."
            )
        return self._last_payload


class AlertPauseGate:
    def __init__(self, config: AutomatorConfig) -> None:
        self._config = config
        self._client = None
        self._pause_event = threading.Event()
        self._last_payload: dict[str, Any] | None = None

    def _ensure_client(self):
        socketio_mod = _require_dependency("python-socketio", socketio)
        if self._client is None:
            client = socketio_mod.Client(reconnection=True, logger=False, engineio_logger=False)

            @client.event
            def connect() -> None:  # noqa: ANN001 - assinatura exigida pelo Socket.IO
                client.emit("join_monitoring", {"session_id": self._config.session_id, "role": "robot"})

            def _activate_pause(payload: dict[str, Any] | None = None) -> None:
                self._last_payload = payload or {}
                self._pause_event.set()

            client.on("ALERTA_INTERVENCAO_HUMANA")(_activate_pause)
            client.on("alerta_intervencao_humana")(_activate_pause)
            client.on("ALERTA_INTERVENCAO_HUMANA_RESOLVIDO")(
                lambda payload=None: self._pause_event.clear()
            )
            client.on("gatilho_77_resolvido")(
                lambda payload=None: self._pause_event.clear()
            )

            self._client = client

        return self._client

    def start(self) -> None:
        client = self._ensure_client()
        if not client.connected:
            client.connect(self._config.socket_url, transports=["websocket", "polling"])

    def pause_if_requested(self) -> dict[str, Any] | None:
        if not self._pause_event.is_set():
            return None

        print()
        print("ALERTA_INTERVENCAO_HUMANA recebido. O loop foi pausado.")
        if self._last_payload:
            print(json.dumps(self._last_payload, ensure_ascii=False, indent=2))
        input("Pressione Enter para retomar a automação manualmente...")
        self._pause_event.clear()
        return self._last_payload

    def stop(self) -> None:
        if self._client is not None:
            try:
                self._client.disconnect()
            except Exception:
                pass


class ImageInteractor:
    def focus_window(self, title_fragment: str) -> bool:
        if gw is None:
            return False

        for window in gw.getWindowsWithTitle(title_fragment):
            try:
                if window.isMinimized:
                    window.restore()
                window.activate()
                return True
            except Exception:
                continue
        return False

    def wait_for_image(
        self,
        image_path: str | Path,
        timeout_seconds: int = 10,
        confidence: float = 0.85,
    ) -> tuple[int, int] | None:
        pyautogui_mod = _require_dependency("pyautogui", pyautogui)
        image_path_str = str(image_path)
        deadline = time.monotonic() + timeout_seconds

        while time.monotonic() < deadline:
            match = pyautogui_mod.locateCenterOnScreen(image_path_str, confidence=confidence)
            if match is not None:
                return int(match.x), int(match.y)
            time.sleep(0.5)

        return None

    def click_image(
        self,
        image_path: str | Path,
        timeout_seconds: int = 10,
        confidence: float = 0.85,
    ) -> bool:
        pyautogui_mod = _require_dependency("pyautogui", pyautogui)
        coordinates = self.wait_for_image(image_path, timeout_seconds=timeout_seconds, confidence=confidence)
        if coordinates is None:
            return False

        pyautogui_mod.click(*coordinates)
        return True

    def locate_on_screen(self, image_path: str | Path, confidence: float = 0.8):
        pyautogui_mod = _require_dependency("pyautogui", pyautogui)
        return pyautogui_mod.locateOnScreen(str(image_path), confidence=confidence)


class GeocodingService:
    def __init__(self, config: AutomatorConfig) -> None:
        self._config = config
        self._cache: dict[str, dict[str, Any]] = {}
        self._geocoder = None

    def _ensure_geocoder(self):
        geopy_mod = _require_dependency("geopy", Nominatim)
        if self._geocoder is None:
            self._geocoder = geopy_mod(user_agent=self._config.geocode_user_agent, timeout=self._config.geocode_timeout_seconds)
        return self._geocoder

    def geocode(self, address: str | None) -> dict[str, Any] | None:
        if not address:
            return None

        normalized = " ".join(address.split())
        if normalized in self._cache:
            return self._cache[normalized]

        geocoder = self._ensure_geocoder()
        location = geocoder.geocode(normalized)
        if location is None:
            return None

        payload = {
            "address": normalized,
            "latitude": float(location.latitude),
            "longitude": float(location.longitude),
            "raw": location.raw,
        }
        self._cache[normalized] = payload
        return payload


class SeleniumBrowser:
    def __init__(self, config: AutomatorConfig) -> None:
        self._config = config
        self._driver = None

    @property
    def driver(self):
        if self._driver is None:
            raise RuntimeError("Driver ainda não foi iniciado.")
        return self._driver

    def start(self) -> None:
        from selenium import webdriver

        browser_name = self._config.browser.lower()
        if browser_name == "firefox":
            options = webdriver.FirefoxOptions()
            if self._config.headless:
                options.add_argument("-headless")
            self._driver = webdriver.Firefox(options=options)
            return

        options = webdriver.ChromeOptions()
        options.add_argument("--disable-dev-shm-usage")
        options.add_argument("--no-sandbox")
        options.add_argument("--start-maximized")
        if self._config.headless:
            options.add_argument("--headless=new")

        self._driver = webdriver.Chrome(options=options)

    def stop(self) -> None:
        if self._driver is not None:
            self._driver.quit()
            self._driver = None

    def open(self, url: str) -> None:
        self.driver.get(url)

    def wait_ready(self, timeout_seconds: int = 30) -> None:
        from selenium.webdriver.common.by import By
        from selenium.webdriver.support import expected_conditions as EC
        from selenium.webdriver.support.ui import WebDriverWait

        WebDriverWait(self.driver, timeout_seconds).until(
            EC.presence_of_element_located((By.TAG_NAME, "body"))
        )

    def page_text(self) -> str:
        return self.driver.find_element("tag name", "body").text

    def detect_challenge(self, extra_keywords: Iterable[str] = ()) -> str | None:
        from selenium.webdriver.common.by import By

        text_blob = f"{self.driver.title}\n{self.driver.page_source}".lower()
        for keyword in tuple(extra_keywords) + CHALLENGE_KEYWORDS:
            if keyword.lower() in text_blob:
                return keyword

        selectors = (
            "iframe[src*='captcha']",
            "iframe[title*='captcha']",
            ".g-recaptcha",
            "[data-sitekey]",
            "input[name*='captcha']",
            "#cf-challenge-running",
            ".cf-browser-verification",
        )
        for selector in selectors:
            if self.driver.find_elements(By.CSS_SELECTOR, selector):
                return selector

        return None

    def fill_form(self, values_by_selector: dict[str, str]) -> None:
        from selenium.webdriver.common.by import By
        from selenium.webdriver.common.keys import Keys
        from selenium.webdriver.support import expected_conditions as EC
        from selenium.webdriver.support.ui import WebDriverWait

        wait = WebDriverWait(self.driver, 20)
        for selector, value in values_by_selector.items():
            element = wait.until(EC.presence_of_element_located((By.CSS_SELECTOR, selector)))
            element.clear()
            element.send_keys(value)

        if values_by_selector:
            self.driver.switch_to.active_element.send_keys(Keys.TAB)

    def submit(self, submit_selector: str | None) -> None:
        from selenium.webdriver.common.by import By
        from selenium.webdriver.support import expected_conditions as EC
        from selenium.webdriver.support.ui import WebDriverWait

        if not submit_selector:
            return

        wait = WebDriverWait(self.driver, 20)
        button = wait.until(EC.element_to_be_clickable((By.CSS_SELECTOR, submit_selector)))
        button.click()

    def capture_screenshot(self, path: str | Path) -> str:
        target = Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        self.driver.save_screenshot(str(target))
        return str(target)

    def capture_html(self, path: str | Path) -> str:
        target = Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(self.driver.page_source, encoding="utf-8")
        return str(target)

    def extract_text_from_selector(self, selector: str | None) -> str | None:
        if not selector:
            return None

        from selenium.webdriver.common.by import By

        elements = self.driver.find_elements(By.CSS_SELECTOR, selector)
        if not elements:
            return None
        return " ".join(element.text.strip() for element in elements if element.text.strip()) or None


class HybridAutomationAgent:
    def __init__(self, config: AutomatorConfig) -> None:
        self.config = config
        self.backend = BackendClient(config)
        self.browser = SeleniumBrowser(config)
        self.approval_gate = ManualApprovalGate(config)
        self.alert_pause_gate = AlertPauseGate(config)
        self.image = ImageInteractor()
        self.geocoder = GeocodingService(config)

    def _challenge_screenshot_path(self, target: BrowserTarget) -> Path:
        timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        sanitized = re.sub(r"[^a-zA-Z0-9._-]+", "_", target.platform or "outro")
        return self.config.screenshot_dir / f"{self.config.session_id}_{sanitized}_{timestamp}.png"

    def _challenge_html_path(self, target: BrowserTarget) -> Path:
        timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        sanitized = re.sub(r"[^a-zA-Z0-9._-]+", "_", target.platform or "outro")
        return self.config.screenshot_dir.parent / "html" / f"{self.config.session_id}_{sanitized}_{timestamp}.html"

    def _build_failure_payload(
        self,
        target: BrowserTarget,
        challenge_reason: str,
        screenshot_ref: str,
        html_ref: str,
        company_name: str | None,
        address: str | None,
        coordinates: dict[str, Any] | None,
    ) -> dict[str, Any]:
        metadata: dict[str, Any] = {
            "target_url": target.url,
            "company_name": company_name,
            "challenge_reason": challenge_reason,
            "address_found": address,
            "coordinates": coordinates,
            "html_ref": html_ref,
        }

        return {
            "session_id": self.config.session_id,
            "plataforma": target.platform,
            "evento": "captcha_detectado",
            "tipo_desafio": challenge_reason,
            "url_tentada": target.url,
            "duracao_ms": None,
            "erro_codigo": "CHALLENGE_DETECTED",
            "erro_mensagem": "Tela de desafio ou bloqueio detectada.",
            "screenshot_ref": screenshot_ref,
            "bot_version": self.config.bot_version,
            "metadados": metadata,
        }

    def localizar_e_clicar(
        self,
        imagem_alvo: str | Path,
        seletor_css: str | None = None,
        url_pagina: str | None = None,
    ) -> bool:
        match = self.image.locate_on_screen(imagem_alvo, confidence=0.8)
        if match is not None:
            pyautogui_mod = _require_dependency("pyautogui", pyautogui)
            pyautogui_mod.click(pyautogui_mod.center(match))
            return True

        if seletor_css:
            return self._click_with_playwright(seletor_css, url_pagina or self.browser.driver.current_url)

        return False

    def _click_with_playwright(self, seletor_css: str, url_pagina: str) -> bool:
        sync_playwright_mod = _require_dependency("playwright", sync_playwright)
        navegador = self.config.browser.lower()
        playwright_browser = "chromium" if navegador == "chrome" else navegador

        with sync_playwright_mod() as playwright:
            browser = getattr(playwright, playwright_browser).launch(headless=self.config.headless)
            try:
                page = browser.new_page(viewport={"width": 1366, "height": 900})
                page.goto(url_pagina, wait_until="domcontentloaded", timeout=30_000)
                page.locator(seletor_css).first.click(timeout=10_000)
                return True
            finally:
                browser.close()

    def _maybe_report_location(
        self,
        target: BrowserTarget,
        address: str | None,
        coordinates: dict[str, Any] | None,
    ) -> None:
        if not address or coordinates is None:
            return

        self.backend.report_location(
            {
                "session_id": self.config.session_id,
                "plataforma": target.platform,
                "url": target.url,
                "company_address": address,
                "coordinates": coordinates,
                "captured_at": _utc_now_iso(),
            }
        )

    def _process_visual_actions(self, target: BrowserTarget) -> None:
        if sync_visual_click is None:
            return

        sync_config = SyncClickConfig(
            timeout_segundos=10,
            confianca_minima=0.8,
            vbox_window_title=self.config.virtualbox_window_title,
        )

        for chave, imagem_path in target.images.items():
            seletor_css = target.selectors.get(chave)
            try:
                resultado = sync_visual_click(
                    imagem_path,
                    sync_config,
                    seletor_css,
                    target.url,
                )
                if resultado:
                    break
            except Exception:
                continue

    def _load_text_and_intervention_pause(self) -> None:
        self.alert_pause_gate.pause_if_requested()

    def run_target(self, target: BrowserTarget) -> dict[str, Any]:
        self._load_text_and_intervention_pause()
        self.image.focus_window(self.config.virtualbox_window_title)
        self.browser.open(target.url)
        self.browser.wait_ready()
        self._load_text_and_intervention_pause()

        company_name = self.browser.extract_text_from_selector(target.company_name_selector)
        address = self.browser.extract_text_from_selector(target.company_address_selector)
        coordinates = self.geocoder.geocode(address) if address else None
        self._maybe_report_location(target, address, coordinates)
        self._process_visual_actions(target)
        self._load_text_and_intervention_pause()

        challenge_reason = self.browser.detect_challenge(target.challenge_keywords)
        if challenge_reason:
            screenshot_path = self._challenge_screenshot_path(target)
            screenshot_ref = self.browser.capture_screenshot(screenshot_path)
            html_ref = self.browser.capture_html(self._challenge_html_path(target))
            payload = self._build_failure_payload(
                target,
                challenge_reason,
                screenshot_ref,
                html_ref,
                company_name,
                address,
                coordinates,
            )
            backend_response = self.backend.report_failure(payload)
            approval_payload = self.approval_gate.wait()
            self.browser.wait_ready()

            resumed_challenge = self.browser.detect_challenge(target.challenge_keywords)
            if resumed_challenge:
                raise RuntimeError(
                    f"A sessão {self.config.session_id} continuou bloqueada após aprovação manual: {resumed_challenge}."
                )

            if target.form_values:
                self.browser.fill_form(target.form_values)

            if target.submit_selector:
                self.browser.submit(target.submit_selector)

            return {
                "status": "resumed_after_manual_approval",
                "challenge_reason": challenge_reason,
                "backend_response": backend_response,
                "approval_payload": approval_payload,
                "screenshot_ref": screenshot_ref,
                "html_ref": html_ref,
                "coordinates": coordinates,
                "company_name": company_name,
            }

        if target.form_values:
            self.browser.fill_form(target.form_values)

        if target.submit_selector:
            self.browser.submit(target.submit_selector)

        return {
            "status": "completed",
            "url": target.url,
            "company_name": company_name,
            "coordinates": coordinates,
            "captured_at": _utc_now_iso(),
        }

    def run(self, targets: Iterable[BrowserTarget]) -> list[dict[str, Any]]:
        self.alert_pause_gate.start()
        self.browser.start()
        results: list[dict[str, Any]] = []
        try:
            for target in targets:
                results.append(self.run_target(target))
        finally:
            self.browser.stop()
            self.alert_pause_gate.stop()
        return results


def _load_targets_from_file(path: str | Path) -> list[BrowserTarget]:
    with Path(path).open("r", encoding="utf-8") as handle:
        raw_targets = json.load(handle)

    if isinstance(raw_targets, dict):
        raw_targets = raw_targets.get("targets", [])

    targets: list[BrowserTarget] = []
    for item in raw_targets:
        targets.append(
            BrowserTarget(
                url=item["url"],
                platform=item.get("platform", "outro"),
                form_values=item.get("form_values", {}),
                selectors=item.get("selectors", {}),
                images=item.get("imgs", item.get("images", {})),
                submit_selector=item.get("submit_selector"),
                company_address_selector=item.get("company_address_selector"),
                company_name_selector=item.get("company_name_selector"),
                challenge_keywords=tuple(item.get("challenge_keywords", CHALLENGE_KEYWORDS)),
            )
        )

    return targets


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Agente híbrido de automação para ambiente autorizado.")
    parser.add_argument("--targets", required=True, help="Arquivo JSON com a lista de alvos autorizados.")
    parser.add_argument("--session-id", default=None, help="UUID da sessão. Se omitido, um novo será gerado.")
    parser.add_argument("--browser", default=None, choices=("chrome", "firefox"), help="Browser Selenium a usar.")
    parser.add_argument("--headless", action="store_true", help="Executa o browser em modo headless.")
    parser.add_argument("--virtualbox-title", default=None, help="Fragmento do título da janela da VirtualBox.")
    return parser


def main() -> int:
    args = build_arg_parser().parse_args()
    config = AutomatorConfig(
        session_id=args.session_id or str(uuid.uuid4()),
        browser=args.browser or os.getenv("BROWSER", "chrome"),
        headless=bool(args.headless or os.getenv("HEADLESS", "false").lower() == "true"),
        virtualbox_window_title=args.virtualbox_title or os.getenv("VBOX_WINDOW_TITLE", "VirtualBox"),
    )
    agent = HybridAutomationAgent(config)
    targets = _load_targets_from_file(args.targets)
    results = agent.run(targets)
    print(json.dumps({"session_id": config.session_id, "results": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())