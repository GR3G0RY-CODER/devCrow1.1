"""
visual_sync.py — devCrow 1.1
Módulo de sincronização visual com tolerância a latência de VirtualBox.

Função principal: sync_visual_click

Integração com automator.py:
    from visual_sync import sync_visual_click, SyncClickResult

    resultado = sync_visual_click(
        imagem_alvo="./assets/targets/gupy_btn_confirmar.png",
        timeout_segundos=10,
        config=agent.config,
    )
    if not resultado.clicou:
        raise RuntimeError(f"Elemento não encontrado: {resultado.motivo_falha}")
"""

from __future__ import annotations

import time
import logging
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional, Any

try:
    import pyautogui
    pyautogui.FAILSAFE   = True   # mover mouse para canto sup-esq aborta
    pyautogui.PAUSE      = 0.05  # pausa mínima entre chamadas (ms)
except ImportError:
    pyautogui = None  # type: ignore[assignment]

try:
    import pygetwindow as gw
except ImportError:
    gw = None  # type: ignore[assignment]

try:
    import cv2
    import numpy as np
except ImportError:
    cv2 = None  # type: ignore[assignment]
    np  = None  # type: ignore[assignment]

logger = logging.getLogger("devCrow.visual_sync")


# ─── Data Classes ────────────────────────────────────────────────────────────

@dataclass(slots=True)
class SyncClickResult:
    """Resultado de uma operação sync_visual_click."""
    clicou:           bool
    coordenadas:      Optional[tuple[int, int]] = None
    tentativas:       int                       = 0
    tempo_total_ms:   float                     = 0.0
    confianca_final:  Optional[float]           = None
    motivo_falha:     Optional[str]             = None
    imagem_alvo:      str                       = ""


@dataclass
class SyncClickConfig:
    """
    Parâmetros de tuning da sincronização visual.

    Os valores default foram calibrados para execução em VirtualBox com
    latência de renderização de 50–200 ms por frame (Guest Additions ativo).
    """
    # Janela total de espera antes de declarar falha
    timeout_segundos:     float = 10.0

    # Intervalo entre cada varredura de tela (polling interval)
    # Valores menores aumentam a precisão mas consomem mais CPU.
    # 0.25 s é o equilíbrio adequado para a latência de VirtualBox.
    intervalo_polling_s:  float = 0.25

    # Confiança mínima do match de imagem (0.0–1.0).
    # 0.80 tolera pequenas variações de DPI/escala da VM.
    confianca_minima:     float = 0.80

    # Confiança alvo para um hit "certeiro" (pode encerrar antes do timeout)
    confianca_alvo:       float = 0.92

    # Título (ou fragmento) da janela VirtualBox para focar antes de clicar.
    # None = não tenta focar janela.
    vbox_window_title:    Optional[str] = "VirtualBox"

    # Atraso após focar a janela antes de fazer a varredura (ms).
    # Necessário porque a VM precisa de tempo para renderizar após ganhar foco.
    atraso_pos_foco_s:    float = 0.40

    # Deslocamento de clique relativo ao centro do match (px).
    # Útil quando o ponto quente do botão não é exatamente o centro da imagem.
    offset_x:             int = 0
    offset_y:             int = 0

    # Número de cliques consecutivos (duplo clique, etc.)
    num_cliques:          int = 1

    # Intervalo entre cliques múltiplos (s)
    intervalo_cliques_s:  float = 0.1

    # Usar template matching via OpenCV (mais robusto que pyautogui.locateOnScreen
    # em ambientes de VM com scale factors variáveis). Requer opencv-python.
    usar_opencv:          bool = True

    # Escala de busca para OpenCV multi-scale (lista de fatores).
    # [1.0] desativa multi-scale; ampliar para tolerar zoom/DPI da VM.
    escalas_opencv:       list[float] = field(
        default_factory=lambda: [0.85, 0.90, 0.95, 1.0, 1.05, 1.10]
    )


# ─── Funções Internas ────────────────────────────────────────────────────────

def _focus_vbox_window(titulo: str, atraso_s: float) -> bool:
    """
    Traz a janela da VirtualBox para o primeiro plano.
    Necessário antes de qualquer interação de pyautogui para garantir que
    os cliques e varreduras de tela acontecem na VM correta.

    Returns:
        True se a janela foi encontrada e focada, False caso contrário.
    """
    if gw is None:
        logger.debug("[visual_sync] pygetwindow indisponível — foco de janela ignorado.")
        return False

    janelas = gw.getWindowsWithTitle(titulo)
    if not janelas:
        logger.warning("[visual_sync] Janela '%s' não encontrada. Prosseguindo sem foco.", titulo)
        return False

    for janela in janelas:
        try:
            if janela.isMinimized:
                janela.restore()
                time.sleep(0.15)  # aguarda animação de restauração
            janela.activate()
            time.sleep(atraso_s)  # aguarda VM renderizar após ganhar foco
            logger.debug("[visual_sync] Janela '%s' focada.", titulo)
            return True
        except Exception as exc:
            logger.debug("[visual_sync] Falha ao focar '%s': %s", titulo, exc)

    return False


def _locate_via_pyautogui(
    caminho_imagem: str,
    confianca: float,
) -> Optional[tuple[int, int]]:
    """
    Busca a imagem na tela usando pyautogui.locateCenterOnScreen.
    Fallback quando OpenCV não está disponível.
    """
    if pyautogui is None:
        raise RuntimeError("pyautogui não está instalado. Execute: pip install pyautogui")

    try:
        match = pyautogui.locateCenterOnScreen(caminho_imagem, confidence=confianca)
        if match is not None:
            return int(match.x), int(match.y)
    except Exception as exc:
        logger.debug("[visual_sync] pyautogui.locateCenterOnScreen erro: %s", exc)

    return None


def _locate_via_opencv(
    caminho_imagem: str,
    confianca: float,
    escalas: list[float],
) -> Optional[tuple[int, int, float]]:
    """
    Busca a imagem na tela usando OpenCV template matching multi-scale.
    Mais robusto em VMs com fatores de escala/DPI variáveis.

    Returns:
        (x, y, confianca_match) ou None se não encontrado.
    """
    if cv2 is None or np is None:
        return None

    if pyautogui is None:
        return None

    # Captura screenshot da tela atual
    screenshot_pil = pyautogui.screenshot()
    screenshot_bgr = cv2.cvtColor(np.array(screenshot_pil), cv2.COLOR_RGB2BGR)
    screenshot_gray = cv2.cvtColor(screenshot_bgr, cv2.COLOR_BGR2GRAY)

    template_bgr = cv2.imread(caminho_imagem, cv2.IMREAD_COLOR)
    if template_bgr is None:
        logger.error("[visual_sync] Imagem alvo não encontrada no disco: %s", caminho_imagem)
        return None

    template_gray = cv2.cvtColor(template_bgr, cv2.COLOR_BGR2GRAY)
    tmpl_h, tmpl_w = template_gray.shape[:2]

    melhor_confianca: float = 0.0
    melhor_pos: Optional[tuple[int, int]] = None

    for escala in escalas:
        nova_w = max(1, int(tmpl_w * escala))
        nova_h = max(1, int(tmpl_h * escala))
        template_redim = cv2.resize(template_gray, (nova_w, nova_h), interpolation=cv2.INTER_AREA)

        if (template_redim.shape[0] > screenshot_gray.shape[0] or
                template_redim.shape[1] > screenshot_gray.shape[1]):
            continue

        resultado = cv2.matchTemplate(screenshot_gray, template_redim, cv2.TM_CCOEFF_NORMED)
        _, max_val, _, max_loc = cv2.minMaxLoc(resultado)

        if max_val > melhor_confianca:
            melhor_confianca = max_val
            # Centro do match na escala original
            cx = max_loc[0] + nova_w // 2
            cy = max_loc[1] + nova_h // 2
            melhor_pos = (cx, cy)

    if melhor_confianca >= confianca and melhor_pos is not None:
        return melhor_pos[0], melhor_pos[1], melhor_confianca

    return None


# ─── Função Principal ─────────────────────────────────────────────────────────

def sync_visual_click(
    imagem_alvo: str | Path,
    config: Optional[SyncClickConfig] = None,
    # Atalhos de parâmetros mais usados (sobrepõem config se fornecidos)
    timeout_segundos: Optional[float] = None,
    confianca: Optional[float] = None,
    vbox_window_title: Optional[str] = None,
) -> SyncClickResult:
    """
    Localiza uma imagem na tela e clica nela, com tolerância total à latência
    de renderização de VirtualBox.

    Estratégia de execução
    ──────────────────────
    1. Foca a janela da VirtualBox (se configurado) e aguarda renderização.
    2. Entra num loop de polling com intervalo de 250 ms (configurável).
    3. Cada iteração tenta localizar a imagem via OpenCV multi-scale (preferido)
       ou pyautogui.locateCenterOnScreen (fallback).
    4. Se a confiança atingir `confianca_alvo`, clica imediatamente.
    5. Se o timeout esgotar sem match com confiança >= `confianca_minima`, retorna
       SyncClickResult(clicou=False) para que o caller decida o fluxo de erro.

    Tolerância a VirtualBox
    ───────────────────────
    - Intervalo de polling de 250 ms absorve atraso de frame buffer da VM.
    - Multi-scale OpenCV (0.85×–1.10×) trata variações de DPI/escala da guest.
    - `atraso_pos_foco_s` de 400 ms aguarda a VM renderizar após ganhar foco.
    - Nenhuma exceção é levantada internamente — o caller recebe o resultado
      e decide se deve registar a falha no backend ou retomá-la.

    Args:
        imagem_alvo:        Caminho para o arquivo .png do placeholder de imagem
                            definido em targets.json (campo "imgs").
        config:             Instância de SyncClickConfig. Se None, usa defaults.
        timeout_segundos:   Atalho — sobrepõe config.timeout_segundos.
        confianca:          Atalho — sobrepõe config.confianca_minima.
        vbox_window_title:  Atalho — sobrepõe config.vbox_window_title.

    Returns:
        SyncClickResult com todos os metadados da operação.

    Exemplo de uso em automator.py
    ──────────────────────────────
        from visual_sync import sync_visual_click, SyncClickConfig

        cfg = SyncClickConfig(
            timeout_segundos=10,
            vbox_window_title=self.config.virtualbox_window_title,
        )
        resultado = sync_visual_click(
            imagem_alvo=target.images["btn_confirmar"],
            config=cfg,
        )
        if not resultado.clicou:
            raise RuntimeError(f"[sync_visual_click] Falha: {resultado.motivo_falha}")
    """
    cfg = config or SyncClickConfig()

    # Aplica atalhos de parâmetros se fornecidos
    if timeout_segundos is not None:
        cfg.timeout_segundos = timeout_segundos
    if confianca is not None:
        cfg.confianca_minima = confianca
        cfg.confianca_alvo   = max(cfg.confianca_alvo, confianca)
    if vbox_window_title is not None:
        cfg.vbox_window_title = vbox_window_title

    caminho_str   = str(imagem_alvo)
    caminho_path  = Path(caminho_str)

    inicio_mono   = time.monotonic()
    tentativas    = 0
    motivo_falha: Optional[str] = None

    # ── Validação rápida de pré-requisitos ──────────────────────────────────
    if pyautogui is None:
        return SyncClickResult(
            clicou=False,
            motivo_falha="pyautogui não instalado. Execute: pip install pyautogui",
            imagem_alvo=caminho_str,
        )

    if not caminho_path.exists():
        return SyncClickResult(
            clicou=False,
            motivo_falha=f"Arquivo de imagem não encontrado: {caminho_str}",
            imagem_alvo=caminho_str,
        )

    # ── 1. Foca janela VirtualBox ────────────────────────────────────────────
    if cfg.vbox_window_title:
        _focus_vbox_window(cfg.vbox_window_title, cfg.atraso_pos_foco_s)

    # ── 2. Loop de polling ───────────────────────────────────────────────────
    deadline = time.monotonic() + cfg.timeout_segundos

    while time.monotonic() < deadline:
        tentativas += 1
        coordenadas: Optional[tuple[int, int]] = None
        confianca_match: Optional[float] = None

        # Tenta OpenCV multi-scale primeiro (mais robusto em VM)
        if cfg.usar_opencv and cv2 is not None:
            resultado_cv = _locate_via_opencv(
                caminho_str,
                confianca=cfg.confianca_minima,
                escalas=cfg.escalas_opencv,
            )
            if resultado_cv is not None:
                coordenadas    = (resultado_cv[0], resultado_cv[1])
                confianca_match = resultado_cv[2]

        # Fallback: pyautogui se OpenCV não retornou nada
        if coordenadas is None:
            coordenadas = _locate_via_pyautogui(caminho_str, cfg.confianca_minima)
            if coordenadas is not None:
                confianca_match = cfg.confianca_minima  # pyautogui não retorna valor exato

        if coordenadas is not None:
            # ── 3. Clique ────────────────────────────────────────────────────
            cx = coordenadas[0] + cfg.offset_x
            cy = coordenadas[1] + cfg.offset_y

            logger.info(
                "[visual_sync] Match em (%d, %d) | confiança=%.3f | tentativa=%d | imagem=%s",
                cx, cy, confianca_match or 0, tentativas, caminho_path.name,
            )

            for n in range(cfg.num_cliques):
                pyautogui.click(cx, cy)
                if n < cfg.num_cliques - 1:
                    time.sleep(cfg.intervalo_cliques_s)

            tempo_total_ms = (time.monotonic() - inicio_mono) * 1000

            return SyncClickResult(
                clicou=True,
                coordenadas=(cx, cy),
                tentativas=tentativas,
                tempo_total_ms=round(tempo_total_ms, 2),
                confianca_final=confianca_match,
                imagem_alvo=caminho_str,
            )

        # Ainda dentro do timeout — aguarda próximo polling
        restante_s = deadline - time.monotonic()
        if restante_s <= 0:
            break

        time.sleep(min(cfg.intervalo_polling_s, restante_s))

    # ── 4. Timeout esgotado ──────────────────────────────────────────────────
    tempo_total_ms = (time.monotonic() - inicio_mono) * 1000
    motivo_falha   = (
        f"Imagem '{caminho_path.name}' não localizada em {cfg.timeout_segundos:.1f}s "
        f"({tentativas} tentativas | confiança mínima: {cfg.confianca_minima:.2f}). "
        "Possíveis causas: latência de renderização da VM excedeu o timeout, "
        "DPI/escala fora da faixa configurada, ou o elemento não está visível na tela."
    )

    logger.warning("[visual_sync] TIMEOUT — %s", motivo_falha)

    return SyncClickResult(
        clicou=False,
        tentativas=tentativas,
        tempo_total_ms=round(tempo_total_ms, 2),
        motivo_falha=motivo_falha,
        imagem_alvo=caminho_str,
    )


# ─── Utilitário: clique por seletor CSS via Playwright (fallback de tela) ────

def sync_playwright_click(
    seletor_css: str,
    url_pagina: str,
    browser_name: str = "chromium",
    headless: bool = False,
    timeout_ms: int = 10_000,
) -> bool:
    """
    Clique via Playwright quando sync_visual_click falha por ausência de
    imagem placeholder ou oclusão de janela.

    Complementa sync_visual_click no fallback de seletor CSS dos targets.json.

    Args:
        seletor_css:  Seletor CSS do elemento (campo "selectors" do targets.json).
        url_pagina:   URL atual da página no browser da VM.
        browser_name: 'chromium', 'firefox' ou 'webkit'.
        headless:     Executa sem janela visível.
        timeout_ms:   Timeout do locator.click() em milissegundos.

    Returns:
        True se o clique foi executado, False caso contrário.
    """
    try:
        from playwright.sync_api import sync_playwright  # type: ignore[import]
    except ImportError:
        logger.warning("[visual_sync] Playwright não instalado. Fallback CSS indisponível.")
        return False

    try:
        with sync_playwright() as pw:
            browser = getattr(pw, browser_name).launch(headless=headless)
            page    = browser.new_page(viewport={"width": 1366, "height": 900})
            try:
                page.goto(url_pagina, wait_until="domcontentloaded", timeout=30_000)
                page.locator(seletor_css).first.click(timeout=timeout_ms)
                return True
            finally:
                browser.close()
    except Exception as exc:
        logger.error("[visual_sync] sync_playwright_click falhou: %s", exc)
        return False
