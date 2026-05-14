# devCrow 1.1 — Status de Integração Modular

## ✅ Integração Concluída

### 1. **monitor.routes.js** → **server.js**
- ✅ Import adicionado: `import { buildMonitorRouter } from './interRelacionamento/monitor.routes.js';`
- ✅ Rota montada: `app.use('/monitor', buildMonitorRouter({ db, io, monitorService, logger }));`
- ✅ Endpoints disponíveis:
  - `GET  /monitor/status` — Snapshot em tempo real (falhas, gatilho_77, agentes conectados)
  - `POST /monitor/agente/retomar` — Retoma agente após intervenção humana
  - `POST /monitor/agente/pausar` — Pausa manual de agente

### 2. **visual_sync.py** → **automator.py**
- ✅ Import adicionado: `from interRelacionamento.visual_sync import sync_visual_click, SyncClickConfig`
- ✅ Método `_process_visual_actions()` refatorado para usar `sync_visual_click()`
- ✅ Suporta:
  - PyAutoGUI com image recognition
  - OpenCV multi-scale template matching
  - Playwright CSS fallback
  - Tolerância a latência de VirtualBox

### 3. **targets.json** — Paths Corrigidos
- ✅ Paths de imagens normalizados: `assets/targets/*.png` (sem `./`)
- ✅ Localização: `./interRelacionamento/targets.json`
- ✅ 3 targets de exemplo (CIEE-GO, IEL-GO, Portal Aparecida)

### 4. **run_devCrow_automation.ps1** — Na Raiz
- ✅ Localização: `./run_devCrow_automation.ps1`
- ✅ Default TargetsFile: `.\interRelacionamento\targets.json`
- ✅ Orquestra: Backend Node.js + Agente Python em paralelo
- ✅ Suporta modo headless e browser selection

---

## 🚀 Como Executar

### Pré-requisitos
```bash
# Windows PowerShell 5.1+ ou PowerShell 7+
node --version      # >= 20.0.0
npm --version       # >= 9.0.0
python --version    # >= 3.11
```

### Instalação
```powershell
# 1. Instalar dependências Node.js
npm install

# 2. Instalar dependências Python (automático no script, ou manual)
python -m venv .venv
.\.venv\Scripts\pip install -r requirements-automation.txt

# 3. Criar schema do banco (PostgreSQL 15+)
psql -U postgres -f schema.sql
```

### Execução
```powershell
# Opção 1: Execução padrão
.\run_devCrow_automation.ps1

# Opção 2: Com parâmetros customizados
.\run_devCrow_automation.ps1 `
  -Browser firefox `
  -HeadlessMode `
  -BackendPort 3001 `
  -TargetsFile ".\interRelacionamento\targets.json"

# Opção 3: Pular verificação de dependências (mais rápido)
.\run_devCrow_automation.ps1 -SkipDepsCheck
```

### Monitoramento em Tempo Real
Enquanto o script roda, acesse em outro terminal:

```bash
# Status geral do sistema
curl http://localhost:3000/monitor/status

# Status de uma sessão específica
curl http://localhost:3000/automacao/sessao/{SESSION_ID}/status

# Listar todos os gatilhos abertos
curl http://localhost:3000/automacao/gatilhos

# Retomar agente após Gatilho 77
curl -X POST http://localhost:3000/monitor/agente/retomar \
  -H "Content-Type: application/json" \
  -d '{
    "gatilho_id": "uuid-here",
    "resolvido_por": "operador",
    "notas": "Resolvido manualmente"
  }'
```

---

## 📦 Estrutura Modular

```
devCrow1.1/
├── server.js                           # Backend Express + Socket.io (ROOT)
├── MonitorService.js                   # Serviço de monitoramento (ROOT)
├── automator.py                        # Agente Python (ROOT)
├── distance_tracker.py                 # Geolocalização (ROOT)
├── schema.sql                          # Schema PostgreSQL (ROOT)
├── package.json                        # Dependências Node.js (ROOT)
├── requirements-automation.txt         # Dependências Python (ROOT)
├── targets.json                        # Definições de targets (ROOT)
├── run_devCrow_automation.ps1          # Orquestrador PowerShell (ROOT)
│
└── interRelacionamento/                # MÓDULO MODULAR
    ├── __init__.py                     # Package marker
    ├── visual_sync.py                  # ✅ INTEGRADO: Sincronização visual
    ├── monitor.routes.js               # ✅ INTEGRADO: Rotas de monitoramento
    ├── targets.json                    # Backup de targets (opcional)
    └── run_devCrow_automation.ps1      # Versão antiga (descontinuada)
```

---

## 🔄 Fluxo de Integração

```
[run_devCrow_automation.ps1] (Raiz)
    ↓
    ├→ node server.js (Raiz)
    │   ├→ Express + Socket.io
    │   ├→ MonitorService.js
    │   └→ /monitor/* (buildMonitorRouter) ← [monitor.routes.js]
    │
    └→ python automator.py (Raiz)
        ├→ BrowserTarget + Selenium
        ├→ _process_visual_actions()
        └→ sync_visual_click() ← [visual_sync.py]
            ├→ PyAutoGUI (primário)
            ├→ OpenCV (secundário)
            └→ Playwright (fallback CSS)
```

---

## 🛠️ Verificação de Integração

```bash
# 1. Verificar imports corretos
grep -n "buildMonitorRouter" server.js
grep -n "sync_visual_click" automator.py

# 2. Verificar rotas registradas
curl http://localhost:3000/monitor/status

# 3. Verificar módulo Python importável
python -c "from interRelacionamento.visual_sync import sync_visual_click; print('✓ Module OK')"

# 4. Verificar targets.json
cat interRelacionamento/targets.json | grep -o 'assets/targets'
```

---

## 📝 Próximos Passos

- [ ] Criar/popolar imagens em `./assets/targets/` (6 PNGs)
- [ ] Testar end-to-end com VirtualBox + targets reais
- [ ] Implementar dashboard HTML para `/monitor/status`
- [ ] Adicionar testes unitários para `sync_visual_click()`
- [ ] Documentação de deployment em produção

---

## ❓ Troubleshooting

| Problema | Solução |
|----------|---------|
| Port 3000 em uso | `.\run_devCrow_automation.ps1 -BackendPort 3001` |
| targets.json não encontrado | Certifique-se: `.\interRelacionamento\targets.json` existe |
| Playwright não instalado | Execute: `.\.venv\Scripts\pip install -r requirements-automation.txt` |
| PostgreSQL não respondendo | Verifique: `Get-Service postgresql*` e `Start-Service` |
| Module visual_sync not found | Verifique: `python -m pip list \| grep -i opencv` |

---

**Última atualização**: 2025-01-XX  
**Status**: ✅ Integração Modular Completa
