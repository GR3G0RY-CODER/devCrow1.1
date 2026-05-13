-- ============================================================
--  SCHEMA: job_automation
--  Sistema de Automação Híbrida de Candidaturas de Emprego
--  Versão: 1.0.0 | Engine: PostgreSQL 15+
-- ============================================================

CREATE SCHEMA IF NOT EXISTS job_automation;
SET search_path TO job_automation, public;

-- ============================================================
-- EXTENSÕES
-- ============================================================
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "postgis";        -- geolocalização
CREATE EXTENSION IF NOT EXISTS "pg_trgm";        -- busca fuzzy em nomes

-- ============================================================
-- ENUMS
-- ============================================================

CREATE TYPE status_candidatura_enum AS ENUM (
    'pendente',
    'em_progresso',
    'sucesso',
    'falha_bot',
    'falha_rede',
    'falha_credencial',
    'revisao_humana',
    'cancelada'
);

CREATE TYPE plataforma_enum AS ENUM (
    'linkedin',
    'gupy',
    'indeed',
    'glassdoor',
    'catho',
    'infojobs',
    'trampos',
    'outro'
);

CREATE TYPE severidade_log_enum AS ENUM (
    'info',
    'aviso',
    'erro',
    'critico'
);

-- ============================================================
-- TABELA: empresas_geolocalizadas
-- ============================================================

CREATE TABLE IF NOT EXISTS empresas_geolocalizadas (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    nome                VARCHAR(255)    NOT NULL,
    nome_normalizado    VARCHAR(255)    GENERATED ALWAYS AS (lower(trim(nome))) STORED,
    cnpj                CHAR(14)        UNIQUE,
    setor               VARCHAR(100),
    porte               VARCHAR(50),    -- micro, pequena, media, grande, enterprise

    -- Endereço
    logradouro          VARCHAR(300),
    numero              VARCHAR(20),
    complemento         VARCHAR(100),
    bairro              VARCHAR(100),
    cidade              VARCHAR(100)    NOT NULL,
    estado              CHAR(2)        NOT NULL,
    cep                 CHAR(8),
    pais                CHAR(2)        NOT NULL DEFAULT 'BR',

    -- PostGIS: ponto geográfico (longitude, latitude)
    coordenadas         GEOGRAPHY(Point, 4326),

    -- Metadados de enriquecimento
    site_url            TEXT,
    linkedin_url        TEXT,
    glassdoor_score     NUMERIC(3,1)   CHECK (glassdoor_score BETWEEN 0 AND 5),
    total_funcionarios  INT,
    remoto_permitido    BOOLEAN        DEFAULT FALSE,
    nivel_dificuldade   SMALLINT       DEFAULT 5 CHECK (nivel_dificuldade BETWEEN 1 AND 10),

    -- Auditoria
    criado_em           TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    atualizado_em       TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    deletado_em         TIMESTAMPTZ    -- soft delete

);

-- Índices: empresas_geolocalizadas
CREATE INDEX idx_empresas_cidade_estado    ON empresas_geolocalizadas (cidade, estado);
CREATE INDEX idx_empresas_coordenadas      ON empresas_geolocalizadas USING GIST (coordenadas);
CREATE INDEX idx_empresas_nome_trgm        ON empresas_geolocalizadas USING GIN  (nome_normalizado gin_trgm_ops);
CREATE INDEX idx_empresas_deletado_em      ON empresas_geolocalizadas (deletado_em) WHERE deletado_em IS NULL;

-- ============================================================
-- TABELA: vagas
-- ============================================================

CREATE TABLE IF NOT EXISTS vagas (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    empresa_id          UUID            NOT NULL REFERENCES empresas_geolocalizadas(id) ON DELETE CASCADE,
    titulo              VARCHAR(300)    NOT NULL,
    descricao           TEXT,
    salario_min         NUMERIC(12,2),
    salario_max         NUMERIC(12,2),
    moeda               CHAR(3)        DEFAULT 'BRL',
    modalidade          VARCHAR(50),    -- presencial, hibrido, remoto
    plataforma          plataforma_enum NOT NULL,
    url_vaga            TEXT            NOT NULL,
    url_vaga_hash       CHAR(64)        GENERATED ALWAYS AS (encode(sha256(url_vaga::bytea), 'hex')) STORED UNIQUE,
    ativa               BOOLEAN         NOT NULL DEFAULT TRUE,
    data_publicacao     DATE,
    data_encerramento   DATE,
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_vagas_empresa_id  ON vagas (empresa_id);
CREATE INDEX idx_vagas_plataforma  ON vagas (plataforma);
CREATE INDEX idx_vagas_ativa       ON vagas (ativa) WHERE ativa = TRUE;

-- ============================================================
-- TABELA: status_candidatura
-- ============================================================

CREATE TABLE IF NOT EXISTS status_candidatura (
    id                  UUID                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    vaga_id             UUID                    NOT NULL REFERENCES vagas(id) ON DELETE CASCADE,
    empresa_id          UUID                    NOT NULL REFERENCES empresas_geolocalizadas(id),

    -- Status atual e histórico
    status              status_candidatura_enum NOT NULL DEFAULT 'pendente',
    status_anterior     status_candidatura_enum,

    -- Agendamento e execução
    agendado_para       TIMESTAMPTZ,
    iniciado_em         TIMESTAMPTZ,
    finalizado_em       TIMESTAMPTZ,
    duracao_ms          INT GENERATED ALWAYS AS (
                            EXTRACT(EPOCH FROM (finalizado_em - iniciado_em)) * 1000
                        ) STORED,

    -- Resultado
    resposta_http       SMALLINT,               -- código HTTP final da plataforma
    mensagem_resultado  TEXT,
    payload_resultado   JSONB,                  -- resposta bruta da plataforma

    -- Metadados do robô
    bot_version         VARCHAR(30),
    user_agent          TEXT,
    ip_origem           INET,
    session_id          UUID,

    -- Controle de retry
    tentativa_numero    SMALLINT       NOT NULL DEFAULT 1,
    max_tentativas      SMALLINT       NOT NULL DEFAULT 3,
    proximo_retry_em    TIMESTAMPTZ,

    -- Intervenção humana
    requer_humano       BOOLEAN        NOT NULL DEFAULT FALSE,
    humano_notificado   BOOLEAN        NOT NULL DEFAULT FALSE,
    humano_resolvido_em TIMESTAMPTZ,
    humano_notas        TEXT,

    -- Auditoria
    criado_em           TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    atualizado_em       TIMESTAMPTZ    NOT NULL DEFAULT NOW()
);

-- Índices: status_candidatura
CREATE INDEX idx_sc_status             ON status_candidatura (status);
CREATE INDEX idx_sc_vaga_id            ON status_candidatura (vaga_id);
CREATE INDEX idx_sc_empresa_id         ON status_candidatura (empresa_id);
CREATE INDEX idx_sc_session_id         ON status_candidatura (session_id);
CREATE INDEX idx_sc_requer_humano      ON status_candidatura (requer_humano) WHERE requer_humano = TRUE;
CREATE INDEX idx_sc_falha_bot          ON status_candidatura (criado_em)     WHERE status = 'falha_bot';

-- ============================================================
-- TABELA: tentativas_automacao  (log imutável de eventos)
-- ============================================================

CREATE TABLE IF NOT EXISTS tentativas_automacao (
    id                  BIGSERIAL       PRIMARY KEY,        -- bigint para alto volume
    candidatura_id      UUID            REFERENCES status_candidatura(id) ON DELETE SET NULL,
    session_id          UUID            NOT NULL,

    -- Identificação do evento
    evento              VARCHAR(100)    NOT NULL,           -- ex: 'captcha_detectado', 'login_falhou'
    severidade          severidade_log_enum NOT NULL DEFAULT 'info',
    plataforma          plataforma_enum NOT NULL,

    -- Contexto técnico
    url_tentada         TEXT,
    metodo_http         VARCHAR(10),
    status_http         SMALLINT,
    duracao_ms          INT,
    erro_codigo         VARCHAR(50),
    erro_mensagem       TEXT,
    stack_trace         TEXT,

    -- Detecção de bot/captcha
    tipo_desafio        VARCHAR(80),    -- 'recaptcha_v2', 'hcaptcha', 'cloudflare_turnstile'
    screenshot_ref      TEXT,           -- referência ao S3/blob da screenshot
    fingerprint_hash    CHAR(64),       -- hash do fingerprint detectado

    -- Contexto do ambiente
    bot_version         VARCHAR(30),
    node_version        VARCHAR(20),
    os_info             VARCHAR(100),
    memoria_uso_mb      NUMERIC(8,2),
    cpu_uso_pct         NUMERIC(5,2),

    -- Payload genérico para metadados extras
    metadados           JSONB           DEFAULT '{}'::jsonb,

    -- Timestamp imutável (sem atualizado_em)
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW()

) PARTITION BY RANGE (criado_em);    -- particionamento mensal para performance

-- Partições mensais (ajuste para o período necessário)
CREATE TABLE tentativas_automacao_2025_01 PARTITION OF tentativas_automacao
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE tentativas_automacao_2025_06 PARTITION OF tentativas_automacao
    FOR VALUES FROM ('2025-06-01') TO ('2025-07-01');
CREATE TABLE tentativas_automacao_2026_01 PARTITION OF tentativas_automacao
    FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');
CREATE TABLE tentativas_automacao_2026_06 PARTITION OF tentativas_automacao
    FOR VALUES FROM ('2026-06-01') TO ('2026-07-01');
-- Partição padrão para overflow
CREATE TABLE tentativas_automacao_default PARTITION OF tentativas_automacao DEFAULT;

-- Índices: tentativas_automacao
CREATE INDEX idx_ta_session_id         ON tentativas_automacao (session_id);
CREATE INDEX idx_ta_candidatura_id     ON tentativas_automacao (candidatura_id);
CREATE INDEX idx_ta_evento             ON tentativas_automacao (evento);
CREATE INDEX idx_ta_severidade         ON tentativas_automacao (severidade);
CREATE INDEX idx_ta_criado_em          ON tentativas_automacao (criado_em DESC);
CREATE INDEX idx_ta_falha_bot_evento   ON tentativas_automacao (criado_em, session_id)
    WHERE evento = 'captcha_detectado';

-- ============================================================
-- TABELA: gatilho_77_eventos  (histórico de alertas disparados)
-- ============================================================

CREATE TABLE IF NOT EXISTS gatilho_77_eventos (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    session_id          UUID            NOT NULL,
    total_falhas        INT             NOT NULL,           -- era >= 77 ao disparar
    payload_snapshot    JSONB           NOT NULL,           -- snapshot completo da sessão
    notificacao_enviada BOOLEAN         NOT NULL DEFAULT FALSE,
    canal_notificacao   VARCHAR(50),    -- 'socketio', 'push', 'email'
    resolvido_em        TIMESTAMPTZ,
    resolvido_por       VARCHAR(100),
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_g77_session_id        ON gatilho_77_eventos (session_id);
CREATE INDEX idx_g77_nao_resolvidos    ON gatilho_77_eventos (criado_em) WHERE resolvido_em IS NULL;

-- ============================================================
-- VIEWS
-- ============================================================

-- View: contagem de falhas por sessão (para o Gatilho de 77)
CREATE OR REPLACE VIEW vw_falhas_por_sessao AS
SELECT
    session_id,
    COUNT(*)                                AS total_falhas_bot,
    MIN(criado_em)                          AS primeira_falha,
    MAX(criado_em)                          AS ultima_falha,
    EXTRACT(EPOCH FROM (MAX(criado_em) - MIN(criado_em))) AS duracao_total_s,
    array_agg(DISTINCT plataforma::TEXT)    AS plataformas_afetadas,
    array_agg(DISTINCT tipo_desafio)
        FILTER (WHERE tipo_desafio IS NOT NULL) AS tipos_desafio,
    jsonb_agg(metadados ORDER BY criado_em) AS historico_metadados
FROM  tentativas_automacao
WHERE  evento = 'captcha_detectado'
GROUP BY session_id;

-- View: dashboard de candidaturas
CREATE OR REPLACE VIEW vw_dashboard_candidaturas AS
SELECT
    e.cidade,
    e.estado,
    e.nome                      AS empresa,
    v.titulo                    AS vaga,
    v.plataforma,
    sc.status,
    sc.tentativa_numero,
    sc.requer_humano,
    sc.criado_em,
    sc.finalizado_em
FROM  status_candidatura sc
JOIN  vagas v               ON v.id = sc.vaga_id
JOIN  empresas_geolocalizadas e ON e.id = sc.empresa_id
WHERE  e.deletado_em IS NULL;

-- ============================================================
-- FUNCTIONS & TRIGGERS
-- ============================================================

-- Atualiza o campo atualizado_em automaticamente
CREATE OR REPLACE FUNCTION fn_set_atualizado_em()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    NEW.atualizado_em := NOW();
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_empresas_atualizado_em
    BEFORE UPDATE ON empresas_geolocalizadas
    FOR EACH ROW EXECUTE FUNCTION fn_set_atualizado_em();

CREATE TRIGGER trg_sc_atualizado_em
    BEFORE UPDATE ON status_candidatura
    FOR EACH ROW EXECUTE FUNCTION fn_set_atualizado_em();

-- Guarda status anterior antes de update
CREATE OR REPLACE FUNCTION fn_audit_status_candidatura()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status <> OLD.status THEN
        NEW.status_anterior := OLD.status;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_audit_status
    BEFORE UPDATE ON status_candidatura
    FOR EACH ROW EXECUTE FUNCTION fn_audit_status_candidatura();

-- ============================================================
-- ROW LEVEL SECURITY (base — expandir conforme multi-tenant)
-- ============================================================
ALTER TABLE empresas_geolocalizadas ENABLE ROW LEVEL SECURITY;
ALTER TABLE status_candidatura       ENABLE ROW LEVEL SECURITY;
ALTER TABLE tentativas_automacao     ENABLE ROW LEVEL SECURITY;

-- Política permissiva temporária para a role do app
-- ATENÇÃO: restringir por tenant_id em produção multi-tenant
CREATE POLICY pol_app_full_access ON empresas_geolocalizadas
    USING (TRUE) WITH CHECK (TRUE);
CREATE POLICY pol_app_full_access ON status_candidatura
    USING (TRUE) WITH CHECK (TRUE);
CREATE POLICY pol_app_full_access ON tentativas_automacao
    USING (TRUE) WITH CHECK (TRUE);

-- ============================================================
-- SEED: dados de exemplo
-- ============================================================
INSERT INTO empresas_geolocalizadas (nome, cidade, estado, coordenadas, remoto_permitido, nivel_dificuldade)
VALUES
    ('Nubank',     'São Paulo',       'SP', ST_MakePoint(-46.6333, -23.5505), TRUE,  3),
    ('Totvs',      'São Paulo',       'SP', ST_MakePoint(-46.6521, -23.5481), FALSE, 5),
    ('Stone',      'Rio de Janeiro',  'RJ', ST_MakePoint(-43.1729, -22.9068), TRUE,  4),
    ('Stefanini',  'São Paulo',       'SP', ST_MakePoint(-46.6396, -23.5664), FALSE, 6);
