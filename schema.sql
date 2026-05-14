-- ============================================================
--  SCHEMA: job_automation
--  Sistema de Automacao Hibrida de Candidaturas de Emprego
--  Versao: 1.0.0 | Engine: PostgreSQL 15+
-- ============================================================

DROP SCHEMA IF EXISTS job_automation CASCADE;
CREATE SCHEMA job_automation;
SET search_path TO job_automation, public;

-- ============================================================
-- EXTENSOES
-- ============================================================
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "postgis";
CREATE EXTENSION IF NOT EXISTS "pg_trgm";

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
CREATE TABLE empresas_geolocalizadas (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    nome                VARCHAR(255)    NOT NULL,
    nome_normalizado    VARCHAR(255)    GENERATED ALWAYS AS (lower(trim(nome))) STORED,
    cnpj                CHAR(14)        UNIQUE,
    setor               VARCHAR(100),
    porte               VARCHAR(50),
    logradouro          VARCHAR(300),
    numero              VARCHAR(20),
    complemento         VARCHAR(100),
    bairro              VARCHAR(100),
    cidade              VARCHAR(100)    NOT NULL,
    estado              CHAR(2)         NOT NULL,
    cep                 CHAR(8),
    pais                CHAR(2)         NOT NULL DEFAULT 'BR',
    coordenadas         GEOGRAPHY(Point, 4326),
    site_url            TEXT,
    linkedin_url        TEXT,
    glassdoor_score     NUMERIC(3,1)    CHECK (glassdoor_score BETWEEN 0 AND 5),
    total_funcionarios  INT,
    remoto_permitido    BOOLEAN         DEFAULT FALSE,
    nivel_dificuldade   SMALLINT        DEFAULT 5 CHECK (nivel_dificuldade BETWEEN 1 AND 10),
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    atualizado_em       TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    deletado_em         TIMESTAMPTZ
);

CREATE INDEX idx_empresas_cidade_estado ON empresas_geolocalizadas (cidade, estado);
CREATE INDEX idx_empresas_coordenadas   ON empresas_geolocalizadas USING GIST (coordenadas);
CREATE INDEX idx_empresas_nome_trgm     ON empresas_geolocalizadas USING GIN (nome_normalizado gin_trgm_ops);

-- ============================================================
-- TABELA: vagas
-- ============================================================
CREATE TABLE vagas (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    empresa_id          UUID            NOT NULL REFERENCES empresas_geolocalizadas(id) ON DELETE CASCADE,
    titulo              VARCHAR(300)    NOT NULL,
    descricao           TEXT,
    salario_min         NUMERIC(12,2),
    salario_max         NUMERIC(12,2),
    moeda               CHAR(3)         DEFAULT 'BRL',
    modalidade          VARCHAR(50),
    plataforma          plataforma_enum NOT NULL,
    url_vaga            TEXT            NOT NULL,
    url_vaga_hash       CHAR(32)        GENERATED ALWAYS AS (md5(url_vaga)) STORED UNIQUE,
    ativa               BOOLEAN         NOT NULL DEFAULT TRUE,
    data_publicacao     DATE,
    data_encerramento   DATE,
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_vagas_empresa_id ON vagas (empresa_id);
CREATE INDEX idx_vagas_plataforma ON vagas (plataforma);

-- ============================================================
-- TABELA: status_candidatura
-- ============================================================
CREATE TABLE status_candidatura (
    id                  UUID                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    vaga_id             UUID                    REFERENCES vagas(id) ON DELETE CASCADE,
    empresa_id          UUID                    REFERENCES empresas_geolocalizadas(id),
    status              status_candidatura_enum NOT NULL DEFAULT 'pendente',
    status_anterior     status_candidatura_enum,
    agendado_para       TIMESTAMPTZ,
    iniciado_em         TIMESTAMPTZ,
    finalizado_em       TIMESTAMPTZ,
    duracao_ms          INT GENERATED ALWAYS AS (
                            EXTRACT(EPOCH FROM (finalizado_em - iniciado_em)) * 1000
                        ) STORED,
    resposta_http       SMALLINT,
    mensagem_resultado  TEXT,
    payload_resultado   JSONB,
    bot_version         VARCHAR(30),
    user_agent          TEXT,
    ip_origem           INET,
    session_id          UUID,
    tentativa_numero    SMALLINT       NOT NULL DEFAULT 1,
    max_tentativas      SMALLINT       NOT NULL DEFAULT 3,
    proximo_retry_em    TIMESTAMPTZ,
    requer_humano       BOOLEAN        NOT NULL DEFAULT FALSE,
    humano_notificado   BOOLEAN        NOT NULL DEFAULT FALSE,
    humano_resolvido_em TIMESTAMPTZ,
    humano_notas        TEXT,
    criado_em           TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    atualizado_em       TIMESTAMPTZ    NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_sc_status        ON status_candidatura (status);
CREATE INDEX idx_sc_session_id    ON status_candidatura (session_id);
CREATE INDEX idx_sc_requer_humano ON status_candidatura (requer_humano);

-- ============================================================
-- TABELA: tentativas_automacao  (log imutavel de eventos)
-- ============================================================
CREATE TABLE tentativas_automacao (
    id                  BIGSERIAL,
    candidatura_id      UUID            REFERENCES status_candidatura(id) ON DELETE SET NULL,
    session_id          UUID            NOT NULL,
    evento              VARCHAR(100)    NOT NULL,
    severidade          severidade_log_enum NOT NULL DEFAULT 'info',
    plataforma          plataforma_enum NOT NULL,
    url_tentada         TEXT,
    metodo_http         VARCHAR(10),
    status_http         SMALLINT,
    duracao_ms          INT,
    erro_codigo         VARCHAR(50),
    erro_mensagem       TEXT,
    stack_trace         TEXT,
    tipo_desafio        VARCHAR(80),
    screenshot_ref      TEXT,
    fingerprint_hash    CHAR(64),
    bot_version         VARCHAR(30),
    node_version        VARCHAR(20),
    os_info             VARCHAR(100),
    memoria_uso_mb      NUMERIC(8,2),
    cpu_uso_pct         NUMERIC(5,2),
    metadados           JSONB           DEFAULT '{}'::jsonb,
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id, criado_em)
) PARTITION BY RANGE (criado_em);

CREATE TABLE tentativas_automacao_default PARTITION OF tentativas_automacao DEFAULT;

CREATE INDEX idx_ta_session_id ON tentativas_automacao (session_id);
CREATE INDEX idx_ta_evento     ON tentativas_automacao (evento);
CREATE INDEX idx_ta_criado_em  ON tentativas_automacao (criado_em DESC);

-- ============================================================
-- TABELA: gatilho_77_eventos
-- ============================================================
CREATE TABLE gatilho_77_eventos (
    id                  UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    session_id          UUID            NOT NULL,
    total_falhas        INT             NOT NULL,
    payload_snapshot    JSONB           NOT NULL,
    notificacao_enviada BOOLEAN         NOT NULL DEFAULT FALSE,
    canal_notificacao   VARCHAR(50),
    resolvido_em        TIMESTAMPTZ,
    resolvido_por       VARCHAR(100),
    criado_em           TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_g77_session_id     ON gatilho_77_eventos (session_id);
CREATE INDEX idx_g77_nao_resolvidos ON gatilho_77_eventos (criado_em) WHERE resolvido_em IS NULL;

-- ============================================================
-- VIEWS
-- ============================================================
CREATE OR REPLACE VIEW vw_falhas_por_sessao AS
SELECT
    session_id,
    COUNT(*) AS total_falhas_bot,
    MIN(criado_em) AS primeira_falha,
    MAX(criado_em) AS ultima_falha,
    array_agg(DISTINCT plataforma::TEXT) AS plataformas_afetadas,
    array_agg(DISTINCT tipo_desafio) FILTER (WHERE tipo_desafio IS NOT NULL) AS tipos_desafio,
    jsonb_agg(metadados ORDER BY criado_em) AS historico_metadados
FROM tentativas_automacao
WHERE evento = 'captcha_detectado'
GROUP BY session_id;

-- ============================================================
-- FUNCTIONS & TRIGGERS
-- ============================================================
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
-- SEED
-- ============================================================
INSERT INTO empresas_geolocalizadas (nome, cidade, estado, coordenadas, remoto_permitido, nivel_dificuldade)
VALUES
    ('Stefanini', 'Sao Paulo', 'SP', ST_MakePoint(-46.6396, -23.5664), FALSE, 6);
